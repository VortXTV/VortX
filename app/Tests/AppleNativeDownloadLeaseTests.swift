import Foundation

/// Executes actual production manager methods, the movie caller, playback ref and OperationLease.
/// Only external dependencies are inert: sessions never open a socket, the store is memory-only,
/// preferences are ignored, and synthetic byte files stay inside this run's app/build directory.
@main
enum AppleNativeDownloadLeaseTests {
    static func function(_ source: String, _ marker: String) throws -> String {
        guard let range = source.range(of: marker),
              let start = source[range.upperBound...].firstIndex(of: "{") else {
            throw NSError(domain: "missing production method: \(marker)", code: 1)
        }
        var depth = 0
        for cursor in source[start...].indices {
            if source[cursor] == "{" { depth += 1 }
            if source[cursor] == "}" {
                depth -= 1
                if depth == 0 { return String(source[range.lowerBound...cursor]) }
            }
        }
        throw NSError(domain: "unterminated production method: \(marker)", code: 1)
    }

    static func section(_ source: String, _ start: String, _ end: String) throws -> String {
        guard let a = source.range(of: start),
              let b = source.range(of: end, range: a.upperBound..<source.endIndex) else {
            throw NSError(domain: "missing production section: \(start)", code: 1)
        }
        return String(source[a.lowerBound..<b.lowerBound])
    }

    static func command(_ arguments: [String], cwd: URL) throws -> (Int32, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: arguments[0])
        process.arguments = Array(arguments.dropFirst())
        process.currentDirectoryURL = cwd
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: output, as: UTF8.self))
    }

    static func main() throws {
        let args = CommandLine.arguments
        let root = URL(fileURLWithPath: args[1])
        func resolve(_ path: String) -> URL {
            (path.hasPrefix("/") ? URL(fileURLWithPath: path) : root.appendingPathComponent(path)).standardizedFileURL
        }
        let producer = resolve(args[2])
        let output = resolve(args[3])
        let baseline = args.count > 4 ? args[4] : ""
        func read(_ path: String, productionRoot: URL? = nil) throws -> String {
            if !baseline.isEmpty, productionRoot == nil {
                let result = try command(["/usr/bin/git", "-C", root.path, "show", "\(baseline):\(path)"], cwd: root)
                guard result.0 == 0 else { throw NSError(domain: result.1, code: 1) }
                return result.1
            }
            return try String(contentsOf: (productionRoot ?? root).appendingPathComponent(path), encoding: .utf8)
        }
        let manager = try read("app/SourcesShared/DownloadManager.swift")
        let movie = try read("app/SourcesiOS/iOSDetailView.swift")
        let resolver = try read("app/SourcesShared/DebridResolver.swift", productionRoot: producer)
        let client = try read("app/SourcesShared/UsenetNodeClient.swift", productionRoot: producer)
        let models = try read("app/SourcesShared/DownloadModels.swift")
        let classifier = try read("app/SourcesShared/DownloadFailureClassifier.swift")
        var source = "import Foundation\nimport Combine\n"
        source += "let fixtureRoot = URL(fileURLWithPath: \(String(reflecting: output.path)))\n"
        source += dependencies + "\n"
        // Use the real index commit with an inert disk that can reject completion.
        if baseline.isEmpty {
            let store = try read("app/SourcesShared/DownloadStore.swift")
            let marker = store.contains("func commitTransfer(") ? "func commitTransfer(" : "func updateMacTransfer("
            source += "\nextension DownloadStore {\n" + (try function(store, marker)) + "\n}\n"
        }
        let lease = try function(client, "final class OperationLease:")
        if lease.contains("NativeTransportPolicy.") {
            source += try read("app/SourcesShared/NativeTransportPolicy.swift", productionRoot: producer) + "\n"
        }
        if lease.contains("SegmentHealth") {
            source += try read("app/SourcesShared/OwnerHistoryExactJSON.swift", productionRoot: producer) + "\n"
        }
        source += "\nenum UsenetNodeClient { final class NoRedirects {}\n"
        if lease.contains("SegmentHealth") {
            source += try function(client, "struct SegmentHealth:") + "\n"
        }
        source += lease + "\n}\n"
        source += try function(resolver, "struct DebridPlaybackRef:") + "\n"
        source += models + "\n" + classifier + "\n"
        if baseline.isEmpty {
            source += try read("app/SourcesShared/DownloadAccountBoundary.swift") + "\n"
            source += try read("app/SourcesShared/VortXLink.swift") + "\n"
            source += try function(read("app/SourcesShared/EpisodeReturnIdentityPolicy.swift"),
                                   "enum EpisodeReturnIdentityPolicy") + "\n"
            let tv = try section(read("app/SourcesTV/DetailView.swift"), "struct CoreEpisodeStreams: View",
                                 "/// Season/episode, air date, then the show-level facts")
            source += episodePage
            source += try function(movie, "private func reanchorToEngineEpisode()") + "\n"
            source += try function(tv, "private func resolvedResumeVideoID(") + "\n"
            source += try function(tv, "private func reanchorPageToEngineEpisode(") + "\n}\n"
            source += try function(manager, "enum HLSBackgroundRecoveryPolicy") + "\n"
            source += try section(manager, "enum HLSAssetCleanupPolicy {", "// END HLS background policy state")
            source += "\nenum DiagnosticsLog { static func log(_ module: String, _ text: String) {} }\n"
        }
        source += try section(manager, "enum DownloadStartDisposition:", "/// The file-writing core")
        source += "\n@MainActor final class DebridCoordinator { static let shared = DebridCoordinator()\n"
        source += "weak var lastLease: UsenetNodeClient.OperationLease?; var lastOperationID: String?; var permitsSubmission = false\n"
        source += "func resolvedPlaybackRef(for stream: CoreStream, episode: DebridEpisode? = nil, confirmedCachedHashes: Set<String>? = nil, confirmedUsenetURLs: Set<String>? = nil, providerEvidence: DebridProviderEvidence? = nil, permitsProviderCreate: Bool = false) async -> DebridPlaybackRef? { permitsSubmission = permitsProviderCreate; if stream.isTorrent { return nil }; let lease = makeLease(); lastLease = lease; lastOperationID = lease.id; return DebridPlaybackRef(url: mediaURL, service: .torBox, infoHash: \"\", torrentId: nil, fileId: nil, fileIdx: nil, nativeUsenetLease: lease) }\n"
        source += try function(resolver, "func resolvedPlaybackURL(") + "\n}\n"
        source += "\n@MainActor final class DownloadManager: ObservableObject {\n" + managerFields + "\n"
        if baseline.isEmpty {
            source += try section(manager, "private struct NativeSource {", "/// A session-namespaced task key")
            source += try section(manager, "private struct MacExternalTask {", "#endif")
        }
        let markers = [
            "private nonisolated static func taskKey(", "func download(", "func pause(id:",
            "func resume(id:", "func cancel(id:", "func orderedQueuedRecords()",
            "private func appendToQueueOrder(", "private func prependToQueueOrder(", "private func pruneQueueOrder()",
            "private func fillAvailableSlots()", "private func startTask(", "private func makeTask(",
            "private func bind(", "private func clearTask(", "private var activeWeight:",
            "private func transport(", "private func startQueued(", "private func recordID(",
            "private func recoverRecordID(", "private func beginForegroundAssertionIfNeeded(",
            "private func endForegroundAssertionIfIdle()", "private func endForegroundAssertion()",
            "private func fileExtension(", "nonisolated private static func looksLikeNonMedia(",
            "nonisolated static func downloadFailureDetail(",
            "nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,\n                                didWriteData bytesWritten:",
            "nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,\n                                didFinishDownloadingTo location: URL)",
            "nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?)"
        ]
        for marker in markers {
            if marker == "func download(" { source += "@discardableResult\n" }
            source += try function(manager, marker) + "\n"
        }
        if baseline.isEmpty {
            for marker in ["func cancelPending(", "private func storageShortfall(", "private func releaseNativeSource(", "private func nativeSourceDidClose(", "private func failNativeSource(",
                           "nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,\n                                willPerformHTTPRedirection",
                           "nonisolated static func nativeDownloadFailureDetail(", "private func startMacExternalTask(",
                           "private func parkMacDownload(", "private func finishMacExternalTask(",
                           "func settleLaunchBoundary(", "func applyAccountBoundary(", "func prepareAccountBoundary(",
                           "private func boundaryPlan(", "private func disown(", "private func forgetAddress(",
                           "private func boundaryItem(", "private func mayTransfer(", "private func awaitsReconnection(", "private func admitAfterBoundary(",
                           "private var credentialOwnerAccountID:", "private func credentialOwnerDidChange(", "private func resumeHeld(",
                           "func retryAction(for record:", "func perform(_ action: DownloadRetryAction",
                           "private func recoveryCandidate(", "private func reconnectRecordID(",
                           "private func reconcileByteTasks(", "private func reconcileStuckDownloading(",
                           "func cleanupHLSAsset(", "static func removeHLSAsset(",
                           "private func discardUnrecordedFile(",
                           "private func retryDownloadsAwaitingUnlock("] {
                source += try function(manager, marker) + "\n"
            }
        }
        source += "}\n"
        source += try function(manager, "final class DownloadDestinationMap:") + "\n"
        source += "\n@MainActor final class MovieCaller { let debridCache = FixtureCache(); var moviePlaybackMessage: String?; var meta: MovieMeta? = nil; let id = \"movie\"; let title = \"Synthetic\"; let seedBackdrop: String? = nil; var torrentPrime: Task<Void, Never>?\n"
        source += try function(movie, "private func downloadStream(_ stream: CoreStream, url: URL")
            .replacingOccurrences(of: "private func downloadStream", with: "func downloadStream")
        source += "\n}\n" + cases
        // Access adaptation only: production method bodies and external calls are preserved.
        source = source.replacingOccurrences(of: "fileprivate ", with: "")
            .replacingOccurrences(of: "private ", with: "")
            .replacingOccurrences(of: "#if canImport(UIKit)", with: "#if DOWNLOAD_FIXTURE_UIKIT")
        let generated = output.appendingPathComponent("production-download-methods.swift")
        try source.write(to: generated, atomically: true, encoding: .utf8)
        let executable = output.appendingPathComponent("fixture")
        var compile = ["/usr/bin/xcrun", "swiftc", "-parse-as-library", "-strict-concurrency=complete", "-warnings-as-errors", "-D", "DOWNLOAD_FIXTURE_UIKIT"]
        if !baseline.isEmpty { compile += ["-D", "BASELINE"] }
        compile += [generated.path, "-o", executable.path]
        let built = try command(compile, cwd: root)
        print(built.1, terminator: "")
        guard built.0 == 0 else { exit(built.0) }
        let ran = try command([executable.path], cwd: root)
        print(ran.1, terminator: "")
        guard ran.0 == 0 else { exit(ran.0) }
        if baseline.isEmpty {
            let paths = ["app/SourcesiOS/iOSDetailView.swift", "app/SourcesTV/DetailView.swift", "app/SourcesiOS/DownloadQualityPickerView.swift", "app/SourcesiOS/iOSBatchDownloadCoordinator.swift"]
            var transfers = 0
            for path in paths {
                let body = try read(path)
                let calls = body.components(separatedBy: "DownloadManager.shared.download(").dropFirst()
                for call in calls {
                    let tail = call.components(separatedBy: "nativeUsenetLease:").first ?? ""
                    guard tail.count < 600 else { fatalError("missing native transfer: \(path)") }
                    transfers += 1
                }
                guard !body.contains("await DebridCoordinator.shared.resolvedPlaybackURL(") else { fatalError("URL-only download resolve remains: \(path)") }
            }
            guard transfers == 6 else { fatalError("expected six download transfers, got \(transfers)") }
            print("PASS  all six production callers transfer the full native lease")
            guard !models.contains("OperationLease"), !models.contains("nativeUsenetLease") else { fatalError("lease serialized in download model") }
            print("PASS  persisted download model carries no operation lease")
        }
    }

    /// Inert hosts with two available episodes. The viewer is selecting E2 and previously watched E3.
    static let episodePage = #"""
@MainActor final class EpisodePage {
    struct Row { let id: String }
    struct Series {
        let id = "tt1234567"
        let type = "series"
        let videos: [Row]? = [Row(id: "tt1234567:1:2"), Row(id: "tt1234567:1:3")]
    }
    struct History { let videoId = "tt1234567:1:3" }
    struct Item { let state = History() }
    struct Details { let libraryItem: Item? = Item(); let meta: Series? = Series() }
    final class Core {
        let metaDetails: Details? = Details()
        var requests: [String] = []
        func detailEpisodePosition(id: String, type: String) -> History? {
            id == Series().id && type == Series().type ? metaDetails?.libraryItem?.state : nil
        }
        func loadMeta(type: String, id: String, streamType: String, streamId: String) { requests.append(streamId) }
    }
    struct Profiles { let activeUsesEngineHistory = true; let watch: [String: History] = [:] }
    struct Receipt { var meta: PlaybackMeta? }
    struct ReturnTarget { func isCurrent(core: Core, account: Int) -> Bool { true } }
    struct Presenter {
        var playbackCloseReceipt: PlaybackMeta?, playbackCloseAttempt: PlaybackMeta?
        var request: Int?
    }
    let meta = Series(), core = Core(), profiles = Profiles(), account = 1
    var playbackReturnTarget: ReturnTarget? = ReturnTarget()
    var playbackReturnReceipt: (closedReceipt: Receipt?, closedAttempt: Receipt?) = (nil, nil)
    var presentation: Int?, initialTraktNextEpisodeOffer: Int?
    var presenter = Presenter()
    var sourcesOwner = NativeDownloadOwner()
    var episodeTargetGeneration = 0
    var currentVideo = Row(id: "tt1234567:1:2")
    var shownVideo: Row { currentVideo }
    var episodes: [Row] { meta.videos! }
    var seasonEpisodes: [Row] { episodes }
    var keepsDownloadEpisode = false

"""#

    static let dependencies = #"""
let mediaURL = URL(string: "http://127.0.0.1:11470/nzb/stream?key=synthetic-operation")!
enum DebridService: Sendable, Equatable { case torBox }
enum DebridUsenetRoute: Sendable, Equatable { case native }
struct DebridEpisode { let season: Int; let episode: Int }
struct PlaybackMeta: Hashable {
    let libraryId: String; let videoId: String; let type: String; let name: String
    let poster: String?; let season: Int?; let episode: Int?
    var usesSeriesLifecycle: Bool { EpisodePlaybackIdentity.usesSeriesLifecycle(type: type) }
}
struct CoreCWItem {
    struct State { var videoId: String? }
    let id: String; let type: String; let state: State; let resumeSeconds: Double
    let progress: Double; let isFinished: Bool; let isUpNext: Bool
}
struct DebridProviderEvidence {}
struct FixtureCache { func providerEvidence(for stream: CoreStream) -> DebridProviderEvidence? { nil } }
struct MovieMeta { let id: String; let name: String; let poster: String? }
struct CoreStream {
    struct Hints { var filename: String? = nil }
    var isTorrent = false
    var infoHash: String?
    var fileIdx: Int?
    var sources: [String]?
    var mediaServerPlaybackURL: URL?
    var isUsenet = true
    var name: String? = "Synthetic"
    var requestHeaders: [String: String]? = nil
    var behaviorHints: Hints? = nil
}
enum StreamRanking { static func signature(_ stream: CoreStream) -> String? { nil } }
enum EpisodePlaybackIdentity {
    static func usesSeriesLifecycle(type: String) -> Bool { type == "series" }
    static func provenEpisodeNumbers(season: Int?, episode: Int?) -> (season: Int, episode: Int)? {
        guard let season, season >= 0, let episode, episode > 0 else { return nil }
        return (season, episode)
    }
    static func isEpisodicContext(type: String, season: Int?, episode: Int?, videoID: String) -> Bool {
        let parts = videoID.split(separator: ":")
        return usesSeriesLifecycle(type: type) || provenEpisodeNumbers(season: season, episode: episode) != nil ||
            (parts.count >= 3 && provenEpisodeNumbers(season: Int(parts[parts.count - 2]), episode: Int(parts[parts.count - 1])) != nil)
    }
    static func resolvedEpisodeMediaURL(isUsenet: Bool, resolvedURL: URL?, fallbackURL: URL?) -> URL? { resolvedURL ?? (isUsenet ? nil : fallbackURL) }
}
@MainActor enum StreamingServerConnectionPolicy {
    static var requests: [URLRequest] = []
    static var changedDuringCreate = false
    static func read(_ request: URLRequest, limit: Int, isolation: MainActor) async -> Data? {
        requests.append(request)
        if changedDuringCreate { NodeServer.nativeDownloadPublication = UUID(); return nil }
        return Data()
    }
}
enum TorrentTrackers {
    static func sources(forHash: String, streamSources: [String]?) -> [String] { streamSources ?? [] }
}
@MainActor func prepareTorrentStream(_ stream: CoreStream) -> Task<Void, Never>? {
    StreamingServerConnectionPolicy.requests.append(URLRequest(url: URL(string: "https://unguarded.invalid")!))
    return nil
}
@MainActor final class CoreBridge { static let shared = CoreBridge(); var generation: Int? = 1 }
enum CredentialScope: Equatable, Sendable { case signedOutDevice; case account(UUID) }
final class CredentialScopeRegistry: @unchecked Sendable {
    struct Capture: Equatable, Sendable { let scope: CredentialScope; let generation: UInt64 }
    static let shared = CredentialScopeRegistry()
    private let lock = NSLock(); private var scope = CredentialScope.signedOutDevice; private var generation: UInt64 = 0
    func capture() -> Capture { lock.withLock { Capture(scope: scope, generation: generation) } }
    func isCurrent(_ capture: Capture) -> Bool { lock.withLock { capture == Capture(scope: scope, generation: generation) } }
    #if BASELINE
    func bind(_ newScope: CredentialScope) { lock.withLock { scope = newScope; generation &+= 1 } }
    #else
    // As production: the owner epoch moves only when the bound scope changes.
    struct OwnerMark: Equatable, Sendable { let scope: CredentialScope; let epoch: UInt64 }
    private var ownerEpoch: UInt64 = 0
    func ownerMark() -> OwnerMark { lock.withLock { OwnerMark(scope: scope, epoch: ownerEpoch) } }
    func isSameOwner(_ mark: OwnerMark) -> Bool { lock.withLock { mark == OwnerMark(scope: scope, epoch: ownerEpoch) } }
    func bind(_ newScope: CredentialScope) {
        lock.withLock {
            if newScope != scope { ownerEpoch &+= 1 }
            scope = newScope; generation &+= 1
        }
    }
    #endif
}
@MainActor final class VortXSyncManager {
    static let shared = VortXSyncManager()
    #if !BASELINE
    var launchDownloadOwner: DownloadAccountBoundary.Owner?
    #endif
    /// An account taking the device, or a published sign-out: the credential owner changes with the session.
    func sign(in id: UUID?) { CredentialScopeRegistry.shared.bind(id.map(CredentialScope.account) ?? .signedOutDevice) }
}
@MainActor enum StremioServer {
    static var nativeTransportSelected = true
    static var isCustom = false
    static let embedded = "http://127.0.0.1:45123"
}
@MainActor enum NodeServer {
    static var nativeDownloadPublication: UUID? = UUID()
}
@MainActor enum PlaybackSettings { static var torrentsDisabled = false }
@MainActor final class ProfileStore {
    struct Viewer { var id = UUID(); var isKids = false }
    static let shared = ProfileStore()
    var active: Viewer? = Viewer()
    var activeID: UUID? { active?.id }
    var needsPicker = false
}
enum PlaybackMutationTarget: Hashable {
    struct Binding: Hashable { let generation: Int; let profileID: UUID }
    case native(Binding?)
    @MainActor static func capture(core: CoreBridge) -> Self {
        guard let generation = core.generation, let id = ProfileStore.shared.activeID else { return .native(nil) }
        return .native(.init(generation: generation, profileID: id))
    }
    @MainActor func stillOwnsCurrentContext(core: CoreBridge) -> Bool { self != .native(nil) && self == .capture(core: core) }
}
@MainActor final class RecommendationFeedback {
    struct Viewer: Equatable { let target: PlaybackMutationTarget; let stamp: String }
    static let shared = RecommendationFeedback()
    var viewer: Viewer? { Viewer(target: .capture(core: .shared), stamp: "fixture-viewer") }
}
final class Owner: @unchecked Sendable {
    private let lock = NSLock(); private var live = true
    var current: Bool { lock.withLock { live } }
    func retire() { lock.withLock { live = false } }
}
final class ControlLedger: @unchecked Sendable {
    static let shared = ControlLedger(); private let lock = NSLock(); private var paths: [String] = []
    func add(_ path: String) { lock.withLock { paths.append(path) } }
    func count(_ id: String) -> Int { lock.withLock { paths.filter { $0 == "/nzb/operations/\(id)/cancel" }.count } }
}
final class LogLedger: @unchecked Sendable {
    static let shared = LogLedger(); private let lock = NSLock(); private var entries: [String] = []
    func add(_ entry: String) { lock.withLock { entries.append(entry) } }
    var text: String { lock.withLock { entries.joined(separator: "\n") } }
}
final class URLSessionConfiguration: @unchecked Sendable {
    var identifier: String?; var timeoutIntervalForRequest = 0.0; var timeoutIntervalForResource = 0.0
    init(_ identifier: String? = nil) { self.identifier = identifier }
    static var `default`: URLSessionConfiguration { .init() }
    static func background(withIdentifier value: String) -> URLSessionConfiguration { .init(value) }
}
class URLSessionTask: @unchecked Sendable {
    var request: URLRequest?
    var response: URLResponse?
    var originalRequest: URLRequest? { request }
    let taskIdentifier: Int; var taskDescription: String?; var cancelled = false; var started = false
    init(id: Int) { taskIdentifier = id }
    func cancel() { cancelled = true }
    func resume() { started = true }
}
final class URLSessionDownloadTask: URLSessionTask, @unchecked Sendable {
    var pauseCallback: (@Sendable (Data?) -> Void)?
    func cancel(byProducingResumeData callback: @escaping @Sendable (Data?) -> Void) { cancelled = true; pauseCallback = callback }
    func deliverPause() { pauseCallback?(Data([1, 2, 3])); pauseCallback = nil }
}
final class URLSession: @unchecked Sendable {
    let configuration: URLSessionConfiguration; private let lock = NSLock(); private var next = 0
    private var asked: [URLRequest] = []
    var requests: [URLRequest] { lock.withLock { asked } }
    init(configuration: URLSessionConfiguration) { self.configuration = configuration }
    func downloadTask(with request: URLRequest) -> URLSessionDownloadTask {
        let id = lock.withLock { next += 1; asked.append(request); return next }
        let task = URLSessionDownloadTask(id: id); task.request = request; return task
    }
    func downloadTask(withResumeData data: Data) -> URLSessionDownloadTask { downloadTask(with: URLRequest(url: mediaURL)) }
    func invalidateAndCancel() {}
    func data(for request: URLRequest, delegate: UsenetNodeClient.NoRedirects) async throws -> (Data, URLResponse) {
        ControlLedger.shared.add(request.url!.path)
        return (Data(), HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!)
    }
}
@MainActor final class UserDefaults { static let standard = UserDefaults(); func set(_ value: Any, forKey key: String) {} }
struct UIBackgroundTaskIdentifier: Equatable { let value: Int; static let invalid = Self(value: -1) }
@MainActor final class UIApplication {
    static let shared = UIApplication(); private var next = 0; var assertions: Set<Int> = []
    func beginBackgroundTask(withName name: String, expirationHandler: @escaping () -> Void) -> UIBackgroundTaskIdentifier { next += 1; assertions.insert(next); return .init(value: next) }
    func endBackgroundTask(_ id: UIBackgroundTaskIdentifier) { assertions.remove(id.value) }
}
final class HLSBackgroundEventBarrier: @unchecked Sendable {}
let NSURLSessionDownloadTaskResumeData = "synthetic-resume-data"
@MainActor final class DownloadStore {
    static var shared = DownloadStore(); var records: [DownloadRecord] = []
    var onBind: (() -> Void)?
    nonisolated static func fileURL(forFilename filename: String) -> URL { fixtureRoot.appendingPathComponent(filename) }
    nonisolated static func ensureDownloadsDirectoryExists() throws { try FileManager.default.createDirectory(at: fixtureRoot, withIntermediateDirectories: true) }
    func fileURL(for record: DownloadRecord) -> URL { Self.fileURL(forFilename: record.localFilename) }
    #if !BASELINE
    func storedFileURL(for record: DownloadRecord) -> URL? {
        guard let location = record.macDownloadLocationID else { return fileURL(for: record) }
        return MacDownloadLocations.shared.directory(for: location)?.appendingPathComponent(record.macDownloadFilename ?? record.localFilename)
    }
    var pendingProgressRecords: [UUID: DownloadRecord] = [:]
    var rejectingCompletion: UUID?
    var rejectingRelease: UUID?
    var rejectedBeforePublication = false
    private func writeIndex(_ snapshot: [DownloadRecord]) throws {
        if let id = rejectingRelease, snapshot.contains(where: { $0.id == id && $0.episodeReleaseDate != nil }) {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        if let id = rejectingCompletion, snapshot.contains(where: { $0.id == id && $0.state == .completed }) {
            rejectedBeforePublication = record(id: id)?.state == .downloading
            throw CocoaError(.fileWriteOutOfSpace)
        }
        indexWrites += 1
        written.append(snapshot)
    }
    #endif
    func record(id: UUID) -> DownloadRecord? { records.first { $0.id == id } }
    func progressRecord(id: UUID) -> DownloadRecord? { record(id: id) }
    var recentlyRemoved: [DownloadRecord] = []
    var copyReserve: Int64 = 0
    func reservedCopyBytes(on directory: URL) -> Int64 { copyReserve }
    func refreshSeasonBoundaries(libraryID: String, type: String, owner: PlaybackMutationTarget, afterEnqueuing: DownloadRecord) {}
    /// How often the whole index was written, as the production store writes it on each change.
    var indexWrites = 0
    /// The index as each write left it, in order: what the next launch reads when the process stops right after.
    var written: [[DownloadRecord]] = []
    private func wrote() { indexWrites += 1; written.append(records) }
    func upsert(_ record: DownloadRecord) { records.removeAll { $0.id == record.id }; records.append(record); wrote() }
    func update(id: UUID, persistIndex: Bool = true, _ mutation: (inout DownloadRecord) -> Void) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        mutation(&records[index]); if persistIndex { wrote() }
        if records[index].taskIdentifier != nil { onBind?() }
    }
    #if !BASELINE
    func update(ids: [UUID], _ mutation: (inout DownloadRecord) -> Void) {
        var changed = false
        for id in ids { if let index = records.firstIndex(where: { $0.id == id }) { mutation(&records[index]); changed = true } }
        if changed { wrote() }
    }
    #endif
    func remove(id: UUID) {
        if let record = record(id: id) { try? FileManager.default.removeItem(at: fileURL(for: record)) }
        records.removeAll { $0.id == id }; wrote()
    }
}
@MainActor final class MacDownloadLocations {
    static let shared = MacDownloadLocations()
    var selectedLocationID: UUID?
    var roots: [UUID: URL] = [:]
    enum LocationError: LocalizedError {
        case unavailable
        var errorDescription: String? { "Disconnected" }
    }
    func directory(for id: UUID) -> URL? { roots[id] }
    func removeOwnedFile(location: UUID, filename: String, fileID: UInt64, bytes: Int64? = nil) -> Bool { roots[location] != nil }
}
final class MacExternalDownloadTransfer: Sendable {
    struct StagedFile: Sendable {
        let bytes: Int64
        var fileIdentity: UInt64 { 1 }
        func verify(at file: URL) throws { try Data(repeating: 42, count: Int(bytes)).write(to: file, options: .withoutOverwriting) }
        func keep() {}
        func discard() {}
    }
    enum Failure: Error, Sendable {
        case cancelled, invalidResponse, httpStatus(Int), incompleteResponse, notMedia, network
        var message: String { "Cancelled" }
    }
    let completion: @Sendable (Result<StagedFile, Failure>) -> Void
    @MainActor private var reserve: (@Sendable (UInt64) async -> Bool)?
    let admitsPeer: (@MainActor @Sendable () -> Bool)?
    let reserveLength: @MainActor @Sendable (Int64) -> Bool
    let progress: @Sendable (Int64, Int64) -> Void
    init(request: URLRequest, directory: URL, locationID: UUID, filename: String,
         admitsPeer: (@MainActor @Sendable () -> Bool)? = nil,
         reserveLength: @escaping @MainActor @Sendable (Int64) -> Bool,
         progress: @escaping @Sendable (Int64, Int64) -> Void,
         completion: @escaping @Sendable (Result<StagedFile, Failure>) -> Void) {
        self.admitsPeer = admitsPeer
        self.reserveLength = reserveLength
        self.progress = progress
        self.completion = completion
    }
    @MainActor func start(reserve: @escaping @Sendable (UInt64) async -> Bool) { self.reserve = reserve }
    @MainActor func reserveFile() async -> Bool { await reserve?(1) ?? false }
    func cancel() {}
}
func makeLease(owner: Owner = Owner(), monitor: Bool = false) -> UsenetNodeClient.OperationLease {
    let lease = UsenetNodeClient.OperationLease(origin: URL(string: "http://127.0.0.1:11470")!, session: URLSession(configuration: .default), ownerIsCurrent: { owner.current })
    if monitor { lease.startMonitoring() }; return lease
}
"""#

    static let managerFields = #"""
    static var shared = DownloadManager()
    nonisolated static let backgroundSessionIdentifier = "tv.vortx.downloads.background"
    static let queueOrderDefaultsKey = "fixture"
    let store = DownloadStore.shared
    var maxConcurrentDownloads = 2
    var queueOrder: [UUID] = []
    var taskForRecord: [UUID: URLSessionDownloadTask] = [:]
    var recordForTask: [String: UUID] = [:]
    var resumeData: [UUID: Data] = [:]
    var pauseGenerations: [UUID: UUID] = [:]
    var schedulerCoordinator = DownloadSchedulerCoordinator()
    var unlockedSaveFailures: [UUID: Int] = [:]
    var awaitingUnlockRetry: Set<UUID> = []
    var lastProgressPush: [UUID: (bytes: Int64, at: TimeInterval)] = [:]
    nonisolated let destinations = DownloadDestinationMap()
    let foregroundSession = URLSession(configuration: .default)
    let backgroundSession = URLSession(configuration: .background(withIdentifier: DownloadManager.backgroundSessionIdentifier))
    var bgTask = UIBackgroundTaskIdentifier.invalid
    var insufficientStorage = false
    var volumeFree: Int64 = .max
    var isProtectedDataAvailable = true
    #if BASELINE
    func storageShortfall(for record: DownloadRecord) -> Bool { insufficientStorage }
    #else
    nonisolated let hlsAssetLifecycle = HLSAssetLifecycleLedger()
    func freeSpace(at directory: URL) -> Int64? { insufficientStorage ? 0 : volumeFree }
    func sameVolume(_ lhs: URL, _ rhs: URL) -> Bool { lhs.path == rhs.path }
    #endif
    nonisolated func logDownload(_ message: String) { LogLedger.shared.add(message) }
    nonisolated func beginByteBackgroundEventWork(for session: URLSession) -> HLSBackgroundEventBarrier? { nil }
    static func finishBackgroundEventWork(_ barrier: HLSBackgroundEventBarrier?) {}
    var reconnections = 0
    func reconnectInFlightDownloads(for identifier: String?, hasInFlightRecords: Bool? = nil) { reconnections += 1 }
"""#

    static let cases = #"""
@main @MainActor enum Fixture {
    static var failures = 0
    static func check(_ name: String, _ condition: Bool) { print("\(condition ? "PASS" : "FAIL")  \(name)"); if !condition { failures += 1 } }
    static func flush() async { for _ in 0..<6 { await Task.yield() }; try? await Task.sleep(for: .milliseconds(10)) }
    static func reset() -> DownloadManager {
        DownloadStore.shared = DownloadStore(); DownloadManager.shared = DownloadManager(); return DownloadManager.shared
    }
    static func meta(_ id: String = UUID().uuidString) -> PlaybackMeta { .init(libraryId: id, videoId: id, type: "movie", name: "Synthetic", poster: nil, season: nil, episode: nil) }
    static func bytes(_ name: String) throws -> URL { let url = fixtureRoot.appendingPathComponent(name); try Data([0, 0, 0, 24, 102, 116, 121, 112]).write(to: url); return url }
    #if !BASELINE
    static func peerCases() async throws {
        for tv in [false, true] {
            for closed in [false, true] {
                for fixed in [false, true] {
                    let host = EpisodePage()
                    host.keepsDownloadEpisode = fixed
                    if closed {
                        let receipt = PlaybackMeta(libraryId: host.meta.id, videoId: "tt1234567:1:3", type: "series",
                                                   name: "Series", poster: nil, season: 1, episode: 3)
                        host.presenter.playbackCloseReceipt = receipt
                        host.playbackReturnReceipt.closedReceipt = .init(meta: receipt)
                    }
                    if tv { host.reanchorPageToEngineEpisode(preferPlaybackCloseReceipt: closed) }
                    else { host.reanchorToEngineEpisode() }
                    check("exact download episode preserved only on reselection, tv=\(tv), close=\(closed), fixed=\(fixed)",
                          host.currentVideo.id == (fixed ? "tt1234567:1:2" : "tt1234567:1:3") &&
                          host.core.requests == (fixed ? [] : ["tt1234567:1:3"]))
                }
            }
        }
        let hash = String(repeating: "a", count: 40)
        let peer = URL(string: "\(StremioServer.embedded)/\(hash)/2")!
        var stream = CoreStream()
        stream.isUsenet = false
        stream.isTorrent = true
        stream.infoHash = hash.uppercased()
        stream.fileIdx = 2
        stream.requestHeaders = ["Authorization": "synthetic", "Cookie": "synthetic"]
        let callers = reset()
        let replaced = NativeDownloadOwner()
        NodeServer.nativeDownloadPublication = UUID()
        await MovieCaller().downloadStream(stream, url: peer, owner: replaced)
        await flush()
        check("a movie caller cannot prime a successor listener", StreamingServerConnectionPolicy.requests.isEmpty)
        StreamingServerConnectionPolicy.requests.removeAll()
        callers.maxConcurrentDownloads = 0
        await MovieCaller().downloadStream(stream, url: peer, owner: NativeDownloadOwner())
        await flush()
        check("pending peer sources perform no detached create", StreamingServerConnectionPolicy.requests.isEmpty)
        callers.maxConcurrentDownloads = 2
        callers.fillAvailableSlots()
        await flush()
        let prepared = StreamingServerConnectionPolicy.requests
        check("the accepted download prepares exactly its own listener and hash", prepared.count == 1 &&
              prepared.first?.url?.absoluteString == "\(StremioServer.embedded)/\(hash)/create" &&
              prepared.first?.httpMethod == "POST" && prepared.first?.value(forHTTPHeaderField: "Authorization") == nil)
        for accepted in callers.store.records { callers.cancel(id: accepted.id) }
        StreamingServerConnectionPolicy.requests.removeAll()
        let manager = reset()
        let otherURL = URL(string: "https://cdn.invalid/download")!
        for original in [peer, otherURL] {
            let task = URLSessionDownloadTask(id: 101)
            task.request = URLRequest(url: original)
            let redirected: URLRequest? = await withCheckedContinuation { continuation in
                manager.urlSession(manager.foregroundSession, task: task,
                                   willPerformHTTPRedirection: HTTPURLResponse(url: original, statusCode: 302, httpVersion: nil, headerFields: nil)!,
                                   newRequest: URLRequest(url: otherURL)) { continuation.resume(returning: $0) }
            }
            check("peer redirects stop while provider redirects continue", original == peer ?
                  (task.cancelled && redirected == nil) : (!task.cancelled && redirected?.url == otherURL))
        }
        func admit(_ url: URL, owner: NativeDownloadOwner? = nil, title: PlaybackMeta? = nil) async -> DownloadRecord {
            await manager.download(stream: stream, meta: title ?? meta(), resolvedURL: url, sourceName: nil,
                                   qualityText: nil, nativeOwner: owner ?? NativeDownloadOwner())
        }
        StreamingServerConnectionPolicy.changedDuringCreate = true
        let interrupted = await admit(peer)
        await manager.nativeSources[interrupted.id]?.prime?.value
        StreamingServerConnectionPolicy.changedDuringCreate = false
        check("a listener change during preparation stops every retry",
              StreamingServerConnectionPolicy.requests.count == 1)
        manager.cancel(id: interrupted.id)
        StreamingServerConnectionPolicy.requests.removeAll()
        let row = await admit(peer, title: meta("tt1234567"))
        let savedRow = try JSONEncoder().encode(row)
        let savedObject = try JSONSerialization.jsonObject(with: savedRow) as? [String: Any]
        check("a local peer row remembers its original viewer for source selection",
              savedObject?["peerProfileID"] as? String == ProfileStore.shared.activeID?.uuidString)
        let request = manager.taskForRecord[row.id]?.request
        check("a live selected peer downloads exact bytes with no add-on credentials",
              request?.url == peer && request?.value(forHTTPHeaderField: "Authorization") == nil &&
              request?.value(forHTTPHeaderField: "Cookie") == nil)
        check("local peer queue stores only a detached reference", !row.remoteURL.contains(hash) &&
              !row.remoteURL.contains("127.0.0.1") && row.headers == nil)
        check("local requests ignore cookies and URL cache", request?.httpShouldHandleCookies == false &&
              request?.cachePolicy == .reloadIgnoringLocalCacheData)
        let first = manager.taskForRecord[row.id]
        manager.pause(id: row.id)
        first?.deliverPause()
        await flush()
        manager.resume(id: row.id)
        check("a current pause resumes against that exact publication", manager.taskForRecord[row.id]?.started == true)
        manager.pause(id: row.id)
        check("a current peer with a resumable lease does not offer a fresh selection",
              manager.peerReturn(for: manager.store.record(id: row.id)!) == nil)
        guard let displayed = manager.retryAction(for: manager.store.record(id: row.id)!) else {
            check("the active peer shows its normal button before retirement", false)
            return
        }
        NodeServer.nativeDownloadPublication = UUID()
        let paused = manager.store.record(id: row.id)!
        check("reusing a port cannot recover old peer authority", manager.retryAction(for: paused) == nil)
        guard let route = manager.peerReturn(for: paused) else { check("a retired peer offers its original title", false); return }
        check("a retired movie offers only its public title", route.titleID == "tt1234567" && route.episode == nil &&
              manager.peerTitle(for: route) == paused)
        let profiles = ProfileStore.shared
        let viewer = profiles.active
        profiles.active?.isKids = true
        check("a kids profile cannot open a former source selection", manager.peerTitle(for: route) == nil)
        profiles.active = .init()
        check("another profile on the same account cannot select the source",
              manager.peerReturn(for: paused) == nil && manager.peerTitle(for: route) == nil)
        manager.perform(displayed, for: paused)
        check("a stale button on another profile cannot change a transfer", manager.store.record(id: row.id) == paused)
        profiles.active = viewer
        profiles.needsPicker = true
        check("the picker retires open downloads", manager.peerTitle(for: route) == nil)
        profiles.needsPicker = false
        CoreBridge.shared.generation = (CoreBridge.shared.generation ?? 0) + 1
        check("returning to the profile requires a new tap", manager.peerTitle(for: route) == nil &&
              manager.peerReturn(for: paused) != nil)
        for alter in [
            { (r: inout DownloadRecord) in r.peerProfileID = nil },
            { $0.ownerUnknown = true }, { $0.heldForOwner = true }, { $0.headers = ["Cookie": "test"] },
            { $0.remoteURL = DownloadManager.nativeSourceMarker }, { $0.state = .completed },
            { $0.ownerAccountID = UUID().uuidString; $0.queuedSignedOut = nil }
        ] {
            var replaced = paused
            alter(&replaced)
            manager.store.update(id: row.id) { $0 = replaced }
            check("no selection after ownership, transport or state changed", manager.peerReturn(for: replaced) == nil)
        }
        manager.store.update(id: row.id) { $0 = paused }
        manager.perform(displayed, for: paused)
        check("a stale visible action offers reselection without reopening a listener",
              manager.store.record(id: row.id)?.state == .failed && manager.nativeSources[row.id] == nil &&
              manager.peerReturn(for: manager.store.record(id: row.id)!) != nil && manager.taskForRecord[row.id] == nil)
        manager.resume(id: row.id)
        check("a stale button cannot restart a peer", manager.taskForRecord[row.id] == nil &&
              manager.store.record(id: row.id)?.state == .failed)
        manager.cancel(id: row.id)
        check("a removed row cannot be selected from an old view", manager.peerReturn(for: paused) == nil)
        let episode = PlaybackMeta(libraryId: "tt1234567", videoId: "tt1234567:0:2", type: "series",
                                   name: "Series", poster: nil, season: 0, episode: 2)
        for item in [episode, meta("private:collection"), PlaybackMeta(libraryId: episode.libraryId,
                    videoId: "tt1234567:0:1", type: "series", name: episode.name, poster: nil, season: 0, episode: 2)] {
            let accepted = await admit(peer, title: item)
            manager.pause(id: accepted.id)
            NodeServer.nativeDownloadPublication = UUID()
            let choice = manager.peerReturn(for: manager.store.record(id: accepted.id)!)
            if item.videoId == episode.videoId {
                let correct = VortXLink.EpisodeRow(id: item.videoId, season: 0, episode: 2)
                let alternate = VortXLink.EpisodeRow(id: "another", season: 0, episode: 2)
                let conflict = VortXLink.EpisodeRow(id: item.videoId, season: 1, episode: 2)
                check("the exact selected special opens its own source list", choice?.episode == .init(season: 0, episode: 2) &&
                      choice?.episodeIndex(type: item.type, id: item.libraryId, rows: [correct]) == 0)
                for rows in [[], [alternate], [correct, alternate], [conflict, correct], [correct, correct]] {
                    check("missing, changed or ambiguous videos cannot select another episode",
                          choice?.episodeIndex(type: item.type, id: item.libraryId, rows: rows) == nil)
                }
                check("unrelated metadata is ignored", choice?.episodeIndex(type: "movie", id: item.libraryId, rows: [correct]) == nil &&
                      choice?.episodeIndex(type: item.type, id: "tt0000001", rows: [correct]) == nil)
            } else {
                check("private titles and contradictory episode rows stay unavailable", choice == nil)
            }
            manager.cancel(id: accepted.id)
        }
        StreamingServerConnectionPolicy.requests.removeAll()
        let declined = await manager.download(stream: stream, meta: meta(), resolvedURL: peer, sourceName: nil,
                                              qualityText: nil, nativeOwner: NativeDownloadOwner(), replacingDownloadID: UUID())
        await flush()
        check("an automatic replacement cannot silently start local peers", declined.state == .failed &&
              manager.taskForRecord[declined.id] == nil && StreamingServerConnectionPolicy.requests.isEmpty)
        manager.cancel(id: declined.id)

        for incoming in [otherURL, URL(string: "\(StremioServer.embedded)/\(hash)/3")!] {
            let title = meta()
            let stopped = await admit(peer, title: title)
            manager.pause(id: stopped.id)
            stream.fileIdx = 3
            let next = await admit(incoming, title: title)
            stream.fileIdx = 2
            check("a different selection cannot resume the paused peer", stopped.id != next.id &&
                  manager.taskForRecord[stopped.id] == nil && manager.taskForRecord[next.id]?.request?.url == incoming)
            manager.cancel(id: stopped.id)
            if stopped.id != next.id { manager.cancel(id: next.id) }
        }
        let title = meta()
        let pausedRemote = await admit(otherURL, title: title)
        manager.pause(id: pausedRemote.id)
        let selectedPeer = await admit(peer, title: title)
        check("an explicit peer selection never resumes an unrelated remote source",
              manager.taskForRecord[pausedRemote.id] == nil && manager.taskForRecord[selectedPeer.id]?.request?.url == peer)
        manager.cancel(id: pausedRemote.id)
        if selectedPeer.id != pausedRemote.id { manager.cancel(id: selectedPeer.id) }

        var direct = CoreStream()
        direct.isTorrent = false
        direct.isUsenet = false
        direct.requestHeaders = ["X-Fixture": "first"]
        let directURL = URL(string: "https://cdn.invalid/file.mp4?row=one")!
        let changedURL = URL(string: "https://cdn.invalid/file.mp4?row=two")!
        for kind in ["file", "headers", "identity", "anonymous", "active", "completed", "match"] {
            let original = meta()
            let existing = await manager.download(stream: direct, meta: original, resolvedURL: directURL,
                                                  sourceName: nil, qualityText: nil, nativeOwner: NativeDownloadOwner())
            if kind != "active" { manager.pause(id: existing.id) }
            if kind == "anonymous" {
                manager.store.update(id: existing.id) { $0.ownerAccountID = nil; $0.queuedSignedOut = nil }
            }
            if kind == "completed" { manager.store.update(id: existing.id) { $0.state = .completed } }
            let snapshot = manager.store.record(id: existing.id)
            var incoming = direct
            if kind == "headers" { incoming.requestHeaders = ["X-Fixture": "second"] }
            let selected = kind == "identity"
                ? PlaybackMeta(libraryId: "different", videoId: original.videoId, type: original.type,
                               name: original.name, poster: nil, season: nil, episode: nil)
                : original
            let result = await manager.download(stream: incoming, meta: selected,
                resolvedURL: ["file", "active", "completed"].contains(kind) ? changedURL : directURL,
                sourceName: nil, qualityText: nil, nativeOwner: NativeDownloadOwner())
            if kind == "match" {
                check("identical selected file reuses its own paused row",
                      result.id == existing.id && manager.taskForRecord[existing.id]?.request?.url == directURL)
            } else {
                check("different selected source preserves the original row: " + kind,
                      result.state == .failed && result.id != existing.id && result.errorText != nil &&
                      result.remoteURL.isEmpty && result.headers == nil && manager.store.record(id: result.id) == nil &&
                      manager.store.record(id: existing.id) == snapshot)
            }
            manager.cancel(id: existing.id)
        }

        let movie = MovieCaller()
        // The fake resolver returns nil for torrent rows, exposing the two direct fallback URLs.
        direct.isTorrent = true
        await movie.downloadStream(direct, url: directURL, owner: NativeDownloadOwner())
        if let row = manager.store.records.first(where: { $0.videoId == movie.id }) {
            manager.pause(id: row.id)
            await movie.downloadStream(direct, url: changedURL, owner: NativeDownloadOwner())
            check("the movie viewer sees a refusal without losing the earlier row",
                  movie.moviePlaybackMessage?.contains("Downloads") == true &&
                  manager.store.record(id: row.id)?.state == .paused && manager.taskForRecord[row.id] == nil)
            manager.cancel(id: row.id)
        } else {
            check("movie selection reached the real manager", false)
        }
        manager.store.onBind = { NodeServer.nativeDownloadPublication = UUID() }
        let staleAtDispatch = await admit(peer)
        manager.store.onBind = nil
        check("listener lost between task creation and dispatch never starts the transfer", staleAtDispatch.state == .failed &&
              manager.taskForRecord[staleAtDispatch.id] == nil)
        manager.cancel(id: staleAtDispatch.id)
        stream.fileIdx = nil
        let unselected = await admit(URL(string: "\(StremioServer.embedded)/\(hash)/0")!)
        check("implicit movie file zero is not a download choice", unselected.state == .failed)
        manager.cancel(id: unselected.id)
        stream.fileIdx = 2
        for (status, url, fields, valid) in [
            (200, peer, ["Content-Type": "video/mp4", "Content-Length": "8"], true),
            (206, peer, ["Content-Range": "bytes 2-7/8", "Content-Length": "6"], true),
            (206, peer, ["Content-Range": "bytes 0-7/16", "Content-Length": "8"], false),
            (206, peer, ["Content-Range": "bytes 2-7/8", "Content-Length": "3"], false),
            (200, peer, ["Content-Type": "application/json"], false),
            (200, peer, ["Content-Length": "88"], false),
            (200, otherURL, ["Content-Type": "video/mp4"], false),
            (404, peer, ["Content-Type": "text/plain"], false),
            (410, peer, ["Content-Type": "application/json"], false)
        ] {
            let transfer = await admit(peer)
            let current = manager.taskForRecord[transfer.id]!
            current.response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: fields)
            manager.urlSession(manager.foregroundSession, downloadTask: current, didFinishDownloadingTo: try bytes("response.bin"))
            await flush()
            check("peer status \(status) must prove the entire selected file, valid=\(valid)",
                  manager.store.record(id: transfer.id)?.state == (valid ? .completed : .failed) &&
                  FileManager.default.fileExists(atPath: manager.store.fileURL(for: transfer).path) == valid)
            manager.cancel(id: transfer.id)
        }

        let captured = NativeDownloadOwner()
        NodeServer.nativeDownloadPublication = UUID()
        let stale = await admit(peer, owner: captured)
        check("the original selection must still own the listener after resolution", stale.state == .failed)
        manager.cancel(id: stale.id)
        for invalid in [peer.appendingPathComponent("extra"), URL(string: peer.absoluteString + "?q=1")!,
                        URL(string: "\(StremioServer.embedded)/\(hash)/1")!,
                        URL(string: "http://127.0.0.1:45124/\(hash)/2")!] {
            let refused = await admit(invalid)
            check("reject a detached peer path, selector or address", refused.state == .failed &&
                  manager.taskForRecord[refused.id] == nil && !refused.remoteURL.contains(hash))
            manager.cancel(id: refused.id)
        }
        PlaybackSettings.torrentsDisabled = true
        let disabled = await admit(peer)
        check("disabling torrents removes local authority", disabled.state == .failed)
        manager.cancel(id: disabled.id)
        PlaybackSettings.torrentsDisabled = false
        NodeServer.nativeDownloadPublication = nil
        let unavailable = await admit(peer)
        check("no listener cannot acquire a local transfer", unavailable.state == .failed)
        manager.cancel(id: unavailable.id)
        NodeServer.nativeDownloadPublication = UUID()

        manager.maxConcurrentDownloads = 0
        let queued = await admit(peer)
        let prior = manager.foregroundSession.requests.count
        NodeServer.nativeDownloadPublication = UUID()
        manager.maxConcurrentDownloads = 2
        manager.fillAvailableSlots()
        check("queued work cannot move to a replacement listener", manager.foregroundSession.requests.count == prior &&
              manager.store.record(id: queued.id)?.state == .failed)
        manager.cancel(id: queued.id)
        let finishing = await admit(peer)
        if let task = manager.taskForRecord[finishing.id] {
            task.response = HTTPURLResponse(url: peer, statusCode: 200, httpVersion: nil, headerFields: ["Content-Length": "8"])
            manager.urlSession(manager.foregroundSession, downloadTask: task, didFinishDownloadingTo: try bytes("old-peer.bin"))
            NodeServer.nativeDownloadPublication = UUID()
            await flush()
            check("an unmounted peer cannot publish staged bytes", manager.store.record(id: finishing.id)?.state == .failed &&
                  !FileManager.default.fileExists(atPath: manager.store.fileURL(for: finishing).path))
        } else { check("live peer finalizer was exercised", false) }
        manager.cancel(id: finishing.id)
        let inflight = await admit(peer)
        let running = manager.taskForRecord[inflight.id]!
        CoreBridge.shared.generation = (CoreBridge.shared.generation ?? 0) + 1
        manager.urlSession(manager.foregroundSession, downloadTask: running, didWriteData: 1, totalBytesWritten: 1,
                           totalBytesExpectedToWrite: 100)
        await flush()
        check("retired viewer cancels a running peer before accepting progress", running.cancelled &&
              manager.store.record(id: inflight.id)?.state == .failed)
        manager.cancel(id: inflight.id)

        let location = UUID()
        MacDownloadLocations.shared.selectedLocationID = location
        MacDownloadLocations.shared.roots[location] = fixtureRoot
        let external = await admit(peer)
        let writing = manager.macExternalTasks[external.id]!
        check("external local source requires the nonredirecting peer gate", writing.transfer.admitsPeer != nil)
        NodeServer.nativeDownloadPublication = UUID()
        let reserved = await writing.transfer.reserveFile()
        check("external reservation cannot start on the next listener", !reserved &&
              manager.store.record(id: external.id)?.state == .failed)
        writing.transfer.completion(.failure(.cancelled))
        await flush()
        manager.cancel(id: external.id)
        let lateExternal = await admit(peer)
        let lateWriter = manager.macExternalTasks[lateExternal.id]!
        let reservedLive = await lateWriter.transfer.reserveFile()
        check("external dispatch opens while its publication is live", reservedLive && (lateWriter.transfer.admitsPeer?() ?? true))
        NodeServer.nativeDownloadPublication = UUID()
        check("external dispatch rechecks again after successful reservation", !(lateWriter.transfer.admitsPeer?() ?? true))
        lateWriter.transfer.completion(.failure(.cancelled))
        await flush()
        manager.cancel(id: lateExternal.id)
        MacDownloadLocations.shared.selectedLocationID = nil
        MacDownloadLocations.shared.roots[location] = nil
        for raw in ["https://cdn.invalid/file", "http://192.168.1.45:11470/\(hash)/2"] {
            let remote = await admit(URL(string: raw)!)
            check("remote debrid and LAN records retain their established transport", remote.remoteURL == raw &&
                  remote.headers == stream.requestHeaders && manager.taskForRecord[remote.id]?.request?.url?.absoluteString == raw)
            manager.cancel(id: remote.id)
        }
        let sync = VortXSyncManager.shared
        let beforeOwner = sync.launchDownloadOwner
        defer { sync.launchDownloadOwner = beforeOwner }
        for entry in ["automatic", "unreadable", "direct"] {
            for state in [DownloadState.paused, .failed, .queued, .downloading, .completed] {
                let fresh = reset()
                var legacy = row
                legacy.state = state
                legacy.remoteURL = peer.absoluteString
                legacy.headers = stream.requestHeaders
                fresh.store.upsert(legacy)
                sync.launchDownloadOwner = entry == "unreadable" ? nil : .noAccount
                if entry == "direct" { fresh.applyAccountBoundary(.noAccount) } else { fresh.settleLaunchBoundary() }
                let sanitized = fresh.store.record(id: legacy.id)!
                check("\(entry) launch forgets the detached peer before any retry",
                      !sanitized.remoteURL.contains(hash) && sanitized.headers == nil &&
                      sanitized.state == (state == .completed ? .completed : .failed))
                fresh.fillAvailableSlots()
                if state != .completed { fresh.resume(id: legacy.id) }
                let restored = fresh.store.record(id: legacy.id)!
                check("restored \(state) peer forgets the old endpoint and never contacts it",
                      restored.state == (state == .completed ? .completed : .failed) &&
                      !restored.remoteURL.contains(hash) && restored.headers == nil &&
                      fresh.foregroundSession.requests.isEmpty && fresh.retryAction(for: restored) == nil)
            }
        }
    }
    #endif
    static func main() async throws {
        _ = reset()
        #if BASELINE
        await MovieCaller().downloadStream(CoreStream(), url: mediaURL)
        #else
        await MovieCaller().downloadStream(CoreStream(), url: mediaURL, owner: NativeDownloadOwner())
        check("deliberate movie download keeps its provider permission", DebridCoordinator.shared.permitsSubmission)
        #endif
        await flush()
        check("actual movie handoff retains native operation beyond resolver", DebridCoordinator.shared.lastLease?.isClosed == false)
        check("native handoff does not send premature operation cancellation", ControlLedger.shared.count(DebridCoordinator.shared.lastOperationID!) == 0)
        #if BASELINE
        exit(failures == 0 ? 0 : 1)
        #else
        let handed = DownloadStore.shared.records[0]
        check("native queue persists a noncredential marker", handed.remoteURL == DownloadManager.nativeSourceMarker && !handed.remoteURL.contains("synthetic-operation"))
        let movieLease = DebridCoordinator.shared.lastLease!
        DownloadManager.shared.cancel(id: handed.id)
        check("movie cancellation explicitly retires transferred operation", movieLease.isClosed)
        try await peerCases()

        let manager = reset()
        var nativeStream = CoreStream()
        nativeStream.requestHeaders = ["Authorization": "Bearer must-not-persist-header", "Cookie": "must-not-persist-cookie"]
        func admit(_ lease: UsenetNodeClient.OperationLease, _ identity: PlaybackMeta = meta()) async -> DownloadRecord {
            await manager.download(stream: nativeStream, meta: identity, resolvedURL: mediaURL, sourceName: nil, qualityText: nil, nativeUsenetLease: lease, nativeOwner: NativeDownloadOwner())
        }
        let first = makeLease(); let identity = meta("duplicate"); let row = await admit(first, identity)
        let other = makeLease(); let duplicate = await admit(other, identity)
        check("duplicate closes newcomer and preserves accepted lease", duplicate.id == row.id && other.isClosed && !first.isClosed)
        _ = await admit(first, identity)
        check("duplicate identical reference cannot close accepted operation", !first.isClosed)
        check("native transfer uses process-owned foreground session", manager.recordForTask[DownloadManager.taskKey(manager.foregroundSession, manager.taskForRecord[row.id]!.taskIdentifier)] == row.id)
        check("native record and request exclude addon credential headers", row.headers == nil && manager.taskForRecord[row.id]!.request?.value(forHTTPHeaderField: "Authorization") == nil && manager.taskForRecord[row.id]!.request?.value(forHTTPHeaderField: "Cookie") == nil)
        check("native transfer takes existing background grace assertion", manager.bgTask != .invalid)
        let pausedTask = manager.taskForRecord[row.id]!
        manager.pause(id: row.id)
        check("pause retains native lease", !first.isClosed && manager.store.record(id: row.id)?.state == .paused)
        manager.resume(id: row.id)
        let resumedTask = manager.taskForRecord[row.id]!
        pausedTask.deliverPause(); await flush()
        check("late pause completion cannot pause resumed transfer", manager.store.record(id: row.id)?.state == .downloading && manager.taskForRecord[row.id] === resumedTask)
        let late = try bytes("late-native.bin")
        manager.urlSession(manager.foregroundSession, downloadTask: pausedTask, didFinishDownloadingTo: late)
        await flush()
        check("late foreground finish cannot install or close replacement", !first.isClosed && manager.taskForRecord[row.id] === resumedTask && !FileManager.default.fileExists(atPath: manager.store.fileURL(for: row).path))
        manager.urlSession(manager.foregroundSession, task: pausedTask, didCompleteWithError: NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost))
        await flush()
        check("late foreground failure cannot fail or close replacement", !first.isClosed && manager.taskForRecord[row.id] === resumedTask && manager.store.record(id: row.id)?.state == .downloading)
        manager.urlSession(manager.foregroundSession, downloadTask: resumedTask, didFinishDownloadingTo: try bytes("racing-native.bin"))
        // The delegate moved to its task-specific staging file, but has not entered MainActor yet.
        manager.pause(id: row.id); manager.resume(id: row.id)
        let finalTask = manager.taskForRecord[row.id]!
        await flush()
        check("already staged old callback cannot install over resumed task", !first.isClosed && manager.taskForRecord[row.id] === finalTask && !FileManager.default.fileExists(atPath: manager.store.fileURL(for: row).path))
        manager.urlSession(manager.foregroundSession, downloadTask: finalTask, didFinishDownloadingTo: try bytes("finished-native.bin"))
        await flush()
        check("actual success finalizer saves canonical bytes and closes lease", first.isClosed && manager.store.record(id: row.id)?.state == .completed && FileManager.default.fileExists(atPath: manager.store.fileURL(for: row).path))
        check("completion releases foreground assertion", manager.bgTask == .invalid)
        manager.cancelPending(row)
        check("a pending-row action cannot erase a newly completed file",
              manager.store.record(id: row.id)?.state == .completed)
        manager.cancel(id: row.id)

        let refusedIndexLease = makeLease()
        let refusedIndex = await admit(refusedIndexLease)
        manager.store.rejectingCompletion = refusedIndex.id
        manager.urlSession(manager.foregroundSession, downloadTask: manager.taskForRecord[refusedIndex.id]!,
                           didFinishDownloadingTo: try bytes("failed-index.bin"))
        await flush()
        check("an index error cannot expose Ready even briefly", manager.store.rejectedBeforePublication &&
              manager.store.record(id: refusedIndex.id)?.state == .failed &&
              manager.store.record(id: refusedIndex.id)?.bytesDone == 8 &&
              !manager.store.written.contains { rows in rows.contains { $0.id == refusedIndex.id && $0.state == .completed } })
        check("failed index completion still retires the transfer", refusedIndexLease.isClosed &&
              manager.taskForRecord[refusedIndex.id] == nil && manager.bgTask == .invalid)
        manager.store.rejectingCompletion = nil
        manager.cancel(id: refusedIndex.id)

        manager.maxConcurrentDownloads = 0
        let queuedLease = makeLease(); let queued = await admit(queuedLease)
        check("accepted queue retains native operation without a live task", manager.store.record(id: queued.id)?.state == .queued && manager.taskForRecord[queued.id] == nil && !queuedLease.isClosed)
        manager.pause(id: queued.id)
        check("queued pause retains native operation", !queuedLease.isClosed && manager.store.record(id: queued.id)?.state == .paused)
        manager.cancel(id: queued.id)
        check("cancelled queued operation closes explicitly", queuedLease.isClosed)
        manager.maxConcurrentDownloads = 2

        manager.insufficientStorage = true
        let refusedLease = makeLease(); let refused = await admit(refusedLease)
        check("actual storage admission refusal closes native operation", refused.state == .failed && refusedLease.isClosed)
        manager.insufficientStorage = false

        let mib: Int64 = 1_048_576
        manager.volumeFree = 300 * mib
        manager.cancel(id: refused.id)
        let archivedFile = try bytes("recoverable.mkv")
        var hiddenCopy = refused
        hiddenCopy.state = .completed
        let recoveredURL = manager.store.fileURL(for: hiddenCopy)
        try FileManager.default.moveItem(at: archivedFile, to: recoveredURL)
        manager.store.recentlyRemoved = [hiddenCopy]
        manager.discardUnrecordedFile(recoveredURL)
        check("late cleanup keeps the exact recently removed file", FileManager.default.fileExists(atPath: recoveredURL.path))
        let package = fixtureRoot.appendingPathComponent("owned.movpkg", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: false)
        hiddenCopy.hlsRelativePath = DownloadPackageSize.relativePath(for: package)
        manager.store.recentlyRemoved = [hiddenCopy]
        manager.cleanupHLSAsset(at: package, taskIdentifier: 300)
        check("late HLS cleanup protects a removed package across relaunch",
              hiddenCopy.hlsRelativePath != nil && FileManager.default.fileExists(atPath: package.path))
        manager.store.recentlyRemoved = []
        manager.cleanupHLSAsset(at: package, taskIdentifier: 301)
        check("unindexed HLS draft remains eligible for cleanup", !FileManager.default.fileExists(atPath: package.path))
        try? FileManager.default.removeItem(at: recoveredURL)
        manager.store.copyReserve = 99 * mib
        let duringExport = await admit(makeLease())
        check("a foreground copy reserves its remaining bytes before new admissions", duringExport.state == .failed)
        manager.cancel(id: duringExport.id)
        manager.store.copyReserve = 0
        let smallLease = makeLease(), extraLease = makeLease()
        let small = await admit(smallLease)
        let extra = await admit(extraLease)
        let smallTask = manager.taskForRecord[small.id]!, extraTask = manager.taskForRecord[extra.id]!
        func report(_ task: URLSessionDownloadTask, written: Int64, length: Int64) async {
            manager.urlSession(manager.foregroundSession, downloadTask: task, didWriteData: 1,
                               totalBytesWritten: written, totalBytesExpectedToWrite: length)
            await flush()
        }
        await report(smallTask, written: 1, length: 60 * mib)
        await report(extraTask, written: 1, length: 60 * mib)
        check("two first lengths cannot spend the same reserve", !smallTask.cancelled && !smallLease.isClosed
              && extraTask.cancelled && extraLease.isClosed && manager.store.record(id: extra.id)?.state == .failed)
        await report(smallTask, written: 2, length: 120 * mib)
        check("a larger response bypasses progress throttling and closes only its owner",
              smallTask.cancelled && smallLease.isClosed && manager.store.record(id: small.id)?.state == .failed)
        manager.cancel(id: small.id); manager.cancel(id: extra.id)
        let unknownLease = makeLease(), unknown = await admit(unknownLease)
        let unknownTask = manager.taskForRecord[unknown.id]!
        await report(unknownTask, written: 1, length: -1)
        manager.volumeFree = 201 * mib
        await report(unknownTask, written: 9 * mib, length: -1)
        check("unknown bodies must keep room for the next progress interval",
              unknownTask.cancelled && unknownLease.isClosed && manager.store.record(id: unknown.id)?.state == .failed)
        manager.cancel(id: unknown.id)
        manager.volumeFree = 300 * mib
        for token in [Data(), Data([42])] {
            manager.maxConcurrentDownloads = 0
            let admission = await admit(makeLease())
            manager.store.update(id: admission.id) { $0.bytesDone = 50 * mib; $0.bytesTotal = 120 * mib }
            manager.resumeData[admission.id] = token
            manager.maxConcurrentDownloads = 2
            manager.fillAvailableSlots()
            check("only nonempty resume data can claim a saved prefix",
                  manager.store.record(id: admission.id)?.state == (token.isEmpty ? .failed : .downloading))
            manager.cancel(id: admission.id)
        }
        manager.volumeFree = .max
        let networkLease = makeLease(); let network = await admit(networkLease)
        let privateURL = URL(string: "http://127.0.0.1:11470/nzb/stream?key=must-not-export")!
        let privateError = NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost, userInfo: [
            NSURLErrorFailingURLErrorKey: privateURL, "NSErrorFailingURLStringKey": privateURL.absoluteString,
            NSLocalizedDescriptionKey: "failed \(privateURL)", NSFilePathErrorKey: privateURL.absoluteString,
            NSURLSessionDownloadTaskResumeData: Data(privateURL.absoluteString.utf8)])
        manager.urlSession(manager.foregroundSession, task: manager.taskForRecord[network.id]!, didCompleteWithError: privateError)
        await flush()
        check("actual transfer failure closes operation", networkLease.isClosed && manager.store.record(id: network.id)?.state == .failed)
        check("native error URL capabilities stay out of logs and index", !LogLedger.shared.text.contains("must-not-export") && !(manager.store.record(id: network.id)?.errorText?.contains("must-not-export") ?? true))
        let saveLease = makeLease(); let save = await admit(saveLease)
        manager.urlSession(manager.foregroundSession, downloadTask: manager.taskForRecord[save.id]!, didFinishDownloadingTo: fixtureRoot.appendingPathComponent("absent-synthetic.bin"))
        await flush()
        check("actual save failure closes operation", saveLease.isClosed && manager.store.record(id: save.id)?.state == .failed)

        let retiredOwner = Owner(); retiredOwner.retire()
        let staleLease = makeLease(owner: retiredOwner); let stale = await admit(staleLease)
        check("already retired owner cannot enter transfer", stale.state == .failed && staleLease.isClosed && manager.taskForRecord[stale.id] == nil)
        let owner = Owner(); let ownedLease = makeLease(owner: owner, monitor: true); let owned = await admit(ownedLease)
        let ownedTask = manager.taskForRecord[owned.id]!
        owner.retire(); try? await Task.sleep(for: .milliseconds(150)); await flush()
        check("owner retirement fails and cancels exact active native task", ownedLease.isClosed && ownedTask.cancelled && manager.store.record(id: owned.id)?.state == .failed)
        let pausedOwner = Owner(); let pausedLease = makeLease(owner: pausedOwner, monitor: true); let paused = await admit(pausedLease)
        let ownerPausedTask = manager.taskForRecord[paused.id]!
        manager.pause(id: paused.id); pausedOwner.retire(); try? await Task.sleep(for: .milliseconds(150)); await flush()
        ownerPausedTask.deliverPause(); await flush()
        check("owner retirement also fails paused native row", pausedLease.isClosed && manager.store.record(id: paused.id)?.state == .failed)
        manager.maxConcurrentDownloads = 0
        let queuedOwner = Owner(); let retiringQueue = makeLease(owner: queuedOwner, monitor: true); let retiring = await admit(retiringQueue)
        queuedOwner.retire(); try? await Task.sleep(for: .milliseconds(150)); await flush()
        check("owner retirement also fails queued native row", retiringQueue.isClosed && manager.store.record(id: retiring.id)?.state == .failed)
        manager.maxConcurrentDownloads = 2

        let active = makeLease(); let activeRow = await admit(active)
        let prewarm = makeLease(); prewarm.close(); await flush()
        check("independent prewarm disposal preserves download operation", !active.isClosed && manager.store.record(id: activeRow.id)?.state == .downloading)
        manager.cancel(id: activeRow.id)
        // The in-memory cancellation arrives on a separate task. Wait for its first delivery,
        // then flush once more so a duplicate delivery would still fail the exact count.
        for _ in 0..<50 where ControlLedger.shared.count(active.id) == 0 { await flush() }
        await flush()
        check("exact native operation cancellation is sent once", ControlLedger.shared.count(active.id) == 1)
        let ownerCapture = NativeDownloadOwner()
        CoreBridge.shared.generation = (CoreBridge.shared.generation ?? 0) + 1
        check("captured caller cannot use successor native authority", !ownerCapture.allows(CoreStream()))
        let resolvedBefore = DebridCoordinator.shared.lastOperationID
        await MovieCaller().downloadStream(CoreStream(), url: mediaURL, owner: ownerCapture)
        check("actual delayed movie caller rejects owner before resolver entry", DebridCoordinator.shared.lastOperationID == resolvedBefore)

        let staleView = reset()
        var plainMovie = CoreStream()
        plainMovie.isUsenet = false
        await MovieCaller().downloadStream(plainMovie, url: URL(string: "https://invalid.example/title.mp4")!,
                                           owner: ownerCapture)
        check("a stale movie review cannot start a direct transfer for a new viewer on the same account",
              staleView.store.records.isEmpty)

        let mac = reset()
        let locationA = UUID(), locationB = UUID()
        let driveA = fixtureRoot.appendingPathComponent("drive-A", isDirectory: true)
        let driveB = fixtureRoot.appendingPathComponent("drive-B", isDirectory: true)
        for folder in [driveA, driveB] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
        MacDownloadLocations.shared.roots = [locationA: driveA, locationB: driveB]
        MacDownloadLocations.shared.selectedLocationID = locationA
        let external = await mac.download(stream: CoreStream(), meta: meta(), resolvedURL: mediaURL,
                                          sourceName: nil, qualityText: nil, nativeOwner: NativeDownloadOwner())
        let oldAttempt = mac.macExternalTasks[external.id]!
        let reservedFirst = await oldAttempt.transfer.reserveFile()
        check("external row freezes the chosen drive and bypasses the OS temp download task",
              external.macDownloadLocationID == locationA && mac.taskForRecord[external.id] == nil &&
              reservedFirst && mac.store.record(id: external.id)?.macDownloadStagedFileID == 1)
        mac.volumeFree = 300 * mib
        check("selected drive refuses a length before reading the body", !oldAttempt.transfer.reserveLength(150 * mib))
        check("selected drive publishes the actual admitted length", oldAttempt.transfer.reserveLength(60 * mib)
              && mac.store.record(id: external.id)?.bytesTotal == 60 * mib)
        mac.volumeFree = .max
        mac.pause(id: external.id)
        check("cancelled selected-drive attempt cannot announce another length", !oldAttempt.transfer.reserveLength(1))
        MacDownloadLocations.shared.selectedLocationID = locationB
        mac.resume(id: external.id)
        check("resume waits for the old direct writer to close", mac.macExternalTasks[external.id]?.attempt == oldAttempt.attempt
              && mac.store.record(id: external.id)?.state == .queued)
        oldAttempt.transfer.completion(.success(.init(bytes: 8)))
        await flush()
        let finalAttempt = mac.macExternalTasks[external.id]!
        let finalFile = driveA.appendingPathComponent(external.macDownloadFilename(for: finalAttempt.attempt)!)
        check("stale completion does not install over a resumed transfer",
              finalAttempt.attempt != oldAttempt.attempt && !FileManager.default.fileExists(atPath: finalFile.path))
        let reservedFinal = await finalAttempt.transfer.reserveFile()
        check("latest attempt durably reserves the exact filename before reading", reservedFinal)
        finalAttempt.transfer.completion(.success(.init(bytes: 9)))
        await flush()
        check("final completion stays on the original drive after the default changes",
              mac.store.record(id: external.id)?.state == .completed &&
              (try? Data(contentsOf: finalFile).count) == 9)
        var previousCompletion = mac.store.record(id: external.id)!
        previousCompletion.macDownloadAttemptID = nil
        check("previous completed Mac records keep their verified original filename",
              previousCompletion.macDownloadFilename == previousCompletion.localFilename)

        for sealed in [false, true] {
            mac.volumeFree = 211 * mib
            let body = await mac.download(stream: CoreStream(), meta: meta(), resolvedURL: mediaURL,
                                          sourceName: nil, qualityText: nil, nativeOwner: NativeDownloadOwner())
            let writer = mac.macExternalTasks[body.id]!.transfer
            let admitted = await writer.reserveFile()
            check("selected drive admits an unknown body with one window free", admitted && writer.reserveLength(0))
            mac.volumeFree = 204 * mib
            writer.progress(7 * mib, sealed ? 7 * mib : 0)
            await flush()
            writer.completion(.success(.init(bytes: 7 * mib)))
            await flush()
            check("unknown bodies pause on growth but need no further space after sealing",
                  mac.store.record(id: body.id)?.state == (sealed ? .completed : .paused))
            mac.cancel(id: body.id)
        }
        mac.volumeFree = .max
        let removed = await mac.download(stream: CoreStream(), meta: meta(), resolvedURL: mediaURL,
                                         sourceName: nil, qualityText: nil, nativeOwner: NativeDownloadOwner())
        let pendingRemoval = mac.macExternalTasks[removed.id]!
        mac.cancel(id: removed.id)
        check("cancel retains attempt and slot until the writer acknowledges closure",
              mac.store.record(id: removed.id)?.macDownloadAttemptID == pendingRemoval.attempt &&
              mac.macExternalTasks[removed.id]?.removeWhenClosed == true)
        pendingRemoval.transfer.completion(.failure(.cancelled))
        await flush()
        check("cancel removes only after the exact writer closes",
              mac.store.record(id: removed.id) == nil && mac.macExternalTasks[removed.id] == nil)

        MacDownloadLocations.shared.roots[locationB] = nil
        let disconnected = await mac.download(stream: CoreStream(), meta: meta(), resolvedURL: mediaURL,
                                              sourceName: nil, qualityText: nil, nativeOwner: NativeDownloadOwner())
        check("disconnected location pauses without falling back to the Mac disk",
              mac.store.record(id: disconnected.id)?.state == .paused &&
              mac.macExternalTasks[disconnected.id] == nil && mac.taskForRecord[disconnected.id] == nil)
        MacDownloadLocations.shared.roots[locationB] = driveB
        mac.resume(id: disconnected.id)
        mac.macExternalTasks[disconnected.id]!.transfer.completion(.failure(.network))
        await flush()
        check("external source failure reaches the existing retry state",
              mac.store.record(id: disconnected.id)?.state == .failed)
        MacDownloadLocations.shared.selectedLocationID = nil
        let retiredCallerLease = makeLease()
        let retiredCaller = await manager.download(stream: CoreStream(), meta: meta(), resolvedURL: mediaURL, sourceName: nil, qualityText: nil, nativeUsenetLease: retiredCallerLease, nativeOwner: ownerCapture)
        check("manager synchronously rejects original caller even if lease monitor has not closed", retiredCaller.state == .failed && retiredCallerLease.isClosed)
        let boundOwner = NativeDownloadOwner()
        let nextGeneration = (CoreBridge.shared.generation ?? 0) + 1
        CoreBridge.shared.generation = nil
        check("detaching the native account retires captured authority", !boundOwner.isCurrent)
        let unboundOwner = NativeDownloadOwner()
        CoreBridge.shared.generation = nextGeneration
        check("an unbound request cannot acquire successor account authority", !unboundOwner.isCurrent && !boundOwner.isCurrent)
        var direct = CoreStream(); direct.isUsenet = false
        direct.requestHeaders = ["Authorization": "ordinary-direct-header"]
        check("native owner gate leaves ordinary direct download unchanged", ownerCapture.allows(direct))
        do {
            let meta = PlaybackMeta(libraryId: "series", videoId: "series:1:2", type: "series",
                name: "Future", poster: nil, season: 1, episode: 2)
            let owner = NativeDownloadOwner()
            let url = URL(string: "https://invalid.example/second.mp4")!
            var row = DownloadRecord(contentId: meta.libraryId, videoId: meta.videoId, type: meta.type,
                name: meta.name, poster: nil, season: 1, episode: 2, sourceName: nil, qualityText: nil,
                isTorrent: false, headers: direct.requestHeaders, remoteURL: url.absoluteString,
                localFilename: UUID().uuidString + ".mp4", state: .paused)
            if let account = owner.accountID { row.ownerAccountID = account } else { row.queuedSignedOut = true }
            manager.store.upsert(row)
            let requests = manager.foregroundSession.requests.count + manager.backgroundSession.requests.count
            manager.store.rejectingRelease = row.id
            let held = await manager.download(stream: direct, meta: meta, resolvedURL: url,
                sourceName: nil, qualityText: nil, nativeOwner: owner, episodeReleaseDate: .distantFuture)
            check("a failed date write cannot resume the earlier undated row", held.state == .failed &&
                held.remoteURL.isEmpty && held.headers == nil && manager.store.record(id: row.id)?.state == .paused &&
                manager.store.record(id: row.id)?.episodeReleaseDate == nil &&
                manager.foregroundSession.requests.count + manager.backgroundSession.requests.count == requests)
            manager.store.rejectingRelease = nil
            let reselected = await manager.download(stream: direct, meta: meta, resolvedURL: url,
                sourceName: nil, qualityText: nil, nativeOwner: owner, episodeReleaseDate: .distantFuture)
            check("a resumed row retains later evidence", reselected.id == row.id && reselected.episodeReleaseDate == .distantFuture)
            manager.cancel(id: row.id)
        }
        let localPlayback = URL(string: "http://127.0.0.1:19001/jellyfin/test-route")!
        var personal = direct
        personal.mediaServerPlaybackURL = localPlayback
        check("server playback is not download authority", !ownerCapture.allows(personal))
        for (candidate, url) in [(personal, localPlayback), (direct, localPlayback),
                                 (personal, URL(string: "https://invalid.example/ordinary.mp4")!)] {
            let count = manager.foregroundSession.requests.count + manager.backgroundSession.requests.count
            let refused = await manager.download(stream: candidate, meta: meta(), resolvedURL: url,
                sourceName: nil, qualityText: nil, nativeOwner: NativeDownloadOwner())
            check("no personal route, row, or automatic download from a playback grant",
                  refused.state == .failed && manager.store.record(id: refused.id) == nil &&
                  manager.foregroundSession.requests.count + manager.backgroundSession.requests.count == count)
            if manager.store.record(id: refused.id) != nil { manager.cancel(id: refused.id) }
        }
        for hls in [false, true] {
            for downloading in [false, true] {
                for playbackOnly in [false, true] {
                    let candidate = HLSBackgroundRecoveryPolicy.Candidate(
                        id: "fixture", taskIdentifier: 1, isHLS: hls, isTorrent: false,
                        playbackOnly: playbackOnly, downloading: downloading)
                    check("byte and HLS recovery require both a running transfer and offline authority",
                          HLSBackgroundRecoveryPolicy.accepts(candidate, for: hls ? .hlsAsset : .byteBackground)
                              == (downloading && !playbackOnly))
                }
            }
        }
        check("unrelated signed download is still allowed",
              !NativeDownloadOwner.isPersonalFile("https://invalid.example/file.mp4?api_key=unrelated"))
        for path in ["/prefix/Videos/id/stream?static=true&api_key=old", "/Videos/id/stream?ApiKey=new&Static=True",
                     "/library/parts/123/file.mkv?X-Plex-Token=old"] {
            let count = manager.foregroundSession.requests.count + manager.backgroundSession.requests.count
            let rowID = UUID()
            var paused = DownloadRecord(id: rowID, contentId: "fixture", videoId: "fixture", type: "movie", name: "Fixture",
                                        poster: nil, season: nil, episode: nil, sourceName: nil, qualityText: nil,
                                        isTorrent: false, headers: nil, remoteURL: "https://invalid.example" + path,
                                        localFilename: rowID.uuidString + ".mp4")
            if let account = NativeDownloadOwner().accountID { paused.ownerAccountID = account }
            else { paused.queuedSignedOut = true }
            paused.state = .paused
            manager.store.upsert(paused)
            var signed = paused
            signed.remoteURL = "https://invalid.example/file.mp4?api_key=unrelated"
            check("a paused ordinary signed file can still start", manager.retryAction(for: signed) == .start)
            check("a paused personal server file cannot offer a start", manager.retryAction(for: paused) == nil)
            manager.resume(id: paused.id)
            signed.state = .failed
            check("a failed ordinary signed file can still retry", manager.retryAction(for: signed) == .retry)
            if let failed = manager.store.record(id: paused.id) {
                check("a failed personal server file cannot offer a retry", manager.retryAction(for: failed) == nil)
            }
            check("legacy personal row cannot resume on a playback grant",
                  manager.store.record(id: paused.id)?.state == .failed &&
                  manager.foregroundSession.requests.count + manager.backgroundSession.requests.count == count)
            let staleTask = URLSessionDownloadTask(id: 8675309)
            staleTask.taskDescription = paused.localFilename
            paused.state = .downloading
            paused.taskIdentifier = staleTask.taskIdentifier
            manager.store.upsert(paused)
            check("a legacy server callback cannot credit a completed download by filename",
                  manager.recoverRecordID(for: staleTask, on: manager.backgroundSession, filename: paused.localFilename) == nil)
            check("a legacy server task cannot be recovered by identifier or filename",
                  manager.reconnectRecordID(for: staleTask, filename: nil) == nil &&
                  manager.reconnectRecordID(for: URLSessionDownloadTask(id: 8675310), filename: paused.localFilename) == nil)
            let destination = manager.store.fileURL(for: paused)
            func deliverLegacyCompletion() async throws {
                manager.urlSession(manager.backgroundSession, downloadTask: staleTask,
                                   didFinishDownloadingTo: try bytes("legacy-" + rowID.uuidString + ".bin"))
                await flush()
            }
            try await deliverLegacyCompletion()
            check("a legacy completion before reconciliation cannot install bytes even without its original request",
                  !FileManager.default.fileExists(atPath: destination.path) &&
                  manager.store.record(id: paused.id)?.state == .downloading)
            try? FileManager.default.removeItem(at: destination)
            manager.reconcileByteTasks([staleTask])
            check("reconciliation cancels an old server task and leaves no adopted mapping",
                  staleTask.cancelled && manager.taskForRecord[paused.id] == nil &&
                  manager.store.record(id: paused.id)?.state == .paused)
            try await deliverLegacyCompletion()
            check("a late legacy completion cannot install bytes after reconciliation paused the record",
                  !FileManager.default.fileExists(atPath: destination.path) &&
                  manager.store.record(id: paused.id)?.state == .paused)
            let preserved = Data([0, 0, 0, 24, 102, 116, 121, 112, 99])
            try preserved.write(to: destination)
            paused.state = .completed
            manager.store.upsert(paused)
            try await deliverLegacyCompletion()
            check("an existing completed server file is untouched by an unidentified late callback",
                  (try? Data(contentsOf: destination)) == preserved && manager.store.record(id: paused.id)?.state == .completed)
            paused.remoteURL = "https://invalid.example/file.mp4?api_key=unrelated"
            manager.store.upsert(paused)
            try preserved.write(to: destination)
            try await deliverLegacyCompletion()
            check("an ordinary completed file is never replaced by a duplicate relaunch callback",
                  (try? Data(contentsOf: destination)) == preserved && manager.store.record(id: paused.id)?.state == .completed)
            paused.state = .failed
            paused.taskIdentifier = nil
            manager.store.upsert(paused)
            try await deliverLegacyCompletion()
            check("a late background finish cannot revive a failed storage admission",
                  manager.store.record(id: paused.id)?.state == .failed && (try? Data(contentsOf: destination)) == preserved)
            paused.state = .downloading
            paused.taskIdentifier = staleTask.taskIdentifier + 1
            manager.store.upsert(paused)
            try preserved.write(to: destination)
            try await deliverLegacyCompletion()
            check("a stale callback cannot overwrite a successor with the same filename",
                  (try? Data(contentsOf: destination)) == preserved &&
                  manager.store.record(id: paused.id)?.state == .downloading)
            staleTask.request = URLRequest(url: URL(string: "https://invalid.example" + path)!)
            paused.taskIdentifier = nil
            manager.store.upsert(paused)
            try preserved.write(to: destination)
            try await deliverLegacyCompletion()
            check("a known playback-only request cannot complete a different record by filename",
                  (try? Data(contentsOf: destination)) == preserved &&
                  manager.store.record(id: paused.id)?.state == .downloading)
            try FileManager.default.removeItem(at: destination)
            staleTask.request = URLRequest(url: URL(string: paused.remoteURL)!)
            try await deliverLegacyCompletion()
            check("an unreported length uses the installed file size after relaunch",
                  manager.store.record(id: paused.id)?.bytesDone == 8 && manager.store.record(id: paused.id)?.bytesTotal == 8)
            check("ordinary signed background completion still installs its own bytes after relaunch",
                  (try? Data(contentsOf: destination)) == Data([0, 0, 0, 24, 102, 116, 121, 112]) &&
                  manager.store.record(id: paused.id)?.state == .completed)
            let names = try FileManager.default.contentsOfDirectory(atPath: fixtureRoot.path)
            check("background finalisation removes its temporary files on refusal and success",
                  !names.contains { $0.hasPrefix(".recovered-") })
            manager.cancel(id: paused.id)
        }
        let staleReplacement = await manager.download(stream: direct, meta: meta(), resolvedURL: URL(string: "https://invalid.example/replacement.mp4")!, sourceName: nil, qualityText: nil, nativeOwner: ownerCapture, requiresNativeOwner: true)
        check("retired native-origin retry cannot start a cloud/direct replacement", staleReplacement.state == .failed && manager.taskForRecord[staleReplacement.id] == nil)

        let nativeLease = makeLease(); let native = await admit(nativeLease)
        let http = await manager.download(stream: direct, meta: meta(), resolvedURL: URL(string: "https://invalid.example/file.mp4")!, sourceName: nil, qualityText: nil, nativeOwner: NativeDownloadOwner())
        let httpTask = manager.taskForRecord[http.id]!
        check("ordinary direct download retains required headers", http.headers?["Authorization"] == "ordinary-direct-header" && httpTask.request?.value(forHTTPHeaderField: "Authorization") == "ordinary-direct-header")
        // Explicitly use an equal ID in another session, matching the genuine per-session numbering.
        manager.recordForTask[DownloadManager.taskKey(manager.backgroundSession, manager.taskForRecord[native.id]!.taskIdentifier)] = http.id
        manager.cancel(id: native.id)
        check("native cleanup preserves another session's equal task id", manager.recordForTask.values.contains(http.id) && !httpTask.cancelled)
        manager.recordForTask.removeAll(); manager.taskForRecord.removeAll()
        let recovered = manager.recoverRecordID(for: httpTask, on: manager.backgroundSession, filename: http.localFilename)
        check("ordinary background completion still recovers persisted filename", recovered == http.id)
        check("ordinary background task remains eligible for adoption by identifier and filename",
              manager.reconnectRecordID(for: httpTask, filename: nil) == http.id &&
              manager.reconnectRecordID(for: URLSessionDownloadTask(id: 8675310), filename: http.localFilename) == http.id)

        manager.resume(id: retiring.id)
        check("cold native resume requires source reselection", manager.store.record(id: retiring.id)?.state == .failed && manager.taskForRecord[retiring.id] == nil)
        let serialized = String(decoding: try JSONEncoder().encode(manager.store.records), as: UTF8.self)
        check("serialized metadata contains neither native operation id, URL token nor addon credentials", !serialized.contains(active.id) && !serialized.contains("synthetic-operation") && !serialized.contains("must-not-persist"))

        // Account boundary: a download belongs to the account that queued it.
        func queue(_ boundary: DownloadManager, _ name: String) async -> DownloadRecord {
            await boundary.download(stream: direct, meta: meta(), resolvedURL: URL(string: "https://invalid.example/\(name).mp4")!, sourceName: nil, qualityText: nil,
                                    nativeOwner: NativeDownloadOwner())
        }
        func accountID(_ account: UUID) -> String { account.uuidString.lowercased() }
        let accountA = UUID(), accountB = UUID()
        func asked(_ boundary: DownloadManager) -> Int { boundary.foregroundSession.requests.count + boundary.backgroundSession.requests.count }
        func requested(_ boundary: DownloadManager, after count: Int = 0) -> [String] {
            (boundary.foregroundSession.requests + boundary.backgroundSession.requests).dropFirst(count).compactMap { $0.url?.lastPathComponent }
        }
        func finish(_ boundary: DownloadManager, _ record: DownloadRecord) throws {
            boundary.taskForRecord[record.id]?.cancel(); boundary.taskForRecord[record.id] = nil
            try Data([0, 0, 0, 24, 102, 116, 121, 112]).write(to: boundary.store.fileURL(for: record))
            boundary.store.update(id: record.id) { $0.state = .completed }
        }
        // Who queued a record, as the index stores it: an account, the signed-out device (marked when it is
        // queued), or nobody, for a record a build that recorded no owners wrote.
        func encoded(_ record: DownloadRecord) throws -> [String: Any] {
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any] ?? [:]
        }
        func legacy(_ record: DownloadRecord) throws -> DownloadRecord {
            var fields = try encoded(record)
            fields["ownerAccountID"] = nil; fields["queuedSignedOut"] = nil; fields["ownerUnknown"] = nil
            return try JSONDecoder().decode(DownloadRecord.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        func held(_ boundary: DownloadManager, _ record: DownloadRecord) throws -> Bool {
            guard let stored = boundary.store.record(id: record.id) else { return false }
            return try encoded(stored)["heldForOwner"] as? Bool == true
        }
        var boundary = reset()
        let guest = await queue(boundary, "guest")
        check("a signed-out device queues a download with no owner", guest.ownerAccountID == nil)
        check("trip review captures the original viewer at admission",
              guest.originProfileID == ProfileStore.shared.activeID && guest.originViewerStamp == "fixture-viewer")
        VortXSyncManager.shared.sign(in: accountA)
        // The launch or the adoption that put the account here named it as the owner of the device.
        boundary = reset(); boundary.maxConcurrentDownloads = 1; boundary.applyAccountBoundary(.account(accountID(accountA)))
        let running = await queue(boundary, "running"), waiting = await queue(boundary, "waiting"), last = await queue(boundary, "last")
        let viewerPaused = await queue(boundary, "viewer-paused"); boundary.pause(id: viewerPaused.id)
        let kept = await queue(boundary, "kept"); try finish(boundary, kept)
        let nativeKept = await queue(boundary, "native-kept"); try finish(boundary, nativeKept)
        boundary.store.update(id: nativeKept.id) { $0.headers = nil; $0.remoteURL = DownloadManager.nativeSourceMarker }
        check("a signed-in account's download records that account", [running, waiting, last, kept].allSatisfy { $0.ownerAccountID == accountID(accountA) })
        let runningTask = boundary.taskForRecord[running.id]
        check("one transfer runs and the rest wait", runningTask?.started == true && boundary.taskForRecord[waiting.id] == nil && boundary.taskForRecord[last.id] == nil)
        let askedBefore = asked(boundary)
        // The published sign-out: the credential owner is the signed-out device before the boundary runs.
        VortXSyncManager.shared.sign(in: nil)
        boundary.applyAccountBoundary(.signedOut)
        let departing = [(running, "running.mp4"), (waiting, "waiting.mp4"), (last, "last.mp4")]
        check("sign-out keeps every running or waiting transfer of the account, with its address and headers",
              departing.allSatisfy { record, file in
                  let after = boundary.store.record(id: record.id)
                  return after?.remoteURL == "https://invalid.example/\(file)" && after?.headers?["Authorization"] == "ordinary-direct-header"
              })
        check("sign-out stops each of them and holds it for the account that queued it",
              try departing.allSatisfy { record, _ in try boundary.store.record(id: record.id)?.state == .paused && held(boundary, record) }
                && runningTask?.cancelled == true && boundary.taskForRecord.isEmpty)
        check("a slot freed at sign-out never starts another departing transfer", asked(boundary) == askedBefore)
        check("a transfer the viewer paused stays paused and is not held",
              try boundary.store.record(id: viewerPaused.id)?.state == .paused && !held(boundary, viewerPaused))
        let keptAfter = boundary.store.record(id: kept.id)
        check("a finished download stays on the device with its file",
              keptAfter?.state == .completed && FileManager.default.fileExists(atPath: boundary.store.fileURL(for: kept).path))
        check("a finished download forgets its address and headers", keptAfter?.headers == nil && keptAfter?.remoteURL == "")
        check("a finished native download keeps only its reselect marker", boundary.store.record(id: nativeKept.id)?.remoteURL == DownloadManager.nativeSourceMarker)
        for marker in ["vortx-native-peer:reselect-required", "vortx-offline://server"] {
            boundary.store.update(id: nativeKept.id) {
                $0.remoteURL = marker
                $0.headers = ["Referer": "private-fixture"]
            }
            boundary.applyAccountBoundary(.signedOut)
            let saved = boundary.store.record(id: nativeKept.id)
            check("sign-out strips headers without reclassifying a protected copy",
                  saved?.remoteURL == marker && saved?.headers == nil)
        }
        check("nothing was running outside this process, so no reconnection is asked for", boundary.reconnections == 0)
        // While nobody is signed in, nothing of the account's starts again.
        for record in [running, waiting, viewerPaused] { boundary.resume(id: record.id) }
        check("while the account is signed out its transfers cannot be resumed and nothing requests their address",
              [running, waiting, viewerPaused].allSatisfy { boundary.store.record(id: $0.id)?.state == .paused } && asked(boundary) == askedBefore)
        let guestWhileOut = await queue(boundary, "guest-while-out")
        check("the signed-out device still downloads for itself", boundary.taskForRecord[guestWhileOut.id]?.started == true)
        // The same account signs in again.
        boundary.maxConcurrentDownloads = 4
        let askedBeforeReturn = asked(boundary)
        VortXSyncManager.shared.sign(in: accountA)
        boundary.applyAccountBoundary(.account(accountID(accountA)))
        check("the same account signing in again restarts what its sign-out held, from the same address and headers",
              departing.allSatisfy { record, file in
                  boundary.taskForRecord[record.id]?.started == true
                      && boundary.taskForRecord[record.id]?.request?.url?.lastPathComponent == file
                      && boundary.taskForRecord[record.id]?.request?.value(forHTTPHeaderField: "Authorization") == "ordinary-direct-header"
              } && Set(requested(boundary, after: askedBeforeReturn)) == ["running.mp4", "waiting.mp4", "last.mp4"])
        check("restarted transfers are no longer held, and the one the viewer paused stays paused for its account",
              try departing.allSatisfy { record, _ in try !held(boundary, record) }
                && boundary.store.record(id: viewerPaused.id)?.state == .paused && boundary.store.record(id: viewerPaused.id)?.ownerAccountID == accountID(accountA))
        check("the signed-out device's transfer becomes the returning account's",
              boundary.store.record(id: guestWhileOut.id)?.ownerAccountID == accountID(accountA))
        boundary.maxConcurrentDownloads = 5
        boundary.resume(id: viewerPaused.id)
        check("the account resumes the transfer it paused itself", boundary.taskForRecord[viewerPaused.id]?.started == true)

        // Another account signing in after the sign-out ends what that sign-out held.
        VortXSyncManager.shared.sign(in: accountA)
        let handedOver = reset(); handedOver.maxConcurrentDownloads = 1; handedOver.applyAccountBoundary(.account(accountID(accountA)))
        let heldRunning = await queue(handedOver, "held-running"), heldWaiting = await queue(handedOver, "held-waiting")
        let heldPaused = await queue(handedOver, "held-paused"); handedOver.pause(id: heldPaused.id)
        VortXSyncManager.shared.sign(in: nil)
        handedOver.applyAccountBoundary(.signedOut)
        let askedAtSignOut = asked(handedOver)
        VortXSyncManager.shared.sign(in: accountB)
        handedOver.maxConcurrentDownloads = 4
        handedOver.applyAccountBoundary(.account(accountID(accountB)))
        check("another account signing in after a sign-out ends every transfer the previous account left unfinished",
              [heldRunning, heldWaiting, heldPaused].allSatisfy { handedOver.store.record(id: $0.id) == nil })
        check("no request carries a departed account's address after its sign-out", asked(handedOver) == askedAtSignOut)

        // A boundary that changes many records writes the index once for each kind of change, not once per record.
        VortXSyncManager.shared.sign(in: nil)
        let many = reset(); many.maxConcurrentDownloads = 0
        many.applyAccountBoundary(.signedOut)
        var guestQueue: [DownloadRecord] = []
        for index in 0..<6 { guestQueue.append(await queue(many, "many-guest-\(index)")) }
        VortXSyncManager.shared.sign(in: accountA)
        let writesBeforeClaim = many.store.indexWrites
        many.applyAccountBoundary(.account(accountID(accountA)))
        check("an account taking six transfers the signed-out device queued writes the index once",
              many.store.indexWrites - writesBeforeClaim == 1
                && guestQueue.allSatisfy { many.store.record(id: $0.id)?.ownerAccountID == accountID(accountA) })
        check("adopting an in-flight transfer grants no new viewer a trip or cleanup authorization",
              guestQueue.allSatisfy { many.store.record(id: $0.id)?.originProfileID == nil &&
                  many.store.record(id: $0.id)?.originViewerStamp == nil })
        for record in guestQueue {
            many.store.update(id: record.id) { $0.state = .completed; $0.headers = ["Authorization": "ordinary-direct-header"] }
        }
        VortXSyncManager.shared.sign(in: nil)
        let writesBeforeSignOut = many.store.indexWrites
        many.applyAccountBoundary(.signedOut)
        check("a sign-out that forgets the address of six finished downloads writes the index once",
              many.store.indexWrites - writesBeforeSignOut == 1
                && guestQueue.allSatisfy { many.store.record(id: $0.id)?.headers == nil && many.store.record(id: $0.id)?.remoteURL == "" })

        // Another account replacing the signed-in one in place.
        VortXSyncManager.shared.sign(in: accountA)
        boundary = reset(); boundary.maxConcurrentDownloads = 1; boundary.applyAccountBoundary(.account(accountID(accountA)))
        let previous = await queue(boundary, "previous"), previousWaiting = await queue(boundary, "previous-waiting")
        VortXSyncManager.shared.sign(in: nil)
        let unowned = await queue(boundary, "unowned")
        VortXSyncManager.shared.sign(in: accountB)
        let own = await queue(boundary, "own")
        let previousTask = boundary.taskForRecord[previous.id]
        boundary.applyAccountBoundary(.account(accountID(accountB)))
        check("another account taking the device removes the previous account's unfinished transfers",
              boundary.store.record(id: previous.id) == nil && boundary.store.record(id: previousWaiting.id) == nil && previousTask?.cancelled == true)
        check("the adopting account keeps its own transfer with its address and headers",
              boundary.store.record(id: own.id)?.remoteURL == "https://invalid.example/own.mp4" && boundary.store.record(id: own.id)?.headers?["Authorization"] == "ordinary-direct-header")
        check("a transfer the signed-out device queued becomes the adopting account's",
              boundary.store.record(id: unowned.id)?.ownerAccountID == accountID(accountB) && boundary.store.record(id: unowned.id)?.remoteURL == "https://invalid.example/unowned.mp4")
        check("no request carries a removed transfer's address after the boundary",
              !(boundary.foregroundSession.requests + boundary.backgroundSession.requests).dropFirst(1).contains { $0.url?.lastPathComponent.hasPrefix("previous") == true })
        boundary.applyAccountBoundary(.account(accountID(accountB)))
        check("the same account arriving again changes nothing", boundary.store.records.map(\.id) == [unowned.id, own.id] || Set(boundary.store.records.map(\.id)) == [unowned.id, own.id])

        // A launch with no saved account: a sign-out whose publication never ran before the app quit.
        let beforeQuit = reset(); beforeQuit.maxConcurrentDownloads = 0
        let orphaned = await queue(beforeQuit, "orphaned")
        VortXSyncManager.shared.sign(in: nil)
        let guestQueued = await queue(beforeQuit, "guest-queued")
        beforeQuit.store.update(id: orphaned.id) { $0.state = .downloading }
        let savedBeforeQuit = beforeQuit.store.records
        VortXSyncManager.shared.launchDownloadOwner = .noAccount
        boundary = reset(); boundary.maxConcurrentDownloads = 0; boundary.store.records = savedBeforeQuit
        boundary.settleLaunchBoundary()
        check("a launch with no saved account keeps an account's unfinished transfer for that account and stops it",
              try boundary.store.record(id: orphaned.id)?.state == .paused && held(boundary, orphaned)
                && boundary.store.record(id: orphaned.id)?.remoteURL == "https://invalid.example/orphaned.mp4")
        check("a launch with no saved account keeps a guest's own transfer as it is",
              boundary.store.record(id: guestQueued.id)?.ownerAccountID == nil && boundary.store.record(id: guestQueued.id)?.remoteURL == "https://invalid.example/guest-queued.mp4")
        check("a transfer the system still runs outside this process is handed to the reconnection pass, which keeps no task for a paused record",
              boundary.reconnections == 1)
        boundary.maxConcurrentDownloads = 2
        boundary.resume(id: orphaned.id)
        check("after that launch the account's transfer stays held and requests nothing",
              boundary.store.record(id: orphaned.id)?.state == .paused && !requested(boundary).contains("orphaned.mp4"))
        // The next launch reads another account's saved session: what the departed account left ends.
        let savedAfterGuest = boundary.store.records
        VortXSyncManager.shared.launchDownloadOwner = .account(accountID(accountA))
        boundary = reset(); boundary.store.records = savedAfterGuest
        boundary.settleLaunchBoundary()
        check("a launch with another account's saved session ends what a departed account left held",
              boundary.store.record(id: orphaned.id) == nil && boundary.store.record(id: guestQueued.id)?.ownerAccountID == accountID(accountA))
        VortXSyncManager.shared.launchDownloadOwner = nil

        // A request belongs to the account owner that made it. Everything its caller resolved was resolved for
        // that owner, so once another owner takes the device nothing more is resolved, queued or requested.
        VortXSyncManager.shared.sign(in: accountA)
        let requestedManager = reset()
        let requester = NativeDownloadOwner()
        check("a request is open while the account that made it owns the device", requester.allows(direct))
        VortXSyncManager.shared.sign(in: accountB)
        check("a request made before another account took the device allows nothing more",
              !requester.allows(direct) && !requester.allows(CoreStream()))
        let resolvedBeforeRequest = DebridCoordinator.shared.lastOperationID
        await MovieCaller().downloadStream(direct, url: URL(string: "https://invalid.example/movie-request.mp4")!, owner: requester)
        check("the movie caller resolves nothing for a request whose account left",
              DebridCoordinator.shared.lastOperationID == resolvedBeforeRequest && requestedManager.store.records.isEmpty)
        let leftRequest = await requestedManager.download(stream: direct, meta: meta(), resolvedURL: URL(string: "https://invalid.example/refused.mp4")!,
                                                          sourceName: nil, qualityText: nil, nativeOwner: requester)
        check("an address resolved for one account is never queued after another account took the device",
              requestedManager.store.records.isEmpty && asked(requestedManager) == 0 && requestedManager.taskForRecord.isEmpty)
        check("the refused request gets back a failed row that holds no address",
              leftRequest.state == .failed && leftRequest.remoteURL.isEmpty && leftRequest.headers == nil)
        let leftLease = makeLease()
        let leftNative = await requestedManager.download(stream: nativeStream, meta: meta(), resolvedURL: mediaURL, sourceName: nil, qualityText: nil,
                                                         nativeUsenetLease: leftLease, nativeOwner: requester)
        check("a refused native request closes the operation it resolved and queues nothing",
              leftLease.isClosed && requestedManager.store.record(id: leftNative.id) == nil && requestedManager.store.records.isEmpty)
        let current = await queue(requestedManager, "current-request")
        check("a request made by the account that owns the device is queued for that account",
              current.ownerAccountID == accountID(accountB) && requestedManager.store.record(id: current.id) != nil)

        // Launch: the saved session decides before this process starts, resumes or reconnects anything.
        VortXSyncManager.shared.sign(in: accountA)
        var launch = reset(); launch.maxConcurrentDownloads = 0
        let departed = await queue(launch, "launch-departed")
        VortXSyncManager.shared.sign(in: accountB)
        let staying = await queue(launch, "launch-staying")
        let savedIndex = launch.store.records
        // The next launch reads B's saved session while the session manager initializes.
        VortXSyncManager.shared.launchDownloadOwner = .account(accountID(accountB))
        launch = reset(); launch.store.records = savedIndex
        launch.resume(id: staying.id)
        check("the first start after a launch applies the saved session's owner before anything starts",
              launch.store.record(id: departed.id) == nil && launch.taskForRecord[staying.id]?.started == true)
        check("no request after a launch carries an address another account resolved",
              !(launch.foregroundSession.requests + launch.backgroundSession.requests).contains { $0.url?.lastPathComponent == "launch-departed.mp4" })
        // A saved session for A, then B adopting the device before anything starts: B's own transfer stays.
        launch = reset(); launch.maxConcurrentDownloads = 0
        let adoptedOwn = await queue(launch, "adopted-own")
        let adoptedIndex = launch.store.records
        VortXSyncManager.shared.launchDownloadOwner = .account(accountID(accountA))
        launch = reset(); launch.store.records = adoptedIndex
        launch.applyAccountBoundary(.account(accountID(accountB)))
        launch.resume(id: adoptedOwn.id)
        check("a boundary applied before the first start replaces what the saved session said at launch",
              launch.store.record(id: adoptedOwn.id)?.ownerAccountID == accountID(accountB)
                && launch.taskForRecord[adoptedOwn.id]?.started == true)
        VortXSyncManager.shared.sign(in: nil)
        launch = reset()
        launch.applyAccountBoundary(.signedOut)
        let afterSignOut = await queue(launch, "after-sign-out")
        check("a download queued after a sign-out stays the signed-out device's and starts",
              launch.store.record(id: afterSignOut.id)?.ownerAccountID == nil && launch.taskForRecord[afterSignOut.id]?.started == true)
        VortXSyncManager.shared.launchDownloadOwner = nil

        VortXSyncManager.shared.sign(in: nil)
        let marks = reset(); marks.maxConcurrentDownloads = 0
        // This process already knows who owns the device: the boundary below is not the first owner it learns.
        marks.applyAccountBoundary(.signedOut)
        let deviceQueued = await queue(marks, "device-queued")
        let deviceFields = try encoded(deviceQueued)
        check("a download queued while signed out is marked as the signed-out device's when it is queued",
              deviceQueued.ownerAccountID == nil && deviceFields["queuedSignedOut"] as? Bool == true)
        VortXSyncManager.shared.sign(in: accountA)
        let accountQueued = await queue(marks, "account-queued")
        let accountFields = try encoded(accountQueued)
        check("a download queued under an account names that account and carries no signed-out mark",
              accountQueued.ownerAccountID == accountID(accountA) && accountFields["queuedSignedOut"] == nil)
        let unknownQueued = await queue(marks, "unknown-unfinished")
        let unknownUnfinished = try legacy(unknownQueued)
        let unknownSource = await queue(marks, "unknown-finished"); try finish(marks, unknownSource)
        let unknownFinished = try legacy(marks.store.record(id: unknownSource.id)!)
        for record in [unknownUnfinished, unknownFinished] { marks.store.upsert(record) }
        let unknownFields = [try encoded(unknownUnfinished), try encoded(unknownFinished)]
        check("a record written before owners were recorded names neither an account nor the signed-out device",
              unknownUnfinished.ownerAccountID == nil && unknownFinished.ownerAccountID == nil
                && unknownFields.allSatisfy { $0["queuedSignedOut"] == nil })
        marks.applyAccountBoundary(.account(accountID(accountA)))
        check("an account signing in never takes an unfinished transfer whose owner is unknown",
              marks.store.record(id: unknownUnfinished.id) == nil)
        let unknownAfter = marks.store.record(id: unknownFinished.id)
        check("a finished download whose owner is unknown stays with its file and only forgets its address and headers",
              unknownAfter?.state == .completed && FileManager.default.fileExists(atPath: marks.store.fileURL(for: unknownFinished).path)
                && unknownAfter?.remoteURL == "" && unknownAfter?.headers == nil)
        let claimed = marks.store.record(id: deviceQueued.id)
        let claimedFields = try claimed.map(encoded)
        check("an account still takes the transfer the signed-out device queued, and the mark goes with the claim",
              claimed?.ownerAccountID == accountID(accountA) && claimed?.remoteURL == "https://invalid.example/device-queued.mp4"
                && claimedFields != nil && claimedFields?["queuedSignedOut"] == nil)
        let unknownLater = await queue(marks, "unknown-again")
        let unknownAgain = try legacy(unknownLater); marks.store.upsert(unknownAgain)
        VortXSyncManager.shared.sign(in: nil)
        let deviceKept = await queue(marks, "device-kept")
        marks.applyAccountBoundary(.signedOut)
        check("a sign-out ends an unfinished transfer whose owner is unknown and keeps the device's own",
              marks.store.record(id: unknownAgain.id) == nil
                && marks.store.record(id: deviceKept.id)?.remoteURL == "https://invalid.example/device-kept.mp4")

        // The first launch after the update: every record was written by a build that recorded no owners.
        func legacyIndex(signedIn account: UUID?) async throws -> (records: [DownloadRecord], queued: DownloadRecord, partial: DownloadRecord,
                                                                     running: DownloadRecord, failed: DownloadRecord, done: DownloadRecord) {
            VortXSyncManager.shared.sign(in: account)
            let before = reset(); before.maxConcurrentDownloads = 0
            let queued = await queue(before, "legacy-queued"), partial = await queue(before, "legacy-partial")
            let running = await queue(before, "legacy-running"), failed = await queue(before, "legacy-failed")
            let done = await queue(before, "legacy-done"); try finish(before, done)
            try Data([0, 0, 0, 24]).write(to: before.store.fileURL(for: partial))
            before.store.update(id: partial.id) { $0.state = .paused; $0.bytesDone = 4; $0.bytesTotal = 8 }
            before.store.update(id: running.id) { $0.state = .downloading; $0.taskIdentifier = 41 }
            before.store.update(id: failed.id) { $0.state = .failed; $0.errorText = "Network" }
            return (try before.store.records.map(legacy), queued, partial, running, failed, done)
        }
        for (name, account) in [("a single account", Optional(accountA)), ("a guest", nil)] {
            let saved = try await legacyIndex(signedIn: account)
            check("\(name): the index from before the update names no owner",
                  try saved.records.allSatisfy { record in let fields = try encoded(record); return fields["ownerAccountID"] == nil && fields["queuedSignedOut"] == nil })
            VortXSyncManager.shared.launchDownloadOwner = account.map { DownloadAccountBoundary.Owner.account(accountID($0)) } ?? .noAccount
            let updated = reset(); updated.store.records = saved.records
            updated.settleLaunchBoundary()
            let unfinished = [(saved.queued, DownloadState.queued), (saved.partial, .paused), (saved.running, .downloading), (saved.failed, .failed)]
            check("\(name): the first launch after the update keeps every unfinished download as it was, address and partial bytes included",
                  unfinished.allSatisfy { record, state in
                      let after = updated.store.record(id: record.id)
                      return after?.state == state && after?.remoteURL == record.remoteURL && after?.headers?["Authorization"] == "ordinary-direct-header"
                  } && FileManager.default.fileExists(atPath: updated.store.fileURL(for: saved.partial).path)
                    && updated.store.record(id: saved.partial.id)?.bytesDone == 4)
            check("\(name): a transfer the system ran across the update keeps its task for the reconnection pass to deliver",
                  updated.store.record(id: saved.running.id)?.state == .downloading && updated.store.record(id: saved.running.id)?.taskIdentifier == 41)
            check("\(name): the first launch after the update records each of them as the launch owner's, or as owned by nobody known",
                  try unfinished.allSatisfy { record, _ in
                      guard let after = updated.store.record(id: record.id) else { return false }
                      let fields = try encoded(after)
                      if let account {
                          return after.ownerAccountID == accountID(account) && fields["queuedSignedOut"] == nil && fields["ownerUnknown"] == nil
                      }
                      return after.ownerAccountID == nil && fields["queuedSignedOut"] == nil && fields["ownerUnknown"] as? Bool == true
                  })
            check("\(name): a finished download from before the update stays and forgets only its address",
                  updated.store.record(id: saved.done.id)?.state == .completed && updated.store.record(id: saved.done.id)?.remoteURL == ""
                    && FileManager.default.fileExists(atPath: updated.store.fileURL(for: saved.done).path))
            updated.maxConcurrentDownloads = 2
            updated.resume(id: saved.partial.id)
            check("\(name): the viewer resumes a download from before the update and it starts",
                  updated.taskForRecord[saved.partial.id]?.started == true && requested(updated).contains("legacy-partial.mp4"))
            if account == nil {
                // Whoever queued them on the build before the update is unknown: it may have been an account
                // that signed out there. An account signing in later takes none of them, and none is requested again.
                let partialTask = updated.taskForRecord[saved.partial.id]
                let askedBeforeSignIn = asked(updated)
                VortXSyncManager.shared.sign(in: accountB)
                updated.applyAccountBoundary(.account(accountID(accountB)))
                check("a guest: an account signing in after that launch takes none of the unfinished downloads from before the update",
                      unfinished.allSatisfy { record, _ in updated.store.record(id: record.id) == nil })
                check("a guest: they end with their partial bytes, and nothing more is requested for them",
                      partialTask?.cancelled == true && asked(updated) == askedBeforeSignIn
                        && !FileManager.default.fileExists(atPath: updated.store.fileURL(for: saved.partial).path))
                check("a guest: the finished download from before the update stays",
                      updated.store.record(id: saved.done.id)?.state == .completed
                        && FileManager.default.fileExists(atPath: updated.store.fileURL(for: saved.done).path))
            }
            VortXSyncManager.shared.launchDownloadOwner = nil
        }
        // A launch that could not read the saved session settles nothing, and proves nothing about who queued the
        // downloads from before the update. The account signing in afterwards may not be the one that queued
        // them, so it takes none of them, whichever account it is: they end with their partial bytes, as ones
        // owned by nobody known do, and a finished one stays and forgets only its address.
        for (name, signingIn) in [("the same account", accountA), ("another account", accountB)] {
            let unreadSaved = try await legacyIndex(signedIn: accountA)
            VortXSyncManager.shared.launchDownloadOwner = nil
            let unreadUpdate = reset(); unreadUpdate.maxConcurrentDownloads = 0; unreadUpdate.store.records = unreadSaved.records
            unreadUpdate.settleLaunchBoundary()
            let unreadUnfinished = [unreadSaved.queued, unreadSaved.partial, unreadSaved.running, unreadSaved.failed]
            check("\(name): a launch that could not read the saved session leaves the downloads from before the update as they are",
                  try unreadUnfinished.allSatisfy { record in
                      guard let after = unreadUpdate.store.record(id: record.id) else { return false }
                      let fields = try encoded(after)
                      return after.ownerAccountID == nil && fields["queuedSignedOut"] == nil && fields["ownerUnknown"] == nil
                          && after.remoteURL == record.remoteURL
                  })
            unreadUpdate.maxConcurrentDownloads = 2
            let askedBeforeSignIn = asked(unreadUpdate)
            VortXSyncManager.shared.sign(in: signingIn)
            unreadUpdate.applyAccountBoundary(.account(accountID(signingIn)))
            check("\(name) signing in after that launch takes none of the unfinished downloads from before the update",
                  unreadUnfinished.allSatisfy { unreadUpdate.store.record(id: $0.id) == nil })
            check("\(name): they end with their partial bytes, and nothing more is requested for them",
                  asked(unreadUpdate) == askedBeforeSignIn
                    && !FileManager.default.fileExists(atPath: unreadUpdate.store.fileURL(for: unreadSaved.partial).path))
            check("\(name): the finished download from before the update stays and forgets only its address",
                  unreadUpdate.store.record(id: unreadSaved.done.id)?.state == .completed
                    && unreadUpdate.store.record(id: unreadSaved.done.id)?.remoteURL == ""
                    && unreadUpdate.store.record(id: unreadSaved.done.id)?.headers == nil
                    && FileManager.default.fileExists(atPath: unreadUpdate.store.fileURL(for: unreadSaved.done).path))
            // The next account to take the device finds none of them either.
            VortXSyncManager.shared.sign(in: nil)
            unreadUpdate.applyAccountBoundary(.signedOut)
            let later = signingIn == accountA ? accountB : accountA
            VortXSyncManager.shared.sign(in: later)
            unreadUpdate.applyAccountBoundary(.account(accountID(later)))
            check("\(name): the account after it takes none of them and requests nothing for them",
                  unreadUnfinished.allSatisfy { unreadUpdate.store.record(id: $0.id) == nil } && asked(unreadUpdate) == askedBeforeSignIn)
        }
        // A launch that read A's saved session settles them for A (above). Replaced by B adopting the device before
        // it applied, it settles nothing: B is not the owner the launch read, so B takes none of them.
        let replacedSaved = try await legacyIndex(signedIn: accountA)
        VortXSyncManager.shared.launchDownloadOwner = .account(accountID(accountA))
        let replaced = reset(); replaced.maxConcurrentDownloads = 2; replaced.store.records = replacedSaved.records
        let replacedUnfinished = [replacedSaved.queued, replacedSaved.partial, replacedSaved.running, replacedSaved.failed]
        VortXSyncManager.shared.sign(in: accountB)
        replaced.applyAccountBoundary(.account(accountID(accountB)))
        check("an account that replaced the launch owner before it applied takes none of the unfinished downloads from before the update",
              replacedUnfinished.allSatisfy { replaced.store.record(id: $0.id) == nil } && asked(replaced) == 0
                && !FileManager.default.fileExists(atPath: replaced.store.fileURL(for: replacedSaved.partial).path))
        check("and the finished one stays and forgets only its address",
              replaced.store.record(id: replacedSaved.done.id)?.state == .completed && replaced.store.record(id: replacedSaved.done.id)?.remoteURL == "")
        VortXSyncManager.shared.launchDownloadOwner = nil
        // A boundary writes the index many times, and the process can stop after any write: a quit, a kill on
        // backgrounding, or the system reclaiming memory. After a launch that could not read the saved session,
        // the account that signs in is saved before its boundary applies, so the next launch reads that account.
        // Whatever index the boundary left behind, that launch gives it none of the downloads from before the update.
        func nothingFromBeforeTheUpdate(for account: UUID, in index: [DownloadRecord], unfinished: [DownloadRecord]) async -> (claimed: Int, requested: [String], holdingAddress: Int) {
            VortXSyncManager.shared.launchDownloadOwner = .account(accountID(account))
            let next = reset(); next.maxConcurrentDownloads = 6; next.store.records = index
            next.settleLaunchBoundary()
            for record in unfinished where next.store.record(id: record.id) != nil { next.resume(id: record.id) }
            await flush()
            VortXSyncManager.shared.launchDownloadOwner = nil
            let kept = unfinished.compactMap { next.store.record(id: $0.id) }
            return (kept.filter { $0.ownerAccountID == accountID(account) }.count, requested(next),
                    kept.filter { !$0.remoteURL.isEmpty || $0.headers != nil }.count)
        }
        let stopSaved = try await legacyIndex(signedIn: accountA)
        let stopUnfinished = [stopSaved.queued, stopSaved.partial, stopSaved.running, stopSaved.failed]
        VortXSyncManager.shared.launchDownloadOwner = nil
        VortXSyncManager.shared.sign(in: nil)
        let stopping = reset(); stopping.maxConcurrentDownloads = 0; stopping.store.records = stopSaved.records
        stopping.settleLaunchBoundary()
        VortXSyncManager.shared.sign(in: accountB)
        let writtenBefore = stopping.store.written.count
        stopping.applyAccountBoundary(.account(accountID(accountB)))
        let leftBehind = Array(stopping.store.written.dropFirst(writtenBefore))
        var stoppedClaims = 0, stoppedRequests: [String] = [], stoppedAddresses = 0
        for index in leftBehind {
            let next = await nothingFromBeforeTheUpdate(for: accountB, in: index, unfinished: stopUnfinished)
            stoppedClaims += next.claimed; stoppedRequests += next.requested; stoppedAddresses += next.holdingAddress
        }
        print("INFO  after a boundary stopped part way: claimed \(stoppedClaims), requested \(stoppedRequests), still holding an address \(stoppedAddresses)")
        check("a boundary that stops after any of its \(leftBehind.count) writes leaves the account the next launch reads none of the unfinished downloads from before the update",
              leftBehind.count > 1 && stoppedClaims == 0)
        check("and none of their addresses: the next launch requests nothing from before the update",
              stoppedRequests.isEmpty && stoppedAddresses == 0)
        // The adoption saves the account's session before its boundary applies. The step ahead of that save records
        // what the boundary will end as owned by nobody known, so a stop between the save and the boundary leaves
        // the next launch, which reads the adopting account, none of the downloads from before the update either.
        let earlySaved = try await legacyIndex(signedIn: accountA)
        let earlyUnfinished = [earlySaved.queued, earlySaved.partial, earlySaved.running, earlySaved.failed]
        VortXSyncManager.shared.launchDownloadOwner = nil
        VortXSyncManager.shared.sign(in: nil)
        let early = reset(); early.maxConcurrentDownloads = 0; early.store.records = earlySaved.records
        early.settleLaunchBoundary()
        early.prepareAccountBoundary(.account(accountID(accountB)))
        VortXSyncManager.shared.sign(in: accountB)
        let savedThenStopped = early.store.records
        check("the step before an adopting account's save records each unfinished download from before the update as owned by nobody known, with no address",
              try earlyUnfinished.allSatisfy { record in
                  guard let after = savedThenStopped.first(where: { $0.id == record.id }) else { return false }
                  return try encoded(after)["ownerUnknown"] as? Bool == true && after.ownerAccountID == nil
                      && after.remoteURL.isEmpty && after.headers == nil
              })
        check("and leaves the finished one, and every partial byte, to the boundary",
              savedThenStopped.first(where: { $0.id == earlySaved.done.id })?.state == .completed
                && FileManager.default.fileExists(atPath: early.store.fileURL(for: earlySaved.partial).path))
        let afterEarlyStop = await nothingFromBeforeTheUpdate(for: accountB, in: savedThenStopped, unfinished: earlyUnfinished)
        check("an adoption that stops after its save and before its boundary leaves the next launch none of the unfinished downloads from before the update, and requests none",
              afterEarlyStop.claimed == 0 && afterEarlyStop.requested.isEmpty && afterEarlyStop.holdingAddress == 0)
        // The account the launch read keeps them: for it the step before the save changes nothing.
        let sameSaved = try await legacyIndex(signedIn: accountA)
        VortXSyncManager.shared.launchDownloadOwner = .account(accountID(accountA))
        let same = reset(); same.maxConcurrentDownloads = 0; same.store.records = sameSaved.records
        same.prepareAccountBoundary(.account(accountID(accountA)))
        check("the step before the save changes nothing for the account the launch read, which keeps them",
              same.store.written.isEmpty && sameSaved.records.allSatisfy { record in
                  let after = same.store.record(id: record.id)
                  return after?.ownerUnknown == nil && after?.remoteURL == record.remoteURL
              })
        VortXSyncManager.shared.launchDownloadOwner = nil
        // A launch that ends another account's transfer frees a slot. Nothing starts in it before the transfers
        // the system kept running from before the relaunch are adopted and counted against the cap.
        VortXSyncManager.shared.sign(in: accountB)
        let capSource = reset(); capSource.maxConcurrentDownloads = 0
        let systemRunning = await queue(capSource, "system-running")
        _ = await queue(capSource, "cap-waiting-one")
        _ = await queue(capSource, "cap-waiting-two")
        VortXSyncManager.shared.sign(in: accountA)
        let departedAtLaunch = await queue(capSource, "cap-departed")
        capSource.store.update(id: systemRunning.id) { $0.state = .downloading; $0.taskIdentifier = 77 }
        let capIndex = capSource.store.records
        VortXSyncManager.shared.sign(in: accountB)
        VortXSyncManager.shared.launchDownloadOwner = .account(accountID(accountB))
        let capped = reset(); capped.maxConcurrentDownloads = 1; capped.store.records = capIndex
        capped.settleLaunchBoundary()
        check("a launch that ends another account's transfer starts nothing in the freed slot before the system's own transfers are adopted",
              capped.store.record(id: departedAtLaunch.id) == nil && asked(capped) == 0 && capped.taskForRecord.isEmpty)
        check("that launch hands admission to the reconnection pass, once", capped.reconnections == 1)
        // The reconnection pass adopts the transfer the system kept running, then admits once.
        let adoptedTask = URLSessionDownloadTask(id: 77); adoptedTask.taskDescription = systemRunning.localFilename
        capped.taskForRecord[systemRunning.id] = adoptedTask
        capped.fillAvailableSlots()
        check("with the system's own transfer adopted, the cap still holds", asked(capped) == 0)
        capped.maxConcurrentDownloads = 2
        capped.fillAvailableSlots()
        check("one more slot starts exactly one waiting transfer", requested(capped) == ["cap-waiting-one.mp4"])
        VortXSyncManager.shared.launchDownloadOwner = nil

        // A request belongs to the account owner that made it, not to one binding of that account's credentials.
        VortXSyncManager.shared.sign(in: accountA)
        let rebound = reset(); rebound.applyAccountBoundary(.account(accountID(accountA)))
        let beforeRebind = NativeDownloadOwner()
        // The same account bound again: a delayed restore bind, or the same account signing in again.
        VortXSyncManager.shared.sign(in: accountA)
        check("a request stays open when the same account is bound again", beforeRebind.ownsDevice && beforeRebind.allows(direct))
        let reboundRecord = await rebound.download(stream: direct, meta: meta(), resolvedURL: URL(string: "https://invalid.example/rebound.mp4")!,
                                                   sourceName: nil, qualityText: nil, nativeOwner: beforeRebind)
        check("a request made before the same account was bound again is queued for that account and starts",
              rebound.store.record(id: reboundRecord.id)?.ownerAccountID == accountID(accountA)
                && rebound.taskForRecord[reboundRecord.id]?.started == true)
        let beforeSignOut = NativeDownloadOwner()
        VortXSyncManager.shared.sign(in: nil)
        let signedOutRequest = await rebound.download(stream: direct, meta: meta(), resolvedURL: URL(string: "https://invalid.example/after-sign-out-request.mp4")!,
                                                  sourceName: nil, qualityText: nil, nativeOwner: beforeSignOut)
        check("a request made before a sign-out is still refused",
              !beforeSignOut.ownsDevice && signedOutRequest.state == .failed && rebound.store.record(id: signedOutRequest.id) == nil
                && !requested(rebound).contains("after-sign-out-request.mp4"))
        VortXSyncManager.shared.sign(in: accountB)
        check("a request made before another account took the device is still refused", !beforeSignOut.ownsDevice && !beforeRebind.ownsDevice)
        // The owner it was requested for leaving and coming back does not revive a request: each stay of an
        // owner on the device is its own.
        VortXSyncManager.shared.sign(in: accountA)
        check("a request made before its account handed the device to another and took it back is still refused",
              !beforeSignOut.ownsDevice && !beforeRebind.ownsDevice)
        let aba = reset(); aba.applyAccountBoundary(.account(accountID(accountA)))
        let abaRequest = await aba.download(stream: direct, meta: meta(), resolvedURL: URL(string: "https://invalid.example/aba.mp4")!,
                                            sourceName: nil, qualityText: nil, nativeOwner: beforeRebind)
        check("and it queues nothing and requests nothing",
              abaRequest.state == .failed && aba.store.record(id: abaRequest.id) == nil && !requested(aba).contains("aba.mp4"))
        VortXSyncManager.shared.sign(in: nil)
        let signedOutBefore = NativeDownloadOwner()
        VortXSyncManager.shared.sign(in: accountA)
        VortXSyncManager.shared.sign(in: nil)
        check("a request the signed-out device made before an account came and went is refused", !signedOutBefore.ownsDevice)
        let signedOutNow = NativeDownloadOwner()
        VortXSyncManager.shared.sign(in: nil)
        check("while the signed-out device stays, a rebind keeps its request", signedOutNow.ownsDevice)

        // A transfer the system finishes after a boundary removed its record leaves no file on this device.
        VortXSyncManager.shared.sign(in: accountA)
        let foreignSource = reset(); foreignSource.maxConcurrentDownloads = 0
        let foreign = await queue(foreignSource, "foreign-finished")
        let finishing = reset(); finishing.applyAccountBoundary(.account(accountID(accountA)))
        let lateRecord = await queue(finishing, "finished-late")
        let lateTask = finishing.taskForRecord[lateRecord.id]
        VortXSyncManager.shared.sign(in: accountB)
        finishing.applyAccountBoundary(.account(accountID(accountB)))
        check("another account taking the device removes the running transfer and cancels its task",
              finishing.store.record(id: lateRecord.id) == nil && lateTask?.cancelled == true)
        if let lateTask {
            finishing.urlSession(finishing.backgroundSession, downloadTask: lateTask, didFinishDownloadingTo: try bytes("finished-late.bin"))
        }
        await flush()
        check("bytes the system finished for a removed record are not kept",
              !FileManager.default.fileExists(atPath: finishing.store.fileURL(for: lateRecord).path) && finishing.store.record(id: lateRecord.id) == nil)
        // A record another account queued, found again by its file name when the system finishes it.
        var stray = foreign; stray.state = .downloading
        finishing.store.upsert(stray)
        let strayTask = URLSessionDownloadTask(id: 902); strayTask.taskDescription = foreign.localFilename
        finishing.urlSession(finishing.backgroundSession, downloadTask: strayTask, didFinishDownloadingTo: try bytes("foreign-finished.bin"))
        await flush()
        check("bytes the system finished for another account's record are not kept, and the record goes",
              finishing.store.record(id: foreign.id) == nil && !FileManager.default.fileExists(atPath: finishing.store.fileURL(for: foreign).path))
        let ownLate = await queue(finishing, "own-finished")
        if let ownTask = finishing.taskForRecord[ownLate.id] {
            finishing.urlSession(finishing.backgroundSession, downloadTask: ownTask, didFinishDownloadingTo: try bytes("own-finished.bin"))
        }
        await flush()
        check("the device owner's own transfer still completes with its file",
              finishing.store.record(id: ownLate.id)?.state == .completed && FileManager.default.fileExists(atPath: finishing.store.fileURL(for: ownLate).path))

        // A transfer of the account that signed out, which the system finishes anyway: a background task that
        // ended as the sign-out stopped it, found again by its file name.
        VortXSyncManager.shared.sign(in: accountA)
        let away = reset(); away.applyAccountBoundary(.account(accountID(accountA)))
        let awayRecord = await queue(away, "away-finished")
        VortXSyncManager.shared.sign(in: nil)
        away.applyAccountBoundary(.signedOut)
        let awayTask = URLSessionDownloadTask(id: 903); awayTask.taskDescription = awayRecord.localFilename
        away.urlSession(away.backgroundSession, downloadTask: awayTask, didFinishDownloadingTo: try bytes("away-finished.bin"))
        await flush()
        check("while its account is away, a transfer the system finished keeps no file on the device",
              !FileManager.default.fileExists(atPath: away.store.fileURL(for: awayRecord).path))
        check("and stays paused and held for that account, with its address",
              try away.store.record(id: awayRecord.id)?.state == .paused && held(away, awayRecord)
                && away.store.record(id: awayRecord.id)?.remoteURL == "https://invalid.example/away-finished.mp4")
        let askedWhileAway = asked(away)
        VortXSyncManager.shared.sign(in: accountA)
        away.applyAccountBoundary(.account(accountID(accountA)))
        check("the account signing in again starts it again",
              away.taskForRecord[awayRecord.id]?.started == true && requested(away, after: askedWhileAway).contains("away-finished.mp4"))
        // The same after a launch that could not read the saved session: a held transfer stays held.
        let unreadFinish = reset(); unreadFinish.store.records = away.store.records
        unreadFinish.store.update(id: awayRecord.id) { $0.state = .paused; $0.heldForOwner = true; $0.taskIdentifier = nil }
        let unreadTask = URLSessionDownloadTask(id: 904); unreadTask.taskDescription = awayRecord.localFilename
        unreadFinish.urlSession(unreadFinish.backgroundSession, downloadTask: unreadTask, didFinishDownloadingTo: try bytes("unread-finished.bin"))
        await flush()
        check("a launch that could not read the saved session keeps a held transfer the system finished held, with no file",
              try unreadFinish.store.record(id: awayRecord.id)?.state == .paused && held(unreadFinish, awayRecord)
                && !FileManager.default.fileExists(atPath: unreadFinish.store.fileURL(for: awayRecord).path))

        // A transfer from before the update that the system kept running finishes during a launch that could not
        // read the saved session. That launch settles nothing: nothing is kept and it waits, paused, with its
        // address, for the boundary that names the owner. Another account signing in ends it, file and all.
        let unreadLegacySaved = try await legacyIndex(signedIn: accountA)
        VortXSyncManager.shared.launchDownloadOwner = nil
        VortXSyncManager.shared.sign(in: nil)
        let unreadLegacy = reset(); unreadLegacy.maxConcurrentDownloads = 0; unreadLegacy.store.records = unreadLegacySaved.records
        unreadLegacy.settleLaunchBoundary()
        let legacyTask = URLSessionDownloadTask(id: 41); legacyTask.taskDescription = unreadLegacySaved.running.localFilename
        unreadLegacy.urlSession(unreadLegacy.backgroundSession, downloadTask: legacyTask, didFinishDownloadingTo: try bytes("legacy-finished.bin"))
        await flush()
        let legacyAfterFinish = unreadLegacy.store.record(id: unreadLegacySaved.running.id)
        check("a transfer from before the update that the system finishes during a launch that could not read the saved session keeps no file",
              legacyAfterFinish != nil && !FileManager.default.fileExists(atPath: unreadLegacy.store.fileURL(for: unreadLegacySaved.running).path))
        check("and waits paused, unclaimed and not held, with its address, for the boundary that names the owner",
              try legacyAfterFinish?.state == .paused && legacyAfterFinish?.ownerAccountID == nil && !held(unreadLegacy, unreadLegacySaved.running)
                && legacyAfterFinish?.remoteURL == "https://invalid.example/legacy-running.mp4"
                && unreadLegacy.taskForRecord[unreadLegacySaved.running.id] == nil && asked(unreadLegacy) == 0)
        VortXSyncManager.shared.sign(in: accountB)
        unreadLegacy.applyAccountBoundary(.account(accountID(accountB)))
        check("another account signing in after that launch keeps none of it, file or record",
              unreadLegacy.store.record(id: unreadLegacySaved.running.id) == nil
                && !FileManager.default.fileExists(atPath: unreadLegacy.store.fileURL(for: unreadLegacySaved.running).path)
                && asked(unreadLegacy) == 0)
        // The account the next launch reads keeps it, and can start it again from its address.
        VortXSyncManager.shared.launchDownloadOwner = .account(accountID(accountA))
        VortXSyncManager.shared.sign(in: accountA)
        let readAgain = reset(); readAgain.maxConcurrentDownloads = 2
        readAgain.store.records = unreadLegacySaved.records.map { record in
            guard record.id == unreadLegacySaved.running.id, let paused = legacyAfterFinish else { return record }
            return paused
        }
        readAgain.settleLaunchBoundary()
        readAgain.resume(id: unreadLegacySaved.running.id)
        await flush()
        check("the launch that reads its account claims it, and it starts again from its address",
              readAgain.store.record(id: unreadLegacySaved.running.id)?.ownerAccountID == accountID(accountA)
                && requested(readAgain).contains("legacy-running.mp4"))
        VortXSyncManager.shared.launchDownloadOwner = nil

        // A launch that could not read the saved session names no owner. Until a boundary does, no account's
        // transfer, no held one and none whose owner is unknown starts or resumes; the signed-out device's own does.
        VortXSyncManager.shared.sign(in: accountA)
        let unreadSource = reset(); unreadSource.maxConcurrentDownloads = 0; unreadSource.applyAccountBoundary(.account(accountID(accountA)))
        let unreadQueued = await queue(unreadSource, "unread-queued")
        let pausedTitle = meta("unread-paused-title")
        let unreadPaused = await unreadSource.download(stream: direct, meta: pausedTitle, resolvedURL: URL(string: "https://invalid.example/unread-paused.mp4")!,
                                                       sourceName: nil, qualityText: nil, nativeOwner: NativeDownloadOwner())
        unreadSource.pause(id: unreadPaused.id)
        let unreadHeld = await queue(unreadSource, "unread-held")
        unreadSource.store.update(id: unreadHeld.id) { $0.state = .paused; $0.heldForOwner = true }
        let unreadUnknownSource = await queue(unreadSource, "unread-unknown")
        let unreadUnknown = try legacy(unreadUnknownSource); unreadSource.store.upsert(unreadUnknown)
        VortXSyncManager.shared.sign(in: nil)
        let unreadGuest = await queue(unreadSource, "unread-guest")
        let unreadIndex = unreadSource.store.records
        VortXSyncManager.shared.launchDownloadOwner = nil
        let unread = reset(); unread.maxConcurrentDownloads = 6; unread.store.records = unreadIndex
        unread.settleLaunchBoundary()
        let unreadNewGuest = await queue(unread, "unread-new-guest")
        check("a launch that could not read the saved session still runs what the signed-out device queued",
              unread.taskForRecord[unreadGuest.id]?.started == true && unread.taskForRecord[unreadNewGuest.id]?.started == true)
        check("that launch starts no account's waiting transfer and none whose owner is unknown",
              unread.taskForRecord[unreadQueued.id] == nil && unread.taskForRecord[unreadUnknown.id] == nil
                && !requested(unread).contains("unread-queued.mp4") && !requested(unread).contains("unread-unknown.mp4"))
        for record in [unreadPaused, unreadHeld] { unread.resume(id: record.id) }
        check("that launch resumes neither an account's paused transfer nor a held one",
              [unreadPaused, unreadHeld].allSatisfy { unread.store.record(id: $0.id)?.state == .paused && unread.taskForRecord[$0.id] == nil }
                && !requested(unread).contains("unread-paused.mp4") && !requested(unread).contains("unread-held.mp4"))
        let tappedAgain = await unread.download(stream: direct, meta: pausedTitle, resolvedURL: URL(string: "https://invalid.example/unread-paused.mp4")!,
                                                sourceName: nil, qualityText: nil, nativeOwner: NativeDownloadOwner())
        check("downloading an account's paused title again on that launch resumes nothing",
              tappedAgain.id != unreadPaused.id && tappedAgain.admissionNotice != nil &&
              unread.store.record(id: tappedAgain.id) == nil && unread.store.record(id: unreadPaused.id)?.state == .paused &&
              !requested(unread).contains("unread-paused.mp4"))
        // The account signing in names the owner: its transfers run again. The one a build that recorded no owners
        // left is not its to take, since that launch proved nothing about who queued it: it ends instead.
        VortXSyncManager.shared.sign(in: accountA)
        unread.applyAccountBoundary(.account(accountID(accountA)))
        check("the account signing in after that launch starts its waiting and held transfers",
              unread.taskForRecord[unreadQueued.id]?.started == true && unread.taskForRecord[unreadHeld.id]?.started == true)
        check("and takes none from before the update: it ends and its address is never requested",
              unread.store.record(id: unreadUnknown.id) == nil && unread.taskForRecord[unreadUnknown.id] == nil
                && !requested(unread).contains("unread-unknown.mp4"))
        // With nothing for the boundary to change, the account signing in still starts what waited for it.
        VortXSyncManager.shared.sign(in: accountA)
        let waitingSource = reset(); waitingSource.maxConcurrentDownloads = 0; waitingSource.applyAccountBoundary(.account(accountID(accountA)))
        let waitingOnly = await queue(waitingSource, "unread-waiting-only")
        let waitingIndex = waitingSource.store.records
        VortXSyncManager.shared.launchDownloadOwner = nil
        let unreadOnly = reset(); unreadOnly.store.records = waitingIndex
        unreadOnly.settleLaunchBoundary()
        unreadOnly.fillAvailableSlots()
        check("a launch that could not read the saved session leaves the account's transfer waiting",
              unreadOnly.taskForRecord[waitingOnly.id] == nil && asked(unreadOnly) == 0)
        unreadOnly.applyAccountBoundary(.account(accountID(accountA)))
        check("the account signing in starts it, though the boundary had nothing else to change",
              unreadOnly.taskForRecord[waitingOnly.id]?.started == true && requested(unreadOnly) == ["unread-waiting-only.mp4"])
        // On that launch the reconnection pass can still adopt a transfer the system kept running for the account.
        // When the system cannot save its file, neither the restart nor the retry after an unlock requests the
        // account's address before a boundary names the owner, and the retry waits for that instead of being lost.
        VortXSyncManager.shared.sign(in: accountA)
        let savingSource = reset(); savingSource.maxConcurrentDownloads = 0; savingSource.applyAccountBoundary(.account(accountID(accountA)))
        let healing = await queue(savingSource, "unread-self-heal"), parked = await queue(savingSource, "unread-parked")
        let systemTasks = [(healing, 81), (parked, 82)]
        for (record, taskID) in systemTasks {
            savingSource.store.update(id: record.id) { $0.state = .downloading; $0.taskIdentifier = taskID }
        }
        let savingIndex = savingSource.store.records
        VortXSyncManager.shared.launchDownloadOwner = nil
        let saving = reset(); saving.maxConcurrentDownloads = 6; saving.store.records = savingIndex
        saving.settleLaunchBoundary()
        var adoptedTasks: [UUID: URLSessionDownloadTask] = [:]
        for (record, taskID) in systemTasks {
            let task = URLSessionDownloadTask(id: taskID); task.taskDescription = record.localFilename
            saving.taskForRecord[record.id] = task
            saving.recordForTask[DownloadManager.taskKey(saving.backgroundSession, taskID)] = record.id
            adoptedTasks[record.id] = task
        }
        let cannotSave = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotCreateFile)
        if let task = adoptedTasks[healing.id] { saving.urlSession(saving.backgroundSession, task: task, didCompleteWithError: cannotSave) }
        await flush()
        check("on that launch, the account's transfer the system could not save waits in the queue and is not restarted",
              saving.store.record(id: healing.id)?.state == .queued && saving.taskForRecord[healing.id] == nil && asked(saving) == 0)
        saving.isProtectedDataAvailable = false
        if let task = adoptedTasks[parked.id] { saving.urlSession(saving.backgroundSession, task: task, didCompleteWithError: cannotSave) }
        await flush()
        let parkedLine = saving.store.record(id: parked.id)?.errorText
        check("a save that failed while locked parks the account's transfer for the retry after an unlock",
              saving.store.record(id: parked.id)?.state == .paused && saving.awaitingUnlockRetry.contains(parked.id) && parkedLine != nil)
        saving.isProtectedDataAvailable = true
        saving.retryDownloadsAwaitingUnlock()
        check("the retry after an unlock on that launch requests nothing for the account",
              saving.store.record(id: parked.id)?.state == .paused && saving.taskForRecord[parked.id] == nil && asked(saving) == 0)
        check("and keeps that retry, with its line, for when the account owns the device again",
              saving.awaitingUnlockRetry.contains(parked.id) && saving.store.record(id: parked.id)?.errorText == parkedLine)
        // The account signing in names the owner: the queued restart starts, and the next retry resumes the parked one.
        VortXSyncManager.shared.sign(in: accountA)
        saving.applyAccountBoundary(.account(accountID(accountA)))
        check("the account signing in restarts the transfer that waited",
              saving.taskForRecord[healing.id]?.started == true && requested(saving) == ["unread-self-heal.mp4"])
        saving.retryDownloadsAwaitingUnlock()
        check("and the next retry after an unlock resumes the parked one",
              saving.taskForRecord[parked.id]?.started == true && saving.store.record(id: parked.id)?.state == .downloading
                && !saving.awaitingUnlockRetry.contains(parked.id) && requested(saving) == ["unread-self-heal.mp4", "unread-parked.mp4"])

        // An account taking the device binds its credentials before the boundary for it applies, and the
        // adoption can stop in between. While the credential owner is not the owner the last boundary named,
        // nothing starts, resumes or retries after an unlock, for either account: everything waits as it was.
        VortXSyncManager.shared.sign(in: accountA)
        let racing = reset(); racing.maxConcurrentDownloads = 0; racing.applyAccountBoundary(.account(accountID(accountA)))
        let racingQueued = await queue(racing, "racing-queued")
        let racingPaused = await queue(racing, "racing-paused")
        racing.store.update(id: racingPaused.id) { $0.state = .paused }
        let racingParked = await queue(racing, "racing-parked")
        racing.store.update(id: racingParked.id) { $0.state = .paused; $0.errorText = "racing-parked-line" }
        racing.awaitingUnlockRetry.insert(racingParked.id)
        VortXSyncManager.shared.sign(in: accountB)
        let racingOwn = await queue(racing, "racing-own")
        racing.maxConcurrentDownloads = 4
        racing.fillAvailableSlots()
        racing.resume(id: racingPaused.id)
        racing.retryDownloadsAwaitingUnlock()
        check("while another account's credentials are bound before the boundary for it applies, no transfer starts, resumes or retries",
              [racingQueued, racingPaused, racingParked, racingOwn].allSatisfy { racing.taskForRecord[$0.id] == nil } && asked(racing) == 0)
        check("and every one waits as it was, the parked one with its line and its retry",
              racing.store.record(id: racingQueued.id)?.state == .queued && racing.store.record(id: racingPaused.id)?.state == .paused
                && racing.store.record(id: racingParked.id)?.errorText == "racing-parked-line" && racing.awaitingUnlockRetry.contains(racingParked.id))
        racing.applyAccountBoundary(.account(accountID(accountB)))
        check("the boundary for the account that took the device ends the other account's transfers and starts its own",
              [racingQueued, racingPaused, racingParked].allSatisfy { racing.store.record(id: $0.id) == nil }
                && racing.taskForRecord[racingOwn.id]?.started == true && requested(racing) == ["racing-own.mp4"])
        // The same while an account's credentials are bound over the signed-out device before its boundary.
        VortXSyncManager.shared.sign(in: nil)
        let guestRace = reset(); guestRace.maxConcurrentDownloads = 0; guestRace.applyAccountBoundary(.signedOut)
        let guestRaceQueued = await queue(guestRace, "guest-race")
        VortXSyncManager.shared.sign(in: accountA)
        guestRace.maxConcurrentDownloads = 2
        guestRace.fillAvailableSlots()
        check("an account's credentials bound before the boundary for it applies start none of the signed-out device's transfers",
              guestRace.taskForRecord[guestRaceQueued.id] == nil && asked(guestRace) == 0)
        guestRace.applyAccountBoundary(.account(accountID(accountA)))
        check("the boundary for that account gives it the signed-out device's transfer, which then starts",
              guestRace.store.record(id: guestRaceQueued.id)?.ownerAccountID == accountID(accountA)
                && guestRace.taskForRecord[guestRaceQueued.id]?.started == true && requested(guestRace) == ["guest-race.mp4"])
        // A launch whose saved account's credentials bind only on a later retry: the launch boundary names the
        // account before the credential owner does, so its transfers wait.
        VortXSyncManager.shared.sign(in: accountA)
        let restoredSource = reset(); restoredSource.maxConcurrentDownloads = 0; restoredSource.applyAccountBoundary(.account(accountID(accountA)))
        let restoredQueued = await queue(restoredSource, "restored-queued")
        let restoredParked = await queue(restoredSource, "restored-parked")
        restoredSource.store.update(id: restoredParked.id) { $0.state = .paused; $0.errorText = "restored-parked-line" }
        let restoredIndex = restoredSource.store.records
        VortXSyncManager.shared.sign(in: nil)
        VortXSyncManager.shared.launchDownloadOwner = .account(accountID(accountA))
        let restored = reset(); restored.store.records = restoredIndex
        restored.settleLaunchBoundary()
        restored.fillAvailableSlots()
        check("a launch whose saved account's credentials are not bound yet starts none of its transfers",
              restored.taskForRecord[restoredQueued.id] == nil && restored.store.record(id: restoredQueued.id)?.state == .queued && asked(restored) == 0)
        // Every change of credential owner is announced. One to another owner starts nothing; once the
        // credentials bind to the owner the boundary named, what waited starts, the retry after an unlock too.
        restored.awaitingUnlockRetry.insert(restoredParked.id)
        VortXSyncManager.shared.sign(in: accountB)
        restored.credentialOwnerDidChange()
        check("a change of credential owner to another account starts nothing",
              restored.taskForRecord[restoredQueued.id] == nil && restored.taskForRecord[restoredParked.id] == nil
                && restored.awaitingUnlockRetry.contains(restoredParked.id) && asked(restored) == 0)
        VortXSyncManager.shared.sign(in: accountA)
        restored.credentialOwnerDidChange()
        check("once the credentials bind to the account the boundary named, what waited starts",
              restored.taskForRecord[restoredQueued.id]?.started == true && restored.taskForRecord[restoredParked.id]?.started == true
                && !restored.awaitingUnlockRetry.contains(restoredParked.id) && Set(requested(restored)) == ["restored-queued.mp4", "restored-parked.mp4"])
        VortXSyncManager.shared.launchDownloadOwner = nil
        // The same launch with a transfer its account's sign-out held. The launch boundary names the account, but
        // a held transfer starts again only with that account's credentials bound: until then it stays held, with
        // its line, and the bind starts it again from its address.
        VortXSyncManager.shared.sign(in: accountA)
        let heldSource = reset(); heldSource.maxConcurrentDownloads = 0; heldSource.applyAccountBoundary(.account(accountID(accountA)))
        let heldRow = await queue(heldSource, "retry-held")
        VortXSyncManager.shared.sign(in: nil)
        heldSource.applyAccountBoundary(.signedOut)
        let heldIndex = heldSource.store.records
        VortXSyncManager.shared.launchDownloadOwner = .account(accountID(accountA))
        let heldRestored = reset(); heldRestored.maxConcurrentDownloads = 2; heldRestored.store.records = heldIndex
        heldRestored.settleLaunchBoundary()
        heldRestored.fillAvailableSlots()
        heldRestored.resume(id: heldRow.id)
        let heldAtLaunch = try held(heldRestored, heldRow)
        check("a launch whose saved account's credentials are not bound yet keeps what its sign-out held held, with its line, and requests nothing",
              heldAtLaunch && heldRestored.store.record(id: heldRow.id)?.state == .paused && asked(heldRestored) == 0)
        VortXSyncManager.shared.sign(in: accountB)
        heldRestored.credentialOwnerDidChange()
        await flush()
        let heldForOther = try held(heldRestored, heldRow)
        check("a change of credential owner to another account leaves it held and requests nothing",
              heldForOther && heldRestored.taskForRecord[heldRow.id] == nil && asked(heldRestored) == 0)
        VortXSyncManager.shared.sign(in: accountA)
        heldRestored.credentialOwnerDidChange()
        await flush()
        let heldAfterBind = try held(heldRestored, heldRow)
        check("once the credentials bind to that account, the held download starts again from its address and is held no more",
              !heldAfterBind && heldRestored.taskForRecord[heldRow.id]?.started == true && requested(heldRestored) == ["retry-held.mp4"])
        VortXSyncManager.shared.launchDownloadOwner = nil
        // The saved session names an account at launch, but its credentials never bind: the retries ran out and
        // the device stays on the signed-out device's credentials. What the device queues meanwhile is the
        // signed-out device's own and runs on those credentials; the account's own transfers keep waiting.
        VortXSyncManager.shared.sign(in: accountA)
        let unboundSource = reset(); unboundSource.maxConcurrentDownloads = 0; unboundSource.applyAccountBoundary(.account(accountID(accountA)))
        let unboundOwn = await queue(unboundSource, "unbound-own")
        let unboundIndex = unboundSource.store.records
        VortXSyncManager.shared.sign(in: nil)
        VortXSyncManager.shared.launchDownloadOwner = .account(accountID(accountA))
        let unbound = reset(); unbound.maxConcurrentDownloads = 2; unbound.store.records = unboundIndex
        unbound.settleLaunchBoundary()
        let unboundGuest = await queue(unbound, "unbound-guest")
        unbound.resume(id: unboundOwn.id)
        await flush()
        check("while a saved account's credentials never bind, a download the signed-out device queues starts on its own credentials",
              unboundGuest.ownerAccountID == nil && unbound.taskForRecord[unboundGuest.id]?.started == true)
        check("and the account's own transfer keeps waiting: only the signed-out device's download is requested",
              unbound.taskForRecord[unboundOwn.id] == nil && requested(unbound) == ["unbound-guest.mp4"])
        VortXSyncManager.shared.launchDownloadOwner = nil
        print("Native download fixture: \(failures) failures")
        exit(failures == 0 ? 0 : 1)
        #endif
    }
}
"""#
}
