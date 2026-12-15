import Foundation

// How the Apple players use a game controller: which existing player command runs each action of the shared
// controller table (ControllerActionTable, scripts/fixtures/controller-actions-v1.json), how X, Y and Select move
// between the panels they open, how Apple TV keeps a pad's Menu or Options press from acting twice, and the
// Settings words. Pure Foundation so scripts/test-player-game-controller.sh can run it without a player.

/// What the player does for one controller action. Every command is one the player already runs for the keyboard,
/// the remote or the on-screen buttons, so a controller press passes the same checks they do.
enum PlayerControllerCommand: Equatable, Sendable {
    /// The same command as this keyboard shortcut, with its own checks.
    case keyboard(PlayerKeyboardAction)
    /// Skip by the viewer's skip step this many times: negative goes back. Held triggers add up steps.
    case skip(steps: Int)
    /// LB or RB: the previous or next chapter, else episode (ControllerShoulder).
    case shoulder(ControllerShoulder.Direction)
    /// X, Y or Select: open, move on from or close a panel (PlayerControllerPanels).
    case panel(PlayerControllerPanel)
    /// Nothing here: on Apple TV the focus engine already sends this button as a remote press.
    case none

    static func command(for event: ControllerInputEvent, on platform: ControllerPlatform) -> PlayerControllerCommand {
        let steps = max(event.multiplier, 1)
        switch event.action {
        case .playPause: return .keyboard(.playPause)
        case .seekBack: return .skip(steps: -steps)
        case .seekForward: return .skip(steps: steps)
        case .previous: return .shoulder(.previous)
        case .next: return .shoulder(.next)
        case .tracks: return .panel(.tracks)
        case .sources: return .panel(.sources)
        // Apple TV shows playback info over the picture (its info button does the same); elsewhere it is a panel.
        case .info: return platform == .appleTV ? .keyboard(.playbackInfo) : .panel(.info)
        case .select, .back, .moveUp, .moveDown, .moveLeft, .moveRight:
            guard platform != .appleTV else { return .none }
            return focusFreeCommand(for: event.action)
        }
    }

    /// iPhone, iPad and Mac have no focus engine in the player, so A, B and the D-pad do what Space, Escape and
    /// the arrow keys do there: play or pause, go back, skip, and change the volume.
    private static func focusFreeCommand(for action: ControllerAction) -> PlayerControllerCommand {
        switch action {
        case .select: .keyboard(.playPause)
        case .back: .keyboard(.back)
        case .moveLeft: .keyboard(.seekBackward)
        case .moveRight: .keyboard(.seekForward)
        case .moveUp: .keyboard(.volumeUp)
        case .moveDown: .keyboard(.volumeDown)
        default: .none
        }
    }

    /// Only A or Start answers "Still watching?", and keeps watching: a stray trigger or shoulder never stops
    /// playback behind the viewer's back.
    var keepsWatching: Bool { self == .keyboard(.playPause) }
}

/// The panel a controller button is for.
enum PlayerControllerPanel: Equatable, Sendable {
    /// X: Subtitles, then Audio.
    case tracks
    /// Y: Sources.
    case sources
    /// Select on iPhone, iPad and Mac: playback info.
    case info
}

/// What the player shows when a panel button is pressed. A settings page inside a panel counts as that panel.
enum PlayerControllerShowing: Equatable, Sendable {
    case nothing, subtitles, audio, sources, info
    /// Any other panel or tool (Episodes, the skip editor, a timing tool): panel buttons leave it alone.
    case other
}

enum PlayerControllerPanelStep: Equatable, Sendable {
    case openSubtitles, openAudio, openSources, openInfo, close, none
}

enum PlayerControllerPanels {
    /// X opens Subtitles, then moves on to Audio, then closes. Y opens Sources when there is another source and
    /// closes it again. Select opens playback info and closes it again. Pressed over any other panel they do
    /// nothing, so a half finished edit is never thrown away.
    static func step(
        for target: PlayerControllerPanel,
        showing: PlayerControllerShowing,
        hasAudioChoices: Bool,
        hasOtherSources: Bool
    ) -> PlayerControllerPanelStep {
        guard showing != .other else { return .none }
        switch target {
        case .tracks:
            switch showing {
            case .subtitles: return hasAudioChoices ? .openAudio : .close
            case .audio: return .close
            default: return .openSubtitles
            }
        case .sources:
            if showing == .sources { return .close }
            return hasOtherSources ? .openSources : .none
        case .info:
            return showing == .info ? .close : .openInfo
        }
    }
}

/// A Siri Remote press as the Apple TV player sees it.
enum PlayerControllerRemotePress: Equatable, Sendable {
    case select, menu, playPause
    /// An arrow or a held arrow's repeat: never a copy of a pad button the player handles.
    case direction
}

/// On Apple TV a game controller's Menu (Start) or Options (Select) press can reach the player twice: once as the
/// pad button, and once as the remote press tvOS makes of it. The player acts on the first and drops the other,
/// whichever comes first. With the controller switch off the pads are not even read, so the Siri Remote and a
/// controller used only to move around work exactly as before.
final class PlayerControllerRemoteEchoGate {
    /// How close together the two copies arrive. Well under a deliberate second press.
    static let windowSeconds: TimeInterval = 0.3

    private var lastPadPressAt = -TimeInterval.infinity
    private var lastRemotePressAt = -TimeInterval.infinity

    /// Whether a remote press should act. `padMenuButtonDown` is read only while the switch is on.
    func admitsRemotePress(
        _ press: PlayerControllerRemotePress,
        controllerEnabled: Bool,
        padMenuButtonDown: @autoclosure () -> Bool,
        now: TimeInterval
    ) -> Bool {
        guard press != .direction, controllerEnabled else { return true }
        if padMenuButtonDown() || now - lastPadPressAt <= Self.windowSeconds { return false }
        lastRemotePressAt = now
        return true
    }

    /// Whether a pad action should act. Only Start and Select have remote copies; every other button always acts.
    func admitsPadAction(_ button: ControllerButton, now: TimeInterval) -> Bool {
        guard button == .start || button == .select else { return true }
        if now - lastRemotePressAt <= Self.windowSeconds { return false }
        lastPadPressAt = now
        return true
    }
}

/// The Settings words. The section and switch match Android and the web; the description names the buttons of
/// the controller in use, as printed on it, and VoiceOver hears their spoken names.
enum PlayerControllerCopy {
    static var sectionTitle: String { String(localized: "Game controller") }
    static var toggleLabel: String { String(localized: "Use a game controller") }
    static let searchTerms = ["game controller", "gamepad", "controller", "joypad", "xbox", "playstation", "dualsense"]

    static func description(family: ControllerGlyphFamily?, platform: ControllerPlatform, spoken: Bool = false) -> String {
        let pad = family ?? .generic
        let name = { (button: ControllerButton) -> String in buttonName(button, family: pad, spoken: spoken) }
        let (a, b, x, y) = (name(.a), name(.b), name(.x), name(.y))
        let (l1, r1, l2, r2) = (name(.l1), name(.r1), name(.l2), name(.r2))
        let (start, select) = (name(.start), name(.select))
        if platform == .appleTV {
            return String(localized: "Your controller already moves around, chooses and goes back. Turn this on to use its other buttons in the player: \(start) plays or pauses, \(l2) and \(r2) skip back and forward, faster the longer you hold, \(l1) and \(r1) go to the previous or next chapter or episode, \(x) opens subtitles and audio, \(y) opens sources and \(select) shows playback info.")
        }
        return String(localized: "On Home, Discover or Library, press the D-pad to open the destination menu. Move with the D-pad or left stick, choose with \(a) and cancel with \(b). In the player, \(a) or \(start) plays or pauses, \(b) goes back, the D-pad skips and changes the volume, \(l2) and \(r2) skip back and forward, faster the longer you hold, \(l1) and \(r1) go to the previous or next chapter or episode, \(x) opens subtitles and audio, \(y) opens sources and \(select) shows playback info.")
    }

    /// The name printed on the button. A sign alone (+ or - on a Nintendo pad) is written as its word.
    static func buttonName(_ button: ControllerButton, family: ControllerGlyphFamily, spoken: Bool) -> String {
        let glyph = ControllerGlyphs.glyph(for: button, family: family)
        if spoken { return glyph.spoken }
        if glyph.label.contains(where: { $0.isLetter || $0.isNumber }) { return glyph.label }
        let suffix = " button"
        return glyph.spoken.hasSuffix(suffix) ? String(glyph.spoken.dropLast(suffix.count)) : glyph.spoken
    }
}
