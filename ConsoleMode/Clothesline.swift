import AppKit
import QuickLookThumbnailing
import SwiftUI

/// Recents: screenshots, recordings and everything you copy, in a clean strip under the menu bar.
/// It's the same history as the clipboard panel, shown as cards you can grab things from.
final class Clothesline: NSObject, ObservableObject {
    static let shared = Clothesline()

    @Published var query = ""
    @Published var searching = false
    @Published var selected = 0
    @Published var hovering = false
    @Published var filter: Filter = .all
    @Published var tab: Tab = .recents
    @Published private(set) var desktopItems: [ClipItem] = []

    enum Tab: String, CaseIterable, Identifiable {
        case recents, desktop
        var id: String { rawValue }
        var title: String { self == .recents ? "Recents" : "Desktop" }
        var symbol: String { self == .recents ? "clock.arrow.circlepath" : "menubar.dock.rectangle" }
    }

    enum Filter: String, CaseIterable, Identifiable {
        case all, captures, text, links, files
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: return "All"
            case .captures: return "Screenshots"
            case .text: return "Text"
            case .links: return "Links"
            case .files: return "Files"
            }
        }
        func includes(_ i: ClipItem) -> Bool {
            switch self {
            case .all: return true
            case .captures: return i.kind == .capture || i.kind == .image
            case .text: return i.kind == .text && i.link == nil
            case .links: return i.link != nil
            case .files: return i.kind == .files
            }
        }
    }
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?
    private var keyMonitor: Any?
    var isVisible: Bool { panel?.isVisible ?? false }
    /// Opened on purpose (not the quick peek after a screenshot): only then do controller buttons drive it
    private(set) var openedOnPurpose = false
    var ownsController: Bool { isVisible && openedOnPurpose }
    /// Shown or hidden; the island steps aside while it's down
    var onVisibilityChange: (Bool) -> Void = { _ in }

    var items: [ClipItem] {
        if tab == .desktop {
            return query.isEmpty ? desktopItems : desktopItems.filter { $0.matches(query) }
        }
        let all = ClipboardManager.shared.items
        let ordered = all.filter(\.pinned) + all.filter { !$0.pinned }
        return query.isEmpty ? ordered : ordered.filter { $0.matches(query) }
    }

    // MARK: Showing

    func toggle() { toggle(.recents) }

    /// Opens on a tab; pressing it again on the same tab closes it
    func toggle(_ t: Tab) {
        if isVisible && openedOnPurpose && tab == t { hide(); return }
        openedOnPurpose = true
        select(t)
        show(search: false)
    }

    func select(_ t: Tab) {
        tab = t
        selected = 0
        if t == .desktop { loadDesktop(); watchDesktop() }
    }

    // MARK: Desktop

    static let desktopURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
    private var desktopIDs: [String: UUID] = [:]
    private var desktopWatch: DispatchSourceFileSystemObject?
    private let desktopQueue = DispatchQueue(label: "desktop-files", qos: .userInitiated)

    /// Files on the Desktop, newest first (works even with the icons hidden)
    func loadDesktop() {
        desktopQueue.async {
            let keys: [URLResourceKey] = [.contentModificationDateKey, .addedToDirectoryDateKey]
            let urls = (try? FileManager.default.contentsOfDirectory(at: Self.desktopURL, includingPropertiesForKeys: keys,
                                                                     options: [.skipsHiddenFiles])) ?? []
            func date(_ u: URL) -> Date {
                let v = try? u.resourceValues(forKeys: Set(keys))
                return v?.addedToDirectoryDate ?? v?.contentModificationDate ?? .distantPast
            }
            let sorted = urls.map { ($0, date($0)) }.sorted { $0.1 > $1.1 }
            DispatchQueue.main.async {
                self.desktopItems = sorted.map { u, d in
                    let id = self.desktopIDs[u.path] ?? UUID()
                    self.desktopIDs[u.path] = id
                    return ClipItem(id: id, kind: .files, files: [u.path], date: d)
                }
            }
        }
    }

    private func watchDesktop() {
        guard desktopWatch == nil else { return }
        let fd = Darwin.open(Self.desktopURL.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        src.setEventHandler { [weak self] in self?.loadDesktop() }
        src.setCancelHandler { Darwin.close(fd) }
        src.resume()
        desktopWatch = src
    }

    func trash(_ item: ClipItem) {
        guard let u = fileURL(item) else { return }
        NSWorkspace.shared.recycle([u]) { [weak self] _, _ in self?.loadDesktop() }
    }

    func show(search: Bool, for seconds: TimeInterval? = nil) {
        hideWork?.cancel()
        searching = search
        if search { query = ""; openedOnPurpose = true }
        selected = 0
        let p = panel ?? makePanel()
        panel = p
        guard let screen = NSScreen.withPointer else { return }
        let h: CGFloat = 128
        let top = screen.visibleFrame.maxY
        p.setFrame(NSRect(x: screen.frame.minX, y: top - h, width: screen.frame.width, height: h), display: true)
        p.ignoresMouseEvents = false
        if !p.isVisible || p.alphaValue < 1 {
            p.alphaValue = 0
            p.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { $0.duration = 0.2; p.animator().alphaValue = 1 }
            onVisibilityChange(true)
        }
        if search {
            p.makeKey()
            NSApp.activate(ignoringOtherApps: true)
        }
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
                guard let self, self.isVisible else { return e }
                switch e.keyCode {
                case 53: self.hide(); return nil
                case 36, 76: self.copySelected(); return nil
                case 123: self.move(-1); return nil
                case 124: self.move(1); return nil
                case 48: self.select(self.tab == .recents ? .desktop : .recents); return nil
                default: return e
                }
            }
        }
        if let seconds { scheduleHide(after: seconds) }
    }

    func scheduleHide(after seconds: TimeInterval) {
        hideWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, !self.searching else { return }
            // Wait while the pointer is really on it, or mid-drag; check again shortly instead of giving up
            let pointerOn = self.panel?.frame.contains(NSEvent.mouseLocation) ?? false
            if pointerOn || NSEvent.pressedMouseButtons != 0 { self.scheduleHide(after: 1); return }
            self.hide()
        }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: w)
    }

    func hide() {
        hideWork?.cancel()
        hovering = false
        guard let p = panel, p.isVisible else { return }
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        searching = false
        p.ignoresMouseEvents = true
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.2; p.animator().alphaValue = 0 },
                                            completionHandler: { if p.alphaValue < 0.01 { p.orderOut(nil) } })
        onVisibilityChange(false)
    }

    private func makePanel() -> NSPanel {
        let p = KeyablePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.level = .floating
        p.hasShadow = false
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.contentView = FirstClickHostingView(rootView: ClotheslineView(line: self))
        return p
    }

    /// A new screenshot: show Recents for a moment so you can grab it
    func newCapture() {
        guard AppSettings.shared.data.tools.clotheslineAutoShow, !isVisible else { return }
        openedOnPurpose = false
        show(search: false, for: 4)
    }

    // MARK: Actions

    func move(_ d: Int) {
        let n = items.count
        guard n > 0 else { return }
        selected = max(0, min(n - 1, selected + d))
    }

    func copy(_ item: ClipItem) {
        let pb = NSPasteboard.general
        pb.clearContents()
        switch item.kind {
        case .text: pb.setString(item.text ?? "", forType: .string)
        case .image: if let img = ClipboardManager.shared.image(item) { pb.writeObjects([img]) }
        case .files: pb.writeObjects((item.files ?? []).map { URL(fileURLWithPath: $0) as NSURL })
        case .capture:
            if let u = item.captureURL {
                if !item.isRecording, let img = NSImage(contentsOf: u) { pb.writeObjects([u as NSURL, img]) }
                else { pb.writeObjects([u as NSURL]) }
            }
        }
        ClipboardManager.shared.markOwnChange()
        _ = DynamicIsland.shared.show("Copied", symbol: "doc.on.doc.fill", tint: .systemBlue, duration: 1.2)
    }

    func copySelected() {
        let i = items
        guard i.indices.contains(selected) else { return }
        copy(i[selected])
        hide()
    }

    func open(_ item: ClipItem) {
        switch item.kind {
        case .text:
            if let link = item.link { NSWorkspace.shared.open(link) } else { ClipboardManager.shared.paste(item, into: NSWorkspace.shared.frontmostApplication) }
        case .image:
            if let f = item.imageFile { NSWorkspace.shared.open(ClipboardManager.folder.appendingPathComponent(f)) }
        case .files, .capture:
            if let f = item.files?.first { NSWorkspace.shared.open(URL(fileURLWithPath: f)) }
        }
        hide()
    }

    /// Opens a screenshot in Preview for markup, crop or redaction
    func markup(_ item: ClipItem) {
        let url = item.captureURL ?? item.imageFile.map { ClipboardManager.folder.appendingPathComponent($0) }
        guard let url, let preview = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Preview") else { return }
        NSWorkspace.shared.open([url], withApplicationAt: preview, configuration: NSWorkspace.OpenConfiguration())
        hide()
    }

    func fileURL(_ item: ClipItem) -> URL? {
        switch item.kind {
        case .capture, .files: return item.files?.first.map { URL(fileURLWithPath: $0) }
        case .image: return item.imageFile.map { ClipboardManager.folder.appendingPathComponent($0) }
        case .text: return nil
        }
    }

    /// Controller buttons while the line is down
    func handle(_ button: PadButton) -> Bool {
        let i = items
        switch button {
        case .left, .l1: move(-1)
        case .right, .r1: move(1)
        case .cross, .r2: copySelected()
        case .triangle: if i.indices.contains(selected) { open(i[selected]) }
        case .square: if i.indices.contains(selected) { ClipboardManager.shared.togglePin(i[selected]) }
        case .circle, .options, .ps: hide()
        default: break
        }
        return true
    }
}

// MARK: - View

/// Just a row of things you can drag into any app or folder
struct ClotheslineView: View {
    @ObservedObject var line: Clothesline
    @ObservedObject var clip = ClipboardManager.shared
    @FocusState private var searchFocused: Bool

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 4) {
                ForEach(Clothesline.Tab.allCases) { t in
                    Button { line.select(t) } label: {
                        Label(t.title, systemImage: t.symbol)
                            .font(.system(size: 12, weight: .medium))
                            .frame(width: 96, height: 30, alignment: .leading)
                            .padding(.leading, 10)
                            .background(RoundedRectangle(cornerRadius: 8).fill(line.tab == t ? Color.accentColor.opacity(0.22) : .clear))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(line.tab == t ? Color.primary : Color.secondary)
                }
            }
            .padding(.leading, 12)
            Divider().padding(.vertical, 18).padding(.leading, 10)
            if line.searching {
                TextField("Search", text: $line.query)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 180)
                    .focused($searchFocused)
                    .onAppear { searchFocused = true }
                    .onChange(of: line.query) { _ in line.selected = 0 }
                    .padding(.leading, 16)
            }
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 10) {
                        let items = line.items
                        ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                            RecentCard(item: item, line: line, selected: i == line.selected).id(item.id)
                        }
                        if items.isEmpty {
                            Text(!line.query.isEmpty ? "No matches"
                                 : line.tab == .desktop ? "Your Desktop is empty" : "Screenshots and things you copy show up here")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 16)
                    .frame(maxHeight: .infinity)
                }
                .onChange(of: line.selected) { s in
                    let i = line.items
                    if i.indices.contains(s) { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(i[s].id, anchor: .center) } }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(VisualEffect())
        .overlay(alignment: .bottom) { Divider() }
        .onHover { h in
            line.hovering = h
            if !h, !line.searching { line.scheduleHide(after: 1.2) }
        }
    }
}

/// One thing in Recents: drag it out. (Double-click opens it; right-click for more.)
struct RecentCard: View {
    let item: ClipItem
    @ObservedObject var line: Clothesline
    let selected: Bool
    @State private var thumb: NSImage?
    @State private var hover = false

    var body: some View {
        content
            .frame(width: 140, height: 96)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.06)))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10)
                .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(hover ? 0.3 : 0.1), lineWidth: selected ? 2.5 : 1))
            .shadow(color: .black.opacity(hover ? 0.18 : 0.06), radius: hover ? 6 : 2, y: 1)
            .scaleEffect(hover ? 1.04 : 1)
            .animation(.easeOut(duration: 0.12), value: hover)
            .onHover { hover = $0 }
            .onDrag {
                // Tuck Recents away once the drop lands
                line.scheduleHide(after: 1.2)
                return provider()
            }
            .onTapGesture(count: 2) { line.open(item) }
            .contextMenu {
                Button("Copy") { line.copy(item) }
                if item.kind == .capture || item.kind == .image { Button("Mark Up…") { line.markup(item) } }
                if let u = line.fileURL(item) { Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([u]) } }
                if line.tab == .desktop {
                    Divider()
                    Button("Move to Trash") { line.trash(item) }
                } else {
                    Button(item.pinned ? "Unpin" : "Pin") { ClipboardManager.shared.togglePin(item) }
                    Divider()
                    Button("Remove") { ClipboardManager.shared.delete(item) }
                }
            }
            .help(item.preview)
            .task(id: item.id) { await loadThumb() }
    }

    @ViewBuilder private var content: some View {
        switch item.kind {
        case .text:
            if let link = item.link {
                VStack(spacing: 6) {
                    Image(systemName: "link").font(.system(size: 18)).foregroundStyle(.blue)
                    Text(link.host ?? "").font(.system(size: 11, weight: .medium)).lineLimit(1)
                }
                .padding(8)
            } else {
                Text(item.text ?? "").font(.system(size: 11)).lineLimit(5)
                    .padding(9).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        case .image, .capture, .files:
            ZStack {
                if let thumb { Image(nsImage: thumb).resizable().scaledToFill() }
                else { Image(systemName: item.kind == .files ? "doc" : "photo").font(.system(size: 24)).foregroundStyle(.secondary) }
                if item.isRecording {
                    Image(systemName: "play.fill").font(.system(size: 12)).foregroundStyle(.white)
                        .padding(8).background(Circle().fill(.black.opacity(0.45)))
                }
            }
            .frame(width: 140, height: 96)
            .clipped()
            .overlay(alignment: .bottom) {
                if line.tab == .desktop, let name = item.files?.first.map({ ($0 as NSString).lastPathComponent }) {
                    Text(name).font(.system(size: 10, weight: .medium)).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(.white).padding(.horizontal, 6).padding(.vertical, 3)
                        .frame(maxWidth: .infinity).background(.black.opacity(0.5))
                }
            }
        }
    }

    private func provider() -> NSItemProvider {
        if let u = line.fileURL(item), let p = NSItemProvider(contentsOf: u) {
            p.suggestedName = u.lastPathComponent
            return p
        }
        if let link = item.link { return NSItemProvider(object: link as NSURL) }
        return NSItemProvider(object: (item.text ?? "") as NSString)
    }

    private func loadThumb() async {
        if item.kind == .image { thumb = ClipboardManager.shared.image(item); return }
        guard let u = line.fileURL(item) else { return }
        let req = QLThumbnailGenerator.Request(fileAt: u, size: CGSize(width: 280, height: 192), scale: 2, representationTypes: .thumbnail)
        if let rep = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { thumb = rep.nsImage }
    }
}
