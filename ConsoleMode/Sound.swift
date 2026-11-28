import AppKit
import CoreAudio
import AudioToolbox

/// Output / input devices, mic mute and per-app volume
final class SoundManager: ObservableObject {
    static let shared = SoundManager()

    struct Device: Identifiable, Hashable { let id: AudioDeviceID; let name: String; let uid: String }
    struct AppAudio: Identifiable, Hashable {
        var id: String { bundleID }
        let bundleID: String
        let name: String
        let icon: NSImage?
        let playing: Bool
    }

    @Published private(set) var outputs: [Device] = []
    @Published private(set) var inputs: [Device] = []
    @Published private(set) var defaultOutput: AudioDeviceID = 0
    @Published private(set) var defaultInput: AudioDeviceID = 0
    @Published private(set) var apps: [AppAudio] = []
    @Published private(set) var micMuted = false
    @Published var mixerMessage: String?

    var onMicChange: (Bool) -> Void = { _ in }
    private var timer: Timer?

    private init() {
        refresh()
        listen(kAudioHardwarePropertyDefaultOutputDevice) { [weak self] in self?.refresh(); self?.rebuildTaps() }
        listen(kAudioHardwarePropertyDefaultInputDevice) { [weak self] in self?.refresh() }
        listen(kAudioHardwarePropertyDevices) { [weak self] in self?.refresh() }
        let t = Timer(timeInterval: 3, repeats: true) { [weak self] _ in self?.refreshApps() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        refreshApps()
    }

    // MARK: Core Audio helpers

    private static func address(_ selector: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func get<T>(_ obj: AudioObjectID, _ selector: AudioObjectPropertySelector,
                               _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, _ fallback: T) -> T {
        var addr = address(selector, scope)
        var value = fallback
        var size = UInt32(MemoryLayout<T>.size)
        guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &value) == noErr else { return fallback }
        return value
    }

    private static func string(_ obj: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func array(_ obj: AudioObjectID, _ selector: AudioObjectPropertySelector) -> [AudioObjectID] {
        var addr = address(selector)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(obj, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func channels(_ dev: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> Int {
        var addr = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(dev, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private func listen(_ selector: AudioObjectPropertySelector, _ block: @escaping () -> Void) {
        var addr = Self.address(selector)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main) { _, _ in block() }
    }

    // MARK: Devices

    func refresh() {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var outs: [Device] = [], ins: [Device] = []
        for id in Self.array(system, kAudioHardwarePropertyDevices) {
            guard let name = Self.string(id, kAudioObjectPropertyName),
                  let uid = Self.string(id, kAudioDevicePropertyDeviceUID),
                  !uid.hasPrefix("ConsoleMode") else { continue }
            // Hide private aggregate devices other apps make
            if Self.get(id, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal, UInt32(0)) == kAudioDeviceTransportTypeAggregate,
               name.contains("CADefaultDeviceAggregate") { continue }
            if Self.channels(id, kAudioObjectPropertyScopeOutput) > 0 { outs.append(Device(id: id, name: name, uid: uid)) }
            if Self.channels(id, kAudioObjectPropertyScopeInput) > 0 { ins.append(Device(id: id, name: name, uid: uid)) }
        }
        outputs = outs
        inputs = ins
        defaultOutput = Self.get(system, kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, AudioDeviceID(0))
        defaultInput = Self.get(system, kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal, AudioDeviceID(0))
        micMuted = Self.get(defaultInput, kAudioDevicePropertyMute, kAudioObjectPropertyScopeInput, UInt32(0)) != 0 || softMuted
    }

    func setDefaultOutput(_ id: AudioDeviceID) {
        var dev = id
        let system = AudioObjectID(kAudioObjectSystemObject)
        for sel in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultSystemOutputDevice] {
            var addr = Self.address(sel)
            AudioObjectSetPropertyData(system, &addr, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &dev)
        }
        refresh()
    }

    func setDefaultInput(_ id: AudioDeviceID) {
        let wasMuted = micMuted
        if wasMuted { setMicMuted(false) }
        var dev = id
        var addr = Self.address(kAudioHardwarePropertyDefaultInputDevice)
        AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &dev)
        refresh()
        if wasMuted { setMicMuted(true) }
    }

    // MARK: Mic mute

    private var softMuted = false
    private var savedInputVolume: Float32 = 1

    func toggleMic() { setMicMuted(!micMuted) }

    /// Mutes the current microphone (hardware mute when it has one, otherwise input volume to zero)
    func setMicMuted(_ mute: Bool) {
        let dev = defaultInput
        var value: UInt32 = mute ? 1 : 0
        var addr = Self.address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeInput)
        var settable: DarwinBoolean = false
        if AudioObjectIsPropertySettable(dev, &addr, &settable) == noErr, settable.boolValue {
            AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
            softMuted = false
        } else {
            var vaddr = Self.address(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeInput)
            if mute {
                savedInputVolume = Self.get(dev, kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeInput, Float32(1))
                var zero: Float32 = 0
                AudioObjectSetPropertyData(dev, &vaddr, 0, nil, UInt32(MemoryLayout<Float32>.size), &zero)
            } else {
                var v = max(savedInputVolume, 0.5)
                AudioObjectSetPropertyData(dev, &vaddr, 0, nil, UInt32(MemoryLayout<Float32>.size), &v)
            }
            softMuted = mute
        }
        refresh()
        micMuted = mute
        onMicChange(mute)
    }

    // MARK: Apps playing sound

    private var processByBundle: [String: AudioObjectID] = [:]

    func refreshApps() {
        guard #available(macOS 14.2, *) else { return }
        let system = AudioObjectID(kAudioObjectSystemObject)
        var found: [String: (AudioObjectID, Bool)] = [:]
        for obj in Self.array(system, kAudioHardwarePropertyProcessObjectList) {
            guard let bundle = Self.string(obj, kAudioProcessPropertyBundleID), !bundle.isEmpty,
                  bundle != Bundle.main.bundleIdentifier else { continue }
            let playing = Self.get(obj, kAudioProcessPropertyIsRunningOutput, kAudioObjectPropertyScopeGlobal, UInt32(0)) != 0
            // Helper processes (e.g. "com.google.Chrome.helper") count as their app
            let appID = Self.appBundle(for: bundle)
            if let existing = found[appID], existing.1 && !playing { continue }
            found[appID] = (obj, playing)
        }
        processByBundle = found.mapValues { $0.0 }
        let saved = AppSettings.shared.data.tools.appVolumes
        var list: [AppAudio] = []
        for (id, info) in found where info.1 || saved[id] != nil {
            let app = NSRunningApplication.runningApplications(withBundleIdentifier: id).first
            list.append(AppAudio(bundleID: id, name: app?.localizedName ?? id.components(separatedBy: ".").last ?? id,
                                 icon: app?.icon, playing: info.1))
        }
        let sorted = list.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if sorted != apps { apps = sorted }
        syncTaps()
    }

    private static func appBundle(for bundle: String) -> String {
        if NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first?.activationPolicy == .regular { return bundle }
        var parts = bundle.components(separatedBy: ".")
        while parts.count > 2 {
            parts.removeLast()
            let candidate = parts.joined(separator: ".")
            if NSRunningApplication.runningApplications(withBundleIdentifier: candidate).first != nil { return candidate }
        }
        return bundle
    }

    // MARK: Per-app volume (macOS 14.2+ process taps)

    private var taps: [String: AnyObject] = [:]

    func volume(for bundle: String) -> Double { AppSettings.shared.data.tools.appVolumes[bundle] ?? 1 }

    func setVolume(_ v: Double, for bundle: String) {
        let value = (abs(v - 1) < 0.03) ? 1 : v
        if value == 1 { AppSettings.shared.data.tools.appVolumes[bundle] = nil }
        else { AppSettings.shared.data.tools.appVolumes[bundle] = value }
        if #available(macOS 14.2, *), let tap = taps[bundle] as? AppTap { tap.gain = Float(value) }
        syncTaps()
    }

    /// Keeps one tap per app whose volume isn't 100%
    private func syncTaps() {
        guard #available(macOS 14.2, *) else { return }
        let wanted = AppSettings.shared.data.tools.appVolumes
        for (bundle, tap) in taps where wanted[bundle] == nil || processByBundle[bundle] != (tap as? AppTap)?.process {
            (tap as? AppTap)?.stop()
            taps[bundle] = nil
        }
        guard let output = outputs.first(where: { $0.id == defaultOutput }) else { return }
        for (bundle, gain) in wanted where taps[bundle] == nil {
            guard let process = processByBundle[bundle] else { continue }
            do {
                let tap = try AppTap(process: process, outputUID: output.uid, gain: Float(gain))
                taps[bundle] = tap
                mixerMessage = nil
            } catch {
                mixerMessage = "Allow “System Audio Recording” for Console Mode in System Settings → Privacy & Security to change app volumes."
            }
        }
    }

    private func rebuildTaps() {
        guard #available(macOS 14.2, *) else { return }
        for (_, tap) in taps { (tap as? AppTap)?.stop() }
        taps.removeAll()
        syncTaps()
    }

    func stopAll() {
        guard #available(macOS 14.2, *) else { return }
        for (_, tap) in taps { (tap as? AppTap)?.stop() }
        taps.removeAll()
    }
}

/// Mutes one app's audio at the source and plays it back through the current output at a different volume
@available(macOS 14.2, *)
final class AppTap {
    let process: AudioObjectID
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let gainBox = UnsafeMutablePointer<Float>.allocate(capacity: 1)
    var gain: Float {
        get { gainBox.pointee }
        set { gainBox.pointee = newValue }
    }

    struct Failure: Error {}

    init(process: AudioObjectID, outputUID: String, gain: Float) throws {
        self.process = process
        gainBox.pointee = gain
        let desc = CATapDescription(stereoMixdownOfProcesses: [process])
        desc.uuid = UUID()
        desc.muteBehavior = .mutedWhenTapped
        desc.isPrivate = true
        guard AudioHardwareCreateProcessTap(desc, &tapID) == noErr else { throw Failure() }
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Console Mode Mixer",
            kAudioAggregateDeviceUIDKey: "ConsoleMode-\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: desc.uuid.uuidString]],
        ]
        guard AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID) == noErr else {
            AudioHardwareDestroyProcessTap(tapID)
            throw Failure()
        }
        let box = gainBox
        let status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, nil) { _, input, _, output, _ in
            let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            let outs = UnsafeMutableAudioBufferListPointer(output)
            let g = box.pointee
            for (i, out) in outs.enumerated() {
                guard let dst = out.mData?.assumingMemoryBound(to: Float.self) else { continue }
                let dstCount = Int(out.mDataByteSize) / MemoryLayout<Float>.size
                guard !ins.isEmpty, let src = ins[min(i, ins.count - 1)].mData?.assumingMemoryBound(to: Float.self) else {
                    memset(dst, 0, Int(out.mDataByteSize)); continue
                }
                let srcCount = Int(ins[min(i, ins.count - 1)].mDataByteSize) / MemoryLayout<Float>.size
                let n = min(dstCount, srcCount)
                for j in 0..<n { dst[j] = max(-1, min(1, src[j] * g)) }
                if dstCount > n { for j in n..<dstCount { dst[j] = 0 } }
            }
        }
        guard status == noErr, let procID, AudioDeviceStart(aggregateID, procID) == noErr else {
            stop()
            throw Failure()
        }
    }

    func stop() {
        if let procID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
            self.procID = nil
        }
        if aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregateID); aggregateID = AudioObjectID(kAudioObjectUnknown) }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID); tapID = AudioObjectID(kAudioObjectUnknown) }
    }

    deinit {
        stop()
        gainBox.deallocate()
    }
}
