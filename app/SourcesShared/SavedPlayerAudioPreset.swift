import Foundation

/// The saved slot remembers a choice of recipe only. The current controller
/// still owns every native change, including refusal, rollback and reset.
@MainActor enum SavedPlayerAudioPreset {
    enum Intent: String { case save, recall, forget }

    struct Choice {
        let intent: Intent
        let label: String
        let detail: String
        let enabled: Bool
        let perform: () -> Void
    }

    static func slot(viewer: PlaybackMutationTarget, core: CoreBridge, defaults: UserDefaults) -> String? {
        let profiles = ProfileStore.shared
        guard case .native(let binding?) = viewer, viewer.stillOwnsCurrentContext(core: core),
              !profiles.needsPicker, profiles.pickerPresentation().pinChallenge == nil,
              profiles.activeID == binding.profileID, profiles.active?.id == binding.profileID else { return nil }
        let sync = VortXSyncManager.shared
        let account: UUID?
        switch binding.credential.scope {
        case .signedOutDevice:
            guard !sync.isSignedIn, sync.account == nil else { return nil }
            account = nil
        case .account(let id):
            guard sync.isSignedIn, sync.account?.id == id.uuidString.lowercased() else { return nil }
            account = id
        }
        return DeviceAudioPresetSlot.key(profile: binding.profileID, account: account, defaults: defaults)
    }

    /// The panel caches its rows. Keep the original controller, physical load,
    /// profile epoch and saved value as requirements for the eventual tap.
    static func choices(viewer: PlaybackMutationTarget, core: CoreBridge, defaults: UserDefaults = .standard,
                        onRecall: (() -> Void)? = nil, controller: @escaping () -> MPVMetalViewController?) -> [Choice] {
        guard let engine = controller(), let load = engine.activeLoadToken,
              let owner = core.captureNativeNavigationTarget(),
              let key = slot(viewer: viewer, core: core, defaults: defaults) else { return [] }
        let raw = defaults.object(forKey: key) as? String
        let saved = raw.flatMap(PlayerSessionAudioPreset.init(rawValue:))
        let selected = engine.sessionAudioPreset.selected

        func choice(_ intent: Intent, _ label: String, _ preset: PlayerSessionAudioPreset,
                    unavailable: String? = nil) -> Choice {
            let name = String(localized: LocalizedStringResource(stringLiteral: preset.label))
            let detail = unavailable.map { String(localized: LocalizedStringResource(stringLiteral: $0)) } ?? name
            return Choice(intent: intent, label: label, detail: detail, enabled: unavailable == nil) { [weak engine] in
                guard unavailable == nil, let engine, controller() === engine, engine.activeLoadToken == load,
                      core.nativeNavigationTargetIsCurrent(owner),
                      slot(viewer: viewer, core: core, defaults: defaults) == key,
                      defaults.object(forKey: key) as? String == raw else { return }
                if intent == .forget {
                    defaults.removeObject(forKey: key)
                    return
                }
                guard preset != .normal, engine.sessionAudioPreset.selected == selected,
                      engine.sessionAudioPresetUnavailableReason(for: preset) == nil else { return }
                if intent == .save {
                    defaults.set(preset.rawValue, forKey: key)
                } else {
                    if engine.setSessionAudioPreset(preset) { onRecall?() }
                }
            }
        }

        var rows: [Choice] = []
        if let selected, selected != .normal, selected != saved {
            let save = saved == nil || saved == .normal ? String(localized: "Save preset") : String(localized: "Replace saved preset")
            rows.append(choice(.save, save, selected, unavailable: engine.sessionAudioPresetUnavailableReason(for: selected)))
        } else if saved == nil || saved == .normal {
            rows.append(choice(.save, String(localized: "Save preset"), .normal,
                               unavailable: "Choose Dialogue or Night"))
        }
        if let saved, saved != .normal {
            rows.append(choice(.recall, String(localized: "Recall preset"), saved,
                               unavailable: engine.sessionAudioPresetUnavailableReason(for: saved)))
            rows.append(choice(.forget, String(localized: "Forget preset"), saved))
        }
        return rows
    }
}
