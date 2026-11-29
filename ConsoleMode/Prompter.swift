import AppKit
import AVFoundation
import Speech
import SwiftUI

/// Teleprompter under the notch: follows your voice word by word, scrolls on its own, or scrolls while you talk
final class Teleprompter: ObservableObject {
    static let shared = Teleprompter()

    struct Sentence: Identifiable { let id: Int; let range: Range<Int> }

    @Published private(set) var words: [String] = []
    @Published private(set) var sentences: [Sentence] = []
    @Published private(set) var position = 0              // index of the next word to say
    @Published private(set) var running = false
    @Published private(set) var level: Float = 0          // mic level 0…1
    @Published var message: String?

    private var panel: NSPanel?
    private var timer: Timer?
    private var engine: AVAudioEngine?
    /// Read from the audio thread, swapped on the main thread
    private let requestLock = NSLock()
    private var _request: SFSpeechAudioBufferRecognitionRequest?
    private var request: SFSpeechAudioBufferRecognitionRequest? {
        get { requestLock.lock(); defer { requestLock.unlock() }; return _request }
        set { requestLock.lock(); _request = newValue; requestLock.unlock() }
    }
    private var taskID = 0
    private var task: SFSpeechRecognitionTask?
    private var restartWork: DispatchWorkItem?
    private var normalized: [String] = []
    private var lastSpoke = Date.distantPast
    private var carry = 0.0

    var isVisible: Bool { panel?.isVisible ?? false }
    private var tools: ToolSettings { AppSettings.shared.data.tools }

    // MARK: Script

    func load(_ script: String) {
        var w: [String] = [], s: [Sentence] = []
        var start = 0
        for paragraph in script.components(separatedBy: .newlines) {
            let tokens = paragraph.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            for t in tokens {
                w.append(t)
                if let last = t.last, ".!?".contains(last) {
                    s.append(Sentence(id: s.count, range: start..<w.count)); start = w.count
                }
            }
            if w.count > start { s.append(Sentence(id: s.count, range: start..<w.count)); start = w.count }
        }
        words = w
        sentences = s
        normalized = w.map(Self.norm)
        position = 0
    }

    static func norm(_ s: String) -> String {
        s.lowercased().folding(options: .diacriticInsensitive, locale: nil).filter { $0.isLetter || $0.isNumber }
    }

    var currentSentence: Int { sentences.firstIndex { $0.range.contains(position) } ?? max(0, sentences.count - 1) }

    // MARK: Showing

    func toggle() { isVisible ? close() : show() }

    func show() {
        load(tools.script)
        let p = panel ?? {
            let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.level = .statusBar
            p.hasShadow = true
            p.hidesOnDeactivate = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            p.sharingType = .none        // hidden from screen sharing and recordings
            return p
        }()
        panel = p
        p.contentView = NSHostingView(rootView: PrompterView(prompter: self))
        place()
        p.orderFrontRegardless()
        DynamicIsland.shared.suspend(true)   // they share the notch
    }

    /// Centered under the menu bar (and the notch) of the display you're on
    func place() {
        guard let p = panel, let screen = NSScreen.withPointer ?? NSScreen.screens.first else { return }
        let w = tools.prompterWidth, h = tools.prompterHeight
        let top = screen.frame.maxY - (screen.frame.maxY - screen.visibleFrame.maxY)
        p.setFrame(NSRect(x: screen.frame.midX - w / 2, y: top - h, width: w, height: h), display: true)
    }

    func close() {
        pause()
        panel?.orderOut(nil)
        DynamicIsland.shared.suspend(false)
    }

    // MARK: Running

    func toggleRunning() { running ? pause() : start() }

    func start() {
        guard !words.isEmpty else { return }
        if position >= words.count { position = 0 }
        running = true
        message = nil
        lastSpoke = Date()
        switch tools.prompterMode {
        case .classic:
            startTimer()
        case .voiceActivated:
            startTimer()
            startListening(recognize: false)
        case .wordTracking:
            startListening(recognize: true)
        }
    }

    func pause() {
        running = false
        timer?.invalidate()
        timer = nil
        stopListening()
    }

    private func startTimer() {
        timer?.invalidate()
        let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in self?.tickScroll() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tickScroll() {
        guard running else { return }
        if tools.prompterMode == .voiceActivated, Date().timeIntervalSince(lastSpoke) > 0.6 { return }
        carry += tools.prompterSpeed * 0.05
        while carry >= 1 { carry -= 1; advance(1) }
    }

    private func advance(_ n: Int) {
        position = min(words.count, position + n)
        if position >= words.count {
            pause()
            // Close a moment after the last word
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, !self.running, self.position >= self.words.count else { return }
                self.close()
            }
        }
    }

    // MARK: Controller and keys

    func jumpSentence(_ d: Int) {
        let i = max(0, min(sentences.count - 1, currentSentence + d))
        guard sentences.indices.contains(i) else { return }
        position = sentences[i].range.lowerBound
    }

    func changeSpeed(_ d: Double) {
        AppSettings.shared.data.tools.prompterSpeed = max(0.5, min(8, tools.prompterSpeed + d))
        objectWillChange.send()
    }

    func restart() { position = 0 }

    /// Controller buttons while the teleprompter is up
    func handle(_ button: PadButton) -> Bool {
        switch button {
        case .cross: toggleRunning()
        case .left: jumpSentence(-1)
        case .right: jumpSentence(1)
        case .up: if tools.prompterMode == .wordTracking { jumpSentence(-1) } else { changeSpeed(0.5) }
        case .down: if tools.prompterMode == .wordTracking { jumpSentence(1) } else { changeSpeed(-0.5) }
        case .triangle: restart()
        case .circle: close()
        default: return false
        }
        return true
    }

    // MARK: Listening

    private func startListening(recognize: Bool) {
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            DispatchQueue.main.async {
                guard granted else { self.message = "Allow the Microphone for Console Mode in System Settings"; self.pause(); return }
                guard recognize else { self.beginAudio(recognize: false); return }
                SFSpeechRecognizer.requestAuthorization { status in
                    DispatchQueue.main.async {
                        guard status == .authorized else {
                            self.message = "Allow Speech Recognition for Console Mode in System Settings"
                            self.pause(); return
                        }
                        self.beginAudio(recognize: true)
                    }
                }
            }
        }
    }

    private func beginAudio(recognize: Bool) {
        guard running, engine == nil else { return }
        let e = AVAudioEngine()
        let input = e.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else { message = "No microphone found"; pause(); return }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            guard let self else { return }
            self.request?.append(buffer)
            if let ch = buffer.floatChannelData?[0] {
                let n = Int(buffer.frameLength)
                var sum: Float = 0
                for i in 0..<n { sum += ch[i] * ch[i] }
                let rms = sqrt(sum / Float(max(n, 1)))
                let lvl = min(1, rms * 12)
                DispatchQueue.main.async {
                    self.level = self.level * 0.6 + lvl * 0.4
                    if lvl > 0.12 { self.lastSpoke = Date() }
                }
            }
        }
        do { e.prepare(); try e.start() } catch { input.removeTap(onBus: 0); message = "Couldn't start the microphone"; pause(); return }
        engine = e
        if recognize { beginRecognition() }
    }

    private func beginRecognition() {
        guard running, let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else {
            message = "Turn on Dictation in System Settings → Keyboard for word tracking"
            return
        }
        task?.cancel()
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.taskHint = .dictation
        if recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        request = req
        var matchedInTask = 0
        taskID += 1
        let myID = taskID
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            DispatchQueue.main.async {
                // A replaced task reports a cancel error; ignore anything from old tasks
                guard let self, self.running, myID == self.taskID else { return }
                if let result {
                    let heard = result.bestTranscription.segments.map { Self.norm($0.substring) }.filter { !$0.isEmpty }
                    if heard.count > matchedInTask {
                        self.follow(Array(heard.suffix(min(6, heard.count))))
                        matchedInTask = heard.count
                    }
                    if result.isFinal { self.scheduleRestart() }
                } else if error != nil {
                    self.scheduleRestart()
                }
            }
        }
        // Recognition sessions are limited to about a minute; start a fresh one before then
        let w = DispatchWorkItem { [weak self] in self?.beginRecognition() }
        restartWork?.cancel()
        restartWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 50, execute: w)
    }

    private func scheduleRestart() {
        restartWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.beginRecognition() }
        restartWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: w)
    }

    /// Moves the highlight to just after the latest words heard, looking a little ahead in the script
    private func follow(_ heard: [String]) {
        guard let last = heard.last, position < normalized.count else { return }
        let end = min(normalized.count, position + 25)
        var best: (Int, Int)?   // (index, matched words)
        for i in position..<end where normalized[i] == last || (last.count > 3 && normalized[i].hasPrefix(last)) {
            // Count how many of the words before also line up
            var score = 1
            var k = heard.count - 2, j = i - 1
            while k >= 0, j >= 0, j >= position - 6 {
                if normalized[j] == heard[k] { score += 1; k -= 1 }
                j -= 1
                if i - j > 10 { break }
            }
            // Prefer close matches; far jumps need more agreement
            let needed = i - position > 6 ? 2 : 1
            if score >= needed, best == nil || score > best!.1 { best = (i, score) }
        }
        if let (i, _) = best { advance(i + 1 - position) }
    }

    private func stopListening() {
        restartWork?.cancel()
        task?.cancel()
        task = nil
        request?.endAudio()
        request = nil
        if let e = engine {
            e.stop()
            e.inputNode.removeTap(onBus: 0)
        }
        engine = nil
        level = 0
    }
}

struct PrompterView: View {
    @ObservedObject var prompter: Teleprompter
    @ObservedObject var settings = AppSettings.shared

    var body: some View {
        let t = settings.data.tools
        VStack(spacing: 6) {
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(prompter.sentences) { s in
                            SentenceLine(words: prompter.words, range: s.range, size: t.prompterFontSize,
                                         progress: max(0, min(s.range.count, prompter.position - s.range.lowerBound)))
                                .equatable()
                                .id(s.id)
                        }
                        Spacer().frame(height: t.prompterHeight)
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 6)
                }
                .onChange(of: prompter.position) { _ in
                    withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo(prompter.currentSentence, anchor: UnitPoint(x: 0, y: 0.25)) }
                }
            }
            HStack(spacing: 10) {
                Image(systemName: prompter.running ? "pause.fill" : "play.fill")
                if t.prompterMode != .classic {
                    Capsule().fill(.white.opacity(0.2)).frame(width: 60, height: 4)
                        .overlay(alignment: .leading) { Capsule().fill(.green).frame(width: 60 * CGFloat(prompter.level), height: 4) }
                }
                if t.prompterMode != .wordTracking { Text(String(format: "%.1f w/s", t.prompterSpeed)) }
                Spacer()
                if let m = prompter.message { Text(m).foregroundStyle(.orange).lineLimit(1) }
                else { Text("✕ play/pause · ←→ lines · ○ close") }
            }
            .font(.caption2)
            .foregroundStyle(.white.opacity(0.65))
            .padding(.horizontal, 18)
            .padding(.bottom, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(UnevenCorners().fill(Color.black.opacity(0.92)))
    }

}

/// One line of the script. Equatable, so only the line being read redraws as you go
struct SentenceLine: View, Equatable {
    let words: [String]
    let range: Range<Int>
    let size: Double
    /// How many of its words have been said (0 = none yet, count = all)
    let progress: Int

    static func == (a: SentenceLine, b: SentenceLine) -> Bool {
        a.range == b.range && a.progress == b.progress && a.size == b.size && a.words.count == b.words.count
    }

    var body: some View {
        var out = Text("")
        for (n, i) in range.enumerated() {
            let color: Color = n < progress ? .white.opacity(0.35) : (n == progress ? .yellow : .white)
            out = out + Text(words[i] + " ").foregroundColor(color)
        }
        return out.font(.system(size: size, weight: .semibold, design: .rounded))
    }
}

/// Square top (meets the menu bar / notch), rounded bottom
struct UnevenCorners: Shape {
    func path(in r: CGRect) -> Path {
        let radius: CGFloat = 22
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - radius))
        p.addQuadCurve(to: CGPoint(x: r.maxX - radius, y: r.maxY), control: CGPoint(x: r.maxX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX + radius, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.minX, y: r.maxY - radius), control: CGPoint(x: r.minX, y: r.maxY))
        p.closeSubpath()
        return p
    }
}
