import Foundation

/// Production projection, binding validator and local store with synthetic roster documents.
@main @MainActor enum SceneCareRosterTests {
    static func main() {
        var checks = 0
        func check(_ pass: Bool, _ label: String) {
            if !pass { print("FAIL " + label); exit(1) }
            checks += 1
        }
        let path = ProcessInfo.processInfo.environment["SCENE_CARE_FIXTURE"]!
        precondition(path.hasPrefix("/") && path.hasSuffix("/scene-care-defaults"))
        let defaults = UserDefaults(suiteName: path)!
        let first = UUID(), second = UUID()
        defer {
            SceneCareStore.forget(first, defaults: defaults)
            SceneCareStore.forget(second, defaults: defaults)
        }
        func member(_ extra: [String: VortxJSON] = [:], owner: Bool = false) -> VortxJSON {
            var record: [String: VortxJSON] = ["id": .string((owner ? first : second).uuidString),
                                              "owner": .bool(owner), "deleted": .bool(false),
                                              "parental": .object(["kids": .bool(false)]),
                                              "account": .object(["kind": .string("local_only")])]
            for (key, value) in extra { record[key] = value }
            return .object(record)
        }
        func roster(_ other: VortxJSON?, transaction: String? = nil, namespace: String = "account") -> SceneCareRoster {
            var records = [first.uuidString: member(owner: true)]
            records[second.uuidString] = other
            var state: [String: VortxJSON] = ["roster": .object(["profiles": .object(records)])]
            if let transaction {
                let receipt: VortxJSON = .object(["revision": .integer(1), "transactionId": .string(transaction),
                                                "account": .object(["kind": .string("local_only")])])
                let slot: VortxJSON = .object(["activeBinding": receipt])
                state["nativeSync"] = .object(["scope": .string(namespace), "ownerProfileId": .string(first.uuidString),
                                                "accountSlots": .object([second.uuidString: slot])])
            }
            return SceneCareRoster(ids: Set([first, second]), state: .object(state), namespace: namespace,
                                   ownerProfileID: first.uuidString)!
        }
        let clean = roster(member())
        let tombstones = Set([second.uuidString])
        check(clean.stamp(for: second, deleted: tombstones) == nil, "deletion precedes refreshed roster")
        check(clean.stamp(for: first, deleted: tombstones) == clean.stamps[first], "other viewer keeps access")
        let one = SceneCareStore(profile: first, stamp: clean.stamps[first]!, defaults: defaults)
        let two = SceneCareStore(profile: second, stamp: clean.stamps[second]!, defaults: defaults)
        let title = SceneCareTitle(type: "movie", library: "show", video: "one", season: nil, episode: nil,
                                   release: "cut", duration: 300)!
        var rules = SceneCareSettings()
        rules.addWord("test")
        rules.maskWords = true
        check(one.write(rules, title: title, replacing: .init()), "save owner")
        for disallowed in [nil, member(["pin": .string("private")]), member(["locked": .bool(true)]),
                           member(["parental": .object(["kids": .bool(true)])]),
                           member(["parental": .object(["kids": .bool(false), "maturityCeiling": .integer(13)])]),
                           member(["parental": .object(["kids": .bool(false), "locked": .bool(true)])]),
                           member(["parental": .object([:])]), member(["deleted": .bool(true)]),
                           member(["account": .object(["kind": .string("pending_own")])])] {
            check(two.write(rules, title: title, replacing: .init()), "save secondary")
            let invalid = roster(disallowed)
            check(invalid.stamps[second] == nil, "missing or restricted record")
            invalid.prune(defaults: defaults)
            check(two.read(title) == .init() && one.read(title) == rules, "retire only affected profile")
        }
        check(two.write(rules, title: title, replacing: .init()), "save again")
        clean.prune(defaults: defaults)
        check(two.read(title) == rules, "unchanged roster survives")
        let rebound = roster(member(), transaction: "new-binding")
        check(rebound.stamps[second] != clean.stamps[second], "binding replacement")
        rebound.prune(defaults: defaults)
        check(two.read(title) == .init() && one.read(title) == rules, "inactive rebind cannot resurrect old edits")
        check(roster(member(), namespace: "other-account").stamps[first] != clean.stamps[first], "different account")
        func shared(_ parent: VortxJSON?, transaction: String? = nil, pointsTo: UUID? = nil,
                    syncOwner: UUID? = nil, scope: String = "synthetic") -> SceneCareRoster? {
            let account: VortxJSON = .object(["kind": .string("shared"), "value": .string((pointsTo ?? first).uuidString)])
            var records = [second.uuidString: member(["account": account])]
            records[first.uuidString] = parent
            var state: [String: VortxJSON] = ["roster": .object(["profiles": .object(records)])]
            if let transaction {
                let receipt: VortxJSON = .object(["revision": .integer(1), "transactionId": .string(transaction),
                                                "account": .object(["kind": .string("local_only")])])
                let slot: VortxJSON = .object(["activeBinding": receipt])
                state["nativeSync"] = .object(["scope": .string(scope), "ownerProfileId": .string((syncOwner ?? first).uuidString),
                                                "accountSlots": .object([first.uuidString: slot])])
            }
            return SceneCareRoster(ids: Set([first, second]), state: .object(state), namespace: "synthetic",
                                   ownerProfileID: first.uuidString)
        }
        let parent = member(owner: true)
        let sharedStamp = shared(parent)?.stamps[second]
        check(sharedStamp != nil, "valid shared profile")
        check(shared(parent, transaction: "new-parent")?.stamps[second] != sharedStamp, "shared parent transaction replacement")
        check(shared(parent, pointsTo: second)?.stamps[second] == nil, "self reference")
        check(shared(parent, pointsTo: UUID())?.stamps[second] == nil, "different parent")
        check(shared(parent, transaction: "slot", syncOwner: second) == nil, "wrong native owner")
        check(shared(parent, transaction: "slot", scope: "other") == nil, "wrong native scope")
        let own: VortxJSON = .object(["kind": .string("own"), "value": .string("synthetic")])
        check(shared(member(["account": own], owner: true), transaction: "slot")?.stamps[second] == nil, "contradictory receipt")
        check(roster(member(["name": .string("Cosmetic")])) == clean, "cosmetic change")
        check(roster(member(["deleted": .bool(true)])).deleted == [second], "confirmed deletion")
        check(roster(nil).deleted.isEmpty, "absence is not a deletion")
        for parent in [nil, member(["deleted": .bool(true)], owner: true),
                       member(["account": .object(["kind": .string("pending_own")])], owner: true),
                       member(["parental": .object(["kids": .bool(true)])], owner: true),
                       member(["parental": .object(["kids": .bool(false), "maturityCeiling": .integer(13)])], owner: true),
                       member(["pin": .string("restricted")], owner: true), member(["locked": .bool(true)], owner: true),
                       member(["owner": .bool(false)], owner: true), member(["id": .string(second.uuidString)], owner: true)] {
            check(shared(parent)?.stamps[second] == nil, "shared profile needs a genuine, unrestricted parent")
        }
        print("PASS \(checks) scene roster checks")
    }
}
