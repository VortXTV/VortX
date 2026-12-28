import Foundation

@main @MainActor enum CaptionReadingOwnerTests {
    static func main() {
        let defaults = Values(suiteName: nil)!
        let store = RecommendationFeedback(defaults: defaults)
        let profiles = ProfileStore.shared, sync = VortXSyncManager.shared, core = CoreBridge.shared
        let account = UUID(), first = UUID(), second = UUID()
        let owner = account.uuidString.lowercased()
        sync.account = .init(id: owner)
        defaults.set(owner, forKey: DevicePlaybackMemory.ownerKey)
        profiles.profiles = [UserProfile(id: first), UserProfile(id: second)]
        let word = CaptionReading.Word(han: "你好", pinyin: "nǐhǎo")
        func open(_ profile: UUID, _ binding: String) -> CaptionGlossary {
            profiles.activeID = profile
            core.current = .native(.init(profileID: profile, credential: .init(scope: .account(account))))
            store.install(target: core.current, binding: binding)
            return CaptionGlossary(key: store.readingKey(for: core.current)!, owner: owner)
        }
        store.reconcile(retaining: [first, second])
        let a = open(first, "slot:first")
        precondition(a.key.hasPrefix("vortx.local.readingGlossary.v1." + first.uuidString + "."))
        precondition(a.set(word, saved: true, in: defaults) == [word])
        let former = core.current
        let b = open(second, "slot:second")
        precondition(store.readingKey(for: former) == nil)
        precondition(b.words(in: defaults) == [] && b.set(word, saved: true, in: defaults) == [word])
        precondition(open(first, "slot:first").words(in: defaults) == [word])
        let rebound = open(first, "slot:changed")
        precondition(a.key != rebound.key && rebound.words(in: defaults) == [])
        precondition(defaults.data(forKey: a.key) == nil)
        precondition(open(first, "slot:first").words(in: defaults) == [])
        store.reconcile(retaining: [first])
        precondition(defaults.data(forKey: b.key) == nil)
        precondition(open(second, "slot:second").words(in: defaults) == [])
        profiles.profiles[1].pin = "set"
        precondition(store.readingKey(for: core.current) == nil)
        profiles.profiles[1].pin = nil
        profiles.profiles[1].isKids = true
        precondition(store.readingKey(for: core.current) == nil)
        profiles.profiles[1].isKids = false
        sync.accountRestoreState = .restoring
        precondition(store.readingKey(for: core.current) == nil)
        sync.accountRestoreState = .ready
        sync.accountReconnectRequired = true
        precondition(store.readingKey(for: core.current) == nil)
        sync.accountReconnectRequired = false
        sync.nativeOwnAccountResyncUnavailable = [second]
        precondition(store.readingKey(for: core.current) == nil)
        sync.nativeOwnAccountResyncUnavailable = []
        precondition(store.readingKey(for: core.current) != nil)
        defaults.writable = false
        precondition(b.set(word, saved: true, in: defaults) == nil)
        print("PASS 17 acknowledged owner, restore and roster checks")
    }
}
