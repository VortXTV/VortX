// Compile with the production app/SourcesShared/AddonManifestResources.swift (Foundation only). Android runs
// the same test-fixtures/addon-manifest-resources.json in AddonManifestResourcesTest.kt, so both platforms
// recognise player and library resources the same way and both leave them alone.
import Foundation

private func repositoryRoot() -> URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
}

@main
private enum AddonManifestResourcesTests {
    static func main() throws {
        var failures = 0
        var checks = 0
        func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
            checks += 1
            if condition() { print("PASS: \(message)") } else { failures += 1; print("FAIL: \(message)") }
        }

        let data = try Data(contentsOf: repositoryRoot().appendingPathComponent("test-fixtures/addon-manifest-resources.json"))
        let fixture = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        expect(fixture["version"] as? Int == 1, "fixture schema is version 1")
        expect(AddonManifestResources.actedOn.map(\.rawValue) == fixture["actedOn"] as? [String],
               "VortX acts on the same resources on every platform")
        expect(!AddonManifestResources.actedOn.contains(.player) && !AddonManifestResources.actedOn.contains(.library),
               "player and library are recognised, never acted on")

        for vector in fixture["cases"] as? [[String: Any]] ?? [] {
            let name = vector["name"] as? String ?? "?"
            let manifest = try JSONSerialization.data(withJSONObject: vector["manifest"] ?? [:])
            let summary = AddonManifestResources.summary(manifestJSON: manifest)
            let expected = (vector["expected"] as? [[String: Any]] ?? []).map { row in
                AddonDeclaredResource(name: row["name"] as? String ?? "",
                                      kind: (row["kind"] as? String).flatMap(AddonResourceKind.init(rawValue:)),
                                      types: row["types"] as? [String] ?? [],
                                      idPrefixes: row["idPrefixes"] as? [String] ?? [])
            }
            expect(summary.resources == expected, "\(name): resources in order")
            expect(summary.declaresPlayer == vector["declaresPlayer"] as? Bool, "\(name): player")
            expect(summary.declaresLibrary == vector["declaresLibrary"] as? Bool, "\(name): library")
            expect(summary.unknownNames == vector["unknown"] as? [String], "\(name): unknown names kept as they are")
            expect(summary.actedOnNames == vector["actedOn"] as? [String], "\(name): resources VortX calls")

            // The same entries decoded through Codable (the path the manifest models use) agree.
            let names = (try? JSONDecoder().decode(ResourceProbe.self, from: manifest))?.resources?.compactMap(\.self) ?? []
            expect(AddonManifestResources.summary(declared: names) == summary, "\(name): decoded entries agree")
        }

        let broken = AddonManifestResources.summary(manifestJSON: Data("not json".utf8))
        expect(broken.resources.isEmpty && !broken.declaresPlayer, "an unreadable manifest declares nothing")

        print("\(checks - failures)/\(checks) checks passed")
        if failures > 0 { exit(1) }
    }
}

/// Mirrors how the manifest models decode `resources`, one tolerant entry at a time.
private struct ResourceProbe: Decodable {
    let resources: [AddonDeclaredResource?]?

    private enum CodingKeys: String, CodingKey { case resources }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard var list = try? container.nestedUnkeyedContainer(forKey: .resources) else { resources = nil; return }
        var out: [AddonDeclaredResource?] = []
        while !list.isAtEnd {
            out.append(try list.decode(AddonResourceEntry.self).resource)
        }
        resources = out
    }
}
