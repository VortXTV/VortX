import Foundation
import CryptoKit

private final class NativeFieldNotifications: @unchecked Sendable {
    private let lock = NSLock()
    private var batches: [[String]] = []
    func append(_ fields: [String]) { lock.withLock { batches.append(fields) } }
    func drain() -> [[String]] { lock.withLock { defer { batches = [] }; return batches } }
}

/// Runs only in the explicit ABI integration harness, against a caller-supplied private artifact.
/// No app process, real account, media decoder or external provider is involved.
@main enum VortxNativeLiveABITests {
    static func check(_ condition: Bool, line: Int = #line) { precondition(condition, "live ABI assertion at line \(line)") }
    static func shortUnwatchedEpisode() throws {
        let runtime = try VortxNativeRuntime(abi: VortxCABI(), ownerID: "short-play-owner", ownerName: "Fixture")
        defer { runtime.close() }
        check(try runtime.dispatch(#"{"type":"bind_sync_scope","scope":"short-play-fixture"}"#, now: 1000).contains("\"ok\":true"))
        let action = #"{"type":"report_progress","metaId":"fresh-series","videoId":"fresh-series:1:1","name":"Fresh series","positionMs":1000,"durationMs":1375000,"metadata":{"type":"series"}}"#
        check(try runtime.dispatch(action, now: 1001).contains("\"ok\":true"))
        func verify(_ candidate: VortxNativeRuntime) throws {
            let state = try JSONDecoder().decode(VortxJSON.self, from: Data(candidate.stateJSON().utf8))
            let response = try candidate.resolve(#"{"kind":"profile_playback","profileId":"short-play-owner"}"#)
            let playback = try JSONDecoder().decode(VortxJSON.self, from: Data(response.utf8))
            check(playback["kind"] == .string("profile_playback"))
            let row = playback["continueWatching"]?.array?.first { $0["metaId"] == .string("fresh-series") }
            check(row?["videoId"] == .string("fresh-series:1:1") && row?["offsetMs"] == .integer(1000))
            check(row?["durationMs"] == .integer(1375000) && row?["watched"] == .bool(false))
            check(playback["watchedTitles"]?["fresh-series"] == nil)
            check(playback["watchedVideoIdsByTitle"]?["fresh-series"]?.array?.contains(.string("fresh-series:1:1")) != true)
            check(state["libraries"]?["short-play-owner"]?["items"] == .array([]))
        }
        try verify(runtime)
        let cold = try VortxNativeRuntime(abi: VortxCABI(), snapshot: runtime.stateJSON())
        defer { cold.close() }; try verify(cold)
        print("Live native short episode: 1000/1375000ms is unwatched Continue Watching, retains exact episode, stays unsaved and survives cold hydration")
    }
    /// #302. Use the same native install, merge, encrypted checkpoint and raw account
    /// projection as the app, without a real credential, account or network request.
    static func ownerAddonBackup(addon: VortxResourceAddon) async throws {
        let owner = UUID(uuidString: "00000000-0000-0000-0000-000000000302")!
        let actor = "00000000-0000-0000-0000-000000000303"
        let scope = VortxAccountScope(account: "synthetic.owner-backup", ownerProfileID: owner.uuidString)
        let directory = URL(fileURLWithPath: CommandLine.arguments[3]).appendingPathComponent("owner-addon-backup")
        let store = try VortxEncryptedCheckpointStore(directory: directory, key: SymmetricKey(size: .bits256))
        let session = try VortxNativeSession(scope: scope, ownerName: "Fixture", abi: VortxCABI(), store: store,
            transport: VortxCResourceTransport(), allowNewAccount: true, hostActor: actor)
        let facade = try await VortxNativeCoreFacade.create(session: session, registry: [], changed: { _ in })
        let provider = try VortxNativeProviderCredentials(scope: scope.account, actor: actor)
        let descriptor: VortxJSON = .object(["transportUrl": .string(addon.transportUrl), "manifest": addon.manifest!])
        let original = try OwnerHistoryAccountExport(completeAccountPlaintext: Data(#"{"unrelated":9007199254740993}"#.utf8))
        var rawHost = try OwnerHistoryAccountExport.hostProjection(
            VortxNativeHostPreferences(scope: scope, actor: actor).encoded(), scope: scope).document
        for _ in 0..<2 { // connect, then refresh the very same collection
            let previous = try JSONDecoder().decode(VortxJSON.self, from: Data(await session.stateJSON().utf8))
            let remote = previous["nativeSync"]!
            _ = try await facade.importOwnerAddons([descriptor], expectedProfileID: scope.ownerProfileID,
                expectedAccountGeneration: facade.accountGeneration, sourceAuthority: XperienceImportLifetime())
            let installed = facade.profileSnapshot()!.state
            let registry = facade.registryBinding
            let binding = facade.watchlistBinding
            let host = try JSONDecoder().decode(VortxJSON.self, from: rawHost)
            let sent = try await facade.mergeAccountDocumentReceipt(remote, hostRemote: host, legacyMaterial: nil, hostRemoteRaw: rawHost)
            rawHost = sent.rawHost
            check(facade.profileSnapshot()?.state == installed && facade.registryBinding == registry && facade.watchlistBinding == binding)
            guard let stored = try store.readOwnerHistory(scope: scope), let hostPreferences = stored.hostPreferences else {
                throw VortxNativeError.invalidSnapshot
            }
            check(!facade.hasOwnerHistorySession && stored.ownerHistoryAccountBase == nil)
            let source = try VortxNativeOwnerHistorySource.Capture(scope: scope, profileID: owner, verifiedUID: "fixture", snapshotData: stored.snapshot)
            func reconcile(_ native: VortxJSON) throws -> OwnerHistoryAccountExport {
                let cloud = try original.projectingGenericHost(native: native, host: sent.rawHost,
                    profileEditResults: sent.presentation["profileEditResults"]!)
                return try OwnerHistoryRawAccountPreparation.reconcile(plaintext: cloud.encoded(), source: source,
                    snapshotData: stored.snapshot, hostPreferencesData: hostPreferences,
                    ownerHistoryLocalData: stored.ownerHistoryLocal, readOwnerUID: "fixture", provider: provider)
            }
            do {
                _ = try reconcile(remote)
                fatalError("a stale pre-import backup authorised a newer add-on revision")
            } catch OwnerHistoryRawAccountPreparation.Failure.incompatiblePeerBase {}
            let updated = try reconcile(sent.presentation["nativeSync"]!)
            check(updated.raw("unrelated") == original.raw("unrelated"))
        }
        await facade.shutdown()
        print("PASS owner connect and refresh reject stale backups and reconcile the matching revision")
    }

    static func historyTransfer() async throws {
        struct Budget: VortxProspectiveCheckpointValidator {
            let accepts: Bool
            func validate(native: VortxJSON, host: VortxJSON, profileEditResults: VortxJSON) throws {
                guard accepts else { throw VortxNativeError.superseded }
            }
            func withActive(_ operation: () throws -> Void) throws { try operation() }
        }
        struct Active: VortxMutationAuthority {
            let valid: Bool
            func withActive(_ operation: () throws -> Void) throws {
                guard valid else { throw VortxNativeError.superseded }
                try operation()
            }
        }
        let scope = VortxAccountScope(account: "history-fixture", ownerProfileID: "history-owner")
        let directory = URL(fileURLWithPath: CommandLine.arguments[3]).appendingPathComponent("portable-history")
        let store = try VortxEncryptedCheckpointStore(directory: directory, key: SymmetricKey(size: .bits256))
        func open(_ create: Bool) async throws -> (VortxNativeSession, VortxNativeCoreFacade) {
            let session = try VortxNativeSession(scope: scope, ownerName: "Fixture", abi: VortxCABI(), store: store,
                                                 transport: VortxCResourceTransport(), allowNewAccount: create)
            return (session, try await VortxNativeCoreFacade.create(session: session, registry: [], changed: { _ in }))
        }
        let (session, facade) = try await open(true)
        let owner = facade.watchlistBinding!
        let csv = """
        type,metaId,videoId,title,watchedAt,watched,offsetMs,durationMs,timesWatched
        series,tt0903747,tt0903747:1:2,Example,2020-05-05T13:05:07Z,true,0,2600000,1
        movie,tt0123456,tt0123456,Test,2020-06-05T13:05:07Z,false,525000,5600000,0
        """
        let data = try PortableWatchHistory.read(Data(csv.utf8), as: .csv)
        func transfer(_ file: PortableWatchHistory, valid: Bool, accepts: Bool = true) async throws -> Bool {
            let document = try JSONDecoder().decode(VortxJSON.self, from: file.document())
            return await facade.applyHistoryFile(document, expected: owner, source: Active(valid: valid),
                                                 checkpointValidator: Budget(accepts: accepts),
                                                 matches: { _ in true })
        }
        let before = facade.historyFileSnapshot(expected: owner)
        check(before?.usesRetainedAccount == false)
        check(try await !transfer(data, valid: false))
        check(try await !transfer(data, valid: true, accepts: false))
        check(facade.historyFileSnapshot(expected: owner) == before)
        check(facade.playbackSnapshot(expected: owner)?["history"]?.array?.isEmpty == true)
        check(try await transfer(data, valid: true))
        check(facade.historyFileSnapshot(expected: owner) != before)
        let pending = try JSONDecoder().decode(VortxJSON.self, from: data.document())
        let stale = await facade.applyHistoryFile(pending, expected: owner, source: Active(valid: true),
                                                  checkpointValidator: Budget(accepts: true)) { _ in
            facade.historyFileSnapshot(expected: owner) == before
        }
        check(!stale)
        check(try await transfer(data, valid: true))
        let older = csv.replacingOccurrences(of: "2020-", with: "2019-").replacingOccurrences(of: "525000", with: "121000")
        check(try await transfer(PortableWatchHistory.read(Data(older.utf8), as: .csv), valid: true))
        let shared = try PortableWatchHistory.read(
            Data(contentsOf: URL(fileURLWithPath: "tests/fixtures/portable-history/shared-valid.csv")), as: .csv)
        check(try await transfer(shared, valid: true))
        let olderEpisodes = """
        type,metaId,videoId,title,watchedAt,watched,offsetMs,durationMs,timesWatched
        series,tt8,tt8:0:2,Another episode,2020-02-01T13:05:07Z,false,500,6000,0
        series,tt8,tt8:0:3,Earliest episode,2020-01-01T13:05:07Z,false,400,6000,0
        """
        let partials = try PortableWatchHistory.read(Data(olderEpisodes.utf8), as: .csv)
        check(try await transfer(partials, valid: true))
        await session.close()
        let (reopened, second) = try await open(false)
        let state = second.historyFileSnapshot(expected: second.watchlistBinding!)!
        let snapshot = try PortableWatchHistory.Snapshot(playback: JSONEncoder().encode(state.playback),
                                                        library: JSONEncoder().encode(state.library))
        let roundTrip = try snapshot.export()
        let expected = data.entries + shared.entries + partials.entries
        check(roundTrip.entries.sorted { $0.videoId < $1.videoId } == expected.sorted { $0.videoId < $1.videoId })
        let plan = try snapshot.plan(shared)
        check(plan.count == 0 && plan.unchanged == shared.entries.count)
        check(second.historyFileSnapshot(expected: owner) == nil)
        check(try await !transfer(data, valid: true))
        await reopened.close()
        print("PASS history import is scoped, repeatable, preserves newer progress and survives reopening")
    }

    static func changedFieldNotifications(addon: VortxResourceAddon) async throws {
        let scope = VortxAccountScope(account: "notification-fixture", ownerProfileID: "notification-owner")
        let checkpoint = try VortxEncryptedCheckpointStore(directory: URL(fileURLWithPath: CommandLine.arguments[3]).appendingPathComponent("notifications"), key: SymmetricKey(size: .bits256))
        let session = try VortxNativeSession(scope: scope, ownerName: "Fixture", abi: VortxCABI(), store: checkpoint,
                                            transport: VortxCResourceTransport(), allowNewAccount: true)
        let events = NativeFieldNotifications()
        let facade = try await VortxNativeCoreFacade.create(session: session, registry: [], changed: { events.append($0) })
        func field(_ name: String) throws -> VortxJSON { try JSONDecoder().decode(VortxJSON.self, from: facade.stateData(name)!) }
        func dispatch(_ action: VortxJSON) async throws {
            check(facade.dispatch(data: try JSONEncoder().encode(VortxJSON.object(["action": .string("Vortx"), "args": action])), field: "native_state"))
            await facade.settled()
            check(facade.lastFailure == nil)
        }
        _ = try await facade.mergeSyncDocument(nil); _ = events.drain() // warm optional projections
        let unchanged = try await facade.mergeSyncDocument(nil)
        check(unchanged["scope"] != nil && events.drain().isEmpty) // completion survives no notification
        try await dispatch(.object(["type": .string("add_profile"), "id": .string("notification-kid"), "name": .string("Kid")]))
        check(events.drain().filter { $0.contains("ctx") }.count == 1) // roster changes account identity
        let sameDescriptors = try field("ctx")
        for profile in ["notification-kid", scope.ownerProfileID] {
            try await dispatch(.object(["type": .string("switch_profile"), "id": .string(profile)]))
            let transition = events.drain()
            check(try transition.filter { $0.contains("ctx") }.count == 1 && field("ctx") == sameDescriptors)
            check(facade.registryBinding?.profileID == profile) // busy bookkeeping released
            try await dispatch(.object(["type": .string("switch_profile"), "id": .string(profile)]))
            check(!events.drain().flatMap { $0 }.contains("ctx"))
        }
        try await dispatch(.object(["type": .string("install_addon"), "profileId": .string(scope.ownerProfileID),
            "addon": .object(["transportUrl": .string(addon.transportUrl), "manifest": addon.manifest!])]))
        check(events.drain().filter { $0.contains("ctx") }.count == 1)
        _ = try await facade.mergeSyncDocument(nil); check(events.drain().isEmpty)
        for position in [1000, 2000] {
            try await dispatch(.object(["type": .string("report_progress"), "metaId": .string("notification-series"),
                "videoId": .string("notification-series:1:1"), "name": .string("Fixture"), "positionMs": .integer(Int64(position)),
                "durationMs": .integer(1375000), "metadata": .object(["type": .string("series")])]))
            let changed = Set(events.drain().flatMap { $0 })
            check(changed.contains("native_playback") && changed.contains("continue_watching_preview") && changed.contains("native_state"))
            check(changed.isDisjoint(with: ["ctx", "board", "search", "meta_details"]))
            check(facade.cachedResumeSeconds(id: "notification-series:1:1", expected: facade.watchlistBinding!) == Double(position) / 1000)
            _ = try await facade.mergeSyncDocument(nil); check(events.drain().isEmpty)
        }
        let addLibrary: VortxJSON = .object(["action": .string("Ctx"), "args": .object(["action": .string("AddToLibrary"),
            "args": .object(["id": .string("notification-series"), "type": .string("series"), "name": .string("Fixture")])])])
        check(facade.dispatch(data: try JSONEncoder().encode(addLibrary), field: "ctx")); await facade.settled()
        let libraryChanges = Set(events.drain().flatMap { $0 })
        check(libraryChanges.contains("library") && !libraryChanges.contains("ctx"))
        check(try field("library")["catalog"]?.array?.count == 1)
        _ = try await facade.mergeSyncDocument(nil); check(events.drain().isEmpty)
        // Explicit registry repair republishes both views: ctx uses the caller's replacement,
        // while management retains the complete accepted kernel descriptors, including normalization.
        let acceptedSnapshot = try await session.addonSnapshot()
        guard let acceptedAddons = acceptedSnapshot.inventories[scope.ownerProfileID] else {
            preconditionFailure("native notification fixture missing accepted owner add-ons")
        }
        check(acceptedAddons.count == 1 && acceptedAddons[0]["transportUrl"] == .string(addon.transportUrl)
              && acceptedAddons[0]["manifest"]?["id"] == .string("fixture.addon"))
        let expectedManagement = VortxJSON.object(["profile": .object(["addons": .array(acceptedAddons)])])
        check(try field("addon_management") == expectedManagement)
        try await facade.rebindRegistry([addon], expected: facade.registryBinding!)
        check(events.drain() == [["ctx", "addon_management"]])
        check(try field("ctx") == .object(["profile": .object(["addons": .array([
            .object(["transportUrl": .string(addon.transportUrl), "manifest": addon.manifest!])
        ])])]))
        check(try field("addon_management") == expectedManagement)
        await facade.shutdown()
        print("Live native field notifications: no-op acknowledgments quiet; progress changes playback/CW without ctx/search; equal-descriptor profile identity and addon change notify ctx; explicit rebind publishes exact ctx/management batch and descriptors; library remains live")
    }
    /// Real shared host-field contracts in the NORMAL full ABI module. No Xperience/parser,
    /// Keychain/UI shim, alternate Facade, conditional exclusion or extra compiler list is used.
    static func nativeHostFieldCAS() async throws {
        let scope = VortxAccountScope(account: "native-host-field-fixture", ownerProfileID: "native-host-field-owner")
        let checkpoint = try VortxEncryptedCheckpointStore(
            directory: URL(fileURLWithPath: CommandLine.arguments[3]).appendingPathComponent("native-host-field"),
            key: SymmetricKey(size: .bits256))
        let session = try VortxNativeSession(scope: scope, ownerName: "Fixture", abi: VortxCABI(), store: checkpoint,
                                            transport: VortxCResourceTransport(), allowNewAccount: true)
        let field = "hostFieldFixture", nfc = "\u{00e9}", nfd = "e\u{0301}"
        _ = try await session.dispatch([], now: 1000,
            hostEdits: [.init(profileID: scope.ownerProfileID, fields: [field: .object(["label": .string(nfc)])])],
            hostFieldCAS: .init(profileID: scope.ownerProfileID, field: field, register: nil))
        let host = try await session.hostPreferencesDocument()
        guard let accepted = host["profiles"]?[scope.ownerProfileID]?["fields"]?[field] else {
            preconditionFailure("normal ABI host-field receipt missing")
        }
        var byteDistinct = try accepted.decode([String: VortxJSON].self)
        byteDistinct["value"] = .object(["label": .string(nfd)])
        let wrongRegister = VortxJSON.object(byteDistinct)
        check(nfc == nfd && Data(nfc.utf8) != Data(nfd.utf8))
        check(accepted == wrongRegister) // negative control: Swift equality would miss this conflict
        check(!VortxNativeHostFieldEvidence.json(accepted, wrongRegister))
        let durableHost = try checkpoint.readHostPreferences(scope: scope)
        do {
            _ = try await session.dispatch([], now: 1001,
                hostEdits: [.init(profileID: scope.ownerProfileID, fields: [field: .object(["label": .string("must-not-write")])])],
                hostFieldCAS: .init(profileID: scope.ownerProfileID, field: field, register: wrongRegister))
            preconditionFailure("normal ABI accepted byte-distinct expected register")
        } catch VortxNativeHostFieldMutationError.staleRegister {}
        check(try checkpoint.readHostPreferences(scope: scope) == durableHost)
        _ = try await session.dispatch([], now: 1002,
            hostEdits: [.init(profileID: scope.ownerProfileID, fields: [field: .object(["label": .string("accepted")])])],
            hostFieldCAS: .init(profileID: scope.ownerProfileID, field: field, register: accepted))
        let after = try await session.hostPreferencesDocument()
        check(after["profiles"]?[scope.ownerProfileID]?["fields"]?[field]?["value"]?["label"] == .string("accepted"))
        await session.close()
        print("Live native host-field: shared Foundation contracts, exact Unicode CAS rejection, unchanged failed checkpoint, subsequent valid commit")
    }

    static func main() async throws {
        try VortxNativeProfileEditHostTests.numericHostEventInterop(
            scope: .init(account: "account.fixture", ownerProfileID: "00000000-0000-0000-0000-00000000A11C"),
            actor: "00000000-0000-0000-0000-000000000001")
        print("Apple host preference equivalence and conflict diagnostics: verified")
        try shortUnwatchedEpisode()
        try await historyTransfer()
        try OwnerHistorySwiftLiveABICases.run(checkpointDirectory: URL(fileURLWithPath: CommandLine.arguments[3]))
        let runtime = try VortxNativeRuntime(abi: VortxCABI(), ownerID: "fixture-owner", ownerName: "Fixture")
        let add = try runtime.dispatch(#"{"type":"add_profile","id":"fixture-kid","name":"Kid"}"#, now: 1000)
        check(add.contains("\"ok\":true"))
        let progress = try runtime.dispatch(#"{"type":"report_progress","metaId":"tt-fixture","videoId":"tt-fixture:1:2","name":"Fixture","positionMs":120000,"durationMs":1200000}"#, now: 1001)
        check(progress.contains("\"ok\":true"))
        let captured = try runtime.stateJSON()
        check(try runtime.takeDeltaJSON() != "{}")
        check(try runtime.takeDeltaJSON() == "{}")
        runtime.close()
        let cold = try VortxNativeRuntime(abi: VortxCABI(), snapshot: captured)
        check(try cold.stateJSON() == captured)
        check(try cold.takeDeltaJSON() == "{}")
        cold.close()

        let fixture = try JSONDecoder().decode([String: VortxJSON].self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
        let port = CommandLine.arguments[2]
        let addon = VortxResourceAddon(id: "source-identity", transportUrl: "http://127.0.0.1:\(port)/manifest.json", manifest: fixture["manifest"])
        try await ownerAddonBackup(addon: addon)
        try await changedFieldNotifications(addon: addon)
        try await nativeHostFieldCAS()
        let bridge = VortxResourceBridge(transport: try VortxCResourceTransport())
        for resource in [VortxResourceRequest.Resource.catalog, .meta, .stream, .subtitles] {
            let id = resource == .catalog ? "popular" : "tt-fixture"
            let snapshot = try await bridge.load(ownerID: "fixture-owner", request: .init(resource: resource, type: "series", id: id), addons: [addon])
            check(snapshot.groups.count == 1 && snapshot.groups[0].addonId == "source-identity")
            check(snapshot.groups[0].status == .ready)
            check(snapshot.groups[0].content == fixture[resource.rawValue])
        }
        let empty = try await bridge.load(ownerID: "fixture-owner", request: .init(resource: .stream, type: "series", id: "tt-fixture"), addons: [])
        check(empty.groups.isEmpty)
        bridge.invalidate()
        let scope = VortxAccountScope(account: "fixture-account", ownerProfileID: "fixture-owner")
        let checkpoint = try VortxEncryptedCheckpointStore(directory: URL(fileURLWithPath: CommandLine.arguments[3]), key: SymmetricKey(size: .bits256))
        let session = try VortxNativeSession(scope: scope, ownerName: "Fixture", abi: VortxCABI(), store: checkpoint,
                                            transport: VortxCResourceTransport(), allowNewAccount: true)
        let install: VortxJSON = .object(["type": .string("install_addon"), "profileId": .string(scope.ownerProfileID),
                                         "addon": .object(["transportUrl": .string(addon.transportUrl), "manifest": addon.manifest!])])
        _ = try await session.dispatch([String(decoding: JSONEncoder().encode(install), as: UTF8.self)], now: 1000)
        let acceptedRegistry = try await session.resourceRegistry()
        check(acceptedRegistry.count == 1 && acceptedRegistry[0].transportUrl == addon.transportUrl)
        let facade = try await VortxNativeCoreFacade.create(session: session, registry: acceptedRegistry, changed: { _ in })
        func dispatch(_ action: [String: Any], field: String, line: Int = #line) throws {
            check(facade.dispatch(data: try JSONSerialization.data(withJSONObject: action), field: field), line: line)
        }
        func field(_ name: String) throws -> VortxJSON { try JSONDecoder().decode(VortxJSON.self, from: facade.stateData(name)!) }
        // The manager displays the accepted descriptor. The original network manifest may
        // have unsupported fields and has not been through the kernel's canonicalisation.
        func reviewed(_ url: String) throws -> [String: Any] {
            guard let row = try field("addon_management")["profile"]?["addons"]?.array?.first(where: {
                $0["transportUrl"] == .string(url)
            }), let descriptor = try JSONSerialization.jsonObject(with: JSONEncoder().encode(row)) as? [String: Any]
            else { throw VortxNativeError.invalidSnapshot }
            return descriptor
        }
        for screen in ["board", "search"] {
            try dispatch(["action": "Load", "args": ["model": "CatalogsWithExtra", "args": ["extra": screen == "search" ? [["search", "fixture"]] : []]]], field: screen)
            check(try field(screen)["catalogs"]?.array?.first?.array?.first?["content"]?["type"] == .string("Loading"))
            try dispatch(["action": "CatalogsWithExtra", "args": ["action": "LoadRange", "args": ["start": 0, "end": 30]]], field: screen)
            await facade.settled()
            check(try field(screen)["catalogs"]?.array?.count == 1)
            try dispatch(["action": "CatalogsWithExtra", "args": ["action": "LoadNextPage", "args": 0]], field: screen)
            await facade.settled()
            check(try field(screen)["catalogs"]?.array?.first?.array?.count == 2)
        }
        try dispatch(["action": "Load", "args": ["model": "CatalogWithFilters", "args": NSNull()]], field: "discover")
        await facade.settled(); check(try field("discover")["catalog"]?.array?.count == 1)
        check(try field("discover")["selectable"]?["next_page"] != .null)
        try dispatch(["action": "CatalogWithFilters", "args": ["action": "LoadNextPage"]], field: "discover")
        await facade.settled(); check(try field("discover")["catalog"]?.array?.count == 2)
        let metaPath = ["resource": "meta", "type": "series", "id": "tt-fixture", "extra": []] as [String: Any]
        let streamPath = ["resource": "stream", "type": "series", "id": "tt-fixture:1:2", "extra": []] as [String: Any]
        try dispatch(["action": "Load", "args": ["model": "MetaDetails", "args": ["metaPath": metaPath, "streamPath": streamPath]]], field: "meta_details")
        await facade.settled(); check(try field("meta_details")["streams"]?.array?.count == 1)
        try dispatch(["action": "Load", "args": ["model": "Subtitles", "args": ["resource": "subtitles", "type": "series", "id": "tt-fixture", "extra": []]]], field: "subtitles")
        await facade.settled(); check(try field("subtitles").array?.first?["content"]?["content"]?.array?.count == 2)
        try dispatch(["action": "Load", "args": ["model": "LibraryWithFilters", "args": ["request": ["sort": "lastwatched", "page": 1]]]], field: "library")
        await facade.settled(); check(try field("library")["catalog"] == .array([]))
        check(try field("library")["selectable"]?["types"]?.array?.first?["request"]?["sort"] == .string("lastwatched"))
        try dispatch(["action": "Load", "args": ["model": "LocalSearch"]], field: "local_search")
        check(try field("local_search")["searchResults"] == .array([]))
        check(try await !facade.addCatalogItem(id: "tt-fixture", type: "series", profileID: scope.ownerProfileID, allowInsert: false, expectedAccountGeneration: facade.accountGeneration))
        let detailBeforeAutoAdd = try field("meta_details")
        check(try await facade.addCatalogItem(id: "tt-fixture", type: "series", profileID: scope.ownerProfileID, allowInsert: true, expectedAccountGeneration: facade.accountGeneration))
        check(try field("library")["catalog"]?.array?.count == 1)
        try dispatch(["action": "Load", "args": ["model": "LibraryWithFilters", "args": ["request": ["type": "series", "sort": "name", "page": 1]]]], field: "library")
        check(try field("library")["catalog"]?.array?.count == 1)
        check(try field("library")["selectable"]?["types"]?.array?.contains { $0["type"] == .string("series") && $0["selected"] == .bool(true) } == true)
        check(try field("library")["selectable"]?["sorts"]?.array?.contains { $0["sort"] == .string("name") && $0["selected"] == .bool(true) } == true)
        try dispatch(["action": "Search", "args": ["searchQuery": "fixture", "maxResults": 10]], field: "local_search")
        check(try field("local_search")["searchResults"]?.array?.map { $0["id"] } == [.string("tt-fixture")])
        check(try field("meta_details")["selected"] == detailBeforeAutoAdd["selected"])
        check(try field("meta_details")["metaItems"] == detailBeforeAutoAdd["metaItems"])
        check(!facade.setWatchedVideos(metaID: "tt-fixture", videoIDs: ["fabricated-episode"], name: "Fixture", type: "series", poster: nil,
                                       watched: true, profileID: scope.ownerProfileID, expectedAccountGeneration: facade.accountGeneration))
        check(facade.lastFailure == "stale_or_empty_watched_inventory")
        check(facade.setWatchedVideos(metaID: "tt-fixture", videoIDs: ["tt-fixture:1:2"], name: "Fixture", type: "series", poster: nil,
                                      watched: true, profileID: scope.ownerProfileID, expectedAccountGeneration: facade.accountGeneration))
        await facade.settled()
        check(try field("native_playback")["watchedVideoIdsByTitle"]?["tt-fixture"]?.array?.contains(.string("tt-fixture:1:2")) == true)
        // A catalog/library card has no resident detail inventory. Its isolated lookup must still
        // issue the complete opaque-id batch, while leaving the visible detail slot unloaded.
        try dispatch(["action": "Unload"], field: "meta_details")
        let unloadedDetail = try field("meta_details")
        check(unloadedDetail["metaItems"] == .array([]))
        check(await facade.resolveAndSetWatchedVideos(metaID: "tt-fixture", type: "series", name: "Fixture", poster: nil,
                                                       watched: false, profileID: scope.ownerProfileID, expectedAccountGeneration: facade.accountGeneration))
        await facade.settled()
        check(try field("meta_details") == unloadedDetail)
        check(try field("native_playback")["watchedVideoIdsByTitle"]?["tt-fixture"]?.array?.contains(.string("tt-fixture:1:2")) != true)
        // An authoritative lookup failure must not submit even a partial watch transaction.
        let playbackBeforeFailedResolution = try field("native_playback")
        check(await !facade.resolveAndSetWatchedVideos(metaID: "tt-fixture", type: "movie", name: "Fixture", poster: nil,
                                                        watched: true, profileID: scope.ownerProfileID, expectedAccountGeneration: facade.accountGeneration))
        await facade.settled()
        check(try field("native_playback") == playbackBeforeFailedResolution)
        // Start normal detail navigation, then resolve a card action. libraryMetadata owns a
        // separate slot, so it cannot cancel or replace the in-flight meta_details request.
        try dispatch(["action": "Load", "args": ["model": "MetaDetails", "args": ["metaPath": metaPath, "streamPath": streamPath]]], field: "meta_details")
        let navigatingSelection = try field("meta_details")["selected"]
        check(await facade.resolveAndSetWatchedVideos(metaID: "tt-fixture", type: "series", name: "Fixture", poster: nil,
                                                       watched: true, profileID: scope.ownerProfileID, expectedAccountGeneration: facade.accountGeneration))
        await facade.settled()
        check(try field("meta_details")["selected"] == navigatingSelection)
        check(try field("meta_details")["streams"]?.array?.count == 1)
        // Once the isolated lookup has captured its resource request, an add-on mutation can
        // replace that registry before the watch batch is admitted. The stale resolver must
        // reject and leave the pre-existing watched set exact.
        let delayPath = CommandLine.arguments[4]
        let temporaryURL = "http://127.0.0.1:\(port)/temporary/manifest.json"
        let manifestObject = try JSONSerialization.jsonObject(with: JSONEncoder().encode(fixture["manifest"]!))
        let temporaryDescriptor: [String: Any] = ["transportUrl": temporaryURL, "manifest": manifestObject]
        check(FileManager.default.createFile(atPath: delayPath, contents: Data()))
        let watchedAccountEpoch = facade.accountGeneration
        let staleCardResolution = Task { await facade.resolveAndSetWatchedVideos(metaID: "tt-fixture", type: "series", name: "Fixture", poster: nil,
                                                                                   watched: false, profileID: scope.ownerProfileID,
                                                                                   expectedAccountGeneration: watchedAccountEpoch) }
        let enteredPath = delayPath + ".entered"
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: enteredPath) {
            try await Task.sleep(for: .milliseconds(10))
        }
        check(FileManager.default.fileExists(atPath: enteredPath))
        try dispatch(["action": "Ctx", "args": ["action": "InstallAddonLocal", "args": temporaryDescriptor]], field: "ctx")
        await facade.settled()
        try FileManager.default.removeItem(atPath: delayPath)
        check(await !staleCardResolution.value)
        await facade.settled()
        check(try field("native_playback")["watchedVideoIdsByTitle"]?["tt-fixture"]?.array?.contains(.string("tt-fixture:1:2")) == true)
        // Remove the temporary source before the next mutation. Its retained CRDT identity must
        // not poison subsequent owner-bucket order reconstruction.
        try dispatch(["action": "Ctx", "args": ["action": "UninstallAddonLocal", "args": try reviewed(temporaryURL)]], field: "ctx")
        await facade.settled()
        // A native mutation republishes library, but must retain the selected type/sort even when
        // the matching type later has no rows.
        check(try field("library")["selectable"]?["sorts"]?.array?.contains { $0["sort"] == .string("name") && $0["selected"] == .bool(true) } == true)
        do { _ = try await facade.addCatalogItem(id: "tt-fixture", type: "series", profileID: "kid", allowInsert: true, expectedAccountGeneration: facade.accountGeneration); fatalError("stale profile auto-add admitted") }
        catch VortxNativeError.superseded {}
        try dispatch(["action": "Ctx", "args": ["action": "AddToLibrary", "args": ["id": "tt-fixture", "type": "series", "name": "Fixture"]]], field: "ctx")
        await facade.settled(); check(try field("library")["catalog"]?.array?.count == 1)
        let beforeAmbiguousProgress = try field("native_state")["libraries"]?["fixture-owner"]
        try dispatch(["action": "Vortx", "args": ["type": "add_profile", "id": "kid", "name": "Kid"]], field: "native_state")
        try dispatch(["action": "Vortx", "args": ["type": "report_progress", "metaId": "tt-fixture", "name": "Fixture", "positionMs": 120000, "durationMs": 1200000]], field: "native_state")
        await facade.settled()
        check(try field("native_state")["roster"]?["profiles"]?["kid"] != nil)
        check(try field("native_state")["libraries"]?["fixture-owner"]?["resume"]?["tt-fixture"] == nil)
        check(try field("native_state")["libraries"]?["fixture-owner"] == beforeAmbiguousProgress)
        let selected: [String: Any] = ["metaRequest": ["base": addon.transportUrl, "path": metaPath],
                                      "streamRequest": ["base": addon.transportUrl, "path": streamPath],
                                      "stream": ["url": "https://media.example/selected.m3u8"]]
        try dispatch(["action": "Load", "args": ["model": "Player", "args": selected]], field: "player")
        try dispatch(["action": "Player", "args": ["action": "TimeChanged", "args": ["time": 120000, "duration": 1200001]]], field: "player")
        await facade.settled()
        check(try field("native_state")["libraries"]?["fixture-owner"]?["watchContexts"]?["tt-fixture:1:2"]?["durationMs"] == .integer(1200001))
        // Position ticks reach disk at most every 30 s; pause, close, background and quit flush them.
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in facade.flushPendingProgress { done.resume() } }
        let durable = try JSONDecoder().decode(VortxJSON.self, from: Data(checkpoint.read(scope: scope)!.utf8))
        check(try durable == field("native_state"))
        check(!facade.dispatch(data: Data(#"{"action":"Ctx","args":{"action":"LoginWithToken","args":"not-a-real-token"}}"#.utf8), field: nil))
        check(facade.lastFailure == "unsupported_action")
        let oldBinding = facade.registryBinding!
        try dispatch(["action": "Vortx", "args": ["type": "switch_profile", "id": "kid"]], field: "native_state")
        await facade.settled()
        do { try await facade.rebindRegistry([addon], expected: oldBinding); fatalError("stale profile rebound registry") }
        catch VortxNativeError.superseded {}
        // New profiles share the owner's installed registry. The accepted kernel query is now
        // rebound automatically; no restart/manual host registry injection is needed.
        check(facade.lastFailure == nil)
        try dispatch(["action": "Load", "args": ["model": "CatalogWithFilters", "args": NSNull()]], field: "discover")
        await facade.settled(); check(try field("discover")["catalog"]?.array?.count == 1)
        let exported = try await facade.mergeSyncDocument(nil)
        check(exported["scope"] == .string(scope.account) && exported["activeProfileId"] == nil)
        check(try await facade.mergeSyncDocument(exported) == exported)
        try dispatch(["action": "Load", "args": ["model": "CatalogWithFilters", "args": NSNull()]], field: "discover")
        await facade.settled(); check(try field("discover")["catalog"]?.array?.count == 1)
        let kidProgress: VortxJSON = .object(["type": .string("report_progress"), "metaId": .string("unsaved-kid"), "videoId": .string("opaque-kid-episode"),
                                             "name": .string("Kid episode"), "positionMs": .integer(3001), "durationMs": .integer(100001),
                                             "metadata": .object(["type": .string("series")])])
        check(!facade.dispatchForProfile(kidProgress, profileID: scope.ownerProfileID, expectedAccountGeneration: facade.accountGeneration))
        check(facade.dispatchForProfile(kidProgress, profileID: "kid", expectedAccountGeneration: facade.accountGeneration)); await facade.settled()
        // Watched or started titles are listed in the Library as previously watched, never as saved membership.
        func watchedOnlyLibrary() throws -> Set<String> {
            let rows = try field("library")["catalog"]?.array ?? []
            guard rows.allSatisfy({ $0["previouslyWatched"] == .bool(true) }) else { return [] }
            return Set(rows.compactMap { row -> String? in if case .string(let id)? = row["_id"] { return id }; return nil })
        }
        check(try watchedOnlyLibrary() == ["unsaved-kid"])
        check(try field("continue_watching_preview")["items"]?.array?.first?["state"]?["video_id"] == .string("opaque-kid-episode"))
        let kidResumeReader = facade.watchlistBinding!
        let kidPosition = facade.episodePosition(id: "unsaved-kid", type: "series", expected: kidResumeReader)
        check(kidPosition?.videoId == "opaque-kid-episode" && kidPosition?.timeOffsetMs == 3_001
              && kidPosition?.durationMs == 100_001)
        check(facade.cachedResumeSeconds(id: "opaque-kid-episode", expected: kidResumeReader) == 3.001)
        check(try await facade.resumeSeconds(id: "opaque-kid-episode", expected: kidResumeReader) == 3.001)
        let watchedMovie: VortxJSON = .object(["type": .string("mark_watched"), "metaId": .string("unsaved-movie"), "name": .string("Watched without saving"),
                                              "metadata": .object(["type": .string("movie")])])
        check(facade.dispatchForProfile(watchedMovie, profileID: "kid", expectedAccountGeneration: facade.accountGeneration)); await facade.settled()
        check(try field("native_history")["items"]?.array?.contains { $0["_id"] == .string("unsaved-movie") && $0["state"]?["timesWatched"] == .integer(1) } == true)
        // The Library view is filtered to series here (selected above), so the watched movie is not listed in it.
        check(try watchedOnlyLibrary() == ["unsaved-kid"] && field("library")["selectable"]?["types"]?.array?
            .contains { $0["type"] == .string("movie") } == true)
        // Ctx add-on mutations use the exact kernel actions. Invalid new descriptors are rejected before
        // old membership is considered; replacement, order and removal are committed through one FIFO.
        let replacementURL = "http://127.0.0.1:\(port)/replacement/manifest.json"
        let originalDescriptor = try reviewed(addon.transportUrl)
        let replacementDescriptor: [String: Any] = ["transportUrl": replacementURL, "manifest": manifestObject]
        let sharedReplacement: [String: Any] = ["action": "Ctx", "args": [
            "action": "ReplaceAddonLocal", "args": ["old": originalDescriptor, "new": replacementDescriptor],
        ]]
        check(!facade.dispatch(data: try JSONSerialization.data(withJSONObject: sharedReplacement), field: "ctx"))
        check(facade.lastFailure == "stale_or_invalid_addon_owner")
        try dispatch(["action": "Vortx", "args": ["type": "switch_profile", "id": scope.ownerProfileID]], field: "native_state")
        await facade.settled()
        let invalidReplacement: [String: Any] = ["action": "Ctx", "args": [
            "action": "ReplaceAddonLocal", "args": ["old": originalDescriptor,
                                                        "new": ["transportUrl": replacementURL, "manifest": ["id": "bad"]]],
        ]]
        check(!facade.dispatch(data: try JSONSerialization.data(withJSONObject: invalidReplacement), field: "ctx"))
        check(facade.lastFailure == "invalid_addon_replacement")
        check(try field("ctx")["profile"]?["addons"]?.array?.map { $0["transportUrl"] } == [.string(addon.transportUrl)])
        try dispatch(["action": "Ctx", "args": ["action": "ReplaceAddonLocal", "args": ["old": originalDescriptor, "new": replacementDescriptor]]], field: "ctx")
        await facade.settled()
        check(try field("ctx")["profile"]?["addons"]?.array?.map { $0["transportUrl"] } == [.string(replacementURL)])
        let reviewedReplacement = try reviewed(replacementURL)
        let removalGeneration = facade.registryBinding!.generation
        let staleRemoval: [String: Any] = ["action": "Ctx", "args": ["action": "UninstallAddonLocal",
            "expectedRegistry": UUID().uuidString, "args": reviewedReplacement]]
        check(!facade.dispatch(data: try JSONSerialization.data(withJSONObject: staleRemoval), field: "ctx"))
        check(!facade.confirmsRemovedAddon(replacementURL, from: removalGeneration))
        try dispatch(["action": "Ctx", "args": ["action": "UninstallAddonLocal",
                      "expectedRegistry": removalGeneration.uuidString, "args": reviewedReplacement]], field: "ctx")
        await facade.settled()
        check(facade.confirmsRemovedAddon(replacementURL, from: removalGeneration))
        check(!facade.confirmsRemovedAddon(addon.transportUrl, from: removalGeneration))
        check(try field("ctx")["profile"]?["addons"] == .array([]))
        // Removed identities remain in CRDT order. A fresh install and replacement must use the
        // kernel's filtered-live ordering rather than reject that ordinary tombstone history.
        let laterURL = "http://127.0.0.1:\(port)/later/manifest.json"
        let laterDescriptor: [String: Any] = ["transportUrl": laterURL, "manifest": manifestObject]
        try dispatch(["action": "Ctx", "args": ["action": "InstallAddonLocal", "args": laterDescriptor]], field: "ctx")
        await facade.settled()
        try dispatch(["action": "Ctx", "args": ["action": "ReplaceAddonLocal", "args": ["old": try reviewed(laterURL), "new": originalDescriptor]]], field: "ctx")
        await facade.settled()
        check(try field("ctx")["profile"]?["addons"]?.array?.map { $0["transportUrl"] } == [.string(addon.transportUrl)])
        // Kernel keys scheme/host case-insensitively but preserves descriptor spelling. A disabled
        // uppercase-host source is hidden from resourceRegistry yet still must participate in the
        // unfiltered owner-bucket replacement order.
        let uppercaseURL = "http://LOCALHOST:\(port)/uppercase/manifest.json"
        let uppercaseDescriptor: [String: Any] = ["transportUrl": uppercaseURL, "manifest": manifestObject]
        try dispatch(["action": "Ctx", "args": ["action": "InstallAddonLocal", "args": uppercaseDescriptor]], field: "ctx")
        await facade.settled()
        let caseOnlyURL = "http://localhost:\(port)/uppercase/manifest.json"
        let caseOnlyDescriptor: [String: Any] = ["transportUrl": caseOnlyURL, "manifest": manifestObject]
        try dispatch(["action": "Ctx", "args": ["action": "ReplaceAddonLocal", "args": ["old": try reviewed(uppercaseURL), "new": caseOnlyDescriptor]]], field: "ctx")
        await facade.settled()
        check(try field("ctx")["profile"]?["addons"]?.array?.map { $0["transportUrl"] } == [.string(addon.transportUrl), .string(caseOnlyURL)])
        try dispatch(["action": "Vortx", "args": ["type": "patch_profile", "id": scope.ownerProfileID,
                                                        "edits": [["field": "disabledAddons", "value": [caseOnlyURL]]]]], field: "native_state")
        await facade.settled()
        check(try field("ctx")["profile"]?["addons"]?.array?.map { $0["transportUrl"] } == [.string(addon.transportUrl)])
        try dispatch(["action": "Ctx", "args": ["action": "ReplaceAddonLocal", "args": ["old": try reviewed(caseOnlyURL), "new": laterDescriptor]]], field: "ctx")
        await facade.settled()
        check(try field("ctx")["profile"]?["addons"]?.array?.map { $0["transportUrl"] } == [.string(addon.transportUrl), .string(laterURL)])
        let lastState = try await session.stateJSON()
        await facade.shutdown()
        let reopened = try VortxNativeSession(scope: scope, ownerName: "Fixture", abi: VortxCABI(), store: checkpoint, transport: VortxCResourceTransport())
        check(try await reopened.stateJSON() == lastState)
        await reopened.close()

        // Full public Apple extractor -> real C import -> single sealed checkpoint -> cold reopen.
        // The fixture uses no live credentials, provider call or media load.
        var owner = UserProfile(id: UUID(uuidString: "20000000-0000-0000-0000-000000000001")!, name: "Owner", avatar: "O", isOwner: true)
        owner.pin = UserProfile.pinHash("1234", profileID: owner.id)
        let child = UserProfile(id: UUID(uuidString: "10000000-0000-0000-0000-000000000001")!, name: "Child", avatar: "C")
        var ownAccount = child; ownAccount.usesOwnAccount = true
        let pendingRecord: VortxJSON = .object([
            "name": .string(child.name), "owner": .bool(false),
            "account": .object(["kind": .string("pending_own")]), "addons": .string("own"),
            "parental": .object(["kids": .bool(false), "familyEdit": .bool(false)]),
            "settings": .object(["accent": .string("ember"), "oled": .bool(false), "textScale": .integer(1000), "disabledAddons": .array([])])
        ])
        let pendingState: VortxJSON = .object(["roster": .object(["profiles": .object([child.id.uuidString: pendingRecord])])])
        check(try VortxNativeProfiles.project(state: pendingState, host: .object([:]), baseline: [child]).first?.usesOwnAccount == true)

        let localBinding: VortxJSON = .object(["account": .object(["kind": .string("local_only")]),
                                                "revision": .integer(0), "transactionId": .null])
        let bindingState: VortxJSON = .object([
            "roster": .object(["profiles": .object([child.id.uuidString: .object(["account": .object(["kind": .string("local_only")])])])]),
            "nativeSync": .object(["accountSlots": .object([child.id.uuidString: .object(["activeBinding": localBinding])])])
        ])
        let expectedBinding = try VortxNativeProfiles.expectedBinding(state: bindingState, profileID: child.id)
        check(expectedBinding.account == .object(["kind": .string("local_only")]) && expectedBinding.revision == .integer(0) && expectedBinding.transactionID == nil)
        for invalidBinding in [
            VortxJSON.object(["account": .object(["kind": .string("local_only")]), "revision": .unsigned(9_007_199_254_740_992), "transactionId": .string("too-large")]),
            VortxJSON.object(["account": .object(["kind": .string("local_only")]), "revision": .integer(0), "transactionId": .string("zero-must-not-name-a-transaction")]),
            VortxJSON.object(["account": .object(["kind": .string("local_only")]), "revision": .integer(1), "transactionId": .null])
        ] {
            let invalidState: VortxJSON = .object(["roster": .object(["profiles": .object([child.id.uuidString: .object(["account": .object(["kind": .string("local_only")])])])]),
                                                     "nativeSync": .object(["accountSlots": .object([child.id.uuidString: .object(["activeBinding": invalidBinding])])])])
            do { _ = try VortxNativeProfiles.expectedBinding(state: invalidState, profileID: child.id); fatalError("Invalid account binding receipt accepted") }
            catch VortxNativeError.invalidSnapshot {}
        }
        let rebindMaterial: VortxJSON = .object([
            "schemaVersion": .integer(2),
            "ownAccountSources": .object([child.id.uuidString: .object(["verifiedStreamingUid": .string("verified-own-uid"),
                                                                          "sourceDocumentSha256": .string(String(repeating: "a", count: 64))])]),
            "addons": .object([child.id.uuidString: .object(["items": .array([]), "order": .array([]), "intents": .array([])])]),
            "libraries": .object([child.id.uuidString: .object(["items": .array([]), "intents": .array([])])]),
            "watches": .object([child.id.uuidString: .array([])]), "identityLinks": .object([child.id.uuidString: .array([])])
        ])
        let ownTarget = try VortxNativeProfiles.ownTarget(material: rebindMaterial, profileID: child.id)
        // A fresh authenticated v2 source has the mandatory overlay witness. It must survive the
        // public material encoder, target extraction and rebind action unchanged.
        // Preserve this difficult decimal as raw source text. The strict witness parser must see
        // the correctly rounded binary64 value through classifier -> encoder -> native cold path;
        // Foundation's generic JSON ingress is not allowed to turn it into a false pending proof.
        let rebindOverlayText = "{\"vortx\":{\"byProfile\":{\"" + child.id.uuidString
            + "\":{\"watched\":{\"tt-rebind\":{\"w\":[\"tt-rebind\"],\"ma\":{\"tt-rebind\":0.039304369631583587}}}}}}}"
        let emptyLibraryResponse = try JSONSerialization.data(withJSONObject: ["result": [["_id": "tt-rebind", "type": "movie", "name": "Rebind"]]])
        let emptyAddonsResponse = try JSONSerialization.data(withJSONObject: ["result": ["addons": []]])
        let emptyOverlayResponse = Data(rebindOverlayText.utf8)
        let strictOverlay = try VortxProfileOverlayWitness.decodeObject(json: emptyOverlayResponse)
        let strictVortx = strictOverlay["vortx"] as? [String: Any]
        let strictProfiles = strictVortx?["byProfile"] as? [String: Any]
        let strictBucket = strictProfiles?[child.id.uuidString] as? [String: Any]
        let strictWatched = strictBucket?["watched"] as? [String: Any]
        let strictRow = strictWatched?["tt-rebind"] as? [String: Any]
        let strictMarks = strictRow?["ma"] as? [String: Any]
        let strictClock = strictMarks?["tt-rebind"] as? NSNumber
        check(strictClock?.doubleValue.bitPattern == 0x3fa41fb3cc50aa03)
        let freshSourceEnvelope = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 2,
            "libraryResponseBase64": emptyLibraryResponse.base64EncodedString(),
            "addonsResponseBase64": emptyAddonsResponse.base64EncodedString(),
            "profileOverlayBase64": emptyOverlayResponse.base64EncodedString()
        ], options: [.sortedKeys])
        let freshWitness = try VortxProfileOverlayWitness.digest(json: emptyOverlayResponse)
        let freshRootDocument = emptyOverlayResponse
        let freshMaterialData = try VortxLegacyBootstrapMaterial.encode(
            document: freshRootDocument, roster: [owner, ownAccount], ownerProfileID: owner.id,
            rosterModifiedSeconds: nil,
            ownAccountSources: [.init(profileID: child.id, verifiedStreamingUID: "verified-own-uid",
                                      sourceDocument: freshSourceEnvelope, profileOverlaySHA256: freshWitness)])
        let freshMaterial = try JSONDecoder().decode(VortxJSON.self, from: freshMaterialData)
        let freshOwnTarget = try VortxNativeProfiles.ownTarget(material: freshMaterial, profileID: child.id)
        // B is a separately authenticated source with no overlay context. In particular, the
        // historical raw A overlay above is not copied into this fresh B envelope or its witness.
        let reboundLibraryResponse = try JSONSerialization.data(withJSONObject: ["result": [["_id": "tt-rebind-b", "type": "movie", "name": "Rebind B"]]])
        let reboundOverlayResponse = Data("{}".utf8)
        let reboundSourceEnvelope = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 2,
            "libraryResponseBase64": reboundLibraryResponse.base64EncodedString(),
            "addonsResponseBase64": emptyAddonsResponse.base64EncodedString(),
            "profileOverlayBase64": reboundOverlayResponse.base64EncodedString()
        ], options: [.sortedKeys])
        let reboundWitness = try VortxProfileOverlayWitness.digest(json: reboundOverlayResponse)
        let reboundMaterialData = try VortxLegacyBootstrapMaterial.encode(
            document: try JSONSerialization.data(withJSONObject: ["vortx": [:]]), roster: [owner, ownAccount], ownerProfileID: owner.id,
            rosterModifiedSeconds: nil,
            ownAccountSources: [.init(profileID: child.id, verifiedStreamingUID: "verified-own-uid-b",
                                      sourceDocument: reboundSourceEnvelope, profileOverlaySHA256: reboundWitness)])
        let reboundOwnTarget = try VortxNativeProfiles.ownTarget(material: try JSONDecoder().decode(VortxJSON.self, from: reboundMaterialData), profileID: child.id)
        // Exercise the reviewed schema-4 transaction against the actual C artifact: material-2
        // establishes the proven own account, a CAS visits shared, then the exact witnessed
        // carrier restores own. The exported cold state and cold nativeSync import must retain the
        // source proof verbatim.
        let rebindScope = VortxAccountScope(account: "fixture-rebind-witness", ownerProfileID: owner.id.uuidString)
        let rebindRuntime = try VortxNativeRuntime(abi: VortxCABI(), ownerID: owner.id.uuidString, ownerName: owner.name)
        defer { rebindRuntime.close() }
        func applyRebind(_ action: VortxJSON, now: UInt64) throws -> VortxJSON {
            let result = try rebindRuntime.dispatch(String(decoding: JSONEncoder().encode(action), as: UTF8.self), now: now)
            let response = try JSONDecoder().decode(VortxJSON.self, from: Data(result.utf8))
            check(response["ok"] == .bool(true))
            return response
        }
        _ = try applyRebind(.object(["type": .string("bind_sync_scope"), "scope": .string(rebindScope.account)]), now: 1)
        _ = try applyRebind(.object(["type": .string("import_legacy_sync"), "scope": .string(rebindScope.account),
                                     "ownerProfileId": .string(owner.id.uuidString), "material": freshMaterial]), now: 2)
        let importedRebindState = try JSONDecoder().decode(VortxJSON.self, from: Data(rebindRuntime.stateJSON().utf8))
        let importedBinding = try VortxNativeProfiles.expectedBinding(state: importedRebindState, profileID: child.id)
        let sharedRebind = try VortxNativeProfiles.rebindAction(profileID: child.id,
            request: .init(scope: rebindScope.account, ownerProfileID: owner.id.uuidString,
                           transactionID: "schema4-shared", expected: importedBinding, target: .shared))
        _ = try applyRebind(sharedRebind, now: 3)
        let sharedRebindState = try JSONDecoder().decode(VortxJSON.self, from: Data(rebindRuntime.stateJSON().utf8))
        let restoredOwn = try VortxNativeProfiles.rebindAction(profileID: child.id,
            request: .init(scope: rebindScope.account, ownerProfileID: owner.id.uuidString,
                           transactionID: "schema4-own", expected: try VortxNativeProfiles.expectedBinding(state: sharedRebindState, profileID: child.id),
                           target: .own(freshOwnTarget)))
        _ = try applyRebind(restoredOwn, now: 4)
        let rebindExport = try rebindRuntime.stateJSON()
        let rebindState = try JSONDecoder().decode(VortxJSON.self, from: Data(rebindExport.utf8))
        func activeOwnSource(_ state: VortxJSON) -> VortxJSON? {
            guard let binding = state["nativeSync"]?["accountSlots"]?[child.id.uuidString]?["activeBinding"]?["account"],
                  case .object(let slots)? = state["nativeSync"]?["accountSlots"]?[child.id.uuidString]?["slots"] else { return nil }
            return slots.values.first { $0["account"] == binding }?["sourceBaseline"]?["source"]
        }
        check(rebindState["nativeSync"]?["schemaVersion"] == .integer(4)
              && rebindState["roster"]?["profiles"]?[child.id.uuidString]?["account"]?["kind"] == .string("own")
              && activeOwnSource(rebindState)?["profileOverlaySha256"] == .string(freshWitness))
        let strictRebindState = try VortxProfileOverlayWitness.decodeObject(json: Data(rebindExport.utf8))
        let strictRebindSync = try JSONSerialization.data(withJSONObject: strictRebindState["nativeSync"]!)
        let activeSlotBaselines = try VortxNativeProfiles.activeOwnAccountSlotBaselines(nativeSyncData: strictRebindSync)
        guard activeSlotBaselines.count == 1 else { fatalError("Expected exactly one active own slot") }
        let activeSlotSource = try JSONSerialization.jsonObject(with: activeSlotBaselines[0].sourceBaseline) as! [String: Any]
        check(activeSlotBaselines[0].profileID == child.id
              && ((activeSlotSource["source"] as? [String: Any])?["profileOverlaySha256"] as? String) == freshWitness)
        // Closed slot interpretation only; this synthetic projection is NOT a valid full
        // schema6 document, an owner-history receipt, or permission to mount a new protocol.
        let schema6Slots: VortxJSON = .object(["schemaVersion": .integer(6),
            "accountSlots": rebindState["nativeSync"]!["accountSlots"]!])
        let sameSlots = try VortxNativeProfiles.activeOwnAccountSlotBaselines(nativeSync: schema6Slots)
        check(sameSlots.count == activeSlotBaselines.count
            && sameSlots[0].sourceBaseline == activeSlotBaselines[0].sourceBaseline)
        for _ in 0..<8 {
            let repeated = try VortxNativeProfiles.activeOwnAccountSlotBaselines(nativeSyncData: strictRebindSync)
            check(repeated == activeSlotBaselines)
        }
        check(try VortxNativeProfiles.activeOwnAccountSlotBaselines(nativeSync:
            .object(["schemaVersion": .integer(6)])).isEmpty)
        do {
            _ = try VortxNativeProfiles.activeOwnAccountSlotBaselines(nativeSync: .object(["schemaVersion": .integer(7)]))
            fatalError("Unsupported slot schema was interpreted")
        } catch { check(true) }
        let activeSlotDisposition = try VortxLegacyBootstrapMaterial.classifyDeferredOwnAccountOverlays(document: freshRootDocument,
            roster: [owner, ownAccount], ownerProfileID: owner.id, retainedOwnAccountSlotBaselines: activeSlotBaselines)
        check(activeSlotDisposition.count == 1 && activeSlotDisposition[0].status == .matchedWitness)
        let activeSlotColdMaterial = try VortxLegacyBootstrapMaterial.encode(document: freshRootDocument,
            roster: [owner, ownAccount], ownerProfileID: owner.id, rosterModifiedSeconds: nil,
            retainedOwnAccountSlotBaselines: activeSlotBaselines, deferredOwnAccountOverlays: activeSlotDisposition)
        let activeSlotColdTarget = try VortxNativeProfiles.ownTarget(material: try JSONDecoder().decode(VortxJSON.self, from: activeSlotColdMaterial), profileID: child.id)
        check(activeSlotColdTarget.sourceDocumentSHA256 == freshOwnTarget.sourceDocumentSHA256
              && activeSlotColdTarget.profileOverlaySHA256 == freshWitness)
        // A schema-only carrier cannot prove a retained account origin, even with an active slot.
        let partialOriginBaseline = Data("{\"schemaVersion\":1}".utf8)
        do {
            _ = try VortxLegacyBootstrapMaterial.classifyDeferredOwnAccountOverlays(document: freshRootDocument,
                roster: [owner, ownAccount], ownerProfileID: owner.id, retainedOwnAccountBaseline: partialOriginBaseline,
                retainedOwnAccountSlotBaselines: activeSlotBaselines)
            preconditionFailure("Partial origin baseline admitted by classifier")
        } catch let error as VortxLegacyBootstrapMaterial.ReconciliationRequired {
            check(error.reason == "Retained account origin requires a complete baseline")
        }
        do {
            _ = try VortxLegacyBootstrapMaterial.encode(document: freshRootDocument, roster: [owner, ownAccount],
                ownerProfileID: owner.id, rosterModifiedSeconds: nil,
                retainedOwnAccountBaseline: partialOriginBaseline, retainedOwnAccountSlotBaselines: activeSlotBaselines)
            preconditionFailure("Partial origin baseline admitted by encoder")
        } catch let error as VortxLegacyBootstrapMaterial.ReconciliationRequired {
            check(error.reason == "Retained account origin requires a complete baseline")
        }
        // Build a complete synthetic historical shared origin through the real encoder. The
        // later native own slot is not permission to rewrite that global legacy policy.
        let preOwnBaseline = try VortxLegacyBootstrapMaterial.encode(
            document: Data("{\"vortx\":{}}".utf8), roster: [owner, child], ownerProfileID: owner.id,
            rosterModifiedSeconds: nil)
        let lateSlotDisposition = try VortxLegacyBootstrapMaterial.classifyDeferredOwnAccountOverlays(document: freshRootDocument,
            roster: [owner, ownAccount], ownerProfileID: owner.id, retainedOwnAccountBaseline: preOwnBaseline,
            retainedOwnAccountSlotBaselines: activeSlotBaselines)
        check(lateSlotDisposition.isEmpty)
        let lateSlotMaterial = try VortxLegacyBootstrapMaterial.encode(document: freshRootDocument,
            roster: [owner, ownAccount], ownerProfileID: owner.id, rosterModifiedSeconds: nil,
            retainedOwnAccountBaseline: preOwnBaseline, retainedOwnAccountSlotBaselines: activeSlotBaselines,
            deferredOwnAccountOverlays: lateSlotDisposition)
        let lateSlotJSON = try JSONDecoder().decode(VortxJSON.self, from: lateSlotMaterial)
        check(lateSlotJSON["ownAccountSources"] == nil)
        check(try VortxLegacyBootstrapMaterial.accountOrigins(lateSlotMaterial)[child.id] == .shared)
        let retainedClockCarrier = Data(("{\"source\":{\"verifiedStreamingUid\":\"verified-own-uid\",\"sourceDocumentSha256\":\""
            + String(repeating: "d", count: 64)
            + "\"},\"addons\":{\"items\":[],\"order\":[],\"intents\":[]},\"library\":{\"items\":[],\"intents\":[]},\"watches\":[{\"metaId\":\"tt-retained-clock\",\"type\":\"movie\",\"videoId\":\"tt-retained-clock\",\"positionMs\":1,\"lastPlayedAtMs\":0.039304369631583576}],\"identityLinks\":[]}").utf8)
        let retainedClockSlot = VortxLegacyBootstrapMaterial.RetainedOwnAccountSlotBaseline(profileID: child.id,
            sourceBaseline: retainedClockCarrier)
        // Precision belongs to a complete historical own tuple, not a fabricated schema-only
        // origin. Keep all tuple fields together, as in the material unit regression.
        let clockCarrier = try VortxProfileOverlayWitness.decodeObject(json: retainedClockCarrier)
        var clockBaseline = try VortxProfileOverlayWitness.decodeObject(json: freshMaterialData)
        for (materialField, carrierField) in [("ownAccountSources", "source"), ("addons", "addons"),
                                               ("libraries", "library"), ("watches", "watches"), ("identityLinks", "identityLinks")] {
            var bucket = clockBaseline[materialField] as! [String: Any]
            bucket[child.id.uuidString] = clockCarrier[carrierField]
            clockBaseline[materialField] = bucket
        }
        let retainedClockMaterial = try VortxLegacyBootstrapMaterial.encode(document: Data("{\"vortx\":{}}".utf8),
            roster: [owner, ownAccount], ownerProfileID: owner.id, rosterModifiedSeconds: nil,
            retainedOwnAccountBaseline: JSONSerialization.data(withJSONObject: clockBaseline),
            retainedOwnAccountSlotBaselines: [retainedClockSlot])
        let retainedClockJSON = try VortxProfileOverlayWitness.decodeObject(json: retainedClockMaterial)
        let retainedClock = (((retainedClockJSON["watches"] as? [String: Any])?[child.id.uuidString] as? [[String: Any]])?.first?["lastPlayedAtMs"] as? NSNumber)
        check(retainedClock?.doubleValue.bitPattern == 0x3fa41fb3cc50aa01)
        let retainedClockScope = VortxAccountScope(account: "fixture-retained-clock", ownerProfileID: owner.id.uuidString)
        let retainedClockRuntime = try VortxNativeRuntime(abi: VortxCABI(), ownerID: owner.id.uuidString, ownerName: owner.name)
        defer { retainedClockRuntime.close() }
        _ = try retainedClockRuntime.dispatch(String(decoding: JSONEncoder().encode(VortxJSON.object(["type": .string("bind_sync_scope"), "scope": .string(retainedClockScope.account)])), as: UTF8.self), now: 1)
        _ = try retainedClockRuntime.dispatch(String(decoding: JSONEncoder().encode(VortxJSON.object(["type": .string("import_legacy_sync"), "scope": .string(retainedClockScope.account),
            "ownerProfileId": .string(owner.id.uuidString), "material": try JSONDecoder().decode(VortxJSON.self, from: retainedClockMaterial)])), as: UTF8.self), now: 2)
        let retainedClockState = try JSONDecoder().decode(VortxJSON.self, from: Data(retainedClockRuntime.stateJSON().utf8))
        check(try VortxNativeSession.validateLegacyCompatibility(scope: retainedClockScope, ownerName: owner.name, snapshot: nil,
                                                           nativeSync: retainedClockState["nativeSync"], material: retainedClockMaterial, abi: VortxCABI()) == .accepted)
        let coldRebindRuntime = try VortxNativeRuntime(abi: VortxCABI(), snapshot: rebindExport)
        defer { coldRebindRuntime.close() }
        let coldRebindExport = try coldRebindRuntime.stateJSON()
        let coldRebindState = try JSONDecoder().decode(VortxJSON.self, from: Data(coldRebindExport.utf8))
        check(coldRebindExport == rebindExport
              && activeOwnSource(coldRebindState)?["profileOverlaySha256"] == .string(freshWitness))
        check(try VortxNativeSession.validateLegacyCompatibility(scope: rebindScope, ownerName: owner.name, snapshot: nil,
                                                           nativeSync: rebindState["nativeSync"], material: freshMaterialData, abi: VortxCABI()) == .accepted)
        let switchToB = try VortxNativeProfiles.rebindAction(profileID: child.id,
            request: .init(scope: rebindScope.account, ownerProfileID: owner.id.uuidString,
                           transactionID: "schema4-own-b", expected: try VortxNativeProfiles.expectedBinding(state: rebindState, profileID: child.id),
                           target: .own(reboundOwnTarget)))
        _ = try applyRebind(switchToB, now: 5)
        let reboundState = try JSONDecoder().decode(VortxJSON.self, from: Data(rebindRuntime.stateJSON().utf8))
        check(reboundState["roster"]?["profiles"]?[child.id.uuidString]?["account"]?["value"] == .string("verified-own-uid-b")
              && reboundState["nativeSync"]?["legacyImport"]?["baseline"]?["ownAccountSources"]?[child.id.uuidString]?["verifiedStreamingUid"] == .string("verified-own-uid"))
        let reboundSlotBaselines = try VortxNativeProfiles.activeOwnAccountSlotBaselines(nativeSync: reboundState["nativeSync"]!)
        let historicalADisposition = try VortxLegacyBootstrapMaterial.classifyDeferredOwnAccountOverlays(document: freshRootDocument,
            roster: [owner, ownAccount], ownerProfileID: owner.id, retainedOwnAccountBaseline: freshMaterialData,
            retainedOwnAccountSlotBaselines: reboundSlotBaselines)
        check(historicalADisposition.count == 1 && historicalADisposition[0].status == .matchedWitness
              && historicalADisposition[0].sourceDocumentSHA256 == freshOwnTarget.sourceDocumentSHA256)
        let historicalAMaterial = try VortxLegacyBootstrapMaterial.encode(document: freshRootDocument,
            roster: [owner, ownAccount], ownerProfileID: owner.id, rosterModifiedSeconds: nil,
            retainedOwnAccountBaseline: freshMaterialData, retainedOwnAccountSlotBaselines: reboundSlotBaselines,
            deferredOwnAccountOverlays: historicalADisposition)
        let historicalATarget = try VortxNativeProfiles.ownTarget(material: try JSONDecoder().decode(VortxJSON.self, from: historicalAMaterial), profileID: child.id)
        check(historicalATarget.verifiedStreamingUID == "verified-own-uid"
              && historicalATarget.sourceDocumentSHA256 == freshOwnTarget.sourceDocumentSHA256
              && historicalATarget.profileOverlaySHA256 == freshWitness)
        let pendingRequest = try VortxNativeProfiles.AccountRebindRequest(scope: "fixture-account", ownerProfileID: owner.id.uuidString,
                                                                            transactionID: "pending-own-transaction", expected: expectedBinding,
                                                                            target: .pendingOwn)
        let pendingAction = try VortxNativeProfiles.rebindAction(profileID: child.id, request: pendingRequest)
        check(pendingAction == .object(["type": .string("rebind_profile_account"), "scope": .string("fixture-account"),
                                        "ownerProfileId": .string(owner.id.uuidString), "profileId": .string(child.id.uuidString),
                                        "transactionId": .string("pending-own-transaction"), "expectedBinding": localBinding,
                                        "target": .object(["kind": .string("pending_own")])]))
        let provenRequest = try VortxNativeProfiles.AccountRebindRequest(scope: "fixture-account", ownerProfileID: owner.id.uuidString,
                                                                           transactionID: "proven-own-transaction", expected: expectedBinding,
                                                                           target: .own(ownTarget))
        let createOwn = try VortxNativeProfiles.mutation(ownAccount, previous: nil, ownerID: owner.id.uuidString,
                                                          rebind: try .initial(scope: "fixture-account", ownerProfileID: owner.id.uuidString,
                                                                               transactionID: "new-own-transaction", target: .pendingOwn))
        check(createOwn.0.compactMap { $0["type"] } == [.string("add_profile"), .string("patch_profile"), .string("rebind_profile_account")])
        let rebindExisting = try VortxNativeProfiles.mutation(ownAccount, previous: child, ownerID: owner.id.uuidString, rebind: provenRequest)
        let provenAction = try VortxNativeProfiles.rebindAction(profileID: child.id, request: provenRequest)
        check(rebindExisting.0.last == provenAction)
        let freshAction = try VortxNativeProfiles.rebindAction(profileID: child.id,
            request: try .init(scope: "fixture-account", ownerProfileID: owner.id.uuidString,
                               transactionID: "fresh-v2-own-transaction", expected: expectedBinding, target: .own(freshOwnTarget)))
        check(freshAction["target"]?["carrier"]?["source"]?["profileOverlaySha256"] == .string(freshWitness))
        do { _ = try VortxNativeProfiles.mutation(ownAccount, previous: child, ownerID: owner.id.uuidString); fatalError("generic own selection accepted") }
        catch VortxNativeError.invalidSnapshot {}
        let ownRecord: VortxJSON = .object([
            "name": .string(ownAccount.name), "owner": .bool(false),
            "account": .object(["kind": .string("own"), "value": .string("verified-own-uid")]),
            "addons": .string("own"), "parental": .object(["kids": .bool(false), "familyEdit": .bool(false)]),
            "settings": .object(["accent": .string("ember"), "oled": .bool(false), "textScale": .integer(1000), "disabledAddons": .array([])])
        ])
        let ownState: VortxJSON = .object(["roster": .object(["profiles": .object([ownAccount.id.uuidString: ownRecord])])])
        check(try VortxNativeProfiles.project(state: ownState, host: .object([:]), baseline: [ownAccount]).first?.usesOwnAccount == true)
        let sharedViewer = UserProfile(id: UUID(uuidString: "10000000-0000-0000-0000-000000000002")!, name: "Shared", avatar: "S")
        var pendingViewer = UserProfile(id: UUID(uuidString: "10000000-0000-0000-0000-000000000003")!, name: "Pending", avatar: "P")
        pendingViewer.usesOwnAccount = true
        func profileRecord(_ profile: UserProfile, account: VortxJSON, addons: VortxJSON) -> VortxJSON {
            .object(["name": .string(profile.name), "owner": .bool(profile.isOwner), "account": account, "addons": addons,
                     "parental": .object(["kids": .bool(false), "familyEdit": .bool(false)]),
                     "settings": .object(["accent": .string("ember"), "oled": .bool(false), "textScale": .integer(1000), "disabledAddons": .array([])])])
        }
        let mixedRecords: VortxJSON = .object([
            owner.id.uuidString: profileRecord(owner, account: .object(["kind": .string("local_only")]), addons: .string("own")),
            sharedViewer.id.uuidString: profileRecord(sharedViewer, account: .object(["kind": .string("shared"), "value": .string(owner.id.uuidString)]), addons: .string("share_primary")),
            pendingViewer.id.uuidString: profileRecord(pendingViewer, account: .object(["kind": .string("pending_own")]), addons: .string("own")),
            ownAccount.id.uuidString: profileRecord(ownAccount, account: .object(["kind": .string("own"), "value": .string("verified-own-uid")]), addons: .string("share_primary"))
        ])
        let mixedState: VortxJSON = .object(["roster": .object(["profiles": mixedRecords])])
        let mixedProjection = try VortxNativeProfiles.project(state: mixedState, host: .object([:]), baseline: [owner, sharedViewer, pendingViewer, ownAccount])
        check(mixedProjection.first(where: { $0.id == owner.id })?.usesOwnAccount == false
              && mixedProjection.first(where: { $0.id == sharedViewer.id })?.usesOwnAccount == false
              && mixedProjection.first(where: { $0.id == pendingViewer.id })?.usesOwnAccount == true
              && mixedProjection.first(where: { $0.id == ownAccount.id })?.usesOwnAccount == true)
        var renamedOwn = ownAccount; renamedOwn.name = "Renamed own account"
        let retainedOwnBinding = try VortxNativeProfiles.mutation(renamedOwn, previous: ownAccount, ownerID: owner.id.uuidString)
        check(retainedOwnBinding.0.count == 1 && retainedOwnBinding.0[0]["type"] == .string("patch_profile"))
        do { _ = try VortxNativeProfiles.mutation(ownAccount, previous: nil, ownerID: owner.id.uuidString); fatalError("unproven own binding created") }
        catch VortxNativeError.invalidSnapshot {}
        var shared = ownAccount; shared.usesOwnAccount = false
        do { _ = try VortxNativeProfiles.mutation(shared, previous: ownAccount, ownerID: owner.id.uuidString); fatalError("own binding cleared by generic patch") }
        catch VortxNativeError.invalidSnapshot {}
        let legacyScope = VortxAccountScope(account: "fixture-legacy-account", ownerProfileID: owner.id.uuidString)
        var source = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: "app/Tests/Fixtures/legacy-bootstrap-apple.json"))) as! [String: Any]
        source.removeValue(forKey: "settings") // fixture's deliberately opaque placeholder is not a real settings backup
        source["apiKeys"] = ["provider": "fixture-must-not-persist"]
        let sourceBytes = try JSONSerialization.data(withJSONObject: source)
        let material = try VortxLegacyBootstrapMaterial.encode(document: sourceBytes, roster: [owner, child], ownerProfileID: owner.id, rosterModifiedSeconds: 1720000000.1234)
        let archive = try VortxNativeBootstrapArchive.encode(document: sourceBytes, material: material)
        let action: VortxJSON = .object(["type": .string("import_legacy_sync"), "scope": .string(legacyScope.account), "ownerProfileId": .string(legacyScope.ownerProfileID),
                                         "material": try JSONDecoder().decode(VortxJSON.self, from: material)])
        let rawImport = String(decoding: try JSONEncoder().encode(action), as: UTF8.self)
        let detached = try VortxNativeSession.detachedLegacySync(scope: legacyScope, ownerName: owner.name, material: material, abi: VortxCABI())
        check(detached["scope"] == .string(legacyScope.account) && detached["legacyImport"]?["schemaVersion"] == .integer(1))
        let rejectedScope = VortxAccountScope(account: "fixture-rejected-import", ownerProfileID: owner.id.uuidString)
        let rejectedStore = try VortxEncryptedCheckpointStore(directory: URL(fileURLWithPath: CommandLine.arguments[3]).appendingPathComponent("rejected"), key: SymmetricKey(size: .bits256))
        do {
            _ = try VortxNativeSession(scope: rejectedScope, ownerName: "Owner", abi: VortxCABI(), store: rejectedStore,
                                       transport: VortxCResourceTransport(), allowNewAccount: true, initialActions: [rawImport])
            fatalError("wrong-scope first import committed")
        } catch VortxNativeError.invalidResponse {}
        check(try rejectedStore.read(scope: rejectedScope) == nil)
        let migrationStore = try VortxEncryptedCheckpointStore(directory: URL(fileURLWithPath: CommandLine.arguments[3]).appendingPathComponent("migration"),
                                                               key: SymmetricKey(size: .bits256), bootstrap: archive, bootstrapScope: legacyScope)
        let migrated = try VortxNativeSession(scope: legacyScope, ownerName: "Owner", abi: VortxCABI(), store: migrationStore, transport: VortxCResourceTransport(),
                                              allowNewAccount: true, initialActions: [rawImport])
        let migrationState = try await migrated.stateJSON()
        try migrationStore.rememberAuthenticatedScope(legacyScope)
        let recovery = try migrationStore.recovery(account: legacyScope.account)
        check(recovery?.scope == legacyScope && recovery?.state == migrationState && recovery?.bootstrap == archive)
        let stateObject = try JSONDecoder().decode(VortxJSON.self, from: Data(migrationState.utf8))
        check(stateObject["roster"]?["profiles"]?[owner.id.uuidString]?["pin"] == .string(owner.pin!))
        check(stateObject["nativeSync"]?["legacyImport"]?["schemaVersion"] == .integer(1))
        check(stateObject["libraries"]?[child.id.uuidString]?["items"] == .array([]))
        let remoteCarrier = stateObject["nativeSync"]!
        check(try VortxNativeSession.validateLegacyCompatibility(scope: legacyScope, ownerName: owner.name, snapshot: migrationState,
                                                          nativeSync: nil, material: material, abi: VortxCABI()) == .accepted)
        check(try VortxNativeSession.validateLegacyCompatibility(scope: legacyScope, ownerName: owner.name, snapshot: nil,
                                                          nativeSync: remoteCarrier, material: material, abi: VortxCABI()) == .accepted)
        let localCandidate = try VortxNativeRuntime(abi: VortxCABI(), snapshot: migrationState)
        _ = try localCandidate.dispatch(#"{"type":"mark_watched","metaId":"new-native-movie","name":"New native movie","metadata":{"type":"movie"}}"#, now: 1720000010)
        check(try VortxNativeSession.validateLegacyCompatibility(scope: legacyScope, ownerName: owner.name, snapshot: localCandidate.stateJSON(),
                                                          nativeSync: nil, material: material, abi: VortxCABI()) == .accepted)
        localCandidate.close()
        if case .object(var noReceipt) = remoteCarrier {
            noReceipt.removeValue(forKey: "legacyImport")
            do { try VortxNativeSession.validateLegacyCompatibility(scope: legacyScope, ownerName: owner.name, snapshot: nil,
                                                                   nativeSync: .object(noReceipt), material: material, abi: VortxCABI()); fatalError("missing peer import receipt silently seeded") }
            catch VortxNativeError.invalidSnapshot {}
        }
        var harmlessSource = source; harmlessSource["futureTheme"] = ["color": "blue", "unknown": true]
        let harmlessMaterial = try VortxLegacyBootstrapMaterial.encode(document: JSONSerialization.data(withJSONObject: harmlessSource), roster: [owner, child], ownerProfileID: owner.id, rosterModifiedSeconds: 1720000000.1234)
        check(try JSONDecoder().decode(VortxJSON.self, from: harmlessMaterial) == JSONDecoder().decode(VortxJSON.self, from: material))
        check(try VortxNativeSession.validateLegacyCompatibility(scope: legacyScope, ownerName: owner.name, snapshot: migrationState,
                                                          nativeSync: remoteCarrier, material: harmlessMaterial, abi: VortxCABI()) == .accepted)
        var pendingSource = source; pendingSource["nativeSync"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(remoteCarrier))
        pendingSource["profileEdits"] = ["editedAt": 1720000100000.5, "roster": [["id": owner.id.uuidString, "name": "Pending web rename"]]]
        do { _ = try VortxLegacyBootstrapMaterial.encode(document: JSONSerialization.data(withJSONObject: pendingSource), roster: [owner, child], ownerProfileID: owner.id, rosterModifiedSeconds: 1720000000.1234); fatalError("native carrier bypassed pending web edits") }
        catch is VortxLegacyBootstrapMaterial.ReconciliationRequired {}
        _ = try await migrated.dispatch([rawImport], now: 10)
        check(try await migrated.stateJSON() == migrationState) // exact replay cannot change imported clocks
        var different = try JSONSerialization.jsonObject(with: Data(rawImport.utf8)) as! [String: Any]
        var changedMaterial = different["material"] as! [String: Any]; changedMaterial["rosterModifiedSeconds"] = 1720000001.1234
        different["material"] = changedMaterial
        do { _ = try await migrated.dispatch([String(decoding: JSONSerialization.data(withJSONObject: different), as: UTF8.self)], now: 11); fatalError("different legacy material replaced native authority") }
        catch VortxNativeError.invalidResponse {}
        check(try migrationStore.read(scope: legacyScope) == migrationState)
        // A changed field without a new source clock remains unsupported, including on kernels
        // that now reconcile properly timestamped old-client edits.
        var unsupportedMaterial = try JSONSerialization.jsonObject(with: material) as! [String: Any]
        var unsupportedProfiles = unsupportedMaterial["roster"] as! [[String: Any]]
        unsupportedProfiles[0]["name"] = "Unclocked legacy rename"
        unsupportedMaterial["roster"] = unsupportedProfiles
        let changedBytes = try JSONSerialization.data(withJSONObject: unsupportedMaterial)
        // A kernel-rejected legacy delta is held, never imported: native mount/sync continue on the
        // unchanged native state, and the reason is a sanitized kernel code rather than material bytes.
        func requireHeld(_ outcome: VortxNativeSession.LegacyReconciliation?, _ message: String) {
            guard case .held(let reason, let delta) = outcome else { fatalError(message) }
            check(reason != "unclassified" && reason.range(of: "^[a-z][a-z0-9/_-]*$", options: .regularExpression) != nil)
            // The held outline names the bucket and field, never the renamed value or a profile id.
            check(delta.contains("roster(~1:name)") && !delta.contains("Unclocked") && !delta.contains(owner.id.uuidString)
                  && !delta.contains(child.id.uuidString))
        }
        let summaryOwner = "00000000-0000-0000-0000-0000000000a1", summaryChild = "00000000-0000-0000-0000-0000000000b2"
        let summaryBase: VortxJSON = .object([
            "rosterModifiedSeconds": .number(20), "deletedProfileIds": .array([]),
            "roster": .array([.object(["id": .string(summaryOwner), "name": .string("Owner")]), .object(["id": .string(summaryChild), "name": .string("Kid")])]),
            "watches": .object([summaryChild: .array([.object(["metaId": .string("tt1"), "videoId": .string("tt1:1:1"), "positionMs": .integer(10)])])]),
            "libraries": .object([summaryOwner: .object(["items": .array([]), "intents": .array([])])]),
            "addons": .object([summaryOwner: .object(["items": .array([.object(["transportUrl": .string("https://a.example/manifest.json")])]),
                                                      "order": .array([]), "intents": .array([])])])])
        let summaryNext: VortxJSON = .object([
            "rosterModifiedSeconds": .number(19), "deletedProfileIds": .array([]),
            "roster": .array([.object(["id": .string(summaryOwner), "name": .string("Owner")]), .object(["id": .string(summaryChild), "name": .string("Kid")])]),
            "watches": .object([summaryChild: .array([.object(["metaId": .string("tt1"), "videoId": .string("tt1:1:1"), "positionMs": .integer(90)]),
                                                     .object(["metaId": .string("tt2"), "positionMs": .integer(5)])])]),
            "libraries": .object([summaryOwner: .object(["items": .array([.object(["_id": .string("tt3")])]), "intents": .array([])])]),
            "addons": .object([summaryOwner: .object(["items": .array([]), "order": .array([]), "intents": .array([])])])])
        let outline = VortxLegacyDeltaSummary.describe(base: summaryBase, next: summaryNext, ownerProfileID: summaryOwner)
        check(outline == "rosterClock=older,addons.items:owner(-1),libraries.items:owner(+1),watches:p1(+1/~1:positionMs)")
        check(VortxLegacyDeltaSummary.describe(base: summaryBase, next: summaryBase, ownerProfileID: summaryOwner) == "none")
        func shrinkItem(_ id: String) -> VortxJSON { .object(["kind": .string("standard"), "type": .string("series"), "id": .string(id)]) }
        let shrinkBefore: VortxJSON = .object(["libraries": .object([
            summaryOwner: .object(["items": .array([shrinkItem("tt-kept"), shrinkItem("tt-gone")])]),
            summaryChild: .object(["items": .array([shrinkItem("tt-child")])])])])
        let shrinkAfter: VortxJSON = .object(["libraries": .object([
            summaryOwner: .object(["items": .array([shrinkItem("tt-kept"), shrinkItem("tt-new")])]),
            summaryChild: .object(["items": .array([])])])])
        let shrink = VortxNativeSession.libraryShrink(from: shrinkBefore, to: shrinkAfter, ownerProfileID: summaryOwner) ?? ""
        // A swap still reports the removed title; a profile is named by a digest tag, never its ID or titles.
        check(shrink.hasPrefix("owner(1),p") && shrink.hasSuffix("(1)") && !shrink.contains(summaryChild) && !shrink.contains("tt-"))
        check(VortxNativeSession.libraryShrink(from: shrinkBefore, to: shrinkBefore, ownerProfileID: summaryOwner) == nil)
        for remote in [nil, remoteCarrier] {
            requireHeld(try VortxNativeSession.validateLegacyCompatibility(scope: legacyScope, ownerName: owner.name, snapshot: migrationState,
                                                                          nativeSync: remote, material: changedBytes, abi: VortxCABI()),
                        "changed legacy material silently accepted")
        }
        requireHeld(try VortxNativeSession.validateLegacyCompatibility(scope: legacyScope, ownerName: owner.name, snapshot: nil,
                                                                      nativeSync: remoteCarrier, material: changedBytes, abi: VortxCABI()),
                    "incompatible legacy delta accepted with a native peer")
        let merge = String(decoding: try JSONEncoder().encode(VortxJSON.object(["type": .string("merge_native_sync"), "document": remoteCarrier])), as: UTF8.self)
        _ = try await migrated.dispatch([merge], now: 12, legacyMaterial: changedBytes)
        requireHeld(await migrated.legacyReconciliation, "warm sync accepted an incompatible legacy source")
        check(try await migrated.stateJSON() == migrationState) // the unclocked rename was not imported
        check(try migrationStore.read(scope: legacyScope) == migrationState)
        _ = try await migrated.dispatch([merge], now: 13, legacyMaterial: material)
        check(await migrated.legacyReconciliation == .accepted)
        check(try migrationStore.read(scope: legacyScope) == migrationState)
        var acceptedMigrationState = migrationState
        if remoteCarrier["legacyImport"]?["baseline"] != nil {
            var clockedMaterial = try JSONSerialization.jsonObject(with: material) as! [String: Any]
            var clockedRoster = clockedMaterial["roster"] as! [[String: Any]]
            let ownerIndex = clockedRoster.firstIndex { $0["id"] as? String == owner.id.uuidString }!
            clockedRoster[ownerIndex]["name"] = "Timestamped peer rename"
            clockedMaterial["roster"] = clockedRoster; clockedMaterial["rosterModifiedSeconds"] = 1720000100.0
            let clockedBytes = try JSONSerialization.data(withJSONObject: clockedMaterial)
            _ = try await migrated.dispatch([#"{"type":"get_state"}"#], now: 1720000200, legacyMaterial: clockedBytes)
            acceptedMigrationState = try await migrated.stateJSON()
            let acceptedState = try JSONDecoder().decode(VortxJSON.self, from: Data(acceptedMigrationState.utf8))
            check(acceptedState["roster"]?["profiles"]?[owner.id.uuidString]?["name"] == .string("Timestamped peer rename"))
            check(acceptedState["nativeSync"]?["legacyImport"]?["fingerprint"] == remoteCarrier["legacyImport"]?["fingerprint"])
            check(try migrationStore.readLegacyMaterial(scope: legacyScope).map { try JSONDecoder().decode(VortxJSON.self, from: $0) } == JSONDecoder().decode(VortxJSON.self, from: material))
            _ = try await migrated.dispatch([#"{"type":"get_state"}"#], now: 1720000300, legacyMaterial: material)
            check(try await migrated.stateJSON() == acceptedMigrationState) // acknowledged ancestor cannot undo rename
            check(try VortxNativeSession.validateLegacyCompatibility(scope: legacyScope, ownerName: owner.name, snapshot: nil,
                nativeSync: acceptedState["nativeSync"], material: clockedBytes, abi: VortxCABI()) == .accepted)
            print("Live private legacy reconciliation: clocked peer rename, immutable original receipt/archive, ancestor no-op and cold native peer admission passed")
        }
        await migrated.close()
        let migratedCold = try VortxNativeSession(scope: legacyScope, ownerName: "Owner", abi: VortxCABI(), store: migrationStore, transport: VortxCResourceTransport())
        check(try await migratedCold.stateJSON() == acceptedMigrationState)
        _ = try await migratedCold.dispatch([#"{"type":"switch_profile","id":"10000000-0000-0000-0000-000000000001"}"#], now: 11)
        check(try await migratedCold.resumeSeconds(id: "opaque-episode", profileID: child.id.uuidString) == 12.345)
        let profilesFacade = try await VortxNativeCoreFacade.create(session: migratedCold, registry: [], changed: { _ in })
        var editedChild = child; editedChild.name = "Updated Child"; editedChild.avatar = "moon"; editedChild.textScale = 1.25
        let profileMutation = try VortxNativeProfiles.mutation(editedChild, previous: child, ownerID: owner.id.uuidString)
        try await profilesFacade.mutateProfiles(profileMutation.0, hostEdits: [profileMutation.1], expectedProfileID: child.id.uuidString, expectedAccountGeneration: profilesFacade.accountGeneration)
        await profilesFacade.settled()
        let profileState = try JSONDecoder().decode(VortxJSON.self, from: profilesFacade.stateData("native_state")!)
        let hostState = try JSONDecoder().decode(VortxJSON.self, from: profilesFacade.stateData("native_host_preferences")!)
        let projectedProfiles = try VortxNativeProfiles.project(state: profileState, host: hostState, baseline: [owner, child])
        check(projectedProfiles.first(where: { $0.id == child.id })?.name == "Updated Child")
        check(projectedProfiles.first(where: { $0.id == child.id })?.avatar == "moon")
        check(projectedProfiles.first(where: { $0.id == child.id })?.textScale == 1.25)
        check(try migrationStore.readHostPreferences(scope: legacyScope) != nil)
        let newProfile = UserProfile(id: UUID(uuidString: "30000000-0000-0000-0000-000000000001")!, name: "New viewer", avatar: "star")
        let create = try VortxNativeProfiles.mutation(newProfile, previous: nil, ownerID: owner.id.uuidString)
        try await profilesFacade.mutateProfiles(create.0, hostEdits: [create.1], expectedProfileID: child.id.uuidString, expectedAccountGeneration: profilesFacade.accountGeneration)
        await profilesFacade.settled()
        let addedState = try JSONDecoder().decode(VortxJSON.self, from: profilesFacade.stateData("native_state")!)
        check(addedState["roster"]?["profiles"]?[newProfile.id.uuidString]?["name"] == .string("New viewer"))
        try await profilesFacade.mutateProfiles([.object(["type": .string("delete_profile"), "id": .string(newProfile.id.uuidString)])], hostEdits: [], expectedProfileID: child.id.uuidString, expectedAccountGeneration: profilesFacade.accountGeneration)
        await profilesFacade.settled()
        let deletedState = try JSONDecoder().decode(VortxJSON.self, from: profilesFacade.stateData("native_state")!)
        check(deletedState["roster"]?["profiles"]?[newProfile.id.uuidString]?["deleted"] == .bool(true))
        await profilesFacade.shutdown()
        print("Live native Swift C ABI: hydration/deltas; full resources; facade Board/Discover/Search/Meta/streams/subtitles/library; scoped FIFO profile/progress, registry rebind and encrypted nativeSync/watchContexts cold reopen passed")
        print("Live Apple authenticated importer: historical owner/PIN, fractional watch material, saved-vs-played separation, material-2 witnessed own CAS/shared-return, nativeSync-4 cold export/import and encrypted cold episode resume passed")
    }
}
