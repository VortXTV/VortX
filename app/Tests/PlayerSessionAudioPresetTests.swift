import CoreText
import Foundation

// Local stand-ins for the current player, profile and acknowledged navigation scope.
// The preset adapter and the device slot check are extracted from production.
typealias MPVMetalViewController = AudioPresetControllerFixture
enum DevicePlaybackMemory {
    static let ownerKey = "fixture.owner"
    static let signedOutOwner = "fixture.guest"
}
enum PlaybackMutationTarget: Equatable {
    enum Scope: Equatable { case signedOutDevice, account(UUID) }
    struct Credential: Equatable { let scope: Scope }
    struct Binding: Equatable { let profileID: UUID; let credential: Credential }
    case native(Binding?)
    @MainActor func stillOwnsCurrentContext(core: CoreBridge) -> Bool { core.viewer == self }
}
@MainActor final class CoreBridge {
    var viewer = PlaybackMutationTarget.native(nil)
    var revision = 1
    func captureNativeNavigationTarget() -> Int? { revision }
    func nativeNavigationTargetIsCurrent(_ previous: Int) -> Bool { previous == revision }
}
@MainActor final class ProfileStore {
    static let shared = ProfileStore()
    struct Profile { let id: UUID }
    var activeID: UUID?
    var active: Profile? { activeID.map { Profile(id: $0) } }
    var needsPicker = false
    var pinChallenge: Profile?
    func pickerPresentation() -> ProfileStore { self }
}
@MainActor final class VortXSyncManager {
    static let shared = VortXSyncManager()
    struct Account { let id: String }
    var account: Account?
    var isSignedIn: Bool { account != nil }
}

/// scripts/tests/fixtures/audio-recipes-v1.json: the one recipe table every copy is checked against.
struct AudioRecipesFile: Decodable {
    struct Recipe: Decodable {
        let id: String
        let native: Int
        let label: String
        let graph: String?
    }
    struct Players: Decodable {
        let presets: String
        let apple: [String: String]
    }
    let schema: String
    let version: Int
    let filterName: String
    let filterLabel: String
    let presets: [Recipe]
    let forbiddenGraphFilters: [String]
    let players: Players
}

/// The iPhone, iPad and Mac player panel (PlayerScreen.swift selectionSheet and panelRow): a preset row puts its
/// name (body, 17 pt) and its note (subheadline, 15 pt) side by side on one line, and the note is cut, not
/// wrapped, when it runs out of room. Measured with the system font, as those rows draw it.
enum PresetPanelFit {
    /// The panel's .frame(maxWidth: 560).
    static let panelWidth: CGFloat = 560
    /// The narrowest iPhone the app supports (375 pt) in portrait, less the panel's own .padding() on each side.
    static let narrowPhonePanelWidth: CGFloat = 375 - 32
    /// A row's .padding(.horizontal) on each side.
    static let rowPadding: CGFloat = 32
    /// Name, Spacer and note with the HStack's default 8 pt spacing either side of the Spacer and its minimum.
    static let rowSpacing: CGFloat = 24
    static let namePoints: CGFloat = 17
    static let notePoints: CGFloat = 15

    static func width(_ text: String, points: CGFloat) -> CGFloat {
        let font = CTFontCreateUIFontForLanguage(.system, points, nil)!
        let attributed = NSAttributedString(string: text,
                                            attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
        return CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(attributed), nil, nil, nil))
    }

    /// The room a note has on one line beside the widest preset name.
    static func room(inPanel panel: CGFloat) -> CGFloat {
        let widestName = PlayerSessionAudioPreset.allCases.map { width($0.label, points: namePoints) }.max()!
        return panel - rowPadding - rowSpacing - widestName
    }
}

@main enum PlayerSessionAudioPresetTests {
    @MainActor static func main() {
        typealias Preset = PlayerSessionAudioPreset
        typealias State = PlayerSessionAudioPresetState
        let arguments = CommandLine.arguments
        guard arguments.count == 2,
              let data = FileManager.default.contents(atPath: arguments[1]),
              let file = try? JSONDecoder().decode(AudioRecipesFile.self, from: data) else {
            print("usage: PlayerSessionAudioPresetTests <scripts/tests/fixtures/audio-recipes-v1.json>")
            exit(2)
        }
        precondition(file.schema == "vortx.audio-recipes" && file.version == 1, "the recipe table this test knows")
        recipes(file)
        notes(file)
        let label = State.filterLabel
        var state = State()
        var commands: [[String]] = []
        var restores = 0
        func accepted(_ args: [String]) -> Int32 { commands.append(args); return 0 }
        func restore() -> Int32 { restores += 1; return 0 }

        precondition(state.selected == .normal)
        precondition(state.apply(.normal, unavailableReason: "bitstream", command: accepted, restore: restore))
        precondition(commands.isEmpty && restores == 0, "Normal starts without mutating custom filters")
        precondition(!state.apply(.dialogue, unavailableReason: "bitstream", command: accepted, restore: restore))
        precondition(state.selected == .normal && commands.isEmpty && restores == 0)
        precondition(!state.apply(.night, unavailableReason: "property unavailable", command: accepted, restore: restore))
        precondition(state.message == "property unavailable")

        precondition(state.apply(.dialogue, unavailableReason: nil, command: accepted, restore: restore))
        precondition(commands == [["add", "\(label):\(Preset.dialogue.filter!)"]])
        precondition(state.selected == .dialogue && state.message == nil && restores == 0)
        commands = []
        precondition(state.apply(.dialogue, unavailableReason: nil, command: accepted, restore: restore))
        precondition(commands.isEmpty, "same choice never stacks DSP")
        precondition(state.apply(.night, unavailableReason: nil, command: accepted, restore: restore))
        precondition(commands == [["remove", label], ["add", "\(label):\(Preset.night.filter!)"]])
        precondition(state.selected == .night)
        commands = []
        precondition(state.apply(.normal, unavailableReason: "bitstream", command: accepted, restore: restore))
        precondition(commands == [["remove", label]] && state.selected == .normal, "Normal can clear own DSP before bitstream")
        precondition(restores == 0)

        commands = []
        precondition(!state.apply(.dialogue, unavailableReason: nil, command: {
            commands.append($0); return -1
        }, restore: restore))
        precondition(state.selected == .normal && restores == 1, "native rejection never claims requested preset")
        precondition(commands.count == 1 && commands[0][0] == "add")
        precondition(state.apply(.night, unavailableReason: nil, command: accepted, restore: restore))
        commands = []
        precondition(!state.apply(.dialogue, unavailableReason: nil, command: {
            commands.append($0); return $0[0] == "remove" ? 0 : -2
        }, restore: restore))
        precondition(state.selected == .night && restores == 2, "exact native snapshot restored after failed replacement")
        precondition(commands.map { $0[0] } == ["remove", "add"])
        commands = []
        precondition(!state.apply(.normal, unavailableReason: nil, command: {
            commands.append($0); return -3
        }, restore: restore))
        precondition(commands == [["remove", label]] && state.selected == .night && restores == 3)
        commands = []
        precondition(!state.apply(.dialogue, unavailableReason: nil, command: {
            commands.append($0); return -4
        }, restore: { -5 }))
        precondition(state.selected == nil && state.message == State.unknownState,
                     "failed rollback must not claim previous/Normal processing")
        commands = []
        precondition(!state.apply(.night, unavailableReason: State.unknownState, command: accepted, restore: restore))
        precondition(commands.isEmpty && state.selected == nil)
        precondition(state.apply(.normal, unavailableReason: nil, command: accepted, restore: restore))
        precondition(commands == [["remove", label]] && state.selected == .normal && state.message == nil)
        let fresh = State()
        precondition(fresh.selected == .normal && fresh.message == nil, "new controller/session inherits no prior preset")
        precondition(Preset.normal.filter == nil)
        for preset in [Preset.dialogue, .night] {
            let filter = preset.filter!
            precondition(filter.hasPrefix("lavfi=[") && filter.hasSuffix("]"))
            let names = preset.graph!.split(separator: ",").map { String($0.prefix { $0 != "=" }) }
            precondition(Set(names).isDisjoint(with: file.forbiddenGraphFilters),
                         "no preset touches volume, channel mixing or delay")
        }
        // These methods are extracted verbatim from the real MPV controller by the runner.
        let engine = AudioPresetControllerFixture()
        engine.spdif = nil
        precondition(!engine.setSessionAudioPreset(.dialogue) && engine.calls.isEmpty,
                     "unknown passthrough property fails closed before a native mutation")
        engine.spdif = "ac3,dts"
        precondition(!engine.setSessionAudioPreset(.night) && engine.calls.isEmpty)
        engine.spdif = ""
        engine.loaded = false
        precondition(!engine.setSessionAudioPreset(.night) && engine.calls.isEmpty)
        engine.loaded = true
        engine.startMuted = true
        precondition(!engine.setSessionAudioPreset(.dialogue) && engine.calls.isEmpty, "decorative previews never process audio")
        engine.startMuted = false
        let reduced = AudioPresetControllerFixture()
        reduced.missingFilters = ["alimiter", "acompressor"]
        precondition(reduced.sessionAudioPresetUnavailableReason(for: .dialogue) == nil,
                     "the bundled speech EQ can run without a limiter")
        precondition(reduced.sessionAudioPresetUnavailableReason(for: .night) != nil)
        precondition(reduced.setSessionAudioPreset(.dialogue))
        precondition(reduced.calls.count == 1 && reduced.calls[0][0] == "add")
        let speech = reduced.calls[0][1]
        // Pin the graph exercised with PCM, including its peak headroom and timestamp compensation.
        precondition(speech == "\(label):lavfi=[firequalizer=gain=0.6+0.25*exp(-((f-1800)*(f-1800))/810000):scale=linlin:delay=0.002:accuracy=80:zero_phase=on]")
        precondition(file.forbiddenGraphFilters.allSatisfy { !speech.contains("\($0)=") })
        precondition(!reduced.setSessionAudioPreset(.night) && reduced.calls.count == 1)
        precondition(reduced.setSessionAudioPreset(.dialogue) && reduced.calls.count == 1)
        precondition(reduced.setSessionAudioPreset(.normal) && reduced.calls.last == ["remove", label])
        reduced.calls = []
        reduced.spdif = "ac3"
        precondition(!reduced.setSessionAudioPreset(.dialogue) && reduced.calls.isEmpty)
        reduced.spdif = ""
        reduced.missingFilters.insert("aformat")
        precondition(!reduced.setSessionAudioPreset(.dialogue) && reduced.calls.isEmpty)
        reduced.missingFilters.remove("aformat")
        reduced.statuses = [-1]
        let beforeReject = MPVPlaybackProfileOption.restoreCount
        precondition(!reduced.setSessionAudioPreset(.dialogue) && reduced.sessionAudioPreset.selected == .normal)
        precondition(MPVPlaybackProfileOption.restoreCount == beforeReject + 1)
        for missing in ["equalizer", "alimiter", "acompressor", "abuffer", "abuffersink", "aresample"] {
            engine.missingFilters = [missing, "firequalizer"]
            let blocked: Preset = missing == "acompressor" ? .night : .dialogue
            precondition(engine.sessionAudioPresetUnavailableReason(for: blocked) != nil,
                         "UI must withhold a graph missing \(missing)")
            precondition(!engine.setSessionAudioPreset(blocked) && engine.calls.isEmpty,
                         "missing filters must fail before a native command")
            precondition(engine.sessionAudioPreset.selected == .normal)
            precondition(engine.sessionAudioPresetUnavailableReason(for: .normal) == nil)
            if missing == "alimiter" { precondition(engine.sessionAudioPresetUnavailableReason(for: .night) == nil) }
            if missing == "acompressor" { precondition(engine.sessionAudioPresetUnavailableReason(for: .dialogue) == nil) }
        }
        engine.missingFilters = []
        MPVPlaybackProfileOption.allowsSnapshot = false
        precondition(!engine.setSessionAudioPreset(.night) && engine.calls.isEmpty)
        MPVPlaybackProfileOption.allowsSnapshot = true
        engine.statuses = [0]
        precondition(engine.setSessionAudioPreset(.dialogue))
        precondition(engine.sessionAudioPreset.selected == .dialogue)
        precondition(engine.calls == [["add", "\(label):\(Preset.dialogue.filter!)"]])
        engine.calls = []
        engine.statuses = [0, -1]
        MPVPlaybackProfileOption.restoreStatus = 0
        let restoresBefore = MPVPlaybackProfileOption.restoreCount
        precondition(!engine.setSessionAudioPreset(.night))
        precondition(engine.sessionAudioPreset.selected == .dialogue)
        precondition(MPVPlaybackProfileOption.restoreCount == restoresBefore + 1)
        precondition(MPVPlaybackProfileOption.names.allSatisfy { $0 == "af" })
        engine.calls = []
        engine.statuses = [-1]
        MPVPlaybackProfileOption.restoreStatus = -2
        precondition(!engine.setSessionAudioPreset(.normal))
        precondition(engine.sessionAudioPreset.selected == nil)
        precondition(engine.sessionAudioPresetUnavailableReason(for: .night) == State.unknownState)
        engine.calls = []
        engine.mpv = nil
        precondition(engine.sessionAudioPresetUnavailableReason(for: .night) == State.notReady,
                     "the controller and the shared note say not ready in the same words")
        precondition(!engine.setSessionAudioPreset(.night) && engine.calls.isEmpty)
        savedPresets()
        print("PASS actual session audio policy: fail-closed availability, native acceptance, no stacking, own-label Normal, exact rollback/unknown state, fresh session")
    }

    @MainActor private static func savedPresets() {
        MPVPlaybackProfileOption.restoreStatus = 0
        MPVPlaybackProfileOption.allowsSnapshot = true
        let suite = "audio-presets-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let accountID = UUID(), profile = UUID(), other = UUID()
        let profiles = ProfileStore.shared, sync = VortXSyncManager.shared, core = CoreBridge()
        profiles.activeID = profile
        sync.account = .init(id: accountID.uuidString.lowercased())
        let viewer = PlaybackMutationTarget.native(.init(profileID: profile, credential: .init(scope: .account(accountID))))
        core.viewer = viewer
        var engine = AudioPresetControllerFixture()
        func choices() -> [SavedPlayerAudioPreset.Choice] {
            SavedPlayerAudioPreset.choices(viewer: core.viewer, core: core, defaults: defaults) { engine }
        }
        func item(_ intent: SavedPlayerAudioPreset.Intent) -> SavedPlayerAudioPreset.Choice {
            choices().first { $0.intent == intent }!
        }
        let key = DeviceAudioPresetSlot.audioPresetPrefix + profile.uuidString
        precondition(choices().isEmpty, "no device owner record cannot confer access")
        defaults.set(accountID.uuidString.lowercased(), forKey: DevicePlaybackMemory.ownerKey)
        precondition(!item(.save).enabled && defaults.object(forKey: key) == nil)
        precondition(engine.setSessionAudioPreset(.night))
        let staleSave = item(.save)
        core.revision += 1
        staleSave.perform()
        precondition(defaults.object(forKey: key) == nil)
        let save = item(.save)
        engine.spdif = "ac3"
        save.perform()
        precondition(defaults.object(forKey: key) == nil && !item(.save).enabled)
        engine.spdif = ""
        save.perform()
        precondition(defaults.string(forKey: key) == "night" && engine.calls.count == 1)
        engine = AudioPresetControllerFixture()
        let recall = item(.recall), forget = item(.forget)
        precondition(engine.sessionAudioPreset.selected == .normal && engine.calls.isEmpty && recall.enabled,
                     "reopening the player only offers recall")
        engine.missingFilters = ["acompressor"]
        recall.perform()
        precondition(!item(.recall).enabled && engine.calls.isEmpty && item(.forget).enabled)
        engine.missingFilters = []
        engine.spdif = nil
        recall.perform()
        precondition(!item(.recall).enabled && engine.calls.isEmpty)
        engine.spdif = ""
        engine.loaded = false
        recall.perform()
        engine.loaded = true
        profiles.needsPicker = true
        recall.perform()
        forget.perform()
        profiles.needsPicker = false
        profiles.pinChallenge = .init(id: profile)
        recall.perform()
        profiles.pinChallenge = nil
        profiles.activeID = other
        core.viewer = .native(.init(profileID: other, credential: .init(scope: .account(accountID))))
        precondition(choices().allSatisfy { $0.intent == .save })
        recall.perform()
        forget.perform()
        profiles.activeID = profile
        core.viewer = viewer
        core.revision += 1
        recall.perform()
        forget.perform()
        precondition(engine.calls.isEmpty && defaults.string(forKey: key) == "night",
                     "a held action cannot cross a picker, PIN or A to B to A")
        let oldLoad = item(.recall)
        engine.activeLoadToken = 2
        oldLoad.perform()
        let oldController = item(.recall)
        let replaced = engine
        engine = AudioPresetControllerFixture()
        engine.activeLoadToken = 2
        oldController.perform()
        precondition(replaced.calls.isEmpty && engine.calls.isEmpty)
        engine.statuses = [-1]
        item(.recall).perform()
        precondition(engine.sessionAudioPreset.selected == .normal && defaults.string(forKey: key) == "night")
        item(.recall).perform()
        precondition(engine.sessionAudioPreset.selected == .night && engine.calls.count == 2)
        let staleForget = item(.forget)
        precondition(engine.setSessionAudioPreset(.dialogue))
        item(.save).perform()
        staleForget.perform()
        precondition(defaults.string(forKey: key) == "dialogue", "a stale clear cannot erase a replacement")
        let heldForget = item(.forget)
        defaults.set(DevicePlaybackMemory.signedOutOwner, forKey: DevicePlaybackMemory.ownerKey)
        heldForget.perform()
        precondition(choices().isEmpty && defaults.string(forKey: key) == "dialogue")
        defaults.removeObject(forKey: key)
        core.viewer = .native(.init(profileID: profile, credential: .init(scope: .signedOutDevice)))
        precondition(choices().isEmpty, "the signed-in account has not yet left")
        sync.account = nil
        engine = AudioPresetControllerFixture()
        precondition(engine.setSessionAudioPreset(.dialogue))
        item(.save).perform()
        let before = engine.calls
        precondition(defaults.string(forKey: key) == "dialogue")
        engine.spdif = "ac3"
        item(.forget).perform()
        precondition(defaults.object(forKey: key) == nil && engine.calls == before && engine.sessionAudioPreset.selected == .dialogue,
                     "forget only clears local memory, even after the output changes")
        for invalid in ["normal", "Night", "untrusted filter"] {
            defaults.set(invalid, forKey: key)
            precondition(choices().allSatisfy { $0.intent == .save })
        }
        print("PASS explicit saved audio preset, live output and load guards, viewer boundaries, stale actions and forget")
    }

    /// Today's recipes, byte for byte, are the table's recipes: same presets, order, labels and graphs.
    @MainActor static func recipes(_ file: AudioRecipesFile) {
        typealias Preset = PlayerSessionAudioPreset
        typealias State = PlayerSessionAudioPresetState
        precondition(Preset.allCases.map(\.rawValue) == file.presets.map(\.id), "presets in the table's menu order")
        for (preset, recipe) in zip(Preset.allCases, file.presets) {
            precondition(preset.label == recipe.label, "\(recipe.id) label")
            precondition(preset.graph == recipe.graph, "\(recipe.id) graph")
            precondition(preset.filter == recipe.graph.map { "\(file.filterName)=[\($0)]" }, "\(recipe.id) af entry")
        }
        precondition(State.filterLabel == "@" + file.filterLabel, "the af label this controller owns")
        print("PASS session audio recipes match scripts/tests/fixtures/audio-recipes-v1.json")
    }

    /// A preset row on another player says presets are VortX Player only, then names the player the source is on
    /// as the Player Engine menu names it, and fits on one line of the iPhone, iPad and Mac panel.
    @MainActor static func notes(_ file: AudioRecipesFile) {
        typealias State = PlayerSessionAudioPresetState
        typealias Lane = PlayerSessionAudioLane
        typealias Fit = PresetPanelFit
        precondition(Set(Lane.allCases.map(\.rawValue)) == Set(file.players.apple.keys), "one lane per Apple player")
        for lane in Lane.allCases {
            precondition(lane.playerName == file.players.apple[lane.rawValue], "\(lane.rawValue) menu name")
        }
        precondition(Lane.vortxPlayer.playerName == file.players.presets, "presets run on the VortX Player")
        precondition(State.unavailableNote(on: .vortxPlayer) == State.notReady,
                     "a source routed to the VortX Player before its controller mounts is simply not ready yet")
        precondition(State.unavailableNote(on: nil) == State.otherPlayerNote,
                     "an unknown other player is never given a name it may not have")
        precondition(State.avPlayerUnavailable == State.otherPlayerNote,
                     "the menus' current note is the honest one until they pass their lane")
        for note in Lane.allCases.map({ State.unavailableNote(on: $0) }) + [State.otherPlayerNote] {
            precondition(!note.contains("Dolby Vision"), "no player is called the Dolby Vision player")
        }
        let otherPlayerNotes = Lane.allCases.filter { $0 != .vortxPlayer }.map { State.unavailableNote(on: $0) }
            + [State.otherPlayerNote]
        for lane in Lane.allCases where lane != .vortxPlayer {
            let note = State.unavailableNote(on: lane)
            precondition(note.contains(lane.playerName) && note.contains(file.players.presets), "\(lane.rawValue) note")
        }
        let limit = "\(file.players.presets) only."
        let panelRoom = Fit.room(inPanel: Fit.panelWidth)
        for note in otherPlayerNotes + [State.notReady] {
            let width = Fit.width(note, points: Fit.notePoints)
            precondition(width <= panelRoom,
                         "'\(note)' is \(Int(width)) pt; the 560 pt panel leaves \(Int(panelRoom)) pt, so it would be cut")
        }
        for note in otherPlayerNotes {
            // When a narrow iPhone cuts the note, what is left must still read as a limit, never as a yes.
            precondition(note.hasPrefix(limit + " "), "'\(note)' leads with where presets work")
        }
        let phoneRoom = Fit.room(inPanel: Fit.narrowPhonePanelWidth)
        precondition(Fit.width(limit, points: Fit.notePoints) <= phoneRoom,
                     "'\(limit)' shows whole on the narrowest iPhone in portrait (\(Int(phoneRoom)) pt)")
        precondition(State.unavailableNote(on: .avPlayer) == "VortX Player only. Now playing on AVPlayer.")
        precondition(State.unavailableNote(on: .aetherEngine) == "VortX Player only. Now playing on AetherEngine.")
        precondition(State.otherPlayerNote == "VortX Player only. Now playing on another player.")
        print("PASS session audio notes lead with the VortX Player, name the player the source is on and fit the panel")
    }
}
