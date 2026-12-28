import Foundation

/// One session per mounted player screen. The caller rechecks media admission,
/// including Cast and any uncommitted replacement, before ticking or accepting a tap.
@MainActor final class PlayerSoundSession {
    struct Row {
        let id: String
        let label: String
        var detail = ""
        var status = false
        var perform: () -> Void = {}
    }

    private var schedule = PlayerNightSchedule()
    private var failedEdit = false

    func override(session: String) { schedule.override(session: session) }

    func refresh(engine: MPVMetalViewController, profile: PlayerSoundProfile, session: String,
                 date: Date = Date()) {
        guard profile.current, profile.canEdit, engine.activeLoadToken != nil else { return }
        let settings = profile.preferences
        let wantsBitstream = engine.soundMode == .passthrough && engine.offersBitstream && !settings.codecs.isEmpty
        if settings.enabled || schedule.ownsNight {
            let available = !wantsBitstream && !engine.exclusiveSoundOutput && engine.soundRoute == .decoded
                && engine.sessionAudioPresetUnavailableReason(for: .night) == nil
            schedule.reconcile(session: session, active: settings.includes(date: date), available: available,
                               selected: engine.sessionAudioPreset.selected) {
                engine.setSessionAudioPreset($0)
            }
        }
        engine.refreshBitstreamPolicy()
    }

    func rows(engine: MPVMetalViewController?, profile: PlayerSoundProfile?, session: String,
              current: @escaping () -> Bool, refresh: @escaping () -> Void) -> [Row] {
        let output: String
        switch engine?.soundRoute {
        case .decoded: output = String(localized: "Decoded PCM to the system. Receiver format unknown.")
        case .bitstream: output = String(localized: "Bitstream to the system. Check the receiver for format and volume.")
        case .unknown: output = String(localized: "The player hasn’t confirmed an audio format.")
        case nil: output = String(localized: "The system manages this audio route.")
        }
        var rows = [Row(id: "route", label: output, status: true)]
        if engine?.volumeWriteFailed == true {
            rows.append(Row(id: "volumeFailure", label: String(localized: "Player volume couldn’t be applied. Retry and unmute."), status: true))
        }
        guard let profile, profile.current, profile.canEdit else { return rows }
        let settings = profile.preferences
        rows.append(Row(id: "limit", label: String(localized: "Player volume limit") + " · \(settings.ceiling)%", status: true))
        guard let engine, let load = engine.activeLoadToken else { return rows }
        func accepts(_ engine: MPVMetalViewController) -> Bool {
            current() && engine.activeLoadToken == load && profile.current && profile.canEdit
        }
        if settings.enabled {
            let times = String(format: "%02d:%02d – %02d:%02d", settings.start / 60, settings.start % 60,
                               settings.end / 60, settings.end % 60)
            if schedule.isOverridden(session: session) {
                rows.append(Row(id: "resume", label: String(localized: "Resume Night schedule"), detail: times) { [weak self, weak engine] in
                    guard let engine, accepts(engine), let self else { return }
                    schedule.resume()
                    refresh()
                })
            } else {
                let title: String
                if schedule.ownsNight { title = String(localized: "Scheduled Night is active") }
                else if settings.includes() { title = String(localized: "Night unavailable on this output") }
                else { title = String(localized: "Night schedule") }
                rows.append(Row(id: "window", label: title + " · " + times, status: true))
            }
        }
        if failedEdit || engine.soundRequestFailed {
            rows.append(Row(id: "failure", label: String(localized: "Audio output change failed. Check the route and try again."), status: true))
        }
        guard engine.soundMode == .passthrough, engine.offersBitstream, !engine.customSoundOutput else { return rows }
        rows.append(Row(id: "exceptions", label: String(localized: "Choose which formats VortX should decode."), status: true))
        for codec in PlayerSoundCodec.allCases {
            let decoded = settings.decode.contains(codec)
            let detail = decoded ? String(localized: "Decode") : String(localized: "Request passthrough")
            rows.append(Row(id: "codec." + codec.rawValue, label: codec.name, detail: detail) { [weak self, weak engine] in
                guard let engine, accepts(engine), let self, engine.soundMode == .passthrough, engine.offersBitstream,
                      !engine.customSoundOutput else { return }
                var next = settings
                if decoded { next.decode.remove(codec) } else { next.decode.insert(codec) }
                failedEdit = true
                // A receiver request can replace our scheduled filter, never a manual choice.
                let retireNight = schedule.ownsNight && !next.codecs.isEmpty
                if retireNight, !engine.setSessionAudioPreset(.normal) { return }
                defer { if retireNight || !failedEdit { refresh() } }
                guard engine.setSoundExceptions(next) else { return }
                guard profile.save(next) else {
                    _ = engine.setSoundExceptions(settings)
                    return
                }
                failedEdit = false
            })
        }
        return rows
    }
}
