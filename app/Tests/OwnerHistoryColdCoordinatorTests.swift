import Foundation
import XCTest

/// Authored source cases only; UNRUN. These call the actual production pure admission
/// helpers. They are not a mock native validator, transaction authority or cold-mount proof.
final class OwnerHistoryColdCoordinatorTests: XCTestCase {
    private typealias Exact = OwnerHistoryExactJSON
    private let owner = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let child = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    private var scope: VortxAccountScope { .init(account: "cold-source-test", ownerProfileID: owner.uuidString) }
    private func target(_ uid: String = "owner-uid") -> OwnerHistorySessionCoordinator.Target {
        .init(profileID: owner, verifiedUID: uid)
    }
    private func local() throws -> Data {
        let journal = try VortxNativeOwnerHistoryJournal(scope: scope.account, ownerProfileID: owner)
        var value = try Exact.Object(Data("{}".utf8))
        value.set("kind", try Exact.string("vortx.owner-history.local/1"))
        value.set("journalBase64", try Exact.string(journal.encoded().base64EncodedString()))
        value.set("pending", Data("{}".utf8))
        return try value.encoded()
    }
    private func native() throws -> Data {
        var profile = try Exact.Object(Data(#"{"name":"Owner","owner":true,"account":{"kind":"local_only"},"future":{"negativeZero":-0,"wide":9007199254740993}}"#.utf8))
        profile.set("id", try Exact.string(owner.uuidString))
        var record = try Exact.Object(Data("{}".utf8)); record.set("profile", try profile.encoded())
        var profiles = try Exact.Object(Data("{}".utf8)); profiles.set(owner.uuidString, try record.encoded())
        var value = try Exact.Object(Data(#"{"schemaVersion":6,"ownerHistory":{"schemaVersion":1},"future":{"n":-0}}"#.utf8))
        value.set("scope", try Exact.string(scope.account))
        value.set("ownerProfileId", try Exact.string(owner.uuidString))
        value.set("profiles", try profiles.encoded())
        // Deliberately not a full replay fixture. Only coldSnapshot shape is tested here;
        // prepareColdPeer must independently reject this incomplete history.
        return try value.encoded()
    }

    func testExplicitCarrierSelectorRetainsOpaqueBytes() throws {
        let uid = "owner-e\u{301}"
        let bytes = try local()
        let carrier = try OwnerHistoryAccountExport.sourceCarrier(local: bytes, scope: scope, readOwnerUID: uid)
        XCTAssertEqual(Data(try OwnerHistoryAccountExport.readOwnerUID(from: carrier, scope: scope).utf8), Data(uid.utf8))
        XCTAssertEqual(try Exact.canonical(OwnerHistoryAccountExport.localArchive(from: carrier, scope: scope)),
                       try Exact.canonical(bytes))
    }

    func testCarrierRejectsMissingMalformedAndWrongScopeSelector() throws {
        let original = try Exact.Object(OwnerHistoryAccountExport.sourceCarrier(local: local(), scope: scope, readOwnerUID: "owner-uid"))
        var absent = original; absent.remove("readOwnerUID")
        XCTAssertThrowsError(try OwnerHistoryAccountExport.readOwnerUID(from: absent.encoded(), scope: scope))
        var malformed = original; malformed.set("readOwnerUID", Data("7".utf8))
        XCTAssertThrowsError(try OwnerHistoryAccountExport.readOwnerUID(from: malformed.encoded(), scope: scope))
        XCTAssertThrowsError(try OwnerHistoryAccountExport.readOwnerUID(from: original.encoded(),
            scope: .init(account: "another-account", ownerProfileID: owner.uuidString)))
        for uid in ["", "has\ncontrol", String(repeating: "a", count: 1025)] {
            XCTAssertThrowsError(try OwnerHistoryAccountExport.sourceCarrier(local: local(), scope: scope, readOwnerUID: uid))
        }
    }

    func testColdRosterIsExactAuthenticatedNativeProjection() throws {
        let raw = try native()
        let snapshot = try Exact.Object(OwnerHistorySessionCoordinator.coldSnapshot(nativeDocument: raw,
            scope: scope, target: target(), preservedOwnerUID: "owner-uid"))
        XCTAssertEqual(try snapshot.required("nativeSync"), raw)
        let source = try Exact.Object(Exact.Object(Exact.Object(raw).required("profiles")).required(owner.uuidString))
        let roster = try Exact.Object(Exact.Object(snapshot.required("roster")).required("profiles"))
        XCTAssertEqual(try roster.required(owner.uuidString), try source.required("profile"))
        XCTAssertEqual(try snapshot.text("activeProfileId"), owner.uuidString)
        XCTAssertEqual(try Exact.Object(snapshot.required("libraries")).required(owner.uuidString), Data("{}".utf8))
        XCTAssertFalse(try OwnerHistorySessionCoordinator.missingColdOwnerLibrary(snapshot.encoded(), scope: scope))
        var stranded = snapshot
        stranded.set("libraries", Data("{}".utf8))
        XCTAssertTrue(try OwnerHistorySessionCoordinator.missingColdOwnerLibrary(stranded.encoded(), scope: scope))
        stranded.set("activeProfileId", try Exact.string(child.uuidString))
        XCTAssertFalse(try OwnerHistorySessionCoordinator.missingColdOwnerLibrary(stranded.encoded(), scope: scope))
        XCTAssertTrue(String(decoding: try snapshot.encoded(), as: UTF8.self).contains("9007199254740993"))
        XCTAssertTrue(String(decoding: try snapshot.encoded(), as: UTF8.self).contains("-0"))
    }

    func testColdRejectsNonownerAndDifferentOpaqueSelector() throws {
        XCTAssertThrowsError(try OwnerHistorySessionCoordinator.coldSnapshot(nativeDocument: native(),
            scope: scope, target: .init(profileID: child, verifiedUID: "owner-uid"), preservedOwnerUID: "owner-uid"))
        XCTAssertThrowsError(try OwnerHistorySessionCoordinator.coldSnapshot(nativeDocument: native(),
            scope: scope, target: target("e\u{301}"), preservedOwnerUID: "\u{e9}"))
    }

    func testColdRejectsMissingDeletedAndMismatchedOwner() throws {
        var raw = try Exact.Object(native())
        raw.set("profiles", Data("{}".utf8))
        XCTAssertThrowsError(try OwnerHistorySessionCoordinator.coldSnapshot(nativeDocument: raw.encoded(),
            scope: scope, target: target(), preservedOwnerUID: "owner-uid"))
        for change in ["deleted", "id"] {
            var raw = try Exact.Object(native())
            var profiles = try Exact.Object(raw.required("profiles"))
            var record = try Exact.Object(profiles.required(owner.uuidString))
            var profile = try Exact.Object(record.required("profile"))
            if change == "deleted" { profile.set("deleted", Data("true".utf8)) }
            else { profile.set("id", try Exact.string(child.uuidString)) }
            record.set("profile", try profile.encoded()); profiles.set(owner.uuidString, try record.encoded())
            raw.set("profiles", try profiles.encoded())
            XCTAssertThrowsError(try OwnerHistorySessionCoordinator.coldSnapshot(nativeDocument: raw.encoded(),
                scope: scope, target: target(), preservedOwnerUID: "owner-uid"))
        }
    }

    func testColdDoesNotPromoteLegacySchemaOrInventHistory() throws {
        var raw = try Exact.Object(native()); raw.set("schemaVersion", Data("5".utf8))
        XCTAssertThrowsError(try OwnerHistorySessionCoordinator.coldSnapshot(nativeDocument: raw.encoded(),
            scope: scope, target: target(), preservedOwnerUID: "owner-uid"))
        raw.set("schemaVersion", Data("6".utf8)); raw.remove("ownerHistory")
        XCTAssertThrowsError(try OwnerHistorySessionCoordinator.coldSnapshot(nativeDocument: raw.encoded(),
            scope: scope, target: target(), preservedOwnerUID: "owner-uid"))
    }

    func testStoredOwnerSelectorSurvivesChildOwnSelection() throws {
        let selected = OwnerHistorySessionCoordinator.Target(profileID: child, verifiedUID: "child-own-uid")
        XCTAssertEqual(try OwnerHistorySessionCoordinator.initialReadOwnerUID(stored: "owner-uid",
            supplied: nil, target: selected, scope: scope), "owner-uid")
        XCTAssertEqual(try OwnerHistorySessionCoordinator.initialReadOwnerUID(stored: nil,
            supplied: "owner-uid", target: selected, scope: scope), "owner-uid")
        XCTAssertThrowsError(try OwnerHistorySessionCoordinator.initialReadOwnerUID(stored: nil,
            supplied: nil, target: selected, scope: scope))
    }

    func testWarmOwnerFallbackAndOpaqueMismatch() throws {
        XCTAssertEqual(try OwnerHistorySessionCoordinator.initialReadOwnerUID(stored: nil,
            supplied: nil, target: target(), scope: scope), "owner-uid")
        XCTAssertThrowsError(try OwnerHistorySessionCoordinator.initialReadOwnerUID(stored: "e\u{301}",
            supplied: "\u{e9}", target: target(), scope: scope))
    }

    func testFullAccountUnknownNumbersStayRaw() throws {
        let account = try OwnerHistoryAccountExport(completeAccountPlaintext:
            Data(#"{"nativeSync":{"schemaVersion":6,"ownerHistory":{}},"nativeOwnerHistorySources":{},"future":{"negativeZero":-0,"wide":9007199254740993}}"#.utf8))
        let raw = try Exact.Object(account.cloudPlaintext(writeV2: false))
        XCTAssertEqual(try raw.required("future"), Data(#"{"negativeZero":-0,"wide":9007199254740993}"#.utf8))
    }

    func testPendingLegacyCarrierRemainsLocalWithoutSchemaPromotion() throws {
        let carrier = try OwnerHistoryAccountExport.sourceCarrier(local: local(), scope: scope, readOwnerUID: "owner-uid")
        var raw = try Exact.Object(Data(#"{"nativeSync":{"schemaVersion":5},"future":-0}"#.utf8))
        raw.set(OwnerHistoryAccountExport.archiveKey, carrier)
        let account = try OwnerHistoryAccountExport(completeAccountPlaintext: raw.encoded())
        let cloud = try Exact.Object(account.cloudPlaintext(writeV2: false))
        XCTAssertNil(cloud[OwnerHistoryAccountExport.archiveKey])
        XCTAssertEqual(try cloud.required("nativeSync"), Data(#"{"schemaVersion":5}"#.utf8))
        XCTAssertEqual(try cloud.required("future"), Data("-0".utf8))
        XCTAssertEqual(try Exact.Object(account.encoded()).required(OwnerHistoryAccountExport.archiveKey), carrier)
    }

    private var path: String { "/libraries/p~1~0/records/movie:t~1~0/value" }
    private var sourceID: String { String(repeating: "a", count: 64) }
    private var descriptor: String { #""kind":"standard","id":"t/~","type":"movie","name":"Title""# }
    private var bad: String { #", "genres":["Drama"],"vortxGenreFact":null"# }
    private var good: String { #","genres":["Drama"],"vortxGenreFact":{"value":["Drama"],"observedAt":9}"# }

    private func document(_ fields: String = "") -> String {
        #"{"libraries":{"p/~":{"records":{"movie:t/~":{"value":{\#(descriptor)\#(fields)},"valueAt":8}}}},"watches":{"clock":-0.0,"wide":9007199254740993}}"#
    }

    private func checkRead(_ raw: String, _ typed: String, paths: [String]? = nil, declaration: Data? = nil,
                           purpose: String = "session_merge_peer", peer: Bool = true,
                           capabilities: String = "{}") throws -> Data {
        var check = try Exact.Object(Data("{}".utf8))
        check.set("purpose", try Exact.string(purpose))
        check.set("candidateState", Data(#"{"nativeSync":\#(typed)}"#.utf8))
        check.set("peer", Data(capabilities.utf8))
        check.set("incomingNative", Data(typed.utf8))
        if let paths { check.set("droppedGenreFacts", try JSONEncoder().encode(paths)) }
        if let declaration { check.set("droppedGenreFacts", declaration) }
        return try OwnerHistorySessionCoordinator.authenticatedPeerNative(check, original: Data(raw.utf8),
            capabilities: peer ? Data("{}".utf8) : nil)
    }

    func testGenreDropColdConservationRetainsUnknownRawBytesAndInstallsTypedRead() throws {
        var raw = try Exact.Object(Data(document(bad).utf8))
        let unknown = Data(#"{ "wide" : 18446744073709551615, "n": -0.0 }"#.utf8)
        raw.set("futureNative", unknown)
        let original = String(decoding: try raw.encoded(), as: UTF8.self)
        for purpose in ["session_open_input", "session_open_normalized"] {
            let checked = try checkRead(original, document(), paths: [path], purpose: purpose, peer: false)
            let state = Data(#"{"roster":{"profiles":{}},"libraries":{},"nativeSync":\#(document())}"#.utf8)
            let snapshot = try Exact.Snapshot.conservingColdNativeState(originalNative: checked, normalizedState: state,
                witnessID: "fixture", fence: Data("{}".utf8))
            let retained = try Exact.Object(snapshot.nativeSyncBytes)
            XCTAssertEqual(retained["futureNative"], unknown)
            XCTAssertEqual(retained["libraries"], try Exact.Object(Data(document().utf8))["libraries"])
            XCTAssertThrowsError(try checkRead(original, document(), purpose: purpose, peer: false))
            XCTAssertThrowsError(try checkRead(original, document().replacingOccurrences(of: "-0.0", with: "0.0"),
                paths: [path], purpose: purpose, peer: false))
        }
        XCTAssertThrowsError(try checkRead(original, document(), paths: [path]))
    }

    func testGenreDropPeerKeepsOldPinStrictAndAuthenticatesCapabilities() throws {
        for fields in ["", good, #","genres":["Drama"]"#] {
            let text = document(fields)
            XCTAssertEqual(try checkRead(text, text), Data(text.utf8))
            XCTAssertEqual(try checkRead(text, text, paths: []), Data(text.utf8))
            XCTAssertThrowsError(try checkRead(text, text, paths: [path]))
        }
        for fields in [bad, #","vortxGenreFact":"bad""#, #","genres":[[[[["Drama"]]]]]"#,
                       #","genres":["Drama"],"vortxGenreFact":{"observedAt":18446744073709551615,"value":["Drama"]}"#] {
            let raw = document(fields)
            XCTAssertThrowsError(try checkRead(raw, document()))
            XCTAssertThrowsError(try checkRead(raw, document(), paths: []))
            let result = try checkRead(raw, document(), paths: [path])
            XCTAssertEqual(try Exact.canonical(result), try Exact.canonical(Data(document().utf8)))
        }
        XCTAssertThrowsError(try checkRead(document(bad), document(), paths: [path], capabilities: #"{"schema":7}"#))
        for purpose in ["session_merge", "session_import", "session_source_transition", "session_open_input"] {
            XCTAssertThrowsError(try checkRead(document(bad), document(), paths: [path], purpose: purpose))
        }
        XCTAssertThrowsError(try checkRead(document(bad), document(), paths: [path], peer: false))
    }

    func testGenreDropCannotMaskTheUnionOrReuseTheDeclaration() throws {
        let verified = Data(document(good).utf8)
        var check = try Exact.Object(Data(#"{"purpose":"session_merge"}"#.utf8))
        check.set("candidateState", verified)
        try OwnerHistorySessionCoordinator.requireSameUnion(check, verified: verified)
        check.set("candidateState", Data(document().utf8))
        XCTAssertThrowsError(try OwnerHistorySessionCoordinator.requireSameUnion(check, verified: verified))
        check.set("candidateState", verified)
        check.set("droppedGenreFacts", try JSONEncoder().encode([path]))
        XCTAssertThrowsError(try OwnerHistorySessionCoordinator.requireSameUnion(check, verified: verified))
        check.remove("droppedGenreFacts")
        check.set("purpose", try Exact.string("session_merge_peer"))
        XCTAssertThrowsError(try OwnerHistorySessionCoordinator.requireSameUnion(check, verified: verified))
    }

    func testGenreDropPeerOnlyAllowsExactSidecarReduction() throws {
        let future = good.replacingOccurrences(of: #""observedAt":9"#, with: #""observedAt":9,"source":"catalog""#)
        let result = try checkRead(document(future), document(good), paths: [path])
        XCTAssertEqual(try Exact.canonical(result), try Exact.canonical(Data(document(good).utf8)))
        for fields in [good.replacingOccurrences(of: "9", with: "8"),
                       good.replacingOccurrences(of: "Drama", with: "Other"),
                       good.replacingOccurrences(of: "9", with: "9.0"),
                       #","genres":["Drama"]"#, #","vortxGenreFact":null"#, future] {
            XCTAssertThrowsError(try checkRead(document(future), document(fields), paths: [path]))
        }
        for clock in ["0", "9007199254740991", "-1", "9.0"] {
            XCTAssertThrowsError(try checkRead(document(future.replacingOccurrences(of: ":9", with: ":" + clock)),
                document(good.replacingOccurrences(of: ":9", with: ":" + clock)), paths: [path]))
        }
        for payload in ["null", "[[[[[]]]]]", String(repeating: "x", count: 8192).debugDescription] {
            XCTAssertThrowsError(try checkRead(document(future.replacingOccurrences(of: #"["Drama"]"#, with: payload)),
                document(good.replacingOccurrences(of: #"["Drama"]"#, with: payload)), paths: [path]))
        }
        XCTAssertThrowsError(try checkRead(document(bad), document(#","genres":["Drama"]"#), paths: [path]))
        XCTAssertThrowsError(try checkRead(document(), document(good), paths: [path]))
    }

    func testGenreDropPeerRejectsUnlistedStateAndDescriptorChanges() throws {
        for (from, to) in [("Title", "Other"), ("-0.0", "0.0"), ("9007199254740993", "9007199254740992"),
                           (#""valueAt":8"#, #""valueAt":9"#), (#""name":"Title""#, #""name":"Title","new":true"#)] {
            XCTAssertThrowsError(try checkRead(document(bad), document().replacingOccurrences(of: from, with: to),
                paths: [path]))
        }
        for (from, to) in [("standard", "native_magnet"), (#""id":"t/~""#, #""id":"other""#),
                           (#""name":"Title""#, #""name":42"#)] {
            XCTAssertThrowsError(try checkRead(document(bad).replacingOccurrences(of: from, with: to),
                document().replacingOccurrences(of: from, with: to), paths: [path]))
        }
        XCTAssertThrowsError(try checkRead(document(bad + #","future":true"#), document(), paths: [path]))
        XCTAssertThrowsError(try checkRead(document(bad + #","genres":["Drama"]"#), document(), paths: [path]))
        let other = #"{"invented":{"kind":"standard","id":"t","name":"Title","type":"movie""#
        XCTAssertThrowsError(try checkRead(other + bad + "}}", other + "}}", paths: ["/invented"]))
    }

    func testGenreDropPeerMatchesExactlyTheMutableAndImmutableLibraryPaths() throws {
        let slot = "own:" + sourceID
        let paths = [
            "/accountSlots/p/slots/shared/library/records/movie:t~1~0/value",
            "/accountSlots/p/slots/" + slot + "/sourceBaseline/library/items/0",
            "/legacyImport/baseline/libraries/p/items/0", "/legacyImport/baseline/libraries/p/items/1",
            "/ownerHistory/sources/sources/" + sourceID + "/library/items/0"
        ]
        func carrier(_ fields: String) -> String {
            let value = "{" + descriptor + fields + "}"
            return """
            {"accountSlots":{"p":{"slots":{
                "shared":{"library":{"records":{"movie:t/~":{"value":\(value)}}}},
                "\(slot)":{"sourceBaseline":{"library":{"items":[\(value)]}}}
            }}},
            "legacyImport":{"baseline":{"libraries":{"p":{"items":[\(value),\(value)]}}}},
            "ownerHistory":{"sources":{"sources":{"\(sourceID)":{"library":{"items":[\(value)]}}}}}}
            """
        }
        let result = try checkRead(carrier(bad), carrier(""), paths: paths)
        XCTAssertEqual(try Exact.canonical(result), try Exact.canonical(Data(carrier("").utf8)))
        for index in paths.indices {
            var missing = paths
            missing.remove(at: index)
            XCTAssertThrowsError(try checkRead(carrier(bad), carrier(""), paths: missing))
        }
        for invalid in ["-1", "01", "+1", "-", "2147483648", "2", ""] {
            var malformed = paths
            malformed[3] = "/legacyImport/baseline/libraries/p/items/" + invalid
            XCTAssertThrowsError(try checkRead(carrier(bad), carrier(""), paths: malformed))
        }
        let future = good.replacingOccurrences(of: #""observedAt":9"#, with: #""observedAt":9,"future":1"#)
        XCTAssertThrowsError(try checkRead(carrier(future), carrier(good), paths: paths))
        let wrong = paths.map { $0.replacingOccurrences(of: sourceID, with: "invalid") }
        XCTAssertThrowsError(try checkRead(carrier(bad).replacingOccurrences(of: sourceID, with: "invalid"),
            carrier("").replacingOccurrences(of: sourceID, with: "invalid"), paths: wrong))
    }

    func testGenreDropPeerRejectsMalformedAmbiguousAndExcessiveDeclarations() throws {
        for pointer in ["", "/", String(path.dropFirst()), path + "/genres", path + "/",
                        path.replacingOccurrences(of: "~0", with: "~2"),
                        path.replacingOccurrences(of: "~0", with: "~"),
                        path.replacingOccurrences(of: "~1", with: "/")] {
            XCTAssertThrowsError(try checkRead(document(bad), document(), paths: [pointer]))
        }
        for declaration in ["null", "{}", "[false]", "[{}]", #"["bad",42]"#] {
            XCTAssertThrowsError(try checkRead(document(), document(), declaration: Data(declaration.utf8)))
        }
        XCTAssertThrowsError(try checkRead(document(bad), document(), paths: [path, path]))
        let alias = path.replacingOccurrences(of: "p~1~0", with: "e\u{301}")
        XCTAssertThrowsError(try checkRead(document(bad).replacingOccurrences(of: "p/~", with: "\u{e9}"),
            document().replacingOccurrences(of: "p/~", with: "\u{e9}"), paths: [alias]))
        let large = String(repeating: "x", count: 4096)
        XCTAssertThrowsError(try checkRead(document(bad).replacingOccurrences(of: "p/~", with: large),
            document().replacingOccurrences(of: "p/~", with: large),
            paths: [path.replacingOccurrences(of: "p~1~0", with: large)]))
        XCTAssertThrowsError(try checkRead(document(), document(), paths: (0...4096).map { path + String($0) }))
        XCTAssertThrowsError(try checkRead(document(), document(),
            declaration: Data(("[" + String(repeating: " ", count: 1_048_575) + "]").utf8)))
    }
}
