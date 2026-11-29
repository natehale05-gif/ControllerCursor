import AppKit
import ScreenCaptureKit
import SwiftUI
import IOKit.pwr_mgt

/// ⌥Tab or the controller: every open window with a live preview, pick one to jump to it
final class WindowSwitcher: NSObject, ObservableObject, NSWindowDelegate {
    struct Win: Identifiable {
        let id: CGWindowID
        let pid: pid_t
        let title: String
        let appName: String
        let icon: NSImage?
        var preview: NSImage?
    }

    @Published var windows: [Win] = []
    @Published var selected = 0
    @Published var query = ""
    @Published var needsPermission = false
    private var panel: NSPanel?
    private var monitor: Any?
    private var openedWithOption = false
    var isVisible: Bool { panel?.isVisible ?? false }

    var results: [Win] {
        guard !query.isEmpty else { return windows }
        return windows.filter { $0.title.localizedCaseInsensitiveContains(query) || $0.appName.localizedCaseInsensitiveContains(query) }
    }

    func show(withOption: Bool = false) {
        openedWithOption = withOption
        query = ""
        loadWindows()
        // Start on the window behind the current one, like ⌘Tab
        selected = windows.count > 1 ? 1 : 0
        let p = panel ?? {
            let p = KeyablePanel(contentRect: NSRect(x: 0, y: 0, width: 900, height: 560),
                                 styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: false)
            p.titlebarAppearsTransparent = true
            p.titleVisibility = .hidden
            p.level = .modalPanel
            p.hidesOnDeactivate = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.isMovableByWindowBackground = true
            p.delegate = self
            p.contentView = NSHostingView(rootView: SwitcherView(switcher: self))
            return p
        }()
        panel = p
        if let s = NSScreen.withPointer {
            let f = s.visibleFrame
            p.setFrameOrigin(NSPoint(x: f.midX - p.frame.width / 2, y: f.midY - p.frame.height / 2))
        }
        p.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // ⌥ may have been let go before the switcher came up
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, self.isVisible, self.openedWithOption, !NSEvent.modifierFlags.contains(.option) else { return }
            self.choose()
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] e in
            guard let self, self.isVisible else { return e }
            if e.type == .flagsChanged {
                if self.openedWithOption, !e.modifierFlags.contains(.option) { self.choose() }
                return e
            }
            switch e.keyCode {
            case 48: self.move(e.modifierFlags.contains(.shift) ? -1 : 1); return nil   // Tab
            case 124: self.move(1); return nil
            case 123: self.move(-1); return nil
            case 125: self.move(4); return nil
            case 126: self.move(-4); return nil
            case 36, 76: self.choose(); return nil
            case 53: self.close(); return nil
            default: self.openedWithOption = false; return e   // typing searches
            }
        }
    }

    func close() {
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
        panel?.orderOut(nil)
    }

    func windowDidResignKey(_ notification: Notification) { close() }

    func move(_ d: Int) {
        let n = results.count
        guard n > 0 else { return }
        selected = ((selected + d) % n + n) % n
    }

    func choose() {
        let r = results
        guard r.indices.contains(selected) else { close(); return }
        let w = r[selected]
        close()
        Self.raise(w)
    }

    /// Controller buttons while it's open
    func handle(_ button: PadButton) -> Bool {
        switch button {
        case .left, .l1: move(-1)
        case .right, .r1: move(1)
        case .up: move(-4)
        case .down: move(4)
        case .cross, .r2: choose()
        case .circle, .triangle, .ps, .options: close()
        default: break
        }
        return true
    }

    // MARK: Windows

    private func loadWindows() {
        let info = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        var list: [Win] = []
        for w in info {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let id = w[kCGWindowNumber as String] as? CGWindowID,
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != getpid(),
                  let bounds = w[kCGWindowBounds as String] as? [String: CGFloat],
                  (bounds["Width"] ?? 0) > 120, (bounds["Height"] ?? 0) > 80 else { continue }
            let app = NSRunningApplication(processIdentifier: pid)
            guard app?.activationPolicy == .regular else { continue }
            let title = (w[kCGWindowName as String] as? String) ?? ""
            list.append(Win(id: id, pid: pid, title: title.isEmpty ? (app?.localizedName ?? "") : title,
                            appName: app?.localizedName ?? "", icon: app?.icon, preview: nil))
        }
        windows = list
        loadPreviews()
    }

    private func loadPreviews() {
        guard #available(macOS 14.0, *) else { return }
        guard CGPreflightScreenCaptureAccess() else { needsPermission = true; return }
        needsPermission = false
        Task { @MainActor in
            guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) else { return }
            for (i, w) in windows.enumerated() {
                guard let scw = content.windows.first(where: { $0.windowID == w.id }) else { continue }
                let filter = SCContentFilter(desktopIndependentWindow: scw)
                let config = SCStreamConfiguration()
                let scale = 360 / max(scw.frame.width, 1)
                config.width = Int(scw.frame.width * scale * 2)
                config.height = Int(scw.frame.height * scale * 2)
                config.showsCursor = false
                if let cg = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config),
                   windows.indices.contains(i), windows[i].id == w.id {
                    windows[i].preview = NSImage(cgImage: cg, size: NSSize(width: cg.width / 2, height: cg.height / 2))
                }
            }
        }
    }

    func requestPermission() { CGRequestScreenCaptureAccess() }

    /// Brings a specific window to the front
    static func raise(_ w: Win) {
        let appEl = AXUIElementCreateApplication(w.pid)
        var list: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &list) == .success,
           let wins = list as? [AXUIElement] {
            let match = wins.first { el in
                var t: CFTypeRef?
                AXUIElementCopyAttributeValue(el, kAXTitleAttribute as CFString, &t)
                return (t as? String) == w.title
            } ?? wins.first
            if let match {
                AXUIElementSetAttributeValue(match, kAXMainAttribute as CFString, kCFBooleanTrue)
                AXUIElementPerformAction(match, kAXRaiseAction as CFString)
            }
        }
        NSRunningApplication(processIdentifier: w.pid)?.activate(options: [])
    }
}

struct SwitcherView: View {
    @ObservedObject var switcher: WindowSwitcher
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 14), count: 4)

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Type to find a window", text: $switcher.query)
                    .textFieldStyle(.plain).font(.title3)
                    .onChange(of: switcher.query) { _ in switcher.selected = 0 }
                if switcher.needsPermission {
                    Button("Show Previews…") { switcher.requestPermission() }
                        .help("Window previews need Screen Recording permission")
                }
            }
            .padding(.horizontal, 6)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 14) {
                        let r = switcher.results
                        ForEach(Array(r.enumerated()), id: \.element.id) { i, w in
                            card(w, selected: i == switcher.selected)
                                .id(w.id)
                                .onTapGesture { switcher.selected = i; switcher.choose() }
                        }
                    }
                    .padding(4)
                }
                .onChange(of: switcher.selected) { s in
                    let r = switcher.results
                    if r.indices.contains(s) { proxy.scrollTo(r[s].id, anchor: .center) }
                }
            }
            Text("Tab / arrows to move · ↩ open · Esc close · Controller: D-pad, ✕ open, ○ close")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(width: 900, height: 560)
        .background(VisualEffect())
    }

    private func card(_ w: WindowSwitcher.Win, selected: Bool) -> some View {
        VStack(spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.25))
                if let p = w.preview {
                    Image(nsImage: p).resizable().scaledToFit().cornerRadius(6)
                } else if let icon = w.icon {
                    Image(nsImage: icon).resizable().frame(width: 64, height: 64)
                }
            }
            .frame(height: 130)
            HStack(spacing: 6) {
                if let icon = w.icon { Image(nsImage: icon).resizable().frame(width: 18, height: 18) }
                Text(w.title).lineLimit(1).font(.callout.weight(.medium))
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 12).fill(selected ? Color.accentColor.opacity(0.85) : Color.white.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(selected ? Color.white : .clear, lineWidth: 2))
        .foregroundStyle(selected ? .white : .primary)
    }
}

// MARK: - Keep awake

/// Keeps the Mac and display from sleeping for a while
final class KeepAwake: ObservableObject {
    static let shared = KeepAwake()
    @Published private(set) var until: Date?
    @Published private(set) var forever = false
    private var assertion: IOPMAssertionID = 0
    private var timer: Timer?

    var isOn: Bool { forever || until != nil }

    func turnOn(minutes: Int?) {
        turnOff()
        guard IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                          "Console Mode Keep Awake" as CFString, &assertion) == kIOReturnSuccess else { return }
        if let minutes {
            until = Date().addingTimeInterval(TimeInterval(minutes * 60))
            let t = Timer(fire: until!, interval: 0, repeats: false) { [weak self] _ in self?.turnOff() }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        } else {
            forever = true
        }
    }

    func turnOff() {
        timer?.invalidate()
        timer = nil
        if assertion != 0 { IOPMAssertionRelease(assertion); assertion = 0 }
        until = nil
        forever = false
    }
}
