import Foundation

/// One controller-owned audio filter, never a saved preference or a replacement for user custom `af`.
/// Recipes are admitted by libmpv at runtime; an accepted command is not an audible/device receipt.
enum PlayerSessionAudioPreset: String, CaseIterable, Sendable {
    case normal, dialogue, night

    var label: String {
        switch self {
        case .normal: "Normal"
        case .dialogue: "Dialogue"
        case .night: "Night"
        }
    }

    var detail: String {
        switch self {
        case .normal: "No added VortX processing"
        case .dialogue: "Speech-range emphasis, not voice isolation"
        case .night: "Reduces loud peaks without raising quiet audio"
        }
    }

    /// The lavfi graph, byte for byte the one in scripts/tests/fixtures/audio-recipes-v1.json, which also pins
    /// the Android mpv seam's copy. No channel mixing, volume/mute write, or manual audio-delay adjustment.
    var graph: String? {
        switch self {
        case .normal: nil
        case .dialogue: "equalizer=f=1800:t=q:w=1:g=3,alimiter=limit=0.95:level=0"
        case .night: "acompressor=threshold=0.125:ratio=4:attack=20:release=250:makeup=1"
        }
    }

    /// mpv's af entry for the preset, built from the one graph literal above so there is no second copy.
    var filter: String? {
        graph.map { "lavfi=[\($0)]" }
    }

    /// When the standard limiter is missing, shape speech by cutting the surrounding bands.
    /// Linear gain stays in 0.60...0.85. The short, symmetric FIR compensates its own latency.
    /// No volume, channel or manual delay controls are changed.
    private static let speechEQ = "firequalizer=gain=0.6+0.25*exp(-((f-1800)*(f-1800))/810000):scale=linlin:delay=0.002:accuracy=80:zero_phase=on"

    func availableFilter(_ contains: (String) -> Bool) -> String? {
        guard let graph, ["abuffer", "abuffersink", "aresample"].allSatisfy(contains) else { return nil }
        let stages = graph.split(separator: ",").map { String($0.prefix { $0 != "=" }) }
        if stages.allSatisfy(contains) { return filter }
        guard self == .dialogue, contains("firequalizer"), contains("aformat") else { return nil }
        return "lavfi=[\(Self.speechEQ)]"
    }

    func hasRequiredFilters(_ contains: (String) -> Bool) -> Bool {
        self == .normal || availableFilter(contains) != nil
    }
}

/// The player a source is playing on, named the way the Player Engine menu names it. Session presets run only
/// on the VortX Player (libmpv); a preset row on any other player says which player that is.
enum PlayerSessionAudioLane: String, CaseIterable, Sendable {
    case vortxPlayer, avPlayer, aetherEngine

    var playerName: String {
        switch self {
        case .vortxPlayer: "VortX Player"
        case .avPlayer: "AVPlayer"
        case .aetherEngine: "AetherEngine"
        }
    }
}

/// Main-actor-owned by the concrete MPV controller. Pure command policy is independently testable.
/// The native adapter snapshots the complete typed `af` node before a mutation and restores that
/// exact node on rejection; it never rebuilds custom filters from a lossy string representation.
struct PlayerSessionAudioPresetState: Sendable {
    static let filterLabel = "@vortx-session-audio-preset"
    static let unknownState = "Audio processing state is unavailable. Close and reopen the player."
    static let notReady = "Audio processing isn't ready"
    /// For a preset row when the player is not the VortX Player and the caller cannot say which one it is.
    /// It names no player rather than risk naming the wrong one. Every note on another player leads with
    /// "VortX Player only." and stays short: the iPhone, iPad and Mac panel shows it on one line beside the
    /// preset name and cuts the rest, so the limit comes first and the player name still fits.
    static let otherPlayerNote = "VortX Player only. Now playing on another player."
    /// The name both player menus use today. It carries the honest lane-free note until they pass their lane
    /// to `unavailableNote(on:)`.
    static let avPlayerUnavailable = otherPlayerNote

    /// The note for a preset row when no VortX Player controller is mounted. `lane` is the player the source
    /// is on (nil when unknown). A source routed to the VortX Player whose controller has not mounted yet is
    /// simply not ready, never "on another player".
    static func unavailableNote(on lane: PlayerSessionAudioLane?) -> String {
        guard let lane else { return otherPlayerNote }
        if lane == .vortxPlayer { return notReady }
        return "VortX Player only. Now playing on \(lane.playerName)."
    }

    /// A checkmark means native command acceptance, not measured/audible effect. nil is unknown after
    /// a failed rollback; do not claim either the requested or previous preset then.
    private(set) var selected: PlayerSessionAudioPreset? = .normal
    private(set) var message: String?

    @discardableResult
    mutating func refuse(_ reason: String) -> Bool {
        message = reason
        return false
    }

    @discardableResult
    mutating func apply(
        _ requested: PlayerSessionAudioPreset,
        unavailableReason: String?,
        hasFilter: (String) -> Bool = { _ in true },
        command: ([String]) -> Int32,
        restore: () -> Int32
    ) -> Bool {
        if requested != .normal, let unavailableReason {
            return refuse(unavailableReason)
        }
        if selected == requested {
            message = nil
            return true
        }
        let filter = requested.availableFilter(hasFilter)
        guard requested == .normal || filter != nil else { return refuse("Audio filter unavailable") }
        let previous = selected
        // Do not remove an absent own label on the first selection. Never use af set/clr, which
        // would discard custom filters; Normal removes only the label this controller owns.
        if selected != .normal, command(["remove", Self.filterLabel]) < 0 {
            return rejected(previous: previous, restore: restore)
        }
        if let filter,
           command(["add", "\(Self.filterLabel):\(filter)"]) < 0 {
            return rejected(previous: previous, restore: restore)
        }
        selected = requested
        message = nil
        return true
    }

    private mutating func rejected(
        previous: PlayerSessionAudioPreset?,
        restore: () -> Int32
    ) -> Bool {
        if restore() >= 0 {
            selected = previous
            message = previous == nil ? Self.unknownState
                : "This preset isn't supported by the current audio path. Previous processing restored."
        } else {
            selected = nil
            message = Self.unknownState
        }
        return false
    }
}
