// Inert native installation/profile environment for the mechanically extracted production owner check.
import Foundation
import Combine
import os

enum RemoteConfig {
    #if VORTX_PROTECTED_CONTROL_TEST
    static let repair = OSAllocatedUnfairLock<UUID?>(initialState: UUID())
    static var verifiedArchiveRepairGate: UUID? {
        protectedUsenetGate == nil ? nil : repair.withLock { $0 }
    }
    static var protectedUsenetGate: UUID? {
        MobileProbe.enabled.withLock { $0 } ? MobileProbe.gate.withLock { $0 } : nil
    }
    #endif
    static let segment = OSAllocatedUnfairLock(initialState: false)
    struct Snapshot {
        func isFeatureOn(_ key: String, default fallback: Bool) -> Bool {
            #if VORTX_PROTECTED_CONTROL_TEST
            if key == "protectedUsenetControl" { return MobileProbe.enabled.withLock { $0 } }
            #endif
            if key == "releaseOutcomes" { return fallback }
            precondition(key == "usenetSegmentHealth" && fallback)
            return RemoteConfig.segment.withLock { $0 }
        }
    }
    static let snapshot = Snapshot()
    static let serverSnapshot = Snapshot()
}
enum DiagnosticsLog {
    static let warnings = OSAllocatedUnfairLock(initialState: [String]())
    static func log(_ category: String, _ message: String) {
        warnings.withLock { $0.append(category + " " + message) }
    }
}

final class CredentialScopeRegistry: @unchecked Sendable {
    enum Scope: Equatable, Sendable { case signedOutDevice, account(UUID) }
    struct Capture: Sendable, Equatable {
        let generation: UUID
        var scope: Scope = .account(UUID(uuidString: "10000000-0000-0000-0000-000000000000")!)
    }
    static let shared = CredentialScopeRegistry()
    private let lock = NSLock()
    private var generation = UUID()
    func capture() -> Capture { lock.withLock { .init(generation: generation) } }
    func isCurrent(_ capture: Capture) -> Bool { lock.withLock { capture.generation == generation } }
    func retire() { lock.withLock { generation = UUID() } }
}
@MainActor final class ProfileStore {
    static let shared = ProfileStore()
    struct Profile {
        var id = UUID()
        var isKids = false
        var disabledAddons: [String]?
        var isOwner = false
        var usesOwnAccount = false
        #if VORTX_PROTECTED_CONTROL_TEST
        var addonPreferences: ProfileAddonPreferences? = .init()
        #endif
    }
    @Published var profiles: [Profile] = [Profile()]
    @Published var activeID: UUID? {
        didSet { if let activeID { profiles[0].id = activeID } }
    }
    @Published var pickedThisLaunch = true
    init() { activeID = profiles[0].id }
    var active: Profile? {
        get { profiles.first }
        set { profiles = newValue.map { [$0] } ?? [] }
    }
    private var manualPicker = false
    var needsPicker: Bool {
        get { !pickedThisLaunch && (manualPicker || profiles.count > 1) }
        set {
            manualPicker = newValue
            pickedThisLaunch = !newValue
        }
    }
}
#if VORTX_PROTECTED_CONTROL_TEST
typealias UserProfile = ProfileStore.Profile
#endif
@MainActor final class CoreBridge {
    static let shared = CoreBridge()
    var generation = UUID()
    var resolveJob = UUID()
    #if NZB_OPERATION_FIXTURE
    var indexerRevision = 1
    func indexerRefusalScope(for titleID: String) -> Data? {
        guard let profile = ProfileStore.shared.activeID else { return nil }
        return UsenetIndexerRefusals.scope(owner: CredentialScopeRegistry.shared.capture().generation.uuidString,
                                           profile: profile, revision: indexerRevision, title: titleID)
    }
    #endif
}
struct PlaybackMutationTarget: Sendable {
    let generation: UUID
    @MainActor static func capture(core: CoreBridge) -> Self { .init(generation: core.generation) }
    @MainActor func stillOwnsCurrentContext(core: CoreBridge) -> Bool { core.generation == generation }
}
#if NZB_OPERATION_FIXTURE
typealias CoreStream = FixtureStream
typealias DebridEpisode = UsenetNodeClient.Selection.Episode
typealias DebridCoordinator = CoordinatorFixture
actor FixtureWarmGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var entered = false
    func wait() async {
        entered = true
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { continuation?.resume(); continuation = nil }
}
enum DebridService: String, Sendable, CaseIterable {
    case torBox
    var poolProviderTag: String { "tb" }
}
@MainActor final class FixtureEvidenceCache {
    private(set) var snapshotReads = 0
    var providerSnapshot: DebridProviderSnapshot {
        snapshotReads += 1
        return .init(hashes: ["cached"], tags: ["cached": "tb"], revision: DebridKeys.shared.revision,
                     owner: UsenetLocalResolver.captureNativeOwner())
    }
}
enum DebridError: Error, Equatable { case noKey, sessionChanged, notReady, notCached, providerError(String) }
enum DebridPlaybackAvailability {
    struct Availability { let canResolveUsenetRemotely = true }
    static let shared = Availability()
}
enum UsenetProviderStore { static let isConfigured = false }
/// Every update one wait published, in order.
final class FixtureWaitUpdates: @unchecked Sendable {
    private let lock = NSLock()
    private var updates: [TorBoxUsenetWait.Update] = []
    func append(_ update: TorBoxUsenetWait.Update) { lock.withLock { updates.append(update) } }
    func snapshot() -> [TorBoxUsenetWait.Update] { lock.withLock { updates } }
}
actor FixtureCloudResolver {
    static let shared = FixtureCloudResolver()
    private(set) var calls = 0
    private var outputGate: FixtureWarmGate?
    private var existingJob = false
    private var delay: Duration?
    private var responseError: DebridError?
    func setExistingJob(_ value: Bool) { existingJob = value }
    func setDelay(_ value: Duration?) { delay = value }
    func setError(_ value: DebridError?) { responseError = value }
    func hasJob(nzbURL: String, knownHash: String?) -> Bool { existingJob }
    func isWaiting(nzbURL: String, knownHash: String?) -> Bool { existingJob && responseError == .notReady }
    /// Whether the last cloud resolve was allowed to start a new provider download.
    var lastAllowCreate: Bool?
    /// The account's one fallback download per NZB. Shared like the real ledger, so a rebuilt coordinator
    /// sees an earlier claim. Like the real ledger, only a create TorBox acknowledged spends a claim: here a
    /// provider error stands for a failed or refused create, anything else for an acknowledged one.
    private var fallbackClaims: Set<String> = []
    private var spentFallbackClaims: Set<String> = []
    func claimFallbackCreate(nzbURL: String, knownHash: String?) -> Bool {
        fallbackClaims.insert(knownHash ?? nzbURL).inserted
    }
    func releaseFallbackCreate(nzbURL: String, knownHash: String?) {
        let key = knownHash ?? nzbURL
        if !spentFallbackClaims.contains(key) { fallbackClaims.remove(key) }
    }
    /// Whether the last cloud resolve carried a viewer's wait.
    var lastHadWait: Bool?
    func gateOutput(_ gate: FixtureWarmGate?) { outputGate = gate }
    func resolve(nzbUrl: String, knownHash: String?, fileMustInclude: String?, fileIdx: Int?, episode: DebridEpisode?,
                 allowCreate: Bool = true,
                 ownerIsCurrent: @escaping @Sendable () async -> Bool = { true },
                 wait: TorBoxUsenetWait? = nil) async throws -> URL {
        guard await ownerIsCurrent() else { throw CancellationError() }
        calls += 1
        lastAllowCreate = allowCreate
        lastHadWait = wait != nil
        // Back before the wait started: nothing is sent, as in the real resolver.
        if wait?.token.isStopped == true { throw CancellationError() }
        // Mirrors the real resolver: with no job to reuse, a withheld create is "not cached".
        if !allowCreate, !existingJob { throw DebridError.notCached }
        if allowCreate, !existingJob, (responseError == nil || responseError == .notReady) {
            spentFallbackClaims.insert(knownHash ?? nzbUrl)
        }
        if let delay { try await Task.sleep(for: delay) }
        if responseError == .notReady { wait?.onUpdate(.stillPreparing(nil)) }
        if let responseError { throw responseError }
        let gate = outputGate; outputGate = nil
        await gate?.wait()
        guard await ownerIsCurrent() else { throw CancellationError() }
        wait?.onUpdate(.ready)
        return URL(string: "https://fixture.invalid/cloud")!
    }
}
actor ProviderCircuitBreaker {
    enum Phase { case resolve }
    static let shared = ProviderCircuitBreaker()
    private var admissionGate: FixtureWarmGate?
    func gateAdmission(_ gate: FixtureWarmGate?) { admissionGate = gate }
    func shouldAttempt(provider: String, sourceID: String) async -> Bool {
        let gate = admissionGate; admissionGate = nil
        await gate?.wait()
        return true
    }
    func recordSuccess(provider: String, sourceID: String) {}
}
struct FixtureStream: Sendable, Equatable {
    var url: String?
    var infoHash: String?
    var vortxProvider: String?
    var mediaServerSelectionID: UUID?
    var mediaServerPlaybackURL: URL?
    var communityPlaybackGrant: UUID?
    var installedServiceID: UUID? = nil
    var indexerEvidence: IndexerEvidence?
    let usenetURLs: [String]
    let servers: [String]?
    var usenetServers: [String] { UsenetStreamValidation.nntpServers(servers) }

    init(usenetURLs: [String], usenetServers: [String], fileIdx: Int?, fileMustInclude: String?) {
        self.usenetURLs = usenetURLs
        self.servers = usenetServers
        self.fileIdx = fileIdx
        self.fileMustInclude = fileMustInclude
    }
    let fileIdx: Int?
    let fileMustInclude: String?
    var isUsenet: Bool { url == nil && !usenetURLs.isEmpty }
    var isTorrent: Bool { url == nil && infoHash != nil && usenetURLs.isEmpty }
    var usenetKnownHash: String? { nil }
}
final class FixtureProbeLines: @unchecked Sendable {
    static let shared = FixtureProbeLines()
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.withLock { lines.append(line) } }
    var snapshot: [String] { lock.withLock { lines } }
}
enum DebridProbe {
    static func log(_ category: String, _ text: String) { FixtureProbeLines.shared.append(category + " " + text) }
    static func h8(_ text: String) -> String { "fixture" }
    static func since(_ start: Date) -> Int { 0 }
    static func usenetFailure(_ error: Error) -> String { UsenetNodeClient.failureReason(error) }
}
#if !VORTX_PROTECTED_CONTROL_TEST
enum StremioServer {
    nonisolated(unsafe) static var usenetEndpoint: UsenetNodeClient.Endpoint?
}
#endif
extension DebridPlaybackRef {
    init(nativeUsenetLease: UsenetNodeClient.OperationLease?) {
        self.init(url: URL(string: "http://127.0.0.1:1/nzb/stream")!, service: .torBox, infoHash: "",
                  torrentId: nil, fileId: nil, fileIdx: nil, nativeUsenetLease: nativeUsenetLease)
    }
}
#endif
