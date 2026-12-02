import SwiftUI
import UniformTypeIdentifiers

// MARK: - Sound

struct SoundPane: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var sound = SoundManager.shared

    var body: some View {
        Form {
            Section("Devices") {
                Picker("Output", selection: SwiftUI.Binding(get: { sound.defaultOutput }, set: { sound.setDefaultOutput($0) })) {
                    ForEach(sound.outputs) { Text($0.name).tag($0.id) }
                }
                Picker("Microphone", selection: SwiftUI.Binding(get: { sound.defaultInput }, set: { sound.setDefaultInput($0) })) {
                    ForEach(sound.inputs) { Text($0.name).tag($0.id) }
                }
                Toggle("Mute microphone", isOn: SwiftUI.Binding(get: { sound.micMuted }, set: { sound.setMicMuted($0) }))
                Toggle("Show a red mic in the menu bar while muted", isOn: $settings.data.tools.showMicIndicator)
                Text("⌃⌥⌘M mutes and unmutes from any app. You can also put Mute Microphone on a controller button.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                if sound.apps.isEmpty {
                    Text("Apps playing sound show up here.").foregroundStyle(.secondary)
                }
                ForEach(sound.apps) { app in
                    HStack(spacing: 10) {
                        if let icon = app.icon { Image(nsImage: icon).resizable().frame(width: 22, height: 22) }
                        Text(app.name).frame(width: 150, alignment: .leading).lineLimit(1)
                        Slider(value: SwiftUI.Binding(get: { sound.volume(for: app.bundleID) },
                                                      set: { sound.setVolume($0, for: app.bundleID) }), in: 0...2)
                        Text("\(Int(sound.volume(for: app.bundleID) * 100))%").monospacedDigit().frame(width: 48, alignment: .trailing)
                        Button { sound.setVolume(1, for: app.bundleID) } label: { Image(systemName: "arrow.uturn.backward") }
                            .buttonStyle(.borderless).help("Back to 100%")
                    }
                }
                if let m = sound.mixerMessage { Text(m).font(.caption).foregroundStyle(.orange) }
            } header: {
                Text("App Volume")
            } footer: {
                Text("Turn an app down, mute it, or boost it up to 200%. Needs macOS 14.2 or later, and asks once for System Audio Recording permission. Apps at 100% are left untouched.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { sound.refresh(); sound.paneOpen = true }
        .onDisappear { sound.paneOpen = false }
    }
}

// MARK: - Clipboard & snippets

struct ClipboardPane: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var clip = ClipboardManager.shared

    var body: some View {
        Form {
            Section("Clipboard History") {
                Toggle("Keep clipboard history", isOn: $settings.data.tools.clipboardHistory)
                Picker("Keep", selection: $settings.data.tools.historyLimit) {
                    ForEach([50, 100, 200, 500, 1000], id: \.self) { Text("Last \($0) items").tag($0) }
                }
                HStack {
                    Text("\(clip.items.count) items saved · \(clip.items.filter(\.pinned).count) pinned").foregroundStyle(.secondary)
                    Spacer()
                    Button("Clear History") { clip.clearUnpinned() }
                }
                Text("⌃⌘V opens the history (search, ↩ paste, ⇧↩ paste as plain text, ⌘P pin). ⌃⌥⌘V pastes what you copied without its formatting. Passwords from password managers are never saved.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Add new screenshots and recordings to Recents", isOn: $settings.data.tools.clotheslineCaptures)
                Toggle("Show Recents for a moment after a screenshot", isOn: $settings.data.tools.clotheslineAutoShow)
                Toggle("Hide macOS's floating screenshot thumbnail", isOn: $settings.data.tools.hideScreenshotThumbnail)
                Toggle("Hide the files on my desktop", isOn: $settings.data.tools.hideDesktopIcons)
                HStack {
                    Button("Show Recents") { Clothesline.shared.toggle() }
                    Button("Show Desktop Files") { Clothesline.shared.toggle(.desktop) }
                }
            } header: {
                Text("Recents")
            } footer: {
                Text("⌃⌥T shows Recents under the menu bar: your screenshots, recordings and things you copy. Drag any of them into an app or folder. Double-click opens, right-click for more. ⌃⌥F searches, including words inside screenshots. ⌃⌥D opens the Desktop tab: everything on your desktop, even with the icons hidden. Tab key or L1/R1 switches tabs.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Expand snippets as you type", isOn: $settings.data.tools.snippetsEnabled)
                ForEach($settings.data.tools.snippets) { $snip in
                    HStack(alignment: .top) {
                        TextField("e.g. ;addr", text: $snip.trigger).frame(width: 120).font(.body.monospaced())
                        TextField("Text", text: $snip.text, axis: .vertical).lineLimit(1...4)
                        Button { settings.data.tools.snippets.removeAll { $0.id == snip.id } } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                    }
                }
                Button("Add Snippet") { settings.data.tools.snippets.append(Snippet(trigger: "", text: "")) }
            } header: {
                Text("Snippets")
            } footer: {
                Text("Type a trigger anywhere and it's replaced with the text. Use {date}, {time}, {weekday} and {clipboard} for things that change. Snippets never expand in password fields.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - System monitor

struct MonitorPane: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var monitor = SystemMonitor.shared
    @ObservedObject var awake = KeepAwake.shared

    /// The System page: monitor, then window switcher, keep awake and capture
    var body: some View {
        Form {
            sections
            WindowsToolPane(settings: settings).sections
        }
        .formStyle(.grouped)
    }

    @ViewBuilder var sections: some View {
            Section("Right Now") {
                LabeledContent("CPU", value: "\(Int(monitor.cpu * 100))%")
                LabeledContent("Memory", value: "\(SystemMonitor.bytes(monitor.memoryUsed)) of \(SystemMonitor.bytes(monitor.memoryTotal))")
                LabeledContent("Network", value: "↓ \(SystemMonitor.rate(monitor.downRate))   ↑ \(SystemMonitor.rate(monitor.upRate))")
                LabeledContent("Disk free", value: SystemMonitor.bytes(Double(monitor.diskFree)))
            }
            Section("Menu Bar") {
                Toggle("Show in the menu bar", isOn: $settings.data.tools.monitorInMenuBar)
                Toggle("CPU", isOn: $settings.data.tools.monitorCPU)
                Toggle("GPU", isOn: $settings.data.tools.monitorGPU)
                Toggle("Memory", isOn: $settings.data.tools.monitorMemory)
                Toggle("Network speed", isOn: $settings.data.tools.monitorNetwork)
            }
            Section("Alerts") {
                Toggle("Warn me when something's wrong", isOn: $settings.data.tools.monitorAlerts)
                Text("CPU above 90% for a minute, memory almost full, the Mac running hot, under 10 GB of disk left, or the Mac's battery under 10%. At most once every half hour each.")
                    .font(.caption).foregroundStyle(.secondary)
            }
    }
}

// MARK: - Teleprompter

struct PrompterPane: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var prompter = Teleprompter.shared

    var body: some View {
        Form {
            Section {
                TextEditor(text: $settings.data.tools.script)
                    .font(.system(size: 14))
                    .frame(minHeight: 180)
                HStack {
                    Button(prompter.isVisible ? "Close Teleprompter" : "Open Teleprompter") { prompter.toggle() }
                        .keyboardShortcut(.defaultAction)
                    Button("Paste Clipboard") {
                        if let s = NSPasteboard.general.string(forType: .string) { settings.data.tools.script = s }
                    }
                    Button("Open File…") { openFile() }
                    Spacer()
                    Text("\(settings.data.tools.script.split(whereSeparator: \.isWhitespace).count) words")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Script")
            }
            Section("Mode") {
                Picker("Mode", selection: $settings.data.tools.prompterMode) {
                    ForEach(PrompterMode.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                Text(settings.data.tools.prompterMode.detail).font(.caption).foregroundStyle(.secondary)
                if settings.data.tools.prompterMode != .wordTracking {
                    LabeledContent("Speed") {
                        Slider(value: $settings.data.tools.prompterSpeed, in: 0.5...8, step: 0.5)
                        Text(String(format: "%.1f words/s", settings.data.tools.prompterSpeed)).monospacedDigit().frame(width: 90)
                    }
                }
            }
            Section("Look") {
                LabeledContent("Text size") { Slider(value: $settings.data.tools.prompterFontSize, in: 14...40) }
                LabeledContent("Width") { Slider(value: $settings.data.tools.prompterWidth, in: 300...800) }
                LabeledContent("Height") { Slider(value: $settings.data.tools.prompterHeight, in: 100...420) }
                Text("It sits under the notch on the display you're using, and stays hidden from screen sharing and recordings.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Controls") {
                Text("Controller: ✕ start/pause · ← → previous/next line · ↑ ↓ speed (or lines in Word Tracking) · △ back to the start · ○ close. Keyboard: ⌃⌥⌘P opens and closes it.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onChange(of: settings.data.tools.prompterWidth) { _ in prompter.place() }
        .onChange(of: settings.data.tools.prompterHeight) { _ in prompter.place() }
        .onChange(of: settings.data.tools.script) { s in if !prompter.running { prompter.load(s) } }
    }

    private func openFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText, .rtf, .text]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if url.pathExtension.lowercased() == "rtf",
           let attr = try? NSAttributedString(url: url, options: [:], documentAttributes: nil) {
            settings.data.tools.script = attr.string
        } else if let s = try? String(contentsOf: url) {
            settings.data.tools.script = s
        }
    }
}

// MARK: - Optimizer

struct OptimizerPane: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var optimizer = Optimizer.shared

    var body: some View {
        Form {
            Section("Automatically Shrink") {
                Toggle("Copied images", isOn: $settings.data.tools.optimizeClipboard)
                Text("Copied images without transparency become a much smaller JPEG.").font(.caption).foregroundStyle(.secondary)
                Toggle("New screenshots", isOn: $settings.data.tools.optimizeScreenshots)
                Toggle("New screen recordings", isOn: $settings.data.tools.optimizeRecordings)
                Text("Watches \(Optimizer.screenshotFolder.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")), where ⇧⌘5 saves. Recordings are re-encoded once you stop recording.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                ForEach(settings.data.tools.watchedFolders, id: \.self) { f in
                    HStack {
                        Image(systemName: "folder")
                        Text(f.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                        Spacer()
                        Button { settings.data.tools.watchedFolders.removeAll { $0 == f } } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                    }
                }
                Button("Add Folder…") {
                    let p = NSOpenPanel()
                    p.canChooseDirectories = true
                    p.canChooseFiles = false
                    if p.runModal() == .OK, let u = p.url, !settings.data.tools.watchedFolders.contains(u.path) {
                        settings.data.tools.watchedFolders.append(u.path)
                    }
                }
            } header: {
                Text("Watched Folders")
            } footer: {
                Text("New images, videos, PDFs and WAV/AIFF/FLAC files that land here (like Downloads) are shrunk automatically.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Drop Zone") {
                Toggle("Show the drop zone while dragging files", isOn: $settings.data.tools.dropZone)
                Picker("Fit-under size", selection: $settings.data.tools.fitUnderMB) {
                    Text("Off").tag(0.0)
                    Text("8 MB").tag(8.0)
                    Text("10 MB (Discord)").tag(10.0)
                    Text("25 MB (email)").tag(25.0)
                    Text("50 MB").tag(50.0)
                    Text("100 MB").tag(100.0)
                }
                Text("Drag files and a drop zone appears in the corner: Shrink keeps the quality, the other side squeezes files under the size above.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Quality") {
                LabeledContent("Image quality") {
                    Slider(value: $settings.data.tools.imageQuality, in: 0.5...0.95)
                    Text("\(Int(settings.data.tools.imageQuality * 100))").monospacedDigit().frame(width: 30)
                }
                Toggle("Turn PNGs without transparency into JPEG", isOn: $settings.data.tools.opaquePNGToJPEG)
                Picker("Videos up to", selection: $settings.data.tools.maxVideoHeight) {
                    Text("720p").tag(720)
                    Text("1080p (HEVC)").tag(1080)
                    Text("4K (HEVC)").tag(2160)
                }
                Toggle("Keep originals", isOn: $settings.data.tools.keepOriginals)
                HStack {
                    Text("Originals are kept for you in a backup folder.").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Show Originals") { NSWorkspace.shared.open(Optimizer.originals) }
                }
            }
            if !optimizer.working.isEmpty {
                Section("Working On") { ForEach(optimizer.working, id: \.self) { Text($0) } }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Windows & capture

struct WindowsToolPane: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var awake = KeepAwake.shared

    var body: some View {
        Form { sections }
        .formStyle(.grouped)
    }

    @ViewBuilder var sections: some View {
            Section("Window Switcher") {
                Toggle("⌥Tab shows every window with a preview", isOn: $settings.data.tools.windowSwitcher)
                Text("Hold ⌥ and tap Tab to move, let go to switch; or type to search. With the controller, put Window Switcher on a button or the Quick Menu wheel. Previews need Screen Recording permission.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Allow Previews…") { CGRequestScreenCaptureAccess() }
            }
            Section("Window Snapping") {
                Text("Snap windows to halves, corners or the next display from the Quick Menu wheel (hold L2) or any button: Buttons → Windows.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Keep Awake") {
                Picker("Keep the Mac awake", selection: SwiftUI.Binding(
                    get: { awake.forever ? -1 : (awake.until == nil ? 0 : 1) },
                    set: { v in v == 0 ? awake.turnOff() : awake.turnOn(minutes: v == -1 ? nil : 60) })) {
                    Text("Off").tag(0)
                    Text("For an hour").tag(1)
                    Text("Until I turn it off").tag(-1)
                }
                if let until = awake.until { Text("Until \(until.formatted(date: .omitted, time: .shortened))").font(.caption).foregroundStyle(.secondary) }
            }
            Section("Screenshots & Recording") {
                Text("Console Mode uses Apple's own tools: ⇧⌘5 for screenshots and screen recording (area, window or full screen, with audio). Click the thumbnail that appears to mark up, crop or redact; then Console Mode shrinks the file automatically (Optimizer). On the controller, Create opens the capture tools.")
                    .font(.caption).foregroundStyle(.secondary)
            }
    }
}

// MARK: - Dynamic Island

struct IslandPane: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var island = DynamicIsland.shared

    var body: some View {
        Form {
            Section {
                Toggle("Dynamic Island around the notch", isOn: $settings.data.tools.islandEnabled)
                Toggle("Show on displays without a notch", isOn: $settings.data.tools.islandAllScreens)
                Text("Point at the notch to open it. It shows what's playing (Music, Spotify), a timer, your next events, downloads, charging, the mic and a camera mirror.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Show") {
                Toggle("Now playing", isOn: $settings.data.tools.islandMedia)
                Toggle("Calendar events", isOn: $settings.data.tools.islandCalendar)
                Toggle("Downloads", isOn: $settings.data.tools.islandDownloads)
                Toggle("Console Mode messages (instead of popups)", isOn: $settings.data.tools.islandMessages)
                Toggle("Weather", isOn: $settings.data.tools.islandWeather)
                Toggle("File shelf and AirDrop (drag files to the notch)", isOn: $settings.data.tools.islandShelf)
                Toggle("Scroll on the notch for volume, swipe to skip songs", isOn: $settings.data.tools.islandGestures)
                Text("Now playing asks once to control Music or Spotify; calendar asks once for Calendar access. Play/pause and skip work for any app, including browsers.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Keep the Console Mode icon in the island instead of the menu bar", isOn: $settings.data.tools.hideConsoleModeIcon)
                    .disabled(!settings.data.tools.islandEnabled)
                Button("Open Apple's Menu Bar Settings") {
                    if let u = URL(string: "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension") { NSWorkspace.shared.open(u) }
                }
            } header: {
                Text("A Cleaner Menu Bar")
            } footer: {
                Text("The island has Wi-Fi, volume, sound output, brightness and battery, so you can turn off Apple's Wi-Fi, Sound, Battery and Control Center icons in Menu Bar settings.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Controller") {
                Text("Put Dynamic Island on a button or the Quick Menu wheel. While it's open: ✕ play/pause · L1/R1 previous/next · □ start or stop a 5-minute timer · △ camera mirror · ○ close.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

