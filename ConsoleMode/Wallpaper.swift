import AppKit
import CoreImage
import SwiftUI
import UniformTypeIdentifiers

/// Wallpapers per display: fill / fit / extend, one picture spanned across all displays, light and dark
/// versions, slideshows, the same picture on every Space, film grain and rounded screen corners
final class WallpaperManager: ObservableObject {
    static let shared = WallpaperManager()

    @Published private(set) var library: [String] = []      // file names, newest first
    private var timer: Timer?
    private var observers: [Any] = []
    private var grainPanels: [NSPanel] = []
    private var cornerPanels: [NSPanel] = []
    private let work = DispatchQueue(label: "consolemode.wallpaper", qos: .userInitiated)

    static let folder: URL = {
        let f = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Console Mode/Wallpapers", isDirectory: true)
        try? FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
        return f
    }()
    static let rendered: URL = {
        let f = folder.appendingPathComponent(".rendered", isDirectory: true)
        try? FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
        return f
    }()

    private var tools: ToolSettings { AppSettings.shared.data.tools }

    // MARK: Lifecycle

    func start() {
        reloadLibrary()
        guard observers.isEmpty else { return }
        let ws = NSWorkspace.shared.notificationCenter
        observers.append(ws.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            if self?.tools.wallpaperAllSpaces == true { self?.applyAll() }
        })
        observers.append(DistributedNotificationCenter.default().addObserver(forName: .init("AppleInterfaceThemeChangedNotification"),
                                                                             object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self?.applyAll() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                                object: nil, queue: .main) { [weak self] _ in
            self?.applyAll(); self?.updateExtras()
        })
        let t = Timer(timeInterval: 30, repeats: true) { [weak self] _ in self?.slideshowTick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        updateExtras()
        if !tools.wallpapers.isEmpty { applyAll() }
    }

    func settingsChanged() { updateExtras() }

    func reloadLibrary() {
        let fm = FileManager.default
        let files = ((try? fm.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: [.creationDateKey])) ?? [])
            .filter { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .image) == true }
            .sorted {
                let a = (try? $0.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
                return a > b
            }
        library = files.map(\.lastPathComponent)
    }

    /// Copies images (or every image in dropped folders) into the library, so they survive moved
    /// originals and unplugged drives
    func importItems(_ urls: [URL]) {
        let fm = FileManager.default
        var images: [URL] = []
        for u in urls {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: u.path, isDirectory: &isDir), isDir.boolValue,
               let e = fm.enumerator(at: u, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                for case let f as URL in e where UTType(filenameExtension: f.pathExtension)?.conforms(to: .image) == true { images.append(f) }
            } else if UTType(filenameExtension: u.pathExtension)?.conforms(to: .image) == true {
                images.append(u)
            }
        }
        work.async { [weak self] in
            for img in images {
                var dest = Self.folder.appendingPathComponent(img.lastPathComponent)
                if fm.fileExists(atPath: dest.path) { dest = Self.folder.appendingPathComponent(UUID().uuidString.prefix(6) + "-" + img.lastPathComponent) }
                try? fm.copyItem(at: img, to: dest)
            }
            DispatchQueue.main.async { self?.reloadLibrary() }
        }
    }

    func remove(_ name: String) {
        try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(name))
        reloadLibrary()
    }

    // MARK: Displays

    static func key(for screen: NSScreen) -> String {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(screen.displayID)?.takeRetainedValue() else { return "\(screen.displayID)" }
        return CFUUIDCreateString(nil, uuid) as String
    }

    func config(for screen: NSScreen) -> DisplayWallpaper {
        tools.wallpapers[Self.key(for: screen)] ?? DisplayWallpaper()
    }

    func update(_ screen: NSScreen, _ change: (inout DisplayWallpaper) -> Void) {
        var c = config(for: screen)
        change(&c)
        AppSettings.shared.data.tools.wallpapers[Self.key(for: screen)] = c
        apply(on: screen)
    }

    /// Sets a picture on one display, or on every display (or spanned across them)
    func set(_ name: String, on screen: NSScreen?, dark: Bool = false) {
        if tools.wallpaperSpan || screen == nil {
            for s in NSScreen.screens { update(s) { if dark { $0.dark = name } else { $0.light = name } } }
        } else if let screen {
            update(screen) { if dark { $0.dark = name } else { $0.light = name } }
        }
        if tools.wallpaperSpan { applyAll() }
    }

    private var isDark: Bool { UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark" }

    func applyAll() {
        if tools.wallpaperSpan { applySpan(); return }
        for s in NSScreen.screens { apply(on: s) }
    }

    func apply(on screen: NSScreen) {
        if tools.wallpaperSpan { applySpan(); return }
        let c = config(for: screen)
        guard let name = (isDark ? c.dark : nil) ?? c.light else { return }
        let src = Self.folder.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: src.path) else { return }
        let size = screen.frame.size
        let scale = screen.backingScaleFactor
        work.async {
            var url = src
            var options: [NSWorkspace.DesktopImageOptionKey: Any] = [.imageScaling: NSImageScaling.scaleProportionallyUpOrDown.rawValue,
                                                                     .allowClipping: true]
            switch c.fit {
            case .fill: break
            case .fit: options[.allowClipping] = false; options[.fillColor] = NSColor.black
            case .extend:
                if let r = Self.renderExtended(src, size: CGSize(width: size.width * scale, height: size.height * scale)) { url = r }
            }
            DispatchQueue.main.async { try? NSWorkspace.shared.setDesktopImageURL(url, for: screen, options: options) }
        }
    }

    /// One picture across every display, following the arrangement in System Settings
    private func applySpan() {
        guard let first = NSScreen.screens.first else { return }
        let c = config(for: first)
        guard let name = (isDark ? c.dark : nil) ?? c.light else { return }
        let src = Self.folder.appendingPathComponent(name)
        let screens = NSScreen.screens.map { ($0, $0.frame, $0.backingScaleFactor) }
        work.async {
            guard let img = CIImage(contentsOf: src) else { return }
            let all = screens.reduce(screens[0].1) { $0.union($1.1) }
            // Scale the picture to cover the whole arrangement
            let k = max(all.width / img.extent.width, all.height / img.extent.height)
            let scaled = img.transformed(by: CGAffineTransform(scaleX: k, y: k))
            let dx = (scaled.extent.width - all.width) / 2, dy = (scaled.extent.height - all.height) / 2
            let ctx = CIContext()
            for (screen, f, s) in screens {
                let crop = CGRect(x: f.minX - all.minX + dx, y: f.minY - all.minY + dy, width: f.width, height: f.height)
                let piece = scaled.cropped(to: crop)
                    .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
                    .transformed(by: CGAffineTransform(scaleX: s, y: s))
                let out = Self.rendered.appendingPathComponent("span-\(screen.displayID)-\(name.hashValue).jpg")
                try? ctx.writeJPEGRepresentation(of: piece, to: out, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                 options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.92])
                DispatchQueue.main.async { try? NSWorkspace.shared.setDesktopImageURL(out, for: screen, options: [.allowClipping: true]) }
            }
        }
    }

    /// The whole picture, with a blurred copy of itself filling the rest of the screen
    private static func renderExtended(_ src: URL, size: CGSize) -> URL? {
        let out = rendered.appendingPathComponent("extend-\(Int(size.width))x\(Int(size.height))-\(src.lastPathComponent).jpg")
        if FileManager.default.fileExists(atPath: out.path) { return out }
        guard let img = CIImage(contentsOf: src) else { return nil }
        let cover = max(size.width / img.extent.width, size.height / img.extent.height)
        let fit = min(size.width / img.extent.width, size.height / img.extent.height)
        let bg = img.transformed(by: CGAffineTransform(scaleX: cover, y: cover)).clampedToExtent()
            .applyingGaussianBlur(sigma: 60).cropped(to: CGRect(origin: .zero, size: size))
            .applyingFilter("CIColorControls", parameters: [kCIInputBrightnessKey: -0.08])
        let fg = img.transformed(by: CGAffineTransform(scaleX: fit, y: fit))
        let placed = fg.transformed(by: CGAffineTransform(translationX: (size.width - fg.extent.width) / 2, y: (size.height - fg.extent.height) / 2))
        let composed = placed.composited(over: bg).cropped(to: CGRect(origin: .zero, size: size))
        try? CIContext().writeJPEGRepresentation(of: composed, to: out, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                 options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.92])
        return out
    }

    // MARK: Slideshow and shortcuts

    func next(on screen: NSScreen?) { step(on: screen, by: 1) }
    func previous(on screen: NSScreen?) { step(on: screen, by: -1) }

    func random(on screen: NSScreen?) {
        guard let name = library.randomElement() else { return }
        set(name, on: screen)
    }

    private func step(on screen: NSScreen?, by d: Int) {
        guard !library.isEmpty, let s = screen ?? NSScreen.screens.first else { return }
        let c = config(for: s)
        let i = c.light.flatMap { library.firstIndex(of: $0) } ?? -1
        let n = c.shuffle && d > 0 ? Int.random(in: 0..<library.count) : (i + d + library.count) % library.count
        set(library[n], on: tools.wallpaperSpan ? nil : s)
        update(s) { $0.lastChange = Date() }
    }

    private func slideshowTick() {
        for s in NSScreen.screens {
            let c = config(for: s)
            guard c.slideshowMinutes > 0, Date().timeIntervalSince(c.lastChange) >= Double(c.slideshowMinutes * 60) else { continue }
            step(on: s, by: 1)
            if tools.wallpaperSpan { break }
        }
    }

    // MARK: Grain and rounded corners

    func updateExtras() {
        grainPanels.forEach { $0.orderOut(nil) }
        cornerPanels.forEach { $0.orderOut(nil) }
        grainPanels = []
        cornerPanels = []
        if tools.wallpaperGrain > 0.01 {
            let tile = Self.noiseTile()
            for s in NSScreen.screens {
                let p = Self.overlayPanel(frame: s.frame, level: NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 1))
                let v = NSView(frame: NSRect(origin: .zero, size: s.frame.size))
                v.wantsLayer = true
                v.layer?.backgroundColor = NSColor(patternImage: tile).cgColor
                v.alphaValue = CGFloat(tools.wallpaperGrain) * 0.25
                p.contentView = v
                p.orderFrontRegardless()
                grainPanels.append(p)
            }
        }
        if tools.roundedCorners {
            let r: CGFloat = 10
            for s in NSScreen.screens {
                let builtIn = CGDisplayIsBuiltin(s.displayID) != 0
                // Built-in screens already have rounded top corners
                var corners: [(CGFloat, CGFloat, Int)] = [(s.frame.minX, s.frame.minY, 0), (s.frame.maxX - r, s.frame.minY, 1)]
                if !builtIn { corners += [(s.frame.minX, s.frame.maxY - r, 2), (s.frame.maxX - r, s.frame.maxY - r, 3)] }
                for (x, y, which) in corners {
                    let p = Self.overlayPanel(frame: NSRect(x: x, y: y, width: r, height: r), level: .screenSaver)
                    p.contentView = CornerView(corner: which, frame: NSRect(x: 0, y: 0, width: r, height: r))
                    p.orderFrontRegardless()
                    cornerPanels.append(p)
                }
            }
        }
    }

    private static func overlayPanel(frame: NSRect, level: NSWindow.Level) -> NSPanel {
        let p = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.ignoresMouseEvents = true
        p.hasShadow = false
        p.level = level
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        return p
    }

    private static func noiseTile() -> NSImage {
        let n = 128
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n, bitsPerSample: 8, samplesPerPixel: 2,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceWhite, bytesPerRow: n * 2, bitsPerPixel: 16)!
        let p = rep.bitmapData!
        for i in 0..<(n * n) { p[i * 2] = UInt8.random(in: 0...255); p[i * 2 + 1] = 255 }
        let img = NSImage(size: NSSize(width: n, height: n))
        img.addRepresentation(rep)
        return img
    }
}

/// A black quarter-circle mask for one screen corner (0 bottom-left, 1 bottom-right, 2 top-left, 3 top-right)
final class CornerView: NSView {
    let corner: Int
    init(corner: Int, frame: NSRect) { self.corner = corner; super.init(frame: frame) }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.width
        let path = NSBezierPath(rect: bounds)
        let center: NSPoint
        switch corner {
        case 0: center = NSPoint(x: r, y: r)
        case 1: center = NSPoint(x: 0, y: r)
        case 2: center = NSPoint(x: r, y: 0)
        default: center = NSPoint(x: 0, y: 0)
        }
        path.append(NSBezierPath(ovalIn: NSRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)).reversed)
        NSColor.black.setFill()
        path.fill()
    }
}

// MARK: - Settings page

struct WallpaperPane: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var walls = WallpaperManager.shared
    @State private var screenIndex = 0
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 4)

    private var screen: NSScreen? { NSScreen.screens.indices.contains(screenIndex) ? NSScreen.screens[screenIndex] : NSScreen.screens.first }

    var body: some View {
        Form {
            Section {
                if NSScreen.screens.count > 1 && !settings.data.tools.wallpaperSpan {
                    Picker("Display", selection: $screenIndex) {
                        ForEach(NSScreen.screens.indices, id: \.self) { i in Text(NSScreen.screens[i].localizedName).tag(i) }
                    }
                    .pickerStyle(.segmented)
                }
                if let s = screen {
                    let c = walls.config(for: s)
                    Picker("Fit", selection: SwiftUI.Binding(get: { c.fit }, set: { v in walls.update(s) { $0.fit = v } })) {
                        Text("Fill").tag(DisplayWallpaper.Fit.fill)
                        Text("Fit").tag(DisplayWallpaper.Fit.fit)
                        Text("Extend (blurred edges)").tag(DisplayWallpaper.Fit.extend)
                    }
                    Picker("Slideshow", selection: SwiftUI.Binding(get: { c.slideshowMinutes }, set: { v in walls.update(s) { $0.slideshowMinutes = v; $0.lastChange = Date() } })) {
                        Text("Off").tag(0); Text("Every 15 minutes").tag(15); Text("Every hour").tag(60)
                        Text("Every day").tag(1440)
                    }
                    Toggle("Shuffle", isOn: SwiftUI.Binding(get: { c.shuffle }, set: { v in walls.update(s) { $0.shuffle = v } }))
                    if let dark = c.dark {
                        HStack {
                            Text("Dark Mode wallpaper: \(dark)").lineLimit(1).foregroundStyle(.secondary)
                            Spacer()
                            Button("Remove") { walls.update(s) { $0.dark = nil } }
                        }
                    }
                }
                Toggle("One picture across all displays", isOn: $settings.data.tools.wallpaperSpan)
                    .onChange(of: settings.data.tools.wallpaperSpan) { _ in walls.applyAll() }
                Toggle("Same wallpaper on every Space", isOn: $settings.data.tools.wallpaperAllSpaces)
            } header: {
                Text("Wallpaper")
            } footer: {
                Text("Click a picture to use it. Right-click for Dark Mode. ⌃⌥⌘→ / ← switch pictures on the display you're using.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(walls.library, id: \.self) { name in
                        let current = screen.map { walls.config(for: $0).light == name } ?? false
                        WallThumb(name: name, current: current)
                            .onTapGesture { walls.set(name, on: settings.data.tools.wallpaperSpan ? nil : screen) }
                            .contextMenu {
                                Button("Use on This Display") { walls.set(name, on: screen) }
                                Button("Use on All Displays") { walls.set(name, on: nil) }
                                Button("Use in Dark Mode") { walls.set(name, on: settings.data.tools.wallpaperSpan ? nil : screen, dark: true) }
                                Divider()
                                Button("Remove from Library") { walls.remove(name) }
                            }
                    }
                }
                .padding(.vertical, 4)
                if walls.library.isEmpty {
                    Text("Drag pictures or folders here, or add them below.").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 80)
                }
                Button("Add Pictures…") {
                    let p = NSOpenPanel()
                    p.allowsMultipleSelection = true
                    p.canChooseDirectories = true
                    p.allowedContentTypes = [.image, .folder]
                    if p.runModal() == .OK { walls.importItems(p.urls) }
                }
            } header: {
                Text("Library")
            }
            .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                for pr in providers { _ = pr.loadObject(ofClass: URL.self) { u, _ in if let u { DispatchQueue.main.async { walls.importItems([u]) } } } }
                return true
            }
            Section("Extras") {
                LabeledContent("Film grain") { Slider(value: $settings.data.tools.wallpaperGrain, in: 0...1) }
                Toggle("Rounded screen corners", isOn: $settings.data.tools.roundedCorners)
            }
        }
        .formStyle(.grouped)
        .onAppear { walls.reloadLibrary() }
    }
}

struct WallThumb: View {
    let name: String
    let current: Bool
    @State private var image: NSImage?
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.2))
            if let image { Image(nsImage: image).resizable().scaledToFill() }
        }
        .frame(height: 80)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(current ? Color.accentColor : .clear, lineWidth: 3))
        .task(id: name) {
            let url = WallpaperManager.folder.appendingPathComponent(name)
            image = await Task.detached {
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                            kCGImageSourceThumbnailMaxPixelSize: 400] as CFDictionary)
                else { return nil }
                return NSImage(cgImage: cg, size: .zero)
            }.value
        }
    }
}
