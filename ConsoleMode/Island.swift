import AppKit
import AVFoundation
import EventKit
import SwiftUI

/// Dynamic Island around the MacBook notch: now playing, timers, calendar, downloads, charging,
/// mic, camera mirror, and Console Mode's own messages
final class DynamicIsland: ObservableObject {
    static let shared = DynamicIsland()

    struct NowPlaying: Equatable { var title: String; var artist: String; var playing: Bool; var app: String; var art: NSImage? }
    struct Flash: Equatable { var text: String; var symbol: String; var tint: NSColor; let id = UUID() }
    struct Event: Identifiable, Equatable { let id: String; let title: String; let start: Date; let color: NSColor }

    @Published var expanded = false { didSet { if expanded != oldValue { onPointerChange() } } }
    /// The pointer is on the notch: it grows a little to show it can be clicked
    @Published var hovering = false { didSet { if hovering != oldValue { onPointerChange() } } }
    /// Called when the pointer should hide behind the closed notch (or come back)
    var onPointerChange: () -> Void = {}
    /// Like the real notch, the closed island hides the pointer; once it's open the pointer is on top
    var hidesPointer: Bool { hovering && !expanded }
    @Published private(set) var nowPlaying: NowPlaying?
    @Published private(set) var flash: Flash?
    @Published private(set) var timerEnd: Date?
    @Published private(set) var events: [Event] = []
    @Published private(set) var downloading: String?
    @Published private(set) var lastDownload: URL?
    @Published private(set) var charging = false
    @Published private(set) var batteryPercent: Int?
    @Published var cameraOn = false
    @Published private(set) var now = Date()

    private var panel: NSPanel?
    private var timer: Timer?
    private var flashWork: DispatchWorkItem?
    private var collapseWork: DispatchWorkItem?
    private let store = EKEventStore()
    private var calendarAllowed = false
    private var knownDownloads: Set<String>?
    private var tick = 0
    private var tools: ToolSettings { AppSettings.shared.data.tools }

    /// The display with a notch (or the main display if the island is shown everywhere)
    var screen: NSScreen? {
        if let notched = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) { return notched }
        return tools.islandAllScreens ? NSScreen.screens.first : nil
    }

    var notchSize: CGSize {
        guard let s = screen else { return CGSize(width: 200, height: 32) }
        let h = max(s.safeAreaInsets.top, s.frame.maxY - s.visibleFrame.maxY, 24)
        if let l = s.auxiliaryTopLeftArea, let r = s.auxiliaryTopRightArea {
            return CGSize(width: s.frame.width - l.width - r.width, height: h)
        }
        return CGSize(width: 180, height: h)
    }

    // MARK: Lifecycle

    func start() {
        guard tools.islandEnabled, !suspended, screen != nil else { stop(); return }
        if panel == nil {
            let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)   // over the menu bar
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            p.hidesOnDeactivate = false
            p.acceptsMouseMovedEvents = true
            p.contentView = FirstClickHostingView(rootView: IslandView(island: self))
            panel = p
        }
        layout()
        panel?.orderFrontRegardless()
        timer?.invalidate()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        if tools.islandCalendar { requestCalendar() }
        if mouseMonitor == nil {
            mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in self?.mouseMoved() }
            localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] e in self?.mouseMoved(); return e }
        }
        refresh()
    }

    private var mouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var wasInside = false

    /// Expands when the pointer reaches the island; clicks elsewhere still reach the menu bar
    private func mouseMoved() {
        let inside = islandRect.insetBy(dx: -4, dy: -4).contains(NSEvent.mouseLocation)
        if let p = panel, p.ignoresMouseEvents == inside { p.ignoresMouseEvents = !inside }
        guard inside != wasInside else { return }
        wasInside = inside
        hover(inside)
    }

    /// Steps aside while something else (the teleprompter) uses the notch
    func suspend(_ on: Bool) {
        suspended = on
        if on { expanded = false; panel?.orderOut(nil) } else if tools.islandEnabled { start() }
    }
    private var suspended = false

    func stop() {
        timer?.invalidate()
        timer = nil
        panel?.orderOut(nil)
    }

    /// The panel stays at the expanded size so it can grow smoothly; SwiftUI draws only the island part
    func layout() {
        guard let s = screen, let p = panel else { panel?.orderOut(nil); return }
        let w: CGFloat = 640, h: CGFloat = 260
        p.setFrame(NSRect(x: s.frame.midX - w / 2, y: s.frame.maxY - h, width: w, height: h), display: true)
        p.ignoresMouseEvents = false
    }

    // MARK: Updates

    private func refresh() {
        // Redraw the clock only when something shows it
        if expanded || timerEnd != nil { now = Date() }
        tick += 1
        if let end = timerEnd, end <= now { timerEnd = nil; timerDone() }
        if tick % 2 == 0, tools.islandMedia { refreshNowPlaying() }
        if tick % 3 == 0, tools.islandDownloads { refreshDownloads() }
        if tick % 5 == 0 { refreshBattery() }
        if tick % 60 == 1, tools.islandCalendar, calendarAllowed { refreshCalendar() }
    }

    /// Where the island is on screen right now
    var islandRect: NSRect {
        guard let s = screen else { return .zero }
        let size = expanded ? CGSize(width: 600, height: 230)
            : CGSize(width: collapsedWidth + (hovering ? 24 : 0), height: collapsedHeight + (hovering ? 6 : 0))
        return NSRect(x: s.frame.midX - size.width / 2, y: s.frame.maxY - size.height, width: size.width, height: size.height)
    }

    var pointerInside: Bool { islandRect.contains(NSEvent.mouseLocation) }

    /// Wider than the notch when there's something to show on either side
    var collapsedWidth: CGFloat {
        let base = notchSize.width
        if let f = flash {
            let textWidth = (f.text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold)]).width
            return min(600, max(base, textWidth + 70))
        }
        // Only a running timer or download widens it, and only a little, so menu bar icons stay reachable
        return timerEnd != nil || downloading != nil ? base + 90 : base
    }

    /// A message drops down below the notch so it's never hidden behind it
    var collapsedHeight: CGFloat { notchSize.height + (flash != nil ? 34 : 0) }

    var hasActivity: Bool { flash != nil || timerEnd != nil || downloading != nil }

    // MARK: Hover

    func hover(_ inside: Bool) {
        collapseWork?.cancel()
        withAnimation(.spring(response: 0.3, dampingFraction: 0.75)) { hovering = inside }
        if inside {
            return
        } else {
            guard expanded else { return }
            let w = DispatchWorkItem { [weak self] in
                guard let self, !self.cameraOn else { return }
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { self.expanded = false }
            }
            collapseWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: w)
        }
    }

    func toggleExpanded() {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { expanded.toggle() }
        if !expanded { cameraOn = false }
    }

    /// Controller buttons while it's open
    func handle(_ button: PadButton) -> Bool {
        switch button {
        case .cross: Output.shared.media(.play)                     // play / pause
        case .l1, .left: Output.shared.media(.previous)                 // previous
        case .r1, .right: Output.shared.media(.next)                // next
        case .square: timerEnd == nil ? startTimer(minutes: 5) : stopTimer()
        case .triangle: cameraOn.toggle()
        case .circle, .ps, .options: toggleExpanded()
        default: return false
        }
        return true
    }

    // MARK: Messages

    /// Console Mode's own messages appear in the island instead of a separate popup
    func show(_ text: String, symbol: String, tint: NSColor, duration: TimeInterval) -> Bool {
        // Only when you're looking at that display
        guard tools.islandEnabled, tools.islandMessages, panel?.isVisible == true, let s = screen, NSScreen.withPointer == s else { return false }
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { flash = Flash(text: text, symbol: symbol, tint: tint) }
        flashWork?.cancel()
        let w = DispatchWorkItem { [weak self] in withAnimation(.easeOut(duration: 0.25)) { self?.flash = nil } }
        flashWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: w)
        return true
    }

    // MARK: Timer

    func startTimer(minutes: Int) {
        timerEnd = Date().addingTimeInterval(TimeInterval(minutes * 60))
    }

    func stopTimer() { timerEnd = nil }

    private func timerDone() {
        NSSound(named: "Glass")?.play()
        _ = show("Timer done", symbol: "timer", tint: .systemOrange, duration: 6)
    }

    // MARK: Now playing (Music, Spotify)

    private var lastArtKey = ""

    private let scriptQueue = DispatchQueue(label: "consolemode.island.scripts", qos: .utility)
    private var scriptBusy = false

    /// Runs AppleScript in a separate process off the main thread, so a stuck Music or Spotify can't freeze anything
    private static func osascript(_ source: String) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", source]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: killer)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func refreshNowPlaying() {
        let apps = [("com.apple.Music", "Music"), ("com.spotify.client", "Spotify")]
            .filter { !NSRunningApplication.runningApplications(withBundleIdentifier: $0.0).isEmpty }
        guard !apps.isEmpty else { if nowPlaying != nil { nowPlaying = nil }; return }
        guard !scriptBusy else { return }
        scriptBusy = true
        let previous = nowPlaying
        scriptQueue.async { [weak self] in
            var found: NowPlaying?
            for (_, app) in apps {
                let src = """
                if application "\(app)" is running then
                    tell application "\(app)"
                        if player state is stopped then return ""
                        set s to "paused"
                        if player state is playing then set s to "playing"
                        return s & linefeed & (name of current track) & linefeed & (artist of current track)
                    end tell
                end if
                return ""
                """
                guard let out = Self.osascript(src), !out.isEmpty else { continue }
                let parts = out.components(separatedBy: "\n")
                guard parts.count >= 3 else { continue }
                var np = NowPlaying(title: parts[1], artist: parts[2], playing: parts[0] == "playing", app: app,
                                    art: previous?.title == parts[1] ? previous?.art : nil)
                if np.art == nil { np.art = Self.artwork(app) }
                if found == nil || (np.playing && found?.playing != true) { found = np }
            }
            DispatchQueue.main.async {
                self?.scriptBusy = false
                if found != self?.nowPlaying { self?.nowPlaying = found }
            }
        }
    }

    private static func artwork(_ app: String) -> NSImage? {
        if app == "Music" {
            let path = FileManager.default.temporaryDirectory.appendingPathComponent("cm-artwork").path
            let src = """
            if application "Music" is running then
                tell application "Music"
                    try
                        set d to raw data of artwork 1 of current track
                        set f to open for access (POSIX file "\(path)") with write permission
                        set eof f to 0
                        write d to f
                        close access f
                        return "ok"
                    end try
                end tell
            end if
            return ""
            """
            guard osascript(src) == "ok" else { return nil }
            return NSImage(contentsOfFile: path)
        }
        guard let s = osascript("if application \"Spotify\" is running then tell application \"Spotify\" to return artwork url of current track"),
              let url = URL(string: s), let data = try? Data(contentsOf: url) else { return nil }
        return NSImage(data: data)
    }

    // MARK: Calendar

    private func requestCalendar() {
        let done: (Bool, Error?) -> Void = { ok, _ in
            DispatchQueue.main.async { self.calendarAllowed = ok; if ok { self.refreshCalendar() } }
        }
        if #available(macOS 14.0, *) { store.requestFullAccessToEvents(completion: done) }
        else { store.requestAccess(to: .event, completion: done) }
    }

    private func refreshCalendar() {
        let start = Date(), end = Calendar.current.date(byAdding: .hour, value: 24, to: start)!
        let pred = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        events = store.events(matching: pred).filter { !$0.isAllDay }.prefix(3).map {
            Event(id: $0.eventIdentifier ?? UUID().uuidString, title: $0.title ?? "Event", start: $0.startDate,
                  color: $0.calendar?.color ?? .systemBlue)
        }
    }

    // MARK: Downloads

    private func refreshDownloads() {
        let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        scriptQueue.async { [weak self] in
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
            DispatchQueue.main.async { self?.applyDownloads(names, folder: folder) }
        }
    }

    private func applyDownloads(_ names: [String], folder: URL) {
        let partial = names.first { $0.hasSuffix(".crdownload") || $0.hasSuffix(".download") || $0.hasSuffix(".part") }
        downloading = partial.map { ($0 as NSString).deletingPathExtension }
        let finished = Set(names.filter { !$0.hasPrefix(".") && !$0.hasSuffix(".crdownload") && !$0.hasSuffix(".download") && !$0.hasSuffix(".part") })
        if let known = knownDownloads, let new = finished.subtracting(known).first {
            lastDownload = folder.appendingPathComponent(new)
            _ = show("Downloaded \(new)", symbol: "arrow.down.circle.fill", tint: .systemBlue, duration: 4)
        }
        knownDownloads = finished
    }

    // MARK: Battery

    private func refreshBattery() {
        guard let (pct, isCharging) = SystemControls.macBattery else { return }
        if isCharging, !charging { _ = show("Charging · \(pct)%", symbol: "bolt.fill", tint: .systemGreen, duration: 2.5) }
        charging = isCharging
        batteryPercent = pct
    }
}

// MARK: - View

struct IslandView: View {
    @ObservedObject var island: DynamicIsland
    @ObservedObject var sound = SoundManager.shared

    var body: some View {
        let n = island.notchSize
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                IslandShape(radius: island.expanded ? 28 : n.height * 0.45)
                    .fill(Color.black)
                if island.expanded { expandedContent.padding(.top, n.height + 4).transition(.opacity) }
                else {
                    VStack(spacing: 0) {
                        collapsedContent.frame(height: n.height)
                        if let f = island.flash {
                            HStack(spacing: 8) {
                                Image(systemName: f.symbol).foregroundStyle(Color(nsColor: f.tint))
                                Text(f.text).lineLimit(1)
                            }
                            .font(.system(size: 13, weight: .semibold))
                            .frame(height: 30)
                            .padding(.horizontal, 16)
                            .transition(.opacity)
                        }
                    }
                }
            }
            .frame(width: island.expanded ? 600 : island.collapsedWidth + (island.hovering ? 24 : 0),
                   height: island.expanded ? 230 : island.collapsedHeight + (island.hovering ? 6 : 0))
            .contentShape(Rectangle())
            .onTapGesture { if !island.expanded { island.toggleExpanded() } }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: island.hasActivity)
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: island.flash)
        .foregroundStyle(.white)
    }

    // Left and right of the notch
    private var collapsedContent: some View {
        HStack {
            Group {
                if let art = island.nowPlaying?.art, island.nowPlaying?.playing == true {
                    Image(nsImage: art).resizable().frame(width: 20, height: 20).cornerRadius(4)
                } else if island.timerEnd != nil { Image(systemName: "timer").foregroundStyle(.orange) }
                else if island.downloading != nil { Image(systemName: "arrow.down.circle").foregroundStyle(.blue) }
                else if sound.micMuted { Image(systemName: "mic.slash.fill").foregroundStyle(.red) }
            }
            .font(.system(size: 13, weight: .semibold))
            .frame(width: 60, alignment: .leading)
            .padding(.leading, 14)
            Spacer()
            Group {
                if let end = island.timerEnd { Text(timeLeft(end)).monospacedDigit().foregroundStyle(.orange) }
                else if island.nowPlaying?.playing == true { Waveform() }
                else if island.downloading != nil { ProgressView().controlSize(.mini).tint(.white) }
                else if sound.micMuted { Text("Muted").foregroundStyle(.red) }
            }
            .font(.system(size: 12, weight: .semibold))
            .frame(width: 70, alignment: .trailing)
            .padding(.trailing, 14)
        }
        .opacity(island.hasActivity ? 1 : 0)
    }

    private var expandedContent: some View {
        HStack(alignment: .top, spacing: 16) {
            // Now playing
            VStack(alignment: .leading, spacing: 8) {
                if let np = island.nowPlaying {
                    HStack(spacing: 10) {
                        Group {
                            if let art = np.art { Image(nsImage: art).resizable() }
                            else { RoundedRectangle(cornerRadius: 8).fill(.white.opacity(0.15)).overlay(Image(systemName: "music.note")) }
                        }
                        .frame(width: 54, height: 54).cornerRadius(8)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(np.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                            Text(np.artist).font(.system(size: 12)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                        }
                    }
                } else {
                    Text("Nothing playing").font(.system(size: 13)).foregroundStyle(.white.opacity(0.5)).frame(height: 54)
                }
                HStack(spacing: 22) {
                    button("backward.fill") { Output.shared.media(.previous) }
                    button(island.nowPlaying?.playing == true ? "pause.fill" : "play.fill", size: 20) { Output.shared.media(.play) }
                    button("forward.fill") { Output.shared.media(.next) }
                }
                .frame(maxWidth: .infinity)
            }
            .frame(width: 200)

            Divider().background(.white.opacity(0.2))

            // Calendar, timer, downloads
            VStack(alignment: .leading, spacing: 8) {
                if island.events.isEmpty {
                    Label(island.now.formatted(date: .abbreviated, time: .shortened), systemImage: "calendar")
                        .font(.system(size: 12)).foregroundStyle(.white.opacity(0.7))
                } else {
                    ForEach(island.events) { e in
                        HStack(spacing: 6) {
                            Capsule().fill(Color(nsColor: e.color)).frame(width: 3, height: 14)
                            Text(e.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                            Spacer()
                            Text(e.start, style: .time).font(.system(size: 11)).foregroundStyle(.white.opacity(0.6))
                        }
                    }
                }
                HStack(spacing: 6) {
                    Image(systemName: "timer").foregroundStyle(.orange)
                    if let end = island.timerEnd {
                        Text(timeLeft(end)).monospacedDigit().font(.system(size: 13, weight: .semibold))
                        Spacer()
                        Button("Stop") { island.stopTimer() }.buttonStyle(IslandPill())
                    } else {
                        ForEach([1, 5, 10, 25], id: \.self) { m in Button("\(m)m") { island.startTimer(minutes: m) }.buttonStyle(IslandPill()) }
                    }
                }
                if let d = island.downloading {
                    Label("Downloading \(d)", systemImage: "arrow.down.circle").font(.system(size: 11)).lineLimit(1)
                } else if let last = island.lastDownload {
                    Button { NSWorkspace.shared.activateFileViewerSelecting([last]) } label: {
                        Label(last.lastPathComponent, systemImage: "arrow.down.circle.fill").font(.system(size: 11)).lineLimit(1)
                    }.buttonStyle(.plain)
                }
                HStack(spacing: 8) {
                    if let b = island.batteryPercent {
                        Label("\(b)%", systemImage: island.charging ? "battery.100.bolt" : "battery.75").font(.system(size: 11))
                    }
                    if sound.micMuted { Label("Mic off", systemImage: "mic.slash.fill").font(.system(size: 11)).foregroundStyle(.red) }
                    Spacer()
                    Button { island.cameraOn.toggle() } label: { Image(systemName: island.cameraOn ? "video.slash.fill" : "video.fill") }
                        .buttonStyle(IslandPill()).help("Camera mirror")
                }
            }
            .frame(maxWidth: .infinity)

            if island.cameraOn {
                CameraPreview().frame(width: 140, height: 140).clipShape(RoundedRectangle(cornerRadius: 14))
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 14)
    }

    private func button(_ icon: String, size: CGFloat = 15, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).font(.system(size: size, weight: .semibold)) }.buttonStyle(.plain)
    }

    private func timeLeft(_ end: Date) -> String {
        let s = max(0, Int(end.timeIntervalSince(island.now)))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

struct IslandPill: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11, weight: .semibold))
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Capsule().fill(.white.opacity(configuration.isPressed ? 0.3 : 0.15)))
    }
}

/// Flat top that blends into the notch, rounded bottom corners
struct IslandShape: Shape {
    var radius: CGFloat
    var animatableData: CGFloat { get { radius } set { radius = newValue } }
    func path(in r: CGRect) -> Path {
        var p = Path()
        let rr = min(radius, r.height / 2, r.width / 2)
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - rr))
        p.addQuadCurve(to: CGPoint(x: r.maxX - rr, y: r.maxY), control: CGPoint(x: r.maxX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX + rr, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.minX, y: r.maxY - rr), control: CGPoint(x: r.minX, y: r.maxY))
        p.closeSubpath()
        return p
    }
}

struct Waveform: View {
    @State private var phase = false
    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<4) { i in
                Capsule().fill(Color.green)
                    .frame(width: 3, height: phase ? [10, 6, 12, 7][i] : [5, 11, 6, 10][i])
            }
        }
        .animation(.easeInOut(duration: 0.45).repeatForever(), value: phase)
        .onAppear { phase = true }
    }
}

/// Front camera mirror (asks for Camera permission the first time)
struct CameraPreview: NSViewRepresentable {
    final class PreviewView: NSView {
        let session = AVCaptureSession()
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            AVCaptureDevice.requestAccess(for: .video) { ok in
                guard ok, let dev = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: dev) else { return }
                DispatchQueue.main.async {
                    self.session.beginConfiguration()
                    if self.session.canAddInput(input) { self.session.addInput(input) }
                    self.session.commitConfiguration()
                    let layer = AVCaptureVideoPreviewLayer(session: self.session)
                    layer.videoGravity = .resizeAspectFill
                    layer.frame = self.bounds
                    layer.setAffineTransform(CGAffineTransform(scaleX: -1, y: 1))   // mirror
                    self.layer?.addSublayer(layer)
                    DispatchQueue.global().async { self.session.startRunning() }
                }
            }
        }
        required init?(coder: NSCoder) { fatalError() }
        override func layout() { super.layout(); layer?.sublayers?.forEach { $0.frame = bounds } }
        deinit { session.stopRunning() }
    }
    func makeNSView(context: Context) -> PreviewView { PreviewView(frame: .zero) }
    func updateNSView(_ nsView: PreviewView, context: Context) {}
    static func dismantleNSView(_ nsView: PreviewView, coordinator: ()) { nsView.session.stopRunning() }
}

/// Takes the first click even though Console Mode isn't the active app
final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
