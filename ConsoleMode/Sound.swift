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
        // Icons don't count, so the list only redraws when something real changes
        static func == (a: AppAudio, b: AppAudio) -> Bool { a.bundleID == b.bundleID && a.name == b.name && a.playing == b.playing }
        func hash(into h: inout Hasher) { h.combine(bundleID) }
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

    /// A mic muted by turning its volume down would stay at zero after quitting; turn it back up
    func restoreMicOnQuit() { if softMuted { setMicMuted(false) } }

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

    private var processByBundle: [String: [AudioObjectID]] = [:]
    private var playingByBundle: Set<String> = []
    /// Apps whose volume couldn't be changed; not retried until the slider moves again
    private var failed: Set<String> = []
    private var playingStreak: [String: Int] = [:]

    /// The Sound settings page is open (it lists apps playing sound)
    var paneOpen = false { didSet { if paneOpen { refreshApps() } } }
    private let scanQueue = DispatchQueue(label: "consolemode.sound", qos: .utility)
    private var scanBusy = false

    /// Looks at which apps are playing — only while the Sound page is open or an app's volume is changed,
    /// and in the background
    func refreshApps() {
        guard #available(macOS 14.2, *) else { return }
        guard paneOpen || !AppSettings.shared.data.tools.appVolumes.isEmpty || !taps.isEmpty, !scanBusy else { return }
        scanBusy = true
        scanQueue.async { [weak self] in
            let system = AudioObjectID(kAudioObjectSystemObject)
            var found: [String: ([AudioObjectID], Bool)] = [:]
            for obj in Self.array(system, kAudioHardwarePropertyProcessObjectList) {
                guard let bundle = Self.string(obj, kAudioProcessPropertyBundleID), !bundle.isEmpty,
                      bundle != Bundle.main.bundleIdentifier else { continue }
                let playing = Self.get(obj, kAudioProcessPropertyIsRunningOutput, kAudioObjectPropertyScopeGlobal, UInt32(0)) != 0
                // Helper processes (e.g. "com.google.Chrome.helper") count as their app
                let appID = Self.appBundle(for: bundle)
                var entry = found[appID] ?? ([], false)
                entry.0.append(obj)
                entry.1 = entry.1 || playing
                found[appID] = entry
            }
            DispatchQueue.main.async { self?.scanBusy = false; self?.applyApps(found) }
        }
    }

    private func applyApps(_ found: [String: ([AudioObjectID], Bool)]) {
        processByBundle = found.mapValues { $0.0.sorted() }
        playingByBundle = Set(found.filter { $0.value.1 }.map(\.key))
        checkSilentTaps()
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
        failed.remove(bundle)
        if #available(macOS 14.2, *), let tap = taps[bundle] as? AppTap { tap.gain = Float(value) }
        syncTaps()
    }

    /// Keeps one tap per app whose volume isn't 100%
    private func syncTaps() {
        guard #available(macOS 14.2, *) else { return }
        let wanted = AppSettings.shared.data.tools.appVolumes
        for (bundle, tap) in taps where wanted[bundle] == nil || processByBundle[bundle] != (tap as? AppTap)?.processes {
            (tap as? AppTap)?.stop()
            taps[bundle] = nil
        }
        guard let output = outputs.first(where: { $0.id == defaultOutput }) else { return }
        for (bundle, gain) in wanted where taps[bundle] == nil && !failed.contains(bundle) {
            guard let processes = processByBundle[bundle], !processes.isEmpty else { continue }
            do {
                let tap = try AppTap(processes: processes, outputUID: output.uid, gain: Float(gain))
                taps[bundle] = tap
                mixerMessage = nil
            } catch {
                failed.insert(bundle)
                mixerMessage = "Couldn't change that app's volume. Allow “System Audio Recording” for Console Mode in System Settings → Privacy & Security, then move the slider again."
            }
        }
    }

    /// If an app is playing but nothing reaches us (permission missing), its sound would be lost. Put it back.
    private func checkSilentTaps() {
        guard #available(macOS 14.2, *) else { return }
        for b in playingStreak.keys where !playingByBundle.contains(b) { playingStreak[b] = nil }
        for b in playingByBundle { playingStreak[b, default: 0] += 1 }
        for (bundle, any) in taps {
            // Only judge a new tap, after the app has been playing for a few seconds
            guard let tap = any as? AppTap, tap.age > 4, tap.age < 30, (playingStreak[bundle] ?? 0) >= 2 else { continue }
            if tap.heardSound { continue }
            tap.stop()
            taps[bundle] = nil
            failed.insert(bundle)
            mixerMessage = "Allow “System Audio Recording” for Console Mode in System Settings → Privacy & Security to change app volumes, then move the slider again."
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
    let processes: [AudioObjectID]
    private let created = Date()
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    /// [0] = gain, [1] = 1 once any non-silent audio has come through
    private let shared = UnsafeMutablePointer<Float>.allocate(capacity: 2)
    var gain: Float {
        get { shared[0] }
        set { shared[0] = newValue }
    }
    var heardSound: Bool { shared[1] > 0 }
    var age: TimeInterval { Date().timeIntervalSince(created) }

    struct Failure: Error {}

    init(processes: [AudioObjectID], outputUID: String, gain: Float) throws {
        self.processes = processes
        shared[0] = gain
        shared[1] = 0
        let desc = CATapDescription(stereoMixdownOfProcesses: processes)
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
        let box = shared
        let status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, nil) { _, input, _, output, _ in
            let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            let outs = UnsafeMutableAudioBufferListPointer(output)
            let g = box[0]
            // The tap is the last input stream (a headset's own mic comes first); stereo, interleaved
            guard let tapBuf = ins.last, let src = tapBuf.mData?.assumingMemoryBound(to: Float.self) else {
                for out in outs { if let d = out.mData { memset(d, 0, Int(out.mDataByteSize)) } }
                return
            }
            let srcCh = max(1, Int(tapBuf.mNumberChannels))
            let srcFrames = Int(tapBuf.mDataByteSize) / (MemoryLayout<Float>.size * srcCh)
            var channel = 0
            var loud = false
            for out in outs {
                let ch = max(1, Int(out.mNumberChannels))
                defer { channel += ch }
                guard let dst = out.mData?.assumingMemoryBound(to: Float.self) else { continue }
                let frames = Int(out.mDataByteSize) / (MemoryLayout<Float>.size * ch)
                let n = min(frames, srcFrames)
                for f in 0..<n {
                    for c in 0..<ch {
                        let v = src[f * srcCh + min(channel + c, srcCh - 1)]
                        if v != 0 { loud = true }
                        dst[f * ch + c] = max(-1, min(1, v * g))
                    }
                }
                if frames > n { memset(dst + n * ch, 0, (frames - n) * ch * MemoryLayout<Float>.size) }
            }
            if loud { box[1] = 1 }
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
        shared.deallocate()
    }
}
