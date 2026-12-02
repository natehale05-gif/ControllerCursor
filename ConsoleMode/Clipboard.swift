import AppKit
import Carbon
import SwiftUI
import Vision

struct ClipItem: Codable, Identifiable, Equatable {
    enum Kind: String, Codable { case text, image, files, capture }
    var id = UUID()
    var kind: Kind
    var text: String?
    var imageFile: String?        // file name in the clipboard folder
    var files: [String]?
    var date = Date()
    var pinned = false
    var app: String?
    /// Words read from an image or screenshot, for search
    var ocr: String?

    var captureURL: URL? { kind == .capture ? files?.first.map { URL(fileURLWithPath: $0) } : nil }
    var isRecording: Bool { captureURL.map { ["mov", "mp4"].contains($0.pathExtension.lowercased()) } ?? false }
    /// A copied web address
    var link: URL? {
        guard kind == .text, let t = text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.contains(" "), !t.contains("\n"),
              let u = URL(string: t), let scheme = u.scheme, ["http", "https"].contains(scheme), u.host != nil else { return nil }
        return u
    }
    func matches(_ q: String) -> Bool {
        preview.localizedCaseInsensitiveContains(q) || (ocr ?? "").localizedCaseInsensitiveContains(q) || (app ?? "").localizedCaseInsensitiveContains(q)
    }

    var preview: String {
        switch kind {
        case .text: return (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        case .image: return "Image"
        case .capture: return captureURL?.lastPathComponent ?? "Screenshot"
        case .files:
            let names = (files ?? []).map { ($0 as NSString).lastPathComponent }
            return names.count == 1 ? names[0] : "\(names.count) files: " + names.prefix(3).joined(separator: ", ")
        }
    }
}

/// Clipboard history, paste as plain text and text snippets
final class ClipboardManager: ObservableObject {
    static let shared = ClipboardManager()

    @Published private(set) var items: [ClipItem] = []
    private var lastChange = NSPasteboard.general.changeCount
    private var timer: Timer?
    /// Our own pasteboard writes, so they don't get recorded twice
    private var ignoreChange = -1
    var onNewImage: (() -> Void)?

    static let folder: URL = {
        let f = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Console Mode/Clipboard", isDirectory: true)
        try? FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
        return f
    }()
    private static var historyURL: URL { folder.appendingPathComponent("history.json") }

    private init() {
        if let raw = try? Data(contentsOf: Self.historyURL), let saved = try? JSONDecoder().decode([ClipItem].self, from: raw) {
            items = saved
        }
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        startSnippets()
    }

    private var tools: ToolSettings { AppSettings.shared.data.tools }

    // MARK: Recording

    /// Call after writing to the pasteboard yourself
    func markOwnChange() { ignoreChange = NSPasteboard.general.changeCount; lastChange = ignoreChange }

    private func poll() {
        let pb = NSPasteboard.general
        guard pb.changeCount != lastChange else { return }
        lastChange = pb.changeCount
        guard pb.changeCount != ignoreChange else { return }
        let types = pb.types ?? []
        // Password managers mark secrets; never keep them
        let secret = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "com.agilebits.onepassword"]
        if types.contains(where: { secret.contains($0.rawValue) }) { return }
        if types.contains(.png) || types.contains(.tiff), !types.contains(.fileURL) { onNewImage?() }
        guard tools.clipboardHistory else { return }
        let app = NSWorkspace.shared.frontmostApplication?.localizedName
        var item: ClipItem?
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            item = ClipItem(kind: .files, files: urls.map(\.path), app: app)
        } else if let s = pb.string(forType: .string), !s.isEmpty {
            item = ClipItem(kind: .text, text: String(s.prefix(100_000)), app: app)
        } else if let raw = pb.data(forType: .png) ?? pb.data(forType: .tiff) {
            // Encoding a big image takes a moment; do it in the background, then add it
            let name = UUID().uuidString + ".png"
            let wantsText = true
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let png: Data?
                if raw.starts(with: [0x89, 0x50, 0x4E, 0x47]) { png = raw }
                else { png = NSBitmapImageRep(data: raw)?.representation(using: .png, properties: [:]) }
                guard let png, (try? png.write(to: Self.folder.appendingPathComponent(name))) != nil else { return }
                DispatchQueue.main.async {
                    let item = ClipItem(kind: .image, imageFile: name, app: app)
                    self?.add(item)
                    if wantsText { self?.readText(item.id, from: Self.folder.appendingPathComponent(name)) }
                }
            }
        }
        guard let item else { return }
        add(item)
    }

    /// A new screenshot or recording hangs on the clothesline (and shows up in clipboard history)
    func addCapture(_ url: URL) {
        guard tools.clotheslineCaptures else { return }
        let item = ClipItem(kind: .capture, files: [url.path], app: "Screenshot")
        add(item)
        if !item.isRecording { readText(item.id, from: url) }
        onNewCapture?()
    }
    var onNewCapture: (() -> Void)?

    /// Reads the words in an image on this Mac (Vision), so search finds them
    private func readText(_ id: UUID, from url: URL) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return }
            let req = VNRecognizeTextRequest()
            req.recognitionLevel = .accurate
            req.usesLanguageCorrection = true
            try? VNImageRequestHandler(cgImage: img).perform([req])
            let text = (req.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
            guard !text.isEmpty else { return }
            DispatchQueue.main.async {
                guard let self, let i = self.items.firstIndex(where: { $0.id == id }) else { return }
                self.items[i].ocr = text
                self.save()
            }
        }
    }

    private func add(_ item: ClipItem) {
        // Same text again: move it to the top instead of duplicating
        if item.kind == .text, let i = items.firstIndex(where: { $0.kind == .text && $0.text == item.text }) {
            var existing = items.remove(at: i)
            existing.date = Date()
            items.insert(existing, at: 0)
        } else {
            items.insert(item, at: 0)
        }
        trim()
        save()
    }

    private func trim() {
        let limit = max(20, tools.historyLimit)
        var unpinned = 0
        items = items.filter { i in
            if i.pinned { return true }
            unpinned += 1
            if unpinned > limit {
                if let f = i.imageFile { try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(f)) }
                return false
            }
            return true
        }
    }

    private func save() {
        if let raw = try? JSONEncoder().encode(items) { try? raw.write(to: Self.historyURL, options: .atomic) }
    }

    func togglePin(_ item: ClipItem) {
        guard let i = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[i].pinned.toggle()
        save()
    }

    func delete(_ item: ClipItem) {
        if let f = item.imageFile { try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(f)) }
        items.removeAll { $0.id == item.id }
        save()
    }

    func clearUnpinned() {
        for i in items where !i.pinned { if let f = i.imageFile { try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(f)) } }
        items.removeAll { !$0.pinned }
        save()
    }

    func image(_ item: ClipItem) -> NSImage? {
        item.imageFile.flatMap { NSImage(contentsOf: Self.folder.appendingPathComponent($0)) }
    }

    // MARK: Pasting

    /// Puts an item on the clipboard and pastes it into the app in front
    func paste(_ item: ClipItem, plain: Bool = false, into app: NSRunningApplication?) {
        let pb = NSPasteboard.general
        pb.clearContents()
        switch item.kind {
        case .text: pb.setString(item.text ?? "", forType: .string)
        case .image: if let img = image(item) { pb.writeObjects([img]) }
        case .files, .capture: pb.writeObjects((item.files ?? []).map { URL(fileURLWithPath: $0) as NSURL })
        }
        if plain, let s = item.text { pb.clearContents(); pb.setString(s, forType: .string) }
        markOwnChange()
        if let i = items.firstIndex(where: { $0.id == item.id }), !items[i].pinned {
            var moved = items.remove(at: i)
            moved.date = Date()
            items.insert(moved, at: 0)
            save()
        }
        app?.activate(options: [])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            Output.shared.tap(KeyShortcut(keyCode: 9, command: true))   // ⌘V
        }
    }

    /// Pastes what's on the clipboard without its formatting
    func pastePlainText() {
        let pb = NSPasteboard.general
        guard let s = pb.string(forType: .string) else { return }
        let saved = pb.pasteboardItems?.map { item -> NSPasteboardItem in
            let copy = NSPasteboardItem()
            for t in item.types { if let d = item.data(forType: t) { copy.setData(d, forType: t) } }
            return copy
        } ?? []
        pb.clearContents()
        pb.setString(s, forType: .string)
        markOwnChange()
        Output.shared.tap(KeyShortcut(keyCode: 9, command: true))
        // Put the original (formatted) contents back afterwards
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            pb.clearContents()
            pb.writeObjects(saved)
            self.markOwnChange()
        }
    }

    // MARK: Snippets

    private var typed = ""
    private var snippetMonitor: Any?
    private var resetMonitor: Any?

    private func startSnippets() {
        snippetMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] e in self?.keyTyped(e) }
        // Clicking or switching apps starts a new word
        resetMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in self?.typed = "" }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                          object: nil, queue: .main) { [weak self] _ in self?.typed = "" }
    }

    private func keyTyped(_ e: NSEvent) {
        guard tools.snippetsEnabled, !tools.snippets.isEmpty, !IsSecureEventInputEnabled(),
              e.cgEvent?.getIntegerValueField(.eventSourceUserData) != Output.eventTag else { return }
        if !e.modifierFlags.intersection([.command, .control]).isEmpty { typed = ""; return }
        switch e.keyCode {
        case 51: if !typed.isEmpty { typed.removeLast() }; return
        case 36, 76, 48, 53, 123, 124, 125, 126: typed = ""; return
        default: break
        }
        guard let c = e.characters, !c.isEmpty else { return }
        typed = String((typed + c).suffix(64))
        // Triggers need at least 2 characters and some text, so a half-made snippet never eats keys
        guard let snip = tools.snippets.first(where: { $0.trigger.count >= 2 && !$0.text.isEmpty && typed.hasSuffix($0.trigger) })
        else { return }
        typed = ""
        let trigger = snip.trigger
        // Let the last key land, then swap the trigger for the text
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
            for _ in trigger { Output.shared.tap(KeyShortcut(keyCode: 51)) }
            Output.shared.type(Self.expand(snip.text))
        }
    }

    static func expand(_ text: String) -> String {
        let d = DateFormatter()
        var s = text
        d.dateStyle = .medium; d.timeStyle = .none
        s = s.replacingOccurrences(of: "{date}", with: d.string(from: Date()))
        d.dateStyle = .none; d.timeStyle = .short
        s = s.replacingOccurrences(of: "{time}", with: d.string(from: Date()))
        d.dateFormat = "EEEE"
        s = s.replacingOccurrences(of: "{weekday}", with: d.string(from: Date()))
        s = s.replacingOccurrences(of: "{clipboard}", with: NSPasteboard.general.string(forType: .string) ?? "")
        return s
    }
}

// MARK: - History panel

/// ⌃⌘V (or the controller): search and paste from the clipboard history
final class ClipboardPanel: NSObject, ObservableObject, NSWindowDelegate {
    @Published var query = ""
    @Published var selected = 0
    private var panel: NSPanel?
    private var previousApp: NSRunningApplication?
    private var keyMonitor: Any?
    var isVisible: Bool { panel?.isVisible ?? false }

    var results: [ClipItem] {
        let all = ClipboardManager.shared.items
        let pinnedFirst = all.filter(\.pinned) + all.filter { !$0.pinned }
        guard !query.isEmpty else { return pinnedFirst }
        return pinnedFirst.filter { $0.matches(query) }
    }

    func toggle() { isVisible ? close() : show() }

    func show() {
        previousApp = NSWorkspace.shared.frontmostApplication
        query = ""
        selected = 0
        let p = panel ?? {
            let p = KeyablePanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 520),
                                 styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: false)
            p.titlebarAppearsTransparent = true
            p.titleVisibility = .hidden
            p.isMovableByWindowBackground = true
            p.level = .floating
            p.hidesOnDeactivate = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.delegate = self
            p.contentView = NSHostingView(rootView: ClipboardView(panel: self))
            return p
        }()
        panel = p
        if let screen = NSScreen.withPointer {
            let f = screen.visibleFrame
            p.setFrameOrigin(NSPoint(x: f.midX - p.frame.width / 2, y: f.midY - p.frame.height / 2 + f.height * 0.08))
        }
        p.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, self.isVisible else { return e }
            switch e.keyCode {
            case 125: self.move(1); return nil
            case 126: self.move(-1); return nil
            case 36, 76: self.pasteSelected(plain: e.modifierFlags.contains(.shift)); return nil
            case 53: self.close(); return nil
            default:
                if e.modifierFlags.contains(.command), e.charactersIgnoringModifiers == "p" { self.pinSelected(); return nil }
                return e
            }
        }
    }

    func close() {
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        panel?.orderOut(nil)
    }

    func windowDidResignKey(_ notification: Notification) { close() }

    func move(_ d: Int) {
        let n = results.count
        guard n > 0 else { return }
        selected = max(0, min(n - 1, selected + d))
    }

    func pasteSelected(plain: Bool = false) {
        let r = results
        guard r.indices.contains(selected) else { return }
        let item = r[selected]
        let app = previousApp
        close()
        ClipboardManager.shared.paste(item, plain: plain, into: app)
    }

    func pinSelected() {
        let r = results
        guard r.indices.contains(selected) else { return }
        ClipboardManager.shared.togglePin(r[selected])
        objectWillChange.send()
    }

    /// Controller buttons while it's open
    func handle(_ button: PadButton) -> Bool {
        switch button {
        case .up: move(-1)
        case .down: move(1)
        case .left: move(-5)
        case .right: move(5)
        case .cross, .r2: pasteSelected()
        case .square: pinSelected()
        case .circle, .triangle, .options, .ps: close()
        default: break
        }
        return true
    }
}

final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

struct ClipboardView: View {
    @ObservedObject var panel: ClipboardPanel
    @ObservedObject var manager = ClipboardManager.shared
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search clipboard history", text: $panel.query)
                    .textFieldStyle(.plain).font(.title3)
                    .focused($searchFocused)
                    .onChange(of: panel.query) { _ in panel.selected = 0 }
            }
            .padding(14)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        let results = panel.results
                        ForEach(Array(results.enumerated()), id: \.element.id) { i, item in
                            row(item, selected: i == panel.selected)
                                .id(item.id)
                                .onTapGesture { panel.selected = i; panel.pasteSelected() }
                        }
                        if results.isEmpty {
                            Text(manager.items.isEmpty ? "Copy something and it will show up here." : "No matches")
                                .foregroundStyle(.secondary).padding(40)
                        }
                    }
                    .padding(8)
                }
                .onChange(of: panel.selected) { s in
                    let r = panel.results
                    if r.indices.contains(s) { withAnimation(.easeOut(duration: 0.1)) { proxy.scrollTo(r[s].id, anchor: .center) } }
                }
            }
            Divider()
            Text("↩ paste · ⇧↩ plain text · ⌘P pin · Controller: D-pad, ✕ paste, □ pin, ○ close")
                .font(.caption).foregroundStyle(.secondary).padding(8)
        }
        .frame(width: 560, height: 520)
        .background(VisualEffect())
        .onAppear { searchFocused = true }
    }

    private func row(_ item: ClipItem, selected: Bool) -> some View {
        HStack(spacing: 10) {
            Group {
                switch item.kind {
                case .image:
                    if let img = manager.image(item) {
                        Image(nsImage: img).resizable().scaledToFill().frame(width: 44, height: 32).clipped().cornerRadius(4)
                    }
                case .files: Image(systemName: "doc.on.doc").frame(width: 44)
                case .capture:
                    if let u = item.captureURL, !item.isRecording, let img = NSImage(contentsOf: u) {
                        Image(nsImage: img).resizable().scaledToFill().frame(width: 44, height: 32).clipped().cornerRadius(4)
                    } else { Image(systemName: "record.circle").frame(width: 44) }
                case .text: Image(systemName: "text.alignleft").frame(width: 44)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(item.preview).lineLimit(2).font(.body)
                HStack(spacing: 6) {
                    if let a = item.app { Text(a) }
                    Text(item.date, style: .relative)
                }
                .font(.caption).foregroundStyle(selected ? .white.opacity(0.8) : .secondary)
            }
            Spacer()
            if item.pinned { Image(systemName: "pin.fill").foregroundStyle(selected ? .white : .orange) }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .foregroundStyle(selected ? .white : .primary)
        .background(RoundedRectangle(cornerRadius: 8).fill(selected ? Color.accentColor : .clear))
        .contentShape(Rectangle())
        .contextMenu {
            Button(item.pinned ? "Unpin" : "Pin") { manager.togglePin(item) }
            Button("Delete") { manager.delete(item) }
        }
    }
}
