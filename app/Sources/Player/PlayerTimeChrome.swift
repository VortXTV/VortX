import Foundation
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// How the Apple TV, iPhone, iPad and Mac players use the shared time label helpers. The words and numbers come
/// from `PlayerTimeLabelCore` (app/SourcesShared/PlayerTimeLabel.swift), the twin of the web and Android helpers;
/// this file decides when the players read the saved choices, redraw and hand over the playback rate.
/// Pure decisions, run by scripts/test-player-time-chrome.sh.
enum PlayerTimeChrome {
    private typealias Core = PlayerTimeLabelCore

    /// What the label beside the progress bar shows, as Settings and the player saved it on this device.
    static func storedMode(_ defaults: UserDefaults = .standard) -> PlayerTimeLabelCore.Mode {
        Core.parseTimeLabelMode(defaults.string(forKey: Core.Keys.timeLabelMode))
    }

    /// Whether the player controls show the time of day.
    static func storedShowClock(_ defaults: UserDefaults = .standard) -> Bool {
        Core.parseShowClock(defaults.object(forKey: Core.Keys.showClock) as? Bool)
    }

    /// The speed a press and hold plays at.
    static func storedHoldSpeed(_ defaults: UserDefaults = .standard) -> Double {
        Core.parseHoldSpeed(defaults.object(forKey: Core.Keys.holdSpeed) as? Double)
    }

    /// Selecting the label moves it on to the next mode and keeps that choice for next time.
    @discardableResult
    static func cycleMode(_ defaults: UserDefaults = .standard) -> PlayerTimeLabelCore.Mode {
        let next = Core.nextTimeLabelMode(storedMode(defaults))
        defaults.set(next.rawValue, forKey: Core.Keys.timeLabelMode)
        return next
    }

    /// The readout redraws once a second only while it shows a time of day (Ends at or the clock), so Ends at
    /// keeps moving while the picture is paused and Total or Time left cost nothing extra.
    static func needsWallClockTick(mode: PlayerTimeLabelCore.Mode, showClock: Bool) -> Bool {
        mode == .endsAt || showClock
    }

    /// The label at one moment, at the current playback rate. While the viewer scrubs, pass the preview
    /// position so Time left and Ends at follow the knob. Nil for a live stream or an unknown duration.
    static func label(mode: PlayerTimeLabelCore.Mode, position: Double, duration: Double, rate: Double,
                      segments: [PlayerTimeLabelCore.Segment], nowMs: Int64,
                      style: PlayerTimeLabelCore.ClockStyle,
                      localTime: (Int64) -> PlayerTimeLabelCore.LocalClockTime,
                      words: PlayerTimeLabelCore.Words = .english) -> PlayerTimeLabelCore.LabelText? {
        Core.timeLabel(Core.Input(mode: mode, positionSeconds: position, durationSeconds: duration, rate: rate,
                                  nowMs: nowMs, segments: segments),
                       style: style, localTime: localTime, words: words)
    }

    /// The same label in the device's own clock style and time zone.
    static func deviceLabel(mode: PlayerTimeLabelCore.Mode, position: Double, duration: Double, rate: Double,
                            segments: [PlayerTimeLabelCore.Segment], now: Date) -> PlayerTimeLabelCore.LabelText? {
        label(mode: mode, position: position, duration: duration, rate: rate, segments: segments,
              nowMs: epochMs(now), style: Core.clockStyle(), localTime: { Core.deviceLocalTime($0) }, words: .device)
    }

    /// The time of day for the clock in the player controls, in the device's own clock style.
    static func deviceClock(now: Date) -> PlayerTimeLabelCore.SpokenText {
        Core.clockLabel(nowMs: epochMs(now), style: Core.clockStyle(), localTime: { Core.deviceLocalTime($0) }, words: .device)
    }

    /// Whole epoch milliseconds, rounded down like the web's Date.now().
    static func epochMs(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded(.down))
    }

    /// A line of the shared player copy (PlayerTimeLabelCore.copy), or the key itself if it is missing.
    static func text(_ key: String) -> String { Core.Words.device.text(key) }
    static func control(_ label: StaticString) -> String { Core.Words.device.control(label) }
    static func seek(_ delta: Double) -> String { Core.Words.device.seek(delta) }

    /// The name of a label mode, as Settings lists it.
    static func modeTitle(_ mode: PlayerTimeLabelCore.Mode) -> String {
        switch mode {
        case .total: return text("MODE_TOTAL")
        case .remaining: return text("MODE_REMAINING")
        case .endsAt: return text("MODE_ENDS_AT")
        }
    }
}

/// One mouse press on the Mac picture. A click is a tap that shows or hides the controls; a press kept still for
/// `PlayerHoldSpeed.pressSeconds` holds for speed, and letting go of a hold is not also a click. A press the
/// player turned down (paused, say) still ends as a click, as a long click always did.
struct PlayerPressTracker: Equatable, Sendable {
    enum Release: Equatable, Sendable { case tap, holdEnded, nothing }

    private(set) var holding = false
    private var press = 0
    private var pressing = false
    private var moved = false

    /// The press began. Returns its number for the hold timer.
    mutating func down() -> Int {
        press &+= 1
        pressing = true
        moved = false
        holding = false
        return press
    }

    /// The pointer moved this far from where the press began. Before a hold, too far means no hold and no click.
    mutating func dragged(distance: Double) {
        if !holding, distance > PlayerHoldSpeed.allowedMovement { moved = true }
    }

    /// The wait is over for press `number`: true when that press is still down, still and not holding yet.
    func holdDue(_ number: Int) -> Bool {
        number == press && pressing && !moved && !holding
    }

    /// The player took the hold.
    mutating func holdStarted() { if pressing { holding = true } }

    mutating func up() -> Release {
        defer { pressing = false; holding = false }
        guard pressing else { return .nothing }
        if holding { return .holdEnded }
        return moved ? .nothing : .tap
    }

    /// The press was taken away (the surface went, or the window lost focus). True when a hold must end.
    mutating func cancel() -> Bool {
        let wasHolding = holding
        pressing = false
        holding = false
        moved = true
        return wasHolding
    }
}

/// Press and hold the picture to play at the hold speed; letting go returns to the speed from before the hold.
/// It never starts where it would surprise: a paused or live picture, while VoiceOver runs (a held finger is how
/// VoiceOver passes a gesture through), with the controls locked, a menu open or a scrub under way, or when the
/// viewer already plays at or above the hold speed, so a hold only ever speeds up.
struct PlayerHoldSpeed: Equatable, Sendable {
    struct Conditions: Equatable, Sendable {
        /// The first frame is up, nothing failed and the picture is not paused.
        var playing: Bool
        var live: Bool
        var voiceOverRunning: Bool
        var locked: Bool
        var menuOpen: Bool
        var scrubbing: Bool

        /// Whether a press is worth listening for. The speed is left out on purpose: the hold itself changes it,
        /// and a press that stopped being listened for mid hold would end at once.
        var allowsHold: Bool { playing && !live && !voiceOverRunning && !locked && !menuOpen && !scrubbing }
    }

    /// How long a press waits before it holds, the same 450 ms the web player uses.
    static let pressSeconds = 0.45
    /// How far a press may wander and still hold, in points.
    static let allowedMovement = 10.0

    /// The speed before the hold, put back on release.
    let restoreRate: Double
    /// The speed the hold plays at.
    let holdRate: Double

    static func begin(_ conditions: Conditions, currentRate: Double, storedSpeed: Double?) -> PlayerHoldSpeed? {
        guard conditions.allowsHold else { return nil }
        let hold = PlayerTimeLabelCore.parseHoldSpeed(storedSpeed)
        let current = currentRate.isFinite && currentRate > 0 ? currentRate : 1
        guard hold > current + rateTolerance else { return nil }
        return PlayerHoldSpeed(restoreRate: current, holdRate: hold)
    }

    /// The speed to set when the press ends, or nil to leave a speed the viewer picked during the hold alone.
    func release(currentRate: Double) -> Double? {
        abs(currentRate - holdRate) <= Self.rateTolerance ? restoreRate : nil
    }

    /// The pill shown, and announced, while the hold plays faster.
    var pill: PlayerTimeLabelCore.SpokenText { PlayerTimeLabelCore.holdPill(holdRate, words: .device) }

    private static let rateTolerance = 0.001
}

/// Whether the Apple TV bar hides itself now. It stays while paused, so the paused picture keeps its time,
/// clock and controls in view, and while VoiceOver runs, so a control never disappears while it is spoken.
/// Back still hides it at any time.
enum PlayerBarAutoHide {
    static func hides(shown: Bool, optionsOpen: Bool, loadFailed: Bool, deadlinePassed: Bool,
                      paused: Bool, voiceOverRunning: Bool) -> Bool {
        shown && !optionsOpen && !loadFailed && deadlinePassed && !paused && !voiceOverRunning
    }
}

/// The Apple TV bar's rows from top to bottom. Up and Down move between them. The time label beside the
/// progress bar is its own stop between Close and the bar, so Left and Right on the bar keep seeking; Left from
/// the label goes back to the bar beside it. Live has no bar and no label.
enum PlayerTVBarRow: Equatable, Sendable {
    case close, timeLabel, scrub, buttons

    static let leftOfTimeLabel: PlayerTVBarRow = .scrub

    static func vertical(from row: PlayerTVBarRow, direction: Int, live: Bool, labelShown: Bool) -> PlayerTVBarRow {
        let order: [PlayerTVBarRow] = live ? [.close, .buttons]
            : labelShown ? [.close, .timeLabel, .scrub, .buttons] : [.close, .scrub, .buttons]
        guard let at = order.firstIndex(of: row) else {
            // A stop this layout no longer has (the label on a live stream) moves to the nearest row the way it went.
            return direction < 0 ? .close : (order.last ?? .buttons)
        }
        let next = at + (direction < 0 ? -1 : direction > 0 ? 1 : 0)
        return order[max(0, min(order.count - 1, next))]
    }
}

/// Scroll to seek on a Mac. Over the picture or the bar the wheel or a two finger scroll seeks by the skip step,
/// up for forward as on the web player. Each notch of a wheel is one step; small trackpad movements add up to a
/// step, turning round starts over, and one event moves at most one step so a fast fling never races away.
struct PlayerWheelSeek: Equatable, Sendable {
    /// Points of trackpad scrolling per step, the web player's 100 px.
    static let distancePerStep = 100.0

    private(set) var pending = 0.0

    /// AppKit's `scrollingDeltaY` (positive when the wheel turns up) and `hasPreciseScrollingDeltas`. Returns
    /// 1 to step forward, -1 to step back and 0 to wait for more.
    mutating func step(scrollingDeltaY: Double, precise: Bool) -> Int {
        guard scrollingDeltaY.isFinite, scrollingDeltaY != 0 else { return 0 }
        guard precise else {
            // A notched wheel sends one event a notch, in lines that acceleration stretches or shrinks (a gentle
            // notch can be a tenth of a line), so the event itself is the step and its size says nothing more.
            pending = 0
            return scrollingDeltaY > 0 ? 1 : -1
        }
        // The web's wheel delta points the other way: down is positive there.
        let delta = -scrollingDeltaY
        let next = (pending < 0) == (delta < 0) ? pending + delta : delta
        guard abs(next) >= Self.distancePerStep else {
            pending = next
            return 0
        }
        pending = 0
        return next < 0 ? 1 : -1
    }
}

/// Whether VoiceOver is speaking on this device right now.
@MainActor
enum PlayerAssistiveTechnology {
    static var voiceOverRunning: Bool {
        #if os(macOS)
        NSWorkspace.shared.isVoiceOverEnabled
        #elseif canImport(UIKit)
        UIAccessibility.isVoiceOverRunning
        #else
        false
        #endif
    }
}
