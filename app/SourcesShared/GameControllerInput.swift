#if canImport(GameController)
import Foundation
import GameController

/// Watches connected game controllers and turns their buttons, triggers, D-pad and left stick into
/// ControllerActionTable actions for one screen at a time.
///
/// A screen creates one with its context (browse or player), sets `onAction`, and
/// calls `start()` and `stop()` with its own lifetime. Several may be alive at once (SwiftUI often starts a
/// replacing player before it stops the one it replaces): the most recently started one that has not stopped gets
/// the presses, and when it stops the one started before it takes over again (ControllerInputOwners). The button
/// handlers belong to one shared hub, so no instance can clear another's. On Apple TV the focus engine keeps A, B,
/// the D-pad and the left stick (ControllerActionTable.systemOwns), so those never reach `onAction` there and
/// nothing is handled twice. Nothing is delivered while the device-local switch `vortx.input.controllerEnabled` is
/// off.
@MainActor
final class GameControllerInput {
    /// One call per table action, including the repeats of a held D-pad direction or trigger.
    var onAction: ((ControllerInputEvent) -> Void)?
    /// A controller connected, disconnected or became the current one: redraw any button hints.
    var onControllerChange: (() -> Void)?

    var context: ControllerContext {
        didSet {
            guard context != oldValue else { return }
            state.setContext(context)
            cancelRepeat()
        }
    }

    /// The look of the controller in use, or nil when no game controller is connected.
    private(set) var family: ControllerGlyphFamily?
    var isConnected: Bool { family != nil }
    var isEnabled: Bool { ControllerActionTable.isEnabled(defaults) }

    private var state: ControllerInputState
    private var menuSticks = ControllerMenuSticks<ObjectIdentifier>()
    private let defaults: UserDefaults
    private let origin = ContinuousClock.now
    private var isStarted = false
    private weak var current: GCController?
    private var repeatTask: Task<Void, Never>?

    init(context: ControllerContext, platform: ControllerPlatform = .current, defaults: UserDefaults = .standard) {
        self.context = context
        self.defaults = defaults
        state = ControllerInputState(platform: platform, context: context)
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        GameControllerHub.shared.start(self)
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false
        GameControllerHub.shared.stop(self)
        current = nil
        family = nil
        letGo()
    }

    /// The button as printed on the controller in use. A symbol the system reports for the element itself wins
    /// over the table, because it knows the exact model.
    func glyph(for button: ControllerButton) -> ControllerGlyph {
        let table = ControllerGlyphs.glyph(for: button, family: family ?? .generic)
        guard let pad = current?.extendedGamepad,
              let symbol = GameControllerHub.input(for: button, in: pad)?.sfSymbolsName else { return table }
        return ControllerGlyph(label: table.label, spoken: table.spoken, symbol: symbol)
    }

    // MARK: - From the shared hub

    /// Another screen took the controller, or the controller went: drop anything held so nothing keeps seeking or
    /// moving here.
    fileprivate func letGo() {
        state.setContext(context)
        cancelRepeat()
    }

    fileprivate func resumeBrowseInput() {
        guard context == .browse else { return }
        letGo()
        menuSticks.handoff(GCController.controllers().compactMap { controller in
            guard let stick = controller.extendedGamepad?.leftThumbstick else { return nil }
            return (ObjectIdentifier(controller), Double(stick.xAxis.value), Double(stick.yAxis.value))
        })
    }

    fileprivate func controllerChanged(to controller: GCController?) {
        if current !== controller { resumeBrowseInput() }
        current = controller
        family = controller.flatMap { ControllerGlyphFamily(appleProductCategory: $0.productCategory) }
        if controller == nil { letGo() }
        onControllerChange?()
    }

    // MARK: - Input

    fileprivate func receive(_ button: ControllerButton, pressed: Bool) {
        let now = elapsedMs()
        if !pressed { deliver(state.release(button, atMs: now)); return }
        guard isEnabled else { return }
        deliver(state.press(button, atMs: now))
    }

    fileprivate func receiveTrigger(_ button: ControllerButton, value: Double) {
        // A trigger let go while the switch is off still clears its hold.
        deliver(state.analog(button, value: isEnabled ? value : 0, atMs: elapsedMs()))
    }

    fileprivate func receiveStick(_ source: ObjectIdentifier, x: Double, y: Double) {
        guard context != .browse || menuSticks.admits(source, x: x, y: y) else { return }
        guard isEnabled else { deliver(state.stick(x: 0, y: 0, atMs: elapsedMs())); return }
        deliver(state.stick(x: x, y: y, atMs: elapsedMs()))
    }

    private func deliver(_ events: [ControllerInputEvent]) {
        if context == .browse && (!isStarted || !isEnabled) { letGo(); return }
        for event in events { onAction?(event) }
        scheduleRepeat()
    }

    private func scheduleRepeat() {
        repeatTask?.cancel()
        repeatTask = nil
        guard let due = state.nextRepeatMs else { return }
        let wait = max(due - elapsedMs(), 0)
        repeatTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(wait))
            guard !Task.isCancelled, let self else { return }
            self.deliver(self.state.tick(atMs: self.elapsedMs()))
        }
    }

    private func cancelRepeat() {
        repeatTask?.cancel()
        repeatTask = nil
    }

    private func elapsedMs() -> Int {
        let elapsed = origin.duration(to: .now).components
        return Int(elapsed.seconds) * 1000 + Int(elapsed.attoseconds / 1_000_000_000_000_000)
    }
}

/// The one owner of every connected controller's button handlers. GameController keeps a single handler per
/// element, so the hub binds each controller once while any GameControllerInput is started, forwards each press to
/// the instance ControllerInputOwners says is current, and unbinds only when the last instance stops.
@MainActor
private final class GameControllerHub {
    static let shared = GameControllerHub()

    private let owners = ControllerInputOwners<GameControllerInput>()
    private var observers: [NSObjectProtocol] = []
    private var bound: [ObjectIdentifier: GCController] = [:]
    private weak var current: GCController?

    func start(_ input: GameControllerInput) {
        owners.start(input)?.letGo()
        guard observers.isEmpty else {
            input.controllerChanged(to: current)
            return
        }
        let names: [Notification.Name] = [.GCControllerDidConnect, .GCControllerDidDisconnect, .GCControllerDidBecomeCurrent]
        for name in names {
            let observer = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshControllers() }
            }
            observers.append(observer)
        }
        refreshControllers()
    }

    /// The instance started before `input` gets the presses back. It let go of its holds when it lost them.
    func stop(_ input: GameControllerInput) {
        owners.stop(input)?.resumeBrowseInput()
        guard owners.isEmpty else { return }
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        bound.values.forEach(Self.unbind)
        bound.removeAll()
        current = nil
    }

    private func refreshControllers() {
        let pads = GCController.controllers().filter {
            $0.extendedGamepad != nil && ControllerGlyphFamily(appleProductCategory: $0.productCategory) != nil
        }
        let ids = Set(pads.map(ObjectIdentifier.init))
        for (id, controller) in bound where !ids.contains(id) {
            Self.unbind(controller)
            bound[id] = nil
        }
        for pad in pads where bound[ObjectIdentifier(pad)] == nil {
            bind(pad)
            bound[ObjectIdentifier(pad)] = pad
        }
        current = GCController.current.flatMap { candidate in pads.first { $0 === candidate } } ?? pads.first
        for owner in owners.all { owner.controllerChanged(to: current) }
    }

    private func bind(_ controller: GCController) {
        guard let pad = controller.extendedGamepad else { return }
        controller.handlerQueue = .main
        for (name, input) in Self.buttonInputs(of: pad) {
            guard let button = GameControllerElementName.button(forElement: name) else { continue }
            if button.isTrigger {
                input.valueChangedHandler = { [weak self] _, value, _ in
                    MainActor.assumeIsolated { self?.owners.current?.receiveTrigger(button, value: Double(value)) }
                }
            } else {
                input.pressedChangedHandler = { [weak self] _, _, pressed in
                    MainActor.assumeIsolated { self?.owners.current?.receive(button, pressed: pressed) }
                }
            }
        }
        let directions: [(GCControllerButtonInput, ControllerButton)] = [
            (pad.dpad.up, .up), (pad.dpad.down, .down), (pad.dpad.left, .left), (pad.dpad.right, .right),
        ]
        for (input, button) in directions {
            input.pressedChangedHandler = { [weak self] _, _, pressed in
                MainActor.assumeIsolated { self?.owners.current?.receive(button, pressed: pressed) }
            }
        }
        // GameController reports up as positive y; the shared state takes y downwards.
        let source = ObjectIdentifier(controller)
        pad.leftThumbstick.valueChangedHandler = { [weak self] _, x, y in
            MainActor.assumeIsolated { self?.owners.current?.receiveStick(source, x: Double(x), y: -Double(y)) }
        }
    }

    private static func unbind(_ controller: GCController) {
        guard let pad = controller.extendedGamepad else { return }
        for (_, input) in buttonInputs(of: pad) {
            input.valueChangedHandler = nil
            input.pressedChangedHandler = nil
        }
        for input in [pad.dpad.up, pad.dpad.down, pad.dpad.left, pad.dpad.right] {
            input.pressedChangedHandler = nil
        }
        pad.leftThumbstick.valueChangedHandler = nil
    }

    /// The table's buttons by GCExtendedGamepad element name (GameControllerElementName maps each name).
    private static func buttonInputs(of pad: GCExtendedGamepad) -> [(String, GCControllerButtonInput)] {
        var inputs: [(String, GCControllerButtonInput)] = [
            ("buttonA", pad.buttonA), ("buttonB", pad.buttonB), ("buttonX", pad.buttonX), ("buttonY", pad.buttonY),
            ("leftShoulder", pad.leftShoulder), ("rightShoulder", pad.rightShoulder),
            ("leftTrigger", pad.leftTrigger), ("rightTrigger", pad.rightTrigger), ("buttonMenu", pad.buttonMenu),
        ]
        if let options = pad.buttonOptions { inputs.append(("buttonOptions", options)) }
        return inputs
    }

    static func input(for button: ControllerButton, in pad: GCExtendedGamepad) -> GCControllerButtonInput? {
        switch button {
        case .up: return pad.dpad.up
        case .down: return pad.dpad.down
        case .left: return pad.dpad.left
        case .right: return pad.dpad.right
        default: return buttonInputs(of: pad).first { GameControllerElementName.button(forElement: $0.0) == button }?.1
        }
    }
}
#endif
