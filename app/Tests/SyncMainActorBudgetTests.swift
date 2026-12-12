import Foundation
import CryptoKit

/// Main-actor time of one account-file sync of a 1.9 MB document, step by step, using the production code
/// each step runs: open (decrypt), parse (strict account decode), convert (the engine carriers as VortxJSON),
/// exact parse (the raw byte slices kept for provenance), profile baselines, and, for an upload, serialise and
/// seal. Owners on Apple TV saw a 1.5 to 2.1 second main-thread stall just before every sync merge; this
/// harness names what that time is made of. It never times the network or the engine.
@main
struct SyncMainActorBudget {
    static let targetBytes = 1_880_000
    static let runs = 5

    @MainActor static func main() throws {
        let document = makeDocument()
        let plaintext = try JSONSerialization.data(withJSONObject: document)
        precondition((1_850_000...1_950_000).contains(plaintext.count), "the fixture is a 1.9 MB account file")
        let dataKey = Data(SHA256.hash(data: Data("budget fixture key".utf8)))
        let accountID = "budget-account"
        let version = 1_765_000_000_000
        guard let stored = VortXSyncCrypto.sealDocument(dataKey: dataKey, plaintext: plaintext, accountId: accountID,
                                                        version: version, writeV2: true) else {
            preconditionFailure("the fixture seals")
        }
        let profiles = (0..<5).map { UserProfile(name: "Viewer \($0)", avatar: "avatar-\($0)") }

        var steps: [(name: String, milliseconds: Double)] = []
        func measure(_ name: String, _ body: () throws -> Void) rethrows {
            var samples: [Double] = []
            for _ in 0..<runs {
                let started = ContinuousClock.now
                try body()
                let elapsed = ContinuousClock.now - started
                samples.append(Double(elapsed.components.seconds) * 1_000 + Double(elapsed.components.attoseconds) / 1e15)
            }
            steps.append((name, samples.sorted()[runs / 2]))
        }

        var opened = Data()
        measure("open (decrypt)") {
            guard let value = VortXSyncCrypto.openDocument(dataKey: dataKey, stored: stored, accountId: accountID,
                                                           version: version) else { preconditionFailure("opens") }
            opened = value
        }
        precondition(opened == plaintext, "the opened bytes are the sealed bytes")
        var parsed: [String: Any] = [:]
        try measure("parse (strict account decode)") {
            parsed = try VortxProfileOverlayWitness.decodeAccountObject(json: opened)
        }
        precondition(parsed.count == document.count, "the strict decode keeps every top-level field")
        try measure("convert (engine carriers to VortxJSON)") {
            let remote = try parsed["nativeSync"].map { try JSONDecoder().decode(VortxJSON.self, from: JSONSerialization.data(withJSONObject: $0)) }
            let host = try parsed["nativeHostPreferences"].map { try JSONDecoder().decode(VortxJSON.self, from: JSONSerialization.data(withJSONObject: $0)) }
            precondition(remote != nil && host != nil, "both carriers convert")
        }
        try measure("exact parse (provenance slices)") {
            let exact = try OwnerHistoryExactJSON.Object(opened)
            precondition(exact["nativeHostPreferences"] != nil, "the exact slices keep the host carrier")
        }
        try measure("profile baselines") {
            let baselines = try BaselinesUnderTest.baselines(profiles)
            precondition(baselines.count == profiles.count, "one baseline per profile")
        }
        try measure("serialise (upload)") {
            _ = try JSONSerialization.data(withJSONObject: parsed)
        }
        measure("seal (upload)") {
            precondition(VortXSyncCrypto.sealDocument(dataKey: dataKey, plaintext: plaintext, accountId: accountID,
                                                      version: version + 1, writeV2: true) != nil, "seals")
        }

        let receive = steps.prefix(5).reduce(0) { $0 + $1.milliseconds }
        let upload = steps.suffix(2).reduce(0) { $0 + $1.milliseconds }
        print("Sync main-actor budget: \(plaintext.count) byte account file, median of \(runs) runs on this Mac")
        func line(_ name: String, _ milliseconds: Double) {
            print("  " + name.padding(toLength: 40, withPad: " ", startingAt: 0) + String(format: "%8.1f ms", milliseconds))
        }
        for step in steps { line(step.name, step.milliseconds) }
        line("receive before the engine hop", receive)
        line("upload before the network", upload)
        precondition(steps.allSatisfy { $0.milliseconds > 0 }, "every step was measured")
    }

    /// A deterministic account file shaped like a long-lived one: a large engine carrier of library and
    /// progress rows, host preferences for five profiles, and the older top-level fields beside them.
    static func makeDocument() -> [String: Any] {
        func row(_ index: Int) -> [String: Any] {
            [
                "id": "tt\(1_000_000 + index)", "type": index % 3 == 0 ? "series" : "movie",
                "name": "Library title number \(index)", "poster": "https://images.example.invalid/\(index)/poster.jpg",
                "progress": ["position": Double(index) * 1.5, "duration": 5_400.0, "updatedAt": 1_765_000_000_000 + index,
                             "watched": index % 2 == 0, "videoId": "tt\(1_000_000 + index):1:\(index % 12 + 1)"],
                "addedAt": 1_760_000_000_000 + index, "removed": false, "rating": index % 10,
            ]
        }
        var rows: [[String: Any]] = []
        var document: [String: Any] = [:]
        func assemble() {
            document = [
                "nativeSync": ["schemaVersion": 3, "library": rows, "receipts": ["count": rows.count]],
                "nativeHostPreferences": ["schemaVersion": 2, "profiles": Dictionary(uniqueKeysWithValues: (0..<5).map {
                    ("profile-\($0)", ["settings.avatar": "avatar-\($0)", "settings.playback.speed": 1.0])
                })],
                "profiles": (0..<5).map { ["name": "Viewer \($0)", "avatar": "avatar-\($0)"] },
                "settings": ["subtitleSize": 100, "language": "en-GB"],
            ]
        }
        while true {
            assemble()
            let size = (try? JSONSerialization.data(withJSONObject: document).count) ?? 0
            if size >= targetBytes { return document }
            let missing = max(1, (targetBytes - size) / 320)
            rows.append(contentsOf: (rows.count..<(rows.count + missing)).map(row))
        }
    }
}
