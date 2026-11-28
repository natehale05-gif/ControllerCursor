import AppKit
import AVFoundation
import ImageIO
import PDFKit
import Quartz
import UniformTypeIdentifiers

/// Shrinks images, videos, PDFs and audio with Apple's own encoders (the Media Engine on Apple silicon),
/// from the clipboard, new screenshots and recordings, watched folders, or the drop zone
final class Optimizer: ObservableObject {
    static let shared = Optimizer()

    @Published private(set) var working: [String] = []
    var report: (String, String) -> Void = { _, _ in }   // title, detail

    private var tools: ToolSettings { AppSettings.shared.data.tools }
    private let queue = DispatchQueue(label: "consolemode.optimize", qos: .utility)
    private var watchTimer: Timer?
    private var known: [String: Set<String>] = [:]          // folder → files already seen
    private var pendingSizes: [String: (Int64, Int)] = [:]  // path → (size, stable checks)
    private static let doneAttr = "com.consolemode.optimized"

    static let originals: URL = {
        let f = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Console Mode/Originals", isDirectory: true)
        try? FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
        return f
    }()

    // MARK: Watching

    func start() {
        watchTimer?.invalidate()
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.scanFolders() }
        RunLoop.main.add(t, forMode: .common)
        watchTimer = t
        scanFolders()
    }

    static var screenshotFolder: URL {
        if let p = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location"), !p.isEmpty {
            return URL(fileURLWithPath: (p as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
    }

    private func scanFolders() {
        var folders: [(URL, Bool)] = []   // (folder, screen captures only)
        if tools.optimizeScreenshots || tools.optimizeRecordings { folders.append((Self.screenshotFolder, true)) }
        for f in tools.watchedFolders { folders.append((URL(fileURLWithPath: f, isDirectory: true), false)) }
        for (folder, capturesOnly) in folders {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { continue }
            let set = Set(names.filter { !$0.hasPrefix(".") })
            guard let seen = known[folder.path] else { known[folder.path] = set; continue }   // first look: existing files stay as they are
            for name in set.subtracting(seen) {
                let url = folder.appendingPathComponent(name)
                if capturesOnly {
                    guard Self.isScreenCapture(url) else { continue }
                    let isVideo = Self.kind(url) == .video
                    if isVideo ? !tools.optimizeRecordings : !tools.optimizeScreenshots { continue }
                }
                guard Self.kind(url) != nil, !Self.isDone(url) else { continue }
                waitUntilStable(url)
            }
            known[folder.path] = set
        }
        checkPending()
    }

    /// Recordings keep growing until they stop; wait until the size holds still
    private func waitUntilStable(_ url: URL) { pendingSizes[url.path] = (-1, 0) }

    private func checkPending() {
        for (path, (lastSize, stable)) in pendingSizes {
            let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int64) ?? -1
            if size < 0 { pendingSizes[path] = nil; continue }
            if size == lastSize {
                if stable >= 1 { pendingSizes[path] = nil; optimize([URL(fileURLWithPath: path)]) }
                else { pendingSizes[path] = (size, stable + 1) }
            } else {
                pendingSizes[path] = (size, 0)
            }
        }
    }

    private static func isScreenCapture(_ url: URL) -> Bool {
        let size = getxattr(url.path, "com.apple.metadata:kMDItemIsScreenCapture", nil, 0, 0, 0)
        if size > 0 { return true }
        let n = url.lastPathComponent
        return n.hasPrefix("Screenshot") || n.hasPrefix("Screen Recording") || n.hasPrefix("Screen Shot")
    }

    private static func isDone(_ url: URL) -> Bool { getxattr(url.path, doneAttr, nil, 0, 0, 0) >= 0 }
    private static func markDone(_ url: URL) { var one: UInt8 = 1; setxattr(url.path, doneAttr, &one, 1, 0, 0) }

    // MARK: Kinds

    enum Kind { case image, video, pdf, audio }

    static func kind(_ url: URL) -> Kind? {
        guard let type = UTType(filenameExtension: url.pathExtension.lowercased()) else { return nil }
        if type.conforms(to: .pdf) { return .pdf }
        if type.conforms(to: .gif) { return nil }   // animated; leave alone
        if type.conforms(to: .image) { return .image }
        if type.conforms(to: .movie) || type.conforms(to: .video) { return .video }
        if type.conforms(to: .wav) || type.conforms(to: .aiff) || url.pathExtension.lowercased() == "flac" { return .audio }
        return nil
    }

    // MARK: Optimizing files

    /// Optimizes files in place (originals go to the backup folder). `fit` squeezes them under the size limit.
    func optimize(_ urls: [URL], fit: Bool = false) {
        for url in urls {
            guard let kind = Self.kind(url) else {
                report("Can't shrink \(url.lastPathComponent)", "Images, videos, PDFs and WAV/AIFF/FLAC audio work.")
                continue
            }
            let name = url.lastPathComponent
            working.append(name)
            let limit = fit && tools.fitUnderMB > 0 ? Int64(tools.fitUnderMB * 1_000_000) : nil
            let t = tools
            queue.async { [weak self] in
                guard let self else { return }
                let before = Self.size(url)
                let finish: (URL?) -> Void = { result in
                    DispatchQueue.main.async {
                        self.working.removeAll { $0 == name }
                        guard let result else { self.report("Already small", name); return }
                        let after = Self.size(result)
                        let saved = before > 0 ? Int((1 - Double(after) / Double(before)) * 100) : 0
                        self.report(saved > 0 ? "Saved \(saved)%" : "Done", "\(result.lastPathComponent) · \(Self.mb(after))")
                    }
                }
                switch kind {
                case .image: finish(self.optimizeImage(url, settings: t, limit: limit))
                case .pdf: finish(self.optimizePDF(url, settings: t))
                case .video: self.optimizeVideo(url, settings: t, limit: limit, done: finish)
                case .audio: self.convertAudio(url, settings: t, done: finish)
                }
            }
        }
    }

    static func size(_ url: URL) -> Int64 { (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0 }
    static func mb(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }

    /// Puts the original in the backup folder and the new file where it was
    private func replace(_ original: URL, with temp: URL, newExtension: String? = nil, keep: Bool) -> URL? {
        let fm = FileManager.default
        var dest = original
        if let ext = newExtension, ext.lowercased() != original.pathExtension.lowercased() {
            dest = original.deletingPathExtension().appendingPathExtension(ext)
        }
        do {
            if keep {
                let day = Self.originals.appendingPathComponent(ISO8601DateFormatter().string(from: Date()).prefix(10).description, isDirectory: true)
                try fm.createDirectory(at: day, withIntermediateDirectories: true)
                var backup = day.appendingPathComponent(original.lastPathComponent)
                if fm.fileExists(atPath: backup.path) {
                    backup = day.appendingPathComponent(UUID().uuidString.prefix(6) + "-" + original.lastPathComponent)
                }
                try fm.moveItem(at: original, to: backup)
            } else {
                try fm.removeItem(at: original)
            }
            if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
            try fm.moveItem(at: temp, to: dest)
            Self.markDone(dest)
            return dest
        } catch {
            return nil
        }
    }

    private func tempURL(_ ext: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("cm-\(UUID().uuidString).\(ext)")
    }

    // MARK: Images

    /// Re-encodes an image; returns nil when it didn't get smaller
    func encodeImage(_ img: CGImage, as type: UTType, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    static func hasAlpha(_ img: CGImage) -> Bool {
        switch img.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return false
        default: return true
        }
    }

    private func optimizeImage(_ url: URL, settings t: ToolSettings, limit: Int64?) -> URL? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              var img = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { return nil }
        // Keep the photo upright now that the orientation tag is dropped
        if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let o = props[kCGImagePropertyOrientation] as? UInt32, o != 1,
           let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailWithTransform: true,
                                                                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                    kCGImageSourceThumbnailMaxPixelSize: max(img.width, img.height)] as CFDictionary) {
            img = thumb
        }
        let original = Self.size(url)
        let ext = url.pathExtension.lowercased()
        var type: UTType = .png, newExt = ext
        if ["jpg", "jpeg"].contains(ext) { type = .jpeg }
        else if ["heic", "heif"].contains(ext) { type = .heic }
        else if ext == "png" {
            if t.opaquePNGToJPEG || limit != nil, !Self.hasAlpha(img) { type = .jpeg; newExt = "jpg" }
        } else if ["tif", "tiff", "bmp"].contains(ext) {
            type = Self.hasAlpha(img) ? .png : .jpeg; newExt = type == .png ? "png" : "jpg"
        }
        var quality = t.imageQuality
        var data = encodeImage(img, as: type, quality: quality)
        // Fit under the size limit: lower quality, then shrink
        if let limit {
            var scaled = img
            var tries = 0
            while let d = data, Int64(d.count) > limit, tries < 12 {
                tries += 1
                if type != .png, quality > 0.45 { quality -= 0.1 }
                else if let smaller = Self.scale(scaled, by: 0.8) { scaled = smaller }
                else { break }
                data = encodeImage(scaled, as: type, quality: quality)
            }
        }
        guard let data, Int64(data.count) < original || newExt != ext else { Self.markDone(url); return nil }
        let tmp = tempURL(newExt)
        guard (try? data.write(to: tmp)) != nil else { return nil }
        return replace(url, with: tmp, newExtension: newExt, keep: t.keepOriginals)
    }

    static func scale(_ img: CGImage, by f: CGFloat) -> CGImage? {
        let w = Int(CGFloat(img.width) * f), h = Int(CGFloat(img.height) * f)
        guard w > 32, h > 32, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    // MARK: Clipboard

    /// Copied images without transparency become a much smaller JPEG on the clipboard
    func optimizeClipboard() {
        guard tools.optimizeClipboard else { return }
        let pb = NSPasteboard.general
        let change = pb.changeCount
        guard let raw = pb.data(forType: .png) ?? pb.data(forType: .tiff),
              let src = CGImageSourceCreateWithData(raw as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil), !Self.hasAlpha(img) else { return }
        let q = tools.imageQuality
        queue.async { [weak self] in
            guard let self, let jpeg = self.encodeImage(img, as: .jpeg, quality: q), jpeg.count < raw.count else { return }
            DispatchQueue.main.async {
                guard pb.changeCount == change else { return }   // something else was copied meanwhile
                pb.clearContents()
                pb.setData(jpeg, forType: NSPasteboard.PasteboardType(UTType.jpeg.identifier))
                ClipboardManager.shared.markOwnChange()
                let saved = Int((1 - Double(jpeg.count) / Double(raw.count)) * 100)
                if saved > 10 { self.report("Copied image \(saved)% smaller", Self.mb(Int64(jpeg.count))) }
            }
        }
    }

    // MARK: PDF

    private func optimizePDF(_ url: URL, settings t: ToolSettings) -> URL? {
        guard let doc = PDFDocument(url: url) else { return nil }
        let filterURL = URL(fileURLWithPath: "/System/Library/Filters/Reduce File Size.qfilter")
        let tmp = tempURL("pdf")
        var options: [PDFDocumentWriteOption: Any] = [:]
        if let filter = QuartzFilter(url: filterURL) { options[PDFDocumentWriteOption(rawValue: "QuartzFilter")] = filter }
        guard doc.write(to: tmp, withOptions: options), Self.size(tmp) > 0, Self.size(tmp) < Self.size(url) else {
            try? FileManager.default.removeItem(at: tmp)
            Self.markDone(url)
            return nil
        }
        return replace(url, with: tmp, keep: t.keepOriginals)
    }

    // MARK: Video

    private func optimizeVideo(_ url: URL, settings t: ToolSettings, limit: Int64?, done: @escaping (URL?) -> Void) {
        let asset = AVURLAsset(url: url)
        let preset: String
        switch t.maxVideoHeight {
        case ..<800: preset = AVAssetExportPreset1280x720
        case ..<1500: preset = AVAssetExportPresetHEVC1920x1080
        default: preset = AVAssetExportPresetHEVC3840x2160
        }
        guard let export = AVAssetExportSession(asset: asset, presetName: preset) else { done(nil); return }
        let ext = url.pathExtension.lowercased() == "mov" ? "mov" : "mp4"
        let tmp = tempURL(ext)
        export.outputURL = tmp
        export.outputFileType = ext == "mov" ? .mov : .mp4
        export.shouldOptimizeForNetworkUse = true
        if let limit { export.fileLengthLimit = limit }
        export.exportAsynchronously { [weak self] in
            guard let self else { return }
            guard export.status == .completed, Self.size(tmp) > 0, Self.size(tmp) < Self.size(url) || limit != nil else {
                try? FileManager.default.removeItem(at: tmp)
                Self.markDone(url)
                done(nil)
                return
            }
            done(self.replace(url, with: tmp, keep: t.keepOriginals))
        }
    }

    // MARK: Audio

    private func convertAudio(_ url: URL, settings t: ToolSettings, done: @escaping (URL?) -> Void) {
        guard let export = AVAssetExportSession(asset: AVURLAsset(url: url), presetName: AVAssetExportPresetAppleM4A) else {
            done(nil); return
        }
        let tmp = tempURL("m4a")
        export.outputURL = tmp
        export.outputFileType = .m4a
        export.exportAsynchronously { [weak self] in
            guard let self, export.status == .completed else { done(nil); return }
            done(self.replace(url, with: tmp, newExtension: "m4a", keep: t.keepOriginals))
        }
    }
}

// MARK: - Drop zone

/// Appears in the corner while you drag files; drop to shrink them (or fit them under the size limit)
final class DropZone {
    private let panel: NSPanel
    private var dragMonitor: Any?
    private var upMonitor: Any?
    private var lastDragChange = NSPasteboard(name: .drag).changeCount

    init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 150),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .floating
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let view = DropZoneView(frame: panel.contentLayoutRect)
        view.onDrop = { [weak self] urls, fit in
            self?.hide()
            Optimizer.shared.optimize(urls, fit: fit)
        }
        panel.contentView = view
    }

    func start() {
        dragMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDragged) { [weak self] _ in self?.dragging() }
        upMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self?.hide() }
        }
    }

    private func dragging() {
        guard AppSettings.shared.data.tools.dropZone, !panel.isVisible else { return }
        let pb = NSPasteboard(name: .drag)
        guard pb.changeCount != lastDragChange else { return }
        lastDragChange = pb.changeCount
        guard let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              urls.contains(where: { Optimizer.kind($0) != nil }) else { return }
        guard let screen = NSScreen.withPointer else { return }
        let f = screen.visibleFrame
        (panel.contentView as? DropZoneView)?.showFit = AppSettings.shared.data.tools.fitUnderMB > 0
        panel.setFrameOrigin(NSPoint(x: f.maxX - panel.frame.width - 20, y: f.minY + 20))
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.15; panel.animator().alphaValue = 1 }
    }

    func hide() { panel.orderOut(nil) }
}

final class DropZoneView: NSView {
    var onDrop: ([URL], Bool) -> Void = { _, _ in }
    var showFit = true { didSet { needsDisplay = true } }
    private var hoverFit: Bool?

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError() }

    private var fitRect: NSRect { NSRect(x: bounds.midX + 4, y: 8, width: bounds.width / 2 - 12, height: bounds.height - 16) }
    private var shrinkRect: NSRect {
        showFit ? NSRect(x: 8, y: 8, width: bounds.width / 2 - 12, height: bounds.height - 16) : bounds.insetBy(dx: 8, dy: 8)
    }

    override func draw(_ dirtyRect: NSRect) {
        func zone(_ r: NSRect, _ title: String, _ sub: String, _ icon: String, hot: Bool) {
            let path = NSBezierPath(roundedRect: r, xRadius: 16, yRadius: 16)
            (hot ? NSColor.controlAccentColor : NSColor(white: 0.1, alpha: 0.88)).setFill()
            path.fill()
            NSColor(white: 1, alpha: 0.35).setStroke()
            path.setLineDash([6, 4], count: 2, phase: 0)
            path.lineWidth = 1.5
            path.stroke()
            if let img = NSImage(systemSymbolName: icon, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 26, weight: .semibold))?.tinted(.white) {
                img.draw(at: NSPoint(x: r.midX - img.size.width / 2, y: r.midY + 4), from: .zero, operation: .sourceOver, fraction: 1)
            }
            let t = NSAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: 14, weight: .semibold), .foregroundColor: NSColor.white])
            t.draw(at: NSPoint(x: r.midX - t.size().width / 2, y: r.midY - 18))
            let s = NSAttributedString(string: sub, attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor(white: 1, alpha: 0.7)])
            s.draw(at: NSPoint(x: r.midX - s.size().width / 2, y: r.midY - 34))
        }
        zone(shrinkRect, "Shrink", "same quality", "arrow.down.right.and.arrow.up.left", hot: hoverFit == false)
        if showFit {
            let mb = AppSettings.shared.data.tools.fitUnderMB
            zone(fitRect, "Under \(mb.truncatingRemainder(dividingBy: 1) == 0 ? String(Int(mb)) : String(mb)) MB", "for sharing", "paperplane.fill", hot: hoverFit == true)
        }
    }

    private func which(_ sender: NSDraggingInfo) -> Bool {
        showFit && fitRect.contains(convert(sender.draggingLocation, from: nil))
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let fit = which(sender)
        if hoverFit != fit { hoverFit = fit; needsDisplay = true }
        return .copy
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { hoverFit = nil; needsDisplay = true }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let fit = which(sender)
        hoverFit = nil
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                                options: [.urlReadingFileURLsOnly: true]) as? [URL] else { return false }
        onDrop(urls, fit)
        return true
    }
}
