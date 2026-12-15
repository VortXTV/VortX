import Foundation
import CryptoKit

private final class OwnerPreparationAuthority: VortxMutationAuthority, @unchecked Sendable {
    private let lock = NSLock()
    private var active = true
    func revoke() { lock.withLock { active = false } }
    func withActive(_ operation: () throws -> Void) throws {
        try lock.withLock {
            guard active else { throw VortxNativeError.superseded }
            try operation()
        }
    }
}

/// Synthetic responses enter the actual metadata decoder and pure converter.
/// No network, checkpoint, playback mutation or wall-clock fixture is necessary.
@main enum VortxNativeOwnerHistoryPreparationTests {
    typealias Preparation = VortxNativeOwnerHistoryPreparation
    static let owner = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    static let child = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    static let scope = "synthetic.owner-preparation"
    static let uid = "synthetic-owner"
    static let raw = Data(#"{"result":[{"_id":"ttMovie","type":"movie","name":"Movie","future":{"original":1e3},"state":{"timeOffset":1234,"duration":9000,"lastWatched":"2024-01-01T00:00:00.000Z","timesWatched":2,"flaggedWatched":1}},{"_id":"ttRemoved","type":"movie","removed":true,"state":{"timeOffset":800,"lastWatched":"2023-01-01T00:00:00.000Z"}},{"_id":"ttTemporary","type":"movie","temp":true,"state":{"timeOffset":900,"lastWatched":"2023-01-02T00:00:00.000Z"}},{"_id":"tt2934286","type":"series","state":{"watched":"tt2934286:1:5:5:eJyTZwAAAEAAIA=="}}],"futureTop":{"unknown":"preserve"}}"#.utf8)
    static let addons = Data(#"{"result":{"addons":[{"transportUrl":"https://catalog.example/manifest.json","manifest":{"id":"catalog","name":"Original catalog","version":"1.0.0","resources":["meta"],"types":["series"]}}]},"futureAddon":17}"#.utf8)
    static let metadata = Data(#"{"meta":{"id":"tt2934286","type":"series","videos":[{"id":"tt2934286:1:5","season":1,"episode":5,"released":"2005-01-05T00:00:00Z"},{"id":"tt2934286:1:1","season":1,"episode":1,"released":"2005-01-01T00:00:00Z"},{"id":"tt2934286:1:2","season":1,"episode":2,"released":"2005-01-02T00:00:00Z"},{"id":"tt2934286:1:3","season":1,"episode":3,"released":"2005-01-03T00:00:00Z"},{"id":"tt2934286:1:4","season":1,"episode":4,"released":"2005-01-04T00:00:00Z"}],"futureMetadata":{"original":1e2}}}"#.utf8)
    static func check(_ value: Bool, line: UInt = #line) { precondition(value, "owner preparation fixture line \(line)") }
    static func object(_ bytes: Data) throws -> [String: Any] { try VortxProfileOverlayWitness.decodeObject(json: bytes) }
    static func encode(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }
    static func frame(profile: UUID = owner, library: Data = raw, registry: Data = addons) throws -> Preparation.Frame {
        try Preparation.decodeFrame(encode([
            "schemaVersion": 1, "kind": "vortx.owner-history.source/1", "scope": scope,
            "ownerProfileId": owner.uuidString, "profileId": profile.uuidString, "verifiedStreamingUid": uid,
            "libraryResponseBase64": library.base64EncodedString(), "addonsResponseBase64": registry.base64EncodedString()
        ]), scope: scope, ownerProfileID: owner, profileID: profile, verifiedUID: uid)
    }
    /// Raw unknown numbers are evidence, not legacy binary64 projection values.
    /// Keep the production converter and every original source byte; do not edit the real-ABI
    /// fixture to make its wide-number provenance disappear.
    static func rawNumericProjectionTests() async throws {
        let base = Data(#"{"result":[{"_id":"numeric-source","type":"movie","name":"Numeric","state":{"timeOffset":1234,"duration":9000,"lastWatched":"2024-01-01T00:00:00.000Z","flaggedWatched":0}}]}"#.utf8)
        let original = Data(#"{"result":[{"_id":"numeric-source","type":"movie","name":"Numeric","future":{"original":1e3,"negativeZero":-0.0,"wide":9007199254740993},"state":{"timeOffset":1234,"duration":9000,"lastWatched":"2024-01-01T00:00:00.000Z","flaggedWatched":0,"futureState":[-0.0,9007199254740993,1e3]}}],"futureTop":{"wide":9007199254740993}}"#.utf8)
        let registry = Data(#"{"result":{"addons":[]}}"#.utf8)
        let authority = OwnerPreparationAuthority()
        func prepared(_ bytes: Data) async throws -> Preparation.Prepared {
            let input = try frame(library: bytes, registry: registry)
            guard case .prepared(let value) = try await Preparation.prepare(frame: input, authority: authority,
                fetchMetadata: { _ in fatalError("movie projection must not fetch metadata") })
            else { fatalError("safe unknown numeric source became pending") }
            return value
        }
        let expected = try await prepared(base)
        let actual = try await prepared(original)
        let expectedEvidence = try object(expected.evidence), actualEvidence = try object(actual.evidence)
        for key in ["library", "watches", "identityLinks"] {
            check((try encode(["value": actualEvidence[key]!])) == (try encode(["value": expectedEvidence[key]!])))
        }
        check(actual.frame.sourceDocument != expected.frame.sourceDocument)
        let originalFrame = try object(actual.frame.sourceDocument)
        check(Data(base64Encoded: originalFrame["libraryResponseBase64"] as! String) == original)
        let reopened = try Preparation.replay(archive: actual.archive, scope: scope, ownerProfileID: owner,
            profileID: owner, verifiedUID: uid, authority: authority)
        check(reopened.archive == actual.archive && reopened.frame.sourceDocument == actual.frame.sourceDocument)
        check(reopened.evidence == actual.evidence)
        // The binary64 guard STILL applies to fields the existing typed converter consumes.
        let invalidOwned = Data(#"{"result":[{"_id":"bad","type":"movie","state":{"timeOffset":9007199254740993}}]}"#.utf8)
        var rejectedOwned = false
        do { _ = try await prepared(invalidOwned) } catch { rejectedOwned = true }
        check(rejectedOwned)
        // Projection is not a privacy or duplicate-key sanitization escape hatch.
        for hostile in [
            #"{"result":[{"_id":"bad","type":"movie","future":{"authKey":"synthetic-private"}}]}"#,
            #"{"result":[{"_id":"bad","type":"movie","future":{"duplicate":1,"duplicate":2}}]}"#
        ] {
            var rejected = false
            do { _ = try frame(library: Data(hostile.utf8), registry: registry) } catch { rejected = true }
            check(rejected)
        }
        let scopeBinding = try LegacyWatchedBitfieldMigrationEvidence.Scope(accountID: scope,
            profileID: owner, verifiedStreamingUID: uid, ownerProfileID: owner)
        let excessive = Data(("{\"result\":[],\"future\":[" + Array(repeating: "0", count: 100_001).joined(separator: ",") + "]}").utf8)
        for hostile in [
            Data(#"{"result":[],"future":{"\u00e9":1,"e\u0301":2}}"#.utf8),
            excessive
        ] {
            let envelope = try encode([
                "schemaVersion": 1, "kind": "vortx.owner-history.source/1", "scope": scope,
                "ownerProfileId": owner.uuidString, "profileId": owner.uuidString,
                "verifiedStreamingUid": uid, "libraryResponseBase64": hostile.base64EncodedString(),
                "addonsResponseBase64": registry.base64EncodedString()
            ])
            var rejected = false
            do { _ = try LegacyWatchedBitfieldMigrationEvidence.ownerHistoryLibraryProjection(
                scope: scopeBinding, source: envelope) } catch { rejected = true }
            check(rejected)
        }
    }

    /// Stremio's stock collection (trimmed to the fields that matter here): the protected Local Files
    /// add-on on a loopback http transport, and two OpenSubtitles add-ons whose logos are http.
    static let stockCollection = Data(#"{"result":{"addons":[{"transportUrl":"https://v3-cinemeta.strem.io/manifest.json","flags":{"official":true,"protected":true},"manifest":{"id":"com.linvo.cinemeta","version":"3.0.12","name":"Cinemeta","resources":["catalog","meta","addon_catalog"],"types":["movie","series"],"idPrefixes":["tt"],"catalogs":[]}},{"transportUrl":"https://v3-channels.strem.io/manifest.json","flags":{"official":true,"protected":false},"manifest":{"id":"com.linvo.stremiochannels","version":"1.30.7","name":"YouTube","resources":["catalog","meta"],"types":["channel"],"idPrefixes":["yt_id:"],"catalogs":[]}},{"transportUrl":"https://watchhub.strem.io/manifest.json","flags":{"official":true,"protected":false},"manifest":{"id":"org.stremio.watchhub","version":"1.15.0","name":"WatchHub","resources":["stream"],"types":["movie","series"],"idPrefixes":["tt"],"logo":"https://www.strem.io/images/watchhub-logo.png","catalogs":[]}},{"transportUrl":"https://caching.stremio.net/publicdomainmovies.now.sh/manifest.json","flags":{"official":true,"protected":false},"manifest":{"id":"org.stremio.pubdomainmovies","version":"1.0.0","name":"Public Domain Movies","resources":["catalog","stream"],"types":["movie"],"idPrefixes":["tt"],"logo":"https://johnserv531.github.io/gh-images/1586344884.jpg","catalogs":[]}},{"transportUrl":"https://opensubtitles-v3.strem.io/manifest.json","flags":{"official":true,"protected":false},"manifest":{"id":"org.stremio.opensubtitlesv3","version":"1.0.0","name":"OpenSubtitles v3","resources":["subtitles"],"types":["movie","series"],"idPrefixes":["tt"],"logo":"http://www.strem.io/images/addons/opensubtitles-logo.png","catalogs":[]}},{"transportUrl":"https://opensubtitles.strem.io/stremio/v1","flags":{"official":true,"protected":false},"manifest":{"id":"org.stremio.opensubtitles","version":"0.24.0","name":"OpenSubtitles","resources":["subtitles"],"types":["series","movie","other"],"logo":"http://www.strem.io/images/addons/opensubtitles-logo.png","catalogs":[]}},{"transportUrl":"http://127.0.0.1:11470/local-addon/manifest.json","flags":{"official":true,"protected":true},"manifest":{"id":"org.stremio.local","version":"1.10.0","name":"Local Files (without catalog support)","resources":[{"name":"meta","types":["other"],"idPrefixes":["local:","bt:"]},{"name":"stream","types":["movie","series"],"idPrefixes":["tt"]}],"types":["movie","series","other"],"catalogs":[]}}],"isInitial":true,"lastModified":"2024-01-01T00:00:00.000Z"}}"#.utf8)

    static func stockFrame(library: Data, addons: Data, token: String = "synthetic-private-token") async throws -> Preparation.Frame {
        let accountScope = VortxAccountScope(account: scope, ownerProfileID: owner.uuidString)
        let state: VortxJSON = .object([
            "activeProfileId": .string(owner.uuidString),
            "nativeSync": .object(["scope": .string(scope), "ownerProfileId": .string(owner.uuidString)]),
            "roster": .object(["profiles": .object([
                owner.uuidString: .object(["owner": .bool(true), "deleted": .bool(false),
                                           "account": .object(["kind": .string("local_only")])])
            ])])
        ])
        let capture = try VortxNativeOwnerHistorySource.Capture(scope: accountScope, profileID: owner, verifiedUID: uid, state: state)
        return try await Preparation.fetch(capture: capture, authKey: token, authority: OwnerPreparationAuthority(),
            verify: { candidate in check(candidate == token); return uid },
            send: { request in
                switch request.url?.absoluteString {
                case "https://api.strem.io/api/datastoreGet": return .init(data: library, statusCode: 200)
                case "https://api.strem.io/api/addonCollectionGet": return .init(data: addons, statusCode: 200)
                default: fatalError("unexpected request")
                }
            })
    }

    /// One unsupported URL in an otherwise normal Stremio source (#304) must leave out only that
    /// value. The loopback Local Files add-on is skipped, the http logos and the http poster are
    /// stripped, every other byte is kept, and the history still imports.
    static func testStockStremioCollectionWithProtectedLocalFilesDoesNotRejectWholeSource() async throws {
        let library = Data(#"{"result":[{"_id":"ttMovie","type":"movie","name":"Movie","poster":"http://images.example/poster.jpg?w=300","future":{"original":1e3},"state":{"timeOffset":1234,"duration":9000,"lastWatched":"2024-01-01T00:00:00.000Z","timesWatched":2,"flaggedWatched":1}}]}"#.utf8)
        let captured: Preparation.Frame
        do { captured = try await stockFrame(library: library, addons: stockCollection) }
        catch { fatalError("stock Stremio collection rejected the whole source: \(error)") }
        let frameObject = try object(captured.sourceDocument)
        let storedAddons = Data(base64Encoded: frameObject["addonsResponseBase64"] as! String)!
        let storedLibrary = Data(base64Encoded: frameObject["libraryResponseBase64"] as! String)!
        let descriptors = ((try object(storedAddons))["result"] as! [String: Any])["addons"] as! [[String: Any]]
        check(descriptors.compactMap { ($0["manifest"] as? [String: Any])?["id"] as? String } == [
            "com.linvo.cinemeta", "com.linvo.stremiochannels", "org.stremio.watchhub", "org.stremio.pubdomainmovies",
            "org.stremio.opensubtitlesv3", "org.stremio.opensubtitles"])
        for bytes in [storedAddons, storedLibrary] {
            check(bytes.range(of: Data("http://".utf8)) == nil && bytes.range(of: Data("127.0.0.1".utf8)) == nil)
        }
        // Retained descriptors keep their exact bytes; only the offending logo is gone.
        let cinemeta = Data(#"{"transportUrl":"https://v3-cinemeta.strem.io/manifest.json","flags":{"official":true,"protected":true},"manifest":{"id":"com.linvo.cinemeta","version":"3.0.12","name":"Cinemeta","resources":["catalog","meta","addon_catalog"],"types":["movie","series"],"idPrefixes":["tt"],"catalogs":[]}}"#.utf8)
        check(storedAddons.range(of: cinemeta) != nil)
        let subtitles = descriptors.first { ($0["manifest"] as? [String: Any])?["id"] as? String == "org.stremio.opensubtitlesv3" }!
        check(subtitles["transportUrl"] as? String == "https://opensubtitles-v3.strem.io/manifest.json")
        check((subtitles["manifest"] as! [String: Any])["logo"] == nil)
        check(((try object(storedAddons))["result"] as! [String: Any])["lastModified"] as? String == "2024-01-01T00:00:00.000Z")
        // The library row keeps its history and its unknown number spelling; only the poster is gone.
        check(storedLibrary.range(of: Data(#""original":1e3"#.utf8)) != nil)
        let row = ((try object(storedLibrary))["result"] as! [[String: Any]])[0]
        check(row["poster"] == nil && row["_id"] as? String == "ttMovie" && row["name"] as? String == "Movie")
        // The retained frame passes the same strict gate on replay, and the history imports.
        let reopened = try Preparation.decodeFrame(captured.sourceDocument, scope: scope, ownerProfileID: owner,
                                                   profileID: owner, verifiedUID: uid)
        check(reopened.sourceDocument == captured.sourceDocument)
        guard case .prepared(let prepared) = try await Preparation.prepare(frame: captured, authority: OwnerPreparationAuthority(),
            fetchMetadata: { _ in fatalError("movie projection must not fetch metadata") })
        else { fatalError("stock collection history stayed pending") }
        let items = ((try object(prepared.evidence))["library"] as! [String: Any])["items"] as! [[String: Any]]
        check(items.compactMap { $0["id"] as? String } == ["ttMovie"])

        // Credential checks stay whole-source: the auth key anywhere, even inside a value that would
        // otherwise be skipped, still rejects the source instead of being quietly dropped.
        let token = "synthetic-private-token"
        for leaking in [
            String(decoding: stockCollection, as: UTF8.self).replacingOccurrences(of: "local-addon", with: token),
            String(decoding: stockCollection, as: UTF8.self).replacingOccurrences(of: "\"name\":\"WatchHub\"", with: "\"name\":\"\(token)\"")
        ] {
            var rejected = false
            do { _ = try await stockFrame(library: library, addons: Data(leaking.utf8), token: token) }
            catch let failure as VortxNativeOwnerHistorySource.Failure { rejected = failure == .credentialCarrier }
            check(rejected)
        }
    }

    /// Add-on prose that mentions a URL is a display value too (#304). Words after the URL ("Need
    /// help? Paste your API key there.", "mail dev@...") are not that URL's query or userinfo, so the
    /// description is left out instead of rejecting the whole source. A credential URL written
    /// inside prose still rejects the whole source.
    static func testAddonProseAroundURLsDoesNotRejectWholeSource() async throws {
        let described = String(decoding: stockCollection, as: UTF8.self)
            .replacingOccurrences(of: #""name":"Cinemeta","#, with:
                #""name":"Cinemeta","description":"Configure at https://addon.example/configure. Need help? Paste your API key there.","#)
            .replacingOccurrences(of: #""name":"WatchHub","#, with:
                #""name":"WatchHub","description":"Site https://addon.example or mail dev@addon.example","#)
        check(described.contains("Paste your API key") && described.contains("dev@addon.example"))
        let library = Data(#"{"result":[{"_id":"ttMovie","type":"movie","name":"Movie","state":{"timeOffset":1234,"duration":9000,"lastWatched":"2024-01-01T00:00:00.000Z","timesWatched":2,"flaggedWatched":1}}]}"#.utf8)
        let captured: Preparation.Frame
        do { captured = try await stockFrame(library: library, addons: Data(described.utf8)) }
        catch { fatalError("add-on prose around a URL rejected the whole source: \(error)") }
        // Local Files is skipped; the two http logos and the two descriptions are left out.
        check(captured.admission == .init(skippedAddons: 1, strippedValues: 4))
        let storedAddons = Data(base64Encoded: (try object(captured.sourceDocument))["addonsResponseBase64"] as! String)!
        check(storedAddons.range(of: Data("Paste your API key".utf8)) == nil
              && storedAddons.range(of: Data("dev@addon.example".utf8)) == nil)
        let descriptors = ((try object(storedAddons))["result"] as! [String: Any])["addons"] as! [[String: Any]]
        check(descriptors.count == 6)
        guard case .prepared(let prepared) = try await Preparation.prepare(frame: captured, authority: OwnerPreparationAuthority(),
            fetchMetadata: { _ in fatalError("movie projection must not fetch metadata") })
        else { fatalError("add-on prose held the history") }
        let items = ((try object(prepared.evidence))["library"] as! [String: Any])["items"] as! [[String: Any]]
        check(items.compactMap { $0["id"] as? String } == ["ttMovie"])

        for credential in ["See https://user:secret@addon.example/configure for setup",
                           "Configure at https://addon.example/configure?apikey=secret then reload",
                           "(https://addon.example/configure?session=secret)"] {
            let leaking = described.replacingOccurrences(of: "Site https://addon.example or mail dev@addon.example", with: credential)
            check(leaking.contains(credential))
            var rejected = false
            do { _ = try await stockFrame(library: library, addons: Data(leaking.utf8)) }
            catch let failure as VortxNativeOwnerHistorySource.Failure { rejected = failure == .credentialCarrier }
            check(rejected)
        }
    }

    /// Cinemeta series metadata carries stremio:/// deep links with query strings. Those display
    /// links must not hold a series' watched episodes in "waiting for episode metadata" forever.
    static func testMetadataDeepLinksDoNotHoldSeriesHistory() async throws {
        let linked = Data(#"{"meta":{"id":"tt2934286","type":"series","links":[{"name":"Drama","category":"Genres","url":"stremio:///discover/https%3A%2F%2Fcatalog.example%2Fmanifest.json/series/top?genre=Drama"},{"name":"Original","category":"imdb","url":"https://imdb.example/title/tt2934286"}],"videos":[{"id":"tt2934286:1:5","season":1,"episode":5,"released":"2005-01-05T00:00:00Z"},{"id":"tt2934286:1:1","season":1,"episode":1,"released":"2005-01-01T00:00:00Z","thumbnail":"https://episodes.example/1/1.jpg?v=2"},{"id":"tt2934286:1:2","season":1,"episode":2,"released":"2005-01-02T00:00:00Z"},{"id":"tt2934286:1:3","season":1,"episode":3,"released":"2005-01-03T00:00:00Z"},{"id":"tt2934286:1:4","season":1,"episode":4,"released":"2005-01-04T00:00:00Z"}],"futureMetadata":{"original":1e2}}}"#.utf8)
        let authority = OwnerPreparationAuthority()
        let outcome = try await Preparation.prepare(frame: try frame(), authority: authority, fetchMetadata: { request in
            .init(request: request, raw: linked)
        })
        guard case .prepared(let prepared) = outcome else { fatalError("display deep links held series history") }
        let receipts = (try object(prepared.archive))["metadataEvidenceBase64"] as! [String]
        check(receipts.count == 1)
        let stored = Data(base64Encoded: (try object(Data(base64Encoded: receipts[0])!))["metadataResponseBase64"] as! String)!
        check(stored.range(of: Data("stremio:///".utf8)) == nil && stored.range(of: Data("?v=2".utf8)) == nil)
        check(stored.range(of: Data("https://imdb.example/title/tt2934286".utf8)) != nil)
        check(stored.range(of: Data(#""original":1e2"#.utf8)) != nil)
        let watches = (try object(prepared.evidence))["watches"] as! [[String: Any]]
        check(Set(watches.compactMap { $0["videoId"] as? String }) == Set((1...5).map { "tt2934286:1:\($0)" }))
        let reopened = try Preparation.replay(archive: prepared.archive, scope: scope, ownerProfileID: owner,
            profileID: owner, verifiedUID: uid, authority: authority)
        check(reopened.evidence == prepared.evidence)
    }

    /// The always-on log names the gate that refused a history import, never the value it refused.
    static func testImportDiagnosticsNameTheGateWithoutValues() async throws {
        typealias Login = OwnerHistoryLoginPreparation
        check(Login.diagnosticReason(VortxNativeOwnerHistorySource.Failure.unsupportedURL) == "source.unsupportedURL")
        check(Login.diagnosticReason(Preparation.Failure.malformedFrame) == "preparation.malformedFrame")
        check(Login.diagnosticReason(XperiencePersistenceFailure.exportBaseUnavailable) == "export.exportBaseUnavailable")
        check(Login.diagnosticReason(OwnerHistoryRawAccountPreparation.Failure.incompatiblePeerBase) == "account.incompatiblePeerBase")
        check(Login.diagnosticReason(OwnerHistoryRawAccountPreparation.Failure.invalidEnvelope) == "account.invalidEnvelope")
        check(Login.diagnosticReason(OwnerHistoryRawAccountPreparation.Failure.providerPending) == "account.providerPending")
        check(Login.diagnosticReason(OwnerHistoryRawAccountPreparation.Failure.providerReconciliationRequired) == "account.providerReconciliationRequired")
        check(Login.diagnosticReason(OwnerHistoryExactJSON.Failure.contradictory) == "json.contradictory")
        check(Login.diagnosticReason(OwnerHistoryRawAccountPreparationWorker.Failure.mainThreadExecution) == "worker.mainThreadExecution")
        check(Login.diagnosticReason(VortxNativeError.closed) == "native.closed")
        check(Login.diagnosticReason(LegacyWatchedBitfieldMigrationEvidence.Failure.malformed("tt0903747 https://x.example/?token=1"))
              == "evidence.malformed")
        check(Login.diagnosticReason(CancellationError()) == "cancelled")
        check(Login.diagnosticReason(URLError(.timedOut)) == "network.\(URLError.Code.timedOut.rawValue)")
        struct Private: Error { let value = "synthetic-private-token" }
        check(Login.diagnosticReason(Private()) == "other.Private")
        let captured = try await stockFrame(library: Data(#"{"result":[]}"#.utf8), addons: stockCollection)
        check(captured.admission == .init(skippedAddons: 1, strippedValues: 2))
        let outcome = try await Preparation.prepare(frame: captured, authority: OwnerPreparationAuthority(),
                                                    fetchMetadata: { _ in fatalError("empty library fetched metadata") })
        check(Login.diagnosticSummary(outcome) == "history=prepared skippedAddons=1 strippedValues=2")
        // A clean collection reports nothing left out and keeps its exact bytes.
        let clean = try await stockFrame(library: Data(#"{"result":[]}"#.utf8), addons: addons)
        check(clean.admission == .init())
        let stored = Data(base64Encoded: (try object(clean.sourceDocument))["addonsResponseBase64"] as! String)!
        check(stored == addons)
    }

    static func main() async throws {
        try await testStockStremioCollectionWithProtectedLocalFilesDoesNotRejectWholeSource()
        try await testAddonProseAroundURLsDoesNotRejectWholeSource()
        try await testMetadataDeepLinksDoNotHoldSeriesHistory()
        try await testImportDiagnosticsNameTheGateWithoutValues()
        try await rawNumericProjectionTests()
        let captured = try frame()
        let authority = OwnerPreparationAuthority()
        let outcome = try await Preparation.prepare(frame: captured, authority: authority, fetchMetadata: { request in
            check(request.scope.profileID == owner && request.scope.ownerProfileID == owner)
            check(request.scope.verifiedStreamingUID == uid && request.addon.transportURL == "https://catalog.example/manifest.json")
            return .init(request: request, raw: metadata)
        })
        guard case .prepared(let first) = outcome else { fatalError("complete original metadata remained pending") }
        let evidence = try object(first.evidence)
        check(Set(evidence.keys) == ["schemaVersion", "scope", "ownerProfileId", "profileId", "verifiedStreamingUid",
                                    "sourceDocumentSha256", "sourceArchiveSha256", "library", "watches", "identityLinks"])
        check(evidence["profileId"] as? String == owner.uuidString)
        let library = evidence["library"] as! [String: Any]
        let items = library["items"] as! [[String: Any]]
        check(Set(items.compactMap { $0["id"] as? String }) == ["ttMovie", "tt2934286"])
        check((library["intents"] as! [Any]).isEmpty) // No invented remove or weak membership epoch.
        let watches = evidence["watches"] as! [[String: Any]]
        let movie = watches.first { $0["metaId"] as? String == "ttMovie" }!
        check((movie["positionMs"] as? NSNumber)?.int64Value == 1234)
        check((movie["lastPlayedAtMs"] as? NSNumber)?.int64Value == 1_704_067_200_000)
        check((movie["durationMs"] as? NSNumber)?.int64Value == 9000 && movie["watched"] as? Bool == true)
        check(watches.contains { $0["metaId"] as? String == "ttRemoved" })
        check(watches.contains { $0["metaId"] as? String == "ttTemporary" })
        let episodes = watches.filter { $0["metaId"] as? String == "tt2934286" }
        check(Set(episodes.compactMap { $0["videoId"] as? String }) == Set((1...5).map { "tt2934286:1:\($0)" }))
        check(episodes.allSatisfy { $0["watched"] as? Bool == true && $0["lastPlayedAtMs"] == nil && $0["markedAtMs"] == nil })
        let reopened = try Preparation.replay(archive: first.archive, scope: scope, ownerProfileID: owner,
            profileID: owner, verifiedUID: uid, authority: authority)
        check(reopened.archive == first.archive && reopened.evidence == first.evidence)
        let sourceFrame = try object(reopened.frame.sourceDocument)
        check(Data(base64Encoded: sourceFrame["libraryResponseBase64"] as! String) == raw)
        check(Data(base64Encoded: sourceFrame["addonsResponseBase64"] as! String) == addons)
        let archive = try object(first.archive)
        let metadataRecords = archive["metadataEvidenceBase64"] as! [String]
        check(metadataRecords.count == 1)
        let receipt = try object(Data(base64Encoded: metadataRecords[0])!)
        check(Data(base64Encoded: receipt["metadataResponseBase64"] as! String) == metadata)
        check((receipt["row"] as? [String: Any])?["kind"] as? String == "owner_account_library")
        do {
            _ = try Preparation.replay(archive: first.archive, scope: scope, ownerProfileID: owner,
                profileID: child, verifiedUID: uid, authority: authority)
            fatalError("owner archive silently retargeted")
        } catch {}
        var missing = archive; missing["metadataEvidenceBase64"] = []
        do {
            _ = try Preparation.replay(archive: encode(missing), scope: scope, ownerProfileID: owner,
                profileID: owner, verifiedUID: uid, authority: authority)
            fatalError("missing exact metadata admitted")
        } catch {}
        var duplicate = archive; duplicate["metadataEvidenceBase64"] = metadataRecords + metadataRecords
        do {
            _ = try Preparation.replay(archive: encode(duplicate), scope: scope, ownerProfileID: owner,
                profileID: owner, verifiedUID: uid, authority: authority)
            fatalError("duplicated metadata admitted")
        } catch {}
        let noRegistry = try frame(registry: Data(#"{"result":{"addons":[]}}"#.utf8))
        let pending = try await Preparation.prepare(frame: noRegistry, authority: authority, fetchMetadata: { _ in
            fatalError("current registry used in place of original source registry")
        })
        guard case .pending(let unresolved) = pending else { fatalError("opaque bitmap acknowledged without metadata") }
        check(unresolved.unresolvedMetadataCount == 1 && unresolved.heldProjectionCount > 0)
        check(unresolved.frame.sourceDocument == noRegistry.sourceDocument)
        let invalidRegistry = try frame(registry: Data(#"{"result":{"addons":[{"transportUrl":"https://catalog.example/manifest.json"}]}}"#.utf8))
        let invalidRegistryOutcome = try await Preparation.prepare(frame: invalidRegistry, authority: authority,
            fetchMetadata: { _ in fatalError("invalid original descriptor authorized metadata") })
        guard case .pending(let invalidRegistryPending) = invalidRegistryOutcome
        else { fatalError("invalid original descriptor acknowledged opaque bitmap") }
        check(invalidRegistryPending.unresolvedMetadataCount == 1 && invalidRegistryPending.heldProjectionCount > 0)
        check(invalidRegistryPending.frame.sourceDocument == invalidRegistry.sourceDocument)
        let stillPending = try await Preparation.resumePending(archive: invalidRegistryPending.archiveCandidate,
            scope: scope, ownerProfileID: owner, profileID: owner, verifiedUID: uid, authority: authority,
            fetchMetadata: { _ in fatalError("retry replaced invalid original descriptor") })
        guard case .pending(let retriedRegistry) = stillPending
        else { fatalError("invalid original descriptor retry acknowledged opaque bitmap") }
        check(retriedRegistry.unresolvedMetadataCount == 1 && retriedRegistry.heldProjectionCount > 0)
        check(retriedRegistry.archiveCandidate == invalidRegistryPending.archiveCandidate)
        check(retriedRegistry.frame.sourceDocument == invalidRegistry.sourceDocument)
        let pendingArchive = try object(unresolved.archiveCandidate)
        check(Data(base64Encoded: pendingArchive["sourceDocumentBase64"] as! String) == noRegistry.sourceDocument)
        do {
            _ = try Preparation.replay(archive: unresolved.archiveCandidate, scope: scope, ownerProfileID: owner,
                profileID: owner, verifiedUID: uid, authority: authority)
            fatalError("pending journal mistaken for complete source archive")
        } catch {}
        let transient = try await Preparation.prepare(frame: captured, authority: authority, fetchMetadata: { _ in
            throw Preparation.Failure.incomplete
        })
        guard case .pending(let retry) = transient else { fatalError("failed metadata request acknowledged") }
        let resumed = try await Preparation.resumePending(archive: retry.archiveCandidate, scope: scope,
            ownerProfileID: owner, profileID: owner, verifiedUID: uid, authority: authority, fetchMetadata: { request in
                check(request.addon.transportURL == "https://catalog.example/manifest.json")
                return .init(request: request, raw: metadata)
            })
        guard case .prepared(let afterRetry) = resumed else { fatalError("original pending source failed to resume") }
        check(afterRetry.frame.sourceDocument == captured.sourceDocument && afterRetry.archive == first.archive)
        check(afterRetry.evidence == first.evidence)
        let shared = try frame(profile: child)
        let sharedOutcome = try await Preparation.prepare(frame: shared, authority: authority, fetchMetadata: { request in
            check(request.scope.profileID == child && request.scope.ownerProfileID == owner)
            return .init(request: request, raw: metadata)
        })
        guard case .prepared(let sharedPrepared) = sharedOutcome else { fatalError("shared initiating profile rejected") }
        check(try object(sharedPrepared.evidence)["profileId"] as? String == child.uuidString)
        let revoked = OwnerPreparationAuthority()
        do {
            _ = try await Preparation.prepare(frame: captured, authority: revoked, fetchMetadata: { request in
                revoked.revoke(); return .init(request: request, raw: metadata)
            })
            fatalError("revoked metadata lease returned ready/pending outcome")
        } catch {}
        let malformed = try frame(library: Data(#"{"result":[{"_id":"ttBad","type":"series","state":{"timeOffset":5000,"lastWatched":"2024-01-01T00:00:00.000Z"}}]}"#.utf8))
        guard case .pending(let held) = try await Preparation.prepare(frame: malformed, authority: authority, fetchMetadata: { _ in fatalError("unexpected metadata") })
        else { fatalError("series progress without video identity acknowledged") }
        check(held.heldProjectionCount > 0 && held.unresolvedMetadataCount == 0)
        for invalid in [
            #"{"result":[{"_id":"bad","type":"series","state":{"watched":17}}]}"#,
            #"{"result":[{"_id":"bad","type":"series","state":17}]}"#,
            #"{"result":[{"_id":"bad","type":"movie","state":{"watched":"unresolvable"}}]}"#
        ] {
            let rawInvalid = Data(invalid.utf8)
            let invalidFrame = try frame(library: rawInvalid)
            guard case .pending(let rowPending) = try await Preparation.prepare(frame: invalidFrame, authority: authority,
                fetchMetadata: { _ in fatalError("malformed row reached metadata network") })
            else { fatalError("malformed row was acknowledged") }
            check(rowPending.heldProjectionCount > 0 && rowPending.frame.sourceDocument == invalidFrame.sourceDocument)
        }
        var twoRows = try object(raw)
        var rows = twoRows["result"] as! [[String: Any]]
        rows.append(["_id": "ttOther", "type": "series", "state": ["watched": "ttOther:1:1:1:unavailable"]])
        twoRows["result"] = rows
        let partialFrame = try frame(library: encode(twoRows))
        let partial = try await Preparation.prepare(frame: partialFrame, authority: authority, fetchMetadata: { request in
            if request.metaID == "tt2934286" { return .init(request: request, raw: metadata) }
            throw Preparation.Failure.incomplete
        })
        guard case .pending(let partialPending) = partial else { fatalError("partial metadata unexpectedly complete") }
        let partialArchive = try object(partialPending.archiveCandidate)
        let acceptedRecords = partialArchive["metadataEvidenceBase64"] as! [String]
        check(acceptedRecords.count == 1)
        var poisoned = try object(Data(base64Encoded: acceptedRecords[0])!)
        var poisonedBody = try object(metadata); poisonedBody["authKey"] = "synthetic-metadata-secret"
        let poisonedBytes = try encode(poisonedBody)
        poisoned["metadataResponseBase64"] = poisonedBytes.base64EncodedString()
        poisoned["metadataResponseSha256"] = SHA256.hash(data: poisonedBytes).map { String(format: "%02x", $0) }.joined()
        do {
            _ = try await Preparation.prepare(frame: partialFrame, authority: authority, archivedMetadata: [encode(poisoned)],
                fetchMetadata: { _ in fatalError("uninspected retained metadata reached retry") })
            fatalError("credential-bearing retained metadata entered a pending archive")
        } catch {}
        print("Owner-specific pure conversion/exact original metadata/offline replay tests passed; no durable ACK claimed")
    }
}
