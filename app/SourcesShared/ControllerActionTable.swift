import Foundation

// One game controller map for every VortX app. The shared data lives in scripts/fixtures/controller-actions-v1.json
// and scripts/test-controller-actions.sh replays it against this file; Android (ControllerActionTable.kt) and the
// web (gamepad.ts) replay the same file, so a change here lands on every platform at once.
//
// Everything in this file is pure: no GameController import, no UI and no clock. GameControllerInput.swift feeds it
// real controller input, and the player screens decide what each action does.

/// A controller button, named by position: `a` is the bottom face button, `b` the right one, `x` the left one and
/// `y` the top one, whatever is printed on them. `up`, `down`, `left` and `right` are the D-pad.
enum ControllerButton: String, CaseIterable, Sendable {
    case a, b, x, y, l1, r1, l2, r2, start, select, up, down, left, right

    var isDirection: Bool { self == .up || self == .down || self == .left || self == .right }
    var isTrigger: Bool { self == .l2 || self == .r2 }
}

enum ControllerAction: String, CaseIterable, Sendable {
    case select, back, moveUp, moveDown, moveLeft, moveRight
    case playPause, seekBack, seekForward, previous, next, sources, tracks, info

    /// Plain English for hints and VoiceOver. Localised at the view layer when the hints are shown.
    var title: String {
        switch self {
        case .select: "Choose"
        case .back: "Back"
        case .moveUp: "Move up"
        case .moveDown: "Move down"
        case .moveLeft: "Move left"
        case .moveRight: "Move right"
        case .playPause: "Play or pause"
        case .seekBack: "Skip back"
        case .seekForward: "Skip forward"
        case .previous: "Previous chapter or episode"
        case .next: "Next chapter or episode"
        case .sources: "Sources"
        case .tracks: "Subtitles and audio"
        case .info: "Playback info"
        }
    }

    enum Repeat: Sendable { case none, navigation, seek }

    /// How the action behaves while its button stays held.
    var repeats: Repeat {
        switch self {
        case .moveUp, .moveDown, .moveLeft, .moveRight: .navigation
        case .seekBack, .seekForward: .seek
        default: .none
        }
    }
}

/// Where the controller is being used: anywhere outside the player, or the player itself.
enum ControllerContext: String, CaseIterable, Sendable {
    case browse, player
}

/// The platform whose own input handling decides which buttons VortX may claim.
enum ControllerPlatform: String, CaseIterable, Sendable {
    /// iPhone, iPad and Mac: nothing turns a controller into focus moves for VortX, so every button is ours.
    case apple
    /// Apple TV: the focus engine already turns A, B, the D-pad and the left stick into select, back and moves.
    case appleTV = "apple-tv"
    /// Android: the framework turns A, B, the D-pad and the left stick into centre, back and moves.
    case android
    case web

    static var current: ControllerPlatform {
        #if os(tvOS)
        .appleTV
        #else
        .apple
        #endif
    }
}

enum ControllerActionTable {
    /// Device-local switch for the whole controller map. Off until the viewer turns it on.
    static let settingKey = "vortx.input.controllerEnabled"
    static let settingDefault = false

    static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: settingKey) as? Bool ?? settingDefault
    }

    static let navigationRepeat = ControllerRepeatSchedule(delayMs: 400, intervalMs: 150)

    static func action(for button: ControllerButton, in context: ControllerContext) -> ControllerAction? {
        switch button {
        case .a: return .select
        case .b: return .back
        case .up: return .moveUp
        case .down: return .moveDown
        case .left: return .moveLeft
        case .right: return .moveRight
        default: break
        }
        guard context == .player else { return nil }
        switch button {
        case .x: return .tracks
        case .y: return .sources
        case .l1: return .previous
        case .r1: return .next
        case .l2: return .seekBack
        case .r2: return .seekForward
        case .start: return .playPause
        case .select: return .info
        default: return nil
        }
    }

    /// True when the platform already handles this button, so VortX must leave it alone there.
    static func systemOwns(_ button: ControllerButton, on platform: ControllerPlatform) -> Bool {
        switch platform {
        case .appleTV, .android: button == .a || button == .b || button.isDirection
        case .apple, .web: false
        }
    }

    static func systemOwnsStick(on platform: ControllerPlatform) -> Bool {
        platform == .appleTV || platform == .android
    }
}

/// A held button acts once at 0 ms, then again at `delayMs` and every `intervalMs` after that.
struct ControllerRepeatSchedule: Equatable, Sendable {
    let delayMs: Int
    let intervalMs: Int

    /// Hold times in (afterMs, throughMs] at which the button acts.
    func times(afterMs: Int, throughMs: Int) -> [Int] {
        var times: [Int] = []
        if afterMs < 0, throughMs >= 0 { times.append(0) }
        guard intervalMs > 0, throughMs >= delayMs else { return times }
        let first = afterMs < delayMs ? 0 : (afterMs - delayMs) / intervalMs + 1
        let last = (throughMs - delayMs) / intervalMs
        if first <= last { times += (first...last).map { delayMs + $0 * intervalMs } }
        return times
    }

    /// The first hold time after `afterMs` at which the button acts again.
    func next(afterMs: Int) -> Int {
        guard afterMs >= delayMs, intervalMs > 0 else { return max(delayMs, 0) }
        return delayMs + ((afterMs - delayMs) / intervalMs + 1) * intervalMs
    }
}

/// Holding a trigger seeks further the longer it is held. The step is the viewer's own seek step setting.
enum ControllerSeekAcceleration {
    struct Tier: Equatable, Sendable {
        let heldMs: Int
        let multiplier: Int
    }

    static let schedule = ControllerRepeatSchedule(delayMs: 400, intervalMs: 400)
    static let tiers: [Tier] = [
        Tier(heldMs: 0, multiplier: 1),
        Tier(heldMs: 2000, multiplier: 3),
        Tier(heldMs: 5000, multiplier: 6),
        Tier(heldMs: 9000, multiplier: 12),
    ]

    static func multiplier(heldMs: Int) -> Int {
        tiers.last { $0.heldMs <= heldMs }?.multiplier ?? 1
    }

    /// The multiplier of every seek due in (afterMs, throughMs] of holding.
    static func emissions(afterMs: Int, throughMs: Int) -> [Int] {
        schedule.times(afterMs: afterMs, throughMs: throughMs).map(multiplier(heldMs:))
    }

    static func seconds(stepSeconds: Double, heldMs: Int) -> Double {
        guard stepSeconds.isFinite, stepSeconds > 0 else { return 0 }
        return stepSeconds * Double(multiplier(heldMs: heldMs))
    }
}

/// Turns an analogue value into presses, with a gap between the press and release points so a trigger or stick
/// resting near one point never flickers.
struct ControllerAnalogGate: Equatable, Sendable {
    enum Edge: Equatable, Sendable { case press, release }

    let pressAt: Double
    let releaseAt: Double
    private(set) var isPressed = false

    static let trigger = ControllerAnalogGate(pressAt: 0.5, releaseAt: 0.3)
    static let stick = ControllerAnalogGate(pressAt: 0.6, releaseAt: 0.35)

    init(pressAt: Double, releaseAt: Double) {
        self.pressAt = pressAt
        self.releaseAt = releaseAt
    }

    mutating func update(_ value: Double) -> Edge? {
        let value = value.isFinite ? value : 0
        if isPressed, value <= releaseAt {
            isPressed = false
            return .release
        }
        if !isPressed, value >= pressAt {
            isPressed = true
            return .press
        }
        return nil
    }
}

enum ControllerShoulderTarget: Equatable, Sendable {
    case chapter(seconds: Double)
    case episode
    case none
}

/// L1 and R1. With two or more chapters they move between chapters like a disc player: previous restarts the
/// current chapter when more than `restartAfterSeconds` into it. From the first or last chapter, and without
/// chapters, they go to the previous or next episode. Live streams have neither.
enum ControllerShoulder {
    enum Direction: Sendable { case previous, next }

    static let restartAfterSeconds = 3.0
    /// A seek lands a little before a chapter mark on a keyframe; within this slack it counts as that chapter.
    static let landingSlackSeconds = 1.0

    static func resolve(
        direction: Direction,
        position: Double,
        chapters: [Double],
        hasPreviousEpisode: Bool,
        hasNextEpisode: Bool,
        isLive: Bool
    ) -> ControllerShoulderTarget {
        guard !isLive else { return .none }
        let marks = normalisedChapters(chapters)
        let position = position.isFinite ? max(position, 0) : 0
        switch direction {
        case .next:
            if marks.count >= 2, let start = marks.first(where: { $0 > position + landingSlackSeconds }) {
                return .chapter(seconds: start)
            }
            return hasNextEpisode ? .episode : .none
        case .previous:
            if marks.count >= 2 {
                let current = marks.lastIndex { $0 <= position + landingSlackSeconds } ?? 0
                if position - marks[current] > restartAfterSeconds { return .chapter(seconds: marks[current]) }
                if current > 0 { return .chapter(seconds: marks[current - 1]) }
            }
            return hasPreviousEpisode ? .episode : .none
        }
    }

    /// Sorted, without repeats or values that are not times, starting at 0.
    static func normalisedChapters(_ chapters: [Double]) -> [Double] {
        let marks = Array(Set(chapters.filter { $0.isFinite && $0 >= 0 })).sorted()
        guard let first = marks.first else { return [] }
        return first > 0 ? [0] + marks : marks
    }
}

struct ControllerInputEvent: Equatable, Sendable, CustomStringConvertible {
    let atMs: Int
    let action: ControllerAction
    let button: ControllerButton
    /// For a seek, how many seek steps this event jumps. Always 1 for every other action.
    let multiplier: Int
    let isRepeat: Bool

    var description: String {
        "\(atMs) \(action.rawValue) \(button.rawValue) x\(multiplier)\(isRepeat ? " repeat" : "")"
    }
}

/// A direction or Choose on an uncovered browse root only opens the destination list. A fresh
/// press confirms the highlighted route, by stable id even when a tab is hidden or merged.
enum ControllerMenuStep: Equatable, Sendable {
    case none, focus(Int), choose(Int), dismiss

    static func opens(_ event: ControllerInputEvent) -> Bool {
        !event.isRepeat && (event.action == .select || event.action.repeats == .navigation)
    }

    static func next(_ event: ControllerInputEvent, focused: Int?, visible: [Int]) -> Self {
        if event.action == .back { return .dismiss }
        guard let focused, let index = visible.firstIndex(of: focused) else { return .none }
        switch event.action {
        case .select: return event.isRepeat ? .none : .choose(focused)
        case .moveLeft, .moveUp: return index > 0 ? .focus(visible[index - 1]) : .none
        case .moveRight, .moveDown: return index + 1 < visible.count ? .focus(visible[index + 1]) : .none
        default: return .none
        }
    }
}

/// Unlike a D-pad, an already held stick can keep reporting slight changes after ownership
/// moves to a new view. A neutral reading from a second controller cannot rearm the first.
struct ControllerMenuSticks<Source: Hashable> {
    private var held: Set<Source> = []

    mutating func handoff(_ positions: [(Source, Double, Double)]) {
        held.removeAll()
        for (source, x, y) in positions where !neutral(x, y) { held.insert(source) }
    }

    mutating func admits(_ source: Source, x: Double, y: Double) -> Bool {
        guard held.contains(source) else { return true }
        if neutral(x, y) { held.remove(source) }
        return false
    }

    private func neutral(_ x: Double, _ y: Double) -> Bool {
        x.isFinite && y.isFinite && max(abs(x), abs(y)) <= ControllerAnalogGate.stick.releaseAt
    }
}

/// Raw controller input in, table actions out. Times are milliseconds from any fixed origin. The owner calls
/// `tick` at `nextRepeatMs` (or later) so held buttons repeat; repeats due at one tick are joined into one event.
struct ControllerInputState: Sendable {
    private enum Source: Hashable, Sendable {
        case button(ControllerButton)
        case stick
    }

    private struct Held: Sendable {
        let button: ControllerButton
        let action: ControllerAction
        let pressedAtMs: Int
        var lastHeldMs: Int
    }

    let platform: ControllerPlatform
    private(set) var context: ControllerContext
    private var held: [Source: Held] = [:]
    private var triggers: [ControllerButton: ControllerAnalogGate] = [.l2: .trigger, .r2: .trigger]
    private var stickDirection: ControllerButton?

    init(platform: ControllerPlatform, context: ControllerContext) {
        self.platform = platform
        self.context = context
    }

    /// A new screen lets go of every held button. A trigger still squeezed must be let go before it acts again.
    mutating func setContext(_ context: ControllerContext) {
        self.context = context
        held.removeAll()
        stickDirection = nil
    }

    mutating func press(_ button: ControllerButton, atMs: Int) -> [ControllerInputEvent] {
        guard !ControllerActionTable.systemOwns(button, on: platform) else { return [] }
        return begin(.button(button), button: button, atMs: atMs)
    }

    mutating func release(_ button: ControllerButton, atMs: Int) -> [ControllerInputEvent] {
        held[.button(button)] = nil
        return []
    }

    /// An analogue trigger value from 0 to 1. Only L2 and R2 are analogue.
    mutating func analog(_ button: ControllerButton, value: Double, atMs: Int) -> [ControllerInputEvent] {
        guard button.isTrigger, var gate = triggers[button] else { return [] }
        let edge = gate.update(value)
        triggers[button] = gate
        switch edge {
        case .press?: return press(button, atMs: atMs)
        case .release?: return release(button, atMs: atMs)
        case nil: return []
        }
    }

    /// The left stick, x to the right and y downwards, each from -1 to 1. It acts as the D-pad.
    mutating func stick(x: Double, y: Double, atMs: Int) -> [ControllerInputEvent] {
        guard !ControllerActionTable.systemOwnsStick(on: platform) else { return [] }
        let x = x.isFinite ? x : 0, y = y.isFinite ? y : 0
        if let direction = stickDirection {
            if Self.along(direction, x: x, y: y) > ControllerAnalogGate.stick.releaseAt { return [] }
            stickDirection = nil
            held[.stick] = nil
        }
        guard max(abs(x), abs(y)) >= ControllerAnalogGate.stick.pressAt else { return [] }
        let direction: ControllerButton = abs(x) > abs(y) ? (x > 0 ? .right : .left) : (y > 0 ? .down : .up)
        stickDirection = direction
        return begin(.stick, button: direction, atMs: atMs)
    }

    mutating func tick(atMs: Int) -> [ControllerInputEvent] {
        var events: [ControllerInputEvent] = []
        for source in Self.order {
            guard var entry = held[source] else { continue }
            let heldMs = atMs - entry.pressedAtMs
            let due: [Int]
            switch entry.action.repeats {
            case .none: continue
            case .navigation: due = ControllerActionTable.navigationRepeat.times(afterMs: entry.lastHeldMs, throughMs: heldMs)
            case .seek: due = ControllerSeekAcceleration.schedule.times(afterMs: entry.lastHeldMs, throughMs: heldMs)
            }
            guard let latest = due.last else { continue }
            let multiplier = entry.action.repeats == .seek ? due.map(ControllerSeekAcceleration.multiplier(heldMs:)).reduce(0, +) : 1
            entry.lastHeldMs = latest
            held[source] = entry
            events.append(ControllerInputEvent(atMs: atMs, action: entry.action, button: entry.button,
                                               multiplier: multiplier, isRepeat: true))
        }
        return events
    }

    /// When the soonest held button is due to act again, or nil when nothing held repeats.
    var nextRepeatMs: Int? {
        held.values.compactMap { entry -> Int? in
            switch entry.action.repeats {
            case .none: return nil
            case .navigation: return entry.pressedAtMs + ControllerActionTable.navigationRepeat.next(afterMs: entry.lastHeldMs)
            case .seek: return entry.pressedAtMs + ControllerSeekAcceleration.schedule.next(afterMs: entry.lastHeldMs)
            }
        }.min()
    }

    private mutating func begin(_ source: Source, button: ControllerButton, atMs: Int) -> [ControllerInputEvent] {
        guard held[source] == nil, let action = ControllerActionTable.action(for: button, in: context) else { return [] }
        held[source] = Held(button: button, action: action, pressedAtMs: atMs, lastHeldMs: 0)
        return [ControllerInputEvent(atMs: atMs, action: action, button: button, multiplier: 1, isRepeat: false)]
    }

    private static let order: [Source] = ControllerButton.allCases.map(Source.button) + [.stick]

    private static func along(_ direction: ControllerButton, x: Double, y: Double) -> Double {
        switch direction {
        case .right: x
        case .left: -x
        case .down: y
        case .up: -y
        default: 0
        }
    }
}

/// The printed look of a controller family.
enum ControllerGlyphFamily: String, CaseIterable, Sendable {
    case xbox, dualsense, dualshock, nintendo, generic

    /// The family for a GCDevice product category, or nil for remotes, keyboards and mice, which are not game
    /// controllers.
    init?(appleProductCategory category: String) {
        let name = category.lowercased()
        if name.contains("remote") || name == "keyboard" || name == "mouse" { return nil }
        if name.contains("xbox") { self = .xbox }
        else if name.contains("dualsense") { self = .dualsense }
        else if name.contains("dualshock") || name.contains("playstation") { self = .dualshock }
        else if name.contains("switch") || name.contains("joy-con") || name.contains("nintendo") { self = .nintendo }
        else { self = .generic }
    }
}

struct ControllerGlyph: Equatable, Sendable {
    /// What is printed on the button.
    let label: String
    /// What VoiceOver reads.
    let spoken: String
    /// An SF Symbol available on iOS 16, tvOS 18 and macOS 14, or nil to show `label`.
    let symbol: String?
}

enum ControllerGlyphs {
    static func glyph(for button: ControllerButton, family: ControllerGlyphFamily) -> ControllerGlyph {
        if let direction = directions[button] { return direction }
        return families[family]?[button] ?? ControllerGlyph(label: button.rawValue.uppercased(), spoken: "\(button.rawValue.uppercased()) button", symbol: nil)
    }

    private static let directions: [ControllerButton: ControllerGlyph] = [
        .up: ControllerGlyph(label: "Up", spoken: "D-pad up", symbol: "dpad.up.fill"),
        .down: ControllerGlyph(label: "Down", spoken: "D-pad down", symbol: "dpad.down.fill"),
        .left: ControllerGlyph(label: "Left", spoken: "D-pad left", symbol: "dpad.left.fill"),
        .right: ControllerGlyph(label: "Right", spoken: "D-pad right", symbol: "dpad.right.fill"),
    ]

    private static func face(_ label: String, _ symbol: String?) -> ControllerGlyph {
        ControllerGlyph(label: label, spoken: "\(label) button", symbol: symbol)
    }

    private static let playStationFaces: [ControllerButton: ControllerGlyph] = [
        .a: face("Cross", "xmark.circle"),
        .b: face("Circle", "circle.circle"),
        .x: face("Square", "square.circle"),
        .y: face("Triangle", "triangle.circle"),
        .l1: face("L1", "l1.rectangle.roundedbottom"),
        .r1: face("R1", "r1.rectangle.roundedbottom"),
        .l2: face("L2", "l2.rectangle.roundedtop"),
        .r2: face("R2", "r2.rectangle.roundedtop"),
        .start: face("Options", "line.3.horizontal.circle"),
    ]

    private static let families: [ControllerGlyphFamily: [ControllerButton: ControllerGlyph]] = [
        .xbox: [
            .a: face("A", "a.circle"),
            .b: face("B", "b.circle"),
            .x: face("X", "x.circle"),
            .y: face("Y", "y.circle"),
            .l1: ControllerGlyph(label: "LB", spoken: "Left bumper", symbol: "lb.rectangle.roundedbottom"),
            .r1: ControllerGlyph(label: "RB", spoken: "Right bumper", symbol: "rb.rectangle.roundedbottom"),
            .l2: ControllerGlyph(label: "LT", spoken: "Left trigger", symbol: "lt.rectangle.roundedtop"),
            .r2: ControllerGlyph(label: "RT", spoken: "Right trigger", symbol: "rt.rectangle.roundedtop"),
            .start: face("Menu", "line.3.horizontal.circle"),
            .select: face("View", "rectangle.fill.on.rectangle.fill.circle"),
        ],
        .dualsense: playStationFaces.merging([.select: face("Create", nil)]) { current, _ in current },
        .dualshock: playStationFaces.merging([.select: face("Share", nil)]) { current, _ in current },
        .nintendo: [
            .a: face("B", "b.circle"),
            .b: face("A", "a.circle"),
            .x: face("Y", "y.circle"),
            .y: face("X", "x.circle"),
            .l1: face("L", "l.rectangle.roundedbottom"),
            .r1: face("R", "r.rectangle.roundedbottom"),
            .l2: face("ZL", "zl.rectangle.roundedtop"),
            .r2: face("ZR", "zr.rectangle.roundedtop"),
            .start: ControllerGlyph(label: "+", spoken: "Plus button", symbol: "plus.circle"),
            .select: ControllerGlyph(label: "-", spoken: "Minus button", symbol: "minus.circle"),
        ],
        .generic: [
            .a: face("A", "a.circle"),
            .b: face("B", "b.circle"),
            .x: face("X", "x.circle"),
            .y: face("Y", "y.circle"),
            .l1: face("L1", "l1.rectangle.roundedbottom"),
            .r1: face("R1", "r1.rectangle.roundedbottom"),
            .l2: face("L2", "l2.rectangle.roundedtop"),
            .r2: face("R2", "r2.rectangle.roundedtop"),
            .start: face("Start", "line.3.horizontal.circle"),
            .select: face("Select", nil),
        ],
    ]
}

/// GCExtendedGamepad element names, kept as strings so the mapping is checked without the GameController
/// framework. The D-pad and the left thumbstick are read as directions, not as one button.
enum GameControllerElementName {
    static func button(forElement name: String) -> ControllerButton? {
        switch name {
        case "buttonA": .a
        case "buttonB": .b
        case "buttonX": .x
        case "buttonY": .y
        case "leftShoulder": .l1
        case "rightShoulder": .r1
        case "leftTrigger": .l2
        case "rightTrigger": .r2
        case "buttonMenu": .start
        case "buttonOptions": .select
        default: nil
        }
    }
}
