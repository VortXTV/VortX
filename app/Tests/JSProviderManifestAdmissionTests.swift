// Standalone with JSProviderURLPolicy.swift and JSProviderManifest.swift. No request is sent.
import Foundation

@main
private enum JSProviderManifestAdmissionTests {
    static func main() throws {
        let url = URL(string: "https://fixtures.example/group/manifest.json")!
        var failures = 0
        func expect(_ condition: Bool, _ label: String) {
            if !condition { failures += 1; print("FAIL \(label)") }
        }
        func admitted(_ fields: [String: Any]) throws -> JSProviderManifest.Entry? {
            let base: [String: Any] = ["id": "fixture", "filename": "scripts/a.js", "sha256": String(repeating: "0", count: 64)]
            let data = try JSONSerialization.data(withJSONObject: base.merging(fields) { _, new in new })
            guard let entry = try? JSONDecoder().decode(JSProviderManifest.Entry.self, from: data),
                  JSProviderManifestLoader.providerURL(for: entry, manifestURL: url) != nil else { return nil }
            return entry
        }
        let omitted = try admitted([:])
        expect(omitted?.supports(mediaType: "movie") == true && omitted?.supports(mediaType: "tv") == true,
               "omitted types preserve the contract default")
        let tv = try admitted(["supportedTypes": ["TV"]])
        expect(tv?.supports(mediaType: "movie") == false && tv?.supports(mediaType: "tv") == true, "explicit type stays narrow")
        let malformed: [Any] = [NSNull(), "tv", [], ["other"], ["movie", "other"], ["tv", 1]]
        for value in malformed {
            expect(try admitted(["supportedTypes": value]) == nil, "reject malformed or unsupported types")
        }
        for value in [NSNull(), "true", 1] as [Any] {
            expect(try admitted(["enabled": value]) == nil, "reject invalid enablement")
        }
        for path in ["https://other.example/a.js", "../a.js", "%2e%2e/a.js", "lib\\a.js", "//fixtures.example/a.js", "dir/file?a.js", "dir/file#a.js"] {
            expect(try admitted(["filename": path]) == nil, "require relative script paths")
        }
        expect(try admitted(["sha256": "wrong"]) == nil, "invalid digest")
        if failures != 0 { exit(1) }
        print("Community provider manifest admission passed")
    }
}
