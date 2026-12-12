// Compile with the production CatalogPreferences.swift under -D PORTRAIT_ADAPTIVE_LAYOUT_CONTRACT_ONLY
// (its Foundation-only contracts). Android reads the same test-fixtures/catalog-key.json in
// CatalogKeyFixtureTest.kt, so both platforms name, hide and order Home catalogs identically.
import Foundation

private struct Fixture: Decodable {
    let version: Int
    let separator: String
    let keys: [KeyCase]
    let owners: [OwnerCase]
    let layouts: [LayoutCase]
    let groupByAddon: [GroupCase]

    struct KeyCase: Decodable { let name, base, type, id, key: String }
    struct OwnerCase: Decodable { let name: String; let bases: [String]; let key: String; let owner: Int? }
    struct LayoutCase: Decodable { let name: String; let rows, hidden, order, expected: [String] }
    struct GroupCase: Decodable { let name: String; let bases, keys, expected: [String] }
}

private func repositoryRoot() -> URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
}

@main
private enum CatalogKeyFixtureTests {
    static func main() throws {
        var failures = 0
        var checks = 0
        func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
            checks += 1
            if condition() { print("PASS: \(message)") } else { failures += 1; print("FAIL: \(message)") }
        }

        let root = repositoryRoot()
        let fixture = try JSONDecoder().decode(Fixture.self,
            from: Data(contentsOf: root.appendingPathComponent("test-fixtures/catalog-key.json")))
        expect(fixture.version == 1, "fixture schema is version 1")
        expect(fixture.separator == CatalogLayoutKey.separator, "fixture separator is the shared separator")

        for item in fixture.keys {
            expect(CatalogLayoutKey.make(base: item.base, type: item.type, id: item.id) == item.key, "key: \(item.name)")
        }
        expect(Set(fixture.keys.map(\.key)).count == fixture.keys.count,
               "keys from different add-ons, types and letter case never collide")

        for item in fixture.owners {
            expect(CatalogLayoutKey.ownerIndex(of: item.key, bases: item.bases) == item.owner, "owner: \(item.name)")
        }
        for item in fixture.layouts {
            let arranged = CatalogLayoutContract.arranged(item.rows, hidden: Set(item.hidden),
                                                          order: CatalogOrderSnapshot(item.order))
            expect(arranged == item.expected, "layout: \(item.name)")
        }
        for item in fixture.groupByAddon {
            expect(CatalogLayoutContract.groupedByAddon(item.keys, bases: item.bases) == item.expected,
                   "group by add-on: \(item.name)")
        }

        // The live board builder and the catalog list still use the shared format. CoreBridge cannot be
        // compiled on its own, so pin its key builder and its hide-then-rank rule by source.
        let bridge = try String(contentsOf: root.appendingPathComponent("app/SourcesShared/CoreBridge.swift"), encoding: .utf8)
        expect(bridge.contains("""
            private static func catalogKey(base: String, type: String, id: String) -> String {
                    "\\(base)|\\(type)|\\(id)"
                }
            """), "CoreBridge.catalogKey builds base|type|id with no normalising")
        expect(bridge.contains("guard !preferences.hidden.contains(key) else { continue }"),
               "the Home board drops hidden keys before ranking")
        expect(bridge.contains("return left != right ? left < right : lhs.offset < rhs.offset"),
               "the Home board ranks saved keys first and keeps the add-on order for the rest")

        // The editor's group action must not split a key on its first separator.
        let preferences = try String(contentsOf: root.appendingPathComponent("app/SourcesShared/CatalogPreferences.swift"),
                                     encoding: .utf8)
        expect(!preferences.contains("components(separatedBy: \"|\").first"),
               "group by add-on order matches whole transport URLs")
        expect(preferences.contains("CatalogLayoutContract.groupedByAddon("),
               "the catalog editor groups through the shared contract")

        // Copying another profile's layout writes only the two existing synced fields. A profile that never
        // saved a layout copies as the add-on order with nothing hidden.
        let copied = CatalogLayoutContract.copiedLayout(hidden: ["b", "a", "b"], order: ["c", "a", "c"])
        expect(copied.hidden == ["b", "a"] && copied.order == ["c", "a"], "a copied layout drops repeated keys, first copy wins")
        let blank = CatalogLayoutContract.copiedLayout(hidden: nil, order: nil)
        expect(blank.hidden.isEmpty && blank.order.isEmpty, "a profile with no saved layout copies as the add-on order")

        // Reset and copy live in the shared editor on every Apple platform and write the existing fields once.
        expect(preferences.contains("layoutChip(\"Reset to add-on order\""), "the editor offers Reset to add-on order")
        expect(preferences.contains("layoutChip(\"Copy layout from another profile\""), "the editor offers Copy layout from another profile")
        expect(preferences.contains("prefs.reorder([])"), "reset clears only the saved order")
        expect(preferences.contains("guard profileStore.active?.isKids != true else { return [] }"),
               "a Kids profile is never offered another profile's layout")
        expect(preferences.contains("""
            ProfileDiscoveryPreferencesStore.setHiddenCatalogs(hidden)
                    ProfileDiscoveryPreferencesStore.setCatalogOrder(order)
                    ProfileStore.shared.captureDiscovery()
            """), "a copied layout writes hidden and order together and captures the profile once")

        print("\(checks - failures)/\(checks) checks passed")
        if failures > 0 { exit(1) }
    }
}
