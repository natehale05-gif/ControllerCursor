import AppKit
import AVFoundation
import CoreImage
import CoreMediaIO
import SwiftUI

/// Records polished app demos from an iPhone or iPad plugged in with a cable: device frame, background,
/// your camera in a bubble, microphone narration, layouts you can switch while recording, zoom,
/// screenshots, and export sizes for the App Store, YouTube and social
final class Studio: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    static let shared = Studio()

    enum Layout: String, CaseIterable, Identifiable { case device, both, camera; var id: String { rawValue } }
    enum Preset: String, CaseIterable, Identifiable {
        case appStorePhone, appStorePad, landscape, vertical, square
        var id: String { rawValue }
        var title: String {
            switch self {
            case .appStorePhone: return "App Store iPhone (886×1920)"
            case .appStorePad: return "App Store iPad (1200×1600)"
            case .landscape: return "YouTube 1920×1080"
            case .vertical: return "Vertical 1080×1920"
            case .square: return "Square 1080×1080"
            }
        }
        var size: CGSize {
            switch self {
            case .appStorePhone: return CGSize(width: 886, height: 1920)
            case .appStorePad: return CGSize(width: 1200, height: 1600)
            case .landscape: return CGSize(width: 1920, height: 1080)
            case .vertical: return CGSize(width: 1080, height: 1920)
            case .square: return CGSize(width: 1080, height: 1080)
            }
        }
    }

    struct Source: Identifiable, Hashable { let id: String; let name: String }

    @Published var devices: [Source] = []
    @Published var cameras: [Source] = []
    @Published var deviceID: String? { didSet { if deviceID != oldValue { startDevice() } } }
    @Published var cameraID: String? { didSet { if cameraID != oldValue { startCamera() } } }
    @Published var layout: Layout = .device
    @Published var preset: Preset = .landscape
    @Published var showFrame = true
    @Published var background: Color = Color(red: 0.12, green: 0.14, blue: 0.22)
    @Published var gradient = true
    @Published var zoom: Double = 1
    @Published var useMic = true
    @Published private(set) var recording = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published var preview: CGImage?
    @Published var message: String?

    private var window: NSWindow?
    private let deviceSession = AVCaptureSession()
    private let cameraSession = AVCaptureSession()
    private let queue = DispatchQueue(label: "consolemode.studio", qos: .userInitiated)
    private let ctx = CIContext(options: [.cacheIntermediates: false])
    private var deviceFrame: CIImage?
    private var cameraFrame: CIImage?
    private var renderTimer: DispatchSourceTimer?
    private var writer: AVAssetWriter?
    private var videoIn: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var deviceAudioIn: AVAssetWriterInput?
    private var micAudioIn: AVAssetWriterInput?
    private var startTime: CMTime?
    private var recordStart = Date()
    private var outputURL: URL?
    private var frameCount: Int64 = 0
    private var shownZoom: Double = 1

    // MARK: Window

    func open() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 680),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            w.title = "Studio"
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: StudioView(studio: self))
            w.center()
            window = w
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
                self?.shutDown()
            }
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        allowPhoneCapture()
        refreshSources()
        startRendering()
        NotificationCenter.default.addObserver(forName: .AVCaptureDeviceWasConnected, object: nil, queue: .main) { [weak self] _ in self?.refreshSources() }
        NotificationCenter.default.addObserver(forName: .AVCaptureDeviceWasDisconnected, object: nil, queue: .main) { [weak self] _ in self?.refreshSources() }
    }

    private func shutDown() {
        if recording { stopRecording() }
        renderTimer?.cancel()
        renderTimer = nil
        queue.async { [weak self] in
            self?.deviceSession.stopRunning()
            self?.cameraSession.stopRunning()
        }
    }

    // MARK: Sources

    /// iPhones and iPads only show up as cameras once this is turned on
    private func allowPhoneCapture() {
        var prop = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyAllowScreenCaptureDevices),
                                             mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                             mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var allow: UInt32 = 1
        CMIOObjectSetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &prop, 0, nil, UInt32(MemoryLayout<UInt32>.size), &allow)
    }

    func refreshSources() {
        let externalType: AVCaptureDevice.DeviceType
        if #available(macOS 14.0, *) { externalType = .external } else { externalType = .externalUnknown }
        let muxed = AVCaptureDevice.DiscoverySession(deviceTypes: [externalType], mediaType: .muxed, position: .unspecified).devices
        devices = muxed.map { Source(id: $0.uniqueID, name: $0.localizedName) }
        var camTypes: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, externalType]
        if #available(macOS 14.0, *) { camTypes.append(.continuityCamera) }
        cameras = AVCaptureDevice.DiscoverySession(deviceTypes: camTypes, mediaType: .video, position: .unspecified).devices
            .map { Source(id: $0.uniqueID, name: $0.localizedName) }
        if deviceID == nil || !devices.contains(where: { $0.id == deviceID }) { deviceID = devices.first?.id }
        if devices.isEmpty { message = "Plug in an iPhone or iPad with a cable, unlock it and tap Trust. It can take a few seconds to show up." }
        else { message = nil }
    }

    private func startDevice() {
        guard let id = deviceID, let dev = AVCaptureDevice(uniqueID: id) else { deviceFrame = nil; return }
        queue.async { [weak self] in
            guard let self else { return }
            let s = self.deviceSession
            s.stopRunning()
            s.beginConfiguration()
            s.inputs.forEach { s.removeInput($0) }
            s.outputs.forEach { s.removeOutput($0) }
            if let input = try? AVCaptureDeviceInput(device: dev), s.canAddInput(input) { s.addInput(input) }
            let v = AVCaptureVideoDataOutput()
            v.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            v.alwaysDiscardsLateVideoFrames = true
            v.setSampleBufferDelegate(self, queue: self.queue)
            if s.canAddOutput(v) { s.addOutput(v) }
            let a = AVCaptureAudioDataOutput()
            a.setSampleBufferDelegate(self, queue: self.queue)
            if s.canAddOutput(a) { s.addOutput(a) }
            s.commitConfiguration()
            s.startRunning()
        }
    }

    private func startCamera() {
        AVCaptureDevice.requestAccess(for: .video) { _ in }
        AVCaptureDevice.requestAccess(for: .audio) { _ in }
        queue.async { [weak self] in
            guard let self else { return }
            let s = self.cameraSession
            s.stopRunning()
            s.beginConfiguration()
            s.inputs.forEach { s.removeInput($0) }
            s.outputs.forEach { s.removeOutput($0) }
            if let id = self.cameraID, let cam = AVCaptureDevice(uniqueID: id),
               let input = try? AVCaptureDeviceInput(device: cam), s.canAddInput(input) {
                s.addInput(input)
                let v = AVCaptureVideoDataOutput()
                v.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                v.alwaysDiscardsLateVideoFrames = true
                v.setSampleBufferDelegate(self, queue: self.queue)
                if s.canAddOutput(v) { s.addOutput(v) }
            } else {
                self.cameraFrame = nil
            }
            // Narration from the Mac's microphone
            if let mic = AVCaptureDevice.default(for: .audio), let input = try? AVCaptureDeviceInput(device: mic), s.canAddInput(input) {
                s.addInput(input)
                let a = AVCaptureAudioDataOutput()
                a.setSampleBufferDelegate(self, queue: self.queue)
                if s.canAddOutput(a) { s.addOutput(a) }
            }
            s.commitConfiguration()
            s.startRunning()
        }
    }

    // MARK: Frames in

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output is AVCaptureVideoDataOutput, let px = CMSampleBufferGetImageBuffer(sample) {
            let img = CIImage(cvPixelBuffer: px)
            if deviceSession.outputs.contains(output) { deviceFrame = img } else { cameraFrame = img }
            return
        }
        guard output is AVCaptureAudioDataOutput, recording, let start = startTime else { return }
        let fromDevice = deviceSession.outputs.contains(output)
        let input = fromDevice ? deviceAudioIn : (useMic ? micAudioIn : nil)
        guard let input, input.isReadyForMoreMediaData,
              CMSampleBufferGetPresentationTimeStamp(sample) >= start else { return }
        input.append(sample)
    }

    // MARK: Compositing

    private func startRendering() {
        guard renderTimer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: 1.0 / 30)
        t.setEventHandler { [weak self] in self?.renderFrame() }
        t.resume()
        renderTimer = t
    }

    /// Builds one finished frame: background, framed device, camera bubble, zoom
    private func composed(size: CGSize) -> CIImage {
        let rect = CGRect(origin: .zero, size: size)
        var bg: CIImage
        let base = CIColor(cgColor: NSColor(background).usingColorSpace(.sRGB)?.cgColor ?? CGColor(gray: 0.1, alpha: 1))
        if gradient {
            let top = CIColor(red: min(1, base.red * 1.6 + 0.05), green: min(1, base.green * 1.6 + 0.05), blue: min(1, base.blue * 1.6 + 0.05))
            bg = CIFilter(name: "CILinearGradient", parameters: [
                "inputPoint0": CIVector(x: 0, y: size.height), "inputPoint1": CIVector(x: size.width, y: 0),
                "inputColor0": top, "inputColor1": base])!.outputImage!.cropped(to: rect)
        } else {
            bg = CIImage(color: base).cropped(to: rect)
        }
        let layout = self.layout
        var out = bg
        let margin = min(size.width, size.height) * 0.07

        if layout != .camera, let dev = deviceFrame {
            // Device fits the canvas (beside the camera in "both" on wide canvases)
            var area = rect.insetBy(dx: margin, dy: margin)
            if layout == .both, size.width > size.height { area.size.width = area.width * 0.62 }
            let k = min(area.width / dev.extent.width, area.height / dev.extent.height)
            let w = dev.extent.width * k, h = dev.extent.height * k
            let origin = CGPoint(x: area.midX - w / 2, y: area.midY - h / 2)
            let screen = dev.transformed(by: CGAffineTransform(scaleX: k, y: k)).transformed(by: CGAffineTransform(translationX: origin.x, y: origin.y))
            let screenRect = CGRect(origin: origin, size: CGSize(width: w, height: h))
            let radius = min(w, h) * 0.09
            if showFrame {
                // A simple dark bezel with rounded corners and a soft shadow
                let bezel = screenRect.insetBy(dx: -w * 0.035, dy: -w * 0.035)
                let shadow = Self.roundedRect(bezel.offsetBy(dx: 0, dy: -margin * 0.15), radius: radius * 1.35, color: CIColor(red: 0, green: 0, blue: 0, alpha: 0.45))
                    .applyingGaussianBlur(sigma: margin * 0.25)
                out = shadow.composited(over: out)
                out = Self.roundedRect(bezel, radius: radius * 1.35, color: CIColor(red: 0.07, green: 0.07, blue: 0.08)).composited(over: out)
            }
            out = Self.clip(screen, to: screenRect, radius: radius).composited(over: out)
        }
        if let cam = cameraFrame, layout != .device {
            let mirrored = cam.transformed(by: CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -cam.extent.width, y: 0))
            let d: CGFloat
            let center: CGPoint
            if layout == .camera {
                let k = max(size.width / mirrored.extent.width, size.height / mirrored.extent.height)
                out = mirrored.transformed(by: CGAffineTransform(scaleX: k, y: k)).cropped(to: rect).composited(over: out)
                d = 0; center = .zero
            } else if size.width > size.height {
                d = min(size.height * 0.5, size.width * 0.28); center = CGPoint(x: size.width - margin - d / 2, y: size.height / 2)
            } else {
                d = size.width * 0.3; center = CGPoint(x: margin + d / 2, y: margin + d / 2)
            }
            if d > 0 {
                let side = min(mirrored.extent.width, mirrored.extent.height)
                let square = mirrored.cropped(to: CGRect(x: (mirrored.extent.width - side) / 2, y: (mirrored.extent.height - side) / 2, width: side, height: side))
                let k = d / side
                let placed = square.transformed(by: CGAffineTransform(translationX: -square.extent.minX, y: -square.extent.minY))
                    .transformed(by: CGAffineTransform(scaleX: k, y: k))
                    .transformed(by: CGAffineTransform(translationX: center.x - d / 2, y: center.y - d / 2))
                let bubble = CGRect(x: center.x - d / 2, y: center.y - d / 2, width: d, height: d)
                out = Self.roundedRect(bubble.insetBy(dx: -4, dy: -4), radius: d / 2 + 4, color: CIColor(red: 1, green: 1, blue: 1, alpha: 0.9)).composited(over: out)
                out = Self.clip(placed, to: bubble, radius: d / 2).composited(over: out)
            }
        }
        // Smooth zoom toward the centre
        shownZoom += (zoom - shownZoom) * 0.15
        if shownZoom > 1.01 {
            let z = CGFloat(shownZoom)
            out = out.transformed(by: CGAffineTransform(translationX: -size.width / 2, y: -size.height / 2)
                .concatenating(CGAffineTransform(scaleX: z, y: z))
                .concatenating(CGAffineTransform(translationX: size.width / 2, y: size.height / 2)))
        }
        return out.cropped(to: rect)
    }

    private static func roundedRect(_ r: CGRect, radius: CGFloat, color: CIColor) -> CIImage {
        let f = CIFilter(name: "CIRoundedRectangleGenerator", parameters: [
            "inputExtent": CIVector(cgRect: r), "inputRadius": radius, "inputColor": color])
        return f?.outputImage ?? CIImage(color: color).cropped(to: r)
    }

    private static func clip(_ img: CIImage, to r: CGRect, radius: CGFloat) -> CIImage {
        let mask = roundedRect(r, radius: radius, color: CIColor(red: 1, green: 1, blue: 1))
        return img.applyingFilter("CIBlendWithAlphaMask", parameters: [
            kCIInputBackgroundImageKey: CIImage.empty(), kCIInputMaskImageKey: mask])
    }

    private func renderFrame() {
        let size = preset.size
        let frame = composed(size: size)
        // Preview at a smaller size
        let pk = min(1, 900 / max(size.width, size.height))
        let small = frame.transformed(by: CGAffineTransform(scaleX: pk, y: pk))
        if let cg = ctx.createCGImage(small, from: CGRect(x: 0, y: 0, width: size.width * pk, height: size.height * pk)) {
            DispatchQueue.main.async { self.preview = cg }
        }
        guard recording, let adaptor, let videoIn, videoIn.isReadyForMoreMediaData, let pool = adaptor.pixelBufferPool else { return }
        var px: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &px)
        guard let px else { return }
        ctx.render(frame, to: px)
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        if startTime == nil {
            startTime = now
            writer?.startSession(atSourceTime: now)
        }
        adaptor.append(px, withPresentationTime: now)
        frameCount += 1
        if frameCount % 15 == 0 { DispatchQueue.main.async { self.elapsed = Date().timeIntervalSince(self.recordStart) } }
    }

    // MARK: Recording

    func toggleRecording() { recording ? stopRecording() : startRecording() }

    func startRecording() {
        let size = preset.size
        let folder = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let url = folder.appendingPathComponent("Studio Recording \(f.string(from: Date())).mov")
        queue.async { [weak self] in
            guard let self, let w = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return }
            let v = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height)])
            v.expectsMediaDataInRealTime = true
            let a = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: v, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Int(size.width), kCVPixelBufferHeightKey as String: Int(size.height)])
            if w.canAdd(v) { w.add(v) }
            let audioSettings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: 2, AVSampleRateKey: 48_000, AVEncoderBitRateKey: 160_000]
            let dIn = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            dIn.expectsMediaDataInRealTime = true
            if w.canAdd(dIn) { w.add(dIn) }
            let mIn = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            mIn.expectsMediaDataInRealTime = true
            if w.canAdd(mIn) { w.add(mIn) }
            guard w.startWriting() else { DispatchQueue.main.async { self.message = "Couldn't start recording" }; return }
            self.writer = w; self.videoIn = v; self.adaptor = a; self.deviceAudioIn = dIn; self.micAudioIn = mIn
            self.startTime = nil
            self.frameCount = 0
            self.outputURL = url
            DispatchQueue.main.async { self.recordStart = Date(); self.elapsed = 0; self.recording = true }
        }
    }

    func stopRecording() {
        recording = false
        queue.async { [weak self] in
            guard let self, let w = self.writer else { return }
            self.videoIn?.markAsFinished(); self.deviceAudioIn?.markAsFinished(); self.micAudioIn?.markAsFinished()
            let url = self.outputURL
            w.finishWriting {
                DispatchQueue.main.async {
                    guard let url else { return }
                    _ = DynamicIsland.shared.show("Recording saved", symbol: "film.fill", tint: .systemRed, duration: 3)
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
            self.writer = nil; self.videoIn = nil; self.adaptor = nil
        }
    }

    /// Opens the last recording in QuickTime Player to trim it (Edit → Trim)
    func trimLast() {
        guard let url = outputURL, let qt = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.QuickTimePlayerX") else { return }
        NSWorkspace.shared.open([url], withApplicationAt: qt, configuration: NSWorkspace.OpenConfiguration())
    }

    /// Saves the current frame as a PNG at the export size
    func screenshot() {
        let size = preset.size
        queue.async { [weak self] in
            guard let self else { return }
            let frame = self.composed(size: size)
            let folder = Optimizer.screenshotFolder
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
            let url = folder.appendingPathComponent("Studio Screenshot \(f.string(from: Date())).png")
            try? self.ctx.writePNGRepresentation(of: frame, to: url, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
            DispatchQueue.main.async {
                _ = DynamicIsland.shared.show("Screenshot saved", symbol: "camera.fill", tint: .systemBlue, duration: 2)
                ClipboardManager.shared.addCapture(url)
            }
        }
    }
}

// MARK: - Window content

struct StudioView: View {
    @ObservedObject var studio: Studio

    var body: some View {
        HStack(spacing: 0) {
            ZStack {
                Color.black
                if let p = studio.preview {
                    Image(decorative: p, scale: 1).resizable().scaledToFit().padding(20)
                }
                if let m = studio.message {
                    Text(m).multilineTextAlignment(.center).foregroundStyle(.white.opacity(0.8)).padding(40)
                        .frame(maxWidth: 420)
                }
                if studio.recording {
                    VStack {
                        HStack {
                            Circle().fill(.red).frame(width: 10, height: 10)
                            Text(String(format: "%d:%02d", Int(studio.elapsed) / 60, Int(studio.elapsed) % 60)).monospacedDigit()
                        }
                        .padding(8).background(Capsule().fill(.black.opacity(0.6)))
                        Spacer()
                    }
                    .padding(16).foregroundStyle(.white)
                }
            }
            Form {
                Section("Sources") {
                    Picker("Device", selection: $studio.deviceID) {
                        Text("None").tag(String?.none)
                        ForEach(studio.devices) { Text($0.name).tag(String?.some($0.id)) }
                    }
                    Picker("Camera", selection: $studio.cameraID) {
                        Text("None").tag(String?.none)
                        ForEach(studio.cameras) { Text($0.name).tag(String?.some($0.id)) }
                    }
                    Toggle("Record my microphone", isOn: $studio.useMic)
                    Button("Look for Devices") { studio.refreshSources() }
                }
                Section("Layout") {
                    Picker("Show", selection: $studio.layout) {
                        Text("Device").tag(Studio.Layout.device)
                        Text("Both").tag(Studio.Layout.both)
                        Text("Camera").tag(Studio.Layout.camera)
                    }
                    .pickerStyle(.segmented)
                    Toggle("Device frame", isOn: $studio.showFrame)
                    LabeledContent("Zoom") { Slider(value: $studio.zoom, in: 1...2.5) }
                }
                Section("Background") {
                    ColorPicker("Color", selection: $studio.background, supportsOpacity: false)
                    Toggle("Gradient", isOn: $studio.gradient)
                }
                Section("Export") {
                    Picker("Size", selection: $studio.preset) {
                        ForEach(Studio.Preset.allCases) { Text($0.title).tag($0) }
                    }
                    .disabled(studio.recording)
                }
                Section {
                    Button(studio.recording ? "Stop Recording" : "Start Recording") { studio.toggleRecording() }
                        .keyboardShortcut("r", modifiers: [.command])
                        .tint(studio.recording ? .red : .accentColor)
                    Button("Take Screenshot") { studio.screenshot() }
                        .keyboardShortcut("s", modifiers: [.command, .shift])
                    Button("Trim Last Recording…") { studio.trimLast() }
                } footer: {
                    Text("Recordings go to Movies; screenshots hang on the clothesline. Switch layouts and zoom while recording. Trim in QuickTime Player (Edit → Trim).")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .frame(width: 320)
        }
        .frame(minWidth: 900, minHeight: 600)
    }
}
