import AppKit
import Carbon
import CoreAudio
import Combine
import ServiceManagement
import SwiftUI

/// Live status shown in Settings and the menu bar
final class StatusModel: ObservableObject {
    @Published var controllerName = "No controller"
    @Published var connected = false
    @Published var battery: Float?
    @Published var charging = false
    @Published var hasAccessibility = false
    @Published var controllerKeysRunning = false
    @Published var controllerMode = false
    @Published var pausedForGame: String?
}

final class AppDelegate: NSObject, NSApplicationDelegate, ControllerDelegate {
    private let settings = AppSettings.shared
    let status = StatusModel()
    private let controllers = ControllerManager()
    private let out = Output.shared
    private let displayScaler = DisplayScaler()
    private let keyboard = ControllerKeyboard()
    private let snap = SnapNavigator()
    private let voice = VoiceTyping()
    private let voiceCaption = VoiceCaption()
    private let hints = HintsBar()
    private let toast = Toast()
    let updater = Updater()
    private let wheel = QuickWheel()
    private let controlCenter = ControlCenter()
    private var wheelShowWork: DispatchWorkItem?
    private let clipboardPanel = ClipboardPanel()
    private let switcher = WindowSwitcher()
    private let dropZone = DropZone()
    private var micItem: NSStatusItem?
    private var islandWasOn = true
    private var islandAllWas = false
    private var lowBatteryWarned = false

    private var statusItem: NSStatusItem!
    private var ringPanel: NSPanel!
    private var ringView: RingView!
    private var settingsWindow: NSWindow?
    private var cancellables = Set<AnyCancellable>()

    private var controllerMode = false
    private var lastControllerActivity = Date.distantPast
    private var lastPointer = CGPoint.zero
    private var lastDisplayChange = Date.distantPast
    private var shrinkWork: DispatchWorkItem?
    private var followTimer: Timer?

    // MARK: Launch

    func applicationDidFinishLaunching(_ notification: Notification) {
        appliedScreenScale = settings.data.screenScale
        appliedHintsMode = settings.data.hintsMode
        replaceControllerCursor()
        allowBackgroundCursorHiding()
        startIdleHiding()
        watchMouseEdges()
        keyboard.onStateChange = { [weak self] in
            self?.updateCursorVisibility()
            self?.refreshHints()
        }
        buildRing()
        buildMenuBar()

        controllers.delegate = self
        controlCenter.perform = { [weak self] kind in self?.controllers.perform(Action(kind: kind), phase: .tap) }
        controlCenter.openSettings = { [weak self] in self?.openSettings() }
        controlCenter.controllerBatteryLevel = { [weak self] in
            guard let self, let b = self.controllers.batteryLevel else { return nil }
            return (b, self.controllers.charging)
        }
        controlCenter.onClose = { [weak self] in self?.updateCursorVisibility(); self?.refreshHints() }
        controllers.start()
        settings.startCloudSync()
        startTools()

        voice.onUpdate = { [weak self] text in self?.voiceCaption.update(text) }
        voice.shouldType = { [weak self] in !(self?.controllers.paused ?? false) }
        voice.onMessage = { [weak self] msg in self?.toast.show(msg, symbol: "mic.slash.fill", tint: .systemOrange, duration: 4) }

        // Follow the app in front: per-app profiles, and stepping aside for games
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            self?.frontmostChanged()
        }
        frontmostChanged()

        // Install updates on their own only while the controller isn't being used and no game is open
        updater.startAutomaticChecks { [weak self] in
            guard let self else { return false }
            return self.settings.data.autoUpdate && !self.controllerMode && !self.controllers.paused
                && !self.keyboard.isVisible && !self.voice.isActive
        }

        if !out.hasPermission {
            _ = CGRequestPostEventAccess()
            // After an update signed with a new key, macOS keeps a stale entry and won't ask again
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self, !self.out.hasPermission else { return }
                self.toast.show("Turn on Console Mode in Accessibility (remove it with − and add it again if it's already on)",
                                symbol: "hand.raised.fill", tint: .systemOrange, duration: 8)
                self.openAccessibility()
            }
        }

        // React to settings changes
        settings.$data.dropFirst().debounce(for: .milliseconds(50), scheduler: RunLoop.main).sink { [weak self] _ in
            self?.settingsChanged()
        }.store(in: &cancellables)

        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.keyboard.pointRatio = self.displayScaler.pointRatio
            self.keyboard.refresh()
            if self.hints.shown { self.refreshHints() }
        }

        let statusTimer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.refreshStatus() }
        RunLoop.main.add(statusTimer, forMode: .common)
        refreshStatus()

        // Opened straight from Downloads: offer to move into Applications so updates and permissions work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.updater.offerMoveToApplications() }

        // First launch: show Settings so permissions and ControllerKeys can be sorted out
        if !UserDefaults.standard.bool(forKey: "launchedBefore") {
            UserDefaults.standard.set(true, forKey: "launchedBefore")
            openSettings()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        SoundManager.shared.stopAll()   // never leave an app muted
        SoundManager.shared.restoreMicOnQuit()
        showArrow()
        voice.stop()
        settings.saveNow()
        displayScaler.restore()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Siri finishing up sends this too; only open Settings when you actually opened Console Mode
        guard Date().timeIntervalSince(out.lastSiriOpen) > 15 else { return false }
        openSettings()
        return true
    }

    private var appliedScreenScale: Double?
    private var appliedHintsMode: HintsMode?

    /// Every setting takes effect right away
    private func settingsChanged() {
        let d = settings.data
        out.crossAnyEdge = d.crossAnyEdge
        controllers.applyTriggers()
        controllers.applyGyro()
        if startedTools {
            applyScreenshotThumbnail()
        applyDesktopIcons()
            applyDesktopIcons()
            // The Console Mode icon can live in the island instead (only when the island is on)
            statusItem?.isVisible = !(d.tools.hideConsoleModeIcon && d.tools.islandEnabled && DynamicIsland.shared.screen != nil)
            WallpaperManager.shared.settingsChanged()
        }
        if switcherHotKey != nil || d.tools.windowSwitcher { updateSwitcherHotKey() }
        if d.tools.islandEnabled != islandWasOn || d.tools.islandAllScreens != islandAllWas {
            islandWasOn = d.tools.islandEnabled
            islandAllWas = d.tools.islandAllScreens
            DynamicIsland.shared.start()
        }
        // Screen size: switch now if the controller is in use
        if appliedScreenScale != d.screenScale {
            appliedScreenScale = d.screenScale
            if controllerMode, !controllers.paused {
                if displayScaler.restore() { lastDisplayChange = Date() }
                if displayScaler.scaleUp(factor: d.screenScale) { lastDisplayChange = Date() }
                keyboard.pointRatio = displayScaler.pointRatio
                keyboard.refresh()
            }
        }
        if appliedHintsMode != d.hintsMode {
            appliedHintsMode = d.hintsMode
            refreshHints()
        }
        controllers.applyGestureStates()
        frontmostChanged()
        controllers.applyLight()
        ringView.diameter = d.circleSize
        let size = d.circleSize + 16
        ringPanel.setContentSize(NSSize(width: size, height: size))
        ringView.frame = NSRect(x: 0, y: 0, width: size, height: size)
        keyboard.keySize = CGFloat(d.keyboardKeySize)
        keyboard.refresh()
        if !d.enabled { setControllerMode(false) }
        rebuildMenu()
    }

    // MARK: Media mode

    private static let browsers: Set<String> = [
        "com.apple.Safari", "com.google.Chrome", "com.brave.Browser", "company.thebrowser.Browser",
        "org.mozilla.firefox", "com.microsoft.edgemac", "com.operasoftware.Opera", "com.vivaldi.Vivaldi",
        "com.kagi.kagimacOS", "app.zen-browser.zen",
    ]
    private static let videoSites = ["YouTube", "Netflix", "Disney+", "Prime Video", "Hulu", "HBO Max", "- Max",
                                     "Twitch", "Vimeo", "Apple TV", "Peacock", "Paramount+", "Crunchyroll", "Plex"]

    /// Watching YouTube, Netflix and the like in a browser switches to the Media buttons
    private let axQueue = DispatchQueue(label: "consolemode.ax", qos: .userInitiated)
    private var mediaCheckBusy = false

    private func updateMediaSite() {
        guard let app = NSWorkspace.shared.frontmostApplication,
              let id = app.bundleIdentifier, Self.browsers.contains(id) else { applyMediaSite(false); return }
        let mediaOn = settings.data.mediaMode
        // Reading the window title can be slow in a busy browser; never on the main thread
        guard !mediaCheckBusy else { return }
        mediaCheckBusy = true
        let pid = app.processIdentifier
        axQueue.async { [weak self] in
            var watching = false
            let el = AXUIElementCreateApplication(pid)
            var win: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXFocusedWindowAttribute as CFString, &win) == .success, let win,
               CFGetTypeID(win) == AXUIElementGetTypeID() {
                var title: CFTypeRef?
                AXUIElementCopyAttributeValue(win as! AXUIElement, kAXTitleAttribute as CFString, &title)
                let t0 = title as? String ?? ""
                let cloud = GameDetector.cloudSite(inTitle: t0)
                DispatchQueue.main.async { self?.setCloudGame(cloud, pid: pid) }
                if cloud == nil, let t = title as? String, let site = Self.videoSites.first(where: { t.contains($0) }) {
                    watching = true
                    // "Video title - YouTube" → "Video title"
                    var name = t
                    for sep in [" - ", " – ", " | "] {
                        if let r = name.range(of: sep + site.trimmingCharacters(in: .whitespaces), options: .backwards) { name = String(name[..<r.lowerBound]) }
                    }
                    let browser = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "Browser"
                    let shown = (name.isEmpty ? t : name, site.trimmingCharacters(in: .whitespaces) + " · " + browser)
                    DispatchQueue.main.async { DynamicIsland.shared.browserMedia = shown }
                }
            }
            if !watching { DispatchQueue.main.async { if DynamicIsland.shared.browserMedia != nil { DynamicIsland.shared.browserMedia = nil } } }
            // The island still shows what's playing; the buttons only change if Media buttons are turned on
            DispatchQueue.main.async { self?.mediaCheckBusy = false; self?.applyMediaSite(watching && mediaOn) }
        }
    }

    private func setCloudGame(_ name: String?, pid: pid_t) {
        let new = name.map { (pid: pid, name: $0) }
        guard new?.name != cloudGame?.name || new?.pid != cloudGame?.pid else { return }
        cloudGame = new
        frontmostChanged()
    }

    private func applyMediaSite(_ watching: Bool) {
        guard watching != settings.mediaSiteInFront else { return }
        settings.mediaSiteInFront = watching
        controllers.applyGestureStates()
        if watching, controllerMode { toast.show("Media controls", symbol: "play.rectangle.fill", tint: .systemRed, duration: 1.6) }
        refreshHints()
    }

    private func refreshStatus() {
        updateMediaSite()
        status.controllerName = controllers.controller == nil ? "No controller" : controllers.name
        status.connected = controllers.controller != nil
        status.battery = controllers.batteryLevel
        status.charging = controllers.charging
        status.hasAccessibility = out.hasPermission
        status.controllerKeysRunning = !controllerKeysApps().isEmpty
        // Low battery warning, once per discharge
        if let b = status.battery {
            if b < 0.15, !status.charging, !lowBatteryWarned {
                lowBatteryWarned = true
                toast.show("Controller battery low — \(Int(b * 100))%", symbol: "battery.25", tint: .systemRed, duration: 4)
                controllers.rumble(0.9)
            } else if b > 0.25 || status.charging {
                lowBatteryWarned = false
            }
        }
        rebuildMenu()
    }

    // MARK: Games and per-app profiles

    private func frontmostChanged() {
        let app = NSWorkspace.shared.frontmostApplication
        // Ignore Console Mode's own windows (Settings)
        if app?.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            setPaused(nil)   // Console Mode's own Settings window is never a game
            return
        }
        settings.frontmostBundleID = app?.bundleIdentifier
        controllers.applyGestureStates()
        let cloud = cloudGame.flatMap { $0.pid == app?.processIdentifier ? $0.name : nil }
        if cloud == nil { cloudGame = nil }
        pauseKey = cloud.map { "cloud:" + $0 } ?? app?.bundleIdentifier
        let allowed = pauseKey.map { !settings.data.neverPauseFor.contains($0) } ?? true
        let game = settings.data.pauseInGames && allowed
            && (cloud != nil || GameDetector.isGame(app, extra: settings.data.extraGames))
        setPaused(game ? (cloud ?? app?.localizedName ?? "Game") : nil)
    }

    /// What the current pause is for, so "keep Console Mode on here" can remember it
    private var pauseKey: String?

    func controllerClicked() {
        guard settings.data.autoKeyboard, !keyboard.isVisible else { return }
        // Give the page a moment to focus the box, then check off the main thread
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, self.snap.focusedIsTextInput() else { return }
            DispatchQueue.main.async {
                guard !self.keyboard.isVisible, !self.controllers.paused else { return }
                self.toggleKeyboard()
            }
        }
    }

    func resumeFromGame() {
        guard controllers.paused, let key = pauseKey else { return }
        let name = status.pausedForGame ?? "this app"
        if !settings.data.neverPauseFor.contains(key) { settings.data.neverPauseFor.append(key) }
        setPaused(nil)
        controllers.rumble(0.4)
        toast.show("Console Mode stays on in \(name)", symbol: "gamecontroller.fill", tint: .systemBlue)
    }

    @objc private func menuKeepOnHere() { resumeFromGame() }

    /// GeForce NOW / Xbox Cloud Gaming open in the browser in front
    private var cloudGame: (pid: pid_t, name: String)?

    /// While a game is in front, Console Mode steps aside: the game reads the controller itself
    private func setPaused(_ gameName: String?) {
        let paused = gameName != nil
        guard paused != controllers.paused else { return }
        controllers.paused = paused
        status.pausedForGame = gameName
        // The island stays out of the way of games (it's still there when you're back)
        DynamicIsland.shared.suspend(paused || Teleprompter.shared.isVisible)
        if paused { Clothesline.shared.hide() }
        updateCursorVisibility()
        if paused {
            keyboard.hide()
            if controlCenter.isVisible { controlCenter.hide() }
            _ = wheel.hide()
            voice.stop()
            hints.hide()
            setControllerMode(false)
            shrinkWork?.cancel()
            if displayScaler.restore() { lastDisplayChange = Date(); keyboard.pointRatio = 1 }
            toast.show("Paused for \(gameName!) · hold L3 + R3 to keep it on", symbol: "gamecontroller.fill", tint: .systemGreen)
        }
        rebuildMenu()
    }

    // MARK: ControllerDelegate

    func controllerActivity() {
        lastControllerActivity = Date()
        pointerMoved()
        if settings.data.keepAwake { SystemControls.declareUserActivity() }
        setControllerMode(true)
    }

    func controllerChanged() { refreshStatus() }

    func controllerTookOver(name: String) {
        toast.show("\(name) is in control", symbol: "gamecontroller.fill", tint: .systemBlue, duration: 1.8)
        refreshStatus()
    }

    // MARK: Quick Menu wheel

    func wheelAim(x: Float, y: Float) {
        if !wheel.isVisible, hypot(x, y) > 0.4 { showWheel() }
        if wheel.aim(x: x, y: y) { controllers.rumble(0.15) }
    }

    private func showWheel() {
        wheelShowWork?.cancel()
        guard !wheel.isVisible, controllerMode else { return }
        wheel.show(settings.data.wheel, scale: max(0.8, displayScaler.pointRatio))
    }

    var wheelVisible: Bool { wheel.isVisible }

    func quickMenuReleased() {
        wheelShowWork?.cancel()
        if let picked = wheel.hide() { controllers.perform(Action(kind: picked), phase: .tap) }
    }

    // MARK: Control Center

    func openControlCenter(power: Bool) {
        if keyboard.isVisible { keyboard.hide() }
        controlCenter.toggle(powerRow: power)
        controllers.rumble(0.3)
        updateCursorVisibility()
        refreshHints()
    }

    var overlayBlocksSticks: Bool { controlCenter.isVisible || wheel.isVisible || clipboardPanel.isVisible || switcher.isVisible }

    // MARK: Tools

    private var startedTools = false

    private func startTools() {
        defer { startedTools = true; settingsChanged() }
        let clip = ClipboardManager.shared
        clip.onNewImage = { DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { Optimizer.shared.optimizeClipboard() } }
        Optimizer.shared.report = { [weak self] title, detail in
            self?.toast.show("\(title) · \(detail)", symbol: "arrow.down.circle.fill", tint: .systemGreen, duration: 2.8)
        }
        Optimizer.shared.start()
        dropZone.start()
        SystemMonitor.shared.alert = { [weak self] title, detail in
            self?.toast.show("\(title). \(detail)", symbol: "exclamationmark.triangle.fill", tint: .systemOrange, duration: 6)
        }
        SystemMonitor.shared.start()
        DynamicIsland.shared.onPointerChange = { [weak self] in self?.updateCursorVisibility() }
        DynamicIsland.shared.openClipboard = { [weak self] in self?.runTool(.clipboardHistory) }
        DynamicIsland.shared.showAppMenu = { [weak self] in self?.showMenuAtIsland() }
        // Screenshots hang on the line; the island steps aside while it's down
        Optimizer.shared.onCapture = { ClipboardManager.shared.addCapture($0) }
        ClipboardManager.shared.onNewCapture = { Clothesline.shared.newCapture() }
        Clothesline.shared.onVisibilityChange = { DynamicIsland.shared.suspend($0) }
        HotKeys.shared.register(key: kVK_ANSI_T, option: true, control: true) { Clothesline.shared.toggle() }
        HotKeys.shared.register(key: kVK_ANSI_D, option: true, control: true) { Clothesline.shared.toggle(.desktop) }
        HotKeys.shared.register(key: kVK_ANSI_F, option: true, control: true) { Clothesline.shared.show(search: true) }
        HotKeys.shared.register(key: kVK_RightArrow, command: true, option: true, control: true) { WallpaperManager.shared.next(on: NSScreen.withPointer) }
        HotKeys.shared.register(key: kVK_LeftArrow, command: true, option: true, control: true) { WallpaperManager.shared.previous(on: NSScreen.withPointer) }
        WallpaperManager.shared.start()
        applyScreenshotThumbnail()
        DynamicIsland.shared.controllerBattery = { [weak self] in
            guard let self, let b = self.controllers.batteryLevel else { return nil }
            return (b, self.controllers.charging)
        }
        DynamicIsland.shared.progress = {
            let tp = Teleprompter.shared
            if tp.running, !tp.words.isEmpty { return ("Prompter", Double(tp.position) / Double(tp.words.count)) }
            let jobs = Optimizer.shared.working.count
            if jobs > 0 { return (jobs == 1 ? "Shrinking" : "Shrinking \(jobs)", nil) }
            return nil
        }
        DynamicIsland.shared.start()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
            DynamicIsland.shared.layout()
        }
        let sound = SoundManager.shared
        sound.onMicChange = { [weak self] muted in
            self?.updateMicItem()
            self?.toast.show(muted ? "Microphone off" : "Microphone on", symbol: muted ? "mic.slash.fill" : "mic.fill",
                             tint: muted ? .systemRed : .systemGreen, duration: 1.4)
        }
        updateMicItem()
        // Keyboard shortcuts that work in every app
        let keys = HotKeys.shared
        keys.register(key: kVK_ANSI_V, command: true, control: true) { [weak self] in self?.runTool(.clipboardHistory) }
        keys.register(key: kVK_ANSI_V, command: true, option: true, control: true) { [weak self] in self?.runTool(.pastePlainText) }
        keys.register(key: kVK_ANSI_M, command: true, option: true, control: true) { [weak self] in self?.runTool(.micMute) }
        keys.register(key: kVK_ANSI_P, command: true, option: true, control: true) { [weak self] in self?.runTool(.teleprompter) }
        updateSwitcherHotKey()
    }

    private var switcherHotKey: UInt32?

    /// ⌥Tab belongs to the window switcher only while it's turned on
    private func updateSwitcherHotKey() {
        let want = settings.data.tools.windowSwitcher
        if want, switcherHotKey == nil {
            switcherHotKey = HotKeys.shared.register(key: kVK_Tab, option: true) { [weak self] in
                guard let self else { return }
                if self.switcher.isVisible { self.switcher.move(1) } else { self.switcher.show(withOption: true) }
            }
        } else if !want, let id = switcherHotKey {
            HotKeys.shared.unregister(id)
            switcherHotKey = nil
        }
    }

    func runTool(_ kind: ActionKind) {
        if keyboard.isVisible, kind != .micMute { keyboard.hide() }
        switch kind {
        case .clipboardHistory: clipboardPanel.toggle()
        case .pastePlainText: ClipboardManager.shared.pastePlainText()
        case .windowSwitcher: switcher.isVisible ? switcher.close() : switcher.show()
        case .micMute: SoundManager.shared.toggleMic()
        case .teleprompter: Teleprompter.shared.toggle()
        case .clothesline: Clothesline.shared.toggle()
        case .studio: Studio.shared.open()
        case .nextWallpaper: WallpaperManager.shared.next(on: NSScreen.withPointer)
        case .dynamicIsland:
            if DynamicIsland.shared.screen == nil {
                toast.show("No notch on this Mac. Turn on “Show on displays without a notch” in Dynamic Island settings", symbol: "capsule", on: NSScreen.withPointer)
            } else { DynamicIsland.shared.toggleExpanded(byController: true) }
        default: break
        }
        controllers.rumble(0.25)
        refreshHints()
    }

    /// A red mic in the menu bar while the microphone is muted
    private func updateMicItem() {
        let show = SoundManager.shared.micMuted && settings.data.tools.showMicIndicator
        if show, micItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            let img = NSImage(systemSymbolName: "mic.slash.fill", accessibilityDescription: "Microphone muted")?
                .withSymbolConfiguration(.init(paletteColors: [.systemRed]))
            item.button?.image = img
            item.button?.target = self
            item.button?.action = #selector(toggleMicFromMenu)
            item.button?.toolTip = "Microphone muted — click to unmute"
            micItem = item
        } else if !show, let item = micItem {
            NSStatusBar.system.removeStatusItem(item)
            micItem = nil
        }
    }

    @objc private func toggleMicFromMenu() { SoundManager.shared.toggleMic() }
    @objc private func menuClothesline() { Clothesline.shared.toggle() }
    @objc private func menuDesktopFiles() { Clothesline.shared.toggle(.desktop) }
    @objc private func menuStudio() { Studio.shared.open() }

    /// The Console Mode menu, opened from the island (for when its menu bar icon is hidden)
    private func showMenuAtIsland() {
        DynamicIsland.shared.toggleExpanded()
        rebuildMenu()
        guard let menu = statusItem.menu, let s = DynamicIsland.shared.screen else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: s.frame.midX - 100, y: s.frame.maxY - DynamicIsland.shared.notchSize.height - 4), in: nil)
    }

    private var thumbnailApplied: Bool?
    private var desktopIconsApplied: Bool?

    /// Hides (or shows) the files on the desktop. They stay in the Desktop tab of Recents.
    private func applyDesktopIcons() {
        let hide = settings.data.tools.hideDesktopIcons
        guard hide != desktopIconsApplied else { return }
        desktopIconsApplied = hide
        DispatchQueue.global(qos: .utility).async {
            func run(_ path: String, _ args: [String]) -> String {
                let p = Process(), pipe = Pipe()
                p.executableURL = URL(fileURLWithPath: path); p.arguments = args; p.standardOutput = pipe; p.standardError = Pipe()
                try? p.run(); p.waitUntilExit()
                return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            }
            let current = run("/usr/bin/defaults", ["read", "com.apple.finder", "CreateDesktop"])
            let isHidden = current == "0" || current.lowercased() == "false"
            // Already right (e.g. at launch): leave Finder alone so it doesn't flicker
            if isHidden == hide { return }
            _ = run("/usr/bin/defaults", ["write", "com.apple.finder", "CreateDesktop", "-bool", hide ? "false" : "true"])
            _ = run("/usr/bin/killall", ["Finder"])
        }
    }

    /// Optionally hide macOS's floating screenshot thumbnail, so screenshots go straight to the line
    private func applyScreenshotThumbnail() {
        let hide = settings.data.tools.hideScreenshotThumbnail
        guard hide != thumbnailApplied else { return }
        thumbnailApplied = hide
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        p.arguments = ["write", "com.apple.screencapture", "show-thumbnail", "-bool", hide ? "false" : "true"]
        try? p.run()
    }
    @objc private func menuClipboard() { runTool(.clipboardHistory) }
    @objc private func menuSwitcher() { runTool(.windowSwitcher) }
    @objc private func menuPrompter() { runTool(.teleprompter) }
    @objc private func menuIsland() { runTool(.dynamicIsland) }
    @objc private func menuKeepAwake(_ sender: NSMenuItem) {
        if sender.tag == 0 { KeepAwake.shared.turnOff() }
        else { KeepAwake.shared.turnOn(minutes: sender.tag < 0 ? nil : sender.tag) }
        refreshStatus()
    }
    @objc private func menuOutput(_ sender: NSMenuItem) { SoundManager.shared.setDefaultOutput(AudioDeviceID(sender.tag)) }
    @objc private func menuInput(_ sender: NSMenuItem) { SoundManager.shared.setDefaultInput(AudioDeviceID(sender.tag)) }

    func controllerConnected(name: String) {
        var text = "\(name) connected"
        if let b = controllers.batteryLevel { text += " — \(Int(b * 100))%" }
        toast.show(text, symbol: "gamecontroller.fill", tint: .systemBlue)
    }

    func navigate(_ dir: SnapNavigator.Direction) -> Bool {
        // Typing in a text box, or moving through a menu: the D-pad acts as arrow keys
        guard out.hasPermission, !snap.focusedIsTextInput(), !snap.menuOpen() else { return false }
        snap.jump(dir) { [weak self] found in
            guard !found, let self else { return }
            let arrow: ActionKind = dir == .up ? .arrowUp : dir == .down ? .arrowDown : dir == .left ? .arrowLeft : .arrowRight
            if let s = arrow.shortcut { self.out.tap(s) }
        }
        return true
    }

    func voiceTyping(_ start: Bool) {
        if start {
            if voice.isActive { voice.stop() } else { voice.start() }
        } else {
            voice.stop()
        }
    }

    func buttonsChanged(quickMenu: Bool) {
        refreshHints(quickMenu: quickMenu)
        // Holding the Quick Menu for a moment brings up the wheel
        if quickMenu, !wheel.isVisible, wheelShowWork == nil || wheelShowWork!.isCancelled {
            let w = DispatchWorkItem { [weak self] in self?.showWheel() }
            wheelShowWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: w)
        } else if !quickMenu {
            wheelShowWork?.cancel()
        }
    }

    /// Jump the pointer to the next (or previous) display, left to right, back where it last was there
    func switchDisplay(forward: Bool) {
        let screens = NSScreen.screens.sorted {
            $0.frame.minX != $1.frame.minX ? $0.frame.minX < $1.frame.minX : $0.frame.minY > $1.frame.minY
        }
        guard screens.count > 1, let primary = NSScreen.screens.first else {
            toast.show("Only one display is connected", symbol: "display")
            return
        }
        let here = NSScreen.withPointer
        let cg = Output.pointerLocation()
        if let here { pointerByDisplay[here.displayID] = cg }
        let i = screens.firstIndex { $0 == here } ?? 0
        let target = screens[(i + (forward ? 1 : screens.count - 1)) % screens.count]
        let f = target.frame
        // NSScreen is bottom-left based; pointer positions are top-left based
        let cgFrame = CGRect(x: f.minX, y: primary.frame.maxY - f.maxY, width: f.width, height: f.height)
        var dest = CGPoint(x: cgFrame.midX, y: cgFrame.midY)
        if let saved = pointerByDisplay[target.displayID], cgFrame.contains(saved) { dest = saved }
        out.movePointer(to: dest)
        followPointer(dest)
        let n = screens.firstIndex(of: target).map { $0 + 1 } ?? 1
        toast.show("\(target.localizedName)  ·  \(n) of \(screens.count)", symbol: "display", duration: 1.6, on: target)
        controllers.rumble(0.3)
        keyboard.followPointerScreen()
        refreshHints()
    }

    private var pointerByDisplay: [CGDirectDisplayID: CGPoint] = [:]
    private var edgeMonitor: Any?
    private var lastEdgeJump = Date.distantPast

    /// The Mac's mouse and trackpad can cross to another display anywhere along a side, too
    private func watchMouseEdges() {
        edgeMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] e in
            guard let self, e.cgEvent?.getIntegerValueField(.eventSourceUserData) != Output.eventTag,
                  Date().timeIntervalSince(self.lastEdgeJump) > 0.25 else { return }
            let loc = Output.pointerLocation()
            guard let dest = self.out.crossTarget(at: loc, dx: e.deltaX, dy: e.deltaY) else { return }
            self.lastEdgeJump = Date()
            CGWarpMouseCursorPosition(dest)
            CGAssociateMouseAndMouseCursorPosition(1)
        }
    }

    func showMessage(_ text: String) {
        toast.show(text, symbol: "exclamationmark.bubble.fill", tint: .systemOrange, duration: 4)
    }

    func keyboardTouch(_ point: CGPoint?) -> Bool { keyboard.isVisible && keyboard.touch(point) }

    // MARK: Button hints

    private func refreshHints(quickMenu: Bool = false) {
        let mode = settings.data.hintsMode
        guard mode != .off, controllerMode, !controllers.paused, !controlCenter.isVisible else { hints.hide(); return }
        let style = settings.effectiveProfile.style
        func g(_ b: PadButton) -> (String, NSColor) {
            if style == .xbox {
                switch b {
                case .cross: return ("A", .systemGreen)
                case .circle: return ("B", .systemRed)
                case .square: return ("X", .systemBlue)
                case .triangle: return ("Y", .systemYellow)
                case .options: return ("☰", .white)
                case .l2: return ("LT", .white)
                case .r2: return ("RT", .white)
                case .r3: return ("RS", .white)
                default: return (b.glyph, .white)
                }
            }
            switch b {
            case .cross: return ("✕", NSColor(calibratedRed: 0.5, green: 0.65, blue: 1, alpha: 1))
            case .circle: return ("○", NSColor(calibratedRed: 1, green: 0.42, blue: 0.45, alpha: 1))
            case .square: return ("□", NSColor(calibratedRed: 1, green: 0.55, blue: 0.85, alpha: 1))
            case .triangle: return ("△", NSColor(calibratedRed: 0.3, green: 0.85, blue: 0.7, alpha: 1))
            default: return (b.glyph, .white)
            }
        }
        var items: [(glyph: String, color: NSColor, title: String)] = []
        func add(_ b: PadButton, _ title: String) { let x = g(b); items.append((x.0, x.1, title)) }
        if keyboard.isVisible {
            add(.cross, "Type"); add(.square, "Delete"); add(.r3, "Space"); add(.l2, "Shift")
            add(.r2, "Return"); add(.circle, "Close")
        } else {
            for b in [PadButton.cross, .circle, .square, .triangle, .options] {
                let bind = settings.binding(for: b, quickMenu: quickMenu)
                guard bind.press.kind != .none else { continue }
                var title = bind.press.kind == .shortcut ? bind.press.title : bind.press.kind.shortTitle
                if bind.hold.kind == .voiceTyping || bind.hold.kind == .siri {
                    title += " (hold: \(bind.hold.kind.shortTitle))"
                }
                add(b, title)
            }
            if !quickMenu { add(.l2, "Quick Menu") }
            if quickMenu {
                for b in [PadButton.l1, .r1, .l3] {
                    let kind = settings.binding(for: b, quickMenu: true).press.kind
                    guard kind != .none, kind != .shortcut else { continue }
                    if kind == .nextDisplay || kind == .previousDisplay, NSScreen.screens.count < 2 { continue }
                    add(b, kind.shortTitle)
                }
            }
        }
        hints.scale = displayScaler.pointRatio
        hints.bottomInset = keyboard.isVisible ? keyboard.topEdge : 0
        hints.anchorScreen = keyboard.isVisible ? keyboard.currentScreen : nil
        hints.show(items, autoHideAfter: mode == .autoHide ? 4 : nil)
    }

    /// The stick or touchpad moved the pointer: aim with the circle again instead of the D-pad highlight
    func pointerMovedByController() { keyboard.clearFocus() }

    /// The keyboard or Control Center is open, so buttons and the left stick drive it
    var keyboardVisible: Bool {
        keyboard.isVisible || controlCenter.isVisible || clipboardPanel.isVisible || switcher.isVisible
    }

    var buttonsCaptured: Bool {
        wheel.isVisible || keyboardVisible || Clothesline.shared.ownsController || Teleprompter.shared.isVisible || (DynamicIsland.shared.expanded && DynamicIsland.shared.openedByController)
    }

    var stickNavigates: Bool { controlCenter.isVisible || clipboardPanel.isVisible || switcher.isVisible }

    func toggleKeyboard() {
        keyboard.keySize = CGFloat(settings.data.keyboardKeySize)
        keyboard.pointRatio = displayScaler.pointRatio
        keyboard.toggle()
    }

    /// PS5 keyboard controls while the keyboard is open
    func keyboardButton(_ button: PadButton, down: Bool) -> Bool {
        if controlCenter.isVisible {
            if down, controlCenter.handle(button) { controllers.rumble(0.25) }
            return true
        }
        // Quick Menu wheel: ✕ picks the highlighted slice right away, ○ closes without doing anything
        if wheel.isVisible, button == .cross || button == .circle {
            guard down else { return true }
            let picked = button == .cross ? wheel.highlighted : nil
            if button == .cross, picked == nil { return true }
            _ = wheel.hide()
            wheelShowWork?.cancel()
            if let picked { controllers.perform(Action(kind: picked), phase: .tap) }
            controllers.rumble(0.25)
            return true
        }
        if clipboardPanel.isVisible {
            if down, clipboardPanel.handle(button) { controllers.rumble(0.2) }
            return true
        }
        if switcher.isVisible {
            if down, switcher.handle(button) { controllers.rumble(0.2) }
            return true
        }
        // Recents uses the normal cursor: point, hold ✕ and move to drag, let go to drop. Only ○ closes it.
        if Clothesline.shared.ownsController, button == .circle {
            if down { Clothesline.shared.hide() }
            return true
        }
        if Clothesline.shared.ownsController, button == .l1 || button == .r1 {
            if down { Clothesline.shared.select(button == .l1 ? .recents : .desktop) }
            return true
        }
        // Island open: buttons are shortcuts, except when the pointer is on it, where ✕ just clicks
        if DynamicIsland.shared.expanded, DynamicIsland.shared.openedByController, !keyboard.isVisible, !DynamicIsland.shared.pointerInside {
            if button == .cross {
                // Clicking somewhere else closes the island and clicks there
                if down { DynamicIsland.shared.toggleExpanded() }
                return false
            }
            guard down else { return true }
            if DynamicIsland.shared.handle(button) { controllers.rumble(0.2); return true }
            return false
        }
        if !keyboard.isVisible {
            // Teleprompter: ✕ play/pause, D-pad lines and speed, △ restart, ○ close; everything else works as usual
            guard Teleprompter.shared.isVisible else { return false }
            guard down else { return [.cross, .up, .down, .left, .right, .triangle, .circle].contains(button) }
            if Teleprompter.shared.handle(button) { controllers.rumble(0.2); return true }
            return false
        }
        // ✕ types the highlighted key after D-pad navigation; otherwise it clicks under the circle
        if button == .cross {
            guard down else { return true }
            guard keyboard.activateFocused() else { return false }
            controllers.rumble(0.3)
            return true
        }
        let handled: Set<PadButton> = [.square, .triangle, .circle, .l1, .r1, .r2, .l2, .r3, .l3, .options, .create,
                                       .up, .down, .left, .right, .touchpad]
        guard handled.contains(button) else { return false }
        if button == .touchpad && !settings.data.swipeTyping { return false }
        guard down else { return true }
        switch button {
        case .up: keyboard.moveFocus(.up)
        case .down: keyboard.moveFocus(.down)
        case .left: keyboard.moveFocus(.left)
        case .right: keyboard.moveFocus(.right)
        case .square: keyboard.backspace()
        case .r3: keyboard.typeSpace()
        case .triangle, .circle, .options: keyboard.hide()
        case .l1: keyboard.cursorLeft()
        case .r1: if !keyboard.nextSuggestion() { keyboard.cursorRight() }
        case .l3: voiceTyping(true)
        case .touchpad: break   // the touchpad types (tap or swipe) while the keyboard is open
        case .r2: keyboard.returnKey()
        case .l2: keyboard.toggleShift()
        case .create: keyboard.toggleSymbols()
        default: break
        }
        controllers.rumble(0.3)
        return true
    }

    // MARK: Controller mode (circle + bigger screen)

    private func setControllerMode(_ on: Bool) {
        let on = on && settings.data.enabled
        guard on != controllerMode else { return }
        controllerMode = on
        status.controllerMode = on
        if on {
            if settings.data.hintsMode == .always { DispatchQueue.main.async { [weak self] in self?.refreshHints() } }
            shrinkWork?.cancel()
            if displayScaler.scaleUp(factor: settings.data.screenScale) {
                lastDisplayChange = Date()
                keyboard.pointRatio = displayScaler.pointRatio
            }
            lastPointer = Output.pointerLocation()
            followPointer()
            updateCursorVisibility()
            let t = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in self?.tick() }
            RunLoop.main.add(t, forMode: .common)
            followTimer = t
        } else {
            followTimer?.invalidate()
            followTimer = nil
            ringPanel.orderOut(nil)
            hints.hide()
            keyboard.clearFocus()   // using the mouse: bring the arrow back
            // Back to normal size once you've stuck with the mouse for a moment
            shrinkWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.controllerMode else { return }
                if self.displayScaler.restore() {
                    self.lastDisplayChange = Date()
                    self.keyboard.pointRatio = 1
                }
            }
            shrinkWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
        }
    }

    private func tick() {
        let now = Date()
        let p = Output.pointerLocation()
        // Only move the circle when the pointer actually moved (no window-server traffic while still)
        defer { if p != lastPointer { followPointer(p) }; lastPointer = p; keepArrowHidden() }
        // The pointer jumps when the screen size changes; don't mistake that for the mouse
        guard now.timeIntervalSince(lastDisplayChange) > 2 else { return }
        if p != lastPointer,
           now.timeIntervalSince(out.lastPointerPost) > 0.15,
           now.timeIntervalSince(lastControllerActivity) > 0.35,
           !controllers.sticksDeflected {
            setControllerMode(false)   // the mouse or trackpad moved it
        }
    }

    // MARK: Hiding the cursor while typing

    private var arrowHidden = false

    /// While you type with the D-pad, neither the circle nor the arrow is shown
    private func updateCursorVisibility() {
        // Only with the controller: opened from the menu with a mouse, keep the arrow
        let typing = (keyboard.isVisible && keyboard.focusActive || controlCenter.isVisible) && controllerMode
            || DynamicIsland.shared.hidesPointer
        if typing || idleHidden {
            ringPanel.orderOut(nil)
            if !arrowHidden {
                CGDisplayHideCursor(CGMainDisplayID())
                hideCount = 1
                arrowHidden = true
            }
        } else {
            showArrow()
            if controllerMode { followPointer(); ringPanel.orderFrontRegardless() }
        }
    }

    private func showArrow() {
        guard arrowHidden else { return }
        for _ in 0..<max(1, hideCount) { CGDisplayShowCursor(CGMainDisplayID()) }
        hideCount = 0
        arrowHidden = false
    }

    private var hideCount = 0

    // MARK: Hide the pointer when idle

    private var idleHidden = false
    private var lastPointerActivity = Date()
    private var idleMonitors: [Any] = []
    private var idleTimer: Timer?

    private func startIdleHiding() {
        let kinds: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
                                            .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        // Controller pointer moves are real mouse events too, so these catch both
        if let g = NSEvent.addGlobalMonitorForEvents(matching: kinds, handler: { [weak self] _ in self?.pointerMoved() }) { idleMonitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: kinds, handler: { [weak self] e in self?.pointerMoved(); return e }) { idleMonitors.append(l) }
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.checkIdle() }
        RunLoop.main.add(t, forMode: .common)
        idleTimer = t
    }

    private func pointerMoved() {
        lastPointerActivity = Date()
        if idleHidden { idleHidden = false; updateCursorVisibility() }
    }

    private func checkIdle() {
        let d = settings.data
        let shouldHide = d.autoHideCursor && !controllers.paused        // games manage their own pointer
            && NSEvent.pressedMouseButtons == 0
            && Date().timeIntervalSince(lastPointerActivity) >= d.cursorHideSeconds
        guard shouldHide != idleHidden else { return }
        idleHidden = shouldHide
        updateCursorVisibility()
    }

    /// Swift hides CGCursorIsVisible, but CoreGraphics still has it
    private static let cursorIsVisible: (@convention(c) () -> Int32)? = {
        guard let f = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGCursorIsVisible") else { return nil }
        return unsafeBitCast(f, to: (@convention(c) () -> Int32).self)
    }()

    /// Some apps force the arrow back on (cursor changes, windows opening); hide it again
    private func keepArrowHidden() {
        guard arrowHidden, hideCount < 8, let isVisible = Self.cursorIsVisible, isVisible() != 0 else { return }
        CGDisplayHideCursor(CGMainDisplayID())
        hideCount += 1
    }

    /// Lets this background app hide the arrow (macOS normally only allows the frontmost app)
    private func allowBackgroundCursorHiding() {
        typealias DefaultConnFn = @convention(c) () -> Int32
        typealias SetPropFn = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
        let handle = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        guard let a = dlsym(handle, "_CGSDefaultConnection"),
              let b = dlsym(handle, "CGSSetConnectionProperty") else { return }
        let conn = unsafeBitCast(a, to: DefaultConnFn.self)()
        _ = unsafeBitCast(b, to: SetPropFn.self)(conn, conn, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
    }

    // MARK: Circle

    private func buildRing() {
        let size = settings.data.circleSize + 16
        ringPanel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: size, height: size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        ringPanel.isOpaque = false
        ringPanel.backgroundColor = .clear
        ringPanel.hasShadow = false
        ringPanel.hidesOnDeactivate = false
        ringPanel.ignoresMouseEvents = true
        ringPanel.level = .screenSaver
        ringPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        ringView = RingView(frame: NSRect(x: 0, y: 0, width: size, height: size))
        ringView.diameter = settings.data.circleSize
        ringPanel.contentView = ringView
    }

    private func followPointer(_ cg: CGPoint? = nil) {
        let loc = cg ?? Output.pointerLocation()
        let maxY = NSScreen.screens.first?.frame.maxY ?? 0
        let s = ringPanel.frame.size
        ringPanel.setFrameOrigin(NSPoint(x: loc.x - s.width / 2, y: maxY - loc.y - s.height / 2))
    }

    // MARK: Taking over from Controller Cursor

    /// Console Mode replaces the older Controller Cursor app: bring over its settings once,
    /// quit it (it puts the normal cursor and screen size back as it quits), and move it to the Trash.
    private func replaceControllerCursor() {
        let oldID = "com.nate.controllercursor"
        if !UserDefaults.standard.bool(forKey: "importedControllerCursor"),
           let old = UserDefaults(suiteName: oldID) {
            if let ring = old.object(forKey: "ringSize") as? Double { settings.data.circleSize = ring }
            if let scale = old.object(forKey: "screenScale") as? Double { settings.data.screenScale = scale }
            if let keys = old.object(forKey: "keyboardKeySize") as? Double { settings.data.keyboardKeySize = keys }
            UserDefaults.standard.set(true, forKey: "importedControllerCursor")
        }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: oldID)
        running.forEach { $0.terminate() }
        // Give it a moment to quit, then move it to the Trash (recoverable)
        DispatchQueue.main.asyncAfter(deadline: .now() + (running.isEmpty ? 0 : 1.5)) {
            NSRunningApplication.runningApplications(withBundleIdentifier: oldID).forEach { $0.forceTerminate() }
            var urls: [URL] = []
            if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: oldID) { urls.append(u) }
            for dir in ["/Applications", NSHomeDirectory() + "/Applications"] {
                let u = URL(fileURLWithPath: dir).appendingPathComponent("Controller Cursor.app")
                if FileManager.default.fileExists(atPath: u.path), !urls.contains(u) { urls.append(u) }
            }
            let ownPath = Bundle.main.bundleURL.standardizedFileURL
            let toTrash = urls.filter { $0.standardizedFileURL != ownPath }
            if !toTrash.isEmpty { NSWorkspace.shared.recycle(toTrash) { _, _ in } }
        }
    }

    // MARK: ControllerKeys

    private func controllerKeysApps() -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter {
            ($0.bundleIdentifier ?? "").contains("XboxControllerMapper") || ($0.localizedName ?? "") == "ControllerKeys"
        }
    }

    @objc func quitControllerKeys() {
        controllerKeysApps().forEach { $0.terminate() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.refreshStatus() }
    }

    // MARK: Menu bar

    private func buildMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "gamecontroller.fill", accessibilityDescription: "Console Mode")
        rebuildMenu()
    }

    private func rebuildMenu() {
        guard statusItem != nil else { return }
        let menu = NSMenu()

        // What's connected, at a glance
        if status.connected {
            var line = status.controllerName
            if let b = status.battery { line += " · \(Int(b * 100))%" + (status.charging ? " charging" : "") }
            let info = item(line, nil, symbol: "gamecontroller.fill")
            info.isEnabled = false
            menu.addItem(info)
        } else {
            menu.addItem(item("Connect a Controller…", #selector(openBluetooth), symbol: "gamecontroller"))
        }
        if let game = status.pausedForGame {
            let paused = item("Paused while \(game) is open", nil, symbol: "pause.circle")
            paused.isEnabled = false
            menu.addItem(paused)
            menu.addItem(item("Keep Console Mode On in \(game)", #selector(menuKeepOnHere), symbol: "play.circle"))
        }
        if !status.hasAccessibility {
            menu.addItem(item("Allow Accessibility…", #selector(openAccessibility), symbol: "exclamationmark.triangle.fill"))
        }
        if status.controllerKeysRunning {
            menu.addItem(item("Quit ControllerKeys", #selector(quitControllerKeys), symbol: "exclamationmark.triangle.fill"))
        }
        menu.addItem(.separator())

        // Controller
        let enabled = item("Use Controller", #selector(toggleEnabled), symbol: "dpad.fill")
        enabled.state = settings.data.enabled ? .on : .off
        menu.addItem(enabled)
        let profMenu = NSMenu()
        for prof in settings.data.profiles {
            let pi = NSMenuItem(title: prof.name, action: #selector(pickProfile(_:)), keyEquivalent: "")
            pi.representedObject = prof.id
            pi.target = self
            pi.state = prof.id == settings.data.activeProfileID ? .on : .off
            profMenu.addItem(pi)
        }
        let profItem = item("Buttons: \(settings.activeProfile.name)", nil, symbol: "circle.grid.cross")
        profItem.submenu = profMenu
        menu.addItem(profItem)
        menu.addItem(item("Keyboard", #selector(menuKeyboard), symbol: "keyboard"))
        menu.addItem(.separator())

        // Tools, with their real shortcuts shown the macOS way
        menu.addItem(item("Recents", #selector(menuClothesline), symbol: "clock.arrow.circlepath", key: "t", mods: [.control, .option]))
        menu.addItem(item("Desktop Files", #selector(menuDesktopFiles), symbol: "menubar.dock.rectangle", key: "d", mods: [.control, .option]))
        menu.addItem(item("Clipboard History", #selector(menuClipboard), symbol: "doc.on.clipboard", key: "v", mods: [.control, .command]))
        menu.addItem(item("Window Switcher", #selector(menuSwitcher), symbol: "rectangle.on.rectangle", key: "\t", mods: [.option]))
        menu.addItem(item(Teleprompter.shared.isVisible ? "Close Teleprompter" : "Teleprompter", #selector(menuPrompter),
                          symbol: "text.viewfinder", key: "p", mods: [.control, .option, .command]))
        menu.addItem(item("Studio", #selector(menuStudio), symbol: "video.badge.waveform"))
        menu.addItem(.separator())

        // Sound and staying awake
        let sound = SoundManager.shared
        let soundMenu = NSMenu()
        soundMenu.addItem(item(sound.micMuted ? "Unmute Microphone" : "Mute Microphone", #selector(toggleMicFromMenu),
                               symbol: sound.micMuted ? "mic.fill" : "mic.slash.fill", key: "m", mods: [.control, .option, .command]))
        soundMenu.addItem(.separator())
        soundMenu.addItem(menuHeader("Output"))
        for d in sound.outputs {
            let i = item(d.name, #selector(menuOutput(_:)))
            i.tag = Int(d.id)
            i.state = d.id == sound.defaultOutput ? .on : .off
            soundMenu.addItem(i)
        }
        soundMenu.addItem(menuHeader("Microphone"))
        for d in sound.inputs {
            let i = item(d.name, #selector(menuInput(_:)))
            i.tag = Int(d.id)
            i.state = d.id == sound.defaultInput ? .on : .off
            soundMenu.addItem(i)
        }
        let soundItem = item(sound.micMuted ? "Sound · Mic Off" : "Sound", nil, symbol: sound.micMuted ? "mic.slash.fill" : "speaker.wave.2.fill")
        soundItem.submenu = soundMenu
        menu.addItem(soundItem)

        let awake = KeepAwake.shared
        let awakeMenu = NSMenu()
        for (title, tag) in [("Off", 0), ("30 Minutes", 30), ("1 Hour", 60), ("2 Hours", 120), ("Until I Turn It Off", -1)] {
            let i = item(title, #selector(menuKeepAwake(_:)))
            i.tag = tag
            i.state = (tag == 0 && !awake.isOn) || (tag == -1 && awake.forever) ? .on : .off
            awakeMenu.addItem(i)
        }
        let awakeItem = item(awake.isOn ? "Keep Awake · On" : "Keep Awake", nil, symbol: "cup.and.saucer.fill")
        awakeItem.submenu = awakeMenu
        menu.addItem(awakeItem)
        menu.addItem(.separator())

        menu.addItem(item("Settings…", #selector(openSettings), symbol: "gearshape", key: ","))
        menu.addItem(item("Check for Updates…", #selector(checkUpdates), symbol: "arrow.down.circle"))
        menu.addItem(item("Quit Console Mode", #selector(quit), symbol: "power", key: "q"))
        statusItem.menu = menu
        statusItem.button?.appearsDisabled = !settings.data.enabled
    }

    @objc private func openBluetooth() {
        if let u = URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings") { NSWorkspace.shared.open(u) }
    }

    private func item(_ title: String, _ action: Selector?, symbol: String? = nil, key: String = "",
                      mods: NSEvent.ModifierFlags = [.command]) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = self
        if !key.isEmpty { i.keyEquivalentModifierMask = mods }
        if let symbol { i.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        return i
    }

    private func menuHeader(_ title: String) -> NSMenuItem {
        if #available(macOS 14.0, *) { return NSMenuItem.sectionHeader(title: title) }
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }


    @objc private func toggleEnabled() { settings.data.enabled.toggle() }
    @objc private func pickProfile(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID { settings.data.activeProfileID = id }
    }
    @objc private func menuKeyboard() { toggleKeyboard() }
    @objc private func checkUpdates() {
        updater.check(install: true)
        openSettings()
    }

    @objc func openAccessibility() {
        _ = CGRequestPostEventAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func openSettings() {
        if settingsWindow == nil {
            let view = SettingsView(status: status, live: controllers.live, updater: updater, actions: SettingsActions(
                openAccessibility: { [weak self] in self?.openAccessibility() },
                quitControllerKeys: { [weak self] in self?.quitControllerKeys() },
                testRumble: { [weak self] in self?.controllers.rumble(0.8) }
            ))
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 560),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.title = "Console Mode"
            w.titlebarAppearsTransparent = true
            w.toolbarStyle = .unified
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: view)
            w.setFrameAutosaveName("ConsoleModeSettings")
            if !w.setFrameUsingName("ConsoleModeSettings") { w.center() }
            settingsWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func quit() {
        showArrow()
        displayScaler.restore()
        NSApp.terminate(nil)
    }
}
