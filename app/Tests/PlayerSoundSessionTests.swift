import Foundation

@MainActor final class PlayerSoundProfile {
    var canEdit = true
    var current = true
    var preferences = PlayerSoundPreferences()
    var refusesSave = false
    func save(_ next: PlayerSoundPreferences) -> Bool {
        guard !refusesSave, canEdit, current else { return false }
        preferences = next
        return true
    }
}

enum AudioOutputMode { case auto, passthrough }

@MainActor final class MPVMetalViewController {
    var activeLoadToken: Int? = 10
    var sessionAudioPreset = PlayerSessionAudioPresetState()
    var soundMode = AudioOutputMode.auto
    var offersBitstream = false
    var exclusiveSoundOutput = false
    var customSoundOutput = false
    var soundRequestFailed = false
    var volumeWriteFailed = false
    var soundRoute = PlayerSoundRoute.decoded
    var acceptsCodecChange = true
    var requests = 0
    var decoded = Set<PlayerSoundCodec>()
    var commands: [PlayerSessionAudioPreset] = []
    func setSoundExceptions(_ preferences: PlayerSoundPreferences) -> Bool {
        requests += 1
        guard acceptsCodecChange, preferences.codecs.isEmpty || sessionAudioPreset.selected == .normal else { return false }
        decoded = preferences.decode
        return true
    }
    func refreshBitstreamPolicy() {}
    func sessionAudioPresetUnavailableReason(for preset: PlayerSessionAudioPreset) -> String? {
        soundRoute == .decoded ? nil : "No PCM"
    }
    func setSessionAudioPreset(_ preset: PlayerSessionAudioPreset) -> Bool {
        commands.append(preset)
        return sessionAudioPreset.apply(preset, unavailableReason: nil, command: { _ in 0 }, restore: { 0 })
    }
}

@main @MainActor
private enum PlayerSoundSessionTests {
    static func main() {
        let profile = PlayerSoundProfile()
        profile.preferences.enabled = true
        let engine = MPVMetalViewController()
        let session = PlayerSoundSession()
        var current = true
        let midnight = Calendar.current.startOfDay(for: Date())
        func refresh(_ id: String = "first") {
            session.refresh(engine: engine, profile: profile, session: id, date: midnight)
        }
        func rows(_ target: MPVMetalViewController? = engine, _ slot: PlayerSoundProfile? = profile) -> [PlayerSoundSession.Row] {
            session.rows(engine: target, profile: slot, session: "first", current: { current }, refresh: { refresh() })
        }
        engine.soundRoute = .unknown
        refresh()
        engine.soundRoute = .decoded
        engine.exclusiveSoundOutput = true
        refresh()
        precondition(engine.commands.isEmpty)
        engine.exclusiveSoundOutput = false
        refresh()
        precondition(engine.commands == [.night])
        engine.soundRoute = .bitstream
        refresh()
        precondition(engine.commands == [.night, .normal])
        engine.soundRoute = .decoded
        refresh()
        precondition(engine.commands == [.night, .normal, .night])
        print("PASS  route loss, exclusive output, decoded return")
        session.override(session: "first")
        _ = engine.setSessionAudioPreset(.normal)
        refresh()
        let resume = rows().first { $0.id == "resume" }!
        current = false
        resume.perform()
        precondition(engine.commands.last == .normal)
        current = true
        rows().first { $0.id == "resume" }!.perform()
        precondition(engine.commands.last == .night)
        precondition(rows(nil).allSatisfy(\.status) && rows(engine, nil).allSatisfy(\.status))
        engine.volumeWriteFailed = true
        precondition(rows().contains { $0.id == "volumeFailure" && $0.status })
        engine.volumeWriteFailed = false
        print("PASS  resume ownership, system-managed output, private menu and volume error")
        engine.soundMode = .passthrough
        engine.offersBitstream = true
        refresh()
        let old = rows().first { $0.id == "codec.dts" }!
        engine.activeLoadToken = 11
        old.perform()
        precondition(engine.decoded.isEmpty && profile.preferences.decode.isEmpty)
        profile.refusesSave = true
        rows().first { $0.id == "codec.dts" }!.perform()
        precondition(engine.decoded.isEmpty && profile.preferences.decode.isEmpty)
        profile.refusesSave = false
        engine.acceptsCodecChange = false
        rows().first { $0.id == "codec.dts" }!.perform()
        precondition(profile.preferences.decode.isEmpty)
        engine.acceptsCodecChange = true
        rows().first { $0.id == "codec.dts" }!.perform()
        precondition(engine.decoded == [.dts] && profile.preferences.decode == [.dts])
        profile.preferences.decode = Set(PlayerSoundCodec.allCases)
        engine.decoded = profile.preferences.decode
        refresh()
        precondition(engine.commands.last == .night)
        rows().first { $0.id == "codec.dts" }!.perform()
        precondition(engine.commands.last == .normal && !engine.decoded.contains(.dts),
                     "an explicit request can leave scheduled DSP and re-enable receiver audio")
        engine.offersBitstream = false
        precondition(!rows().contains { $0.id.hasPrefix("codec.") })
        print("PASS  stale load, storage rollback, native refusal, applied codec exception, route gating")
    }
}
