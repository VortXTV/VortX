import Foundation

enum PlaybackMutationTarget: Equatable {
    case active(String)
}

@MainActor final class CoreBridge {
    var current = PlaybackMutationTarget.active("one")
    var epoch = 1
    typealias NativeNavigationTarget = Int
    func captureNativeNavigationTarget() -> Int? { epoch }
    func nativeNavigationTargetIsCurrent(_ owner: Int) -> Bool { owner == epoch }
}

@MainActor enum SavedPlayerAudioPreset {
    static func slot(viewer: PlaybackMutationTarget, core: CoreBridge, defaults: UserDefaults) -> String? {
        guard case let .active(id) = viewer, viewer == core.current else { return nil }
        return "fixture." + id
    }
}

@MainActor final class ProfileStore {
    static let shared = ProfileStore()
    struct Profile { var isKids = false }
    var active: Profile? = .init()
}

@main @MainActor
private enum PlayerSoundProfileTests {
    static func main() {
        let suite = "PlayerSound-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let core = CoreBridge()
        func profile() -> PlayerSoundProfile {
            PlayerSoundProfile(viewer: core.current, core: core, defaults: defaults)!
        }
        let initial = profile()
        var edit = initial.preferences
        edit.enabled = true
        edit.ceiling = 40
        edit.decode = [.dts]
        precondition(initial.save(edit))
        precondition(profile().preferences == edit && !initial.save(.init()))
        print("PASS  private settings slot and stale edit rejection")
        let held = profile()
        core.current = .active("two")
        precondition(profile().preferences == PlayerSoundPreferences() && !held.save(.init()))
        core.current = .active("one")
        core.epoch += 1
        precondition(!held.save(.init()) && profile().preferences == edit)
        print("PASS  other viewer and same viewer after a navigation epoch")
        let preview = profile()
        precondition(preview.previewVolume(100) == 40 && preview.previewVolume(10) == 10)
        precondition(preview.previewVolume(0) == nil && preview.previewVolume(.nan) == nil)
        core.current = .active("two")
        precondition(preview.previewVolume(100) == nil)
        core.current = .active("one")
        core.epoch += 1
        precondition(preview.previewVolume(100) == nil)
        print("PASS  preview cap and stale owner rejection at reveal and retry")
        let beforeKids = profile()
        precondition(beforeKids.outputDelaySlot != nil)
        ProfileStore.shared.active?.isKids = true
        precondition(!beforeKids.save(.init()) && !profile().canEdit)
        precondition(beforeKids.outputDelaySlot == nil && profile().outputDelaySlot == nil, "a child hears only the shared speaker delay")
        print("PASS  kids cannot raise the limit or change receiver policy")
        ProfileStore.shared.active?.isKids = false
        let opening = PlayerSoundOpening(viewer: core.current, core: core, level: 100, muted: true,
                                         privateSession: true, defaults: defaults)
        precondition(opening.level == 40 && opening.muted && !opening.preferences.enabled && opening.preferences.decode.isEmpty)
        precondition(!opening.allowsReceiverRequests, "a private session cannot enable an unfiltered receiver request")
        let normal = PlayerSoundOpening(viewer: core.current, core: core, level: 30, muted: false,
                                        privateSession: false, defaults: defaults)
        precondition(normal.level == 30 && !normal.muted && normal.preferences == edit && normal.allowsReceiverRequests)
        print("PASS  launch clamps before playback, private sessions retain only the safety cap")
        let keys = defaults.persistentDomain(forName: suite)?.keys.map { $0 } ?? []
        precondition(keys.count == 1 && keys[0].hasPrefix("fixture.one."))
        let data = defaults.data(forKey: keys[0])!
        let fields = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
        precondition(Set(fields.keys) == ["start", "end", "enabled", "ceiling", "decode"])
        print("PASS  no media data, no private writes, automatic existing purge prefix")
    }
}
