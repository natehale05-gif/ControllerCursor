import AppKit
import AVFoundation
import CoreAudio
import AudioToolbox
import CoreLocation
import EventKit
import SwiftUI
import UniformTypeIdentifiers

/// Dynamic Island around the MacBook notch: now playing, volume, progress, timers, calendar, weather,
/// clipboard, a file shelf, quick toggles, camera mirror, and Console Mode's own messages
final class DynamicIsland: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = DynamicIsland()

    struct NowPlaying: Equatable {
        var title: String; var artist: String; var playing: Bool; var app: String; var art: NSImage?
        var position: Double?; var duration: Double?
        /// When the position was read, so the bar keeps moving between checks
        var sampled = Date()
        static func == (a: NowPlaying, b: NowPlaying) -> Bool {
            a.title == b.title && a.artist == b.artist && a.playing == b.playing && a.app == b.app && (a.art == nil) == (b.art == nil)
                && a.duration == b.duration && abs((a.position ?? 0) - (b.position ?? 0)) < 1.5
        }
    }
    struct Flash: Equatable { var text: String; var symbol: String; var tint: NSColor; let id = UUID() }
    struct Level: Equatable { var symbol: String; var value: Double?; let id = UUID() }
    struct Event: Identifiable, Equatable { let id: String; let title: String; let start: Date; let color: NSColor; let join: URL? }
    struct Weather: Equatable { let temp: Int; let high: Int; let low: Int; let symbol: String }

    @Published var expanded = false { didSet { if expanded != oldValue { onPointerChange() } } }
    /// The pointer is on the notch: it grows a little to show it can be clicked
    @Published var hovering = false { didSet { if hovering != oldValue { onPointerChange() } } }
    /// Files are being dragged over the notch
    @Published var dropping = false
    /// Called when the pointer should hide behind the closed notch (or come back)
    var onPointerChange: () -> Void = {}
    /// Like the real notch, the closed island hides the pointer; once it's open the pointer is on top
    var hidesPointer: Bool { hovering && !expanded && !dropping }

    @Published private(set) var nowPlaying: NowPlaying?
    @Published private(set) var flash: Flash?
    @Published private(set) var level: Level?
    @Published private(set) var timerEnd: Date?
    @Published private(set) var events: [Event] = []
    @Published private(set) var downloading: String?
    @Published private(set) var lastDownload: URL?
    @Published private(set) var charging = false
    @Published private(set) var batteryPercent: Int?
    @Published private(set) var weather: Weather?
    @Published private(set) var glow: Color = .clear
    @Published var shelf: [URL] = []
    @Published var cameraOn = false
    @Published private(set) var now = Date()
    /// A video site playing in the browser in front (title, browser) — set by the app delegate
    @Published var browserMedia: (title: String, app: String)? {
        didSet { if browserMedia?.title != oldValue?.title { objectWillChange.send() } }
    }

    /// Hooks into the rest of Console Mode
    var openClipboard: () -> Void = {}
    var showAppMenu: () -> Void = {}
    var wifiOn: Bool { SystemControls.wifiOn ?? false }
    var volume: Int { SystemControls.volume }
    var controllerBattery: () -> (Float, Bool)? = { nil }
    var progress: () -> (label: String, value: Double?)? = { nil }

    private var panel: NSPanel?
    private var timer: Timer?
    private var flashWork: DispatchWorkItem?
    private var levelWork: DispatchWorkItem?
    private var collapseWork: DispatchWorkItem?
    private let store = EKEventStore()
    private var calendarAllowed = false
    private var knownDownloads: Set<String>?
    private var tick = 0
    private let location = CLLocationManager()
    private var lastWeather = Date.distantPast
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

    static let expandedSize = CGSize(width: 660, height: 268)      // the most it ever needs (window size)
    /// The tray row (recents and shelf) only shows when there's something in it
    var hasTray: Bool { !shelf.isEmpty || !ClipboardManager.shared.items.isEmpty }
    var openSize: CGSize { CGSize(width: 660, height: notchSize.height + 8 + 168 + (hasTray ? 46 : 0)) }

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
            mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .leftMouseUp]) { [weak self] e in
                self?.mouseMoved(dragging: e.type == .leftMouseDragged, up: e.type == .leftMouseUp)
            }
            localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .scrollWheel, .leftMouseDragged, .leftMouseUp]) { [weak self] e in
                if e.type == .scrollWheel { self?.scrolled(e) } else { self?.mouseMoved(dragging: e.type == .leftMouseDragged, up: e.type == .leftMouseUp) }
                return e
            }
        }
        watchVolume()
        refresh()
    }

    private var mouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var wasInside = false
    private var dragChange = NSPasteboard(name: .drag).changeCount

    /// Grows when the pointer reaches the island; clicks elsewhere still reach the menu bar.
    /// Dragging files to the notch opens the drop targets.
    private func mouseMoved(dragging: Bool, up: Bool) {
        let pb = NSPasteboard(name: .drag)
        let fileDrag = dragging && pb.changeCount != dragChange
        if up { dragChange = pb.changeCount }
        // A press that wiggles a little (trackpad clicks do) or a window being dragged leaves the island as it was,
        // so a click on the island always lands, and a window dragged past it never gets caught
        if dragging && !fileDrag { return }
        let inside = (fileDrag ? islandRect.insetBy(dx: -40, dy: -40) : hitRect).contains(NSEvent.mouseLocation)
        if let p = panel, p.ignoresMouseEvents == inside { p.ignoresMouseEvents = !inside }
        // Only a real file drag that started just now (dragging a window leaves the drag pasteboard alone)
        if dragging, inside, !dropping, tools.islandShelf, pb.changeCount != dragChange {
            if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { dropping = true }
            }
        }
        if up || (!inside && dropping && !dragging) {
            if dropping { DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { withAnimation { self.dropping = false } } }
        }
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
        guard let s = screen, let p = panel else {
            expanded = false; hovering = false; wasInside = false
            panel?.orderOut(nil); return
        }
        let w = Self.expandedSize.width + 40, h = Self.expandedSize.height + 40
        p.setFrame(NSRect(x: s.frame.midX - w / 2, y: s.frame.maxY - h, width: w, height: h), display: true)
        p.ignoresMouseEvents = true
        expanded = false; hovering = false; wasInside = false
        if !suspended, tools.islandEnabled, !p.isVisible { p.orderFrontRegardless() }
    }

    // MARK: Updates

    private func refresh() {
        // Safety net: never keep catching clicks when the pointer isn't on the island
        if let p = panel, !p.ignoresMouseEvents, !pointerInside, !dropping, NSEvent.pressedMouseButtons == 0 {
            p.ignoresMouseEvents = true
            if wasInside { wasInside = false; hover(false) }
        }
        let showsClock = expanded || timerEnd != nil || nowPlaying?.playing == true
        if showsClock { now = Date() }
        if let end = timerEnd, end <= Date() { timerEnd = nil; timerDone() }
        tick += 1
        if tools.islandMedia, tick % (expanded ? 1 : 2) == 0 { refreshNowPlaying() }
        if tick % 3 == 0, tools.islandDownloads { refreshDownloads() }
        if tick % 5 == 0 { refreshBattery() }
        if tick % 60 == 1, tools.islandCalendar, calendarAllowed { refreshCalendar() }
        if expanded, tools.islandWeather, Date().timeIntervalSince(lastWeather) > 30 * 60 { refreshWeather() }
        if progress() != nil || lastProgress { lastProgress = progress() != nil; objectWillChange.send() }
    }
    private var lastProgress = false

    /// Where the island is on screen right now
    var islandRect: NSRect {
        guard let s = screen else { return .zero }
        let size = currentSize
        let w = size.width + flare * 2
        return NSRect(x: s.frame.midX - w / 2, y: s.frame.maxY - size.height, width: w, height: size.height)
    }

    var currentSize: CGSize {
        if expanded || dropping { return dropping && !expanded ? CGSize(width: 520, height: notchSize.height + 110) : openSize }
        return CGSize(width: collapsedWidth + (hovering ? 24 : 0), height: collapsedHeight + (hovering ? 6 : 0))
    }

    /// Where the island answers the pointer: a little past its edges, and always including the very top row of pixels
    var hitRect: NSRect { islandRect.insetBy(dx: -3, dy: -3) }
    var pointerInside: Bool { hitRect.contains(NSEvent.mouseLocation) }

    /// Size of the curves where the island meets the menu bar
    var flare: CGFloat { expanded || dropping ? 14 : (hovering || hasActivity ? 8 : 6) }

    /// Only a timer, download or job in progress widens it, and only a little, so menu bar icons stay reachable
    var collapsedWidth: CGFloat {
        let base = notchSize.width
        if let f = flash {
            let w = (f.text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold)]).width
            return min(600, max(base, w + 70))
        }
        if level != nil { return max(base, 300) }
        return timerEnd != nil || downloading != nil || progress() != nil ? base + 90 : base
    }

    /// Messages and volume drop down below the notch so they're never hidden behind it
    var collapsedHeight: CGFloat { notchSize.height + (flash != nil || level != nil ? 34 : 0) }

    var hasActivity: Bool { flash != nil || level != nil || timerEnd != nil || downloading != nil || progress() != nil }

    // MARK: Hover, scroll and swipe

    func hover(_ inside: Bool) {
        collapseWork?.cancel()
        if inside, !hovering, !expanded {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
        withAnimation(.spring(response: 0.3, dampingFraction: 0.75)) { hovering = inside }
        guard !inside, expanded else { return }
        let w = DispatchWorkItem { [weak self] in
            guard let self, !self.cameraOn else { return }
            withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { self.expanded = false }
        }
        collapseWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: w)
    }

    private var swipe: CGFloat = 0
    private var volumeScroll: CGFloat = 0

    /// Scroll over the notch to change the volume; swipe sideways to skip songs
    private func scrolled(_ e: NSEvent) {
        guard tools.islandGestures, pointerInside else { return }
        if e.phase == .began { swipe = 0; volumeScroll = 0 }
        if abs(e.scrollingDeltaX) > abs(e.scrollingDeltaY) {
            swipe += e.scrollingDeltaX
            if abs(swipe) > 60 {
                Output.shared.media(swipe < 0 ? .next : .previous)
                NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
                swipe = -10_000 * (swipe < 0 ? -1 : 1)   // one skip per swipe
            }
        } else {
            volumeScroll += e.scrollingDeltaY * (e.isDirectionInvertedFromDevice ? -1 : 1)
            let step: CGFloat = e.hasPreciseScrollingDeltas ? 12 : 1
            while abs(volumeScroll) >= step {
                SystemControls.setVolume(SystemControls.volume + (volumeScroll > 0 ? 3 : -3))
                volumeScroll -= volumeScroll > 0 ? step : -step
            }
        }
    }

    /// Opened with the controller: only then do its buttons become island shortcuts
    private(set) var openedByController = false

    func toggleExpanded(byController: Bool = false) {
        withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { expanded.toggle() }
        openedByController = expanded && byController
        if expanded, tools.islandWeather, weather == nil { refreshWeather() }
        if !expanded { cameraOn = false }
    }

    /// Controller buttons while it's open
    func handle(_ button: PadButton) -> Bool {
        switch button {
        case .l1, .left: Output.shared.media(.previous)
        case .r1, .right: Output.shared.media(.next)
        case .up: SystemControls.setVolume(SystemControls.volume + 6)
        case .down: SystemControls.setVolume(SystemControls.volume - 6)
        case .square: timerEnd == nil ? startTimer(minutes: 5) : stopTimer()
        case .triangle: toggleExpanded(); Clothesline.shared.toggle()
        case .circle, .ps, .options: toggleExpanded()
        default: return false
        }
        return true
    }

    // MARK: Messages and levels

    /// Console Mode's own messages appear in the island instead of a separate popup
    func show(_ text: String, symbol: String, tint: NSColor, duration: TimeInterval) -> Bool {
        // Only when you're looking at that display
        guard tools.islandEnabled, tools.islandMessages, panel?.isVisible == true, let s = screen, NSScreen.withPointer == s else { return false }
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { level = nil; flash = Flash(text: text, symbol: symbol, tint: tint) }
        flashWork?.cancel()
        let w = DispatchWorkItem { [weak self] in withAnimation(.easeOut(duration: 0.25)) { self?.flash = nil } }
        flashWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: w)
        return true
    }

    /// Volume or brightness changed: show the level under the notch
    func showLevel(symbol: String, value: Double?) {
        guard tools.islandEnabled, panel?.isVisible == true, !expanded else { return }
        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) { flash = nil; level = Level(symbol: symbol, value: value) }
        levelWork?.cancel()
        let w = DispatchWorkItem { [weak self] in withAnimation(.easeOut(duration: 0.25)) { self?.level = nil } }
        levelWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: w)
    }

    private var volumeDevice = AudioObjectID(0)
    private var volumeListener: AudioObjectPropertyListenerBlock?
    private var lastVolume: Int?

    /// Shows the volume whenever it changes (keys, controller, Control Center, other apps)
    private func watchVolume() {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        if volumeListener == nil {
            AudioObjectAddPropertyListenerBlock(system, &addr, .main) { [weak self] _, _ in self?.rewatchVolume() }
        }
        rewatchVolume()
    }

    private func rewatchVolume() {
        var vaddr = AudioObjectPropertyAddress(mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                                               mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var maddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute,
                                               mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        if let l = volumeListener, volumeDevice != 0 {
            AudioObjectRemovePropertyListenerBlock(volumeDevice, &vaddr, .main, l)
            AudioObjectRemovePropertyListenerBlock(volumeDevice, &maddr, .main, l)
        }
        var dev = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev)
        volumeDevice = dev
        lastVolume = SystemControls.volume
        let l: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            let v = SystemControls.volume, muted = SystemControls.isMuted
            if v == self.lastVolume, !muted, self.level == nil { return }
            self.lastVolume = v
            let symbol = muted || v == 0 ? "speaker.slash.fill" : v < 34 ? "speaker.wave.1.fill" : v < 67 ? "speaker.wave.2.fill" : "speaker.wave.3.fill"
            self.showLevel(symbol: symbol, value: muted ? 0 : Double(v) / 100)
        }
        volumeListener = l
        AudioObjectAddPropertyListenerBlock(dev, &vaddr, .main, l)
        AudioObjectAddPropertyListenerBlock(dev, &maddr, .main, l)
    }

    // MARK: Timer

    func startTimer(minutes: Int) { timerEnd = Date().addingTimeInterval(TimeInterval(minutes * 60)); now = Date() }
    func stopTimer() { timerEnd = nil }

    private func timerDone() {
        NSSound(named: "Glass")?.play()
        _ = show("Timer done", symbol: "timer", tint: .systemOrange, duration: 6)
    }

    // MARK: Now playing (Music, Spotify, video sites in the browser)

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

    /// What to show: Music/Spotify first, otherwise the video playing in the browser
    var shownMedia: NowPlaying? {
        if let np = nowPlaying, np.playing || browserMedia == nil { return np }
        if let b = browserMedia { return NowPlaying(title: b.title, artist: b.app, playing: true, app: b.app, art: nil) }
        return nowPlaying
    }

    private func refreshNowPlaying() {
        let apps = [("com.apple.Music", "Music"), ("com.spotify.client", "Spotify")]
            .filter { !NSRunningApplication.runningApplications(withBundleIdentifier: $0.0).isEmpty }
        guard !apps.isEmpty else { if nowPlaying != nil { nowPlaying = nil; glow = .clear }; return }
        guard !scriptBusy else { return }
        scriptBusy = true
        let previous = nowPlaying
        scriptQueue.async { [weak self] in
            var found: NowPlaying?
            for (_, app) in apps {
                // Spotify reports the length in milliseconds, Music in seconds
                let length = app == "Spotify" ? "((duration of current track) / 1000)" : "(duration of current track)"
                let src = """
                if application "\(app)" is running then
                    tell application "\(app)"
                        if player state is stopped then return ""
                        set s to "paused"
                        if player state is playing then set s to "playing"
                        return s & linefeed & (name of current track) & linefeed & (artist of current track) & linefeed & (player position as string) & linefeed & (\(length) as string)
                    end tell
                end if
                return ""
                """
                guard let out = Self.osascript(src), !out.isEmpty else { continue }
                let parts = out.components(separatedBy: "\n")
                guard parts.count >= 3 else { continue }
                func num(_ i: Int) -> Double? { parts.count > i ? Double(parts[i].replacingOccurrences(of: ",", with: ".")) : nil }
                var np = NowPlaying(title: parts[1], artist: parts[2], playing: parts[0] == "playing", app: app,
                                    art: previous?.title == parts[1] ? previous?.art : nil, position: num(3), duration: num(4))
                if np.art == nil { np.art = Self.artwork(app) }
                if found == nil || (np.playing && found?.playing != true) { found = np }
            }
            let glow = found?.art.flatMap(Self.averageColor)
            DispatchQueue.main.async {
                guard let self else { return }
                self.scriptBusy = false
                if found != self.nowPlaying { self.nowPlaying = found }
                let g = found?.playing == true ? (glow ?? .clear) : .clear
                if g != self.glow { withAnimation(.easeInOut(duration: 0.6)) { self.glow = g } }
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

    /// The album art's overall color, for the glow
    private static func averageColor(_ img: NSImage) -> Color? {
        guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        guard let p = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        // Brighten dull colors a little so the glow shows on black
        let c = NSColor(srgbRed: CGFloat(p[0]) / 255, green: CGFloat(p[1]) / 255, blue: CGFloat(p[2]) / 255, alpha: 1)
        let bright = NSColor(hue: c.hueComponent, saturation: min(1, c.saturationComponent * 1.3), brightness: max(0.6, c.brightnessComponent), alpha: 1)
        return Color(nsColor: bright)
    }

    // MARK: Calendar

    private func requestCalendar() {
        let done: (Bool, Error?) -> Void = { ok, _ in
            DispatchQueue.main.async { self.calendarAllowed = ok; if ok { self.refreshCalendar() } }
        }
        if #available(macOS 14.0, *) { store.requestFullAccessToEvents(completion: done) }
        else { store.requestAccess(to: .event, completion: done) }
    }

    private static let meetingLink = try! NSRegularExpression(
        pattern: #"https://[^\s<>"]*(zoom\.us/j|meet\.google\.com|teams\.microsoft\.com|teams\.live\.com|webex\.com|facetime\.apple\.com)[^\s<>"]*"#,
        options: .caseInsensitive)

    /// A Zoom / Meet / Teams / Webex / FaceTime link in the event, for the Join button
    private static func joinLink(_ e: EKEvent) -> URL? {
        let text = [e.url?.absoluteString, e.location, e.notes].compactMap { $0 }.joined(separator: " ")
        guard let m = meetingLink.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let r = Range(m.range, in: text) else { return nil }
        return URL(string: String(text[r]))
    }

    private func refreshCalendar() {
        let start = Date().addingTimeInterval(-15 * 60), end = Calendar.current.date(byAdding: .hour, value: 24, to: Date())!
        let pred = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        events = store.events(matching: pred).filter { !$0.isAllDay && $0.endDate > Date() }.prefix(3).map {
            Event(id: $0.eventIdentifier ?? UUID().uuidString, title: $0.title ?? "Event", start: $0.startDate,
                  color: $0.calendar?.color ?? .systemBlue, join: Self.joinLink($0))
        }
    }

    // MARK: Weather (Open-Meteo, no account needed)

    private func refreshWeather() {
        lastWeather = Date()
        location.delegate = self
        switch location.authorizationStatus {
        case .notDetermined: location.requestWhenInUseAuthorization()
        case .denied, .restricted: return
        default: location.requestLocation()
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if manager.authorizationStatus == .authorized || manager.authorizationStatus == .authorizedAlways { manager.requestLocation() }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        let f = Locale.current.measurementSystem == .us ? "&temperature_unit=fahrenheit" : ""
        let url = URL(string: String(format: "https://api.open-meteo.com/v1/forecast?latitude=%.3f&longitude=%.3f&current=temperature_2m,weather_code,is_day&daily=temperature_2m_max,temperature_2m_min&forecast_days=1&timezone=auto%@",
                                     loc.coordinate.latitude, loc.coordinate.longitude, f))!
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let data, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let cur = json["current"] as? [String: Any], let daily = json["daily"] as? [String: Any],
                  let t = cur["temperature_2m"] as? Double, let code = cur["weather_code"] as? Int,
                  let hi = (daily["temperature_2m_max"] as? [Double])?.first, let lo = (daily["temperature_2m_min"] as? [Double])?.first
            else { return }
            let day = (cur["is_day"] as? Int ?? 1) == 1
            let w = Weather(temp: Int(t.rounded()), high: Int(hi.rounded()), low: Int(lo.rounded()), symbol: Self.weatherSymbol(code, day: day))
            DispatchQueue.main.async { self?.weather = w }
        }.resume()
    }

    private static func weatherSymbol(_ code: Int, day: Bool) -> String {
        switch code {
        case 0: return day ? "sun.max.fill" : "moon.stars.fill"
        case 1, 2: return day ? "cloud.sun.fill" : "cloud.moon.fill"
        case 3: return "cloud.fill"
        case 45, 48: return "cloud.fog.fill"
        case 51...57: return "cloud.drizzle.fill"
        case 61...67, 80...82: return "cloud.rain.fill"
        case 71...77, 85, 86: return "cloud.snow.fill"
        case 95...99: return "cloud.bolt.rain.fill"
        default: return "cloud.fill"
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
        let d = partial.map { ($0 as NSString).deletingPathExtension }
        if d != downloading { downloading = d }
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
        if isCharging != charging { charging = isCharging }
        if pct != batteryPercent { batteryPercent = pct }
    }

    // MARK: File shelf

    enum DropTarget { case shelf, airdrop, shrink }

    func drop(_ urls: [URL], on target: DropTarget) {
        withAnimation { dropping = false }
        switch target {
        case .shelf:
            for u in urls where !shelf.contains(u) { shelf.append(u) }
            _ = show(urls.count == 1 ? "On the shelf" : "\(urls.count) files on the shelf", symbol: "tray.full.fill", tint: .systemTeal, duration: 1.8)
        case .airdrop:
            NSSharingService(named: .sendViaAirDrop)?.perform(withItems: urls)
        case .shrink:
            Optimizer.shared.optimize(urls)
        }
    }

    func removeFromShelf(_ u: URL) { shelf.removeAll { $0 == u } }
}

// MARK: - View

struct IslandView: View {
    @ObservedObject var island: DynamicIsland
    @ObservedObject var sound = SoundManager.shared
    @ObservedObject var clipboard = ClipboardManager.shared
    @ObservedObject var awake = KeepAwake.shared

    var body: some View {
        let n = island.notchSize
        let size = island.currentSize
        let big = island.expanded || island.dropping
        // Top corners curve out into the menu bar like the real notch; bottom corners are rounded
        let shape = IslandShape(radius: big ? 30 : n.height * 0.45, flare: island.flare)
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                if island.dropping && !island.expanded {
                    dropTargets.padding(.top, n.height + 6).transition(.opacity)
                } else if island.expanded {
                    VStack(spacing: 0) {
                        header.frame(height: n.height)
                        expandedContent.padding(.top, 8)
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
                } else {
                    VStack(spacing: 0) {
                        collapsedContent.frame(height: n.height)
                        if let lv = island.level { levelRow(lv) }
                        else if let f = island.flash { flashRow(f) }
                    }
                }
            }
            .padding(.horizontal, island.flare)
            .frame(width: size.width + island.flare * 2, height: size.height)
            .background(shape.fill(Color.black)
                .shadow(color: island.glow.opacity(island.expanded ? 0.35 : 0.55), radius: island.expanded ? 18 : 10))
            .clipShape(shape)
            .contentShape(Rectangle())
            .onTapGesture { if !island.expanded { island.toggleExpanded() } }
            .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                if island.expanded, AppSettings.shared.data.tools.islandShelf { load(providers) { island.drop($0, on: .shelf) } }
                return island.expanded
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(.spring(response: 0.38, dampingFraction: 0.82), value: size)
        .foregroundStyle(.white)
    }

    // MARK: Closed

    private var collapsedContent: some View {
        HStack {
            Group {
                if let art = island.shownMedia?.art, island.timerEnd == nil, island.progress() == nil {
                    Image(nsImage: art).resizable().frame(width: 20, height: 20).cornerRadius(4)
                } else if island.timerEnd != nil { Image(systemName: "timer").foregroundStyle(.orange) }
                else if let p = island.progress() { Text(p.label).lineLimit(1).font(.system(size: 11, weight: .semibold)) }
                else if island.downloading != nil { Image(systemName: "arrow.down.circle").foregroundStyle(.blue) }
            }
            .font(.system(size: 13, weight: .semibold))
            .frame(width: 70, alignment: .leading)
            .padding(.leading, 14)
            Spacer()
            Group {
                if let end = island.timerEnd { Text(timeLeft(end)).monospacedDigit().foregroundStyle(.orange) }
                else if let p = island.progress() { ProgressRing(value: p.value) }
                else if island.downloading != nil { ProgressRing(value: nil) }
            }
            .font(.system(size: 12, weight: .semibold))
            .frame(width: 70, alignment: .trailing)
            .padding(.trailing, 14)
        }
        .opacity(island.timerEnd != nil || island.downloading != nil || island.progress() != nil ? 1 : 0)
    }

    private func flashRow(_ f: DynamicIsland.Flash) -> some View {
        HStack(spacing: 8) {
            Image(systemName: f.symbol).foregroundStyle(Color(nsColor: f.tint))
            Text(f.text).lineLimit(1)
        }
        .font(.system(size: 13, weight: .semibold))
        .frame(height: 30)
        .padding(.horizontal, 16)
        .transition(.opacity)
    }

    private func levelRow(_ lv: DynamicIsland.Level) -> some View {
        HStack(spacing: 10) {
            Image(systemName: lv.symbol).frame(width: 22)
            if let v = lv.value {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.2))
                        Capsule().fill(.white).frame(width: max(6, g.size.width * v))
                    }
                }
                .frame(height: 6)
                Text("\(Int((v * 100).rounded()))").monospacedDigit().font(.system(size: 11, weight: .semibold)).frame(width: 26, alignment: .trailing)
            }
        }
        .font(.system(size: 13, weight: .semibold))
        .frame(height: 30)
        .padding(.horizontal, 18)
        .transition(.opacity)
    }

    // MARK: Dropping files

    private var dropTargets: some View {
        HStack(spacing: 12) {
            dropZone("Shelf", "tray.and.arrow.down.fill", .shelf)
            dropZone("AirDrop", "airplayaudio", .airdrop)
            dropZone("Shrink", "arrow.down.right.and.arrow.up.left", .shrink)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
    }

    private func dropZone(_ title: String, _ icon: String, _ target: DynamicIsland.DropTarget) -> some View {
        DropZoneTile(title: title, icon: icon) { providers in load(providers) { island.drop($0, on: target) } }
    }

    private func load(_ providers: [NSItemProvider], _ done: @escaping ([URL]) -> Void) {
        var urls: [URL] = []
        let group = DispatchGroup()
        for p in providers {
            group.enter()
            _ = p.loadObject(ofClass: URL.self) { u, _ in
                if let u { DispatchQueue.main.async { urls.append(u) } }
                group.leave()
            }
        }
        group.notify(queue: .main) { if !urls.isEmpty { done(urls) } }
    }

    // MARK: Open

    private var expandedContent: some View {
        VStack(spacing: 12) {
            HStack(alignment: .top, spacing: 16) {
                nowPlayingCard.frame(maxWidth: .infinity)
                controlsPanel.frame(width: 214)
            }
            if island.hasTray { trayRow }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 16)
    }

    /// Sits beside the notch, in the band the camera takes up: date and weather on the left, status on the right
    private var header: some View {
        HStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(island.now.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()))
                if let w = island.weather {
                    Label("\(w.temp)°", systemImage: w.symbol).symbolRenderingMode(.multicolor)
                        .help("High \(w.high)°, low \(w.low)°")
                }
                Spacer(minLength: 0)
            }
            .padding(.leading, 22)
            Spacer(minLength: island.notchSize.width + 12)
            HStack(spacing: 10) {
                Spacer(minLength: 0)
                if let end = island.timerEnd {
                    Button { island.stopTimer() } label: {
                        Label(timeLeft(end), systemImage: "timer").monospacedDigit().foregroundStyle(.orange)
                    }.buttonStyle(.plain).help("Stop timer")
                }
                if let (lvl, ch) = island.controllerBattery() {
                    Label("\(Int(lvl * 100))%", systemImage: ch ? "gamecontroller.fill" : "gamecontroller").help("Controller battery")
                }
                if let b = island.batteryPercent {
                    Label("\(b)%", systemImage: island.charging ? "battery.100.bolt" : batterySymbol(b))
                }
                Button { island.showAppMenu() } label: { Image(systemName: "ellipsis.circle.fill").font(.system(size: 14)) }
                    .buttonStyle(.plain).foregroundStyle(.white.opacity(0.7)).help("Console Mode")
            }
            .padding(.trailing, 22)
        }
        .font(.system(size: 12, weight: .semibold))
        .labelStyle(TightLabel())
        .foregroundStyle(.white.opacity(0.85))
    }

    private func batterySymbol(_ b: Int) -> String {
        b > 85 ? "battery.100" : b > 60 ? "battery.75" : b > 35 ? "battery.50" : b > 15 ? "battery.25" : "battery.0"
    }

    private var nowPlayingCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Group {
                    if let art = island.shownMedia?.art { Image(nsImage: art).resizable().scaledToFill() }
                    else {
                        LinearGradient(colors: [.white.opacity(0.18), .white.opacity(0.06)], startPoint: .top, endPoint: .bottom)
                            .overlay(Image(systemName: island.browserMedia != nil ? "play.rectangle.fill" : "music.note")
                                .font(.system(size: 20)).foregroundStyle(.white.opacity(0.6)))
                    }
                }
                .frame(width: 64, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(island.shownMedia?.title ?? "Not Playing").font(.system(size: 14, weight: .semibold)).lineLimit(2)
                    Text(island.shownMedia?.artist ?? "Play something in Music, Spotify or the browser")
                        .font(.system(size: 11)).foregroundStyle(.white.opacity(0.55)).lineLimit(2)
                }
                Spacer(minLength: 0)
            }
            if let np = island.shownMedia, let pos = np.position, let dur = np.duration, dur > 0 {
                let elapsed = min(dur, np.playing ? pos + max(0, island.now.timeIntervalSince(np.sampled)) : pos)
                HStack(spacing: 8) {
                    Text(clock(elapsed))
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(.white.opacity(0.18))
                            Capsule().fill(.white.opacity(0.9)).frame(width: max(4, g.size.width * min(1, elapsed / dur)))
                        }
                    }.frame(height: 4)
                    Text("-" + clock(max(0, dur - elapsed)))
                }
                .font(.system(size: 10, weight: .medium).monospacedDigit()).foregroundStyle(.white.opacity(0.5))
            }
            HStack(spacing: 34) {
                mediaButton("backward.fill", 15) { Output.shared.media(.previous) }
                mediaButton(island.shownMedia?.playing == true ? "pause.fill" : "play.fill", 22) { Output.shared.media(.play) }
                mediaButton("forward.fill", 15) { Output.shared.media(.next) }
            }
            .frame(maxWidth: .infinity)
            .opacity(island.shownMedia == nil ? 0.45 : 1)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.white.opacity(0.07)))
    }

    /// Control Center, in the island: so Apple's Wi-Fi, sound and battery icons can leave the menu bar
    private var controlsPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 0) {
                toggle("wifi", on: island.wifiOn, help: "Wi-Fi") {
                    SystemControls.toggleWiFi()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { island.objectWillChange.send() }
                }
                Spacer(minLength: 0)
                toggle(sound.micMuted ? "mic.slash.fill" : "mic.fill", on: !sound.micMuted, alert: sound.micMuted, help: "Microphone") {
                    SoundManager.shared.toggleMic()
                }
                Spacer(minLength: 0)
                toggle("cup.and.saucer.fill", on: awake.isOn, help: "Keep Awake") {
                    awake.isOn ? KeepAwake.shared.turnOff() : KeepAwake.shared.turnOn(minutes: nil)
                }
                Spacer(minLength: 0)
                toggle("circle.lefthalf.filled", on: SystemControls.darkMode, help: "Dark Mode") { SystemControls.toggleDarkMode() }
                Spacer(minLength: 0)
                Menu {
                    if island.timerEnd != nil { Button("Stop Timer") { island.stopTimer() }; Divider() }
                    ForEach([1, 5, 10, 15, 25, 45, 60], id: \.self) { m in Button("\(m) min") { island.startTimer(minutes: m) } }
                } label: { roundIcon("timer", on: island.timerEnd != nil, alert: false) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Timer")
            }
            sliderRow
            HStack(spacing: 8) {
                Button { Output.shared.media(.brightnessDown) } label: { Image(systemName: "sun.min.fill") }
                    .buttonStyle(IslandPill()).help("Dimmer")
                Button { Output.shared.media(.brightnessUp) } label: { Image(systemName: "sun.max.fill") }
                    .buttonStyle(IslandPill()).help("Brighter")
                Spacer(minLength: 0)
                if let p = island.progress() {
                    ProgressRing(value: p.value); Text(p.label).lineLimit(1).font(.system(size: 11)).foregroundStyle(.white.opacity(0.7))
                } else if let d = island.downloading {
                    ProgressRing(value: nil); Text(d).lineLimit(1).truncationMode(.middle).font(.system(size: 11)).foregroundStyle(.white.opacity(0.7))
                }
            }
            if let e = island.events.first {
                HStack(spacing: 7) {
                    Capsule().fill(Color(nsColor: e.color)).frame(width: 3, height: 14)
                    Text(e.title).font(.system(size: 11, weight: .medium)).lineLimit(1)
                    Spacer(minLength: 4)
                    if let url = e.join, e.start.timeIntervalSinceNow < 15 * 60 {
                        Button("Join") { NSWorkspace.shared.open(url) }.buttonStyle(IslandPill(tint: .green))
                    } else {
                        Text(e.start, style: .time).font(.system(size: 10, weight: .medium)).foregroundStyle(.white.opacity(0.55))
                    }
                }
            }
        }
    }

    private var sliderRow: some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(sound.outputs) { d in
                    Button { sound.setDefaultOutput(d.id) } label: {
                        if d.id == sound.defaultOutput { Label(d.name, systemImage: "checkmark") } else { Text(d.name) }
                    }
                }
            } label: {
                Image(systemName: island.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 11, weight: .semibold)).frame(width: 18)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Sound output")
            Slider(value: SwiftUI.Binding(get: { Double(island.volume) / 100 },
                                          set: { SystemControls.setVolume(Int($0 * 100)); island.objectWillChange.send() }))
                .controlSize(.mini)
                .tint(.white)
        }
    }

    /// Recent screenshots and copies, then anything on the shelf: drag any of them out
    private var trayRow: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(island.shelf, id: \.self) { u in
                        Image(nsImage: NSWorkspace.shared.icon(forFile: u.path)).resizable().scaledToFit()
                            .padding(4)
                            .frame(width: 48, height: 34)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.teal.opacity(0.25)))
                            .help(u.lastPathComponent)
                            .onDrag { NSItemProvider(contentsOf: u) ?? NSItemProvider() }
                            .contextMenu {
                                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([u]) }
                                Button("Remove from Shelf") { island.removeFromShelf(u) }
                                Button("Clear Shelf") { island.shelf.removeAll() }
                            }
                    }
                    ForEach(clipboard.items.prefix(10)) { item in IslandRecentTile(item: item) }
                }
            }
            Button { island.toggleExpanded(); Clothesline.shared.toggle() } label: { Label("Recents", systemImage: "clock.arrow.circlepath") }
                .buttonStyle(IslandPill()).labelStyle(TightLabel())
            Button { island.toggleExpanded(); Clothesline.shared.toggle(.desktop) } label: { Label("Desktop", systemImage: "menubar.dock.rectangle") }
                .buttonStyle(IslandPill()).labelStyle(TightLabel())
        }
        .frame(height: 34)
    }

    private func roundIcon(_ icon: String, on: Bool, alert: Bool) -> some View {
        Image(systemName: icon).font(.system(size: 13, weight: .semibold))
            .frame(width: 34, height: 34)
            .background(Circle().fill(alert ? Color.red.opacity(0.85) : on ? Color.white.opacity(0.92) : Color.white.opacity(0.12)))
            .foregroundStyle(alert ? Color.white : on ? Color.black : Color.white)
            .contentShape(Circle())
    }

    private func toggle(_ icon: String, on: Bool, alert: Bool = false, help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { roundIcon(icon, on: on, alert: alert) }
            .buttonStyle(PressScale()).help(help)
    }

    private func mediaButton(_ icon: String, _ size: CGFloat, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: size, weight: .semibold)).frame(width: 34, height: 30).contentShape(Rectangle())
        }.buttonStyle(PressScale())
    }

    private func timeLeft(_ end: Date) -> String {
        let s = max(0, Int(end.timeIntervalSince(island.now)))
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    private func clock(_ t: Double) -> String {
        let s = max(0, Int(t))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// A small recent item in the island: drag it into any app or folder
struct IslandRecentTile: View {
    let item: ClipItem
    @State private var thumb: NSImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.12))
            if let thumb { Image(nsImage: thumb).resizable().scaledToFill() }
            else {
                Image(systemName: item.link != nil ? "link" : item.kind == .text ? "text.alignleft" : "doc")
                    .font(.system(size: 11)).foregroundStyle(.white.opacity(0.75))
            }
        }
        .frame(width: 48, height: 34)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .help(item.preview)
        .onDrag {
            if let u = Clothesline.shared.fileURL(item), let p = NSItemProvider(contentsOf: u) { return p }
            if let link = item.link { return NSItemProvider(object: link as NSURL) }
            return NSItemProvider(object: (item.text ?? "") as NSString)
        }
        .task(id: item.id) {
            if item.kind == .image { thumb = ClipboardManager.shared.image(item); return }
            guard item.kind == .capture, !item.isRecording, let u = item.captureURL else { return }
            thumb = await Task.detached {
                guard let src = CGImageSourceCreateWithURL(u as CFURL, nil),
                      let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                            kCGImageSourceThumbnailMaxPixelSize: 120] as CFDictionary)
                else { return nil }
                return NSImage(cgImage: cg, size: .zero)
            }.value
        }
    }
}

/// A drop target shown when files are dragged to the notch
struct DropZoneTile: View {
    let title: String
    let icon: String
    let onDrop: ([NSItemProvider]) -> Void
    @State private var targeted = false

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: icon).font(.system(size: 22, weight: .semibold))
            Text(title).font(.system(size: 12, weight: .semibold))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 14).fill(targeted ? Color.accentColor : Color.white.opacity(0.1)))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [5, 4])).foregroundStyle(.white.opacity(0.35)))
        .onDrop(of: [.fileURL], isTargeted: $targeted) { providers in onDrop(providers); return true }
    }
}

struct ProgressRing: View {
    let value: Double?
    @State private var spin = false
    var body: some View {
        ZStack {
            Circle().stroke(.white.opacity(0.25), lineWidth: 2.5)
            Circle().trim(from: 0, to: value ?? 0.3)
                .stroke(.white, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(value == nil && spin ? 270 : -90))
        }
        .frame(width: 14, height: 14)
        .animation(value == nil ? .linear(duration: 1).repeatForever(autoreverses: false) : .default, value: spin)
        .onAppear { spin = true }
    }
}

/// Icon and text close together
struct TightLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) { configuration.icon; configuration.title }
    }
}

/// Buttons shrink a touch while pressed
struct PressScale: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

struct IslandPill: ButtonStyle {
    var tint: Color = .white
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11, weight: .semibold))
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Capsule().fill(tint.opacity(configuration.isPressed ? 0.4 : 0.16)))
            .contentShape(Capsule())
    }
}

/// Flat top that blends into the notch, rounded bottom corners
/// The notch shape: the top edge meets the menu bar with small inward curves on each side (like the real
/// notch), the sides come down, and the bottom corners are rounded
struct IslandShape: Shape {
    var radius: CGFloat
    var flare: CGFloat = 0
    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(radius, flare) }
        set { radius = newValue.first; flare = newValue.second }
    }
    func path(in r: CGRect) -> Path {
        var p = Path()
        let f = min(flare, r.width / 4, r.height / 2)
        let left = r.minX + f, right = r.maxX - f
        let rr = min(radius, (r.height - f) / 1, (right - left) / 2)
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        // Top-right: curves in from the menu bar
        p.addQuadCurve(to: CGPoint(x: right, y: r.minY + f), control: CGPoint(x: right, y: r.minY))
        p.addLine(to: CGPoint(x: right, y: r.maxY - rr))
        p.addQuadCurve(to: CGPoint(x: right - rr, y: r.maxY), control: CGPoint(x: right, y: r.maxY))
        p.addLine(to: CGPoint(x: left + rr, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: left, y: r.maxY - rr), control: CGPoint(x: left, y: r.maxY))
        p.addLine(to: CGPoint(x: left, y: r.minY + f))
        // Top-left
        p.addQuadCurve(to: CGPoint(x: r.minX, y: r.minY), control: CGPoint(x: left, y: r.minY))
        p.closeSubpath()
        return p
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
