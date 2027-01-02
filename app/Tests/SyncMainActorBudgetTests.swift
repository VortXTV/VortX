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

    @MainActor static func main() async throws {
        let profiles = (0..<5).map { UserProfile(name: "Viewer \($0)", avatar: "avatar-\($0)") }
        let titles = (0..<400).map { VortxNativeWatchlist.Entry(id: "tt\(1_000_000 + $0)", type: "movie",
            name: "Title \($0)", poster: nil, addedAt: Double($0)) }
        var defaults: [String: Any] = ["stremiox.profiles": try JSONEncoder().encode(profiles)]
        for profile in profiles { defaults["vortx.watchlist." + profile.id.uuidString] = try JSONEncoder().encode(titles) }
        let settings = try SettingsBackup.encode(domain: defaults, bundleID: "fixture", app: "fixture")
        let document = makeDocument(settings: settings.base64EncodedString())
        let plaintext = try JSONSerialization.data(withJSONObject: document)
        precondition((1_850_000...1_950_000).contains(plaintext.count), "the fixture is a 1.9 MB account file")
        let dataKey = Data(SHA256.hash(data: Data("budget fixture key".utf8)))
        let accountID = "budget-account"
        let version = 1_765_000_000_000
        guard let stored = VortXSyncCrypto.sealDocument(dataKey: dataKey, plaintext: plaintext, accountId: accountID,
                                                        version: version, writeV2: true) else {
            preconditionFailure("the fixture seals")
        }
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
            let remote = try VortxSyncSignpost.carrier(parsed["nativeSync"], as: VortxJSON.self)
            let host = try VortxSyncSignpost.carrier(parsed["nativeHostPreferences"], as: VortxJSON.self)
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
        let merge = MergeBudget()
        try measure("native conversion avoided on main") {
            let native = try VortxSyncSignpost.carrier(parsed["nativeSync"], as: VortxJSON.self)
            precondition(native != nil)
        }
        measure("legacy digest") { precondition(merge.nativeLegacyConversionDigest(parsed) != nil) }
        measure("legacy roster") {
            precondition(MergeBudget.resolveRoster(from: parsed, fullOnly: true)?.profiles.count == profiles.count)
        }
        try await checkWebsiteEdits(merge)
        try await checkWatchlists(merge, parsed, profiles, titles)
        print("Sync main-actor budget: \(plaintext.count) byte account file, median of \(runs) runs on this Mac")
        func line(_ name: String, _ milliseconds: Double) {
            print("  " + name.padding(toLength: 40, withPad: " ", startingAt: 0) + String(format: "%8.1f ms", milliseconds))
        }
        for step in steps { line(step.name, step.milliseconds) }
        line("serial receive reference", receive)
        line("upload before the network", upload)
        precondition(steps.allSatisfy { $0.milliseconds > 0 }, "every step was measured")
        try await checkResponsiveness(plaintext, reference: parsed)
        try await checkArchive(merge, plaintext: plaintext, reference: parsed)
    }

    @MainActor private static func checkWebsiteEdits(_ merge: MergeBudget) async throws {
        // A large legacy edit can sit next to tiny modern edits for years.
        let adds = (0..<4_400).map { ["id": "tt\(1_000_000 + $0)", "name": "Movie \($0)", "type": "movie"] }
        let document: [String: Any] = [
            "profileEdits": ["libraryAdds": [UUID().uuidString: adds]],
            "profileEditEvents": ["schemaVersion": 2, "events": [["eventId": "newer"]]],
            "webAddonEdits": ["schemaVersion": 1, "events": [["eventId": "addon"]]]
        ]
        let bytes = try JSONSerialization.data(withJSONObject: document)
        let expected = try VortXSyncManager.nativeWebsiteEvents(document)
        let expectedAddons = try VortXSyncManager.nativeWebsiteAddonEvents(document)
        // The cached structural check cannot bless a different numeric case with
        // the same JSON bytes, new credentials or a colliding incoming identity.
        let event = VortxJSON.object(["eventId": .string("a"), "version": .integer(1)])
        try VortxNativeWebsiteAddonEdits.validateSource([event])
        try VortxNativeWebsiteAddonEdits.validateSource([event])
        for changed: VortxJSON in [
            .object(["eventId": .string("a"), "version": .number(1)]),
            .object(["eventId": .string("a"), "version": .unsigned(1)]),
            .object(["eventId": .string("a"), "authKey": .string("fixture")])
        ] {
            do {
                try VortxNativeWebsiteAddonEdits.validateSource([changed])
                preconditionFailure("a cached archive skipped typed or credential validation")
            } catch {}
        }
        try VortxNativeWebsiteAddonEdits.validateSource([event, event])
        do {
            _ = try VortxNativeWebsiteAddonEdits.events(.object(["schemaVersion": .integer(1), "events": .array([event, event])]))
            preconditionFailure("checked archive bytes do not certify incoming identities")
        } catch {}
        let heartbeat = Heartbeat()
        let ticker = Task { @MainActor in
            while !Task.isCancelled {
                heartbeat.sample()
                try await Task.sleep(for: .milliseconds(8))
            }
        }
        defer { ticker.cancel() }
        let start = DispatchTime.now().uptimeNanoseconds
        let edits = try await merge.checkedWebsiteEdits(bytes, prepared: nil)
        heartbeat.sample()
        ticker.cancel()
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        guard heartbeat.samples > 2 && heartbeat.maxGap < elapsed / 3 else {
            timingFailure("website edits samples=\(heartbeat.samples) (need > 2) elapsedMs=\(elapsed) "
                          + "maxGapMs=\(heartbeat.maxGap) (need < \(elapsed / 3))")
        }
        precondition(edits.profiles.count == 2 && edits.profiles == expected && edits.addons == expectedAddons)
        for invalid in [#"{"profileEditEvents":{"schemaVersion":-1,"events":[]}}"#,
                        #"{"webAddonEdits":{"schemaVersion":1,"events":[{"eventId":"a"},{"eventId":"a"}]}}"#,
                        #"{"profileEdits":{"libraryAdds":{"a":[{"authKey":"synthetic"}]}}}"#] {
            do {
                _ = try await merge.checkedWebsiteEdits(Data(invalid.utf8), prepared: nil)
                preconditionFailure("unvalidated edits reached the merge")
            } catch {}
        }
        let changed = Task { @MainActor in merge.nativeDocumentCommitGeneration &+= 1 }
        do {
            _ = try await merge.checkedWebsiteEdits(bytes, prepared: nil)
            preconditionFailure("a stale projection escaped the source fence")
        } catch VortxNativeError.superseded {}
        await changed.value
        print(String(format: "  PASS 4400 library adds and both website queues, %d samples, longest main interval %.1f ms", heartbeat.samples, heartbeat.maxGap))
    }

    @MainActor private static func checkArchive(_ merge: MergeBudget, plaintext: Data, reference: [String: Any]) async throws {
        let started = DispatchTime.now().uptimeNanoseconds
        let expected = try VortxNativeBootstrapArchive.captureLegacyDocument(reference)
        let expectedDocument = try JSONDecoder().decode(VortxJSON.self, from: expected.document)
        let projected = DispatchTime.now().uptimeNanoseconds
        let expectedArchive = try VortxNativeBootstrapArchive.encode(capture: expected)
        let encoded = DispatchTime.now().uptimeNanoseconds
        let heartbeat = Heartbeat()
        let ticker = Task { @MainActor in
            while !Task.isCancelled {
                heartbeat.sample()
                try await Task.sleep(for: .milliseconds(8))
            }
        }
        defer { ticker.cancel() }
        let worker = MergeBudget.LegacyArchiveWorker.shared
        let (capture, document, edits) = try await merge.checkedLegacyRead { try await worker.project(plaintext) }
        let reused = try await merge.checkedWebsiteEdits(plaintext, prepared: .init(website: edits))
        precondition(reused.profiles.count == 1 && reused.addons.count == 1)
        let (_, _, deferred) = try await worker.project(plaintext, validated: reused)
        precondition(deferred.profiles == edits.profiles && deferred.addons == edits.addons)
        let other = Data("{}".utf8)
        do {
            _ = try await merge.checkedWebsiteEdits(other, prepared: .init(website: edits))
            preconditionFailure("an unrelated response supplied website edits")
        } catch VortxNativeError.superseded {}
        do {
            _ = try await worker.project(other, validated: reused)
            preconditionFailure("launch conversion used another response")
        } catch VortxNativeError.superseded {}
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await merge.checkedWebsiteEdits(plaintext, prepared: .init(website: edits))
        }
        do {
            try await cancelled.value
            preconditionFailure("a cancelled restore reused website edits")
        } catch is CancellationError {}
        let result = try await merge.checkedLegacyRead {
            try await worker.encode(capture, material: nil, authenticatedSourceArchive: nil)
        }
        heartbeat.sample()
        guard heartbeat.samples > 2 else {
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - encoded) / 1e6
            timingFailure("archive preparation samples=\(heartbeat.samples) (need > 2) "
                          + "elapsedMs=\(elapsed) maxGapMs=\(heartbeat.maxGap)")
        }
        let decoded = try JSONDecoder().decode(VortxJSON.self, from: capture.document)
        precondition(document == decoded && document["nativeSync"] == expectedDocument["nativeSync"])
        try compareArchiveFields(capture.document, expected.document)
        var actualEnvelope = try OwnerHistoryExactJSON.Object(result)
        var referenceEnvelope = try OwnerHistoryExactJSON.Object(expectedArchive)
        try compareArchiveFields(actualEnvelope.required("hostDocument"), referenceEnvelope.required("hostDocument"))
        actualEnvelope.remove("hostDocument")
        referenceEnvelope.remove("hostDocument")
        precondition(actualEnvelope.fields == referenceEnvelope.fields)
        print(String(format: "  archive serial reference projection %.1f ms, encode %.1f ms, worker main actor samples %d, longest interval %.1f ms",
                     Double(projected - started) / 1e6, Double(encoded - projected) / 1e6, heartbeat.samples, heartbeat.maxGap))
        let fixture = Data(#"{"authKey":"redaction-fixture","websiteField":12.5}"#.utf8)
        let sanitized = try await worker.bootstrap(fixture)
        precondition(!String(decoding: sanitized, as: UTF8.self).contains("redaction-fixture"))
        try VortxNativeBootstrapArchive.validate(sanitized)
        do {
            _ = try await worker.project(Data(#"{"a":1,"a":2}"#.utf8))
            preconditionFailure("duplicate fields cannot reach archive projection")
        } catch {}
        print("  PASS exact archive fields, nested settings values, strict source validation and credential exclusions")
    }

    // Foundation can serialize an identical settings dictionary to a different binary
    // property-list order on consecutive captures. Compare every nested Data value and
    // keep byte-exact comparisons for every other authenticated field and envelope field.
    private static func compareArchiveFields(_ actual: Data, _ reference: Data) throws {
        func components(_ bytes: Data) throws -> (host: [String: Data], envelope: [String: Data], settings: [String: Data]) {
            var host = try OwnerHistoryExactJSON.Object(bytes)
            let encoded = try host.text("settings")
            host.remove("settings")
            var envelope = try OwnerHistoryExactJSON.Object(Data(base64Encoded: encoded)!)
            let payload = try envelope.text("payloadBase64")
            envelope.remove("payloadBase64")
            let entries = try PropertyListSerialization.propertyList(from: Data(base64Encoded: payload)!, format: nil)
            return (host.fields, envelope.fields, entries as! [String: Data])
        }
        let a = try components(actual), b = try components(reference)
        precondition(a.host == b.host && a.envelope == b.envelope && a.settings == b.settings && !a.settings.isEmpty)
    }

    @MainActor private static func checkWatchlists(_ merge: MergeBudget, _ parsed: [String: Any],
                                                   _ profiles: [UserProfile], _ titles: [VortxNativeWatchlist.Entry]) async throws {
        let heartbeat = Heartbeat()
        let ticker = Task { @MainActor in
            while !Task.isCancelled {
                heartbeat.sample()
                try await Task.sleep(for: .milliseconds(8))
            }
        }
        defer { ticker.cancel() }
        var elapsed: [Double] = []
        for _ in 0..<runs {
            let start = DispatchTime.now().uptimeNanoseconds
            let lists = try await merge.nativeLegacyWatchlists(parsed) {}
            elapsed.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
            heartbeat.sample()
            precondition(lists.count == profiles.count && lists.values.allSatisfy { $0 == titles })
            precondition(merge.nativeLegacyWatchlistPending.isEmpty)
            heartbeat.reset()
        }
        guard heartbeat.samples > runs else {
            timingFailure("watchlists samples=\(heartbeat.samples) (need > \(runs)) "
                          + "medianMs=\(elapsed.sorted()[runs / 2]) maxGapMs=\(heartbeat.maxGap)")
        }
        print(String(format: "  watchlist validation median %.1f ms, main actor samples %d, longest interval %.1f ms",
                     elapsed.sorted()[runs / 2], heartbeat.samples, heartbeat.maxGap))

        // One valid ledger and six independently invalid ones. Every failed key remains
        // pending without replacing another profile's Watchlist with an empty list.
        let keys = profiles.map { "vortx.watchlist." + $0.id.uuidString }
        let malformed: [String: Any] = [
            "stremiox.profiles": try JSONEncoder().encode(profiles),
            keys[0]: try JSONEncoder().encode([titles[0]]),
            keys[1]: try JSONEncoder().encode([titles[0], titles[0]]),
            keys[2]: "wrong type",
            keys[3]: Data("invalid".utf8),
            keys[4]: try JSONEncoder().encode(Array(repeating: titles[0], count: VortxNativeWatchlist.displayCap + 1)),
            "vortx.watchlist": Data("[]".utf8),
            "vortx.watchlist.unknown": Data("[]".utf8),
        ]
        let settings = try SettingsBackup.encode(domain: malformed, bundleID: "fixture", app: "fixture")
        let quarantined = try await merge.nativeLegacyWatchlists(["settings": settings.base64EncodedString()]) {}
        let rejected = Set(malformed.keys).subtracting(["stremiox.profiles", keys[0]])
        precondition(quarantined == [profiles[0].id: [titles[0]]] && merge.nativeLegacyWatchlistPending == rejected)
        precondition(merge.nativeUnsupportedSettings == rejected.sorted())

        let changes: [@MainActor () -> Void] = [
            { merge.credentialAuthority.id = UUID() },
            { merge.dataKey = Data([2]) },
            { ProfileStore.shared.activeID = UUID() },
            { ContinueWatchingPreferences.selectionEpoch &+= 1 },
            { CoreBridge.shared.target = UUID() },
            { merge.nativeCheckpointGeneration = UUID() },
            { merge.nativeDocumentCommitGeneration &+= 1 },
        ]
        for change in changes {
            let mutation = Task { @MainActor in change() }
            do {
                _ = try await merge.nativeLegacyWatchlists(parsed) {}
                preconditionFailure("a stale read replaced current pending state")
            } catch VortxNativeError.superseded {}
            await mutation.value
            precondition(merge.nativeLegacyWatchlistPending == rejected && merge.nativeUnsupportedSettings == rejected.sorted())
        }
        do {
            _ = try await merge.nativeLegacyWatchlists(parsed) { throw VortxNativeError.superseded }
            preconditionFailure("cloud source rejection must precede publication")
        } catch VortxNativeError.superseded {}
        let cancelled = Task { @MainActor in try await merge.nativeLegacyWatchlists(parsed) {} }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            preconditionFailure("cancelled read published a result")
        } catch is CancellationError {}
        precondition(merge.nativeLegacyWatchlistPending == rejected && merge.nativeUnsupportedSettings == rejected.sorted())
        let launch = try await merge.checkedLegacyRead(enforceMountedFence: false) {
            CoreBridge.shared.target = UUID()
            return true
        }
        precondition(launch, "launch conversion permits its opener to replace the old session")
        do {
            _ = try await merge.checkedLegacyRead(enforceMountedFence: false) {
                merge.nativeCheckpointGeneration = UUID()
                return true
            }
            preconditionFailure("a different opener cannot consume the deferred conversion")
        } catch VortxNativeError.superseded {}
        print("  PASS watchlist quarantine, seven stale-owner cases, launch replacement, cloud-source refusal and cancellation")
    }

    @MainActor private static func checkResponsiveness(_ bytes: Data, reference: [String: Any]) async throws {
        let native = try VortxSyncSignpost.carrier(reference["nativeSync"], as: VortxJSON.self)
        let host = try VortxSyncSignpost.carrier(reference["nativeHostPreferences"], as: VortxJSON.self)
        let originalHost = try OwnerHistoryExactJSON.Object(bytes)["nativeHostPreferences"]
        let reader = VortxNativeOwnerHistoryIngress.shared
        let heartbeat = Heartbeat()
        let ticker = Task { @MainActor in
            while !Task.isCancelled {
                heartbeat.sample()
                try await Task.sleep(for: .milliseconds(8))
            }
        }
        defer { ticker.cancel() }
        var elapsed: [Double] = []
        for _ in 0..<runs {
            let start = DispatchTime.now().uptimeNanoseconds
            let read = try await reader.read(bytes) {
                precondition(!Thread.isMainThread, "the strict parser must run off-main")
                return try VortxProfileOverlayWitness.decodeAccountObject(json: $0)
            }
            elapsed.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
            heartbeat.sample()
            guard case .legacy(let document, let prepared) = read else { preconditionFailure("ordinary pull") }
            let converted = try prepared.carriers.get()
            precondition(document.count == reference.count && converted.native == native && converted.host == host)
            precondition(prepared.slices.host == originalHost, "keep the authenticated spelling")
            // Exclude the reference comparisons from the UI probe.
            heartbeat.reset()
        }
        guard heartbeat.samples > runs else {
            timingFailure("background read samples=\(heartbeat.samples) (need > \(runs)) "
                          + "medianMs=\(elapsed.sorted()[runs / 2]) maxGapMs=\(heartbeat.maxGap)")
        }
        print(String(format: "  background read median %.1f ms, main actor samples %d, longest interval %.1f ms",
                     elapsed.sorted()[runs / 2], heartbeat.samples, heartbeat.maxGap))
        for json in [#"{"nativeOwnerHistorySources":{}}"#, #"{"nativeSync":{"schemaVersion":6}}"#,
                     #"{"nativeSync":{"ownerHistory":{"revision":9007199254740993}}}"#] {
            let read = try await reader.read(Data(json.utf8)) { _ in preconditionFailure("no host projection") }
            guard case .ownerHistory = read else { preconditionFailure("typed carrier") }
        }
        let badHost = Data(#"{"nativeHostPreferences":null}"#.utf8)
        let invalidCarrier = try await reader.read(badHost) { try VortxProfileOverlayWitness.decodeAccountObject(json: $0) }
        guard case .legacy(_, let prepared) = invalidCarrier, case .failure = prepared.carriers,
              prepared.slices.host == Data("null".utf8) else { preconditionFailure("invalid carrier projected") }
        let duplicate = Data(#"{"nativeSync":{"a":1,"a":2}}"#.utf8)
        do {
            _ = try await reader.read(duplicate) { _ in preconditionFailure("no projection of duplicate fields") }
            preconditionFailure("duplicate keys")
        } catch OwnerHistoryExactJSON.Failure.malformed {}
        let invalid = try await reader.read(Data("{}".utf8)) { _ in throw OwnerHistoryExactJSON.Failure.missing }
        guard case .rejected = invalid else { preconditionFailure("strict rejection") }
    }

    // Optimized preconditions can trap without a message in CI.
    private static func timingFailure(_ message: String, line: UInt = #line) -> Never {
        FileHandle.standardError.write(Data("FAIL SyncMainActorBudgetTests.swift:\(line) \(message)\n".utf8))
        exit(1)
    }

    @MainActor private final class Heartbeat {
        var samples = 0
        var maxGap = 0.0
        private var last = DispatchTime.now().uptimeNanoseconds
        func reset() { last = DispatchTime.now().uptimeNanoseconds }
        func sample() {
            let now = DispatchTime.now().uptimeNanoseconds
            maxGap = max(maxGap, Double(now - last) / 1e6)
            samples += 1
            last = now
        }
    }

    /// A deterministic account file shaped like a long-lived one: a large engine carrier of library and
    /// progress rows, host preferences for five profiles, and the older top-level fields beside them.
    static func makeDocument(settings: String) -> [String: Any] {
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
                "settings": settings,
                "profileEditEvents": ["schemaVersion": 2, "events": [["eventId": "fixture-profile"]]],
                "webAddonEdits": ["schemaVersion": 1, "events": [["eventId": "fixture-addon"]]],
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

// The worker and publication guards come from the manager. These controllable values are the
// state the production method observes when the MainActor is free to change owners mid-read.
@MainActor final class MergeBudget {
    struct NativeLegacyPreparation { let website: LegacyArchiveWorker.WebsiteEdits }
    @MainActor final class Authority {
        var id = UUID()
        func capture() -> UUID { id }
    }
    let credentialAuthority = Authority()
    func isCurrent(_ captured: UUID) -> Bool { captured == credentialAuthority.id }
    var isSignedIn = true
    var dataKey: Data? = Data([1])
    var nativeCheckpointGeneration = UUID()
    var nativeDocumentCommitGeneration: UInt64 = 0
    var nativeLegacyWatchlistPending = Set<String>()
    var nativeUnsupportedSettings: [String] = []
    let dirtySettings: [String: Double] = [:]
    func nativeDirtySettingIsExported(_ key: String) -> Bool { preconditionFailure() }
}
@MainActor final class ProfileStore {
    static let shared = ProfileStore()
    var activeID: UUID? = UUID()
}
@MainActor final class CoreBridge {
    static let shared = CoreBridge()
    var target = UUID()
    func captureNativePlaybackTarget() -> UUID { target }
}
@MainActor enum ContinueWatchingPreferences { static var selectionEpoch: UInt64 = 0 }
enum DiagnosticsLog {
    static func log(_ category: String, _ message: String) {
        if message.contains("stage=website_edits") {
            precondition(!Thread.isMainThread && category == "sync")
            precondition(message.range(of: #"^operation=native_account_merge stage=website_edits profilesMs=[0-9]+ addonsMs=[0-9]+$"#,
                                       options: .regularExpression) != nil)
        } else {
            precondition(category == "sync" && message.range(of: #"^operation=native_account_merge stage=watchlists prepareMs=[0-9]+ validateMs=[0-9]+$"#,
                                                            options: .regularExpression) != nil)
        }
    }
}
