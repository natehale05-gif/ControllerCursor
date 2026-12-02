import AppKit
import QuickLookThumbnailing
import SwiftUI

/// Screenshots, recordings and everything you copy, hung on a line under the menu bar.
/// It's the same history as the clipboard panel, shown as a line you can grab things from.
final class Clothesline: NSObject, ObservableObject {
    static let shared = Clothesline()

    @Published var query = ""
    @Published var searching = false
    @Published var selected = 0
    @Published var hovering = false
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?
    private var keyMonitor: Any?
    var isVisible: Bool { panel?.isVisible ?? false }
    /// Shown or hidden; the island steps aside while it's down
    var onVisibilityChange: (Bool) -> Void = { _ in }

    var items: [ClipItem] {
        let all = ClipboardManager.shared.items
        let ordered = all.filter(\.pinned) + all.filter { !$0.pinned }
        return query.isEmpty ? ordered : ordered.filter { $0.matches(query) }
    }

    // MARK: Showing

    func toggle() { isVisible ? hide() : show(search: false) }

    func show(search: Bool, for seconds: TimeInterval? = nil) {
        hideWork?.cancel()
        searching = search
        if search { query = "" }
        selected = 0
        let p = panel ?? makePanel()
        panel = p
        guard let screen = NSScreen.withPointer else { return }
        let h: CGFloat = 190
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

    /// A new screenshot: drop the line for a moment so you can grab it
    func newCapture() {
        guard AppSettings.shared.data.tools.clotheslineAutoShow else { return }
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
        ZStack(alignment: .top) {
            LinearGradient(colors: [.black.opacity(0.55), .black.opacity(0)], startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)
            // The line itself
            Rope().stroke(Color.white.opacity(0.55), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                .frame(height: 30)
                .padding(.top, 14)
                .allowsHitTesting(false)
            HStack(alignment: .top, spacing: 0) {
                if line.searching || !line.query.isEmpty {
                    HStack {
                        Image(systemName: "magnifyingglass")
                        TextField("Find on the line", text: $line.query)
                            .textFieldStyle(.plain)
                            .focused($searchFocused)
                            .onChange(of: line.query) { _ in line.selected = 0 }
                    }
                    .padding(8)
                    .frame(width: 210)
                    .background(RoundedRectangle(cornerRadius: 10).fill(.ultraThinMaterial))
                    .padding(.leading, 16).padding(.top, 40)
                    .onAppear { searchFocused = true }
                }
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(alignment: .top, spacing: 18) {
                            let items = line.items
                            ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                                HangingCard(item: item, line: line, selected: i == line.selected, tilt: Double((i * 37) % 7) - 3)
                                    .id(item.id)
                            }
                            if items.isEmpty {
                                Text(line.query.isEmpty ? "Take a screenshot or copy something and it hangs here." : "Nothing matches")
                                    .foregroundStyle(.white.opacity(0.7)).padding(.top, 60)
                            }
                        }
                        .padding(.horizontal, 24)
                        .padding(.top, 18)
                    }
                    .onChange(of: line.selected) { s in
                        let i = line.items
                        if i.indices.contains(s) { withAnimation { proxy.scrollTo(i[s].id, anchor: .center) } }
                    }
                }
            }
        }
        .onHover { h in
            line.hovering = h
            if !h, !line.searching { line.scheduleHide(after: 1.5) }
        }
    }
}

struct Rope: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY + 4))
        p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.minY + 4), control: CGPoint(x: r.midX, y: r.maxY + 10))
        return p
    }
}

/// One item pegged to the line
struct HangingCard: View {
    let item: ClipItem
    @ObservedObject var line: Clothesline
    let selected: Bool
    let tilt: Double
    @State private var thumb: NSImage?
    @State private var hover = false

    var body: some View {
        VStack(spacing: 0) {
            // Clothes peg
            RoundedRectangle(cornerRadius: 2).fill(Color(white: 0.85)).frame(width: 8, height: 16)
                .shadow(radius: 1)
                .zIndex(1)
            content
                .frame(width: 150, height: 110)
                .background(RoundedRectangle(cornerRadius: 6).fill(background))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(selected ? Color.accentColor : .white.opacity(0.25), lineWidth: selected ? 3 : 1))
                .overlay(alignment: .topTrailing) {
                    if item.pinned { Image(systemName: "pin.fill").foregroundStyle(.orange).padding(5) }
                }
                .overlay(alignment: .topLeading) {
                    if hover {
                        Button { ClipboardManager.shared.delete(item) } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.white, .black.opacity(0.6))
                        }.buttonStyle(.plain).padding(4)
                    }
                }
                .padding(.top, -6)
                .shadow(color: .black.opacity(0.35), radius: 6, y: 4)
        }
        .rotationEffect(.degrees(hover ? 0 : tilt), anchor: .top)
        .scaleEffect(hover ? 1.06 : 1, anchor: .top)
        .animation(.spring(response: 0.3, dampingFraction: 0.6), value: hover)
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

    private var background: Color {
        if item.kind == .text { return item.link != nil ? Color(white: 0.16) : Color(red: 1, green: 0.95, blue: 0.7) }
        return Color(white: 0.12)
    }

    @ViewBuilder private var content: some View {
        switch item.kind {
        case .text:
            if let link = item.link {
                VStack(alignment: .leading, spacing: 6) {
                    Image(systemName: "globe").font(.title2).foregroundStyle(.blue)
                    Text(link.host ?? "").font(.system(size: 12, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
                    Text(link.path.isEmpty ? "/" : link.path).font(.system(size: 10)).foregroundStyle(.white.opacity(0.6)).lineLimit(2)
                }
                .padding(10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                // A note, like a sheet from Notes
                Text(item.text ?? "")
                    .font(.system(size: 11, design: (item.text ?? "").contains("{") ? .monospaced : .default))
                    .foregroundStyle(.black.opacity(0.85))
                    .lineLimit(7)
                    .padding(9).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        case .image, .capture, .files:
            ZStack {
                if let thumb { Image(nsImage: thumb).resizable().scaledToFill() }
                else { Image(systemName: item.kind == .files ? "doc.fill" : "photo").font(.largeTitle).foregroundStyle(.white.opacity(0.5)) }
                if item.isRecording {
                    Image(systemName: "play.circle.fill").font(.system(size: 34)).foregroundStyle(.white, .black.opacity(0.5))
                }
            }
            .frame(width: 150, height: 110)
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
        let req = QLThumbnailGenerator.Request(fileAt: u, size: CGSize(width: 300, height: 220), scale: 2, representationTypes: .thumbnail)
        if let rep = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { thumb = rep.nsImage }
    }
}
