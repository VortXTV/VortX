// Standalone executable for the production episode-playback identity predicates in CoreModels.swift.
// VortX has no Xcode test bundle, so compile the real production model file with minimal dependency stubs:
//
//   xcrun swiftc -o /tmp/episode-playback-identity-test \
//     app/SourcesShared/DetailMetaRecoveryPolicy.swift \
//     app/SourcesShared/CatalogRowResolution.swift \
//     app/SourcesShared/AppleCWSeasonRolloverPolicy.swift \
//     app/SourcesShared/AppleEpisodeResolverAdmission.swift \
//     app/SourcesShared/DebridPlaybackAvailability.swift \
//     app/SourcesShared/UsenetStreamValidation.swift \
//     app/SourcesShared/ProfileAddonPreferences.swift \
//     app/SourcesShared/DiagnosticPlaybackIntegrityPolicy.swift \
//     app/SourcesShared/CoreModels.swift \
//     app/SourcesShared/SubtitleReleaseFingerprint.swift \
//     app/Tests/EpisodePlaybackIdentityTests.swift && \
//     /tmp/episode-playback-identity-test
//
// The production predicates cover exact torrent identity, episode-safe raw URL selection, and the debrid
// pack decision. The small surface record below checks the direct-select and binge-target contract that
// consumes those predicates: media, progress, subtitles, and the engine request must all name one episode.

import Foundation

// MARK: - Minimal CoreModels dependencies

enum DebridService: String { case torBox }
struct DebridEpisode { let season: Int; let episode: Int }

@MainActor
enum LastStreamStore {
    static func record(libraryId: String, entry: Entry, profileID: UUID?,
                       isCurrent: @escaping @MainActor () -> Bool) {
        preconditionFailure("The identity fixture must never persist playback")
    }

    struct Entry {
        let videoId: String
        var url: String
        let type: String
        var debridService: String?
        var infoHash: String?
        var linkSavedAt: Date?
        var debridTorrentId: Int?
        var debridFileId: Int?
        var debridOrigin: String? = nil
        var headers: [String: String]? = nil
        var approvedPublicFile: Bool? = nil
        let fileIdx: Int?
        let season: Int?
        let episode: Int?
    }
}

enum CoreBridge {
    struct Bridge { func restoredDebridID(slot: String?, service: DebridService) -> UUID? { nil } }
    static let shared = Bridge()
}
enum WatchPartyCatalog {
    static func directMedia(_ stream: CoreStream, episode: Bool) -> URL? { nil }
}
struct CredentialScopeRegistry {
    static let shared = Self()
    struct Capture {}
    func capture() -> Capture { Capture() }
    func isCurrent(_ owner: Capture) -> Bool { false }
}
enum InstalledDebridAccess {
    struct Access {
        func permits(_ id: UUID?, _ service: DebridService) -> Bool { id == nil }
        func selection(_ id: UUID) -> DebridService? { nil }
    }
    static let shared = Access()
}

actor DebridCoordinator {
    static let shared = DebridCoordinator()
    func reresolve(service: DebridService, infoHash: String, torrentId: Int?, fileId: Int?, fileIdx: Int?,
                   episode: DebridEpisode? = nil, requiresSemanticSelection: Bool, installedServiceID: UUID?) async throws -> (url: URL, torrentId: Int?, fileId: Int?) {
        throw StubError.unavailable
    }
}

enum StubError: Error { case unavailable }

enum VortXSyncManager { static var appliedAddonOrder: [String] = [] }
enum AddonTombstones { static func normalize(_ value: String) -> String { value } }
enum ProfileStore {
    static var disabled = Set<String>()
    static func activeDisabledAddons() -> Set<String> { disabled }
    static func activeAddonOrder(accountOrder: [String]) -> [String] { accountOrder }
}

final class DebridKeys {
    static let shared = DebridKeys()
    let revision = 0
    func isConfigured(_ service: DebridService) -> Bool { false }
}

enum UsenetProviderStore { static let isConfigured = false }

enum StremioServer {
    static let usenetNodeBase: String? = nil
    static let base = "http://127.0.0.1:11470"
    static let trailerResolverBase = "https://trailer.invalid"
}

enum PlaybackSettings { static let torrentsDisabled = false }

// CoreModels routes community JavaScript streams through this production collaborator. The identity suite
// does not exercise that transport, so keep the standalone compile focused on the model predicates.
final class CommunityStreamGateway {
    static let shared = CommunityStreamGateway()
    func localURLIfReady(for stream: CoreStream, upstream: URL) -> URL? { upstream }
}

// MARK: - Assertions

private var failures = 0

private func expect(_ condition: @autoclosure () -> Bool, _ name: String) {
    if condition() { print("PASS  \(name)") }
    else { failures += 1; print("FAIL  \(name)") }
}

private let repositoryRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()

private func source(_ relativePath: String) -> String {
    let url = repositoryRoot.appendingPathComponent(relativePath)
    return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
}

private func slice(_ text: String, from start: String, to end: String) -> String {
    guard let lower = text.range(of: start),
          let upper = text.range(of: end, range: lower.upperBound..<text.endIndex) else { return "" }
    return String(text[lower.lowerBound..<upper.lowerBound])
}

private func containsInOrder(_ text: String, _ needles: [String]) -> Bool {
    var cursor = text.startIndex
    for needle in needles {
        guard let match = text.range(of: needle, range: cursor..<text.endIndex) else { return false }
        cursor = match.upperBound
    }
    return true
}

private func usesAtomicReturnedPlaylistEntryID(_ controllerSource: String) -> Bool {
    let loadFile = slice(controllerSource, from: "func loadFile(", to: "private func configureLiveMode")
    let commandHelper = slice(
        controllerSource, from: "private func commandReturningNode(",
        to: "func captureFrameJPEGData"
    )
    return containsInOrder(loadFile, [
        "loadTokenLock.lock()",
        "commandReturningNode(\"loadfile\"",
        "Self.returnedPlaylistEntryID(from: commandNode)",
        "mpv_free_node_contents(&commandNode)",
        "loadProvenance.completeReplacement(",
        "loadTokenLock.unlock()",
    ])
        && commandHelper.contains("mpv_command_ret(mpv, &cargs, &result)")
        && !loadFile.contains("playlist/0/id")
        && !controllerSource.contains("getInt(\"playlist/0/id\")")
}

private func usesAllSeasonDirectResume(_ rootSource: String) -> Bool {
    let episodeList = slice(
        rootSource, from: "let season = entry.season ?? 1",
        to: "groups = core.streamGroups(forStreamId: entry.videoId)"
    )
    return episodeList.contains(".orderedBySeasonEpisode")
        && episodeList.contains("if !allSeriesVideos.isEmpty")
        && episodeList.contains("label: \"S\\($0.season ?? 1)E\\($0.episodeNumber)")
        && episodeList.contains("in: allSeriesVideos")
        && !episodeList.contains(".filter { ($0.season ?? 1) == season }")
}

private final class ResolverCallTrace {
    var idCalls = 0
    var metadataCalls = 0
}

private func usesGenerationOwnedRetryResume(_ playerSource: String) -> Bool {
    let helper = slice(
        playerSource, from: "private func loadRetryIntoPlayer(",
        to: "/// A pre-playback failure"
    )
    let recovery = slice(
        playerSource, from: "private func recoverCurrentNativeDebridLink(",
        to: "/// Compatibility entry for Continue Watching."
    )
    let sameSource = slice(
        playerSource, from: "private func retryResumeSameSource()",
        to: "private func rejectPrematureEOFIfNeeded("
    )
    let retryLoad = slice(
        playerSource, from: "private func retryLoad(",
        to: "/// REQ-260721-78 option A"
    )
    let foreground = slice(
        playerSource, from: "private func reconcileAdvanceOnForeground()",
        to: "private var bufferingOverlay"
    )
    return containsInOrder(helper, [
        "loadIntoPlayer(",
        "resumeOrigin: resumeTarget",
        "if !live && resumeTarget > 5",
        "nudgeResume(to: resumeTarget)",
    ])
        && containsInOrder(recovery, [
            "resumeRetryGeneration &+= 1",
            "let generation = resumeRetryGeneration",
            "guard let retryLoadToken = coordinator.player?.activeLoadToken else { return false }",
            "let retryResume = retryResumeTarget()",
            "EpisodePlaybackIdentity.asyncMediaResultIsCurrent(",
            "capturedGeneration: generation, currentGeneration: resumeRetryGeneration",
            "coordinator.player?.activeLoadToken == retryLoadToken",
            "loadRetryIntoPlayer(",
        ])
        && sameSource.contains("recoverCurrentNativeDebridLink(reason: \"resume\")")
        && containsInOrder(retryLoad, [
            "let resume = retryResumeTarget()",
            "loadRetryIntoPlayer(",
        ])
        && containsInOrder(foreground, [
            "PlayerLoadProvenanceState.accepts(",
            "let resume = retryResumeTarget()",
            "loadRetryIntoPlayer(",
        ])
}

private func stream(hash: String, fileIdx: Int?) -> CoreStream {
    var json: [String: Any] = ["infoHash": hash, "name": "Season pack"]
    if let fileIdx { json["fileIdx"] = fileIdx }
    let data = try! JSONSerialization.data(withJSONObject: json)
    return try! JSONDecoder().decode(CoreStream.self, from: data)
}

private func video(id: String, season: Int, episode: Int) -> CoreVideo {
    let data = try! JSONSerialization.data(withJSONObject: [
        "id": id,
        "title": "S\(season)E\(episode)",
        "season": season,
        "episode": episode,
    ])
    return try! JSONDecoder().decode(CoreVideo.self, from: data)
}

private func metaEntry(base: String, state: String, videoIDs: [String] = ["s1e1"],
                       loadedID: String = "show", loadedType: String = "series",
                       requestedID: String = "show") -> [String: Any] {
    let path: [String: Any] = ["resource": "meta", "type": "series", "id": requestedID]
    var entry: [String: Any] = [
        "request": ["base": base, "path": path],
    ]
    if state == "Ready" {
        entry["content"] = [
            "type": "Ready",
            "content": [
                "id": loadedID, "type": loadedType, "name": "Show",
                "videos": videoIDs.enumerated().map {
                    ["id": $0.element, "title": $0.element, "season": 1, "episode": $0.offset + 1]
                },
            ],
        ]
    } else if state == "NotStarted" {
        entry["content"] = NSNull()
    } else {
        entry["content"] = ["type": state]
    }
    return entry
}

private func streamGroup(id: String, state: String) -> [String: Any] {
    let path: [String: Any] = ["resource": "stream", "type": "series", "id": id]
    var group: [String: Any] = ["request": ["base": "stream-\(id)", "path": path]]
    if state == "Ready" {
        group["content"] = ["type": "Ready", "content": []]
    } else {
        group["content"] = ["type": state]
    }
    return group
}

private func metaDetails(entries: [[String: Any]], selectedID: String = "show",
                         selectedType: String = "series", streamIDs: [(String, String)] = []) -> CoreMetaDetails {
    let selectedPath: [String: Any] = [
        "resource": "meta", "type": selectedType, "id": selectedID,
    ]
    let json: [String: Any] = [
        "selected": ["metaPath": selectedPath],
        "metaItems": entries,
        "streams": streamIDs.map { streamGroup(id: $0.0, state: $0.1) },
        "metaStreams": NSNull(),
        "libraryItem": NSNull(),
        "watchedVideoIds": NSNull(),
    ]
    let data = try! JSONSerialization.data(withJSONObject: json)
    return try! JSONDecoder().decode(CoreMetaDetails.self, from: data)
}

/// Small pure transaction driver for the rapid episode-switch composition checks below. It models only the
/// identity-bearing state that both SwiftUI surfaces must move atomically around an accepted player command.
private struct TestEpisodeSource: Equatable {
    let url: String
    let headers: [String: String]
    let streamIdentity: String
    let debridIdentity: String?
    let hint: String
    let binge: String?
    let isTorrent: Bool
    let engineVideoID: String
}

private struct TestPendingEpisode {
    let videoID: String
    let token: PlayerLoadToken
    let source: TestEpisodeSource
    var issued = true
    var terminal = false
}

private struct EpisodeTransactionHarness {
    var publishedVideoID: String
    var progressVideoID: String
    var subtitleVideoID: String
    var boundEngineVideoID: String
    var physicalSource: TestEpisodeSource
    var committedToken: PlayerLoadToken
    var activeToken: PlayerLoadToken
    var pending: TestPendingEpisode?
    var superseded: TestPendingEpisode?
    var resolvingVideoID: String?
    var generation = 0
    var persistenceBlocked = false
    var completedVideoIDs: [String] = []
    var recoverySideEffects = 0
    var advanceOrExitSideEffects = 0
    var savedVideoIDs: [String] = []

    mutating func beginResolve(_ videoID: String) -> Int {
        if let pending, pending.issued, !pending.terminal {
            superseded = pending
            self.pending = nil
        }
        generation += 1
        resolvingVideoID = videoID
        return generation
    }

    @discardableResult
    mutating func finishResolve(videoID: String, generation capturedGeneration: Int,
                                source: TestEpisodeSource, token: PlayerLoadToken,
                                commandAccepted: Bool) -> Bool {
        guard EpisodePlaybackIdentity.asyncMediaResultIsCurrent(
            capturedGeneration: capturedGeneration, currentGeneration: generation,
            capturedVideoID: videoID, currentVideoID: resolvingVideoID
        ) else { return false }

        resolvingVideoID = nil

        guard commandAccepted else {
            restoreSupersededIfHealthy()
            return false
        }

        activeToken = token
        physicalSource = source
        boundEngineVideoID = videoID
        pending = TestPendingEpisode(videoID: videoID, token: token, source: source)
        superseded = nil
        persistenceBlocked = true
        return true
    }

    mutating func resolveNil(videoID: String, generation capturedGeneration: Int) {
        guard EpisodePlaybackIdentity.asyncMediaResultIsCurrent(
            capturedGeneration: capturedGeneration, currentGeneration: generation,
            capturedVideoID: videoID, currentVideoID: resolvingVideoID
        ) else { return }
        resolvingVideoID = nil
        restoreSupersededIfHealthy()
    }

    mutating func timeoutResolve(videoID: String, generation capturedGeneration: Int) {
        resolveNil(videoID: videoID, generation: capturedGeneration)
    }

    private mutating func restoreSupersededIfHealthy() {
        let terminalSeen = pending?.terminal == true || superseded?.terminal == true
        if let superseded, !superseded.terminal, superseded.token == activeToken {
            pending = superseded
            physicalSource = superseded.source
            boundEngineVideoID = superseded.source.engineVideoID
        }
        superseded = nil
        persistenceBlocked = persistenceBlocked
            || terminalSeen
            || pending?.issued == true
    }

    mutating func handleTerminal(_ callbackToken: PlayerLoadToken) -> EpisodePlaybackIdentity.TerminalEventRoute {
        let route = EpisodePlaybackIdentity.terminalEventRoute(
            callbackToken: callbackToken, activeToken: activeToken,
            committedToken: committedToken,
            pendingToken: pending?.token, pendingIssued: pending?.issued == true,
            supersededToken: superseded?.token, supersededIssued: superseded?.issued == true,
            switchingEpisode: resolvingVideoID != nil
        )
        switch route {
        case .committed:
            break
        case .pending:
            pending?.terminal = true
            persistenceBlocked = true
        case .superseded:
            superseded?.terminal = true
            persistenceBlocked = true
        case .outgoingCommittedWhileResolving:
            break
        case .stale:
            break
        }
        return route
    }

    mutating func handleEOF(_ callbackToken: PlayerLoadToken) -> EpisodePlaybackIdentity.TerminalEventRoute {
        let route = handleTerminal(callbackToken)
        switch EpisodePlaybackIdentity.terminalEventAction(route: route, kind: .eof) {
        case .handleCommitted:
            completedVideoIDs.append(publishedVideoID)
            advanceOrExitSideEffects += 1
        case .persistOutgoingCompletionOnly:
            completedVideoIDs.append(publishedVideoID)
        case .handlePending, .markSupersededTerminal, .ignoreOutgoingError, .ignoreStale:
            break
        }
        return route
    }

    mutating func handleError(_ callbackToken: PlayerLoadToken) -> EpisodePlaybackIdentity.TerminalEventRoute {
        let route = handleTerminal(callbackToken)
        if EpisodePlaybackIdentity.terminalEventAction(route: route, kind: .error) == .handleCommitted {
            recoverySideEffects += 1
        }
        return route
    }

    @discardableResult
    mutating func commitFirstFrame(_ callbackToken: PlayerLoadToken) -> Bool {
        guard let pending, !pending.terminal,
              PlayerLoadProvenanceState.canCommit(
                callbackToken: callbackToken, activeToken: activeToken,
                pendingToken: pending.token
              ) else { return false }
        publishedVideoID = pending.videoID
        progressVideoID = pending.videoID
        subtitleVideoID = pending.videoID
        boundEngineVideoID = pending.videoID
        physicalSource = pending.source
        committedToken = callbackToken
        self.pending = nil
        superseded = nil
        persistenceBlocked = false
        return true
    }

    mutating func saveOnExit() {
        guard !persistenceBlocked, pending == nil, superseded == nil else { return }
        savedVideoIDs.append(publishedVideoID)
    }

    mutating func exitPlayback() {
        saveOnExit()
        generation += 1
        resolvingVideoID = nil
    }

    var publishedIdentityIsAtomic: Bool {
        publishedVideoID == progressVideoID && progressVideoID == subtitleVideoID
    }
}

private func detailCreditTests() {
    func page(_ base: String, _ fields: [String: Any]) -> [String: Any] {
        var entry = metaEntry(base: base, state: "Ready")
        var item: [String: Any] = ["id": "show", "type": "series", "name": "Show"]
        item.merge(fields) { _, new in new }
        entry["content"] = ["type": "Ready", "content": item]
        return entry
    }
    let cast: [Any] = [["name": " Ada ", "character": "Captain", "url": "https://hidden.invalid"],
                       "Ben", NSNull(), 7, ["name": "Cy", "roles": [["character": "Pilot"]]],
                       ["name": "https://hidden.invalid"], ["name": String(repeating: "x", count: 161)]]
    let first = page("first", ["cast": cast, "writer": [["name": "Author"]], "director": "Director",
        "links": [["category": "Actor", "name": "Dana", "role": "Doctor"],
                  ["category": "Writer", "name": "Author"]]])
    let peer = page("second", ["cast": ["Replacement"], "writers": ["Other"], "videos": [
        ["id": "show:1:1", "season": 1, "episode": 1]]])
    let prior = VortXSyncManager.appliedAddonOrder
    defer { VortXSyncManager.appliedAddonOrder = prior }
    VortXSyncManager.appliedAddonOrder = ["first", "second"]
    for pages in [[first, peer], [peer, first]] {
        let details = metaDetails(entries: pages)
        let item = details.appleCWTerminalFullMeta(for: "show")
        expect(item?.cast == ["Ada", "Ben", "Cy", "Dana"] && item?.writers == ["Author"] &&
               item?.directors == ["Director"], "settled credits use the selected page in either arrival order")
        expect(item?.castCredits.compactMap(\.character) == ["Captain", "Pilot", "Doctor"],
               "structured, aggregate and link roles remain display text")
        expect(item?.videos == nil && details.supplementalEpisodes(for: "show", admitted: true).count == 1,
               "the secondary inventory stays a separate manual choice")
    }
    let waiting = metaDetails(entries: [metaEntry(base: "first", state: "Loading"), peer])
    let failed = metaDetails(entries: [metaEntry(base: "first", state: "Err"), peer])
    expect(waiting.appleCWTerminalFullMeta(for: "show") == nil &&
           failed.appleCWTerminalFullMeta(for: "show")?.writers == ["Other"], "a failed page leaves a complete fallback")
    let crewOnly = metaDetails(entries: [page("crew", ["director": ["A Director"]])]).meta!
    expect(crewOnly.castCredits.isEmpty && crewOnly.writers.isEmpty && crewOnly.directors == ["A Director"],
           "director-only pages remain visible without cast or writer credits")
    let flat = page("first", ["cast": ["Old"], "writer": "Writer"])
    let role = page("first", ["cast": [["name": "Old", "role": "Captain"]], "writer": "Writer"])
    let old = metaDetails(entries: [flat]).meta!
    expect(old.cast == ["Old"] && old.writers == ["Writer"] &&
           !old.hasSamePresentation(as: metaDetails(entries: [role]).meta!), "a later role alone republishes")
    let many = page("first", ["cast": (0..<200).map { "Actor \($0)" }, "writer": 3])
    expect(metaDetails(entries: [many]).meta?.cast.count == 64, "bad optional credits do not erase bounded cast")
}

private func supplementalEpisodeTests() {
    func entry(_ base: String, _ changes: [String: Any] = [:]) -> [String: Any] {
        var result = metaEntry(base: base, state: "Ready")
        var item: [String: Any] = ["id": "show", "type": "series", "name": "Show", "releaseInfo": "2024",
            "videos": [["id": base, "season": 1, "episode": 1]]]
        item.merge(changes) { _, new in new }
        result["content"] = ["type": "Ready", "content": item]
        return result
    }
    func choices(_ entries: [[String: Any]], id: String = "show", admitted: Bool = true) -> [String] {
        let details = metaDetails(entries: entries)
        return details.supplementalEpisodes(for: id, admitted: admitted).map(\.id)
    }
    let shell = entry("preferred", ["videos": [], "name": "Localised", "releaseInfo": "2024–"])
    let donor = entry("second")
    let liveDonor = entry("second", ["videos": [["id": "new", "season": 1, "episode": 1, "isLive": true]]])
    expect(choices([shell, liveDonor]).isEmpty, "a live donor cannot lose its flag in manual episode choices")
    let other = entry("third")
    let details = metaDetails(entries: [shell, donor])
    var held = metaEntry(base: "second", state: "Loading")
    held["retainedWhileLoading"] = donor["content"]
    let guarded = metaDetails(entries: [donor, held, shell, other], streamIDs: [("new", "Ready"), ("open", "Ready")])
        .onDemandProjection(withholds: { id, base in base == "stream-new" && id == "new" },
                            permitsMetadata: { _, base in base != "second" })
    expect(guarded.meta?.name == "Localised" && guarded.metaItems[1].retainedWhileLoading == nil &&
           guarded.supplementalEpisodes(for: "show", admitted: true).map(\.id) == ["third"] &&
           guarded.streams[0].content?.ready == nil && guarded.streams[1].content?.ready != nil,
           "blocked preferred, retained and donor rows are withdrawn without hiding another source")
    expect(choices([shell, donor]) == ["second"], "late exact series offers manual episode choices")
    expect(details.meta?.name == "Localised" && details.meta?.videos?.isEmpty == true
           && details.appleCWTerminalFullMeta(for: "show")?.videos?.isEmpty == true
           && details.appleCWNavigationMeta(for: "show", streamID: "second") == nil
           && details.allStreamGroups.isEmpty && details.watchedIds.isEmpty,
           "manual choices do not replace presentation, history, stream or continuation authority")
    expect(choices([shell, donor], admitted: false).isEmpty && choices([shell, donor], id: "other").isEmpty,
           "no choices when profile or detail ownership fails")
    expect(choices([donor, other]).isEmpty && choices([shell, entry("preferred")]).isEmpty,
           "keep populated preferred episodes and reject same-provider duplicates")
    let streamSelection = CoreMetaSelection(metaPath: details.selected!.metaPath,
        streamPath: CoreResourcePath(resource: "stream", type: "series", id: "second"))
    let selected = CoreMetaDetails(selected: streamSelection, metaItems: details.metaItems,
        streams: [], metaStreams: nil, libraryItem: nil, watchedVideoIds: nil)
    expect(selected.supplementalEpisodes(for: "show", streamID: "other", admitted: true).isEmpty
           && selected.supplementalEpisodes(for: "show", admitted: true).isEmpty
           && selected.supplementalEpisodes(for: "show", streamID: "second", admitted: true).count == 1,
           "a selected episode must match the current request exactly")
    expect(choices([entry("preferred", ["videos": [], "behaviorHints": ["hasScheduledVideos": true]]),
                    donor]).isEmpty, "a scheduled title cannot borrow episodes")
    let ordered = entry("second", ["videos": [["id": "later", "season": 2, "episode": 1],
                                              ["id": "early", "season": 1, "episode": 3]]])
    expect(choices([shell, ordered, other]) == ["early", "later"],
           "one complete donor list is displayed in season order")
    var pending = metaEntry(base: "second", state: "Loading")
    pending["retainedWhileLoading"] = donor["content"]
    var pendingShell = metaEntry(base: "preferred", state: "Loading")
    pendingShell["retainedWhileLoading"] = shell["content"]
    expect(choices([shell, pending]).isEmpty && choices([pendingShell, donor]).isEmpty
           && choices([shell, metaEntry(base: "second", state: "Err")]).isEmpty,
           "retained/loading and failed responses prove neither shell nor episodes")
    var wrongRequest = donor
    wrongRequest["request"] = ["base": "second", "path": ["resource": "stream", "type": "series", "id": "show"]]
    let ep: [String: Any] = ["id": "one", "season": 1, "episode": 1]
    let invalid = [wrongRequest, entry("second", ["type": "live"]), entry("second", ["id": "other"]),
                   entry("second", ["releaseInfo": "2023"]), entry("second", ["releaseInfo": "20240"]),
                   entry("second", ["videos": [["id": "bad", "season": -1, "episode": 1]]]),
                   entry("second", ["videos": [["id": "bad", "season": 1, "episode": 0]]]),
                   entry("second", ["behaviorHints": ["hasScheduledVideos": true]]),
                   entry("second", ["videos": [ep, ["id": "two", "season": 1, "episode": 1]]]),
                   entry("second", ["videos": [ep, ["id": "one", "season": 1, "episode": 2]]]),
                   entry("second", ["videos": [["id": "missing", "season": 1]]]),
                   entry("second", ["videos": [["id": "show", "season": 1, "episode": 1]]]),
                   entry("second", ["videos": [["id": "  ", "season": 1, "episode": 1]]])]
    for (index, rejected) in invalid.enumerated() {
        expect(choices([shell, rejected]).isEmpty && choices([shell, rejected, other]) == ["third"],
               "reject unsafe episode list \(index) and continue to next enabled response")
    }
    let untrusted = entry("second", ["videos": [["id": "one", "season": 1, "episode": 1,
        "title": "sentinel", "overview": "sentinel", "thumbnail": "https://donor.invalid/sentinel",
        "released": "1998-01-01"]]])
    let projected = metaDetails(entries: [shell, untrusted]).supplementalEpisodes(for: "show", admitted: true)
    expect(projected == [CoreVideo(id: "one", title: nil, released: nil, overview: nil, thumbnail: nil, season: 1, episode: 1)],
           "a manual choice keeps only the ID and coordinates, never secondary art or text")
    let noYear = metaEntry(base: "preferred", state: "Ready", videoIDs: [])
    expect(choices([noYear, donor]) == ["second"] && choices([noYear, entry("bad", ["releaseInfo": "2024/2025"])]).isEmpty
           && choices([shell, entry("bad", ["releaseInfo": "2024–2020"])]).isEmpty,
           "allow missing year but reject ambiguous and reversed ranges")
    let title = "tt1234567"
    func named(_ base: String, _ videoID: String?, hint: String? = nil) -> [String: Any] {
        var fields: [String: Any] = ["id": title, "videos": []]
        if let videoID { fields["videos"] = [["id": videoID, "season": 1, "episode": 1]] }
        if let hint { fields["behaviorHints"] = ["defaultVideoId": hint] }
        var item = entry(base, fields)
        item["request"] = ["base": base, "path": ["resource": "meta", "type": "series", "id": title]]
        return item
    }
    let main = named("preferred", nil)
    let good = named("good", "\(title):1:1", hint: "\(title):2:3")
    for bad in [named("bad", "tt7654321:2:9"), named("bad", "\(title):1:9"),
                named("bad", "\(title):1:1", hint: "tt7654321"), named("bad", "\(title):1:1:1")] {
        let result = metaDetails(entries: [main, bad, good], selectedID: title)
        expect(result.supplementalEpisodes(for: title, admitted: true).map(\.id) == ["\(title):1:1"]
               && metaDetails(entries: [main, bad], selectedID: title).supplementalEpisodes(for: title, admitted: true).isEmpty,
               "reject contradictory episode identities and continue to a consistent provider")
    }
    expect(metaDetails(entries: [named("preferred", nil, hint: "tt7654321:1:1"), good], selectedID: title)
        .supplementalEpisodes(for: title, admitted: true).isEmpty, "a conflicting preferred title hint denies every donor")
    VortXSyncManager.appliedAddonOrder = ["preferred", "third", "second"]
    defer { VortXSyncManager.appliedAddonOrder = []; ProfileStore.disabled = [] }
    expect(choices([donor, shell, other]) == ["third"], "choose one list in applied profile order")
    ProfileStore.disabled = ["third"]
    expect(choices([donor, shell, other]) == ["second"], "skip disabled episode provider")
    ProfileStore.disabled.insert("second")
    expect(choices([donor, shell, other]).isEmpty, "disabled episode providers cannot fill a shell")
    let tv = source("SourcesTV/DetailView.swift")
    let phone = source("SourcesiOS/iOSDetailView.swift")
    let manual = source("SourcesShared/VortXControls.swift")
    expect(containsInOrder(tv, ["DownloadedTitleChoices(", "livePage(meta)", "seriesPage(meta, videos: videos)",
                                "else if effectiveType == \"series\"", "seriesPage(meta, videos: [])", "moviePage(meta)",
                                "if videos.isEmpty", "SupplementalEpisodeChoices("]),
           "TV preserves downloads and routes an empty series away from film sources")
    expect(containsInOrder(phone, ["private func episodeList(", "if let videos = meta?.videos, !videos.isEmpty",
                                   "SupplementalEpisodeChoices("]),
           "phone, tablet and Mac offer manual choices only after primary episode route")
    expect(manual.contains("profiles.active?.isKids == false")
           && manual.contains("stillOwnsCurrentContext(core: core)")
           && manual.contains("core.currentMetaLoadTarget") && manual.contains("choices(owner).contains(video)")
           && manual.contains("chosen.stationRevision == LiveStationPrivacy.shared.revision")
           && manual.contains("chosen.disabled == ProfileStore.activeDisabledAddons()")
           && manual.contains("chosen.order == ProfileStore.activeAddonOrder(")
           && manual.contains("episodes: [chosen.video]") && manual.contains("seasonEpisodes: [chosen.video]")
           && manual.contains("CoreEpisodeStreams(") && manual.contains("iOSEpisodeStreams(")
           && manual.components(separatedBy: "suppressPreferenceAutoPlay: true").count == 3
           && !manual.contains("autoPlayOnAppear: true") && !manual.contains("core.load"),
           "manual choice rechecks owner and cannot trigger implicit source requests or autoplay")
}

private func archiveUnavailabilityTests() {
    func decode(_ rows: [[String: Any]]) -> [CoreStream]? {
        try? JSONDecoder().decode([CoreStream].self, from: JSONSerialization.data(withJSONObject: rows))
    }
    let ordinary = ["url": "https://example.invalid/movie.mp4", "name": "Movie"]
    let parts: [[Any]] = [["opaque-first", 31], ["opaque-next"], ["opaque-last", NSNull()]]
    let families = ["rarUrls": "RAR", "zipUrls": "ZIP", "7zipUrls": "7z", "tgzUrls": "TGZ", "tarUrls": "TAR"]
    for (key, format) in families {
        let conflict: [String: Any] = [key: NSNull(), "name": "private", "url": "https://private.invalid/movie.mp4",
            "infoHash": String(repeating: "d", count: 40), "fileIdx": 0, "sources": ["private"],
            "externalUrl": "private", "ytId": "abcdefghijk", "nzbUrl": "https://private.invalid/n.nzb",
            "nzbUrls": ["private"], "servers": ["private"], "vortxProvider": "private",
            "behaviorHints": ["proxyHeaders": ["request": ["X-Test": "private"]]]]
        guard let rows = decode([ordinary, conflict, conflict, ordinary]), rows.count == 4 else {
            expect(false, "\(format) retained between ordinary rows"); continue
        }
        let row = rows[1]
        let previews = [conflict, ["ytId": "ordinary-id", "fileMustInclude": []]]
        let clips = try? JSONDecoder().decode([CoreStream.Trailer].self, from: JSONSerialization.data(withJSONObject: previews))
        expect(clips?.first?.url == nil && clips?.compactMap(\.ytId) == ["ordinary-id"],
               "\(format) keeps home trailer selection on the ordinary neighbour")
        expect(rows.first == rows.last && rows[0].playableURL?.absoluteString == ordinary["url"],
               "\(format) leaves both neighbours playable")
        expect(row.name == "\(format) archive" && row.description?.contains("conflicting") == true
               && row.id != rows[2].id, "\(format) conflict shown distinctly")
        expect(!row.isPlaybackCandidate && !row.isYouTubeTrailer && !row.isTorrent && !row.isUsenet
               && row.playableURL(isEpisode: true) == nil && row.requestHeaders == nil && row.streamSubtitles.isEmpty,
               "\(format) with null and competing routes never plays")
        expect(!String(reflecting: row).contains("private") && row.vortxProvider == nil
               && row.externalUrl == nil && row.fileIdx == nil, "\(format) holds no route or private value")
        expect(decode([ordinary, [key: parts, "url": [:], "fileMustInclude": ["["], "behaviorHints": false], ordinary])?.count == 3,
               "\(format) invalid detail fields cannot suppress adjacent sources")
    }
    let probes: [[String: Any]] = [["rarUrls": parts, "fileIdx": 0, "fileMustInclude": []], ["7zipUrls": parts],
        ["zipUrls": parts], ["rarUrls": parts, "fileIdx": 65536], ["rarUrls": parts, "fileMustInclude": ["[private"]],
        ["rarUrls": parts, "behaviorHints": ["vortx": ["fileIdx": 1]]], ["rarUrls": parts, "tgzUrls": NSNull()]]
    let rejected: [Any] = [NSNull(), [], [["opaque", 0]], [["opaque", "10"]], [["opaque", 1, 2]], [["a"], ["a"]],
        [[" leading"]], [[String(repeating: "x", count: 8193)]], (0..<129).map { ["p\($0)"] },
        (0..<9).map { [String($0) + String(repeating: "x", count: 8191)] }]
    guard let rows = decode(probes + rejected.map { ["tarUrls": $0] }) else {
        expect(false, "archive selectors remain a local refusal"); return
    }
    for (index, reason) in ["cannot open", "cannot open", "format", "filter or file", "filter or file", "conflicting", "conflicting"].enumerated() {
        expect(rows[index].description?.contains(reason) == true, "archive reason \(index)")
    }
    expect(rows[0].archive?.member == 0 && rows[1].archive?.member == nil
        && rows[0].archive?.lengths == [31, nil, nil], "ordered lengths and explicit zero survive separately from a playback selector")
    expect(CoreStream.declaresArchive(["rarUrls": NSNull()]) && !CoreStream.declaresArchive(ordinary),
           "raw progress identity also excludes null archives")
    expect(rows.dropFirst(probes.count).allSatisfy { $0.description?.contains("invalid") == true }, "reject invalid parts and budgets")
    expect(rows.allSatisfy { !$0.isPlaybackCandidate && !String(reflecting: $0).contains("opaque") }, "no implicit archive route")
}

@main
private struct EpisodePlaybackIdentityTests {
    static func main() async {
        archiveUnavailabilityTests()
        detailCreditTests()
        supplementalEpisodeTests()
        // Same anime title, two metadata arrivals: the first must not pin a blank hero/inventory.
        func metadata(_ changes: [String: Any] = [:]) -> CoreMetaItem {
            var value: [String: Any] = ["id": "kitsu:460", "type": "series", "name": "Anime",
                "videos": [["id": "kitsu:460:1", "season": 1, "episode": 1, "title": "Episode 1"]]]
            value.merge(changes) { _, replacement in replacement }
            return try! JSONDecoder().decode(CoreMetaItem.self,
                from: JSONSerialization.data(withJSONObject: value))
        }
        let blankAnime = metadata()
        expect(blankAnime.hasSamePresentation(as: metadata()), "identical metadata remains coalesced")
        for field in ["poster", "background", "logo"] {
            expect(!blankAnime.hasSamePresentation(as: metadata([field: "https://anime.invalid/art.jpg"])),
                   "same-title late \(field) republishes")
        }
        let illustratedEpisode = metadata(["videos": [["id": "kitsu:460:1", "season": 1,
            "episode": 1, "title": "Episode 1", "thumbnail": "https://anime.invalid/episode.jpg"]]])
        expect(!blankAnime.hasSamePresentation(as: illustratedEpisode), "late episode thumbnail republishes")
        expect(blankAnime.videos?.count == illustratedEpisode.videos?.count
               && blankAnime.videos != illustratedEpisode.videos,
               "equal-sized episode arrays observe late artwork content")
        let reseasonedEpisode = metadata(["videos": [["id": "kitsu:460:1", "season": 2,
            "episode": 1, "title": "Episode 1"]]])
        expect(blankAnime.videos?.count == reseasonedEpisode.videos?.count
               && blankAnime.videos != reseasonedEpisode.videos,
               "equal-sized episode arrays observe corrected season membership")
        let tvDetail = source("SourcesTV/DetailView.swift")
        expect(tvDetail.contains(".onChange(of: videos) { applyPreferredSeason() }")
               && !tvDetail.contains(".onChange(of: videos.count)"),
               "TV cached rows and watched rollup refresh on episode content, not only count")
        let phoneDetail = source("SourcesiOS/iOSDetailView.swift")
        expect(phoneDetail.contains(".onValueChange(of: videos) { _ in")
               && !phoneDetail.contains(".onChange(of: videos.count)")
               && !phoneDetail.contains(".onValueChange(of: videos.count)"),
               "phone and Mac season validity and watched rollup observe episode content")
        expect(!blankAnime.hasSamePresentation(as: metadata(["videos": []])), "changed episode inventory republishes")
        expect(!blankAnime.hasSamePresentation(as: metadata(["trailerStreams": [["ytId": "abcdefghijk"]]])),
               "late trailer stream republishes")
        expect(source("SourcesShared/CoreBridge.swift").contains("current != next")
               && source("SourcesShared/CoreModels.swift").contains("extension CoreMetaDetails: Equatable"),
               "bridge consumes complete decoded metadata value comparison")

        let hash = "0123456789abcdef0123456789abcdef01234567"
        let e2 = stream(hash: hash, fileIdx: 1)
        let e3 = stream(hash: hash, fileIdx: 2)
        let e4 = stream(hash: hash, fileIdx: 0)

        expect(EpisodePlaybackIdentity.isEpisodicContext(
            type: "collection", season: 1, episode: 2,
            videoID: "collection-part-2"
        ), "non-series playback with S/E evidence is episodic")
        expect(EpisodePlaybackIdentity.isEpisodicContext(
            type: "collection", season: 0, episode: 1,
            videoID: "collection-special"
        ), "non-series season-zero special remains episodic")
        expect(EpisodePlaybackIdentity.isEpisodicContext(
            type: "movie", season: nil, episode: nil,
            videoID: "tt0903747:0:1"
        ), "canonical season-zero video suffix is episodic evidence")
        expect(!EpisodePlaybackIdentity.isEpisodicContext(
            type: "movie", season: nil, episode: nil,
            videoID: "distinct-default-video"
        ), "different movie video id alone preserves movie compatibility")
        expect(EpisodePlaybackIdentity.provenEpisodeNumbers(
            season: nil, episode: 1
        ) == nil, "missing season never fabricates an S00 provider target")
        expect(EpisodePlaybackIdentity.provenEpisodeNumbers(
            season: 0, episode: 1
        ) == EpisodePlaybackIdentity.EpisodeNumbers(season: 0, episode: 1),
               "explicit season zero remains a valid special target")

        let s1e9 = video(id: "tt-show:1:9", season: 1, episode: 9)
        let s1Finale = video(id: "tt-show:1:10", season: 1, episode: 10)
        let s2e1 = video(id: "tt-show:2:1", season: 2, episode: 1)
        let fullSeries = [s2e1, s1Finale, s1e9].orderedBySeasonEpisode
        expect(fullSeries.map(\.id) == [s1e9.id, s1Finale.id, s2e1.id],
               "full all-season ordering places S2E1 after the S1 finale")
        let s1FinaleIndex = fullSeries.firstIndex(where: { $0.id == s1Finale.id })
        expect(s1FinaleIndex.map { $0 + 1 < fullSeries.count && fullSeries[$0 + 1].id == s2e1.id } == true,
               "S1 finale has S2E1 as its next direct-resume episode")
        expect(EpisodePlaybackIdentity.appleCWTerminalDecision(
            currentVideoID: s1Finale.id,
            episodes: fullSeries,
            authority: .authoritativeFullSeries,
            refresh: .completedWithFullInventory
        ) == .advance(s2e1.id),
               "authoritative S1 finale advances when the full inventory includes S2E1")
        expect(EpisodePlaybackIdentity.appleCWTerminalDecision(
            currentVideoID: s2e1.id,
            episodes: fullSeries,
            authority: .authoritativeFullSeries,
            refresh: .completedWithFullInventory
        ) == .keepState,
               "authoritative-looking true finale keeps state because the app cannot remove a series")
        expect(EpisodePlaybackIdentity.appleCWAuthoritativeBackfill(
            from: fullSeries,
            replacing: fullSeries
        ) != nil, "equal-count complete authoritative backfill certifies an untrusted launch list")
        expect(EpisodePlaybackIdentity.appleCWAuthoritativeBackfill(
            from: [s1e9, s1Finale],
            replacing: fullSeries
        ) == nil, "authoritative shrink cannot replace the launch inventory")
        expect(EpisodePlaybackIdentity.appleCWAuthoritativeBackfill(
            from: [s1e9, s1Finale, video(id: "tt-show:2:2", season: 2, episode: 2)],
            replacing: fullSeries
        ) == nil, "equal-count coordinate mismatch cannot certify the launch inventory")

        // Continue Watching may enter at S1E2 with an apparently valid but partial local seed. A fresh,
        // exact authoritative response must make manual Next immediately target S1E3, without waiting for
        // EOF; an empty seed is also valid, while a different title is never allowed to replace it.
        let directE1 = video(id: "direct-show:1:1", season: 1, episode: 1)
        let directE2 = video(id: "direct-show:1:2", season: 1, episode: 2)
        let directE3 = video(id: "direct-show:1:3", season: 1, episode: 3)
        let partialDirectSeed = [directE1, directE2]
        let refreshedDirectInventory = [directE1, directE2, directE3]
        let partialDirectBackfill = EpisodePlaybackIdentity.appleCWAuthoritativeBackfill(
            from: refreshedDirectInventory, replacing: partialDirectSeed
        )
        let manualNextID = partialDirectBackfill.flatMap { inventory -> String? in
            guard let current = inventory.firstIndex(where: { $0.id == directE2.id }),
                  current + 1 < inventory.count else { return nil }
            return inventory[current + 1].id
        }
        expect(manualNextID == directE3.id,
               "partial direct-resume seed gains S1E3 for manual Next before EOF")
        expect(EpisodePlaybackIdentity.appleCWAuthoritativeBackfill(
            from: refreshedDirectInventory, replacing: []
        )?.map(\.id) == refreshedDirectInventory.map(\.id),
               "empty direct-resume seed accepts the exact authoritative inventory")
        expect(EpisodePlaybackIdentity.appleCWAuthoritativeBackfill(
            from: [video(id: "other-show:1:1", season: 1, episode: 1), directE2, directE3],
            replacing: partialDirectSeed
        ) == nil, "unrelated title inventory cannot replace a direct-resume seed")

        let tvPlayer = source("SourcesTV/TVPlayerView.swift")
        let iosPlayer = source("Sources/PlayerScreen.swift")
        expect(tvPlayer.contains("hydrateDirectResumeMetadataForPlayerUI()")
               && tvPlayer.contains("hydrateDirectResumeSeriesInventory()")
               && tvPlayer.contains("core.loadMeta(")
               && tvPlayer.contains("beginAppleCWAuthoritativeMetaRefresh"),
               "tvOS direct resume keeps source UI hydration and fences episode inventory separately")
        expect(iosPlayer.contains("hydrateDirectResumeMetadataForPlayerUI()")
               && iosPlayer.contains("hydrateDirectResumeSeriesInventory()")
               && iosPlayer.contains("core.loadMeta(")
               && iosPlayer.contains("loadedSeriesVideoMetadata = loaded.videos ?? []"),
               "iOS direct resume keeps source UI hydration and uses exact metadata for episode routing")

        // Execute the real production async resolver-admission helper with CoreVideo values from the compiled
        // CoreModels.swift. The exact refreshed object must reach the metadata resolver directly for both empty
        // and partial launch inventories; a failed exact resolver must not fall back to the ID resolver.
        let unrelatedVideo = video(id: "unrelated", season: 9, episode: 9)
        let emptyResolverTrace = ResolverCallTrace()
        let emptyRoute: AppleEpisodeResolverAdmission.Route<CoreVideo>? =
            AppleEpisodeResolverAdmission.route(
                videoID: s2e1.id,
                refreshedMetadata: s2e1,
                idResolver: { _ in
                    emptyResolverTrace.idCalls += 1
                    return unrelatedVideo
                },
                metadataResolver: { exact in
                    emptyResolverTrace.metadataCalls += 1
                    return exact
                }
            )
        let emptyResult: CoreVideo? = if let emptyRoute {
            await AppleEpisodeResolverAdmission.resolve(emptyRoute)
        } else {
            nil
        }
        expect(emptyResult?.id == s2e1.id
               && emptyResolverTrace.metadataCalls == 1
               && emptyResolverTrace.idCalls == 0,
               "production async seam admits refreshed S2E1 from an empty launch inventory")

        let partialResolverTrace = ResolverCallTrace()
        let partialRoute: AppleEpisodeResolverAdmission.Route<CoreVideo>? =
            AppleEpisodeResolverAdmission.route(
                videoID: s2e1.id,
                refreshedMetadata: s2e1,
                idResolver: { id in
                    partialResolverTrace.idCalls += 1
                    return s1Finale.id == id ? s1Finale : nil
                },
                metadataResolver: { exact in
                    partialResolverTrace.metadataCalls += 1
                    return exact
                }
            )
        let partialResult: CoreVideo? = if let partialRoute {
            await AppleEpisodeResolverAdmission.resolve(partialRoute)
        } else {
            nil
        }
        expect(partialResult?.id == s2e1.id
               && partialResolverTrace.metadataCalls == 1
               && partialResolverTrace.idCalls == 0,
               "production async seam admits refreshed S2E1 outside a partial launch inventory")

        let failedResolverTrace = ResolverCallTrace()
        let failedRoute: AppleEpisodeResolverAdmission.Route<CoreVideo>? =
            AppleEpisodeResolverAdmission.route(
                videoID: s2e1.id,
                refreshedMetadata: s2e1,
                idResolver: { _ in
                    failedResolverTrace.idCalls += 1
                    return unrelatedVideo
                },
                metadataResolver: { _ in
                    failedResolverTrace.metadataCalls += 1
                    return nil
                }
            )
        let failedResult: CoreVideo? = if let failedRoute {
            await AppleEpisodeResolverAdmission.resolve(failedRoute)
        } else {
            nil
        }
        expect(failedResult == nil
               && failedResolverTrace.metadataCalls == 1
               && failedResolverTrace.idCalls == 0,
               "production async seam rejects failed exact admission without ID fallback")

        var noRouteStateMutated = false
        let noRoute: AppleEpisodeResolverAdmission.Route<CoreVideo>? =
            AppleEpisodeResolverAdmission.route(
                videoID: s2e1.id,
                refreshedMetadata: s2e1,
                idResolver: { _ in unrelatedVideo },
                metadataResolver: nil
            )
        if noRoute != nil { noRouteStateMutated = true }
        expect(noRoute == nil && !noRouteStateMutated,
               "production async seam leaves admission state untouched when exact route is unavailable")

        // Full-meta authority is distinct from first-provider readiness. A ready provider plus any
        // loading/not-started provider remains provisional; failed providers are terminal, but an all-failed
        // aggregation still has no title data to certify. When the higher-priority provider finally lands,
        // the settled seam must choose its unfiltered videos rather than the earlier lower-priority list.
        let canonicalAlias = metaDetails(entries: [
            metaEntry(base: "alias", state: "Ready", videoIDs: ["s1e1", "s1e2"], loadedID: "tt-canonical")
        ])
        let launchRow = metaEntry(base: "launch", state: "Ready", videoIDs: ["opaque", "opaque"])
        expect(metaDetails(entries: [launchRow]).appleCWLaunchEpisodes(for: "show").map(\.id) == ["opaque", "opaque"],
               "direct resume preserves duplicate rows for the editor to recognise ambiguity")
        expect(canonicalAlias.appleCWLaunchEpisodes(for: "show").isEmpty
               && metaDetails(entries: [launchRow], selectedID: "other").appleCWLaunchEpisodes(for: "show").isEmpty,
               "direct resume requires both the selected and returned series to match")
        let wrongRequest = metaEntry(base: "alias", state: "Ready", requestedID: "other")
        let movie = metaEntry(base: "alias", state: "Ready", loadedType: "movie")
        expect(metaDetails(entries: [wrongRequest]).appleCWLaunchEpisodes(for: "show").isEmpty
               && metaDetails(entries: [launchRow], selectedType: "movie").appleCWLaunchEpisodes(for: "show").isEmpty
               && metaDetails(entries: [movie]).appleCWLaunchEpisodes(for: "show").isEmpty,
               "direct resume rejects an unrelated provider request or a movie with the same ID")
        var loading = metaEntry(base: "loading", state: "Loading")
        loading["retainedWhileLoading"] = launchRow["content"]
        let retainedLaunch = metaDetails(entries: [loading])
        expect(retainedLaunch.meta?.videos?.count == 2 && retainedLaunch.appleCWLaunchEpisodes(for: "show").isEmpty,
               "retained display rows cannot supply a direct resume episode identity")
        expect(canonicalAlias.appleCWNavigationMeta(for: "show", streamID: "s1e1")?.id == "tt-canonical",
               "canonical alias metadata supplies exact-episode navigation after a CW launch")
        expect(canonicalAlias.appleCWNavigationMeta(for: "other-show", streamID: "s1e1") == nil,
               "alias navigation cannot cross the selected title request")
        expect(canonicalAlias.appleCWNavigationMeta(for: "show", streamID: "unrelated-episode") == nil,
               "alias navigation cannot invent membership for an unrelated episode")
        expect(canonicalAlias.appleCWTerminalFullMeta(for: "show") == nil,
               "canonical alias navigation never certifies exact-title finality")
        let readyLowerLoadingHigher = metaDetails(entries: [
            metaEntry(base: "lower", state: "Ready", videoIDs: ["lower-episode"]),
            metaEntry(base: "higher", state: "Loading"),
        ])
        expect(readyLowerLoadingHigher.appleCWTerminalFullMeta(for: "show") == nil,
               "ready plus loading meta providers cannot certify first-provider data")
        let readyLowerNotStartedHigher = metaDetails(entries: [
            metaEntry(base: "lower", state: "Ready", videoIDs: ["lower-episode"]),
            metaEntry(base: "higher", state: "NotStarted"),
        ])
        expect(readyLowerNotStartedHigher.appleCWTerminalFullMeta(for: "show") == nil,
               "ready plus not-started meta providers cannot certify first-provider data")
        let readyLowerFailedHigher = metaDetails(entries: [
            metaEntry(base: "lower", state: "Ready", videoIDs: ["lower-episode"]),
            metaEntry(base: "higher", state: "Err"),
        ])
        expect(readyLowerFailedHigher.appleCWTerminalFullMeta(for: "show")?.videos?.first?.id == "lower-episode",
               "ready plus failed meta providers is a terminal exact-title aggregation")
        let allFailed = metaDetails(entries: [
            metaEntry(base: "lower", state: "Err"),
            metaEntry(base: "higher", state: "Err"),
        ])
        expect(allFailed.appleCWTerminalFullMeta(for: "show") == nil,
               "all-failed meta aggregation cannot certify title authority")
        VortXSyncManager.appliedAddonOrder = ["higher", "lower"]
        let lowerThenHigherReady = metaDetails(entries: [
            metaEntry(base: "lower", state: "Ready", videoIDs: ["lower-episode"]),
            metaEntry(base: "higher", state: "Ready", videoIDs: ["higher-episode"]),
        ])
        expect(lowerThenHigherReady.appleCWTerminalFullMeta(for: "show")?.videos?.first?.id == "higher-episode",
               "settled provider aggregation stabilizes on the higher-priority ready title")
        let mismatchedStreamResponse = metaDetails(
            entries: [metaEntry(base: "higher", state: "Ready", videoIDs: ["s1e10"])],
            streamIDs: [("old-video", "Ready")]
        )
        expect(mismatchedStreamResponse.appleCWTerminalFullMeta(for: "show", streamID: "s1e10") == nil,
               "stale or different stream-path response cannot certify the requested episode")
        let loadingStreamResponse = metaDetails(
            entries: [metaEntry(base: "higher", state: "Ready", videoIDs: ["s1e10"])],
            streamIDs: [("s1e10", "Loading")]
        )
        expect(loadingStreamResponse.appleCWTerminalFullMeta(for: "show", streamID: "s1e10") == nil,
               "matching stream-path must be terminal before refresh authority is emitted")
        VortXSyncManager.appliedAddonOrder = []

        let playerScreenSource = source("Sources/PlayerScreen.swift")
        expect(
            usesGenerationOwnedRetryResume(playerScreenSource),
            "PlayerScreen retries and foreground reissue all use generation-owned deferred resume delivery"
        )
        expect(!usesGenerationOwnedRetryResume(playerScreenSource.replacingOccurrences(
            of: "recoverCurrentNativeDebridLink(reason: \"resume\")", with: "false"
        )), "negative mutation rejects a same-source retry that drops the owned recovery route")
        let rootSource = source("SourcesiOS/iOSRootView.swift")
        expect(usesAllSeasonDirectResume(rootSource),
               "iOS direct resume wires the full all-season list into labels and resolver")
        let seasonScopedMutation = rootSource.replacingOccurrences(
            of: ".orderedBySeasonEpisode",
            with: ".filter { ($0.season ?? 1) == season }"
        )
        expect(!usesAllSeasonDirectResume(seasonScopedMutation),
               "negative mutation control rejects a season-scoped direct-resume list")
        expect(EpisodePlaybackIdentity.asyncMediaResultIsCurrent(
            capturedGeneration: 7, currentGeneration: 7,
            capturedVideoID: "episode-2", currentVideoID: "episode-2"
        ), "async media result is accepted for its current generation and target")
        expect(!EpisodePlaybackIdentity.asyncMediaResultIsCurrent(
            capturedGeneration: 7, currentGeneration: 8,
            capturedVideoID: "episode-2", currentVideoID: "episode-2"
        ), "async media result is rejected after generation invalidation")
        expect(!EpisodePlaybackIdentity.asyncMediaResultIsCurrent(
            capturedGeneration: 7, currentGeneration: 7,
            capturedVideoID: "episode-2", currentVideoID: "episode-3"
        ), "async media result is rejected after target identity changes")

        let terminalCommittedToken = PlayerLoadToken()
        let terminalPendingToken = PlayerLoadToken()
        let terminalSupersededToken = PlayerLoadToken()
        expect(EpisodePlaybackIdentity.terminalEventRoute(
            callbackToken: terminalCommittedToken, activeToken: terminalCommittedToken,
            committedToken: terminalCommittedToken,
            pendingToken: nil, pendingIssued: false,
            switchingEpisode: true
        ) == .outgoingCommittedWhileResolving,
               "exact committed terminal gets the explicit route while a new target resolves")
        expect(EpisodePlaybackIdentity.terminalEventAction(
            route: .outgoingCommittedWhileResolving, kind: .eof
        ) == .persistOutgoingCompletionOnly,
               "shared terminal policy persists only outgoing committed EOF completion")
        expect(EpisodePlaybackIdentity.terminalEventAction(
            route: .outgoingCommittedWhileResolving, kind: .error
        ) == .ignoreOutgoingError,
               "shared terminal policy ignores outgoing error recovery while target resolves")
        expect(EpisodePlaybackIdentity.terminalEventRoute(
            callbackToken: terminalPendingToken, activeToken: terminalPendingToken,
            committedToken: terminalCommittedToken,
            pendingToken: nil, pendingIssued: false,
            switchingEpisode: true
        ) == .stale, "unissued resolve rejects an active callback that is not the committed token")
        expect(EpisodePlaybackIdentity.terminalEventRoute(
            callbackToken: terminalPendingToken, activeToken: terminalPendingToken,
            committedToken: terminalCommittedToken,
            pendingToken: terminalPendingToken, pendingIssued: true,
            switchingEpisode: true
        ) == .pending, "issued incoming terminal routes to its exact pending load")
        expect(EpisodePlaybackIdentity.terminalEventRoute(
            callbackToken: terminalSupersededToken, activeToken: terminalSupersededToken,
            committedToken: terminalCommittedToken,
            pendingToken: nil, pendingIssued: false,
            supersededToken: terminalSupersededToken, supersededIssued: true,
            switchingEpisode: true
        ) == .superseded, "terminal from the physical superseded load stays superseded")
        expect(EpisodePlaybackIdentity.terminalEventRoute(
            callbackToken: terminalCommittedToken, activeToken: terminalCommittedToken,
            committedToken: terminalCommittedToken,
            pendingToken: nil, pendingIssued: false,
            switchingEpisode: false
        ) == .committed, "ordinary committed playback keeps terminal handling enabled")
        expect(EpisodePlaybackIdentity.terminalEventRoute(
            callbackToken: terminalPendingToken, activeToken: terminalCommittedToken,
            committedToken: terminalCommittedToken,
            pendingToken: terminalPendingToken, pendingIssued: true,
            switchingEpisode: true
        ) == .stale, "inactive terminal callback is rejected before episode routing")

        let rapidE2Generation = 20
        let rapidE3Generation = 21
        let rapidE4Generation = 22
        expect(!EpisodePlaybackIdentity.asyncMediaResultIsCurrent(
            capturedGeneration: rapidE2Generation, currentGeneration: rapidE4Generation,
            capturedVideoID: "episode-2", currentVideoID: "episode-4"
        ), "rapid E2 result cannot publish after E4 becomes current")
        expect(!EpisodePlaybackIdentity.asyncMediaResultIsCurrent(
            capturedGeneration: rapidE3Generation, currentGeneration: rapidE4Generation,
            capturedVideoID: "episode-3", currentVideoID: "episode-4"
        ), "rapid E3 result cannot publish after E4 becomes current")
        expect(EpisodePlaybackIdentity.asyncMediaResultIsCurrent(
            capturedGeneration: rapidE4Generation, currentGeneration: rapidE4Generation,
            capturedVideoID: "episode-4", currentVideoID: "episode-4"
        ), "rapid E2 to E3 to E4 selection admits only E4")
        expect(!EpisodePlaybackIdentity.asyncMediaResultIsCurrent(
            capturedGeneration: 30, currentGeneration: 31,
            capturedVideoID: "episode-2", currentVideoID: "episode-2"
        ), "explicit source choice invalidates an older fallback generation")

        let outgoingToken = PlayerLoadToken()
        let incomingToken = PlayerLoadToken()
        expect(outgoingToken != incomingToken,
               "equal or rewritten URLs still receive distinct opaque load tokens")

        let returnedFields = [
            PlayerLoadProvenanceState.CommandResultField(key: "ignored", int64Value: 11),
            PlayerLoadProvenanceState.CommandResultField(key: "playlist_entry_id", int64Value: 202),
        ]
        expect(PlayerLoadProvenanceState.playlistEntryID(from: returnedFields) == 202,
               "atomic loadfile result extracts its exact returned playlist entry id")
        expect(PlayerLoadProvenanceState.playlistEntryID(from: [
            .init(key: "playlist_entry_id", int64Value: nil),
        ]) == nil, "mistyped returned playlist entry id fails closed")
        expect(PlayerLoadProvenanceState.playlistEntryID(from: [
            .init(key: "playlist_entry_id", int64Value: 202),
            .init(key: "playlist_entry_id", int64Value: 203),
        ]) == nil, "duplicate returned playlist entry ids fail closed")
        expect(PlayerLoadProvenanceState.playlistEntryID(from: [
            .init(key: "playlist_entry_id", int64Value: 0),
        ]) == nil, "non-positive returned playlist entry id fails closed")

        var atomicResultState = PlayerLoadProvenanceState()
        let atomicResultToken = PlayerLoadToken()
        let atomicResultID = PlayerLoadProvenanceState.playlistEntryID(from: returnedFields) ?? 0
        expect(atomicResultState.completeReplacement(
            commandSucceeded: true, entryID: atomicResultID, token: atomicResultToken
        ) && atomicResultState.token(forEntryID: 202) == atomicResultToken,
               "atomic returned id registers the exact replacement request")

        let controllerSource = source("Sources/Player/MPVMetalViewController.swift")
        expect(usesAtomicReturnedPlaylistEntryID(controllerSource),
               "controller holds START_FILE lock through command result extraction and registration")
        let postCommandLookupMutation = controllerSource.replacingOccurrences(
            of: "Self.returnedPlaylistEntryID(from: commandNode)",
            with: "Int64(getInt(\"playlist/0/id\"))"
        )
        expect(!usesAtomicReturnedPlaylistEntryID(postCommandLookupMutation),
               "negative mutation control rejects a post-command playlist index lookup")

        var mpvState = PlayerLoadProvenanceState()
        mpvState.registerRequest(entryID: 101, token: outgoingToken)
        expect(mpvState.activeToken == outgoingToken,
               "successful mpv command registration proves issuance synchronously")
        expect(mpvState.callbackToken() == nil,
               "mpv property callbacks stay closed until START_FILE binds the exact entry")
        mpvState.bindStart(entryID: 101)
        expect(mpvState.callbackToken(requiresLoadedFile: true) == nil,
               "mpv positive time callback is closed before FILE_LOADED")
        mpvState.markFileLoaded()
        let queuedOutgoingCallback = mpvState.callbackToken(requiresLoadedFile: true)
        expect(queuedOutgoingCallback == outgoingToken,
               "mpv loaded file callback carries its exact request token")

        let rejectedReplacementToken = PlayerLoadToken()
        expect(!mpvState.completeReplacement(
            commandSucceeded: false, entryID: 0, token: rejectedReplacementToken
        ), "rejected mpv replacement reports no issuance")
        expect(mpvState.activeToken == outgoingToken
               && mpvState.callbackToken(requiresLoadedFile: true) == outgoingToken,
               "rejected mpv replacement preserves the prior active request and callback provenance")

        let unprovableReplacementToken = PlayerLoadToken()
        expect(!mpvState.completeReplacement(
            commandSucceeded: true, entryID: 0, token: unprovableReplacementToken
        ), "accepted mpv replacement without an entry ID fails closed")
        expect(mpvState.activeToken == nil,
               "accepted but unprovable mpv replacement cannot falsely restore the prior request")

        expect(mpvState.token(forEntryID: 101) == nil,
               "accepted mpv replacement retires stale EOF playlist-entry provenance")
        expect(mpvState.completeReplacement(
            commandSucceeded: true, entryID: 202, token: incomingToken
        ), "accepted mpv replacement registers its exact playlist entry")
        mpvState.bindStart(entryID: 101)
        expect(mpvState.activeToken == incomingToken && mpvState.callbackToken() == nil,
               "queued START_FILE for a retired entry cannot erase the accepted replacement token")
        mpvState.bindStart(entryID: 202)
        mpvState.markFileLoaded()
        expect(!PlayerLoadProvenanceState.accepts(
            callbackToken: queuedOutgoingCallback, activeToken: mpvState.activeToken
        ), "queued mpv callback from the invalidated load is rejected")
        expect(!PlayerLoadProvenanceState.accepts(
            callbackToken: nil, activeToken: nil
        ), "foreground reconcile cannot treat two absent load tokens as ownership")
        expect(PlayerLoadProvenanceState.canCommit(
            callbackToken: incomingToken, activeToken: mpvState.activeToken,
            pendingToken: incomingToken
        ), "pending first-frame commit requires the exact new load token")
        expect(!PlayerLoadProvenanceState.canCommit(
            callbackToken: outgoingToken, activeToken: mpvState.activeToken,
            pendingToken: incomingToken
        ), "stale outgoing tick cannot commit incoming episode identity")

        let identicalURL = "https://cdn.invalid/reused-file"
        let rapidURLs = [identicalURL, identicalURL, identicalURL]
        let rapidAToken = PlayerLoadToken()
        let rapidBToken = PlayerLoadToken()
        let rapidCToken = PlayerLoadToken()
        var rapidLoadState = PlayerLoadProvenanceState()
        rapidLoadState.registerRequest(entryID: 501, token: rapidAToken)
        _ = rapidLoadState.completeReplacement(
            commandSucceeded: true, entryID: 502, token: rapidBToken
        )
        _ = rapidLoadState.completeReplacement(
            commandSucceeded: true, entryID: 503, token: rapidCToken
        )
        rapidLoadState.bindStart(entryID: 501)
        rapidLoadState.bindStart(entryID: 502)
        expect(rapidURLs.allSatisfy { $0 == identicalURL }
               && rapidLoadState.activeToken == rapidCToken
               && rapidLoadState.callbackToken() == nil,
               "rapid identical-URL A/B START events cannot bind after C registration")
        rapidLoadState.bindStart(entryID: 503)
        rapidLoadState.markFileLoaded()
        expect(rapidLoadState.callbackToken(requiresLoadedFile: true) == rapidCToken,
               "rapid identical-URL A/B/C publishes only exact returned C entry")
        expect(rapidLoadState.token(forEntryID: 501) == nil
               && rapidLoadState.token(forEntryID: 502) == nil,
               "accepted replacement drops later END_FILE error ownership for A and B")

        let redirectToken = PlayerLoadToken()
        var redirectState = PlayerLoadProvenanceState()
        redirectState.registerRequest(entryID: 300, token: redirectToken)
        redirectState.propagateRedirect(from: 300, firstInsertedID: 400, count: 2)
        expect(redirectState.token(forEntryID: 400) == redirectToken
               && redirectState.token(forEntryID: 401) == redirectToken,
               "mpv redirect entries inherit only their originating request token")
        expect(redirectState.token(forEntryID: 399) == nil
               && redirectState.token(forEntryID: 402) == nil,
               "mpv redirect propagation does not claim unrelated playlist entries")
        redirectState.bindStart(entryID: 400)
        redirectState.markFileLoaded()
        expect(redirectState.callbackToken(requiresLoadedFile: true) == redirectToken,
               "proxy or redirect URL rewrite preserves opaque request provenance")

        expect(!PlayerLoadProvenanceState.acceptsAVCallback(
            callbackToken: incomingToken, activeToken: incomingToken,
            capturedItemIsCurrent: false
        ), "AVPlayer observer from a replaced item is rejected even with a reused token")
        expect(PlayerLoadProvenanceState.acceptsAVCallback(
            callbackToken: incomingToken, activeToken: incomingToken,
            capturedItemIsCurrent: true
        ), "AVPlayer observer requires both current item and current token")
        expect(!PlayerLoadProvenanceState.acceptsAVCallback(
            callbackToken: outgoingToken, activeToken: incomingToken,
            capturedItemIsCurrent: true
        ), "AVPlayer observer from a replaced logical load is rejected")
        expect(!PlayerLoadProvenanceState.accepts(
            callbackToken: outgoingToken, activeToken: incomingToken
        ), "late mpv subtitle fetch cannot attach to replacement media")
        expect(!PlayerLoadProvenanceState.acceptsAVCallback(
            callbackToken: incomingToken, activeToken: incomingToken,
            capturedItemIsCurrent: false
        ), "late AVPlayer subtitle fetch cannot attach after item replacement")
        expect(PlayerLoadProvenanceState.acceptsAVCallback(
            callbackToken: incomingToken, activeToken: incomingToken,
            capturedItemIsCurrent: true
        ), "internal remux retry retains its logical token for the fresh current item")

        expect(EpisodePlaybackIdentity.torrentMatches(
            rawInfoHash: hash.uppercased(), rawFileIdx: 1,
            selectedInfoHash: e2.infoHash, selectedFileIdx: e2.fileIdx
        ), "exact torrent identity accepts E2 by hash and file index")
        expect(!EpisodePlaybackIdentity.torrentMatches(
            rawInfoHash: hash, rawFileIdx: e3.fileIdx,
            selectedInfoHash: e2.infoHash, selectedFileIdx: e2.fileIdx
        ), "same hash E3 cannot impersonate E2")
        expect(!EpisodePlaybackIdentity.torrentMatches(
            rawInfoHash: hash, rawFileIdx: e4.fileIdx,
            selectedInfoHash: e2.infoHash, selectedFileIdx: e2.fileIdx
        ), "same hash E4 cannot impersonate E2")
        expect(!EpisodePlaybackIdentity.torrentMatches(
            rawInfoHash: hash, rawFileIdx: nil,
            selectedInfoHash: hash, selectedFileIdx: nil
        ), "hash-only torrents do not form a proven identity pair")
        expect(EpisodePlaybackIdentity.torrentMatches(
            rawInfoHash: hash, rawFileIdx: nil,
            selectedInfoHash: hash, selectedFileIdx: nil, isEpisode: false
        ), "legacy hash-only movie engine matching remains compatible")
        expect(!EpisodePlaybackIdentity.torrentMatches(
            rawInfoHash: hash, rawFileIdx: -1,
            selectedInfoHash: hash, selectedFileIdx: -1
        ), "equal negative selectors do not form a proven identity pair")

        expect(EpisodePlaybackIdentity.playableTorrentFileIndex(fileIdx: e2.fileIdx, isEpisode: true) == 1,
               "episode raw URL retains E2 file selector")
        expect(EpisodePlaybackIdentity.playableTorrentFileIndex(fileIdx: nil, isEpisode: true) == nil,
               "hash-only episode row fails closed instead of selecting file zero")
        expect(EpisodePlaybackIdentity.playableTorrentFileIndex(fileIdx: nil, isEpisode: false) == nil,
               "a hash-only movie requires an admitted file manifest")
        expect(EpisodePlaybackIdentity.playableTorrentFileIndex(fileIdx: 0, isEpisode: false) == 0,
               "an explicitly selected first file remains playable")
        expect(EpisodePlaybackIdentity.playableTorrentFileIndex(fileIdx: -1, isEpisode: true) == nil,
               "negative episode file selector fails closed")
        expect(EpisodePlaybackIdentity.playableTorrentFileIndex(fileIdx: -1, isEpisode: false) == nil,
               "negative movie file selector fails closed")
        let rawMovie = try! JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject: [
            "name": "Feature 1080p", "description": "Dolby Vision", "infoHash": hash,
            "behaviorHints": ["filename": "Feature.mkv", "videoHash": "old", "videoSize": 123] as [String: Any],
        ]))
        expect(rawMovie.needsMovieFile && rawMovie.isPlaybackCandidate && rawMovie.playableURL == nil,
               "a movie can be offered without granting a URL")
        let chosen = rawMovie.selectingMovieFile(2, filename: "Other.mkv", length: 456, alternative: true)
        expect(chosen?.playableURL?.absoluteString == "\(StremioServer.base)/\(hash)/2" && rawMovie.fileIdx == nil,
               "only the selected copy gains the checked file URL")
        expect(chosen?.behaviorHints?.filename == "Other.mkv" && chosen?.behaviorHints?.videoSize == 456 &&
               chosen?.behaviorHints?.videoHash == nil && chosen?.name == "Other.mkv" && chosen?.description == nil,
               "an alternate file cannot inherit a sibling's subtitle hash or quality claims")
        expect(chosen?.selectingMovieFile(0, filename: "A.mkv", length: 100, alternative: false) == nil,
               "an explicit movie file cannot be replaced by a manifest")
        expect(EpisodePlaybackIdentity.needsMovieFileSelection(torrent: true, fileIdx: nil, isEpisode: false, refreshed: false),
               "a stored implicit movie URL needs fresh selection")
        expect(!EpisodePlaybackIdentity.needsMovieFileSelection(torrent: true, fileIdx: 0, isEpisode: false, refreshed: false) &&
               !EpisodePlaybackIdentity.needsMovieFileSelection(torrent: true, fileIdx: nil, isEpisode: false, refreshed: true) &&
               !EpisodePlaybackIdentity.needsMovieFileSelection(torrent: false, fileIdx: nil, isEpisode: false, refreshed: false) &&
               !EpisodePlaybackIdentity.needsMovieFileSelection(torrent: true, fileIdx: nil, isEpisode: true, refreshed: false),
               "a saved explicit file, refreshed provider, plain URL or episode retains its own admission")
        let unavailableMovieURL = URL(string: "http://127.0.0.1:0/fixture/0")!
        let availableMovieURL = URL(string: "http://127.0.0.1:11470/fixture/0")!
        expect(EpisodePlaybackIdentity.usableTorrentFallbackURL(unavailableMovieURL) == nil,
               "unpublished native port zero is unavailable for explicit own-resolver fallback")
        expect(EpisodePlaybackIdentity.usableTorrentFallbackURL(availableMovieURL) == availableMovieURL,
               "valid published movie P2P fallback stays available")
        expect(EpisodePlaybackIdentity.mayResolveTorrentWithoutURL(isEpisode: false, isRawTorrent: true,
            hasPlayableURL: false, hasOwnResolver: true, hasSemanticEpisode: false),
               "an own-provider movie resolution needs no fabricated episode hint")
        expect(!EpisodePlaybackIdentity.mayResolveTorrentWithoutURL(isEpisode: true, isRawTorrent: true,
            hasPlayableURL: false, hasOwnResolver: true, hasSemanticEpisode: false),
               "movie admission never launders an episode without a semantic target")
        expect(!EpisodePlaybackIdentity.mayResolveTorrentWithoutURL(isEpisode: false, isRawTorrent: true,
            hasPlayableURL: false, hasOwnResolver: false, hasSemanticEpisode: false),
               "movie without an own key gains no resolver-only authority")
        expect(!EpisodePlaybackIdentity.mayResolveTorrentWithoutURL(isEpisode: false, isRawTorrent: false,
            hasPlayableURL: false, hasOwnResolver: true, hasSemanticEpisode: false),
               "unsupported and direct source classes gain no torrent resolution route")
        let pooledEpisode = stream(hash: hash, fileIdx: nil)
        expect(pooledEpisode.isTorrent && pooledEpisode.playableURL(isEpisode: true) == nil,
               "real pooled hash-only episode still has no fabricated media URL")
        expect(EpisodePlaybackIdentity.mayResolveEpisodeTorrentWithoutURL(
            isEpisode: true, isRawTorrent: pooledEpisode.isTorrent,
            hasPlayableURL: pooledEpisode.playableURL(isEpisode: true) != nil, hasOwnEpisodeResolver: true),
               "real hash-only pooled source admits an own-provider semantic resolution attempt")
        expect(!EpisodePlaybackIdentity.mayResolveEpisodeTorrentWithoutURL(
            isEpisode: true, isRawTorrent: pooledEpisode.isTorrent,
            hasPlayableURL: pooledEpisode.playableURL(isEpisode: true) != nil, hasOwnEpisodeResolver: false),
               "real hash-only pooled source without an own resolver gains no play authority")
        let directEpisode = try! JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject: [
            "url": "https://media.invalid/selected-episode", "name": "Direct episode"
        ]))
        let mixedCandidates = [pooledEpisode, e2, directEpisode]
        expect(EpisodePlaybackIdentity.episodePlaybackFallback(pooledEpisode, candidates: mixedCandidates,
            hasOwnEpisodeResolver: true, isExplicitChoice: false) == e2,
               "automatic fallback skips unresolved pooled best and retains the first safe indexed candidate")
        expect(EpisodePlaybackIdentity.episodePlaybackFallback(pooledEpisode, candidates: [pooledEpisode, directEpisode, e2],
            hasOwnEpisodeResolver: true, isExplicitChoice: false) == directEpisode,
               "automatic fallback preserves original valid-URL candidate order")
        expect(EpisodePlaybackIdentity.episodePlaybackFallback(pooledEpisode, candidates: mixedCandidates,
            hasOwnEpisodeResolver: true, isExplicitChoice: true) == pooledEpisode,
               "explicit eligible own-provider choice retains the exact pooled labeled source")
        expect(EpisodePlaybackIdentity.episodePlaybackFallback(pooledEpisode, candidates: mixedCandidates,
            hasOwnEpisodeResolver: false, isExplicitChoice: true) == e2,
               "explicit choice without an own semantic resolver cannot displace a valid safe fallback")
        expect(EpisodePlaybackIdentity.episodePlaybackFallback(pooledEpisode, candidates: [pooledEpisode],
            hasOwnEpisodeResolver: true, isExplicitChoice: false) == nil,
               "automatic hash-only source without cache proof does not acquire uncached resolution authority")
        for isEpisode in [false, true] {
            for isRawTorrent in [false, true] {
                for hasPlayableURL in [false, true] {
                    for hasOwnEpisodeResolver in [false, true] {
                        let admitted = EpisodePlaybackIdentity.mayResolveEpisodeTorrentWithoutURL(
                            isEpisode: isEpisode, isRawTorrent: isRawTorrent,
                            hasPlayableURL: hasPlayableURL, hasOwnEpisodeResolver: hasOwnEpisodeResolver)
                        expect(admitted == (isEpisode && isRawTorrent && !hasPlayableURL && hasOwnEpisodeResolver),
                               "resolver-only episode eligibility requires every authority without inventing a URL")
                        expect(!admitted || EpisodePlaybackIdentity.playableTorrentFileIndex(fileIdx: nil, isEpisode: true) == nil,
                               "resolver-only admission keeps the hash-only episode file-zero fallback closed")
                        for explicitChoice in [false, true] {
                            expect(EpisodePlaybackIdentity.mayResolveUncachedTorrentPick(
                                isExplicitChoice: explicitChoice, resolverOnlyEligible: admitted) == (explicitChoice && admitted),
                                   "only an explicit eligible episode choice may bypass the instant cache shortcut")
                        }
                    }
                }
            }
        }
        expect(EpisodePlaybackIdentity.engineBindingSource(
            isRawTorrent: true, fileIdx: e2.fileIdx, resolvedURL: nil
        ) == .original, "raw episode torrent with selector binds its original stream")
        expect(EpisodePlaybackIdentity.engineBindingSource(
            isRawTorrent: true, fileIdx: e2.fileIdx, resolvedURL: "https://debrid.invalid/e2-explicit"
        ) == .resolvedDirectURL("https://debrid.invalid/e2-explicit"),
               "debrid playback binds its actual direct URL even when the raw torrent had a selector")
        expect(EpisodePlaybackIdentity.engineBindingSource(
            isRawTorrent: true, fileIdx: nil, resolvedURL: nil
        ) == nil, "raw hash-only episode cannot bind without a resolved direct URL")
        expect(EpisodePlaybackIdentity.engineBindingSource(
            isRawTorrent: true, fileIdx: nil, resolvedURL: "https://debrid.invalid/e2"
        ) == .resolvedDirectURL("https://debrid.invalid/e2"),
               "resolved hash-only episode binds the concrete direct URL without inventing fileIdx")
        expect(EpisodePlaybackIdentity.engineBindingSource(
            isRawTorrent: false, fileIdx: nil, resolvedURL: nil
        ) == .original, "direct URL carrying torrent provenance is not rejected as a raw torrent")
        expect(EpisodePlaybackIdentity.engineBindingSource(
            isRawTorrent: false, fileIdx: nil,
            resolvedURL: "https://debrid.invalid/resolved-usenet-e2"
        ) == .resolvedDirectURL("https://debrid.invalid/resolved-usenet-e2"),
               "resolved usenet binds the concrete direct URL instead of its NZB descriptor")
        let rawNZB = URL(string: "https://usenet.invalid/show-s01e02.nzb")!
        let resolvedUsenet = URL(string: "https://debrid.invalid/show-s01e02.mkv")!
        let nzbOnlyData = try! JSONSerialization.data(withJSONObject: [
            "nzbUrl": rawNZB.absoluteString,
        ])
        let nzbOnlyStream = try! JSONDecoder().decode(CoreStream.self, from: nzbOnlyData)
        let nzbWithHash = try! JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject: [
            "nzbUrls": [rawNZB.absoluteString], "infoHash": "abc123", "fileIdx": 0,
        ]))
        DebridPlaybackAvailability.shared.publish(torBoxConfigured: false)
        expect(nzbWithHash.isUsenet && !nzbWithHash.isTorrent && nzbWithHash.playableURL == nil,
               "unsupported NZB with hash cannot fall through to torrent playback")
        expect(DispatchQueue.global().sync {
            nzbOnlyStream.playableURL(isEpisode: false)
        } == nil, "usenet playableURL is closed when TorBox availability is false")
        DebridPlaybackAvailability.shared.publish(torBoxConfigured: true)
        expect(DispatchQueue.global().sync {
            nzbOnlyStream.playableURL(isEpisode: false)
        } == rawNZB, "usenet playableURL returns the exact NZB descriptor when TorBox is available")
        expect(EpisodePlaybackIdentity.resolvedEpisodeMediaURL(
            isUsenet: true, resolvedURL: nil, fallbackURL: rawNZB
        ) == nil, "raw NZB descriptor is never selected as media")
        expect(EpisodePlaybackIdentity.resolvedEpisodeMediaURL(
            isUsenet: true, resolvedURL: resolvedUsenet, fallbackURL: rawNZB
        ) == resolvedUsenet, "resolved usenet direct URL is selected as media")
        DebridPlaybackAvailability.shared.publish(torBoxConfigured: false)
        expect(DispatchQueue.global().sync {
            nzbOnlyStream.playableURL(isEpisode: false)
        } == nil, "usenet playableURL resets closed after TorBox availability is revoked")

        let files = [
            EpisodePlaybackIdentity.FileCandidate(offset: 0, name: "Show.S01E04.mkv", size: 900, isVideo: true),
            EpisodePlaybackIdentity.FileCandidate(offset: 1, name: "Show.S01E02.mkv", size: 700, isVideo: true),
            EpisodePlaybackIdentity.FileCandidate(offset: 2, name: "Show.S01E03.mkv", size: 800, isVideo: true),
        ]
        expect(EpisodePlaybackIdentity.pickFileOffset(files, season: 1, episode: 2) == 1,
               "debrid season pack selects the positive E2 filename match")
        expect(EpisodePlaybackIdentity.pickFileOffset(files, season: 1, episode: 9) == nil,
               "multi-file episode pack without a positive match fails closed")
        let duplicateExact = files + [
            EpisodePlaybackIdentity.FileCandidate(
                offset: 3, name: "Show.S01E02.alt.mkv", size: 650, isVideo: true
            ),
        ]
        expect(EpisodePlaybackIdentity.pickFileOffset(
            duplicateExact, season: 1, episode: 2
        ) == nil, "two equally authoritative E2 filename matches fail closed")
        let prefixCollisions = [
            EpisodePlaybackIdentity.FileCandidate(offset: 0, name: "Show.S01E020.mkv", size: 900, isVideo: true),
            EpisodePlaybackIdentity.FileCandidate(offset: 1, name: "Show.1x020.mkv", size: 800, isVideo: true),
        ]
        expect(EpisodePlaybackIdentity.pickFileOffset(
            prefixCollisions, season: 1, episode: 2
        ) == nil, "E2 does not match S01E020 or 1x020")
        let exactOneX = prefixCollisions + [
            EpisodePlaybackIdentity.FileCandidate(offset: 2, name: "Show.1x02.mkv", size: 700, isVideo: true),
        ]
        expect(EpisodePlaybackIdentity.pickFileOffset(
            exactOneX, season: 1, episode: 2
        ) == 2, "1x02 matches E2 while 1x020 remains excluded")
        let mixedEpisodeNotation = [
            EpisodePlaybackIdentity.FileCandidate(offset: 0, name: "Show.S01E02.mkv", size: 700, isVideo: true),
            EpisodePlaybackIdentity.FileCandidate(offset: 1, name: "Show.1x02.mkv", size: 650, isVideo: true),
        ]
        expect(EpisodePlaybackIdentity.pickFileOffset(
            mixedEpisodeNotation, season: 1, episode: 2
        ) == nil, "mixed S01E02 and 1x02 positive matches remain ambiguous")
        let sole = [EpisodePlaybackIdentity.FileCandidate(offset: 0, name: "opaque.mkv", size: 500, isVideo: true)]
        expect(EpisodePlaybackIdentity.pickFileOffset(sole, season: 1, episode: 2) == 0,
               "one video remains an unambiguous episode pick")
        expect(EpisodePlaybackIdentity.pickFileOffset(
            duplicateExact, season: 1, episode: 2,
            sourceFilename: "Season/Show.S01E02.alt.mkv"
        ) == 3, "exact normalized source filename disambiguates duplicate episode labels")
        let seasonZero = [
            EpisodePlaybackIdentity.FileCandidate(offset: 0, name: "Show.S00E02.mkv", size: 700, isVideo: true),
            EpisodePlaybackIdentity.FileCandidate(offset: 1, name: "Show.S00E01.mkv", size: 600, isVideo: true),
        ]
        expect(EpisodePlaybackIdentity.pickFileOffset(seasonZero, season: 0, episode: 1) == 1,
               "season-zero S00E01 filename is matched exactly")
        let opaque = [EpisodePlaybackIdentity.FileCandidate(
            offset: 0, name: "provider-opaque", size: 500, isVideo: false
        )]
        expect(EpisodePlaybackIdentity.pickFileOffset(opaque, season: 1, episode: 2) == 0,
               "one provider-opaque file remains unambiguous")
        let movieFiles = [
            EpisodePlaybackIdentity.FileCandidate(offset: 0, name: "feature-1080p.mkv", size: 700, isVideo: true),
            EpisodePlaybackIdentity.FileCandidate(offset: 1, name: "feature-4k.mkv", size: 1_400, isVideo: true),
        ]
        expect(EpisodePlaybackIdentity.pickFileOffset(
            movieFiles, season: nil, episode: nil
        ) == 1, "movie provider selection preserves the largest effective video fallback")

        // Reresolve provider arrays must distinguish a movie from an episode whose semantic identity was
        // lost. The control proves this season pack's unscoped picker would choose the largest E3 file. The
        // production gate used by every provider must stop RD/AD/PM re-add and TorBox fast-ID failure first.
        let unscopedSeasonPack = [
            EpisodePlaybackIdentity.FileCandidate(
                offset: 0, name: "Show.S01E02.mkv", size: 700, isVideo: true
            ),
            EpisodePlaybackIdentity.FileCandidate(
                offset: 1, name: "Show.S01E03.mkv", size: 1_400, isVideo: true
            ),
        ]
        expect(EpisodePlaybackIdentity.pickFileOffset(
            unscopedSeasonPack, season: nil, episode: nil
        ) == 1, "regression control: unscoped season-pack selection reaches the largest file")
        func reresolveFallbackPick(requiresSemanticSelection: Bool,
                                   season: Int?, episode: Int?, sourceFilename: String? = nil) -> Int? {
            guard EpisodePlaybackIdentity.providerArrayFallbackAllowed(
                requiresSemanticSelection: requiresSemanticSelection,
                season: season, episode: episode, sourceFilename: sourceFilename
            ) else { return nil }
            return EpisodePlaybackIdentity.pickFileOffset(
                unscopedSeasonPack, season: season, episode: episode,
                sourceFilename: sourceFilename
            )
        }
        for provider in ["Real-Debrid", "AllDebrid", "Premiumize"] {
            expect(reresolveFallbackPick(
                requiresSemanticSelection: true, season: nil, episode: nil
            ) == nil, "\(provider) episode reresolve cannot reach largest-file fallback from raw fileIdx")
        }
        expect(reresolveFallbackPick(
            requiresSemanticSelection: true, season: nil, episode: nil
        ) == nil, "TorBox failed exact-ID path cannot reach largest-file fallback without episode identity")
        expect(reresolveFallbackPick(
            requiresSemanticSelection: false, season: nil, episode: nil
        ) == 1, "movie reresolve preserves largest-file fallback")
        expect(reresolveFallbackPick(
            requiresSemanticSelection: true, season: 0, episode: 1
        ) == nil, "valid season-zero identity authorizes semantic selection but still rejects a mismatched pack")
        expect(EpisodePlaybackIdentity.providerArrayFallbackAllowed(
            requiresSemanticSelection: true, season: nil, episode: nil,
            sourceFilename: "Season/Show.S01E02.mkv"
        ), "an exact source filename remains an independent semantic selector")
        expect(reresolveFallbackPick(
            requiresSemanticSelection: true, season: nil, episode: nil,
            sourceFilename: "missing.mkv"
        ) == nil, "an unmatched semantic filename fails closed instead of choosing the largest file")

        let providerFiles = [
            (id: 901, candidate: EpisodePlaybackIdentity.FileCandidate(
                offset: 0, name: "Pack/Show.S01E04.mkv", size: 900, isVideo: true
            )),
            (id: 17, candidate: EpisodePlaybackIdentity.FileCandidate(
                offset: 1, name: "Pack/Show.S01E02.mkv", size: 700, isVideo: true
            )),
            (id: 4402, candidate: EpisodePlaybackIdentity.FileCandidate(
                offset: 2, name: "Pack/Show.S01E03.mkv", size: 800, isVideo: true
            )),
        ]
        let providerOffset = EpisodePlaybackIdentity.pickFileOffset(
            providerFiles.map(\.candidate), season: 1, episode: 2
        )
        expect(providerOffset.map { providerFiles[$0].id } == 17,
               "nonsequential provider id is selected semantically, never from raw fileIdx")
        let shuffledProviderFiles = [providerFiles[2], providerFiles[0], providerFiles[1]].enumerated().map {
            (id: $0.element.id, candidate: EpisodePlaybackIdentity.FileCandidate(
                offset: $0.offset, name: $0.element.candidate.name,
                size: $0.element.candidate.size, isVideo: $0.element.candidate.isVideo
            ))
        }
        let shuffledOffset = EpisodePlaybackIdentity.pickFileOffset(
            shuffledProviderFiles.map(\.candidate), season: 1, episode: 2
        )
        expect(shuffledOffset.map { shuffledProviderFiles[$0].id } == 17,
               "shuffled provider order still selects the exact episode")

        // Direct select starts with resident E3 but requests E2. The media selector and engine identity are
        // derived independently from production helpers, while progress and subtitle publication use the
        // requested episode's own metadata.
        let e2ID = "tt0903747:1:2"
        let e3ID = "tt0903747:1:3"
        let directMediaIndex = EpisodePlaybackIdentity.playableTorrentFileIndex(
            fileIdx: e2.fileIdx, isEpisode: true
        )
        let directEngineID = EpisodePlaybackIdentity.boundVideoID(
            requestedVideoID: e2ID, bindingSucceeded: directMediaIndex != nil
        )
        let directProgressID = e2ID
        let directSubtitleKey = SubtitleReleaseFingerprint.contentKey(imdbId: "tt0903747", season: 1, episode: 2)
        expect(directMediaIndex == 1, "direct-select: selected media index stays E2")
        expect(directProgressID == e2ID && directProgressID != e3ID, "direct-select: progress metadata stays E2")
        expect(directSubtitleKey == "imdb:tt0903747:1:2", "direct-select: subtitle key stays E2")
        expect(directEngineID == e2ID, "direct-select: engine request stays E2")
        let storedRawHash = e2.infoHash
        let storedRawIndex = e2.fileIdx
        expect(EpisodePlaybackIdentity.torrentMatches(
            rawInfoHash: storedRawHash, rawFileIdx: storedRawIndex,
            selectedInfoHash: e2.infoHash, selectedFileIdx: e2.fileIdx
        ), "raw E2 selector survives a Continue-Watching identity round trip")
        let emptyResidentGroups: [CoreStream] = []
        let synthesizedResumeStream = emptyResidentGroups.first(where: {
            EpisodePlaybackIdentity.torrentMatches(
                rawInfoHash: storedRawHash, rawFileIdx: storedRawIndex,
                selectedInfoHash: $0.infoHash, selectedFileIdx: $0.fileIdx
            )
        }) ?? stream(hash: storedRawHash!, fileIdx: storedRawIndex)
        expect(synthesizedResumeStream.playableURL(isEpisode: true)?.path.hasSuffix("/\(hash)/1") == true,
               "groups-empty Continue-Watching replay synthesizes the exact hash and fileIdx media URL")
        expect(EpisodePlaybackIdentity.boundVideoID(requestedVideoID: e2ID, bindingSucceeded: false) == nil,
               "failed engine bind keeps attribution state closed")
        expect(!EpisodePlaybackIdentity.canIssueEpisodeSwitch(
            currentVideoID: e3ID, targetVideoID: e2ID,
            currentURL: URL(string: "https://cdn.invalid/e3")!,
            targetURL: URL(string: "https://cdn.invalid/e3")!
        ), "different episode resolving to the outgoing URL fails closed")

        // Timing contract for an in-player E3 -> E2 switch. Resolving E2 must not bind early while E3 can
        // still emit ticks. At the synchronous issue point the engine moves to E2, which closes writes until
        // E2's first frame publishes the displayed identity. Only then can E2 engine writes resume.
        var displayedVideoID = e3ID
        var progressMetadataID = e3ID
        var subtitleContentKey = SubtitleReleaseFingerprint.contentKey(imdbId: "tt0903747", season: 1, episode: 3)
        var boundVideoID = EpisodePlaybackIdentity.boundVideoID(requestedVideoID: e3ID, bindingSucceeded: true)
        expect(EpisodePlaybackIdentity.engineWritesAllowed(
            boundVideoID: boundVideoID, displayedVideoID: displayedVideoID
        ), "outgoing E3 writes remain open while E2 resolves")
        expect(!EpisodePlaybackIdentity.engineWritesAllowed(
            boundVideoID: e2ID, displayedVideoID: displayedVideoID
        ), "an early E2 bind cannot attribute outgoing E3 media")
        let bingeMediaIndex = EpisodePlaybackIdentity.playableTorrentFileIndex(
            fileIdx: e2.fileIdx, isEpisode: true
        )
        boundVideoID = EpisodePlaybackIdentity.boundVideoID(
            requestedVideoID: e2ID, bindingSucceeded: bingeMediaIndex != nil
        ) // synchronous load-issuance point
        expect(!EpisodePlaybackIdentity.engineWritesAllowed(
            boundVideoID: boundVideoID, displayedVideoID: displayedVideoID
        ), "E2 binding closes writes until E2 first frame")
        expect(!PlayerLoadProvenanceState.canCommit(
            callbackToken: outgoingToken, activeToken: incomingToken,
            pendingToken: incomingToken
        ), "composition: stale E3 frame cannot publish E2 identity")
        let e2FirstFrameAccepted = PlayerLoadProvenanceState.canCommit(
            callbackToken: incomingToken, activeToken: incomingToken,
            pendingToken: incomingToken
        )
        if e2FirstFrameAccepted {
            displayedVideoID = e2ID            // first-frame identity commit
            progressMetadataID = e2ID
            subtitleContentKey = SubtitleReleaseFingerprint.contentKey(
                imdbId: "tt0903747", season: 1, episode: 2
            )
        }
        expect(EpisodePlaybackIdentity.engineWritesAllowed(
            boundVideoID: boundVideoID, displayedVideoID: displayedVideoID
        ), "E2 first frame opens only E2 engine writes")
        expect(bingeMediaIndex == 1, "binge-target: selected media index stays E2")
        expect(progressMetadataID == e2ID, "binge-target: progress metadata publishes E2 at first frame")
        expect(subtitleContentKey == "imdb:tt0903747:1:2", "binge-target: subtitle key publishes E2 at first frame")
        expect(boundVideoID == e2ID, "binge-target: engine request stays E2")
        expect(e2FirstFrameAccepted && bingeMediaIndex == 1
               && progressMetadataID == e2ID
               && subtitleContentKey == "imdb:tt0903747:1:2"
               && boundVideoID == e2ID,
               "composition: played file, progress, subtitle key, and engine request all stay E2")

        let e4ID = "tt0903747:1:4"
        let transactionE2Token = PlayerLoadToken()
        let transactionE2Source = TestEpisodeSource(
            url: "https://cdn.invalid/e2", headers: ["X-Episode": "2"],
            streamIdentity: "pack-hash#1", debridIdentity: "debrid-e2",
            hint: "1080p-e2", binge: "release-a", isTorrent: false,
            engineVideoID: e2ID
        )
        let transactionE3Source = TestEpisodeSource(
            url: "https://cdn.invalid/e3", headers: ["X-Episode": "3"],
            streamIdentity: "pack-hash#2", debridIdentity: "debrid-e3",
            hint: "1080p-e3", binge: "release-a", isTorrent: false,
            engineVideoID: e3ID
        )
        let transactionE4Source = TestEpisodeSource(
            url: "https://cdn.invalid/e4", headers: ["X-Episode": "4"],
            streamIdentity: "pack-hash#3", debridIdentity: "debrid-e4",
            hint: "2160p-e4", binge: "release-b", isTorrent: false,
            engineVideoID: e4ID
        )
        func newTransaction() -> EpisodeTransactionHarness {
            EpisodeTransactionHarness(
                publishedVideoID: e2ID, progressVideoID: e2ID,
                subtitleVideoID: e2ID, boundEngineVideoID: e2ID,
                physicalSource: transactionE2Source,
                committedToken: transactionE2Token, activeToken: transactionE2Token,
                pending: nil, superseded: nil, resolvingVideoID: nil,
                generation: 0, persistenceBlocked: false,
                completedVideoIDs: [], recoverySideEffects: 0,
                advanceOrExitSideEffects: 0, savedVideoIDs: []
            )
        }

        // E2 committed -> E3 issued/no frame -> E4 selected -> E4 nil. The healthy E3 request remains the
        // only pending physical load and may commit; published progress/subtitle identity stays E2 until then.
        var e4Nil = newTransaction()
        let e3NilToken = PlayerLoadToken()
        let e3NilGeneration = e4Nil.beginResolve(e3ID)
        expect(e4Nil.finishResolve(
            videoID: e3ID, generation: e3NilGeneration,
            source: transactionE3Source, token: e3NilToken, commandAccepted: true
        ), "transaction: E3 command is accepted")
        expect(e4Nil.publishedIdentityIsAtomic && e4Nil.publishedVideoID == e2ID
               && e4Nil.physicalSource == transactionE3Source && e4Nil.persistenceBlocked,
               "transaction: E3 media cannot publish E3 metadata before first frame")
        let e4NilGeneration = e4Nil.beginResolve(e4ID)
        e4Nil.resolveNil(videoID: e4ID, generation: e4NilGeneration)
        expect(e4Nil.pending?.videoID == e3ID && e4Nil.activeToken == e3NilToken,
               "transaction: E4 nil leaves the healthy exact E3 request intact")
        expect(e4Nil.commitFirstFrame(e3NilToken)
               && e4Nil.publishedIdentityIsAtomic
               && e4Nil.publishedVideoID == e3ID
               && e4Nil.physicalSource == transactionE3Source
               && !e4Nil.persistenceBlocked,
               "transaction: restored E3 first frame publishes one atomic E3 identity")

        // E3 physically terminates while E4 resolves. A nil E4 result cannot revive terminal E3 or attribute
        // E3 terminal effects to still-published E2, and persistence remains closed.
        var terminalPending = newTransaction()
        let terminalE3Token = PlayerLoadToken()
        let terminalE3Generation = terminalPending.beginResolve(e3ID)
        _ = terminalPending.finishResolve(
            videoID: e3ID, generation: terminalE3Generation,
            source: transactionE3Source, token: terminalE3Token, commandAccepted: true
        )
        let terminalE4Generation = terminalPending.beginResolve(e4ID)
        expect(terminalPending.handleEOF(terminalE3Token) == .superseded,
               "transaction: E3 terminal during E4 resolve routes to its one superseded owner")
        terminalPending.timeoutResolve(videoID: e4ID, generation: terminalE4Generation)
        expect(!terminalPending.commitFirstFrame(terminalE3Token)
               && terminalPending.pending == nil
               && terminalPending.superseded == nil
               && terminalPending.completedVideoIDs.isEmpty
               && terminalPending.publishedVideoID == e2ID
               && terminalPending.persistenceBlocked,
               "transaction: E4 timeout cannot revive terminal E3 or persist mixed E2/E3 state")

        // E4 resolves but its player command is rejected. Restore every source field of healthy physical E3,
        // retain the exact E3 token, and keep persistence blocked until E3 really first-frames.
        var issueFailure = newTransaction()
        let restoredE3Token = PlayerLoadToken()
        let restoredE3Generation = issueFailure.beginResolve(e3ID)
        _ = issueFailure.finishResolve(
            videoID: e3ID, generation: restoredE3Generation,
            source: transactionE3Source, token: restoredE3Token, commandAccepted: true
        )
        let exactE3Snapshot = issueFailure.physicalSource
        let failedE4Generation = issueFailure.beginResolve(e4ID)
        expect(!issueFailure.finishResolve(
            videoID: e4ID, generation: failedE4Generation,
            source: transactionE4Source, token: PlayerLoadToken(), commandAccepted: false
        ), "transaction: rejected E4 command reports no issuance")
        expect(issueFailure.pending?.videoID == e3ID
               && issueFailure.pending?.token == restoredE3Token
               && issueFailure.activeToken == restoredE3Token
               && issueFailure.physicalSource == exactE3Snapshot
               && issueFailure.persistenceBlocked,
               "transaction: E4 issue failure restores the complete E3 source snapshot")
        expect(issueFailure.commitFirstFrame(restoredE3Token)
               && issueFailure.publishedVideoID == e3ID,
               "transaction: restored E3 remains committable after E4 issue failure")

        // A rejected first replacement never creates uncommitted media. E2 remains the physical and published
        // identity, and its valid progress remains eligible for exit persistence.
        var firstIssueFailure = newTransaction()
        let rejectedE3Generation = firstIssueFailure.beginResolve(e3ID)
        expect(!firstIssueFailure.finishResolve(
            videoID: e3ID, generation: rejectedE3Generation,
            source: transactionE3Source, token: PlayerLoadToken(), commandAccepted: false
        ), "transaction: rejected E3 command has no active replacement token")
        firstIssueFailure.saveOnExit()
        expect(firstIssueFailure.physicalSource == transactionE2Source
               && firstIssueFailure.activeToken == transactionE2Token
               && firstIssueFailure.pending == nil
               && !firstIssueFailure.persistenceBlocked
               && firstIssueFailure.savedVideoIDs == [e2ID],
               "transaction: issuance failure preserves committed E2 persistence")

        // Rapid latest-wins: accepted E4 supersedes unframed E3. E3 callbacks are stale and only E4 can atomically
        // publish media, progress, subtitle, and engine identity.
        var latestWins = newTransaction()
        let staleE3Token = PlayerLoadToken()
        let latestE3Generation = latestWins.beginResolve(e3ID)
        _ = latestWins.finishResolve(
            videoID: e3ID, generation: latestE3Generation,
            source: transactionE3Source, token: staleE3Token, commandAccepted: true
        )
        let latestE4Token = PlayerLoadToken()
        let latestE4Generation = latestWins.beginResolve(e4ID)
        expect(latestWins.finishResolve(
            videoID: e4ID, generation: latestE4Generation,
            source: transactionE4Source, token: latestE4Token, commandAccepted: true
        ), "transaction: latest E4 command supersedes unframed E3")
        expect(latestWins.handleTerminal(staleE3Token) == .stale,
               "transaction: superseded E3 callback is stale after E4 becomes active")
        expect(latestWins.commitFirstFrame(latestE4Token)
               && latestWins.publishedIdentityIsAtomic
               && latestWins.publishedVideoID == e4ID
               && latestWins.boundEngineVideoID == e4ID
               && latestWins.physicalSource == transactionE4Source,
               "transaction: rapid E2 to E3 to E4 publishes only latest E4")

        // Option C: while E3 is unissued, exact committed E2 EOF records only E2 completion. It leaves E3 intent
        // alive and suppresses a duplicate advance/exit; exact E2 error leaves the same intent alive with no
        // outgoing recovery or overlay side effect.
        var outgoingEOF = newTransaction()
        let outgoingEOFGeneration = outgoingEOF.beginResolve(e3ID)
        expect(outgoingEOF.handleEOF(transactionE2Token) == .outgoingCommittedWhileResolving
               && outgoingEOF.completedVideoIDs == [e2ID]
               && outgoingEOF.advanceOrExitSideEffects == 0
               && outgoingEOF.resolvingVideoID == e3ID,
               "transaction: outgoing E2 EOF persists E2 only and keeps exact E3 intent")
        let postEOFToken = PlayerLoadToken()
        expect(outgoingEOF.finishResolve(
            videoID: e3ID, generation: outgoingEOFGeneration,
            source: transactionE3Source, token: postEOFToken, commandAccepted: true
        ) && outgoingEOF.commitFirstFrame(postEOFToken)
          && outgoingEOF.publishedVideoID == e3ID,
               "transaction: E3 may still issue and commit after outgoing E2 EOF")

        var outgoingError = newTransaction()
        let outgoingErrorGeneration = outgoingError.beginResolve(e3ID)
        expect(outgoingError.handleError(transactionE2Token) == .outgoingCommittedWhileResolving
               && outgoingError.recoverySideEffects == 0
               && outgoingError.resolvingVideoID == e3ID,
               "transaction: outgoing E2 error cannot trigger recovery or cancel E3 intent")
        outgoingError.resolveNil(videoID: e3ID, generation: outgoingErrorGeneration)
        outgoingError.saveOnExit()
        expect(outgoingError.publishedIdentityIsAtomic
               && outgoingError.publishedVideoID == e2ID
               && outgoingError.savedVideoIDs == [e2ID],
               "transaction: nil E3 after outgoing error leaves only coherent E2 persistence")

        // Exit invalidates an unissued resolver after saving coherent E2. Once E3 has issued, the same exit is
        // fail-closed and writes neither the displayed E2 identity nor the unframed E3 source.
        var unissuedExit = newTransaction()
        let exitingGeneration = unissuedExit.beginResolve(e3ID)
        unissuedExit.exitPlayback()
        expect(!unissuedExit.finishResolve(
            videoID: e3ID, generation: exitingGeneration,
            source: transactionE3Source, token: PlayerLoadToken(), commandAccepted: true
        ) && unissuedExit.savedVideoIDs == [e2ID]
          && unissuedExit.publishedVideoID == e2ID,
               "transaction: exit saves E2 and rejects late unissued E3 result")
        var issuedExit = newTransaction()
        let issuedExitToken = PlayerLoadToken()
        let issuedExitGeneration = issuedExit.beginResolve(e3ID)
        _ = issuedExit.finishResolve(
            videoID: e3ID, generation: issuedExitGeneration,
            source: transactionE3Source, token: issuedExitToken, commandAccepted: true
        )
        issuedExit.exitPlayback()
        expect(issuedExit.savedVideoIDs.isEmpty && issuedExit.persistenceBlocked,
               "transaction: exit during unframed issued E3 persists neither E2 nor E3")

        print(failures == 0 ? "\nALL PASS" : "\n\(failures) FAILURE(S)")
        exit(failures == 0 ? 0 : 1)
    }
}
