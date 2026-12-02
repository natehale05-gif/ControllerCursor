import AppKit
import Carbon

/// Settings for the built-in tools (sound, clipboard, monitor, teleprompter, optimizer, windows)
struct ToolSettings: Codable, Equatable {
    // Sound
    var appVolumes: [String: Double] = [:]          // bundle ID → 0…2 (1 = normal)
    var micMuted = false
    var showMicIndicator = true

    // Clipboard
    var clipboardHistory = true
    var historyLimit = 200
    var snippetsEnabled = true
    var snippets: [Snippet] = [
        Snippet(trigger: ";date", text: "{date}"),
        Snippet(trigger: ";time", text: "{time}"),
        Snippet(trigger: ";shrug", text: "¯\\_(ツ)_/¯"),
    ]

    // System monitor
    var monitorInMenuBar = true
    var monitorCPU = true
    var monitorMemory = true
    var monitorNetwork = false
    var monitorGPU = false
    var monitorAlerts = true

    // Teleprompter
    var script = "Welcome! Paste your script here.\n\nPress ✕ on the controller to start or pause. The D-pad changes speed and jumps between lines."
    var prompterMode: PrompterMode = .wordTracking
    var prompterSpeed = 2.5                         // words per second for auto-scroll
    var prompterFontSize = 22.0
    var prompterWidth = 420.0
    var prompterHeight = 150.0
    var prompterFollowsPointer = false

    // Optimizer
    var optimizeClipboard = true
    var optimizeScreenshots = true
    var optimizeRecordings = true
    var watchedFolders: [String] = []
    var dropZone = true
    var keepOriginals = true
    var imageQuality = 0.8
    var opaquePNGToJPEG = false
    var maxVideoHeight = 1080
    var fitUnderMB = 10.0                           // 0 = off

    // Windows
    var windowSwitcher = true

    // Dynamic Island
    var islandEnabled = true
    var islandAllScreens = false
    var islandMedia = true
    var islandCalendar = true
    var islandDownloads = true
    var islandMessages = true
    var islandWeather = true
    var islandShelf = true
    var islandGestures = true

    // Clothesline
    var clotheslineCaptures = true
    var clotheslineAutoShow = true
    var hideScreenshotThumbnail = false
    var hideDesktopIcons = false

    // Menu bar
    var hideConsoleModeIcon = false

    // Wallpapers
    var wallpapers: [String: DisplayWallpaper] = [:]     // display UUID → settings
    var wallpaperSpan = false
    var wallpaperAllSpaces = true
    var wallpaperGrain = 0.0
    var roundedCorners = false

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ToolSettings()
        func v<T: Decodable>(_ k: CodingKeys, _ fallback: T) -> T { (try? c.decode(T.self, forKey: k)) ?? fallback }
        appVolumes = v(.appVolumes, d.appVolumes)
        micMuted = v(.micMuted, d.micMuted)
        showMicIndicator = v(.showMicIndicator, d.showMicIndicator)
        clipboardHistory = v(.clipboardHistory, d.clipboardHistory)
        historyLimit = v(.historyLimit, d.historyLimit)
        snippetsEnabled = v(.snippetsEnabled, d.snippetsEnabled)
        snippets = v(.snippets, d.snippets)
        monitorInMenuBar = v(.monitorInMenuBar, d.monitorInMenuBar)
        monitorCPU = v(.monitorCPU, d.monitorCPU)
        monitorMemory = v(.monitorMemory, d.monitorMemory)
        monitorNetwork = v(.monitorNetwork, d.monitorNetwork)
        monitorGPU = v(.monitorGPU, d.monitorGPU)
        monitorAlerts = v(.monitorAlerts, d.monitorAlerts)
        script = v(.script, d.script)
        prompterMode = v(.prompterMode, d.prompterMode)
        prompterSpeed = v(.prompterSpeed, d.prompterSpeed)
        prompterFontSize = v(.prompterFontSize, d.prompterFontSize)
        prompterWidth = v(.prompterWidth, d.prompterWidth)
        prompterHeight = v(.prompterHeight, d.prompterHeight)
        prompterFollowsPointer = v(.prompterFollowsPointer, d.prompterFollowsPointer)
        optimizeClipboard = v(.optimizeClipboard, d.optimizeClipboard)
        optimizeScreenshots = v(.optimizeScreenshots, d.optimizeScreenshots)
        optimizeRecordings = v(.optimizeRecordings, d.optimizeRecordings)
        watchedFolders = v(.watchedFolders, d.watchedFolders)
        dropZone = v(.dropZone, d.dropZone)
        keepOriginals = v(.keepOriginals, d.keepOriginals)
        imageQuality = v(.imageQuality, d.imageQuality)
        opaquePNGToJPEG = v(.opaquePNGToJPEG, d.opaquePNGToJPEG)
        maxVideoHeight = v(.maxVideoHeight, d.maxVideoHeight)
        fitUnderMB = v(.fitUnderMB, d.fitUnderMB)
        windowSwitcher = v(.windowSwitcher, d.windowSwitcher)
        islandEnabled = v(.islandEnabled, d.islandEnabled)
        islandAllScreens = v(.islandAllScreens, d.islandAllScreens)
        islandMedia = v(.islandMedia, d.islandMedia)
        islandCalendar = v(.islandCalendar, d.islandCalendar)
        islandDownloads = v(.islandDownloads, d.islandDownloads)
        islandMessages = v(.islandMessages, d.islandMessages)
        islandWeather = v(.islandWeather, d.islandWeather)
        islandShelf = v(.islandShelf, d.islandShelf)
        islandGestures = v(.islandGestures, d.islandGestures)
        clotheslineCaptures = v(.clotheslineCaptures, d.clotheslineCaptures)
        clotheslineAutoShow = v(.clotheslineAutoShow, d.clotheslineAutoShow)
        hideScreenshotThumbnail = v(.hideScreenshotThumbnail, d.hideScreenshotThumbnail)
        hideDesktopIcons = v(.hideDesktopIcons, d.hideDesktopIcons)
        hideConsoleModeIcon = v(.hideConsoleModeIcon, d.hideConsoleModeIcon)
        wallpapers = v(.wallpapers, d.wallpapers)
        wallpaperSpan = v(.wallpaperSpan, d.wallpaperSpan)
        wallpaperAllSpaces = v(.wallpaperAllSpaces, d.wallpaperAllSpaces)
        wallpaperGrain = v(.wallpaperGrain, d.wallpaperGrain)
        roundedCorners = v(.roundedCorners, d.roundedCorners)
    }
}

struct DisplayWallpaper: Codable, Equatable {
    enum Fit: String, Codable, CaseIterable { case fill, fit, extend }
    var light: String?             // file name in the wallpaper library
    var dark: String?
    var fit: Fit = .fill
    var slideshowMinutes = 0       // 0 = off
    var shuffle = false
    var lastChange = Date.distantPast
}

struct Snippet: Codable, Equatable, Identifiable, Hashable {
    var id = UUID()
    var trigger: String
    var text: String
}

enum PrompterMode: String, Codable, CaseIterable, Identifiable {
    case wordTracking, classic, voiceActivated
    var id: String { rawValue }
    var title: String {
        switch self {
        case .wordTracking: return "Word Tracking"
        case .classic: return "Auto-Scroll"
        case .voiceActivated: return "Scroll While Speaking"
        }
    }
    var detail: String {
        switch self {
        case .wordTracking: return "Highlights each word as you say it, using Apple's speech recognition."
        case .classic: return "Scrolls at a steady speed. No microphone."
        case .voiceActivated: return "Scrolls while you talk and waits when you pause."
        }
    }
}

// MARK: - Global keyboard shortcuts

/// System-wide hotkeys (they work in any app) using the Carbon hotkey API
final class HotKeys {
    static let shared = HotKeys()
    private var handlers: [UInt32: () -> Void] = [:]
    private var refs: [UInt32: EventHotKeyRef] = [:]
    private var nextID: UInt32 = 1

    private init() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            DispatchQueue.main.async { HotKeys.shared.handlers[hk.id]?() }
            return noErr
        }, 1, &spec, nil, nil)
    }

    /// Registers ⌘/⌥/⌃/⇧ + key; returns an id for unregistering
    @discardableResult
    func register(key: Int, command: Bool = false, option: Bool = false, control: Bool = false, shift: Bool = false,
                  _ handler: @escaping () -> Void) -> UInt32 {
        var mods: UInt32 = 0
        if command { mods |= UInt32(cmdKey) }
        if option { mods |= UInt32(optionKey) }
        if control { mods |= UInt32(controlKey) }
        if shift { mods |= UInt32(shiftKey) }
        let id = nextID
        nextID += 1
        var ref: EventHotKeyRef?
        let hkID = EventHotKeyID(signature: OSType(0x434D4F44), id: id)
        if RegisterEventHotKey(UInt32(key), mods, hkID, GetApplicationEventTarget(), 0, &ref) == noErr, let ref {
            refs[id] = ref
            handlers[id] = handler
        }
        return id
    }

    func unregister(_ id: UInt32) {
        if let r = refs.removeValue(forKey: id) { UnregisterEventHotKey(r) }
        handlers[id] = nil
    }
}
