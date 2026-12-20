import AppKit
import GameController
import CoreHaptics
import IOKit

protocol ControllerDelegate: AnyObject {
    /// Any deliberate controller input (button, stick, touchpad)
    func controllerActivity()
    /// Held L3 + R3 while paused for a game: keep Console Mode on in this app
    func resumeFromGame()
    /// A controller click just finished (a text box may have focus now)
    func controllerClicked()
    func toggleKeyboard()
    var keyboardVisible: Bool { get }
    /// Something open wants the buttons (keyboard, panels, teleprompter, Dynamic Island); the sticks keep working unless keyboardVisible
    var buttonsCaptured: Bool { get }
    /// A list-style panel is open (Control Center, clipboard, window switcher): the left stick moves its highlight
    var stickNavigates: Bool { get }
    /// While the keyboard is open, buttons act like a PS5 keyboard. Return true if handled.
    func keyboardButton(_ button: PadButton, down: Bool) -> Bool
    func controllerChanged()
    func pointerMovedByController()
    /// D-pad "jump" actions: move to the next button/link. Return false to fall back to arrow keys.
    func navigate(_ dir: SnapNavigator.Direction) -> Bool
    func voiceTyping(_ start: Bool)
    func showMessage(_ text: String)
    func switchDisplay(forward: Bool)
    /// For the on-screen hints
    func buttonsChanged(quickMenu: Bool)
    /// Swipe typing: the touchpad position while the keyboard is open (nil when lifted). Return true if used.
    func keyboardTouch(_ point: CGPoint?) -> Bool
    func controllerConnected(name: String)
    /// Another controller was used, so it's now the one in control
    func controllerTookOver(name: String)
    /// Quick Menu wheel: right stick while L2 is held, and L2 let go
    func wheelAim(x: Float, y: Float)
    func quickMenuReleased()
    var wheelVisible: Bool { get }
    func openControlCenter(power: Bool)
    func runTool(_ kind: ActionKind)
    var overlayBlocksSticks: Bool { get }
}

/// Live controller state for the Test Controller page
final class LiveInput: ObservableObject {
    @Published var pressed: Set<PadButton> = []
    @Published var left = CGPoint.zero
    @Published var right = CGPoint.zero
    @Published var l2: Float = 0
    @Published var r2: Float = 0
    @Published var touches: [CGPoint] = []
}

/// Reads the DualSense directly and turns it into Mac input.
final class ControllerManager {
    weak var delegate: ControllerDelegate?
    private let settings = AppSettings.shared
    private let out = Output.shared

    private(set) var controller: GCController?
    let live = LiveInput()
    private var liveCounter = 0
    /// While a game is in front, Console Mode steps aside completely
    var paused = false {
        didSet {
            guard paused != oldValue else { return }
            if paused { releaseAll() }
            applyGestureStates()
            applyTriggers()
        }
    }
    private var scrollAccum: CGFloat = 0
    private var lastTick2 = Date.distantPast
    private var timer: Timer?
    private var lastTick = Date()
    private var hapticEngine: CHHapticEngine?

    // Button state
    private struct Press {
        var start: Date
        var binding: ButtonBinding
        var pressFired = false
        var holdFired = false
        var nextRepeat: Date?
        var handledByKeyboard = false
    }
    private var down: [PadButton: Press] = [:]
    private var quickMenuHeld: Bool { down[.l2].map { !$0.handledByKeyboard } ?? false }

    // Touchpad state
    private var touchLast: CGPoint?
    private var touchStart = Date()
    private var touchTravel: CGFloat = 0
    private var touchClicked = false

    private let holdTime: TimeInterval = 0.5

    var name: String { controller?.vendorName ?? "No controller" }
    /// Apple's reading often comes back empty or 0% for a DualSense on the Mac, so fall back to the
    /// percentage macOS itself shows in the Bluetooth menu
    var batteryLevel: Float? {
        guard controller != nil else { return nil }
        if let b = controller?.battery, b.batteryState != .unknown, b.batteryLevel > 0.01 { return b.batteryLevel }
        HIDBattery.refreshIfNeeded()
        return HIDBattery.percent.map { Float($0) / 100 } ?? controller?.battery.flatMap { $0.batteryLevel > 0.01 ? $0.batteryLevel : nil }
    }
    var charging: Bool { controller?.battery?.batteryState == .charging || HIDBattery.charging }

    func start() {
        GCController.shouldMonitorBackgroundEvents = true
        NotificationCenter.default.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) {
            [weak self] note in
            if let c = note.object as? GCController { self?.attach(c) }
        }
        NotificationCenter.default.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) {
            [weak self] note in
            guard let self, let c = note.object as? GCController, c === self.controller else { return }
            self.releaseAll()
            self.controller = nil
            self.hapticEngine = nil
            self.attach(GCController.controllers().first { $0.extendedGamepad != nil })
        }
        attach(GCController.controllers().first { $0.extendedGamepad != nil })
        let t = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func attach(_ c: GCController?) {
        guard let c, c.extendedGamepad != nil else { delegate?.controllerChanged(); return }
        let isNew = controller !== c
        controller = c
        settings.autoSelect(for: style)
        applyGestureStates()
        applyLight()
        applyTriggers()
        for other in GCController.controllers() { other.playerIndex = other === c ? .index1 : .index2 }
        if let motion = c.motion, motion.sensorsRequireManualActivation { motion.sensorsActive = settings.data.gyroMode != .off }
        if let engine = c.haptics?.createEngine(withLocality: .default) {
            engine.isAutoShutdownEnabled = true
            hapticEngine = engine
        }
        delegate?.controllerChanged()
        if isNew {
            rumble(0.7)
            delegate?.controllerConnected(name: c.vendorName ?? "Controller")
        }
    }

    /// PS / Create (Xbox / View): let macOS handle them when set to "Apple Default" or while a game
    /// is in front; otherwise keep macOS from also reacting to them.
    func applyGestureStates() {
        guard let pad = controller?.extendedGamepad else { return }
        func state(_ b: PadButton) -> GCControllerElement.SystemGestureState {
            if paused { return .enabled }
            let binding = settings.binding(for: b, quickMenu: false)
            return binding.press.kind == .appleDefault ? .enabled : .disabled
        }
        pad.buttonHome?.preferredSystemGestureState = state(.ps)
        pad.buttonOptions?.preferredSystemGestureState = state(.create)
    }

    /// DualSense adaptive triggers: R2 clicks like a button, L2 pushes back gently while the Quick Menu is held.
    /// Off while a game is in front (games set their own).
    func applyTriggers() {
        guard let ds = controller?.extendedGamepad as? GCDualSenseGamepad else { return }
        if settings.data.adaptiveTriggers, settings.data.enabled, !paused {
            ds.rightTrigger.setModeWeaponWithStartPosition(0.3, endPosition: 0.5, resistiveStrength: 0.55)
            ds.leftTrigger.setModeFeedbackWithStartPosition(0.2, resistiveStrength: 0.3)
        } else {
            ds.rightTrigger.setModeOff()
            ds.leftTrigger.setModeOff()
        }
    }

    /// Turns the motion sensors on or off to match the gyro setting
    func applyGyro() {
        guard let motion = controller?.motion, motion.sensorsRequireManualActivation else { return }
        motion.sensorsActive = settings.data.gyroMode != .off
    }

    /// PlayStation or Xbox, from the kind of controller connected
    var style: ControllerStyle {
        guard let pad = controller?.extendedGamepad else { return settings.activeProfile.style }
        if pad is GCDualSenseGamepad || pad is GCDualShockGamepad { return .playstation }
        if pad is GCXboxGamepad { return .xbox }
        return settings.activeProfile.style
    }

    private var lightTimer: Timer?
    private var partyHue: Double = 0
    private var lastLight: (Float, Float, Float)?

    /// Light bar: a solid color, a slow rainbow (Party), or the charge level (Battery)
    func applyLight() {
        lightTimer?.invalidate()
        lightTimer = nil
        lastLight = nil
        guard controller?.light != nil else { return }
        switch settings.data.lightMode {
        case .solid:
            let d = settings.data
            setLight(Float(d.lightRed), Float(d.lightGreen), Float(d.lightBlue))
        case .party:
            let t = Timer(timeInterval: 1.0 / 15.0, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.partyHue = (self.partyHue + 0.012).truncatingRemainder(dividingBy: 1)
                let c = NSColor(hue: self.partyHue, saturation: 1, brightness: 1, alpha: 1)
                self.setLight(Float(c.redComponent), Float(c.greenComponent), Float(c.blueComponent))
            }
            RunLoop.main.add(t, forMode: .common)
            lightTimer = t
        case .battery:
            showBattery()
            let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.showBattery() }
            RunLoop.main.add(t, forMode: .common)
            lightTimer = t
        }
    }

    /// Green when full, yellow in the middle, red when low; pulses while charging
    private func showBattery() {
        guard let level = batteryLevel else { setLight(1, 1, 1); return }
        let hue = Double(max(0, min(1, level))) * 0.33   // 0 = red … 0.33 = green
        var brightness = 1.0
        if charging {
            let phase = Date().timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2) / 2
            brightness = 0.35 + 0.65 * (0.5 + 0.5 * sin(phase * 2 * .pi))
        }
        let c = NSColor(hue: hue, saturation: 1, brightness: brightness, alpha: 1)
        setLight(Float(c.redComponent), Float(c.greenComponent), Float(c.blueComponent))
    }

    private func setLight(_ r: Float, _ g: Float, _ b: Float) {
        if let l = lastLight, abs(l.0 - r) + abs(l.1 - g) + abs(l.2 - b) < 0.01 { return }
        lastLight = (r, g, b)
        controller?.light?.color = GCColor(red: r, green: g, blue: b)
    }

    func rumble(_ intensity: Float = 0.6) {
        guard settings.data.rumble, let engine = hapticEngine else { return }
        let event = CHHapticEvent(eventType: .hapticTransient, parameters: [
            CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity),
            CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.6),
        ], relativeTime: 0)
        guard let pattern = try? CHHapticPattern(events: [event], parameters: []) else { return }
        // Start asynchronously so waking the haptics never stalls the pointer
        engine.start { [weak engine] error in
            guard error == nil, let engine else { return }
            try? engine.makePlayer(with: pattern).start(atTime: CHHapticTimeImmediate)
        }
    }

    // MARK: Main loop

    private var resumeChordStart: Date?

    private func tick() {
        let now = Date()
        let dt = min(now.timeIntervalSince(lastTick), 0.05)
        lastTick = now
        if let pad = controller?.extendedGamepad { publishLive(pad) }
        if paused, let pad = controller?.extendedGamepad {
            if pad.leftThumbstickButton?.isPressed == true && pad.rightThumbstickButton?.isPressed == true {
                if resumeChordStart == nil { resumeChordStart = now }
                if let t = resumeChordStart, now.timeIntervalSince(t) > 1 {
                    resumeChordStart = nil
                    DispatchQueue.main.async { self.delegate?.resumeFromGame() }
                }
            } else { resumeChordStart = nil }
        }
        guard settings.data.enabled, !paused, let pad = controller?.extendedGamepad else {
            if !down.isEmpty { releaseAll() }
            touchLast = nil
            return
        }

        readButtons(pad, now: now)
        moveWithSticks(pad, dt: dt)
        readGyro(dt: dt, now: now)
        readTouchpad(pad, now: now)
        liveCounter2 += 1
        if liveCounter2 % 6 == 0 { checkOtherControllers() }
    }

    private var liveCounter2 = 0

    /// Whoever picks up another connected controller and presses something takes over
    private func checkOtherControllers() {
        guard down.isEmpty else { return }
        for c in GCController.controllers() where c !== controller {
            guard let p = c.extendedGamepad else { continue }
            let pressed = [p.buttonA, p.buttonB, p.buttonX, p.buttonY, p.leftShoulder, p.rightShoulder, p.buttonMenu]
                .contains { $0.isPressed }
            let moved = hypot(p.leftThumbstick.xAxis.value, p.leftThumbstick.yAxis.value) > 0.6
            guard pressed || moved else { continue }
            releaseAll()
            attach(c)
            // Don't treat the button that took over as a press
            for b in PadButton.allCases where isDown(b, p) {
                down[b] = Press(start: Date(), binding: ButtonBinding(press: .none), handledByKeyboard: true)
            }
            delegate?.controllerTookOver(name: c.vendorName ?? "Controller")
            return
        }
    }

    // MARK: Gyro

    private var lastStickUse = Date.distantPast
    private var lastStickHeld = Date.distantPast
    private var stickHeld = false
    private var gyroRemainder = CGPoint.zero

    /// Tilt the controller for fine aiming, like gyro aiming on a PS5
    private var gyroBias = (x: 0.0, y: 0.0)
    private var gyroSmooth = (x: 0.0, y: 0.0)
    private var gyroAiming = false

    private func readGyro(dt: TimeInterval, now: Date) {
        let d = settings.data
        guard d.gyroMode != .off, let motion = controller?.motion, motion.hasRotationRate else { return }
        let r = motion.rotationRate
        // The sensor reports a little rotation even when the controller is perfectly still, and it
        // wanders. Learn that offset whenever the controller is roughly still and take it away.
        let rawX = r.x - gyroBias.x, rawY = r.y - gyroBias.y
        if abs(rawX) < 0.08, abs(rawY) < 0.08 {
            gyroBias.x += rawX * 0.02
            gyroBias.y += rawY * 0.02
        }
        // Smooth out sensor noise
        gyroSmooth.x = gyroSmooth.x * 0.5 + rawX * 0.5
        gyroSmooth.y = gyroSmooth.y * 0.5 + rawY * 0.5
        guard delegate?.overlayBlocksSticks != true else { return }
        // The stick and the gyro take turns: no gyro while the stick is pushed, or just after it's let go
        // (the controller jolts as your thumb comes off)
        if stickHeld || now.timeIntervalSince(lastStickHeld) < 0.2 { gyroAiming = false; return }
        if d.gyroMode == .afterStick, now.timeIntervalSince(lastStickUse) > 1.2 { gyroAiming = false; return }
        // A real, deliberate tilt starts aiming; small hand movement doesn't
        let mag = hypot(gyroSmooth.x, gyroSmooth.y)
        if !gyroAiming, mag < 0.12 { return }
        if gyroAiming, mag < 0.05 { gyroAiming = false; return }
        gyroAiming = true
        let k = 450 + d.gyroSpeed * 2200
        let dx = CGFloat(-gyroSmooth.y * k * dt) * (d.gyroInvertX ? -1 : 1)
        let dy = CGFloat(-gyroSmooth.x * k * dt) * (d.gyroInvertY ? -1 : 1)
        out.movePointer(dx: dx, dy: dy)
        if abs(dx) + abs(dy) > 0.5 { delegate?.pointerMovedByController() }
    }

    private func publishLive(_ pad: GCExtendedGamepad) {
        liveCounter += 1
        guard liveCounter % 3 == 0 else { return }
        var pressed = Set<PadButton>()
        for b in PadButton.allCases where isDown(b, pad) { pressed.insert(b) }
        if live.pressed != pressed { live.pressed = pressed }
        let l = CGPoint(x: CGFloat(pad.leftThumbstick.xAxis.value), y: CGFloat(pad.leftThumbstick.yAxis.value))
        let r = CGPoint(x: CGFloat(pad.rightThumbstick.xAxis.value), y: CGFloat(pad.rightThumbstick.yAxis.value))
        if live.left != l { live.left = l }
        if live.right != r { live.right = r }
        if live.l2 != pad.leftTrigger.value { live.l2 = pad.leftTrigger.value }
        if live.r2 != pad.rightTrigger.value { live.r2 = pad.rightTrigger.value }
        if let (a, b) = touchpadPads(pad) {
            var points: [CGPoint] = []
            for t in [a, b] {
                let x = CGFloat(t.xAxis.value), y = CGFloat(t.yAxis.value)
                if x != 0 || y != 0 { points.append(CGPoint(x: x, y: y)) }
            }
            if live.touches != points { live.touches = points }
        }
    }

    private func isDown(_ b: PadButton, _ pad: GCExtendedGamepad) -> Bool {
        switch b {
        case .cross: return pad.buttonA.isPressed
        case .circle: return pad.buttonB.isPressed
        case .square: return pad.buttonX.isPressed
        case .triangle: return pad.buttonY.isPressed
        case .l1: return pad.leftShoulder.isPressed
        case .r1: return pad.rightShoulder.isPressed
        // Separate press/release thresholds so a half-pulled trigger can't flicker
        case .l2: return pad.leftTrigger.value > (down[.l2] == nil ? 0.45 : 0.25)
        case .r2: return pad.rightTrigger.value > (down[.r2] == nil ? 0.45 : 0.25)
        case .up: return pad.dpad.up.isPressed
        case .down: return pad.dpad.down.isPressed
        case .left: return pad.dpad.left.isPressed
        case .right: return pad.dpad.right.isPressed
        case .options: return pad.buttonMenu.isPressed
        case .create: return pad.buttonOptions?.isPressed ?? false
        case .ps: return pad.buttonHome?.isPressed ?? false
        case .l3: return pad.leftThumbstickButton?.isPressed ?? false
        case .r3: return pad.rightThumbstickButton?.isPressed ?? false
        case .touchpad:
            if let ds = pad as? GCDualSenseGamepad { return ds.touchpadButton.isPressed }
            if let ds4 = pad as? GCDualShockGamepad { return ds4.touchpadButton.isPressed }
            return false
        }
    }

    private func readButtons(_ pad: GCExtendedGamepad, now: Date) {
        for b in PadButton.allCases {
            let pressed = isDown(b, pad)
            if pressed, down[b] == nil {
                buttonDown(b, now: now)
            } else if pressed, var p = down[b] {
                buttonHeld(b, &p, now: now)
                down[b] = p
            } else if !pressed, let p = down[b] {
                down[b] = nil
                buttonUp(b, p)
            }
        }
    }

    private func bindingFor(_ b: PadButton) -> ButtonBinding {
        if b == .touchpad, isTwoFingerTouch() { return ButtonBinding(press: Action(kind: .rightClick)) }
        if quickMenuHeld, b != .l2 {
            let q = settings.binding(for: b, quickMenu: true)
            if q.press.kind != .none || q.hold.kind != .none { return q }
        }
        return settings.binding(for: b, quickMenu: false)
    }

    private func buttonDown(_ b: PadButton, now: Date) {
        if b == .touchpad { touchClicked = true }
        delegate?.controllerActivity()
        defer { delegate?.buttonsChanged(quickMenu: quickMenuHeld) }
        var p = Press(start: now, binding: b == .l2 ? ButtonBinding(press: .none) : bindingFor(b))
        if delegate?.buttonsCaptured == true, delegate?.keyboardButton(b, down: true) == true {
            p.handledByKeyboard = true
            down[b] = p
            return
        }
        if p.binding.hold.kind == .none {
            perform(p.binding.press, phase: .down)
            p.pressFired = true
            if p.binding.press.kind.repeats { p.nextRepeat = now.addingTimeInterval(0.4) }
        }
        down[b] = p
    }

    private func buttonHeld(_ b: PadButton, _ p: inout Press, now: Date) {
        if p.handledByKeyboard {
            // Holding a D-pad direction keeps moving through the keyboard
            guard [.up, .down, .left, .right].contains(b) else { return }
            if p.nextRepeat == nil { p.nextRepeat = p.start.addingTimeInterval(0.35) }
            if let next = p.nextRepeat, now >= next {
                _ = delegate?.keyboardButton(b, down: true)
                p.nextRepeat = now.addingTimeInterval(0.08)
            }
            return
        }
        if !p.pressFired, !p.holdFired, p.binding.hold.kind != .none, now.timeIntervalSince(p.start) >= holdTime {
            p.holdFired = true
            rumble(0.8)
            if p.binding.hold.kind == .voiceTyping { delegate?.voiceTyping(true) }
            else { perform(p.binding.hold, phase: .tap) }
        }
        if p.pressFired, let next = p.nextRepeat, now >= next {
            perform(p.binding.press, phase: .tap)
            p.nextRepeat = now.addingTimeInterval(0.07)
        }
    }

    private func buttonUp(_ b: PadButton, _ p: Press) {
        if b == .l2 {
            if !p.handledByKeyboard { delegate?.quickMenuReleased() }
            delegate?.buttonsChanged(quickMenu: false)
        }
        // Voice typing runs for as long as the button is held
        if p.holdFired, p.binding.hold.kind == .voiceTyping { delegate?.voiceTyping(false) }
        if p.handledByKeyboard {
            _ = delegate?.keyboardButton(b, down: false)
            return
        }
        if p.pressFired {
            perform(p.binding.press, phase: .up)
        } else if !p.holdFired {
            perform(p.binding.press, phase: .tap)
        }
    }

    private func releaseAll() {
        for (_, p) in down where p.holdFired && p.binding.hold.kind == .voiceTyping { delegate?.voiceTyping(false) }
        for (_, p) in down where p.pressFired && !p.handledByKeyboard { perform(p.binding.press, phase: .up) }
        down.removeAll()
        touchLast = nil
    }

    // MARK: Performing actions

    enum Phase { case down, up, tap }

    func perform(_ action: Action, phase: Phase) {
        let isStart = phase == .down || phase == .tap
        switch action.kind {
        case .none, .appleDefault:
            return
        case .voiceTyping:
            // As a press action: tap to start, tap again to stop
            if phase == .down || phase == .tap { delegate?.voiceTyping(true) }
        case .jumpUp, .jumpDown, .jumpLeft, .jumpRight:
            guard isStart else { return }
            let dir: SnapNavigator.Direction = action.kind == .jumpUp ? .up : action.kind == .jumpDown ? .down
                : action.kind == .jumpLeft ? .left : .right
            if delegate?.navigate(dir) != true {
                // Nothing to jump to (or typing in a text box): behave like the arrow keys
                let arrow: ActionKind = dir == .up ? .arrowUp : dir == .down ? .arrowDown : dir == .left ? .arrowLeft : .arrowRight
                if let s = arrow.shortcut { out.tap(s) }
            }
        case .leftClick:
            if phase == .down || phase == .tap { out.leftButton(down: true); rumble(0.4) }
            if phase == .up || phase == .tap { out.leftButton(down: false); delegate?.controllerClicked() }
        case .rightClick:
            if isStart { out.rightClick(); rumble(0.4) }
        case .middleClick:
            if isStart { out.middleClick() }
        case .keyboard:
            if isStart { delegate?.toggleKeyboard() }
        case .launchpad:
            if isStart {
                if NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.apps.launcher") != nil {
                    out.openApp(bundleID: "com.apple.apps.launcher")
                } else {
                    out.openApp(bundleID: "com.apple.launchpad.launcher")
                }
            }
        case .finder:
            if isStart { out.openApp(bundleID: "com.apple.finder") }
        case .snapLeft, .snapRight, .snapFill, .snapCenter, .snapTopLeft, .snapTopRight, .snapBottomLeft, .snapBottomRight:
            guard isStart else { return }
            let spot: WindowSnapper.Spot
            switch action.kind {
            case .snapLeft: spot = .left
            case .snapRight: spot = .right
            case .snapFill: spot = .fill
            case .snapCenter: spot = .center
            case .snapTopLeft: spot = .topLeft
            case .snapTopRight: spot = .topRight
            case .snapBottomLeft: spot = .bottomLeft
            default: spot = .bottomRight
            }
            if WindowSnapper.snap(spot) { rumble(0.3) }
        case .windowNextDisplay:
            if isStart, WindowSnapper.moveToNextDisplay() != nil { rumble(0.3) }
        case .controlCenter:
            if isStart { delegate?.openControlCenter(power: false) }
        case .clipboardHistory, .pastePlainText, .windowSwitcher, .micMute, .teleprompter, .dynamicIsland, .clothesline, .nextWallpaper, .studio:
            if isStart { delegate?.runTool(action.kind) }
        case .powerMenu:
            if isStart { delegate?.openControlCenter(power: true) }
        case .sleepMac:
            if isStart { SystemControls.sleep() }
        case .displaySleep:
            if isStart { SystemControls.displaySleep() }
        case .runShortcut:
            if isStart, let name = action.name { SystemControls.runShortcut(name); rumble(0.3) }
        case .nextDisplay, .previousDisplay:
            if isStart { delegate?.switchDisplay(forward: action.kind == .nextDisplay) }
        case .siri:
            // Opening Siri starts listening, just like holding the Siri key
            if isStart { out.openSiri { [weak self] msg in self?.delegate?.showMessage(msg) } }
        case .lastApp:
            if isStart {
                out.key(KeyShortcut(keyCode: 55, command: true), down: true)
                out.tap(KeyShortcut(keyCode: 48, command: true))
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [out] in
                    out.key(KeyShortcut(keyCode: 55), down: false)
                }
            }
        case .appSwitcher:
            // Hold the button to keep the app switcher open; let go to pick
            if phase == .down || phase == .tap {
                out.key(KeyShortcut(keyCode: 55, command: true), down: true)
                out.tap(KeyShortcut(keyCode: 48, command: true))
            }
            if phase == .up || phase == .tap { out.key(KeyShortcut(keyCode: 55), down: false) }
        case .playPause: if isStart { out.media(.play) }
        case .nextTrack: if isStart { out.media(.next) }
        case .previousTrack: if isStart { out.media(.previous) }
        case .volumeUp: if isStart { out.media(.volumeUp) }
        case .volumeDown: if isStart { out.media(.volumeDown) }
        case .mute: if isStart { out.media(.mute) }
        case .brightnessUp: if isStart { out.media(.brightnessUp) }
        case .brightnessDown: if isStart { out.media(.brightnessDown) }
        default:
            guard let s = action.kind == .shortcut ? action.custom : action.kind.shortcut else { return }
            switch phase {
            case .down: out.key(s, down: true)
            case .up: out.key(s, down: false)
            case .tap: out.tap(s)
            }
        }
    }

    // MARK: Sticks

    private func shaped(_ x: Float, _ y: Float, deadzone: Float, exponent: Double) -> (CGFloat, CGFloat)? {
        let m = hypot(x, y)
        guard m > deadzone else { return nil }
        let norm = min(1, (m - deadzone) / (1 - deadzone))
        let curved = CGFloat(pow(Double(norm), exponent))
        return (CGFloat(x / m) * curved, CGFloat(y / m) * curved)
    }

    private func moveWithSticks(_ pad: GCExtendedGamepad, dt: TimeInterval) {
        let d = settings.data
        // Control Center, clipboard and window switcher: the left stick moves the highlight.
        // (With the keyboard open the stick moves the pointer, and the D-pad moves between keys.)
        let stickMag = hypot(pad.leftThumbstick.xAxis.value, pad.leftThumbstick.yAxis.value)
        stickHeld = stickMag > 0.12
        if stickHeld { lastStickUse = Date(); lastStickHeld = Date() }
        if delegate?.stickNavigates == true {
            let x = pad.leftThumbstick.xAxis.value, y = pad.leftThumbstick.yAxis.value
            var dir: PadButton?
            if hypot(x, y) > 0.55 {
                dir = abs(x) > abs(y) ? (x > 0 ? .right : .left) : (y > 0 ? .up : .down)
            } else if hypot(x, y) > 0.35, let held = stickKeyDir {
                dir = held   // a little hysteresis so it doesn't stutter near the edge
            }
            let now = Date()
            if let dir {
                delegate?.controllerActivity()
                if dir != stickKeyDir {
                    stickKeyDir = dir
                    stickKeyNext = now.addingTimeInterval(0.35)
                    _ = delegate?.keyboardButton(dir, down: true)
                } else if now >= stickKeyNext {
                    stickKeyNext = now.addingTimeInterval(0.11)
                    _ = delegate?.keyboardButton(dir, down: true)
                }
            } else {
                stickKeyDir = nil
            }
        } else {
            stickKeyDir = nil
        }
        // Left stick: pointer
        // While the Quick Menu wheel is up, the left stick points at it instead of moving the pointer
        let wheelUp = quickMenuHeld && delegate?.wheelVisible == true
        if delegate?.stickNavigates != true, !wheelUp, let (vx, vy) = shaped(pad.leftThumbstick.xAxis.value, pad.leftThumbstick.yAxis.value,
                                 deadzone: 0.12, exponent: 1 + d.stickAcceleration * 2) {
            delegate?.controllerActivity()
            let speed = CGFloat(250 + d.stickSpeed * 2250) * CGFloat(dt)
            out.movePointer(dx: vx * speed, dy: -vy * speed)
            delegate?.pointerMovedByController()
        }
        // Quick Menu held: either stick points at the wheel (whichever is pushed further)
        if quickMenuHeld, delegate?.keyboardVisible != true {
            let l = (pad.leftThumbstick.xAxis.value, pad.leftThumbstick.yAxis.value)
            let r = (pad.rightThumbstick.xAxis.value, pad.rightThumbstick.yAxis.value)
            let use = hypot(r.0, r.1) >= hypot(l.0, l.1) ? r : l
            delegate?.wheelAim(x: use.0, y: use.1)
            return
        }
        if delegate?.overlayBlocksSticks == true { return }
        // Right stick: scroll
        if let (vx, vy) = shaped(pad.rightThumbstick.xAxis.value, pad.rightThumbstick.yAxis.value,
                                 deadzone: 0.15, exponent: 1.6) {
            delegate?.controllerActivity()
            let speed = CGFloat(150 + d.scrollSpeed * 2350) * CGFloat(dt)
            let sign: CGFloat = d.invertScroll ? -1 : 1
            out.scroll(dx: -vx * speed * sign, dy: vy * speed * sign)
            if d.scrollTicks {
                scrollAccum += hypot(vx, vy) * speed
                if scrollAccum > 160, Date().timeIntervalSince(lastTick2) > 0.07 {
                    scrollAccum = 0
                    lastTick2 = Date()
                    rumble(0.18)
                }
            }
        }
    }

    private var stickKeyDir: PadButton?
    private var stickKeyNext = Date.distantPast

    var sticksDeflected: Bool {
        guard let pad = controller?.extendedGamepad else { return false }
        return hypot(pad.leftThumbstick.xAxis.value, pad.leftThumbstick.yAxis.value) > 0.2
            || hypot(pad.rightThumbstick.xAxis.value, pad.rightThumbstick.yAxis.value) > 0.2
    }

    // MARK: Touchpad (DualSense / DualShock)

    private func touchpadPads(_ pad: GCExtendedGamepad) -> (GCControllerDirectionPad, GCControllerDirectionPad)? {
        if let ds = pad as? GCDualSenseGamepad { return (ds.touchpadPrimary, ds.touchpadSecondary) }
        if let ds4 = pad as? GCDualShockGamepad { return (ds4.touchpadPrimary, ds4.touchpadSecondary) }
        return nil
    }

    private func isTwoFingerTouch() -> Bool {
        guard let pad = controller?.extendedGamepad, let (_, second) = touchpadPads(pad) else { return false }
        return second.xAxis.value != 0 || second.yAxis.value != 0
    }

    // Two-finger gestures
    private var twoStart: Date?
    private var twoOrigin = CGPoint.zero
    private var twoLast = CGPoint.zero
    private var ignoreUntilLift = false

    /// Two fingers: scroll, or flick left/right for desktops and up/down for Mission Control / App Windows
    private func readTwoFingers(_ a: CGPoint, _ b: CGPoint?, now: Date) -> Bool {
        guard settings.data.touchpadGestures, delegate?.keyboardVisible != true else { return false }
        if let b {
            let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
            if twoStart == nil {
                twoStart = now; twoOrigin = mid; twoLast = mid
                delegate?.controllerActivity()
            } else if now.timeIntervalSince(twoStart!) > 0.12 {
                let speed = CGFloat(800 + settings.data.scrollSpeed * 1600)
                let sign: CGFloat = settings.data.invertScroll ? -1 : 1
                out.scroll(dx: (mid.x - twoLast.x) * speed * sign, dy: -(mid.y - twoLast.y) * speed * sign)
                delegate?.controllerActivity()
            }
            twoLast = mid
            ignoreUntilLift = true
            return true
        }
        guard let start = twoStart else { return false }
        twoStart = nil
        let dx = twoLast.x - twoOrigin.x, dy = twoLast.y - twoOrigin.y
        if now.timeIntervalSince(start) < 0.4 {
            if abs(dx) > 0.6, abs(dx) > abs(dy) * 1.5 {
                perform(Action(kind: dx < 0 ? .nextDesktop : .previousDesktop), phase: .tap)   // like a trackpad
            } else if abs(dy) > 0.5, abs(dy) > abs(dx) * 1.5 {
                perform(Action(kind: dy > 0 ? .missionControl : .appWindows), phase: .tap)
            }
        }
        return true
    }

    private func readTouchpad(_ pad: GCExtendedGamepad, now: Date) {
        guard let (primary, secondary) = touchpadPads(pad) else { return }
        let x = CGFloat(primary.xAxis.value), y = CGFloat(primary.yAxis.value)
        let touching = x != 0 || y != 0
        let sx = CGFloat(secondary.xAxis.value), sy = CGFloat(secondary.yAxis.value)
        let second = (sx != 0 || sy != 0) ? CGPoint(x: sx, y: sy) : nil
        if touching || second != nil {
            if readTwoFingers(CGPoint(x: x, y: y), second, now: now), second != nil { touchLast = nil; return }
        } else {
            _ = readTwoFingers(.zero, nil, now: now)
        }
        // After a two-finger gesture, wait for every finger to lift before the touchpad moves the pointer again
        if ignoreUntilLift {
            if !touching && second == nil { ignoreUntilLift = false; touchLast = nil; touchClicked = false }
            return
        }
        // Keyboard open: the touchpad becomes the keyboard (tap a key, or swipe across letters)
        if delegate?.keyboardVisible == true, settings.data.swipeTyping {
            if touching {
                if delegate?.keyboardTouch(CGPoint(x: x, y: y)) == true { touchLast = CGPoint(x: x, y: y); touchClicked = true; return }
            } else if touchLast != nil, touchClicked {
                _ = delegate?.keyboardTouch(nil)
                touchLast = nil
                touchClicked = false
                return
            }
        }
        // Keyboard open without swipe typing: the touchpad must not bring the pointer back
        if touching, delegate?.stickNavigates == true { return }
        if touching {
            if let last = touchLast {
                let scale = CGFloat(500 + settings.data.touchpadSpeed * 1500)
                let dx = (x - last.x) * scale, dy = -(y - last.y) * scale
                if abs(dx) + abs(dy) > 0.01 {
                    touchTravel += hypot(x - last.x, y - last.y)
                    out.movePointer(dx: dx, dy: dy)
                    delegate?.controllerActivity()
                    delegate?.pointerMovedByController()
                }
            } else {
                touchStart = now
                touchTravel = 0
                delegate?.controllerActivity()
            }
            touchLast = CGPoint(x: x, y: y)
        } else if touchLast != nil {
            // Quick light tap = click
            if !touchClicked, now.timeIntervalSince(touchStart) < 0.18, touchTravel < 0.06, down[.touchpad] == nil {
                perform(Action(kind: .leftClick), phase: .tap)
            }
            touchClicked = false
            touchLast = nil
        }
    }
}


/// Reads a game controller's battery from the I/O Registry (what the Bluetooth menu shows)
enum HIDBattery {
    private(set) static var percent: Int?
    private(set) static var charging = false
    private static var lastRead = Date.distantPast
    private static var reading = false

    static func refreshIfNeeded() {
        guard !reading, Date().timeIntervalSince(lastRead) > 20 else { return }
        reading = true
        lastRead = Date()
        DispatchQueue.global(qos: .utility).async {
            let found = read()
            DispatchQueue.main.async { percent = found?.0; charging = found?.1 ?? false; reading = false }
        }
    }

    private static func read() -> (Int, Bool)? {
        let names = ["dualsense", "wireless controller", "dualshock", "xbox", "controller", "gamepad"]
        for cls in ["AppleDeviceManagementHIDEventService", "IOHIDDevice", "AppleUserHIDEventService"] {
            var iter: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(cls), &iter) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(iter) }
            var service = IOIteratorNext(iter)
            while service != 0 {
                defer { IOObjectRelease(service); service = IOIteratorNext(iter) }
                func prop(_ key: String) -> Any? {
                    IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
                }
                guard let pct = prop("BatteryPercent") as? Int else { continue }
                let product = (prop("Product") as? String ?? "").lowercased()
                guard names.contains(where: { product.contains($0) }) else { continue }
                return (max(0, min(100, pct)), false)   // charging comes from Apple's reading
            }
        }
        return nil
    }
}
