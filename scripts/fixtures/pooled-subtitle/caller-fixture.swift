import Foundation

// The runner inserts the maintained Foundation-only policy and actual selected caller declarations.
// Engine/transport doubles make suspension and mount admission deterministic; they are not native proof.
// INSERT_POLICY

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    precondition(condition(), message)
}

final class Lifecycle: @unchecked Sendable {
    static let shared = Lifecycle()
    let lock = NSLock()
    var session: UInt64 = 1
    var consent: UInt64 = 1
    var allowed = true
    var epoch = UUID()
    func read<T>(_ action: (Lifecycle) -> T) -> T {
        lock.lock(); defer { lock.unlock() }; return action(self)
    }
    func revokeConsentAndRegrant() { read { $0.consent &+= 2; $0.allowed = true } }
    func replaceAccountAndReturn() { read { $0.session &+= 2 } }
    func replaceApplicationEpoch() { read { $0.epoch = UUID() } }
}
enum SourceIndexLifecycleClock {
    struct Snapshot { let sessionGeneration: UInt64; let consentGeneration: UInt64 }
    static func snapshot() -> Snapshot {
        Lifecycle.shared.read { .init(sessionGeneration: $0.session, consentGeneration: $0.consent) }
    }
}
enum MoatConsent { static var contributeAndConsume: Bool { Lifecycle.shared.read { $0.allowed } } }
enum LegacyWatchOwnership {
    static func applicationEpochIsCurrent(_ epoch: UUID) -> Bool { Lifecycle.shared.read { $0.epoch == epoch } }
}
struct PlayerLoadToken: Hashable, Sendable { let id = UUID() }
struct Meta { var videoId: String }
@MainActor final class CoreBridge { var ownerAvailable = true; var targetCurrent = true }
struct MutationTarget {
    @MainActor func stillOwnsCurrentContext(core: CoreBridge) -> Bool { core.targetCurrent }
}
struct PlayerSubtitleAlignmentOwner: Sendable {
    let applicationEpoch: UUID
    @MainActor static func capture(core: CoreBridge, target: MutationTarget) -> Self? {
        core.ownerAvailable ? .init(applicationEpoch: Lifecycle.shared.read { $0.epoch }) : nil
    }
}
// INSERT_RESULTS
@MainActor protocol PlayerEngine: AnyObject {
    var activeLoadToken: PlayerLoadToken? { get }
    var subtitleAlignmentRevision: UInt64? { get }
    func addExternalSubtitle(url: String, title: String, lang: String, completion: ((Bool) -> Void)?)
    func selectLocalExternalSubtitleAutomatically(_ source: PlayerLocalSubtitleSource,
        title: String, lang: String, owner: PlayerSubtitleAlignmentOwner?,
        expectedLoad: PlayerLoadToken, expectedRevision: UInt64,
        completion: @escaping (PlayerExternalSubtitleSelectionResult) -> Void) -> UInt64?
    func cancelAutomaticSubtitleAlignment(ifRequestGeneration: UInt64)
    func mountPreparedLocalSubtitle(_ file: URL, mount: SubtitleMountID, title: String, lang: String,
        sourcePermit: (@Sendable () -> Bool)?,
        completion: @escaping @MainActor @Sendable (Int?) -> Void) -> UInt64?
}
extension PlayerEngine {
    func reselectMountedSubtitle(_ id: SubtitleMountID) -> Bool {
        preconditionFailure("A fresh community download cannot reuse an add-on mount")
    }
}
// INSERT_PRESENTATION
// INSERT_COMPLETION

// The add-on pairing request signer is never reached: this harness runs no add-on transport.
enum VortXEdgeAuth { static func signIncludingBody(_ request: inout URLRequest) {} }

// The timing coordinator boundary, in the shapes of SubtitleTimingPlayerPort, SubtitleTimingState and
// SubtitleCandidateFallback. The double records each pick and runs its mount when the test says, the way
// the real coordinator does: an attempt number with Automatic subtitle timing on, nil with it off, and the
// pick's loading row released once its file is on screen. The callers' own fences are what is under test.
typealias SubtitleTimingDone = @MainActor @Sendable (Bool) -> Void
typealias SubtitleTimingMountAction = @MainActor (_ attempt: Int?, _ done: @escaping SubtitleTimingDone) -> Void
typealias SubtitleTimingTrackDone = @MainActor @Sendable (Int?) -> Void
typealias SubtitleTimingPreparedMountAction = @MainActor (_ file: URL, _ id: SubtitleMountID,
                                                          _ done: @escaping SubtitleTimingTrackDone) -> Void
typealias SubtitleTimingCueSource = @Sendable () -> [String]?
enum SubtitleMountKind: Hashable, Sendable { case addon, pool, file, embedded }
enum SubtitleMountBase: Hashable, Sendable { case original }
struct SubtitleMountID: Hashable, Sendable {
    let subtitleKey: String
    let base: SubtitleMountBase
}
enum SubtitleCandidateFallback { struct Candidate: Sendable { let key: String } }
typealias SubtitleCandidateProvider = @MainActor () -> [SubtitleCandidateFallback.Candidate]
enum SubtitleTimingGates {
    @MainActor static func candidates(failedKey: String, language: String, addon: [AddonSubtitle],
        pooled: [SubtitlePoolClient.PooledSubtitle], communityContentKey: String?,
        player: any PlayerEngine, load: PlayerLoadToken) -> [SubtitleCandidateFallback.Candidate] { [] }
}
extension PlayerLocalSubtitleSource {
    var subtitleTimingCues: SubtitleTimingCueSource {
        let cues: SubtitleTimingCueSource = { nil }
        return cues
    }
}
@MainActor final class SubtitleTimingCoordinator {
    struct Pick {
        let subtitleKey: String
        let kind: SubtitleMountKind
        let url: String?
        let mount: SubtitleTimingMountAction?
        let onMounted: (@MainActor () -> Void)?
        let preparesFiles: Bool
        let language: String?
        let offersCandidates: Bool
    }
    nonisolated static func poolKey(id: String) -> String { "pool:" + id }
    var picks: [Pick] = []
    var answers: [Bool] = []
    var madeFiles = 0
    func didMount(subtitleKey: String, kind: SubtitleMountKind, url: String?, eligible: Bool = true,
                  mount: SubtitleTimingMountAction?, onMounted: (@MainActor () -> Void)? = nil,
                  prepare: SubtitleTimingPreparedMountAction? = nil, cues: SubtitleTimingCueSource? = nil,
                  language: String? = nil, candidates: SubtitleCandidateProvider? = nil) {
        picks.append(.init(subtitleKey: subtitleKey, kind: kind, url: url, mount: mount, onMounted: onMounted,
                           preparesFiles: prepare != nil && cues != nil, language: language,
                           offersCandidates: candidates != nil))
    }
    func makeLocalFile(_ data: Data, format: String) -> URL? {
        madeFiles += 1
        return URL(fileURLWithPath: "/subtitle-timing-double/\(madeFiles).\(format)")
    }
    func runMount(attempt: Int?) {
        let index = picks.count - 1
        guard index >= 0, let mount = picks[index].mount else { preconditionFailure("no pick to mount") }
        mount(attempt) { [weak self] mounted in self?.mountFinished(mounted, pick: index) }
    }
    private func mountFinished(_ mounted: Bool, pick index: Int) {
        answers.append(mounted)
        if mounted { picks[index].onMounted?() }
    }
}

@MainActor final class VortXSyncManager {
    static let shared = VortXSyncManager()
    var isSignedIn = true
}
enum VXProbe {
    static func log(_ category: String, _ message: String) {}
    static func event(_ category: String, _ message: String) {}
}
enum SubtitlePoolClient {
    struct PooledSubtitle: Sendable {
        let id: Int; let contentKey: String; let lang: String; let format: String; let url: URL
    }
    // INSERT_FENCE
    // INSERT_LEDGER
    @MainActor static func downloadData(_ sub: PooledSubtitle, isSignedIn: Bool) async -> Data? {
        await withCheckedContinuation { TestTransport.pending.append($0) }
    }
    @MainActor static func download(_ sub: PooledSubtitle, isSignedIn: Bool) async -> URL? {
        await Task.yield()
        return URL(fileURLWithPath: "/owned-by-existing-pool-cache.srt")
    }
}
@MainActor enum TestTransport {
    static var pending: [CheckedContinuation<Data?, Never>] = []
    static func finish(_ data: Data?) {
        expect(pending.count == 1, "one suspended pool transport")
        pending.removeFirst().resume(returning: data)
    }
}
@MainActor class MPVMetalViewController: PlayerEngine {
    struct Request {
        let generation: UInt64
        let source: PlayerLocalSubtitleSource
        let load: PlayerLoadToken
        let revision: UInt64
        let completion: (PlayerExternalSubtitleSelectionResult) -> Void
    }
    var activeLoadToken: PlayerLoadToken? = .init()
    var subtitleAlignmentRevision: UInt64? = 1
    var localRequests: [Request] = []
    var manualAdds = 0
    var manualSucceeds = true
    var mounts = 0
    var canceled: Set<UInt64> = []
    func addExternalSubtitle(url: String, title: String, lang: String, completion: ((Bool) -> Void)?) {
        manualAdds += 1; completion?(manualSucceeds)
    }
    func selectLocalExternalSubtitleAutomatically(_ source: PlayerLocalSubtitleSource,
        title: String, lang: String, owner: PlayerSubtitleAlignmentOwner?,
        expectedLoad: PlayerLoadToken, expectedRevision: UInt64,
        completion: @escaping (PlayerExternalSubtitleSelectionResult) -> Void) -> UInt64? {
        guard source.permitsUse(), owner != nil, activeLoadToken == expectedLoad,
              subtitleAlignmentRevision == expectedRevision else { completion(.superseded); return nil }
        subtitleAlignmentRevision = expectedRevision &+ 1
        let generation = expectedRevision &+ 1
        localRequests.append(.init(generation: generation, source: source, load: expectedLoad,
            revision: generation, completion: completion))
        return generation
    }
    func cancelAutomaticSubtitleAlignment(ifRequestGeneration generation: UInt64) { canceled.insert(generation) }
    struct PreparedMount {
        let file: URL
        let mount: SubtitleMountID
        let sourcePermit: (@Sendable () -> Bool)?
        let completion: @MainActor @Sendable (Int?) -> Void
    }
    var preparedMounts: [PreparedMount] = []
    func mountPreparedLocalSubtitle(_ file: URL, mount: SubtitleMountID, title: String, lang: String,
        sourcePermit: (@Sendable () -> Bool)?,
        completion: @escaping @MainActor @Sendable (Int?) -> Void) -> UInt64? {
        preparedMounts.append(.init(file: file, mount: mount, sourcePermit: sourcePermit, completion: completion))
        return UInt64(preparedMounts.count)
    }
    func finishPreparedMount(track: Int?) {
        let pending = preparedMounts.removeFirst()
        pending.completion(pending.sourcePermit?() == false ? nil : track)
    }
    func attemptMount(_ result: PlayerExternalSubtitleSelectionResult) {
        let request = localRequests.removeFirst()
        guard !canceled.contains(request.generation), request.source.permitsUse(),
              activeLoadToken == request.load, subtitleAlignmentRevision == request.revision else {
            request.completion(.superseded); return
        }
        mounts += 1; request.completion(result)
    }
}
/// The AVPlayer engine aligns a local subtitle on its own whenever it is handed an owner, and reports no
/// verdict for it. This double records whether an owner arrived and what the caller asked for.
@MainActor final class AVPlayerEngineController: PlayerEngine {
    var activeLoadToken: PlayerLoadToken? = .init()
    var subtitleAlignmentRevision: UInt64? = 1
    var ownersSeen: [Bool] = []
    var preparedMounts = 0
    var manualAdds = 0
    func addExternalSubtitle(url: String, title: String, lang: String, completion: ((Bool) -> Void)?) {
        manualAdds += 1; completion?(false)
    }
    func selectLocalExternalSubtitleAutomatically(_ source: PlayerLocalSubtitleSource,
        title: String, lang: String, owner: PlayerSubtitleAlignmentOwner?,
        expectedLoad: PlayerLoadToken, expectedRevision: UInt64,
        completion: @escaping (PlayerExternalSubtitleSelectionResult) -> Void) -> UInt64? {
        ownersSeen.append(owner != nil)
        completion(owner == nil ? .selectedWithoutAlignment : .aligned)
        return UInt64(ownersSeen.count)
    }
    func cancelAutomaticSubtitleAlignment(ifRequestGeneration: UInt64) {}
    func mountPreparedLocalSubtitle(_ file: URL, mount: SubtitleMountID, title: String, lang: String,
        sourcePermit: (@Sendable () -> Bool)?,
        completion: @escaping @MainActor @Sendable (Int?) -> Void) -> UInt64? {
        preparedMounts += 1
        return nil
    }
}
@MainActor final class Coordinator { var player: (any PlayerEngine)? = MPVMetalViewController() }
@MainActor class HarnessState {
    let replayTools = ReplayTools()
    let coordinator = Coordinator()
    let core = CoreBridge()
    let playbackMutationTarget = MutationTarget()
    var communityContentKey: String? = "tt123:1:1"
    var curMeta: Meta? = .init(videoId: "episode-A")
    var subtitleLoadingURL: String?
    var subtitlePresentationEpoch = UUID()
    var subtitleAlignmentPresentation: SubtitleAlignmentPresentationRequest?
    // Task/cancellation storage for the actual shared invalidator. No add-on transport is invoked
    // by this pooled-caller harness; guarded-file/parser code below is production, not a facade.
    var addonSubtitlePreparationTask: Task<Void, Never>?
    var subtitlePoolRequests = SubtitlePoolClient.RequestOwnership()
    var addedPooledIDs: Set<Int> = []
    var subtitleLoadFailed = false
    var panelShowsSubtitleList = false
    var showOptions = false
    var panel: Int? = 1
    var panelRows: [Int] = []
    var notes: [String] = []
    let subtitleTiming = SubtitleTimingCoordinator()
    var subtitleTimingAttemptRequest: UInt64?
    var subtitleAlignmentNotice: String?
    var addonSubs: [AddonSubtitle] = []
    var pooledSubs: [SubtitlePoolClient.PooledSubtitle] = []
    var timingBinds = 0
    func rows(for panel: Int) -> [Int] { [] }
    func refreshPanelRowsPreservingAccessibilityFocus() {}
    func refreshAddonSubtitleRows() {}
    func bindSubtitleTiming() { timingBinds += 1 }
    func pooledLabel(_ sub: SubtitlePoolClient.PooledSubtitle) -> String { sub.lang }
    func langName(_ lang: String) -> String { lang }
    func showEngineNote(_ note: String) { notes.append(note) }
    // INSERT_INVALIDATE
    // INSERT_PUBLICATION
}
// Production PlayerScreen and TVPlayerView are value types. A class receiver here changes
// Swift's escaping-closure capture rules and wrongly rejects their unmodified caller bodies.
// Keep the receiver a struct and share only its state, like the views' reference-backed @State.
@MainActor protocol PooledPicking {
    var state: HarnessState { get }
    func selectPooledSubtitle(_ sub: SubtitlePoolClient.PooledSubtitle, auto: Bool)
}
struct ReplayTools {
    func subtitleChoiceChanged() {}
}
extension PooledPicking {
    var coordinator: Coordinator { state.coordinator }
    var core: CoreBridge { state.core }
    var playbackMutationTarget: MutationTarget { state.playbackMutationTarget }
    var communityContentKey: String? {
        get { state.communityContentKey }
        nonmutating set { state.communityContentKey = newValue }
    }
    var curMeta: Meta? {
        get { state.curMeta }
        nonmutating set { state.curMeta = newValue }
    }
    var subtitleLoadingURL: String? {
        get { state.subtitleLoadingURL }
        nonmutating set { state.subtitleLoadingURL = newValue }
    }
    var subtitlePresentationEpoch: UUID {
        get { state.subtitlePresentationEpoch }
        nonmutating set { state.subtitlePresentationEpoch = newValue }
    }
    var subtitleAlignmentPresentation: SubtitleAlignmentPresentationRequest? {
        get { state.subtitleAlignmentPresentation }
        nonmutating set { state.subtitleAlignmentPresentation = newValue }
    }
    var subtitlePoolRequests: SubtitlePoolClient.RequestOwnership {
        get { state.subtitlePoolRequests }
        nonmutating set { state.subtitlePoolRequests = newValue }
    }
    var addedPooledIDs: Set<Int> {
        get { state.addedPooledIDs }
        nonmutating set { state.addedPooledIDs = newValue }
    }
    var subtitleLoadFailed: Bool {
        get { state.subtitleLoadFailed }
        nonmutating set { state.subtitleLoadFailed = newValue }
    }
    var panelShowsSubtitleList: Bool { state.panelShowsSubtitleList }
    var showOptions: Bool { state.showOptions }
    var panel: Int? { state.panel }
    var panelRows: [Int] {
        get { state.panelRows }
        nonmutating set { state.panelRows = newValue }
    }
    var notes: [String] { state.notes }
    var subtitleTiming: SubtitleTimingCoordinator { state.subtitleTiming }
    var subtitleTimingAttemptRequest: UInt64? {
        get { state.subtitleTimingAttemptRequest }
        nonmutating set { state.subtitleTimingAttemptRequest = newValue }
    }
    var subtitleAlignmentNotice: String? {
        get { state.subtitleAlignmentNotice }
        nonmutating set { state.subtitleAlignmentNotice = newValue }
    }
    var addonSubs: [AddonSubtitle] { state.addonSubs }
    var pooledSubs: [SubtitlePoolClient.PooledSubtitle] { state.pooledSubs }
    /// Apple reports a manual failure through its notice and failed flag, Apple TV through an engine note.
    var reportedFailure: Bool { state.subtitleLoadFailed || state.subtitleAlignmentNotice != nil || !state.notes.isEmpty }
    func rows(for panel: Int) -> [Int] { state.rows(for: panel) }
    func refreshPanelRowsPreservingAccessibilityFocus() { state.refreshPanelRowsPreservingAccessibilityFocus() }
    func refreshAddonSubtitleRows() { state.refreshAddonSubtitleRows() }
    func bindSubtitleTiming() { state.bindSubtitleTiming() }
    func pooledLabel(_ sub: SubtitlePoolClient.PooledSubtitle) -> String { state.pooledLabel(sub) }
    func langName(_ lang: String) -> String { state.langName(lang) }
    func showEngineNote(_ note: String) { state.showEngineNote(note) }
    func invalidateSubtitleAlignmentPresentation() { state.invalidateSubtitleAlignmentPresentation() }
    func permitsSubtitlePublication(loadToken: PlayerLoadToken?, videoID: String?, presentationID: UUID) -> Bool {
        state.permitsSubtitlePublication(loadToken: loadToken, videoID: videoID, presentationID: presentationID)
    }
}
@MainActor struct AppleHarness: PooledPicking {
    let state = HarnessState()
    // INSERT_APPLE_CALLERS
}
@MainActor struct TVHarness: PooledPicking {
    let state = HarnessState()
    // INSERT_TV_CALLERS
}
@MainActor func settle(until predicate: () -> Bool) async {
    for _ in 0..<200 {
        if predicate() { return }
        await Task.yield()
    }
    preconditionFailure("caller failed to reach bounded deterministic suspension/settlement")
}
@MainActor func exercise<H: PooledPicking>(_ make: () -> H, label: String) async {
    let subtitle = SubtitlePoolClient.PooledSubtitle(id: 7, contentKey: "tt123:1:1", lang: "en",
        format: "srt", url: URL(string: "https://subtitles.vortx.tv/subs/tt123/7.srt")!)
    let body = Data("1\n00:00:01,000 --> 00:00:02,000\nHello\n".utf8)
    // A manual pool pick takes the same route as an automatic one: its file goes to the timing coordinator
    // as a pool mount, and nothing reaches the player until the coordinator runs the mount.
    do {
        let harness = make(); let player = harness.coordinator.player as! MPVMetalViewController
        let timing = harness.subtitleTiming
        harness.selectPooledSubtitle(subtitle, auto: false)
        await settle { TestTransport.pending.count == 1 }; TestTransport.finish(body)
        await settle { timing.picks.count == 1 }
        let pick = timing.picks[0]
        expect(pick.subtitleKey == "pool:7" && pick.kind == .pool && pick.url == subtitle.url.absoluteString
            && pick.language == "en", "manual pool pick reaches the timing coordinator as its own pool mount")
        expect(pick.preparesFiles && pick.offersCandidates, "a libmpv pick offers prepared files and the quiet check")
        expect(harness.state.timingBinds >= 1, "the pick binds the timing coordinator to the current player")
        expect(player.localRequests.isEmpty && player.preparedMounts.isEmpty && player.manualAdds == 0,
            "nothing mounts before the timing coordinator asks")
        expect(harness.subtitleLoadingURL == subtitle.url.absoluteString, "the loading row stays until the file is on screen")
        timing.runMount(attempt: 1)
        expect(player.localRequests.count == 1, "the coordinator's attempt mounts through the engine attempt")
        player.attemptMount(.failed)
        expect(timing.answers == [false] && harness.addedPooledIDs.isEmpty, "a failed mount answers the coordinator")
        expect(harness.reportedFailure, "a manual pick reports its own failure")
    }
    // Automatic timing on: the caller passes immutable data and owns its exact engine completion.
    do {
        let harness = make(); let player = harness.coordinator.player as! MPVMetalViewController
        let timing = harness.subtitleTiming
        harness.selectPooledSubtitle(subtitle, auto: true)
        await settle { TestTransport.pending.count == 1 }
        var submitted = body
        TestTransport.finish(submitted)
        submitted[submitted.startIndex] = 57
        await settle { timing.picks.count == 1 }
        timing.runMount(attempt: 1)
        expect(player.localRequests.count == 1, "Automatic timing on mounts through the engine attempt")
        expect(player.localRequests[0].source.data == body, "owned Data survives producer mutation")
        expect(player.manualAdds == 0, "automatic caller must not re-enter ordinary download/mount")
        expect(harness.subtitleTimingAttemptRequest == player.localRequests[0].generation,
            "the attempt keeps its request number so the coordinator can cancel it")
        player.attemptMount(.aligned)
        expect(timing.answers == [true] && harness.addedPooledIDs.contains(7), "aligned outcome answers and keeps the pick")
        expect(harness.subtitleLoadingURL == nil && harness.subtitleAlignmentPresentation == nil,
            "automatic success releases loading latch")
        expect(!harness.reportedFailure, "automatic success stays quiet")
    }
    // Unreliable/unsupported reference selects the requested raw subtitle through the same receipt.
    do {
        let harness = make(); let player = harness.coordinator.player as! MPVMetalViewController
        let timing = harness.subtitleTiming
        harness.selectPooledSubtitle(subtitle, auto: true)
        await settle { TestTransport.pending.count == 1 }; TestTransport.finish(body)
        await settle { timing.picks.count == 1 }; timing.runMount(attempt: 1)
        player.attemptMount(.selectedWithoutAlignment)
        expect(timing.answers == [true] && harness.addedPooledIDs.contains(7), "raw fallback stays the requested pick")
    }
    // Automatic timing off: libmpv mounts the original file under its pool key and never aligns.
    do {
        let harness = make(); let player = harness.coordinator.player as! MPVMetalViewController
        let timing = harness.subtitleTiming
        harness.selectPooledSubtitle(subtitle, auto: true)
        await settle { TestTransport.pending.count == 1 }; TestTransport.finish(body)
        await settle { timing.picks.count == 1 }; timing.runMount(attempt: nil)
        expect(player.localRequests.isEmpty && player.preparedMounts.count == 1 && timing.madeFiles == 1,
            "Automatic timing off mounts the original file without an attempt")
        expect(player.preparedMounts[0].mount == SubtitleMountID(subtitleKey: "pool:7", base: .original),
            "the original file mounts under its pool key")
        player.finishPreparedMount(track: 3)
        expect(timing.answers == [true] && harness.addedPooledIDs.contains(7) && harness.subtitleLoadingURL == nil,
            "the original file on screen keeps the pick and releases the loading row")
    }
    // The exact original source permit also reaches a queued no-alignment mount.
    do {
        let harness = make(); let player = harness.coordinator.player as! MPVMetalViewController
        let timing = harness.subtitleTiming
        harness.selectPooledSubtitle(subtitle, auto: true)
        await settle { TestTransport.pending.count == 1 }; TestTransport.finish(body)
        await settle { timing.picks.count == 1 }; timing.runMount(attempt: nil)
        expect(player.preparedMounts.first?.sourcePermit?() == true, "prepared mount carries the live source permit")
        Lifecycle.shared.revokeConsentAndRegrant()
        expect(player.preparedMounts.first?.sourcePermit?() == false, "the queued permit cannot adopt a new grant")
        player.finishPreparedMount(track: 3)
        expect(timing.answers == [false] && harness.addedPooledIDs.isEmpty, "the retired pick never registers")
    }
    // The coordinator writes the delay to zero (and Back to automatic reselects the original) before it runs the
    // mount; on the real engines both retire alignment work and move the alignment revision. The pick's fences
    // are its player, load and presentation, so each run is admitted at the revision the player has then.
    do {
        let harness = make(); let player = harness.coordinator.player as! MPVMetalViewController
        let timing = harness.subtitleTiming
        harness.selectPooledSubtitle(subtitle, auto: true)
        await settle { TestTransport.pending.count == 1 }; TestTransport.finish(body)
        await settle { timing.picks.count == 1 }
        player.subtitleAlignmentRevision = 7 // the coordinator's delay reset
        timing.runMount(attempt: 1)
        expect(player.localRequests.count == 1, "the first attempt mounts after the coordinator's own delay reset")
        player.attemptMount(.aligned)
        expect(timing.answers == [true], "the first attempt answers that it mounted")
        player.subtitleAlignmentRevision = 11 // Back to automatic: delay reset and reselect of the original
        timing.runMount(attempt: 2)
        expect(player.localRequests.count == 1, "Back to automatic runs its attempt at the current revision")
        player.attemptMount(.aligned)
        expect(timing.answers == [true, true], "the second attempt answers that it mounted")
    }
    // AVPlayer aligns on its own whenever it holds an owner and reports no verdict. Without an attempt it takes
    // the plain mount: no owner reaches it, so nothing is retimed behind a "could not check" status.
    do {
        let harness = make(); let player = AVPlayerEngineController()
        harness.coordinator.player = player
        let timing = harness.subtitleTiming
        harness.selectPooledSubtitle(subtitle, auto: true)
        await settle { TestTransport.pending.count == 1 }; TestTransport.finish(body)
        await settle { timing.picks.count == 1 }; timing.runMount(attempt: nil)
        expect(player.ownersSeen == [false] && player.preparedMounts == 0 && player.manualAdds == 0,
            "without an attempt AVPlayer is never handed an owner")
        expect(timing.answers == [true] && harness.addedPooledIDs.contains(7)
            && harness.subtitleTimingAttemptRequest == nil,
            "the plain mount keeps the pick and holds no attempt request")
        timing.runMount(attempt: 1)
        expect(player.ownersSeen == [false, true] && harness.subtitleTimingAttemptRequest == 2,
            "only an attempt hands AVPlayer its owner")
    }
    // Every original caller admission is exercised across a real async suspension.
    for mutation in 0..<8 {
        let harness = make(); let player = harness.coordinator.player as! MPVMetalViewController
        harness.selectPooledSubtitle(subtitle, auto: true)
        await settle { TestTransport.pending.count == 1 }
        switch mutation {
        case 0: harness.invalidateSubtitleAlignmentPresentation() // Off or another explicit decision.
        case 1: player.subtitleAlignmentRevision = 9 // Manual timing/track change without UI cancellation.
        case 2:
            harness.curMeta = .init(videoId: "episode-B"); player.activeLoadToken = .init()
            harness.curMeta = .init(videoId: "episode-A"); player.activeLoadToken = .init() // A-B-A.
        case 3: harness.coordinator.player = MPVMetalViewController()
        case 4: Lifecycle.shared.revokeConsentAndRegrant() // Boolean consent can return; generation cannot.
        case 5: harness.core.targetCurrent = false
        case 6: Lifecycle.shared.replaceAccountAndReturn()
        default: Lifecycle.shared.replaceApplicationEpoch()
        }
        TestTransport.finish(body)
        await settle { harness.subtitleLoadingURL == nil }
        expect(harness.subtitleTiming.picks.isEmpty && player.localRequests.isEmpty && player.manualAdds == 0,
            "stale caller cannot reach the timing coordinator or begin a mount: \(mutation)")
        expect(harness.addedPooledIDs.isEmpty && !harness.reportedFailure,
            "automatic stale decision remains silent: \(mutation)")
    }
    do {
        let harness = make(); let player = harness.coordinator.player as! MPVMetalViewController
        harness.selectPooledSubtitle(subtitle, auto: true)
        await settle { TestTransport.pending.count == 1 }; TestTransport.finish(nil)
        await settle { harness.subtitleLoadingURL == nil }
        expect(harness.subtitleTiming.picks.isEmpty && player.localRequests.isEmpty && player.manualAdds == 0
            && !harness.reportedFailure, "automatic failed body stays silent without an ordinary retry")
    }
    // The actual caller passes a live consent fence to the deferred engine consumer.
    do {
        let harness = make(); let player = harness.coordinator.player as! MPVMetalViewController
        let timing = harness.subtitleTiming
        harness.selectPooledSubtitle(subtitle, auto: true)
        await settle { TestTransport.pending.count == 1 }; TestTransport.finish(body)
        await settle { timing.picks.count == 1 }; timing.runMount(attempt: 1)
        expect(player.localRequests.count == 1, "the attempt is queued in the engine")
        Lifecycle.shared.revokeConsentAndRegrant()
        expect(!player.localRequests[0].source.permitsUse(), "queued byte consumer must see original fence retirement")
        player.attemptMount(.aligned)
        expect(player.mounts == 0 && harness.addedPooledIDs.isEmpty && timing.answers == [false],
            "revoked queued work cannot mount")
    }
    // The engine may finish a mount after the title changed under it; the caller's own fence keeps the pick out.
    do {
        let harness = make(); let player = harness.coordinator.player as! MPVMetalViewController
        let timing = harness.subtitleTiming
        harness.selectPooledSubtitle(subtitle, auto: true)
        await settle { TestTransport.pending.count == 1 }; TestTransport.finish(body)
        await settle { timing.picks.count == 1 }; timing.runMount(attempt: 1)
        harness.communityContentKey = "tt999:1:1"
        player.attemptMount(.aligned)
        expect(player.mounts == 1 && harness.addedPooledIDs.isEmpty && timing.answers == [false],
            "a mount finished for another title answers false and keeps nothing")
    }
    // A coordinator run after the pick lost its presentation, or its player, never reaches the engine.
    for mutation in 0..<2 {
        let harness = make(); let player = harness.coordinator.player as! MPVMetalViewController
        let timing = harness.subtitleTiming
        harness.selectPooledSubtitle(subtitle, auto: true)
        await settle { TestTransport.pending.count == 1 }; TestTransport.finish(body)
        await settle { timing.picks.count == 1 }
        if mutation == 0 { harness.invalidateSubtitleAlignmentPresentation() } else {
            harness.coordinator.player = MPVMetalViewController()
        }
        timing.runMount(attempt: 1)
        expect(player.localRequests.isEmpty && player.preparedMounts.isEmpty && timing.answers == [false],
            "a stale coordinator run cannot mount: \(mutation)")
    }
    // Cancel only the original engine request after download; a same-URL successor must survive.
    do {
        let harness = make(); let player = harness.coordinator.player as! MPVMetalViewController
        let timing = harness.subtitleTiming
        harness.selectPooledSubtitle(subtitle, auto: true)
        await settle { TestTransport.pending.count == 1 }; TestTransport.finish(body)
        await settle { timing.picks.count == 1 }; timing.runMount(attempt: 1)
        expect(player.localRequests.count == 1, "the attempt is queued in the engine")
        let generation = player.localRequests[0].generation
        harness.invalidateSubtitleAlignmentPresentation()
        expect(player.canceled.contains(generation), "caller must retain callee's original cancellation token")
        harness.selectPooledSubtitle(subtitle, auto: true)
        await settle { TestTransport.pending.count == 1 }
        let successor = harness.subtitleAlignmentPresentation?.id
        player.attemptMount(.aligned)
        expect(harness.subtitleAlignmentPresentation?.id == successor && harness.subtitleLoadingURL != nil,
            "late canceled completion cannot clear same-URL successor")
        expect(timing.answers == [false], "the canceled pick answers that it did not mount")
        TestTransport.finish(body)
        await settle { timing.picks.count == 2 }; timing.runMount(attempt: 2)
        expect(player.localRequests.count == 1, "the successor's attempt is queued in the engine")
        player.attemptMount(.aligned)
        expect(player.mounts == 1 && harness.addedPooledIDs.contains(7) && timing.answers == [false, true],
            "successor retains its own authority")
    }
    print("PASS actual \(label) pool callers: timing route, Data ownership, raw fallback, timing off, reset revision, AVPlayer owner, A-B-A, manual revision, engine, consent, cancellation")
}
@main struct TestMain {
    @MainActor static func main() async {
        let url = URL(string: "https://subtitles.vortx.tv/subs/7.srt")!
        expect(PlayerLocalSubtitleSource(data: Data(), format: "srt", identityURL: url,
            permitsUse: { true }) == nil, "empty body rejected")
        expect(PlayerLocalSubtitleSource(data: Data([1]), format: "html", identityURL: url,
            permitsUse: { true }) == nil, "unsupported body format rejected")
        expect(PlayerLocalSubtitleSource(data: Data([1]), format: "srt",
            identityURL: URL(fileURLWithPath: "/unowned-cache-file.srt"),
            permitsUse: { true }) == nil, "file URL does not mint a remote identity or file ownership")
        expect(PlayerLocalSubtitleSource(data: Data([1]), format: "srt", identityURL: url,
            permitsUse: { false }) == nil, "retired body cannot enter an engine")
        await exercise({ AppleHarness() }, label: "iOS/macOS")
        await exercise({ TVHarness() }, label: "tvOS")
    }
}
