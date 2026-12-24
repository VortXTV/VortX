import Foundation
import CryptoKit

@main
enum VortxLegacyBootstrapMaterialTests {
    typealias Object = [String: Any]
    static let owner = UserProfile(id: UUID(uuidString: "20000000-0000-0000-0000-000000000001")!, name: "Owner", avatar: "O", isOwner: true)
    static let child = UserProfile(id: UUID(uuidString: "10000000-0000-0000-0000-000000000001")!, name: "Child", avatar: "C")

    static func main() throws {
        try fixtureAndRoster()
        try ownAccountSources()
        try overlayWitnessContract()
        try wholeAccountNodeBudget()
        try savedVersusPlayed()
        try durableHistoryAndClockPolicies()
        try ownerActorTies()
        try descriptorAndRemovalPolicies()
        try websiteIntentV3()
        try watchConsolidation()
        try profilePreferencesAndIdentity()
        try completenessAndClockEvidence()
        try rejectedEvidence()
        try pendingMembershipPreparation()
        try fractionalPlaybackPrecision()
        try conflictingWatchPreparation()
        try legacyAccountHolds()
        try literalAddonManifestArchive()
    }

    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
    }
    static func wholeAccountNodeBudget() throws {
        func nulls(_ count: Int) -> String { "[null" + String(repeating: ",null", count: count - 1) + "]" }
        let largeAccount = Data(("{\"foreign\":" + nulls(110_000) + "}").utf8)
        do { _ = try VortxProfileOverlayWitness.decodeObject(json: largeAccount); preconditionFailure("Standalone node cap changed") }
        catch VortxProfileOverlayWitness.Failure.malformed {}
        let projected = try VortxLegacyBootstrapMaterial.project(document: largeAccount,
            roster: [owner, child], ownerProfileID: owner.id, rosterModifiedSeconds: nil, preparePendingMembership: false)
        let retained = try VortxLegacyBootstrapMaterial.classifyDeferredOwnAccountOverlays(
            document: largeAccount, roster: [owner, child], ownerProfileID: owner.id)
        check(!projected.material.isEmpty && retained.isEmpty, "Cold bootstrap accepts a large whole account")

        let profile = child.id.uuidString
        // A played title contributes to the log, context and retained import, in addition
        // to its library entry. The authenticated baseline is also parsed on its own at boot.
        let ownerKey = owner.id.uuidString
        let watches = (0..<9_300).map { i in
            #"{"metaId":"tt\#(i)","videoId":"tt\#(i)","type":"movie","name":"Movie","poster":null,"positionMs":60000,"durationMs":300000,"lastPlayedAtMs":123,"timesWatched":null,"watched":null,"markedAtMs":null,"resetAtMs":null,"removedAtMs":null}"#
        }.joined(separator: ",")
        let baseline = #"{"schemaVersion":1,"roster":[{"id":"\#(ownerKey)","owner":true,"account":{"kind":"local_only"},"addons":"own"}],"addons":{},"libraries":{},"identityLinks":{},"watches":{"\#(ownerKey)":[\#(watches)]}}"#
        let native = #"{"nativeSync":{"legacyImport":{"baseline":\#(baseline)}}}"#
        let account = try VortxProfileOverlayWitness.decodeAccountObject(json: Data(native.utf8))
        check(account["nativeSync"] != nil, "Large typed history is charged to its bounded account allowance")
        let origins = try VortxLegacyBootstrapMaterial.accountOrigins(Data(baseline.utf8))
        check(origins.isEmpty, "The detached retained baseline can be read on next launch")
        let padding = nulls(250_000)
        let nearLimit = nulls(249_995) // root, two keys and two arrays leave exactly this many ordinary values
        let withTitle = #"{"library":[{"id":"tt1","type":"movie"}],"future":\#(nearLimit)}"#
        let admitted = try VortxProfileOverlayWitness.decodeAccountObject(json: Data(withTitle.utf8))
        check((admitted["library"] as? [Object])?.count == 1, "A real title can coexist with the full ordinary budget")
        // The native carrier keys episode contexts by video, and movies without a
        // video ID by title. The envelope and future array consume the ordinary budget.
        let contextPadding = nulls(249_988)
        func context(_ key: String, _ row: String) -> String {
            #"{"nativeSync":{"watches":{"\#(ownerKey)":{"contexts":{"\#(key)":\#(row)}}}},"future":\#(contextPadding)}"#
        }
        let movie = #"{"type":"movie","metaId":"tt1","name":"It","durationMs":0,"updatedAt":123}"#
        let episode = #"{"type":"series","metaId":"tt2","videoId":"tt2:1:2","name":"Interstellar","durationMs":100,"updatedAt":123}"#
        let explicitMovie = #"{"type":"movie","metaId":"tt1","videoId":"tt3"}"#
        for (key, row) in [("tt2:1:2", episode), ("tt3", explicitMovie), ("tt1", movie)] {
            let json = Data(context(key, row).utf8)
            let account = try? VortxProfileOverlayWitness.decodeAccountObject(json: json)
            guard let native = account?["nativeSync"] as? Object else {
                preconditionFailure("Native context did not match its playback key \(key)")
            }
            let clean = try VortxNativeBootstrapArchive.credentialFreeDocument(["nativeSync": native])
            let preserved = try JSONSerialization.jsonObject(with: clean) as? NSDictionary
            check(preserved?.isEqual(to: ["nativeSync": native]) == true, "Preserve context display names")
        }
        let generated = try material(doc(["library": [Self.movie("tt1", position: 12)]]), roster: [owner])
        guard let history = (generated["watches"] as? [String: [Object]])?[ownerKey]?.first,
              history["metaId"] as? String == "tt1", history["videoId"] == nil else {
            preconditionFailure("A played movie can omit its video ID")
        }
        let encoded = try JSONSerialization.data(withJSONObject: history)
        let retainedPadding = nulls(99_993)
        func retainedWatch(_ row: String) -> Data {
            Data(#"{"watches":{"\#(ownerKey)":[\#(row)]},"future":\#(retainedPadding)}"#.utf8)
        }
        let played = try? VortxProfileOverlayWitness.decodeRetainedBaseline(json: retainedWatch(String(decoding: encoded, as: UTF8.self)))
        check(played != nil, "The detached baseline recognises a movie with only a title ID")
        for row in [#"{"type":"series","metaId":"tt1"}"#, #"{"type":"movie","metaId":"tt1","videoId":null}"#] {
            do {
                _ = try VortxProfileOverlayWitness.decodeRetainedBaseline(json: retainedWatch(row))
                preconditionFailure("Only a movie may omit the video ID")
            } catch VortxProfileOverlayWitness.Failure.malformed {}
        }
        let shapeConfusion = [
            context("tt2", episode),
            context("tt3", movie),
            context("tt1", movie.replacingOccurrences(of: "movie", with: "series")),
            context("tt1", movie.replacingOccurrences(of: "movie", with: "other")),
            context("tt1", explicitMovie),
            context("tt1", #"{"type":"movie","metaId":"tt1","videoId":""}"#),
            context("tt1", #"{"type":"movie","metaId":"tt1","videoId":null}"#),
            context("tt1", #"{"type":"movie","metaId":"tt1","videoId":" "}"#),
            context("tt1", #"{"type":"movie","metaId":"tt1","videoId":1}"#),
            withTitle.replacingOccurrences(of: "movie", with: "unknown"),
            withTitle.replacingOccurrences(of: "tt1", with: "   "),
            withTitle.replacingOccurrences(of: "tt1", with: #"tt\u0000"#),
            withTitle.replacingOccurrences(of: #""movie""#, with: #""movie","foreign":1"#),
            #"{"library":\#(padding)}"#,
            #"{"vortx":{"library":[{"id":"tt1","type":"movie","extra":\#(padding)}]}}"#,
            #"{"nativeSync":{"watches":{"\#(ownerKey)":{"log":{"tt1":{"resume_ms":1,"extra":\#(padding)}}}}}}"#,
            #"{"nativeSync":{"legacyImport":{"baseline":{"watches":{"wrong":[\#(watches)]}}}}}"#,
            #"{"unrelated":{"library":[\#(watches)]}}"#
        ]
        for json in shapeConfusion {
            do {
                _ = try VortxProfileOverlayWitness.decodeAccountObject(json: Data(json.utf8))
                preconditionFailure("An unrecognised path or untyped data consumed library/history capacity")
            } catch VortxProfileOverlayWitness.Failure.malformed {}
        }
        let splitOverlay = "{\"vortx\":{\"byProfile\":{\"\(profile)\":{\"fixture\":\(nulls(60_000))}}},"
            + "\"webProgress\":{\"removed\":{\"byProfile\":{\"\(profile)\":\(nulls(40_000))}}}}"
        for json in [splitOverlay, "{\"foreign\":\(nulls(250_000))}", "{\"x\":9007199254740992}", "{\"x\":1,\"x\":2}"] {
            do {
                _ = try VortxProfileOverlayWitness.decodeAccountObject(json: Data(json.utf8))
                preconditionFailure("Whole account decoder accepted an oversized overlay/account or invalid scalar/key")
            } catch VortxProfileOverlayWitness.Failure.malformed {}
        }
    }
    static func literalAddonManifestArchive() throws {
        // Exercise the actual account-preparation order, not just a handwritten material shape.
        let label = "[4K] Community catalog"
        let description = "{Public} Films and shows"
        let addon: Object = ["transportUrl": "https://addon.example/manifest.json", "manifest": [
            "id": "fixture.community", "version": "1.0.0", "name": label, "description": description
        ]]
        let document = doc(["addons": [addon], "library": [movie()]])
        let clean = try VortxNativeBootstrapArchive.credentialFreeDocument(document)
        let projected = try VortxLegacyBootstrapMaterial.encode(document: clean, roster: [owner, child], ownerProfileID: owner.id,
                                                                rosterModifiedSeconds: 1720000000.1234)
        let result = try JSONSerialization.jsonObject(with: projected) as! Object
        let ownerAddons = (result["addons"] as! [String: Object])[owner.id.uuidString]!
        let manifest = (ownerAddons["items"] as! [Object])[0]["manifest"] as! Object
        check(manifest["name"] as? String == label && manifest["description"] as? String == description,
              "Literal public labels survive the actual legacy projection")
        check((result["roster"] as! [Object]).count == 2, "One display label must not block either profile")
        let archive = try VortxNativeBootstrapArchive.encode(document: clean, material: projected)
        try VortxNativeBootstrapArchive.validate(archive)
        let retained = try VortxNativeBootstrapArchive.encode(document: clean, material: projected, authenticatedSourceArchive: archive)
        try VortxNativeBootstrapArchive.validate(retained)
        let root = try JSONSerialization.jsonObject(with: retained) as! Object
        check(NSDictionary(dictionary: root["legacyImportMaterial"] as! Object).isEqual(to: result),
              "Archive retention does not rewrite legacy evidence")
        check(NSDictionary(dictionary: root["authenticatedSourceArchive"] as! Object).isEqual(to: document),
              "Retained account source preserves labels and unrelated library data")
        print("Issue #263 actual legacy preparation: both profiles, exact manifest labels, library and retained material survive capture/projection/archive validation")
    }
    static func material(_ document: Object, roster: [UserProfile] = [owner, child], modified: Double? = 1720000000.1234,
                         documentData: Data? = nil,
                         deferProfileEdits: Bool = false,
                         ownAccountSources: [VortxLegacyBootstrapMaterial.OwnAccountSource] = [],
                         retainedOwnAccountBaseline: Data? = nil,
                         retainedOwnAccountSourceEnvelopes: [VortxLegacyBootstrapMaterial.RetainedOwnAccountSourceEnvelope] = [],
                         retainedOwnAccountSlotBaselines: [VortxLegacyBootstrapMaterial.RetainedOwnAccountSlotBaseline] = [],
                         deferredOwnAccountOverlays: [VortxLegacyBootstrapMaterial.RetainedOwnAccountOverlayDisposition] = []) throws -> Object {
        let data = try documentData ?? JSONSerialization.data(withJSONObject: document)
        let result = try VortxLegacyBootstrapMaterial.encode(document: data, roster: roster, ownerProfileID: owner.id,
                                                              rosterModifiedSeconds: modified, deferProfileEdits: deferProfileEdits,
                                                              ownAccountSources: ownAccountSources,
                                                              retainedOwnAccountBaseline: retainedOwnAccountBaseline,
                                                              retainedOwnAccountSourceEnvelopes: retainedOwnAccountSourceEnvelopes,
                                                              retainedOwnAccountSlotBaselines: retainedOwnAccountSlotBaselines,
                                                              deferredOwnAccountOverlays: deferredOwnAccountOverlays)
        return try JSONSerialization.jsonObject(with: result) as! Object
    }
    static func doc(_ vortx: Object = [:]) -> Object { ["vortx": vortx] }
    static func movie(_ id: String = "tt123", position: Double = 0) -> Object {
        ["id": id, "type": "movie", "name": "Movie", "poster": "https://example.com/movie.jpg", "t": position,
         "d": 100, "lastWatched": "2026-01-01T00:00:00.123456Z"]
    }
    /// Models the producer boundary exactly: independently authenticated Stremio response bodies
    /// are retained byte-for-byte and put behind a small, token-free carrier. The bootstrapper
    /// never accepts a flattened host reconstruction as account proof.
    static func ownSourceEnvelope(schemaVersion: Int = 1, libraryRows: [Object], addons: [Object], profileOverlay: Object = [:],
                                  libraryResponseExtra: Object = [:], addonsResponseExtra: Object = [:], extraEnvelope: Object = [:]) throws -> Data {
        var libraryResponseObject: Object = ["result": libraryRows]
        var addonsResponseObject: Object = ["result": ["addons": addons]]
        for (key, value) in libraryResponseExtra { libraryResponseObject[key] = value }
        for (key, value) in addonsResponseExtra { addonsResponseObject[key] = value }
        let libraryResponse = try JSONSerialization.data(withJSONObject: libraryResponseObject, options: [.sortedKeys])
        let addonsResponse = try JSONSerialization.data(withJSONObject: addonsResponseObject, options: [.sortedKeys])
        let overlayResponse = try JSONSerialization.data(withJSONObject: profileOverlay, options: [.sortedKeys])
        var envelope: Object = ["schemaVersion": schemaVersion,
                                "libraryResponseBase64": libraryResponse.base64EncodedString(),
                                "addonsResponseBase64": addonsResponse.base64EncodedString(),
                                "profileOverlayBase64": overlayResponse.base64EncodedString()]
        for (key, value) in extraEnvelope { envelope[key] = value }
        return try JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys])
    }
    static func watches(_ material: Object, profile: UserProfile = owner) -> [Object] {
        (material["watches"] as! [String: [Object]])[profile.id.uuidString]!
    }
    /// Issue #262: a unit the projection cannot represent is held, never fatal. The material still
    /// builds, the hold names its reason, and the material is byte-identical on every projection.
    @discardableResult
    static func held(_ document: Object, _ phrase: String, roster: [UserProfile] = [owner, child], modified: Double? = 1720000000.1234,
                     ownAccountSources: [VortxLegacyBootstrapMaterial.OwnAccountSource] = []) throws -> Object {
        let data = try JSONSerialization.data(withJSONObject: document)
        func project() throws -> VortxLegacyBootstrapMaterial.Preparation {
            try VortxLegacyBootstrapMaterial.project(document: data, roster: roster, ownerProfileID: owner.id,
                rosterModifiedSeconds: modified, ownAccountSources: ownAccountSources, preparePendingMembership: false)
        }
        let first = try project(), second = try project()
        check(first.held.contains { $0.reason.contains(phrase) }, "Expected a hold for \(phrase); got \(first.held)")
        check(first.material == second.material, "Holding \(phrase) keeps the material deterministic")
        check(!VortxLegacyBootstrapMaterial.heldSummary(first.held).isEmpty, "Holds summarize for diagnostics")
        return try JSONSerialization.jsonObject(with: first.material) as! Object
    }
    static func fail(_ document: Object, _ phrase: String, roster: [UserProfile] = [owner, child], modified: Double? = 1720000000.1234) throws {
        do { _ = try material(document, roster: roster, modified: modified); preconditionFailure("Expected failure: " + phrase) }
        catch let error as VortxLegacyBootstrapMaterial.ReconciliationRequired {
            check(error.reason.contains(phrase), "Expected \(phrase); got \(error.reason)")
        }
    }
    static func fixtureAndRoster() throws {
        let source = try Data(contentsOf: URL(fileURLWithPath: "app/Tests/Fixtures/legacy-bootstrap-apple.json"))
        var pinned = owner
        pinned.pin = UserProfile.pinHash("1234", profileID: owner.id)
        var kid = child; kid.textScale = 1.15; kid.isKids = true; kid.familyEdit = true
        let data = try VortxLegacyBootstrapMaterial.encode(document: source, roster: [pinned, kid], ownerProfileID: owner.id, rosterModifiedSeconds: 1720000000.1234)
        let result = try JSONSerialization.jsonObject(with: data) as! Object
        let roster = result["roster"] as! [Object]
        check(roster[0]["id"] as? String == owner.id.uuidString, "Actual owner UUID must survive historical owner bucket")
        check(roster[0]["pin"] as? String == pinned.pin, "Salted PIN preserved verbatim")
        check((roster[1]["account"] as! Object)["value"] as? String == owner.id.uuidString, "Shared profile binds actual owner")
        check((roster[1]["settings"] as! Object)["textScale"] as? Int == 1150, "Text scale permille")
        check(result["rosterModifiedSeconds"] as? Double == 1720000000.1234, "Fractional roster clock")
        check(result["settings"] == nil && result["futureDocumentField"] == nil && result["activeProfileId"] == nil, "No full host document in projection")
        let retained = try Data(contentsOf: URL(fileURLWithPath: "app/Tests/Fixtures/legacy-bootstrap-apple.json"))
        check(retained == source, "Pure extractor retains source")
        let addons = (result["addons"] as! [String: Object])[owner.id.uuidString]!
        let descriptor = (addons["items"] as! [Object])[0]
        check((descriptor["manifest"] as! Object)["name"] as? String == "App descriptor", "App descriptor wins")
        check(descriptor["transportUrl"] as? String == "https://example.com/Config%2FAbC/manifest.json", "Configured URL case preserved")
        let rewind = watches(result)[0]
        check(rewind["positionMs"] as? Int == 0 && rewind["lastPlayedAtMs"] as? Double == 1767225600123.75, "Genuine history event clock and zero rewind")
        let overlay = watches(result, profile: child)
        check(overlay.count == 2, "All durable watched entries retained")
        let row = overlay.first { $0["videoId"] as? String == "opaque-episode" }!
        check(row["positionMs"] as? Int == 12345 && row["lastPlayedAtMs"] as? Double == 1767225600123.456, "Original Double precision")
        check(row["markedAtMs"] as? Double == 50.125 && row["resetAtMs"] as? Double == 50.875 && row["watched"] == nil, "Complete rail mark/reset clocks override duplicate durable explicit clocks")
        check(row["name"] as? String == "Fixture Series" && row["poster"] != nil, "Watch context retained")
        check((result["libraries"] as! [String: Object])[child.id.uuidString] == nil, "Overlay cache is not saved membership")
    }
    static func ownAccountSources() throws {
        var own = child; own.usesOwnAccount = true
        let ownURL = "https://own.example.invalid/manifest.json"
        let ownAddon: Object = ["transportUrl": ownURL,
                                "manifest": ["id": "own", "name": "Own", "version": "1.0.0"]]
        let ownMovie: Object = ["_id": "tt-own", "type": "movie", "name": "Own Movie",
                                "poster": "https://own.example.invalid/poster.jpg", "removed": false, "temp": false,
                                "_mtime": "2026-01-01T00:00:00.000Z", "_ctime": "2025-12-31T00:00:00.000Z",
                                "state": ["timeOffset": 3500, "duration": 100000,
                                          "lastWatched": "2026-01-01T00:00:00.123456Z", "video_id": "tt-own",
                                          "timesWatched": 1, "flaggedWatched": 0]]
        let sourceBytes = try ownSourceEnvelope(libraryRows: [ownMovie], addons: [ownAddon])
        let receipt = VortxLegacyBootstrapMaterial.OwnAccountSource(profileID: own.id,
            verifiedStreamingUID: "verified-own-uid", sourceDocument: sourceBytes)
        let root = doc(["library": [movie("tt-root", position: 1)]])

        let emptyOverlay = try JSONSerialization.data(withJSONObject: Object(), options: [.sortedKeys])
        let witnessedV2 = try ownSourceEnvelope(schemaVersion: 2, libraryRows: [ownMovie], addons: [ownAddon])
        let witness = try VortxProfileOverlayWitness.digest(json: emptyOverlay)
        _ = try material(root, roster: [owner, own], ownAccountSources: [.init(profileID: own.id, verifiedStreamingUID: "verified-own-uid", sourceDocument: witnessedV2, profileOverlaySHA256: witness)])
        do { _ = try material(root, roster: [owner, own], ownAccountSources: [.init(profileID: own.id, verifiedStreamingUID: "verified-own-uid", sourceDocument: witnessedV2)]) ; preconditionFailure("v2 witness omitted") }
        catch let error as VortxLegacyBootstrapMaterial.ReconciliationRequired { check(error.reason.contains("v2 requires"), "Fresh v2 source requires its raw-slice witness") }

        // Exercise the actual v2 source path with an overlay whose opaque watched identity is
        // larger than the previously trapping UInt8 boundary. Root/source equality, raw bytes,
        // witness and material projection must all survive intact.
        let largeVideoID = String(repeating: "v", count: 65_536)
        let largeBucket: Object = ["watched": ["tt-own": ["w": [largeVideoID]]]]
        let largeOverlay: Object = ["vortx": ["byProfile": [own.id.uuidString: largeBucket]]]
        let largeOverlayBytes = try JSONSerialization.data(withJSONObject: largeOverlay, options: [.sortedKeys])
        let largeSource = try ownSourceEnvelope(schemaVersion: 2, libraryRows: [ownMovie], addons: [ownAddon], profileOverlay: largeOverlay)
        let largeWitness = try VortxProfileOverlayWitness.digest(json: largeOverlayBytes)
        let largeResult = try material(doc(["byProfile": [own.id.uuidString: largeBucket]]), roster: [owner, own],
                                       ownAccountSources: [.init(profileID: own.id, verifiedStreamingUID: "verified-own-uid",
                                                                  sourceDocument: largeSource, profileOverlaySHA256: largeWitness)])
        let largeProof = ((largeResult["ownAccountSources"] as! [String: Object])[own.id.uuidString]!)
        check(largeProof["profileOverlaySha256"] as? String == largeWitness
              && watches(largeResult, profile: own).contains { $0["videoId"] as? String == largeVideoID },
              "Large authenticated v2 overlay survives source projection without framing truncation")

        do { _ = try material(root, roster: [owner, own]); preconditionFailure("own account without source imported") }
        catch let error as VortxLegacyBootstrapMaterial.ReconciliationRequired {
            check(error.reason.contains("exactly one authenticated"), "Missing own receipt remains closed")
        }
        let result = try material(root, roster: [owner, own], ownAccountSources: [receipt])
        check(result["schemaVersion"] as? Int == 2, "Own-account import upgrades only this material to schema 2")
        let roster = result["roster"] as! [Object]
        let projected = roster.first { $0["id"] as? String == own.id.uuidString }!
        check((projected["account"] as? Object)?["kind"] as? String == "own"
              && (projected["account"] as? Object)?["value"] as? String == "verified-own-uid"
              && projected["addons"] as? String == "own", "Own profile is identity-bound and isolated")
        let sources = result["ownAccountSources"] as! [String: Object]
        let exported = sources[own.id.uuidString]!
        let outputBytes = try JSONSerialization.data(withJSONObject: result)
        check(exported["verifiedStreamingUid"] as? String == "verified-own-uid"
              && exported["sourceDocumentSha256"] as? String == receipt.sourceDocumentSHA256
              && !outputBytes.contains(sourceBytes),
              "Only verified UID and exact source digest leave the caller receipt")
        let addons = (result["addons"] as! [String: Object])[own.id.uuidString]!
        let library = (result["libraries"] as! [String: Object])[own.id.uuidString]!
        check((addons["items"] as! [Object])[0]["transportUrl"] as? String == ownURL
              && (library["items"] as! [Object])[0]["id"] as? String == "tt-own"
              && watches(result, profile: own).first?["metaId"] as? String == "tt-own",
              "Own buckets use only independently fetched account carriers")
        check((result["libraries"] as! [String: Object])[owner.id.uuidString] != nil
              && (result["identityLinks"] as! [String: [[String]]])[own.id.uuidString] == [],
              "Primary bucket is retained and own receipt invents no aliases")

        let nullErrorReceipt = VortxLegacyBootstrapMaterial.OwnAccountSource(profileID: own.id,
            verifiedStreamingUID: "verified-own-uid", sourceDocument: try ownSourceEnvelope(libraryRows: [ownMovie], addons: [ownAddon],
                libraryResponseExtra: ["error": NSNull()], addonsResponseExtra: ["error": NSNull()]))
        _ = try material(root, roster: [owner, own], ownAccountSources: [nullErrorReceipt])
        let unknownResponseReceipt = VortxLegacyBootstrapMaterial.OwnAccountSource(profileID: own.id,
            verifiedStreamingUID: "verified-own-uid", sourceDocument: try ownSourceEnvelope(libraryRows: [ownMovie], addons: [ownAddon],
                libraryResponseExtra: ["lastModified": 1]))
        do { _ = try material(root, roster: [owner, own], ownAccountSources: [unknownResponseReceipt]); preconditionFailure("unknown response metadata imported") }
        catch let error as VortxLegacyBootstrapMaterial.ReconciliationRequired {
            check(error.reason.contains("exact library and add-on responses"), "Only documented null API error metadata is accepted")
        }

        let retainedBaseline = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
        let coldResult = try material(root, roster: [owner, own], retainedOwnAccountBaseline: retainedBaseline)
        let coldSources = coldResult["ownAccountSources"] as! [String: Object]
        check(NSDictionary(dictionary: coldSources[own.id.uuidString]!).isEqual(to: sources[own.id.uuidString]!)
              && NSDictionary(dictionary: (coldResult["addons"] as! [String: Object])[own.id.uuidString]!).isEqual(to: addons)
              && NSDictionary(dictionary: (coldResult["libraries"] as! [String: Object])[own.id.uuidString]!).isEqual(to: library)
              && NSArray(array: watches(coldResult, profile: own)).isEqual(to: watches(result, profile: own))
              && (coldResult["identityLinks"] as! [String: [[String]]])[own.id.uuidString] == [],
              "Validated retained baseline copies the exact own tuple without raw source fabrication")
        var malformedBaseline = result
        var malformedSourceRows = malformedBaseline["ownAccountSources"] as! [String: Object]
        malformedSourceRows[own.id.uuidString] = ["verifiedStreamingUid": "other-uid", "sourceDocumentSha256": receipt.sourceDocumentSHA256]
        malformedBaseline["ownAccountSources"] = malformedSourceRows
        do { _ = try material(root, roster: [owner, own], retainedOwnAccountBaseline: JSONSerialization.data(withJSONObject: malformedBaseline)); preconditionFailure("mismatched retained UID imported") }
        catch let error as VortxLegacyBootstrapMaterial.ReconciliationRequired {
            check(error.reason.contains("complete authenticated profile tuple"), "Retained baseline cannot substitute a mismatched own identity")
        }
        var incompleteBaseline = result
        var incompleteWatches = incompleteBaseline["watches"] as! [String: [Object]]
        incompleteWatches.removeValue(forKey: own.id.uuidString); incompleteBaseline["watches"] = incompleteWatches
        do { _ = try material(root, roster: [owner, own], retainedOwnAccountBaseline: JSONSerialization.data(withJSONObject: incompleteBaseline)); preconditionFailure("partial retained tuple imported") }
        catch let error as VortxLegacyBootstrapMaterial.ReconciliationRequired {
            check(error.reason.contains("complete authenticated profile tuple"), "Retained baseline requires every own typed bucket")
        }

        let overlay: Object = ["vortx": ["byProfile": [own.id.uuidString: ["watched": [
            "tt-own": ["w": ["overlay-video"]]
        ]]]]]
        let rootWithOwnOverlay = doc(["library": [movie("tt-root", position: 1)],
                                      "byProfile": [own.id.uuidString: ["watched": ["tt-own": ["w": ["overlay-video"]]]]]])
        let overlayReceipt = VortxLegacyBootstrapMaterial.OwnAccountSource(profileID: own.id,
            verifiedStreamingUID: "verified-own-uid", sourceDocument: try ownSourceEnvelope(libraryRows: [ownMovie], addons: [ownAddon], profileOverlay: overlay))
        let overlayResult = try material(rootWithOwnOverlay, roster: [owner, own], ownAccountSources: [overlayReceipt])
        check(watches(overlayResult, profile: own).contains { $0["metaId"] as? String == "tt-own" && $0["videoId"] as? String == "overlay-video" && $0["watched"] as? Bool == true },
              "Authenticated UUID-scoped overlay marks survive alongside the independent source")
        let ownSavedOverlay = doc(["byProfile": [own.id.uuidString: ["library": [movie("saved-only")]]]])
        let ownSavedReceipt = VortxLegacyBootstrapMaterial.OwnAccountSource(profileID: own.id,
            verifiedStreamingUID: "verified-own-uid", sourceDocument: try ownSourceEnvelope(
                libraryRows: [ownMovie], addons: [ownAddon], profileOverlay: ownSavedOverlay))
        let savedOnly = try VortxLegacyBootstrapMaterial.prepare(document: JSONSerialization.data(withJSONObject: ownSavedOverlay),
            roster: [owner, own], ownerProfileID: owner.id, ownAccountSources: [ownSavedReceipt], accountID: "account.fixture")
        check(savedOnly.pendingCount == 0, "Independent saved-only source is never deferred into the root ledger")
        check(savedOnly.held.contains { $0.kind == "own_profile_overlay_row" && $0.reason.contains("Saved-only overlay") },
              "Independent saved-only overlay is held in prepare")
        let savedOnlyMaterial = try JSONSerialization.jsonObject(with: savedOnly.material) as! Object
        check(!watches(savedOnlyMaterial, profile: own).contains { $0["metaId"] as? String == "saved-only" }, "Held saved-only row imports nothing")
        var conflictingOwnMovie = ownMovie; conflictingOwnMovie["_id"] = "tmdb:own-alternate"
        let ownConflictReceipt = VortxLegacyBootstrapMaterial.OwnAccountSource(profileID: own.id,
            verifiedStreamingUID: "verified-own-uid", sourceDocument: try ownSourceEnvelope(
                libraryRows: [ownMovie, conflictingOwnMovie], addons: [ownAddon]))
        let ownConflict = try VortxLegacyBootstrapMaterial.prepare(document: JSONSerialization.data(withJSONObject: root),
            roster: [owner, own], ownerProfileID: owner.id, ownAccountSources: [ownConflictReceipt], accountID: "account.fixture")
        check(ownConflict.pendingCount == 0, "Independent conflicting watch source is never deferred into the root ledger")
        check(ownConflict.held.contains { $0.kind == "own_watch" && $0.reason.contains("conflicting title identities") },
              "Independent watch identity conflict is held in prepare")
        let ownConflictMaterial = try JSONSerialization.jsonObject(with: ownConflict.material) as! Object
        check(!watches(ownConflictMaterial, profile: own).contains { $0["videoId"] as? String == "tt-own" }, "Held conflicting unit imports neither side")
        do { _ = try material(root, roster: [owner, own], ownAccountSources: [overlayReceipt]); preconditionFailure("unbound source overlay imported") }
        catch let error as VortxLegacyBootstrapMaterial.ReconciliationRequired {
            check(error.reason.contains("differs from its authenticated source"), "Root own overlay must match its authenticated envelope slice")
        }
        do { _ = try material(rootWithOwnOverlay, roster: [owner, own], retainedOwnAccountBaseline: retainedBaseline); preconditionFailure("retained tuple silently overwrote root overlay") }
        catch let error as VortxLegacyBootstrapMaterial.ReconciliationRequired {
            check(error.reason.contains("requires an authenticated source refresh"), "Retained baseline never discards a live own overlay")
        }
        let retainedOverlayBaseline = try JSONSerialization.data(withJSONObject: overlayResult, options: [.sortedKeys])
        let retainedEnvelope = VortxLegacyBootstrapMaterial.RetainedOwnAccountSourceEnvelope(profileID: own.id,
            sourceDocument: overlayReceipt.sourceDocument)
        let coldOverlay = try material(rootWithOwnOverlay, roster: [owner, own], retainedOwnAccountBaseline: retainedOverlayBaseline,
                                       retainedOwnAccountSourceEnvelopes: [retainedEnvelope])
        check(NSArray(array: watches(coldOverlay, profile: own)).isEqual(to: watches(overlayResult, profile: own)),
              "An archived exact source envelope proves an unchanged cold own overlay without reprojecting its typed tuple")
        do { _ = try material(rootWithOwnOverlay, roster: [owner, own], retainedOwnAccountBaseline: retainedOverlayBaseline,
                              retainedOwnAccountSourceEnvelopes: [.init(profileID: own.id, sourceDocument: receipt.sourceDocument)]); preconditionFailure("wrong archived source digest admitted") }
        catch let error as VortxLegacyBootstrapMaterial.ReconciliationRequired {
            check(error.reason.contains("does not match the acknowledged source digest"), "Cold overlay archive must match the kernel-acknowledged source assertion")
        }
        var changedRootOverlay = rootWithOwnOverlay
        changedRootOverlay["vortx"] = ["library": [movie("tt-root", position: 1)], "byProfile": [own.id.uuidString: ["watched": ["tt-own": ["w": ["newer-overlay-video"]]]]]]
        do { _ = try material(changedRootOverlay, roster: [owner, own], retainedOwnAccountBaseline: retainedOverlayBaseline,
                              retainedOwnAccountSourceEnvelopes: [retainedEnvelope]); preconditionFailure("changed cold overlay admitted") }
        catch let error as VortxLegacyBootstrapMaterial.ReconciliationRequired {
            check(error.reason.contains("differs from its authenticated source"), "Changed own overlay remains pending until a new authenticated source proof exists")
        }

        // A current schema-4 slot is newer than legacyImport.baseline after a same-UID rebind.
        // Its complete typed carrier decides overlay witness admission, but must not relift
        // already acknowledged native events into the older global legacy receipt.
        let witnessedOverlayBytes = try JSONSerialization.data(withJSONObject: overlay, options: [.sortedKeys, .withoutEscapingSlashes])
        let witnessedOverlayReceipt = VortxLegacyBootstrapMaterial.OwnAccountSource(profileID: own.id,
            verifiedStreamingUID: "verified-own-uid", sourceDocument: try ownSourceEnvelope(schemaVersion: 2,
                libraryRows: [ownMovie], addons: [ownAddon], profileOverlay: overlay),
            profileOverlaySHA256: try VortxProfileOverlayWitness.digest(json: witnessedOverlayBytes))
        let witnessedOverlayMaterial = try material(rootWithOwnOverlay, roster: [owner, own], ownAccountSources: [witnessedOverlayReceipt])
        func sourceBaseline(_ material: Object) throws -> Data {
            let id = own.id.uuidString
            let source = (material["ownAccountSources"] as! [String: Object])[id]!
            let carrier: Object = ["source": source,
                                   "addons": (material["addons"] as! [String: Object])[id]!,
                                   "library": (material["libraries"] as! [String: Object])[id]!,
                                   "watches": (material["watches"] as! [String: [Object]])[id]!,
                                   "identityLinks": (material["identityLinks"] as! [String: [[String]]])[id]!]
            return try JSONSerialization.data(withJSONObject: carrier, options: [.sortedKeys, .withoutEscapingSlashes])
        }
        let activeSlot = VortxLegacyBootstrapMaterial.RetainedOwnAccountSlotBaseline(profileID: own.id,
            sourceBaseline: try sourceBaseline(witnessedOverlayMaterial))
        let rootWithOwnOverlayBytes = try JSONSerialization.data(withJSONObject: rootWithOwnOverlay, options: [.sortedKeys, .withoutEscapingSlashes])
        let witnessedDisposition = try VortxLegacyBootstrapMaterial.classifyDeferredOwnAccountOverlays(document: rootWithOwnOverlayBytes,
            roster: [owner, own], ownerProfileID: owner.id, retainedOwnAccountBaseline: retainedOverlayBaseline,
            retainedOwnAccountSlotBaselines: [activeSlot])
        check(witnessedDisposition.count == 1 && witnessedDisposition[0].status == .matchedWitness
              && witnessedDisposition[0].sourceDocumentSHA256 == witnessedOverlayReceipt.sourceDocumentSHA256,
              "The active schema-4 own slot takes precedence over historical legacyImport baseline")
        let slottedCold = try material(rootWithOwnOverlay, roster: [owner, own], documentData: rootWithOwnOverlayBytes, retainedOwnAccountBaseline: retainedOverlayBaseline,
                                       retainedOwnAccountSlotBaselines: [activeSlot], deferredOwnAccountOverlays: witnessedDisposition)
        let historicalOverlayMaterial = try JSONSerialization.jsonObject(with: retainedOverlayBaseline) as! Object
        check(NSDictionary(dictionary: (slottedCold["ownAccountSources"] as! [String: Object])[own.id.uuidString]!).isEqual(to:
              (historicalOverlayMaterial["ownAccountSources"] as! [String: Object])[own.id.uuidString]!),
              "Witness-admitted cold material retains the acknowledged global source tuple")
        for field in ["addons", "libraries", "watches", "identityLinks"] {
            let currentField = try JSONSerialization.data(withJSONObject: slottedCold[field]!, options: [.sortedKeys])
            let acknowledgedField = try JSONSerialization.data(withJSONObject: historicalOverlayMaterial[field]!, options: [.sortedKeys])
            check(currentField == acknowledgedField,
                  "Cold material must not relift already native slot events into legacy " + field)
        }
        let activeEnvelope = VortxLegacyBootstrapMaterial.RetainedOwnAccountSourceEnvelope(profileID: own.id, sourceDocument: witnessedOverlayReceipt.sourceDocument)
        let slottedWithEnvelope = try material(rootWithOwnOverlay, roster: [owner, own], documentData: rootWithOwnOverlayBytes,
            retainedOwnAccountBaseline: retainedOverlayBaseline, retainedOwnAccountSourceEnvelopes: [activeEnvelope],
            retainedOwnAccountSlotBaselines: [activeSlot], deferredOwnAccountOverlays: witnessedDisposition)
        check(NSDictionary(dictionary: slottedWithEnvelope).isEqual(to: slottedCold),
              "Active sealed envelope proves the overlay without relabelling the older typed source")

        // A profile that was shared in the acknowledged migration remains shared in global
        // material after an independent native CAS. A slot is not a new legacy import receipt.
        do {
            _ = try material(root, roster: [owner, own],
                retainedOwnAccountBaseline: Data("{\"schemaVersion\":1}".utf8), retainedOwnAccountSlotBaselines: [activeSlot])
            preconditionFailure("Partial schema-only origin baseline admitted")
        } catch let error as VortxLegacyBootstrapMaterial.ReconciliationRequired {
            check(error.reason.contains("complete baseline"), "Origin classification requires the complete validated material")
        }
        var originalShared = own; originalShared.usesOwnAccount = false
        let oldNoOwnBaseline = try JSONSerialization.data(withJSONObject: material(root, roster: [owner, originalShared]))
        let lateOwnDisposition = try VortxLegacyBootstrapMaterial.classifyDeferredOwnAccountOverlays(document: rootWithOwnOverlayBytes,
            roster: [owner, own], ownerProfileID: owner.id, retainedOwnAccountBaseline: oldNoOwnBaseline,
            retainedOwnAccountSlotBaselines: [activeSlot])
        check(lateOwnDisposition.isEmpty, "A native own slot does not attribute the original shared overlay")
        let lateOwnMaterial = try material(rootWithOwnOverlay, roster: [owner, own], documentData: rootWithOwnOverlayBytes,
                                           retainedOwnAccountBaseline: oldNoOwnBaseline,
                                           retainedOwnAccountSlotBaselines: [activeSlot], deferredOwnAccountOverlays: lateOwnDisposition)
        check(lateOwnMaterial["ownAccountSources"] == nil,
              "A native own slot never adds a source for a baseline-existing shared profile")
        let originalPolicy = (lateOwnMaterial["roster"] as! [Object]).first { $0["id"] as? String == own.id.uuidString }!
        check((originalPolicy["account"] as! Object)["kind"] as? String == "shared",
              "The original global policy survives a native rebind")
        let retainedClockCarrier = Data(("{\"source\":{\"verifiedStreamingUid\":\"verified-own-uid\",\"sourceDocumentSha256\":\""
            + String(repeating: "d", count: 64)
            + "\"},\"addons\":{\"items\":[],\"order\":[],\"intents\":[]},\"library\":{\"items\":[],\"intents\":[]},\"watches\":[{\"metaId\":\"tt-retained-clock-a\",\"type\":\"movie\",\"videoId\":\"tt-retained-clock-a\",\"positionMs\":1,\"lastPlayedAtMs\":0.039304369631583576},{\"metaId\":\"tt-retained-clock-b\",\"type\":\"movie\",\"videoId\":\"tt-retained-clock-b\",\"positionMs\":1,\"lastPlayedAtMs\":0.039304369631583587}],\"identityLinks\":[]}").utf8)
        let retainedClockSlot = VortxLegacyBootstrapMaterial.RetainedOwnAccountSlotBaseline(profileID: own.id,
            sourceBaseline: retainedClockCarrier)
        // Precision is tested through a real historical own tuple; a fake schema-only baseline
        // must not grant permission to promote a current slot into the global import receipt.
        let clockCarrier = try VortxProfileOverlayWitness.decodeObject(json: retainedClockCarrier)
        var clockBaseline = witnessedOverlayMaterial
        for (materialField, carrierField) in [("ownAccountSources", "source"), ("addons", "addons"),
                                               ("libraries", "library"), ("watches", "watches"), ("identityLinks", "identityLinks")] {
            var bucket = clockBaseline[materialField] as! Object
            bucket[own.id.uuidString] = clockCarrier[carrierField]
            clockBaseline[materialField] = bucket
        }
        let retainedClockMaterial = try VortxLegacyBootstrapMaterial.encode(document: try JSONSerialization.data(withJSONObject: root),
            roster: [owner, own], ownerProfileID: owner.id, rosterModifiedSeconds: nil,
            retainedOwnAccountBaseline: JSONSerialization.data(withJSONObject: clockBaseline), retainedOwnAccountSlotBaselines: [retainedClockSlot])
        let retainedClockOutput = try VortxProfileOverlayWitness.decodeObject(json: retainedClockMaterial)
        let retainedClockRows = ((retainedClockOutput["watches"] as? [String: Any])?[own.id.uuidString] as? [[String: Any]])
        let retainedClockA = retainedClockRows?.first { $0["metaId"] as? String == "tt-retained-clock-a" }?["lastPlayedAtMs"] as? NSNumber
        let retainedClockB = retainedClockRows?.first { $0["metaId"] as? String == "tt-retained-clock-b" }?["lastPlayedAtMs"] as? NSNumber
        check(retainedClockA?.doubleValue.bitPattern == 0x3fa41fb3cc50aa01
              && retainedClockB?.doubleValue.bitPattern == 0x3fa41fb3cc50aa03,
              "Retained slot clocks preserve both adjacent shortest-roundtrip binary64 values")
        var partialAbsentBaseline = witnessedOverlayMaterial
        partialAbsentBaseline["ownAccountSources"] = Object()
        do {
            _ = try material(rootWithOwnOverlay, roster: [owner, own], documentData: rootWithOwnOverlayBytes,
                             retainedOwnAccountBaseline: JSONSerialization.data(withJSONObject: partialAbsentBaseline),
                             retainedOwnAccountSlotBaselines: [activeSlot], deferredOwnAccountOverlays: witnessedDisposition)
            preconditionFailure("Partial absent historical tuple admitted through active slot")
        } catch let error as VortxLegacyBootstrapMaterial.ReconciliationRequired {
            check(error.reason.contains("partial absent profile tuple"), "Claimed-but-partial historical own tuple remains closed")
        }

        let changedRootOverlayBytes = try JSONSerialization.data(withJSONObject: changedRootOverlay, options: [.sortedKeys, .withoutEscapingSlashes])
        let changedDisposition = try VortxLegacyBootstrapMaterial.classifyDeferredOwnAccountOverlays(document: changedRootOverlayBytes,
            roster: [owner, own], ownerProfileID: owner.id, retainedOwnAccountBaseline: retainedOverlayBaseline,
            retainedOwnAccountSlotBaselines: [activeSlot])
        check(changedDisposition.count == 1 && changedDisposition[0].status == .changedWitness,
              "A changed raw own overlay remains distinguishably pending against the active slot witness")
        let deferredChanged = try material(changedRootOverlay, roster: [owner, own], documentData: changedRootOverlayBytes, retainedOwnAccountBaseline: retainedOverlayBaseline,
                                           retainedOwnAccountSlotBaselines: [activeSlot], deferredOwnAccountOverlays: changedDisposition)
        check(NSArray(array: watches(deferredChanged, profile: own)).isEqual(to: watches(historicalOverlayMaterial, profile: own))
              && !(watches(deferredChanged, profile: own).contains { $0["videoId"] as? String == "newer-overlay-video" }),
              "A classifier-issued changed disposition preserves the legacy tuple and never acknowledges raw pending overlay")
        let deferredChangedEnvelope = try material(changedRootOverlay, roster: [owner, own], documentData: changedRootOverlayBytes,
            retainedOwnAccountBaseline: retainedOverlayBaseline, retainedOwnAccountSourceEnvelopes: [activeEnvelope],
            retainedOwnAccountSlotBaselines: [activeSlot], deferredOwnAccountOverlays: changedDisposition)
        check(NSDictionary(dictionary: deferredChangedEnvelope).isEqual(to: deferredChanged),
              "Changed raw overlay stays pending even when the prior active envelope is retained")
        do {
            _ = try material(rootWithOwnOverlay, roster: [owner, own], documentData: rootWithOwnOverlayBytes,
                retainedOwnAccountBaseline: retainedOverlayBaseline, retainedOwnAccountSourceEnvelopes: [activeEnvelope],
                retainedOwnAccountSlotBaselines: [activeSlot], deferredOwnAccountOverlays: changedDisposition)
            preconditionFailure("Disposition from a different exact root admitted")
        } catch is VortxLegacyBootstrapMaterial.ReconciliationRequired {}
        do {
            _ = try material(rootWithOwnOverlay, roster: [owner, own], documentData: rootWithOwnOverlayBytes,
                ownAccountSources: [witnessedOverlayReceipt], retainedOwnAccountBaseline: retainedOverlayBaseline,
                retainedOwnAccountSlotBaselines: [activeSlot], deferredOwnAccountOverlays: witnessedDisposition)
            preconditionFailure("Retained disposition borrowed by a fresh authenticated source")
        } catch is VortxLegacyBootstrapMaterial.ReconciliationRequired {}
        let anotherSourceReceipt = VortxLegacyBootstrapMaterial.OwnAccountSource(profileID: own.id,
            verifiedStreamingUID: witnessedOverlayReceipt.verifiedStreamingUID,
            sourceDocument: witnessedOverlayReceipt.sourceDocument + Data(" ".utf8),
            profileOverlaySHA256: witnessedOverlayReceipt.profileOverlaySHA256)
        let anotherSourceMaterial = try material(rootWithOwnOverlay, roster: [owner, own], ownAccountSources: [anotherSourceReceipt])
        let anotherSlot = VortxLegacyBootstrapMaterial.RetainedOwnAccountSlotBaseline(profileID: own.id,
            sourceBaseline: try sourceBaseline(anotherSourceMaterial))
        do {
            _ = try material(rootWithOwnOverlay, roster: [owner, own], documentData: rootWithOwnOverlayBytes,
                retainedOwnAccountBaseline: retainedOverlayBaseline, retainedOwnAccountSlotBaselines: [anotherSlot],
                deferredOwnAccountOverlays: witnessedDisposition)
            preconditionFailure("Disposition from another source digest admitted")
        } catch is VortxLegacyBootstrapMaterial.ReconciliationRequired {}

        let sealedDisposition = try VortxLegacyBootstrapMaterial.classifyDeferredOwnAccountOverlays(document: rootWithOwnOverlayBytes,
            roster: [owner, own], ownerProfileID: owner.id, retainedOwnAccountBaseline: retainedOverlayBaseline,
            retainedOwnAccountSourceEnvelopes: [retainedEnvelope])
        check(sealedDisposition.count == 1 && sealedDisposition[0].status == .matchedSealedEnvelope,
              "An exact retained v1 envelope proves an unchanged overlay without inventing a witness")
        let sealedCold = try material(rootWithOwnOverlay, roster: [owner, own], documentData: rootWithOwnOverlayBytes, retainedOwnAccountBaseline: retainedOverlayBaseline,
                                      deferredOwnAccountOverlays: sealedDisposition)
        check(NSArray(array: watches(sealedCold, profile: own)).isEqual(to: watches(overlayResult, profile: own)),
              "A sealed-envelope disposition permits only the exact retained typed tuple")

        // A different account B selected later in schema-4 is not an update of historical source
        // A. Legacy reconciliation must retain A's tuple/overlay rather than re-importing B under
        // the old root document; only a same-UID active slot may supersede its baseline.
        var reboundCarrier = try JSONSerialization.jsonObject(with: activeSlot.sourceBaseline) as! Object
        var reboundSource = reboundCarrier["source"] as! Object
        reboundSource["verifiedStreamingUid"] = "verified-own-uid-b"
        reboundSource["sourceDocumentSha256"] = String(repeating: "b", count: 64)
        reboundSource["profileOverlaySha256"] = String(repeating: "c", count: 64)
        reboundCarrier["source"] = reboundSource
        let differentUIDSlot = VortxLegacyBootstrapMaterial.RetainedOwnAccountSlotBaseline(profileID: own.id,
            sourceBaseline: try JSONSerialization.data(withJSONObject: reboundCarrier, options: [.sortedKeys, .withoutEscapingSlashes]))
        let differentUIDDisposition = try VortxLegacyBootstrapMaterial.classifyDeferredOwnAccountOverlays(document: rootWithOwnOverlayBytes,
            roster: [owner, own], ownerProfileID: owner.id, retainedOwnAccountBaseline: retainedOverlayBaseline,
            retainedOwnAccountSourceEnvelopes: [retainedEnvelope], retainedOwnAccountSlotBaselines: [differentUIDSlot])
        check(differentUIDDisposition.count == 1 && differentUIDDisposition[0].status == .matchedSealedEnvelope
              && differentUIDDisposition[0].sourceDocumentSHA256 == overlayReceipt.sourceDocumentSHA256,
              "A different-UID active slot cannot shadow the historical legacy source")
        let differentUIDMaterial = try material(rootWithOwnOverlay, roster: [owner, own], documentData: rootWithOwnOverlayBytes,
                                                retainedOwnAccountBaseline: retainedOverlayBaseline,
                                                retainedOwnAccountSourceEnvelopes: [retainedEnvelope],
                                                retainedOwnAccountSlotBaselines: [differentUIDSlot])
        check(((differentUIDMaterial["ownAccountSources"] as! [String: Object])[own.id.uuidString]!)["verifiedStreamingUid"] as? String == "verified-own-uid",
              "A→B active selection does not rewrite historical legacy A reconciliation")
        let missingDisposition = try VortxLegacyBootstrapMaterial.classifyDeferredOwnAccountOverlays(document: rootWithOwnOverlayBytes,
            roster: [owner, own], ownerProfileID: owner.id, retainedOwnAccountBaseline: retainedOverlayBaseline)
        check(missingDisposition.count == 1 && missingDisposition[0].status == .missingWitness,
              "Missing own-source proof is explicit pending state, never treated as an empty overlay")

        var temporary = ownMovie; temporary["_id"] = "tt-temp"; temporary["temp"] = true
        var temporaryState = temporary["state"] as! Object; temporaryState["video_id"] = "tt-temp"; temporary["state"] = temporaryState
        var removed = ownMovie; removed["_id"] = "tt-removed"; removed["removed"] = true
        var removedState = removed["state"] as! Object; removedState["video_id"] = "tt-removed"; removed["state"] = removedState
        let rawLifecycleReceipt = VortxLegacyBootstrapMaterial.OwnAccountSource(profileID: own.id,
            verifiedStreamingUID: "verified-own-uid", sourceDocument: try ownSourceEnvelope(libraryRows: [temporary, removed], addons: [ownAddon]))
        let rawLifecycleResult = try material(root, roster: [owner, own], ownAccountSources: [rawLifecycleReceipt])
        let rawLibrary = (rawLifecycleResult["libraries"] as! [String: Object])[own.id.uuidString]!
        check((rawLibrary["items"] as! [Object]).isEmpty
              && (rawLibrary["intents"] as! [Object]).contains { $0["key"] as? String == "movie:tt-removed" && ($0["removedAtMs"] as? NSNumber)?.doubleValue == 1 },
              "Temporary rows are watch-only and initial removed rows use the explicit weak tombstone")
        check(Set(watches(rawLifecycleResult, profile: own).compactMap { $0["metaId"] as? String }) == ["tt-temp", "tt-removed"],
              "Temporary and removed rows retain independently authenticated watch context")

        let highMilliseconds: Int64 = 9_007_199_254_740_989
        var highState = ownMovie["state"] as! Object
        highState["timeOffset"] = NSNumber(value: highMilliseconds)
        highState["duration"] = NSNumber(value: highMilliseconds)
        var highMovie = ownMovie; highMovie["state"] = highState
        let highReceipt = VortxLegacyBootstrapMaterial.OwnAccountSource(profileID: own.id,
            verifiedStreamingUID: "verified-own-uid", sourceDocument: try ownSourceEnvelope(libraryRows: [highMovie], addons: [ownAddon]))
        let highResult = try material(root, roster: [owner, own], ownAccountSources: [highReceipt])
        let highWatch = watches(highResult, profile: own).first!
        check((highWatch["positionMs"] as? NSNumber)?.int64Value == highMilliseconds
              && (highWatch["durationMs"] as? NSNumber)?.int64Value == highMilliseconds,
              "Own raw millisecond state round-trips exactly at the safe upper bound")

        var sameUID = UserProfile(id: UUID(uuidString: "10000000-0000-0000-0000-000000000002")!, name: "Second", avatar: "S")
        sameUID.usesOwnAccount = true
        let second = VortxLegacyBootstrapMaterial.OwnAccountSource(profileID: sameUID.id,
            verifiedStreamingUID: "verified-own-uid", sourceDocument: try ownSourceEnvelope(libraryRows: [], addons: []))
        let sameUIDResult = try material(root, roster: [owner, own, sameUID], ownAccountSources: [receipt, second])
        check((sameUIDResult["ownAccountSources"] as! [String: Object]).count == 2,
              "Distinct profiles may independently prove the same streaming UID")

        do { _ = try material(root, roster: [owner, own], ownAccountSources: [receipt, receipt]); preconditionFailure("duplicate receipt imported") }
        catch let error as VortxLegacyBootstrapMaterial.ReconciliationRequired {
            check(error.reason.contains("Duplicate own-account"), "Duplicate profile receipt remains ambiguous")
        }
        let invalidUID = VortxLegacyBootstrapMaterial.OwnAccountSource(profileID: own.id,
            verifiedStreamingUID: "uid\n", sourceDocument: sourceBytes)
        do { _ = try material(root, roster: [owner, own], ownAccountSources: [invalidUID]); preconditionFailure("control UID imported") }
        catch let error as VortxLegacyBootstrapMaterial.ReconciliationRequired {
            check(error.reason.contains("verified streaming identity"), "Control-character UID is not an account proof")
        }
        let bytesBefore = Data("[]".utf8)
        let malformed = VortxLegacyBootstrapMaterial.OwnAccountSource(profileID: own.id,
            verifiedStreamingUID: "verified-own-uid", sourceDocument: bytesBefore)
        do { _ = try material(root, roster: [owner, own], ownAccountSources: [malformed]); preconditionFailure("array source imported") }
        catch let error as VortxLegacyBootstrapMaterial.ReconciliationRequired {
            check(error.reason.contains("source envelope"), "Malformed own source is refused")
        }
        check(malformed.sourceDocument == bytesBefore, "Failed own source import preserves caller bytes")
        var credentialRow = ownMovie; credentialRow["authKey"] = "must-reject"
        let credentialReceipt = VortxLegacyBootstrapMaterial.OwnAccountSource(profileID: own.id,
            verifiedStreamingUID: "verified-own-uid", sourceDocument: try ownSourceEnvelope(libraryRows: [credentialRow], addons: [ownAddon]))
        do { _ = try material(root, roster: [owner, own], ownAccountSources: [credentialReceipt]); preconditionFailure("credential source imported") }
        catch let error as VortxLegacyBootstrapMaterial.ReconciliationRequired {
            check(error.reason.contains("Credential-bearing"), "Credential-bearing own source cannot be reduced into a proof")
        }
        let overlaySource = VortxLegacyBootstrapMaterial.OwnAccountSource(profileID: own.id,
            verifiedStreamingUID: "verified-own-uid", sourceDocument: try ownSourceEnvelope(libraryRows: [], addons: [], profileOverlay: ["vortx": ["byProfile": [owner.id.uuidString: Object()]]]))
        do { _ = try material(root, roster: [owner, own], ownAccountSources: [overlaySource]); preconditionFailure("overlay source imported") }
        catch let error as VortxLegacyBootstrapMaterial.ReconciliationRequired {
            check(error.reason.contains("scoped to its authenticated profile"), "Foreign profile overlay cannot masquerade as an independent source")
        }
        let incompleteEnvelope = VortxLegacyBootstrapMaterial.OwnAccountSource(profileID: own.id,
            verifiedStreamingUID: "verified-own-uid", sourceDocument: try JSONSerialization.data(withJSONObject: ["schemaVersion": 1,
                                                                                                        "libraryResponseBase64": "e30=", "addonsResponseBase64": "e30=", "profileOverlayBase64": "e30="]))
        do { _ = try material(root, roster: [owner, own], ownAccountSources: [incompleteEnvelope]); preconditionFailure("incomplete source imported") }
        catch let error as VortxLegacyBootstrapMaterial.ReconciliationRequired {
            check(error.reason.contains("exact library and add-on responses"), "Missing authenticated response cannot become an empty account")
        }
    }

    static func overlayWitnessContract() throws {
        let vectors: [(String, String)] = [
            ("0e999999999999", "d9ca9210c68afc33ceba20ab3a4ee98023c5cbe713b0e47b2651575ef393667d"),
            ("1e-999999999999", "d9ca9210c68afc33ceba20ab3a4ee98023c5cbe713b0e47b2651575ef393667d"),
            ("0.039304369631583587", "bc7474d66abdbee530ba562c8ae4a1cc4eb02da5a64577c6c4e10ca6534c91b9"),
            ("0.84551240822557006", "ebe152da89c8c51f1d336aaab4fb6251ccc0ddf2e423702f3539d41a3adcc78b"),
            ("1.00000000000000011102230246251565404236316680908203125", "c89696df535936b8a46865d7c5fe67fefa2c373f2858d2c42ced36720ee20b23"),
            ("{}", "f3ee41db7e88797180e8b1202101a6daf1b5883944bde95d46e3cd485bd98f2a"),
            ("{\"b\":true,\"a\":\"x/y\",\"n\":null}", "48b922f092adb76b7fcddd4876a9ab2df9432d86dd80fe2a052cb51b23665a5f"),
            ("[-0,0,0.1,1e-7,1.25,9007199254740991]", "6dc7e298ab380f2d71eb83674092f89b1e869df5ae3c9ed460e936e6aaabfff3"),
            ("{\"😀\":\"é/😀\",\"\":\"x\",\"a\":\"\\u0000\"}", "3499509b587f664bd97f6b9b072ee439e1a49c7f5293fb21244f2e64c505b926"),
            ("{\"b\":[2,1],\"a\":{}}", "57a5fd5e71156114902a2d89fc3af92bbd5b6a90c3c6c5b080dcf72e5407a04f"),
            ("{\"a\":{},\"b\":[2,1]}", "57a5fd5e71156114902a2d89fc3af92bbd5b6a90c3c6c5b080dcf72e5407a04f"),
            ("{\"vortx\":{\"byProfile\":{\"11111111-1111-4111-8111-111111111111\":{}}}}", "514bf86ebde04465948d571d0f76b016e6ec2b556cd4a69eae3f6fd915d3d9e8")
        ]
        for (json, digest) in vectors { let actual = try VortxProfileOverlayWitness.digest(json: Data(json.utf8)); check(actual == digest, "Overlay witness vector mismatch") }
        // Swift String equality applies canonical Unicode equivalence. The wire grammar does not:
        // these distinct UTF-8 keys must both remain representable, whereas two spellings of the
        // same decoded key must still be rejected as a duplicate.
        _ = try VortxProfileOverlayWitness.digest(json: Data("{\"é\":1,\"e\\u0301\":2}".utf8))
        let decodedIngress = try VortxProfileOverlayWitness.decodeObject(json: Data("{\"safe\":0.039304369631583587,\"items\":[true,null]}".utf8))
        check((decodedIngress["safe"] as? NSNumber)?.doubleValue.bitPattern == 0x3fa41fb3cc50aa03
              && (decodedIngress["items"] as? [Any])?.count == 2,
              "Strict ingress decoder retains correctly rounded values")
        do { _ = try VortxProfileOverlayWitness.decodeObject(json: Data("{\"é\":1,\"e\\u0301\":2}".utf8)); preconditionFailure("Lossy Unicode dictionary ingress accepted") }
        catch VortxProfileOverlayWitness.Failure.malformed {}
        // Raw JSON may fit the parser's 16 MiB input cap while its typed framing exceeds the same
        // aggregate cap due to tags, lengths and the domain prefix. Ingress must refuse it too.
        let frameOverflow = Data(("{\"x\":\"" + String(repeating: "a", count: 16_777_208) + "\"}").utf8)
        do { _ = try VortxProfileOverlayWitness.decodeObject(json: frameOverflow); preconditionFailure("Ingress accepted an over-limit framed overlay") }
        catch VortxProfileOverlayWitness.Failure.malformed {}
        for json in ["[1e400]", "[9007199254740992]", "[9007199254740991.1]",
                     "[9007199254740991.000000000000000000000000000001]", "{\"a\":1,\"\\u0061\":2}", "[\"\\uD800\"]"] {
            do { _ = try VortxProfileOverlayWitness.digest(json: Data(json.utf8)); preconditionFailure("Invalid overlay witness input accepted") }
            catch VortxProfileOverlayWitness.Failure.malformed {}
        }
        for json in ["[1e-300]", "[0e999]"] { _ = try VortxProfileOverlayWitness.digest(json: Data(json.utf8)) }

        let prefix = Array("vortx.profile-overlay/1".utf8) + [0]
        func u32(_ value: Int) -> [UInt8] {
            [UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16),
             UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]
        }
        for count in [255, 256, 257, 65_535, 65_536] {
            let raw = Array(repeating: "x", count: count).joined()
            let framed = try VortxProfileOverlayWitness.framed(json: Data(("\"" + raw + "\"").utf8))
            check(Array(framed.prefix(prefix.count + 5)) == prefix + [115] + u32(count), "String witness count is big-endian at \(count)")
            check(framed.count == prefix.count + 1 + 4 + count && Array(framed.suffix(count)) == Array(raw.utf8),
                  "String witness payload is retained at \(count)")

            let arrayJSON = "[" + Array(repeating: "0", count: count).joined(separator: ",") + "]"
            let arrayFrame = try VortxProfileOverlayWitness.framed(json: Data(arrayJSON.utf8))
            check(Array(arrayFrame.prefix(prefix.count + 5)) == prefix + [97] + u32(count), "Array witness count is big-endian at \(count)")
            check(arrayFrame.count == prefix.count + 1 + 4 + count * 9 && Array(arrayFrame.suffix(9)) == [100, 0, 0, 0, 0, 0, 0, 0, 0],
                  "Array witness values are framed at \(count)")
        }
        let tooManyObjectEntries = "{" + (0..<50_000).map { "\"k\($0)\":0" }.joined(separator: ",") + "}"
        do { _ = try VortxProfileOverlayWitness.digest(json: Data(tooManyObjectEntries.utf8)); preconditionFailure("Object key nodes were not bounded") }
        catch VortxProfileOverlayWitness.Failure.malformed {}
        do { _ = try VortxProfileOverlayWitness.digest(json: Data(repeating: 32, count: 16_777_217)); preconditionFailure("Oversize source was copied before rejection") }
        catch VortxProfileOverlayWitness.Failure.malformed {}
    }
    static func savedVersusPlayed() throws {
        let saved = try material(doc(["library": [movie()]]))
        check(watches(saved).isEmpty, "Synthetic saved timestamp must not become viewing")
        for seconds in [2.001, 12.345, 100.0] {
            let result = try material(doc(["library": [movie(position: seconds)]]))
            check(watches(result)[0]["positionMs"] as? Int == Int((seconds * 1000).rounded()), "Exact decimal milliseconds")
        }
        var marked = movie(); marked["currentVideoWatched"] = true
        let markedRows = watches(try material(doc(["library": [marked]])))
        check(markedRows[0]["watched"] as? Bool == true && markedRows[0]["lastPlayedAtMs"] == nil, "Mark does not manufacture viewing history")
    }
    static func durableHistoryAndClockPolicies() throws {
        var durable: Object = [:]
        for index in 0..<125 { durable["title-\(index)"] = ["w": ["opaque-\(index)"]] }
        durable["clocked"] = ["w": ["opaque"], "ma": ["opaque": 50.25], "ua": ["opaque": 50.25]]
        durable["zero"] = ["w": ["zero-episode"], "ma": ["zero-episode": 0], "ua": ["zero-episode": 0]]
        durable["null"] = ["w": ["null-episode"], "ma": ["null-episode": NSNull()]]
        let result = try material(doc(["byProfile": [child.id.uuidString: ["watched": durable]]]))
        let rows = watches(result, profile: child)
        check(rows.count == 128, "No 120-row trimming")
        let tie = rows.first { $0["metaId"] as? String == "clocked" }!
        check(tie["markedAtMs"] as? Double == 50.25 && tie["resetAtMs"] as? Double == 50.25 && tie["watched"] == nil, "Overlay strict mark > reset sent to native")
        let zero = rows.first { $0["metaId"] as? String == "zero" }!
        check(zero["watched"] as? Bool == true && zero["markedAtMs"] == nil, "Doc ingress filters zero sentinel clocks before bare watched membership")
        check(rows.first { $0["metaId"] as? String == "null" }?["watched"] as? Bool == true, "Null operation is absent at doc ingress")
        var current = movie(position: 1); current["w"] = [String]()
        let stale = try material(doc(["byProfile": [child.id.uuidString: ["library": [current], "watched": ["tt123": ["w": ["stale-episode"]]]]]]))
        check(watches(stale, profile: child).count == 1, "Durable unclocked set cannot resurrect omitted rail marker")
    }
    static func ownerActorTies() throws {
        func intent(_ watched: Bool, _ actor: String, _ time: Double = 100.25) -> Object {
            ["t": "tt123", "v": "tt123", "w": watched, "u": time, "a": actor]
        }
        for pair in [[intent(true, "a"), intent(false, "z")], [intent(false, "a"), intent(true, "z")]] {
            let result = try material(doc(["library": [movie()], "ownerWatched": ["a": pair[0], "b": pair[1]]]))
            let row = watches(result)[0]
            let expected = pair[1]["w"] as! Bool ? "markedAtMs" : "resetAtMs"
            check(row[expected] as? Double == 100.25 && row.count >= 3, "Actor order controls owner watched ties")
        }
        try held(doc(["library": [movie()], "ownerWatched": ["a": intent(true, "a"), "b": intent(false, "a")]]), "Conflicting owner")
    }
    static func descriptorAndRemovalPolicies() throws {
        let url = "https://example.com/Config/manifest.json"
        let addon: Object = ["transportUrl": url, "manifest": ["id": "fixture", "name": "Fixture", "version": "1.0.0"]]
        for (added, removed) in [(1000.75, 1000.5), (1000.25, 1000.75), (1000.5, 1000.5)] {
            let result = try material(doc(["addons": [addon], "deletedAddonsTs": [url.lowercased(): ["addedAt": added, "removedAt": removed]],
                                           "library": [movie()], "deletedLibraryTs": ["tt123": ["addedAt": added, "removedAt": removed]]]))
            let bucket = (result["addons"] as! [String: Object])[owner.id.uuidString]!
            let intent = (bucket["intents"] as! [Object])[0]
            check(intent["transportUrl"] as? String == url && intent["addedAtMs"] as? Double == added && intent["removedAtMs"] as? Double == removed, "Membership clock order unchanged")
            let library = (result["libraries"] as! [String: Object])[owner.id.uuidString]!
            check((library["intents"] as! [Object])[0]["key"] as? String == "movie:tt123", "Typed library key")
        }
        let removed: Object = ["keys": ["movie\u{1f}imdb:tt123"], "removedAt": 1767225700000.75]
        let result = try material(doc(["byProfile": [child.id.uuidString: ["library": [movie(position: 1)], "removed": [removed]]]]))
        check(watches(result, profile: child)[0]["removedAtMs"] as? Double == 1767225700000.75, "Exact matching title removal")
        check((result["identityLinks"] as! [String: [[String]]])[child.id.uuidString]!.isEmpty, "No invented alias links")
        var other = addon; other["transportUrl"] = url.lowercased()
        try held(doc(["addons": [addon, other], "deletedAddons": [url.lowercased()]]), "Ambiguous legacy add-on")
    }
    static func watchConsolidation() throws {
        var old = movie(position: 12); old["v"] = "tt123"; old["eventEpochMs"] = 1000.125
        var newer = movie(position: 0); newer["v"] = "tt123"; newer["eventEpochMs"] = 1000.875; newer.removeValue(forKey: "d")
        func output(_ rows: [Object]) throws -> Object {
            try material(doc(["byProfile": [UserProfile.ownerID.uuidString: ["ownerHistory": rows]]]))
        }
        let forward = try output([old, newer]), reverse = try output([newer, old])
        let a = watches(forward)[0], b = watches(reverse)[0]
        check(a["positionMs"] as? Int == 0 && a["durationMs"] as? Int == 100000, "Newer zero rewind preserves omitted duration")
        check(NSDictionary(dictionary: a).isEqual(to: b), "Fragment order independence")
        newer["eventEpochMs"] = 1000.125
        try held(doc(["byProfile": [UserProfile.ownerID.uuidString: ["ownerHistory": [old, newer]]]]), "Equal viewing clocks")
    }
    static func websiteIntentV3() throws {
        let url = "https://example.com/Config/manifest.json"
        let addon: Object = ["transportUrl": url, "manifest": ["id": "fixture", "name": "Fixture", "version": "1.0.0"]]
        let v3: Object = ["version": 3, "counter": "18446744073709551614", "eventId": String(repeating: "a", count: 32),
                          "state": "removed", "wallTime": 1000.25, "legacyAddedSeen": 1000.75, "legacyRemovedSeen": 500.5]
        let source = doc(["addons": [addon], "deletedAddonsTs": [url: ["addedAt": 1000.75, "removedAt": 500.5, "intentV3": v3]]])
        let bytes = try JSONSerialization.data(withJSONObject: source, options: [.sortedKeys])
        let result = try material(source, documentData: bytes)
        let bucket = (result["addons"] as! [String: Object])[owner.id.uuidString]!
        let intent = (bucket["intents"] as! [Object])[0]
        check(NSDictionary(dictionary: intent["intentV3"] as! Object).isEqual(to: v3), "All exact typed v3 metadata forwarded")
        check(intent["addedAtMs"] as? Double == 1000.75 && intent["removedAtMs"] as? Double == 500.5, "V3 never fabricates source clocks")
        let retainedBytes = try JSONSerialization.data(withJSONObject: source, options: [.sortedKeys])
        check(retainedBytes == bytes, "Source document bytes remain unchanged")
        for (key, value) in [("version", 4 as Any), ("counter", "01"), ("counter", "18446744073709551615"),
                             ("eventId", "A" + String(repeating: "a", count: 31)), ("wallTime", true), ("future", "unknown")] {
            var invalid = v3; invalid[key] = value
            try held(doc(["addons": [addon], "deletedAddonsTs": [url: ["intentV3": invalid]]]), key == "wallTime" ? "Malformed clock" : "Unsupported add-on intentV3")
        }
        // Authoritative removed v3 can legitimately have no live descriptor, even if its retained
        // old addedAt is larger. A later genuine legacy add still requires a descriptor.
        _ = try material(doc(["deletedAddonsTs": [url: ["addedAt": 1000.75, "removedAt": 500.5, "intentV3": v3]]]))
        try held(doc(["deletedAddonsTs": [url: ["addedAt": 1001.0, "removedAt": 500.5, "intentV3": v3]]]), "Live add-on install")
        var present = v3; present["state"] = "present"
        try held(doc(["deletedAddonsTs": [url: ["intentV3": present]]]), "Live add-on install")
        var older = v3; older["counter"] = "1"; older["legacyAddedSeen"] = 2000.25
        let aliases = try material(doc(["addons": [addon], "deletedAddonsTs": [url: ["intentV3": v3], "HTTPS://Example.COM/Config/manifest.json": ["intentV3": older]]]))
        let aliasIntent = ((aliases["addons"] as! [String: Object])[owner.id.uuidString]!["intents"] as! [Object])[0]["intentV3"] as! Object
        check(aliasIntent["counter"] as? String == v3["counter"] as? String && aliasIntent["legacyAddedSeen"] as? Double == 2000.25,
              "Alias merge keeps causal winner and componentwise observed legacy maxima")
        try held(doc(["addons": [addon], "deletedAddonsTs": [url: ["intentV3": v3], "HTTPS://Example.COM/Config/manifest.json": ["intentV3": present]]]), "Ambiguous legacy add-on intentV3 aliases")
        print("Strict website intentV3 typed forwarding, unchanged clocks, future metadata rejection and descriptor fences passed")
    }
    static func rejectedEvidence() throws {
        var bits = movie(position: 1); bits["watched"] = "opaque-bitfield"
        try held(doc(["library": [bits]]), "bitfield")
        try held(doc(["byProfile": [child.id.uuidString: ["library": [movie()]]]]), "Saved-only overlay")
        try held(doc(["addons": [["transportUrl": "https://example.com/manifest.json"]]]), "manifest reconciliation")
        let fractional = try material(doc(["library": [movie(position: 1.00001)]]))
        check(watches(fractional)[0]["positionMs"] as? Int == 1000,
              "Sub-millisecond playback offset quantizes without changing causal clocks")
        try held(doc(["deletedLibrary": ["tt999"]]), "title-type reconciliation")
        try fail(doc(["library": "not-an-array"]), "Malformed array")
        try held(doc(["byProfile": ["unknown": ["watched": Object()]]]), "unknown profile")
        try fail(doc(["deletedProfiles": [owner.id.uuidString.lowercased()]]), "Owner profile")
        try fail(doc(), "Duplicate", roster: [owner, child, child])
        try fail(doc(), "Invalid clock", modified: .infinity)
        var own = child; own.usesOwnAccount = true
        try fail(doc(), "authenticated streaming-account", roster: [owner, own])
        var ownerOwn = owner; ownerOwn.usesOwnAccount = true
        try fail(doc(), "Owner profile cannot use", roster: [ownerOwn, child])
        for pin in ["1234", "sha256:bad"] { var bad = child; bad.pin = pin; try fail(doc(), "malformed PIN", roster: [owner, bad]) }
        var boolProgress = movie(); boolProgress["t"] = true
        try held(doc(["library": [boolProgress]]), "Malformed clock")
        var numericBool = movie(); numericBool["currentVideoWatched"] = 1
        try held(doc(["library": [numericBool]]), "Malformed boolean")
        var ambiguousSeries = movie(); ambiguousSeries["type"] = "series"; ambiguousSeries["currentVideoWatched"] = true
        try held(doc(["library": [ambiguousSeries]]), "exact video identity")
        ambiguousSeries["v"] = "tt123"
        try held(doc(["library": [ambiguousSeries]]), "Whole-series completion")
        let secret: Object = ["transportUrl": "https://example.com/manifest.json", "manifest": ["id": "fixture", "name": "Fixture", "version": "1.0.0", "accessToken": "sanitized-placeholder"]]
        try held(doc(["addons": [secret]]), "Credential-bearing")
        try held(doc(["byProfile": [child.id.uuidString: ["watched": ["untyped-title": ["w": ["untyped-title"]]]]]]), "Whole-title")
        let deletedID = "30000000-0000-0000-0000-000000000001"
        let result = try material(doc(["deletedProfiles": [deletedID], "byProfile": [deletedID: ["future": "retained in original"]]]))
        check(result["deletedProfileIds"] as? [String] == [deletedID], "Missing deleted rows remain tombstones")
    }

    static func profilePreferencesAndIdentity() throws {
        var main = owner
        main.addonPreferences = ProfileAddonPreferences(disabledAddonURLsOverride: ["HTTPS://Example.COM/OwnerCase/manifest.json"])
        var kid = child
        kid.playback = UserProfile.PlaybackPrefs(audioLang: "en, JA, en", subtitleLang: "hi", forcedPolicy: "auto", subFont: "system", subSize: "normal", subColor: "white", subBackground: "none")
        kid.playback?.maxResolution = 4000
        kid.playback?.maxFileSizeGB = 12.5
        kid.playback?.sourceTypeOrder = ["debrid", "torrent"]
        kid.playback?.includeKeywords = " Atmos, HDR "
        kid.playback?.excludeKeywords = "Cam"
        let result = try material(doc(), roster: [main, kid])
        let profiles = result["roster"] as! [Object]
        let settings = profiles[1]["settings"] as! Object
        check(settings["disabledAddons"] as? [String] == ["https://example.com/OwnerCase/manifest.json"], "Live owner visibility inheritance")
        let ranking = settings["ranking"] as! Object
        check(ranking["max_resolution"] as? String == "2160p" && ranking["max_filesize_gb"] as? Double == 12.5, "Supported ranking fields")
        check(ranking["source_type_order"] == nil && ranking["keyword_include"] as? [String] == ["atmos", "hdr"], "Transport source classes never cast to native quality classes")
        check(ranking["preferred_languages"] as? [String] == ["en", "ja"], "Canonical audio languages only; subtitle preference must not rank audio streams")
        kid.addonPreferences = ProfileAddonPreferences(disabledAddonURLsOverride: [])
        let empty = try material(doc(), roster: [main, kid])["roster"] as! [Object]
        check((empty[1]["settings"] as! Object)["disabledAddons"] as? [String] == [], "Explicit empty visibility override survives")
        let fixedChild = UserProfile(id: UserProfile.ownerID, name: "Historical collision", avatar: "C", pin: UserProfile.pinHash("5678", profileID: UserProfile.ownerID))
        var history = movie(position: 1); history["v"] = "tt123"; history["eventEpochMs"] = 1000.25
        let collision = try material(doc(["byProfile": [UserProfile.ownerID.uuidString: ["ownerHistory": [history]]]]), roster: [owner, fixedChild])
        check(watches(collision).count == 1 && watches(collision, profile: fixedChild).isEmpty, "Historical history bucket does not rekey or overwrite colliding profile")
        var first = movie(position: 1); first["v"] = "same-unit"; first["eventEpochMs"] = 1000.25
        var second = movie("tt999", position: 1); second["v"] = "same-unit"; second["eventEpochMs"] = 1000.75
        try held(doc(["byProfile": [UserProfile.ownerID.uuidString: ["ownerHistory": [first, second]]]]), "conflicting title")
        let typed = try material(doc(["deletedLibraryTs": ["series:removed-id": ["removedAt": 1000.125]]]))
        let library = (typed["libraries"] as! [String: Object])[owner.id.uuidString]!
        check((library["intents"] as! [Object])[0]["key"] as? String == "series:removed-id", "Already typed tombstone retained without guessing")
    }

    static func completenessAndClockEvidence() throws {
        var removed = movie(position: 1); removed["removed"] = true; removed["eventEpochMs"] = 1000.25
        try held(doc(["library": [removed]]), "proven membership tombstone")
        let proven = try material(doc(["library": [removed], "deletedLibraryTs": ["tt123": ["removedAt": 2000.75]]]))
        let library = (proven["libraries"] as! [String: Object])[owner.id.uuidString]!
        check((library["intents"] as! [Object])[0]["removedAtMs"] as? Double == 2000.75, "Removal uses membership clock only")
        var count = movie(); count["timesWatched"] = 2
        let row = watches(try material(doc(["library": [count]])))[0]
        check(row["timesWatched"] as? Int == 2 && row["positionMs"] == nil && row["lastPlayedAtMs"] == nil && row["watched"] == nil, "Count-only metadata remains without fabricated playback")
        let url = "https://example.com/manifest.json"
        var web = doc(["deletedAddonsTs": [url: Object()]])
        web["webAddonRemovals"] = [url]
        try held(web, "Unclocked web add-on")
        try held(doc(["deletedAddons": [url], "deletedAddonsTs": [url: ["removedAt": 0]]]), "zero-stamp add-on")
        try held(doc(["library": [movie()], "deletedLibrary": ["tt123"], "deletedLibraryTs": ["tt123": ["removedAt": 0]]]), "zero-stamp library")
        var old = movie(position: 1); old["w"] = ["stale-episode"]
        var newer = movie(position: 2); newer["w"] = [String](); newer["lastWatched"] = "2026-01-02T00:00:00Z"
        try held(doc(["byProfile": [child.id.uuidString: ["library": [old, newer]]]]), "Duplicate overlay")
        var edits = doc(["library": [movie()]])
        edits["profileEdits"] = ["editedAt": 1720000000000.0, "roster": [["id": child.id.uuidString]], "libraryAdds": [owner.id.uuidString: [["id": "tt123", "type": "movie"]]]]
        _ = try material(edits)
        try fail(edits, "Pending profile roster", modified: 1710000000)
        edits["profileEdits"] = ["editedAt": 1720000000000.0, "libraryAdds": [owner.id.uuidString: [["id": "tt999", "type": "movie"]]]]
        try fail(edits, "absent from resolved saved")
        let deferred = try material(edits, deferProfileEdits: true)
        check(deferred["profileEdits"] == nil && deferred["libraries"] != nil,
              "Explicit deferred website channel is not acknowledged or copied into native material")
        edits["profileEdits"] = ["editedAt": 1720000000000.0, "libraryAdds": [child.id.uuidString: [["id": "tt123", "type": "movie"]]]]
        try fail(edits, "explicit applied receipt")
        edits["profileEdits"] = ["editedAt": 1000, "roster": [["id": "30000000-0000-0000-0000-000000000001"]]]
        try fail(edits, "absent from resolved roster")
        edits["profileEdits"] = ["editedAt": 1000, "roster": [["id": child.id.uuidString, "deleted": true]]]
        try fail(edits, "permanent tombstone")
    }

    static func pendingMembershipPreparation() throws {
        let present = "https://example.com/Present/manifest.json"
        let missing = "https://example.com/Missing/manifest.json"
        let orphanReceipt: Object = ["addedAt": 2000.75, "removedAt": 1000.125]
        let missingLibrary: Object = ["removedAt": 9000.875]
        let addon: Object = ["transportUrl": present, "manifest": ["id": "present", "name": "Present", "version": "1.0.0"]]
        var source = doc(["addons": [addon], "deletedAddonsTs": [missing: orphanReceipt],
                          "deletedLibraryTs": ["untyped-absent": missingLibrary], "deletedLibrary": ["untyped-absent"],
                          "byProfile": [child.id.uuidString: ["library": [movie("saved-only")]]]])
        source["webAddonRemovals"] = [missing]
        let bytes = try JSONSerialization.data(withJSONObject: source, options: [.sortedKeys])
        func prepare(_ data: Data) throws -> VortxLegacyBootstrapMaterial.Preparation {
            try VortxLegacyBootstrapMaterial.prepare(document: data, roster: [owner, child], ownerProfileID: owner.id,
                accountID: "account.fixture")
        }
        let prepared = try prepare(bytes), replay = try prepare(bytes)
        check(prepared.pendingCount == 3 && prepared.pendingMembershipReceipts == replay.pendingMembershipReceipts
              && prepared.material == replay.material, "Preparation is deterministic and retains all unresolved membership categories")
        let native = try JSONSerialization.jsonObject(with: prepared.material) as! Object
        let addonBucket = (native["addons"] as! [String: Object])[owner.id.uuidString]!
        check((addonBucket["items"] as! [Object]).count == 1 && (addonBucket["intents"] as! [Object]).isEmpty,
              "Unresolved installs remain pending without installing, removing, or minting native intent")
        let library = (native["libraries"] as! [String: Object])[owner.id.uuidString]!
        check((library["intents"] as! [Object]).isEmpty && watches(native, profile: child).isEmpty,
              "Untyped removal and saved-only overlay do not manufacture native membership or watches")
        let pending = try JSONSerialization.jsonObject(with: prepared.pendingMembershipReceipts!) as! [Object]
        let addonPending = pending.first { $0["kind"] as? String == "addon_install" }!
        let exact = addonPending["receipt"] as! Object
        check(NSDictionary(dictionary: (exact["deletedAddonsTs"] as! Object)[missing] as! Object).isEqual(to: orphanReceipt)
              && exact["webAddonRemovals"] as? [String] == [missing], "Original orphan clocks and web-removal mention are retained exactly")
        let saved = pending.first { $0["kind"] as? String == "profile_saved_overlay" }!
        check(saved["profileId"] as? String == child.id.uuidString
              && saved["sourceField"] as? String == "/vortx/byProfile/" + child.id.uuidString + "/library/0"
              && NSDictionary(dictionary: saved["receipt"] as! Object).isEqual(to: movie("saved-only")), "Saved-only source row retains profile, concrete path and exact fields")
        check(!String(decoding: prepared.pendingMembershipReceipts!, as: UTF8.self).contains("<captured-profile>"),
              "Pending source locators contain no unresolved profile placeholders")
        let expectedDigest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        check(pending.allSatisfy { $0["sourceDocumentSha256"] as? String == expectedDigest }, "Every pending row binds the exact complete source digest")
        let sourceAfter = try JSONSerialization.data(withJSONObject: source, options: [.sortedKeys])
        check(bytes == sourceAfter, "Preparation never rewrites caller source")
        try held(source, "Live add-on install")
        let noPending = try prepare(JSONSerialization.data(withJSONObject: doc(["addons": [addon]])))
        check(noPending.pendingCount == 0 && noPending.pendingMembershipReceipts == nil, "Complete material has no pending archive")
        let removedV3: Object = ["version": 3, "counter": "7", "eventId": String(repeating: "a", count: 32),
                                 "state": "removed", "wallTime": 2500.875, "legacyRemovedSeen": 0, "legacyAddedSeen": 0]
        let removedPreparation = try prepare(JSONSerialization.data(withJSONObject: doc(["deletedAddonsTs": [missing: ["intentV3": removedV3]]])))
        let removedNative = try JSONSerialization.jsonObject(with: removedPreparation.material) as! Object
        let removedBucket = (removedNative["addons"] as! [String: Object])[owner.id.uuidString]!
        check(removedPreparation.pendingCount == 0 && (removedBucket["intents"] as! [Object]).count == 1,
              "Validated removed v3 receipt remains native without a descriptor")
        var malformedV3 = removedV3; malformedV3["counter"] = "01"
        for malformed: Object in [doc(["deletedLibraryTs": ["missing": ["removedAt": "bad"]]]),
                                   doc(["deletedLibraryTs": ["missing": ["removedAt": 0]], "deletedLibrary": ["missing"]]),
                                   doc(["library": [movie("tt123"), movie("TT123")], "deletedLibraryTs": ["tT123": ["removedAt": 1000.25]]]),
                                   doc(["deletedAddonsTs": [missing: ["addedAt": -1]]]),
                                   doc(["deletedAddonsTs": [missing: ["intentV3": malformedV3]]]),
                                   doc(["byProfile": [child.id.uuidString: ["library": [movie("saved").merging(["credential": "reject"]) { _, new in new }]]]]),
                                   doc(["byProfile": [child.id.uuidString: ["library": [movie("saved").merging(["d": "bad"]) { _, new in new }]]]])] {
            // Pending is not a malformed-input escape hatch: a malformed unit is held, never deferred.
            let outcome = try prepare(JSONSerialization.data(withJSONObject: malformed))
            check(outcome.pendingCount == 0 && outcome.pendingMembershipReceipts == nil && !outcome.held.isEmpty, "Malformed receipt was deferred")
        }
        do {
            _ = try VortxLegacyBootstrapMaterial.prepare(document: bytes, roster: [owner, child], ownerProfileID: owner.id)
            preconditionFailure("Pending receipts lacked authenticated scope")
        } catch is VortxLegacyBootstrapMaterial.ReconciliationRequired {}
        var many: Object = [:]
        for index in 0..<1001 { many["missing-\(index)"] = ["removedAt": 1000.25] }
        let large = try prepare(JSONSerialization.data(withJSONObject: doc(["deletedLibraryTs": many])))
        check(large.pendingCount == 1001, "More than a screenful of pending receipts survives without trimming")
        for index in 1001...VortxLegacyBootstrapMaterial.maximumPendingMembershipReceipts { many["missing-\(index)"] = ["removedAt": 1000.25] }
        let capped = try prepare(JSONSerialization.data(withJSONObject: doc(["deletedLibraryTs": many])))
        check(capped.pendingCount == VortxLegacyBootstrapMaterial.maximumPendingMembershipReceipts
              && capped.held.count == 1 && capped.held[0].reason.contains("count limit"), "Explicit pending count cap holds the overflow")
    }

    /// Issue #262: a 0.4 account carrying rows the native engine cannot represent still loads. Each
    /// such unit is held with a named reason; every other unit imports exactly as before.
    static func legacyAccountHolds() throws {
        let addon: Object = ["transportUrl": "https://example.com/manifest.json",
                             "manifest": ["id": "fixture", "name": "Fixture", "version": "1.0.0"]]
        let urlOnly: Object = ["transportUrl": "https://old.example.com/manifest.json", "name": "Old"]
        let fragment: Object = ["transportUrl": "https://frag.example.com/manifest.json#cfg",
                                "manifest": ["id": "frag", "name": "Frag", "version": "1.0.0"]]
        var channel = movie("yt-channel"); channel["type"] = "channel"; channel["t"] = 0
        var live = movie("iptv-one"); live["type"] = "tv"; live["t"] = 0
        var temporary = movie("tt-temp"); temporary["temp"] = true
        var noVideo = movie("tt-series", position: 42); noVideo["type"] = "series"; noVideo["v"] = ""
        var noClock = movie("tt-noclock", position: 30); noClock["lastWatched"] = ""
        let stray = "30000000-0000-0000-0000-000000000003"
        var picky = child
        picky.playback = UserProfile.PlaybackPrefs(audioLang: "en", subtitleLang: "en", forcedPolicy: "auto", subFont: "system",
                                                   subSize: "medium", subColor: "white", subBackground: "none")
        picky.playback?.maxResolution = 1440
        let source = doc(["library": [movie("tt-kept", position: 12), channel, live, temporary, noVideo, noClock],
                          "addons": [addon, urlOnly, fragment],
                          "deletedProfiles": ["not-a-uuid"],
                          "byProfile": [stray: ["watched": ["tt-stray": ["w": ["tt-stray"]]]],
                                        child.id.uuidString: ["watched": ["tt-child": ["ma": ["tt-child:1:1": 1500.5]]]]]])
        var withOrder = source; withOrder["addonOrder"] = ["https://old.example.com/manifest.json", "https://example.com/manifest.json"]
        let data = try JSONSerialization.data(withJSONObject: withOrder)
        let prepared = try VortxLegacyBootstrapMaterial.project(document: data, roster: [owner, picky], ownerProfileID: owner.id,
            rosterModifiedSeconds: 1720000000.1234, preparePendingMembership: false)
        let result = try JSONSerialization.jsonObject(with: prepared.material) as! Object

        let library = (result["libraries"] as! [String: Object])[owner.id.uuidString]!
        let saved = Set((library["items"] as! [Object]).map { $0["id"] as! String })
        check(saved == ["tt-kept", "tt-series", "tt-noclock"], "Representable titles stay saved, including ones whose progress is held; got \(saved)")
        let ownerWatches = watches(result)
        check(ownerWatches.contains { $0["metaId"] as? String == "tt-kept" && $0["positionMs"] as? Int == 12000 }, "Valid progress imports")
        check(!ownerWatches.contains { ["tt-series", "tt-noclock", "yt-channel", "iptv-one", "tt-temp"].contains($0["metaId"] as? String ?? "") },
              "Held rows and held progress import nothing")
        let addons = (result["addons"] as! [String: Object])[owner.id.uuidString]!
        check((addons["items"] as! [Object]).map { $0["transportUrl"] as! String } == ["https://example.com/manifest.json"], "Only representable add-ons import")
        check(addons["order"] as? [String] == ["https://example.com/manifest.json"], "Add-on order keeps known descriptors only")
        check(watches(result, profile: picky).contains { $0["videoId"] as? String == "tt-child:1:1" }, "A valid profile bucket imports beside a held stray bucket")
        let pickySettings = ((result["roster"] as! [Object]).first { $0["id"] as? String == picky.id.uuidString }!["settings"] as! Object)
        check((pickySettings["ranking"] as! Object)["max_resolution"] == nil, "An unsupported resolution cap keeps the native default")

        let reasons = prepared.held.map { $0.kind + ":" + $0.reason }
        for expected in ["library_row:Unsupported catalog content type", "library_row:Temporary owner-library membership",
                         "library_progress:Series progress or completion requires an exact video identity",
                         "library_progress:Progress lacks a genuine viewing clock",
                         "addon:URL-only add-on requires manifest reconciliation", "addon:Unsupported add-on transport URL",
                         "addon_order:Add-on order has duplicate or unknown descriptors", "deleted_profile:Invalid deleted profile identity",
                         "profile_overlay:Watch carrier references an unknown profile", "profile_setting:Unsupported profile resolution cap"] {
            check(reasons.contains { $0.hasPrefix(expected) }, "Expected hold \(expected); got \(reasons)")
        }
        check(reasons.filter { $0.hasPrefix("library_row:Unsupported catalog content type") }.count == 2, "Each unsupported row holds alone")
        let summary = VortxLegacyBootstrapMaterial.heldSummary(prepared.held)
        check(!summary.contains("tt-") && !summary.contains(stray) && !summary.contains("example.com"), "Hold summary carries no source values: \(summary)")
        check(VortxLegacyBootstrapMaterial.scrubbedReason("Malformed clock tt123:1:2") == "malformed_clock_x", "Source keys scrub out of reasons")
        check(VortxLegacyBootstrapMaterial.scrubbedReason("Malformed object carrier " + stray) == "malformed_object_carrier_x", "Profile IDs scrub out of reasons")

        // A unit is atomic: a progress record that fails after appending one mark leaves nothing behind.
        var partial = movie("tt-partial"); partial["t"] = 0; partial["w"] = ["ep1"]; partial["ma"] = ["ep2": "bad"]
        let rolledBack = try held(doc(["library": [partial]]), "Malformed clock")
        check(!watches(rolledBack).contains { $0["metaId"] as? String == "tt-partial" }, "A held unit's earlier marks are undone")
        check(((rolledBack["libraries"] as! [String: Object])[owner.id.uuidString]!["items"] as! [Object]).count == 1,
              "Membership survives its held progress")
        // A later carrier contradicting an imported title holds only the contradicting row.
        var history = movie("tt-both", position: 5); history["type"] = "series"; history["v"] = "tt-both:1:1"; history["eventEpochMs"] = 2000.5
        let crossed = try held(doc(["library": [movie("tt-both", position: 3)],
                                    "byProfile": [UserProfile.ownerID.uuidString: ["ownerHistory": [history]]]]), "conflicting movie/series ownership")
        check(watches(crossed).count == 1 && watches(crossed)[0]["type"] as? String == "movie", "The first representable title keeps its type")
        print("Issue #262 holds: one unrepresentable unit never stops the account, and a held unit leaves no trace")
    }

    static func fractionalPlaybackPrecision() throws {
        for (seconds, expected) in [(0.00001, 0), (0.0005, 1), (1.00049, 1000), (1.0005, 1001), (1.234567, 1235)] {
            var row = movie(position: seconds); row["d"] = 2.234567
            let projected = watches(try material(doc(["library": [row]])))[0]
            check(projected["positionMs"] as? Int == expected && projected["durationMs"] as? Int == 2235,
                  "Only playback offsets and durations quantize to nearest millisecond")
            check(projected["lastPlayedAtMs"] as? Double == 1767225600123.456, "Causal viewing clock remains exact")
            let overlay = watches(try material(doc(["byProfile": [child.id.uuidString: ["library": [row]]]])), profile: child)
            check(overlay.count == 1 && overlay[0]["positionMs"] as? Int == expected,
                  "Positive raw progress remains genuine even when rounded position is zero")
        }
        try held(doc(["library": [movie(position: 9_007_199_254_741)]]), "Excessive progress")
        var missingClock = movie(position: 0.00001); missingClock.removeValue(forKey: "lastWatched")
        try held(doc(["library": [missingClock]]), "genuine viewing clock")
    }

    static func conflictingWatchPreparation() throws {
        var imdb = movie("tt111", position: 1); imdb["v"] = "same-exact-video"
        var tmdb = movie("tmdb:222", position: 2); tmdb["v"] = "same-exact-video"; tmdb["eventEpochMs"] = 2000.125
        let intent: Object = ["t": "tmdb:222", "v": "same-exact-video", "w": true, "u": 3000.75, "a": "actor"]
        let source = doc(["library": [imdb, movie("tt333", position: 3)],
                          "byProfile": [owner.id.uuidString: ["ownerHistory": [tmdb]]],
                          "ownerWatched": ["original-intent": intent]])
        try held(source, "conflicting title identities")
        let prepared = try VortxLegacyBootstrapMaterial.prepare(document: JSONSerialization.data(withJSONObject: source),
            roster: [owner, child], ownerProfileID: owner.id, accountID: "account.fixture")
        let native = try JSONSerialization.jsonObject(with: prepared.material) as! Object
        check(watches(native).count == 1 && watches(native)[0]["metaId"] as? String == "tt333",
              "Only the entire ambiguous watch unit is deferred; unrelated playback remains")
        let library = (native["libraries"] as! [String: Object])[owner.id.uuidString]!
        check((library["items"] as! [Object]).count == 2, "Watch conflict does not remove saved library membership")
        let pending = try JSONSerialization.jsonObject(with: prepared.pendingMembershipReceipts!) as! [Object]
        check(prepared.pendingCount == 1 && pending[0]["kind"] as? String == "watch_identity_conflict"
              && pending[0]["identity"] as? String == "same-exact-video"
              && pending[0]["sourceField"] as? String == "/vortx/byProfile/" + owner.id.uuidString + "/watch_identity_conflicts",
              "One concretely scoped pending cohort for a conflicting exact video identity")
        let originals = (pending[0]["receipt"] as! Object)["sources"] as! [Object]
        check(originals.count == 3, "Original library, history and owner intent all retained")
        for (path, row) in [("/vortx/library/0", imdb), ("/vortx/byProfile/" + owner.id.uuidString + "/ownerHistory/0", tmdb),
                            ("/vortx/ownerWatched/original-intent", intent)] {
            let retained = originals.first { $0["sourceField"] as? String == path }!
            check(NSDictionary(dictionary: retained["receipt"] as! Object).isEqual(to: row), "Pending watch evidence is original source, never transformed native facts")
        }
        // Source key case is preserved in the pointer even though profile identity is
        // normalized for native state and the outer cohort scope.
        let provenanceChild = UserProfile(id: UUID(uuidString: "ABCDEF12-3456-7890-ABCD-EF1234567890")!, name: "Child", avatar: "C")
        let capturedChildID = provenanceChild.id.uuidString.lowercased()
        let childSource = doc(["byProfile": [capturedChildID: ["library": [imdb, tmdb]]]])
        try held(childSource, "conflicting title identities", roster: [owner, provenanceChild])
        let childPrepared = try VortxLegacyBootstrapMaterial.prepare(document: JSONSerialization.data(withJSONObject: childSource),
            roster: [owner, provenanceChild], ownerProfileID: owner.id, accountID: "account.fixture")
        let childNative = try JSONSerialization.jsonObject(with: childPrepared.material) as! Object
        let childPending = try JSONSerialization.jsonObject(with: childPrepared.pendingMembershipReceipts!) as! [Object]
        check(childPrepared.pendingCount == 1 && watches(childNative, profile: provenanceChild).isEmpty
              && childPending[0]["profileId"] as? String == provenanceChild.id.uuidString
              && childPending[0]["sourceField"] as? String == "/vortx/byProfile/" + provenanceChild.id.uuidString + "/watch_identity_conflicts",
              "Child watch identity conflict is deferred only within its concrete profile scope")
        let childOriginals = (childPending[0]["receipt"] as! Object)["sources"] as! [Object]
        check(childOriginals.count == 2, "Both original child overlay sources are retained")
        for (index, row) in [imdb, tmdb].enumerated() {
            let path = "/vortx/byProfile/" + capturedChildID + "/library/" + String(index)
            let retained = childOriginals.first { $0["sourceField"] as? String == path }
            check(retained != nil && NSDictionary(dictionary: retained!["receipt"] as! Object).isEqual(to: row),
                  "Child conflict provenance resolves to each exact original JSON path and row")
        }
        check(!String(decoding: childPrepared.pendingMembershipReceipts!, as: UTF8.self).contains("<captured-profile>"),
              "Child conflict has no unresolved profile placeholders")
        let savedSource = doc(["byProfile": [capturedChildID: ["library": [movie("saved-only")]]]])
        let savedPrepared = try VortxLegacyBootstrapMaterial.prepare(document: JSONSerialization.data(withJSONObject: savedSource),
            roster: [owner, provenanceChild], ownerProfileID: owner.id, accountID: "account.fixture")
        let savedPending = try JSONSerialization.jsonObject(with: savedPrepared.pendingMembershipReceipts!) as! [Object]
        check(savedPending[0]["profileId"] as? String == provenanceChild.id.uuidString
              && savedPending[0]["sourceField"] as? String == "/vortx/byProfile/" + capturedChildID + "/library/0",
              "Saved overlay source pointer preserves exact captured UUID key casing")
        let historicalID = UserProfile.ownerID.uuidString.lowercased()
        let historicalSource = doc(["library": [imdb], "byProfile": [historicalID: ["ownerHistory": [tmdb]]]])
        let historicalPrepared = try VortxLegacyBootstrapMaterial.prepare(document: JSONSerialization.data(withJSONObject: historicalSource),
            roster: [owner, child], ownerProfileID: owner.id, accountID: "account.fixture")
        let historicalPending = try JSONSerialization.jsonObject(with: historicalPrepared.pendingMembershipReceipts!) as! [Object]
        let historicalOriginals = (historicalPending[0]["receipt"] as! Object)["sources"] as! [Object]
        check(historicalPending[0]["profileId"] as? String == owner.id.uuidString
              && historicalOriginals.contains { $0["sourceField"] as? String == "/vortx/byProfile/" + historicalID + "/ownerHistory/0" },
              "Historical owner source locator is not replaced by the target owner's UUID")
        var brokenIntent = intent; brokenIntent["u"] = 0
        var broken = source; var v = broken["vortx"] as! Object; v["ownerWatched"] = ["original-intent": brokenIntent]; broken["vortx"] = v
        let brokenPrepared = try VortxLegacyBootstrapMaterial.prepare(document: JSONSerialization.data(withJSONObject: broken),
            roster: [owner, child], ownerProfileID: owner.id, accountID: "account.fixture")
        check(brokenPrepared.held.contains { $0.reason.contains("Unclocked owner") }, "Malformed owner intent hidden by conflicting watch deferral")
        check(!String(decoding: brokenPrepared.pendingMembershipReceipts ?? Data(), as: UTF8.self).contains("/vortx/ownerWatched/original-intent"),
              "A held malformed intent is never retained as pending evidence")
        // A compact authenticated source can fan out the same exact raw evidence into many
        // conflicting cohorts. Bound the retained ledger incrementally, before serialization
        // can turn that fan-out into unbounded memory consumption.
        let units = (0..<100).map { "video-\($0)" }
        var largeA = movie("tt111"), largeB = movie("tmdb:222")
        for key in ["t", "d", "lastWatched"] { largeA.removeValue(forKey: key); largeB.removeValue(forKey: key) }
        largeA["w"] = units; largeB["w"] = units
        largeA["sourcePadding"] = String(repeating: "x", count: 500_000)
        largeB["sourcePadding"] = String(repeating: "y", count: 500_000)
        let bounded = try VortxLegacyBootstrapMaterial.prepare(document: JSONSerialization.data(withJSONObject: doc(["library": [largeA, largeB]])),
            roster: [owner, child], ownerProfileID: owner.id, accountID: "account.fixture")
        check(bounded.held.contains { $0.reason.contains("archive limit") }
              && (bounded.pendingMembershipReceipts?.count ?? 0) <= 32 * 1024 * 1024 + 1024 * 1024,
              "Explicit pending byte cap holds the overflow and bounds the retained ledger")
    }
}
