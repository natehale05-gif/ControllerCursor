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
        let all = ClipboardManager.shared.items
        let ordered = (all.filter(\.pinned) + all.filter { !$0.pinned }).filter { filter.includes($0) }
        return query.isEmpty ? ordered : ordered.filter { $0.matches(query) }
    }

    // MARK: Showing

    func toggle() {
        if isVisible && openedOnPurpose { hide() } else { openedOnPurpose = true; show(search: false) }
    }

    func show(search: Bool, for seconds: TimeInterval? = nil) {
        hideWork?.cancel()
        searching = search
        if search { query = ""; openedOnPurpose = true }
        selected = 0
        let p = panel ?? makePanel()
        panel = p
        guard let screen = NSScreen.withPointer else { return }
        let h: CGFloat = 178
        let top = screen.visibleFrame.maxY
        p.setFrame(NSRect(x: screen.frame.minX, y: top - h, width: screen.frame.width, height: h), display: true)
        if !p.isVisible {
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
                default: return e
                }
            }
        }
        if let seconds { scheduleHide(after: seconds) }
    }

    func scheduleHide(after seconds: TimeInterval) {
        hideWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, !self.hovering, !self.searching else { return }
            self.hide()
        }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: w)
    }

    func hide() {
        hideWork?.cancel()
        guard let p = panel, p.isVisible else { return }
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        searching = false
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.2; p.animator().alphaValue = 0 },
                                            completionHandler: { p.orderOut(nil) })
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

struct ClotheslineView: View {
    @ObservedObject var line: Clothesline
    @ObservedObject var clip = ClipboardManager.shared
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 10) {
            // Header: search and type filters
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search, including text in screenshots", text: $line.query)
                        .textFieldStyle(.plain)
                        .focused($searchFocused)
                        .onChange(of: line.query) { _ in line.selected = 0 }
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                .frame(width: 280)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
                ForEach(Clothesline.Filter.allCases) { f in
                    Button(f.title) { line.filter = f; line.selected = 0 }
                        .buttonStyle(FilterChip(on: line.filter == f))
                }
                Spacer()
                Text("Click to copy · double-click to open · drag anywhere")
                    .font(.caption).foregroundStyle(.secondary)
                Button { line.hide() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).help("Close (Esc)")
            }
            .padding(.horizontal, 18)
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 12) {
                        let items = line.items
                        ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                            RecentCard(item: item, line: line, selected: i == line.selected).id(item.id)
                        }
                        if items.isEmpty {
                            Text(line.query.isEmpty ? "Screenshots, recordings and things you copy show up here." : "No matches")
                                .foregroundStyle(.secondary).frame(height: 110).padding(.leading, 8)
                        }
                    }
                    .padding(.horizontal, 18)
                }
                .onChange(of: line.selected) { s in
                    let i = line.items
                    if i.indices.contains(s) { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(i[s].id, anchor: .center) } }
                }
            }
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(VisualEffect())
        .overlay(alignment: .bottom) { Divider() }
        .onAppear { if line.searching { searchFocused = true } }
        .onChange(of: line.searching) { s in if s { searchFocused = true } }
        .onHover { h in
            line.hovering = h
            if !h, !line.searching, line.query.isEmpty { line.scheduleHide(after: 1.5) }
        }
    }
}

struct FilterChip: ButtonStyle {
    let on: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 10).padding(.vertical, 5)
            .foregroundStyle(on ? Color.white : Color.primary)
            .background(Capsule().fill(on ? Color.accentColor : Color.primary.opacity(configuration.isPressed ? 0.14 : 0.07)))
    }
}

/// One item in Recents
struct RecentCard: View {
    let item: ClipItem
    @ObservedObject var line: Clothesline
    let selected: Bool
    @State private var thumb: NSImage?
    @State private var hover = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            content
                .frame(width: 160, height: 100)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.06)))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.1),
                                                                          lineWidth: selected ? 2.5 : 1))
                .overlay(alignment: .topTrailing) {
                    if item.pinned {
                        Image(systemName: "pin.fill").font(.system(size: 10)).foregroundStyle(.white)
                            .padding(4).background(Circle().fill(Color.orange)).padding(5)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if hover {
                        Button { ClipboardManager.shared.delete(item) } label: {
                            Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette)
                                .foregroundStyle(.white, Color.black.opacity(0.55))
                        }.buttonStyle(.plain).padding(5).help("Remove")
                    }
                }
                .shadow(color: .black.opacity(hover ? 0.2 : 0.08), radius: hover ? 8 : 3, y: 2)
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 9))
                Text(caption).lineLimit(1)
                Spacer(minLength: 0)
                Text(item.date, format: .relative(presentation: .numeric, unitsStyle: .narrow))
            }
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
            .frame(width: 160)
        }
        .scaleEffect(hover ? 1.03 : 1)
        .animation(.easeOut(duration: 0.15), value: hover)
        .onHover { hover = $0 }
        .onTapGesture(count: 2) { line.open(item) }
        .onTapGesture { line.copy(item) }
        .onDrag { provider() }
        .contextMenu {
            Button("Copy") { line.copy(item) }
            Button("Open") { line.open(item) }
            if item.kind == .capture || item.kind == .image { Button("Mark Up…") { line.markup(item) } }
            if let u = line.fileURL(item) { Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([u]) } }
            Button(item.pinned ? "Unpin" : "Pin") { ClipboardManager.shared.togglePin(item) }
            Divider()
            Button("Remove") { ClipboardManager.shared.delete(item) }
        }
        .help(item.preview)
        .task(id: item.id) { await loadThumb() }
    }

    private var icon: String {
        switch item.kind {
        case .capture: return item.isRecording ? "record.circle" : "camera.viewfinder"
        case .image: return "photo"
        case .files: return "doc"
        case .text: return item.link != nil ? "link" : "text.alignleft"
        }
    }

    private var caption: String {
        switch item.kind {
        case .capture: return item.isRecording ? "Recording" : "Screenshot"
        case .image: return item.app ?? "Image"
        case .files: return item.preview
        case .text: return item.link?.host ?? (item.app ?? "Text")
        }
    }

    @ViewBuilder private var content: some View {
        switch item.kind {
        case .text:
            if let link = item.link {
                VStack(alignment: .leading, spacing: 4) {
                    Image(systemName: "globe").font(.system(size: 18)).foregroundStyle(.blue)
                    Spacer(minLength: 0)
                    Text(link.host ?? "").font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    Text(link.path.isEmpty ? "/" : link.path).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                }
                .padding(10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                Text(item.text ?? "")
                    .font(.system(size: 11))
                    .lineLimit(6)
                    .padding(10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        case .image, .capture, .files:
            ZStack {
                if let thumb { Image(nsImage: thumb).resizable().scaledToFill() }
                else { Image(systemName: icon).font(.system(size: 26)).foregroundStyle(.secondary) }
                if item.isRecording {
                    Image(systemName: "play.fill").font(.system(size: 14)).foregroundStyle(.white)
                        .padding(10).background(Circle().fill(.black.opacity(0.45)))
                }
            }
            .frame(width: 160, height: 100)
            .clipped()
        }
    }

    private func provider() -> NSItemProvider {
        if let u = line.fileURL(item), let p = NSItemProvider(contentsOf: u) { return p }
        return NSItemProvider(object: (item.text ?? "") as NSString)
    }

    private func loadThumb() async {
        if item.kind == .image { thumb = ClipboardManager.shared.image(item); return }
        guard let u = line.fileURL(item) else { return }
        let req = QLThumbnailGenerator.Request(fileAt: u, size: CGSize(width: 320, height: 200), scale: 2, representationTypes: .thumbnail)
        if let rep = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { thumb = rep.nsImage }
    }
}
