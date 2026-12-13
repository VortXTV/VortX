import Foundation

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
        print("PASS actual session audio policy: fail-closed availability, native acceptance, no stacking, own-label Normal, exact rollback/unknown state, fresh session")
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

    /// A preset row on another player names the player the source is on, as the Player Engine menu names it.
    @MainActor static func notes(_ file: AudioRecipesFile) {
        typealias State = PlayerSessionAudioPresetState
        typealias Lane = PlayerSessionAudioLane
        precondition(Set(Lane.allCases.map(\.rawValue)) == Set(file.players.apple.keys), "one lane per Apple player")
        for lane in Lane.allCases {
            precondition(lane.playerName == file.players.apple[lane.rawValue], "\(lane.rawValue) menu name")
        }
        precondition(Lane.vortxPlayer.playerName == file.players.presets, "presets run on the VortX Player")
        precondition(State.unavailableNote(on: .avPlayer)
            == "Audio presets work on the VortX Player. This source is playing on AVPlayer.")
        precondition(State.unavailableNote(on: .aetherEngine)
            == "Audio presets work on the VortX Player. This source is playing on AetherEngine.")
        precondition(State.unavailableNote(on: .vortxPlayer) == State.notReady,
                     "a source routed to the VortX Player before its controller mounts is simply not ready yet")
        precondition(State.unavailableNote(on: nil) == State.otherPlayerNote,
                     "an unknown other player is never given a name it may not have")
        precondition(State.avPlayerUnavailable == State.otherPlayerNote,
                     "the menus' current note is the honest one until they pass their lane")
        for note in Lane.allCases.map({ State.unavailableNote(on: $0) }) + [State.otherPlayerNote] {
            precondition(!note.contains("Dolby Vision"), "no player is called the Dolby Vision player")
        }
        for lane in Lane.allCases where lane != .vortxPlayer {
            let note = State.unavailableNote(on: lane)
            precondition(note.contains(lane.playerName) && note.contains(file.players.presets), "\(lane.rawValue) note")
        }
        print("PASS session audio notes name the player the source is on")
    }
}
