import CryptoKit
import Foundation

/// A direct missing verdict can retire a playback mark. A hint about another listing never does.
/// The legacy memory shares marks by post. When releaseOutcomes is enabled, the engine can only say
/// that a listing opened. Playback started requires a rendered frame for the exact indexed native create.
/// Only a matching row can read the proof. Every mirror must be missing to sink that row.
///
/// Per device, never synced. Only digests are saved: an NZB link can carry an indexer API key, so neither a
/// link nor its host is ever written. Dead verdicts are cleared when a usenet provider is added or changed
/// (a new provider may carry what the old ones lost), and the whole memory goes at an account boundary with
/// the rest of the device playback memory, the engine's own device-wide book with it
/// (`forgetAtAccountBoundary`). That forget is owed, and saved, before the engine is asked, and stays owed
/// across a quit until an engine confirms it; meanwhile nothing the engine answers is taken. Thread-safe; reads
/// never block on disk, and no thread ever waits on a save while holding the memory's lock (see `scheduleSave`).
final class UsenetReleaseMemory: @unchecked Sendable {
    enum Verdict: String, Codable, Sendable {
        case dead, played, opened
    }

    static let shared: UsenetReleaseMemory = {
        #if canImport(VortxEngine) && !VORTX_NO_EMBEDDED_SERVER && (VORTX_ENGINE_SERVER || os(macOS))
        // The package marker establishes local support. Each create still negotiates its own wire format.
        let features = ProtectedNzbControl.linked() == nil ? 0 : ProtectedNzbControl.protectedFeatures
        return UsenetReleaseMemory(defaults: .standard, nativeFeatures: features,
                                   enabled: RemoteConfig.serverSnapshot.isFeatureOn("releaseOutcomes", default: true))
        #else
        return UsenetReleaseMemory(defaults: .standard, nativeFeatures: 0)
        #endif
    }()
    static let storeKey = "vortx.usenetReleaseMemory.v1"
    /// The engine forget owed since the last account boundary: that boundary's token, saved before the engine is
    /// asked. Owed while it differs from `engineForgetPaidKey`. Neither key is ever purged with the memory.
    static let engineForgetOwedKey = "vortx.usenetReleaseMemory.engineForgetOwed"
    /// The newest owed token an engine confirmed forgetting. A separate key, so a confirmation saved late never
    /// erases a newer boundary's debt: at worst the next launch asks the engine to forget once more.
    static let engineForgetPaidKey = "vortx.usenetReleaseMemory.engineForgetPaid"
    /// Posted after every change, synchronously on the thread that made it, which is often not main: a background
    /// lookup taking the engine's answers (`UsenetReleaseOutcomes.ask`), the engine forget, a resolver recording an
    /// outcome. A subscriber that touches main-actor state must hop to main before its first closure runs, for
    /// example `.receive(on: DispatchQueue.main)` ahead of `map` or `sink`. A closure formed in a @MainActor type is
    /// main-actor isolated and traps when reached off main (the 0.5.8 build 303 crash in `SourceListModel.bind`), and
    /// a throttle or debounce further down the chain does not prevent that. Delivery stays on the changing thread so
    /// a change never waits on, or queues behind, the main thread.
    static let didChange = Notification.Name("vortx.usenetReleaseMemory.didChange")
    static let deadLifetime: TimeInterval = 30 * 86_400
    static let playedLifetime: TimeInterval = 14 * 86_400
    /// How many releases and how many links are kept, newest first. Small enough for Apple TV defaults.
    static let capacity = 600
    /// A captured snapshot the ranker reads instead of the device memory, for one synchronous scope (tests,
    /// and any caller that ranks against a fixed view).
    static let readingOverride = TaskLocal<Snapshot?>(wrappedValue: nil)

    fileprivate struct Record: Codable, Equatable, Sendable {
        var verdict: Verdict
        var at: TimeInterval
        // Only frame records have these link digest -> post digest pairs. Empty means unidentified.
        var bindings: [String: String]?

        func contradicted(by posts: [String: String], gaps: [String: TimeInterval] = [:]) -> Bool {
            bindings?.contains { key, post in
                if let named = posts[key], named != post { return true }
                return (gaps[key] ?? -.infinity) >= at.rounded(.down)
            } == true
        }
    }

    fileprivate struct Link: Codable, Equatable, Sendable {
        var post: String
        var at: TimeInterval
    }

    fileprivate struct State: Codable, Equatable, Sendable {
        /// Link digest -> the post key it reaches.
        var links: [String: Link] = [:]
        /// Post key ("p" + hash prefix) or link key ("l" + digest) -> the remembered outcome.
        var releases: [String: Record] = [:]
    }

    /// What the on-device engine answered for one listed NZB link. `verdict` is nil when the engine knows nothing
    /// standing for it (no entry, a known link, or a dead hint). Times are Unix seconds.
    struct EngineAnswer: Sendable, Equatable {
        let nzbURL: String
        /// The full post hash the engine named for the link, when it named one.
        let postHash: String?
        let verdict: Verdict?
        let at: TimeInterval
        let expires: TimeInterval
    }

    fileprivate struct EngineVerdict: Equatable, Sendable {
        let verdict: Verdict
        let at: TimeInterval
        let expires: TimeInterval
    }

    /// Every ranking snapshot belongs to one provider and account generation.
    /// Replacing this marker also retires weak readers already off the main thread.
    fileprivate final class Lifetime: Sendable, Equatable {
        static func == (lhs: Lifetime, rhs: Lifetime) -> Bool { lhs === rhs }
    }

    /// The engine's answers, in memory only. Keyed by link digest, like the saved memory.
    fileprivate struct Engine: Equatable, Sendable {
        /// Every link the engine answered for; nil when it holds no verdict for it.
        var answers: [String: EngineVerdict?] = [:]
        /// Links a play attempt may have changed in the engine's book: asked again, not trusted meanwhile.
        var stale: Set<String> = []
        /// Link digest -> the full post hash, for lookups by post. Learned from creates and answers.
        var posts: [String: String] = [:]
        /// Advances when every answer is dropped (forget, a provider change), so lists ask again.
        var generation = 0
        var lifetime = Lifetime()
        /// Whether the engine last asked marks releases missing on every provider (it advertises outcomes).
        var marksMissing = false
        /// The token of the account boundary whose forget no engine confirmed yet (saved too), nil when none is
        /// owed. While it is owed no engine answer is taken, and a lookup asks the engine to forget first.
        var forgetOwed: String?
    }

    /// A captured, immutable view for ranking work off the main thread.
    struct Snapshot: Sendable, Equatable {
        static let empty = Snapshot(state: State(), engine: [:], revision: 0)
        fileprivate let state: State
        fileprivate let engine: [String: EngineVerdict?]
        let revision: Int
        fileprivate weak var lifetime: Lifetime?
        fileprivate(set) var releaseOutcomes = false
        #if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || VORTX_PROTECTED_CONTROL_TEST
        fileprivate var owner: ProtectedNzbSession.History?
        #endif

        var isEmpty: Bool {
            #if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || VORTX_PROTECTED_CONTROL_TEST
            if let owner, !owner.isCurrent() { return true }
            #endif
            return lifetime == nil || (state.releases.isEmpty && !engine.values.contains { $0 != nil })
        }

        func verdict(forNZBURLs urls: [String], now: Date = Date(), includesMissing: Bool = true,
                     fileIdx: Int? = nil) -> Verdict? {
            guard !isEmpty else { return nil }
            #if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || VORTX_PROTECTED_CONTROL_TEST
            // A shared link is not evidence for a row with its own add-on route.
            if owner != nil && !includesMissing { return nil }
            #endif
            if releaseOutcomes {
                return UsenetReleaseMemory.scopedVerdict(in: state, engine: engine, keys: Set(urls.map(UsenetReleaseMemory.linkKey)),
                                                         fileIdx: fileIdx, at: now.timeIntervalSince1970, includesMissing: includesMissing)
            }
            return UsenetReleaseMemory.verdict(in: state, engine: engine, keys: urls.map(UsenetReleaseMemory.linkKey),
                                               now: now, includesMissing: includesMissing)
        }
    }

    private let defaults: UserDefaults
    /// Guards `state` and `changes` only. Never held across a UserDefaults call (see `scheduleSave`).
    private let lock = NSLock()
    private var state: State
    /// Never saved, except the owed forget (`engineForgetOwedKey`). Guarded by `lock`.
    private var engine: Engine
    /// Only the most recently admitted request for a link can publish its answer.
    /// Entries live until the request finishes, the link is opened, or a reset.
    private var pending: [String: UUID] = [:]
    private var changes = 0
    private let canScope: Bool
    private var scoped: Bool
    // A short-lived admission binds an actual indexed native create to the player's exact mount.
    // Keep the digest only. An automatic or relaxed selector cannot prove the original file index.
    private struct FrameAdmission {
        let key: String
        let bindings: [String: String]
    }
    private var frameAdmissions: [SHA256.Digest: FrameAdmission] = [:]

    #if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || VORTX_PROTECTED_CONTROL_TEST
    /// The local control's owner memory and the legacy disk store have
    /// independent erase receipts. Never merge their marks, posts or frames.
    private struct OwnerBook {
        let proof: ProtectedNzbSession.History
        var answers: [String: EngineVerdict?] = [:]
        var posts: [String: String] = [:]
        var frames = State()
        var admissions: [SHA256.Digest: FrameAdmission] = [:]

        mutating func reconcile(posts: [String: String], gaps: [String: TimeInterval] = [:]) {
            admissions = admissions.filter { _, admission in
                !admission.bindings.contains { key, old in posts[key].map { $0 != old } == true }
            }
            frames.releases = frames.releases.filter { !$0.value.contradicted(by: posts, gaps: gaps) }
        }
    }
    private var book: OwnerBook?

    // A provider save can retire the session even when the saved endpoints
    // are identical. Advance the revision used to publish detached rankings.
    // Never enter profile, credential or remote settings locks under `lock`.
    private func dropRetiredBook() -> Bool {
        guard let proof = lock.withLock({ book?.proof }), !proof.isCurrent() else { return false }
        return lock.withLock {
            guard book?.proof == proof else { return false }
            book = nil
            engine.lifetime = Lifetime()
            changes &+= 1
            return true
        }
    }

    func acceptsOwnerLookup(keys: [String], generation: Int, id: UUID) -> Bool {
        lock.withLock { scoped && engine.generation == generation && keys.allSatisfy { pending[$0] == id } }
    }

    func applyOwnerAnswers(_ answers: [EngineAnswer], proof: ProtectedNzbSession.History,
                           generation: Int, lookup: UUID) -> Bool {
        guard proof.isCurrent(), answers.count <= Self.engineCapacity else { return false }
        let keyed = answers.map { (Self.linkKey($0.nzbURL), $0) }
        let changed: Bool? = lock.withLock {
            guard scoped, generation == engine.generation, proof.attached, !keyed.isEmpty,
                  keyed.allSatisfy({ pending[$0.0] == lookup }) else { return nil }
            if book?.proof != proof { book = OwnerBook(proof: proof) }
            guard var next = book else { return nil }
            if max(next.answers.count, next.posts.count) + keyed.count > Self.engineCapacity {
                next.answers.removeAll()
                next.posts.removeAll()
            }
            var gaps: [String: TimeInterval] = [:]
            var posts: [String: String] = [:]
            for (key, answer) in keyed {
                pending[key] = nil
                engine.stale.remove(key)
                let post = answer.postHash.flatMap(Self.postKey)
                if let old = next.answers[key] ?? nil, old.verdict == .dead,
                   next.posts[key] == post, answer.verdict != nil, answer.at <= old.at { continue }
                if let post { posts[key] = post }
                next.posts[key] = post
                if answer.verdict == .dead { gaps[key] = answer.at }
                if let verdict = answer.verdict {
                    next.answers[key] = EngineVerdict(verdict: verdict, at: answer.at, expires: answer.expires)
                } else { next.answers[key] = nil }
            }
            next.reconcile(posts: posts, gaps: gaps)
            let changed = book?.answers != next.answers || book?.frames != next.frames
            book = next
            if changed { engine.lifetime = Lifetime(); changes &+= 1 }
            return changed
        }
        if changed == true { NotificationCenter.default.post(name: Self.didChange, object: nil) }
        return changed != nil && proof.isCurrent()
    }

    /// A create is a reason to check the saved book again, never an outcome.
    func ownerAttempt(_ proof: ProtectedNzbSession.History, generation: Int, nzbURLs: [String],
                      playbackURL: String? = nil, fileIdx: Int? = nil, postHash: String? = nil) {
        guard proof.isCurrent() else { return }
        let keys = Set(nzbURLs.map(Self.linkKey))
        let changed = lock.withLock {
            guard scoped, generation == engine.generation, proof.attached else { return false }
            if book?.proof != proof { book = OwnerBook(proof: proof) }
            // A single returned identity cannot identify every submitted mirror.
            // It only binds a mount. A lookup still has to supply any verdict.
            if playbackURL != nil, keys.count == 1, let link = keys.first,
               let post = postHash.flatMap(Self.postKey), book?.posts[link] != post {
                book?.reconcile(posts: [link: post])
                book?.answers[link] = nil
                book?.posts[link] = post
            }
            for key in keys {
                pending[key] = nil
                engine.stale.insert(key)
                if (book?.answers[key] ?? nil)?.verdict != .dead { book?.answers[key] = nil }
            }
            if let playbackURL, let key = Self.frameKey(keys: keys, fileIdx: fileIdx) {
                let bindings = Dictionary(uniqueKeysWithValues: keys.map { ($0, book?.posts[$0] ?? "") })
                if (book?.admissions.count ?? 0) >= 32 { book?.admissions.removeAll() }
                book?.admissions[SHA256.hash(data: Data(playbackURL.utf8))] = FrameAdmission(key: key, bindings: bindings)
            }
            engine.lifetime = Lifetime()
            changes &+= 1
            return true
        }
        if changed { NotificationCenter.default.post(name: Self.didChange, object: nil) }
    }
    #endif

    var releaseOutcomes: Bool { lock.withLock { scoped } }

    func setReleaseOutcomes(_ requested: Bool) {
        let enabled = requested && canScope
        #if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || VORTX_PROTECTED_CONTROL_TEST
        // RemoteConfig can close the protected gate without changing this flag.
        if dropRetiredBook() { NotificationCenter.default.post(name: Self.didChange, object: nil) }
        #endif
        let changed = lock.withLock {
            guard scoped != enabled else { return false }
            scoped = enabled
            #if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || VORTX_PROTECTED_CONTROL_TEST
            book = nil
            #endif
            pending.removeAll()
            frameAdmissions.removeAll()
            engine.answers.removeAll()
            engine.stale.removeAll()
            engine.generation &+= 1
            engine.lifetime = Lifetime()
            changes &+= 1
            return true
        }
        if changed { NotificationCenter.default.post(name: Self.didChange, object: nil) }
    }
    /// Saves run here, one at a time and in order, outside `lock`.
    private let saver = DispatchQueue(label: "vortx.usenetReleaseMemory.save", qos: .utility)
    /// The revision the last save wrote. Read and written only on `saver`.
    private var savedRevision = 0

    init(defaults: UserDefaults, nativeFeatures: UInt32? = nil, enabled: Bool = true) {
        // Standalone memories have no installed package. They opt into the stricter policy explicitly.
        canScope = nativeFeatures.map { $0 <= 7 && $0 & 1 == 1 } ?? true
        scoped = nativeFeatures != nil && canScope && enabled
        self.defaults = defaults
        state = Self.load(defaults)
        engine = Engine(forgetOwed: Self.loadForgetOwed(defaults))
    }

    var revision: Int {
        #if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || VORTX_PROTECTED_CONTROL_TEST
        _ = dropRetiredBook()
        #endif
        return lock.withLock { changes }
    }
    /// This device's own marks plus the engine verdicts the open lists were told about.
    var recordCount: Int {
        let view = snapshot()
        return view.isEmpty ? 0 : view.state.releases.count + view.engine.values.filter { $0 != nil }.count
    }

    func snapshot() -> Snapshot {
        #if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || VORTX_PROTECTED_CONTROL_TEST
        if VortxNativeServer.protectedSession != nil {
            return lock.withLock {
                Snapshot(state: book?.frames ?? State(), engine: book?.answers ?? [:], revision: changes,
                         lifetime: engine.lifetime, releaseOutcomes: scoped, owner: book?.proof)
            }
        }
        #endif
        return lock.withLock { Snapshot(state: state, engine: engine.answers, revision: changes, lifetime: engine.lifetime, releaseOutcomes: scoped) }
    }

    func verdict(forNZBURLs urls: [String], now: Date = Date()) -> Verdict? {
        snapshot().verdict(forNZBURLs: urls, now: now)
    }

    /// Every attempt reached providers and the release's articles were missing on all of them.
    func recordDead(nzbURLs: [String], postHash: String?, now: Date = Date()) {
        record(.dead, nzbURLs: nzbURLs, postHash: postHash, now: now)
    }

    private func frameBindings(_ keys: Set<String>, in state: State) -> [String: String] {
        Dictionary(uniqueKeysWithValues: keys.map { key in
            (key, engine.posts[key].flatMap(Self.postKey) ?? state.links[key]?.post ?? "")
        })
    }

    func admitFirstFrame(playbackURL: String, nzbURLs: [String], fileIdx: Int?, generation: Int) {
        guard !playbackURL.isEmpty, releaseOutcomes else { return }
        let mount = SHA256.hash(data: Data(playbackURL.utf8))
        let keys = Set(nzbURLs.map(Self.linkKey))
        lock.withLock {
            guard scoped, generation == engine.generation else { return }
            if frameAdmissions.count >= 32 { frameAdmissions.removeAll() }
            frameAdmissions[mount] = Self.frameKey(keys: keys, fileIdx: fileIdx).map {
                FrameAdmission(key: $0, bindings: frameBindings(keys, in: state))
            }
        }
    }

    func recordFirstFrame(playbackURL: String, nzbURLs: [String], fileIdx: Int?, now: Date = Date()) {
        let mount = SHA256.hash(data: Data(playbackURL.utf8))
        let keys = Set(nzbURLs.map(Self.linkKey))
        #if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || VORTX_PROTECTED_CONTROL_TEST
        if VortxNativeServer.protectedSession != nil {
            guard let proof = lock.withLock({ book?.proof }), proof.isCurrent() else { return }
            let changed = lock.withLock {
                guard scoped, book?.proof == proof, proof.attached, let admission = book?.admissions.removeValue(forKey: mount),
                      admission.key == Self.frameKey(keys: keys, fileIdx: fileIdx) else { return false }
                let at = now.timeIntervalSince1970
                for key in keys {
                    guard admission.bindings[key] == (book?.posts[key] ?? "") else { return false }
                    if let entry = book?.answers[key] ?? nil, entry.verdict == .dead,
                       at < entry.expires, entry.at >= at.rounded(.down) { return false }
                }
                guard var frames = book?.frames else { return false }
                frames.releases[admission.key] = Record(verdict: .played, at: at, bindings: admission.bindings)
                book?.frames = Self.pruned(frames, now: at)
                engine.lifetime = Lifetime()
                changes &+= 1
                return true
            }
            if changed { NotificationCenter.default.post(name: Self.didChange, object: nil) }
            return
        }
        #endif
        mutate(now: now) { state in
            guard scoped, let admission = frameAdmissions.removeValue(forKey: mount),
                  admission.key == Self.frameKey(keys: keys, fileIdx: fileIdx),
                  admission.bindings == frameBindings(keys, in: state) else { return }
            let at = now.timeIntervalSince1970
            // Engine timestamps have second precision. A gap in that second wins in either delivery order.
            for key in keys {
                if let entry = engine.answers[key] ?? nil, entry.verdict == .dead,
                   at < entry.expires, entry.at >= at.rounded(.down) { return }
            }
            state.releases[admission.key] = Record(verdict: .played, at: at,
                                                   bindings: admission.bindings)
        }
    }

    /// Legacy playback evidence has no selected-file or first-frame guarantee.
    func recordPlayed(nzbURLs: [String], postHash: String?, now: Date = Date()) {
        #if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || VORTX_PROTECTED_CONTROL_TEST
        // Disabling file-scoped history must not downgrade a protected player
        // to the device-wide persistence path.
        if VortxNativeServer.protectedSession != nil { return }
        #endif
        record(.played, nzbURLs: nzbURLs, postHash: postHash, now: now)
    }

    /// The release opened: tie its links to the post, and a dead verdict for it no longer holds.
    func recordOpened(nzbURLs: [String], postHash: String?, now: Date = Date(), generation: Int? = nil) {
        learnPost(nzbURLs: nzbURLs, postHash: postHash, generation: generation)
        mutate(generation: generation, now: now) { state in
            if scoped && Set(nzbURLs).count != 1 { return }
            let keys = Self.attach(&state, links: nzbURLs.map(Self.linkKey), postHash: postHash, now: now)
            guard !scoped else { return }
            for key in keys where state.releases[key]?.verdict == .dead { state.releases[key] = nil }
        }
    }

    /// Tie the links to the post the engine read, without an outcome of their own.
    func link(nzbURLs: [String], postHash: String, now: Date = Date(), generation: Int? = nil) {
        learnPost(nzbURLs: nzbURLs, postHash: postHash, generation: generation)
        mutate(generation: generation, now: now) { state in
            guard !scoped || Set(nzbURLs).count == 1 else { return }
            _ = Self.attach(&state, links: nzbURLs.map(Self.linkKey), postHash: postHash, now: now)
        }
    }

    /// A usenet provider was added or changed: what was missing everywhere may be found now. The engine judges
    /// its own book against the new providers, so every list asks it again.
    func clearDead() {
        retireAnswers(keepingPlayed: true)
    }

    /// The viewer's "Forget remembered releases".
    func forgetAll() {
        retireAnswers(keepingPlayed: false)
    }

    func forgetAll(ifGeneration generation: Int) {
        retireAnswers(keepingPlayed: false, generation: generation)
    }

    /// Asks the running local engine to forget its device-wide book; true when it did. Installed once at launch
    /// where an engine can run (`installEngineForget`); nil in Lite and in tests.
    typealias EngineForget = @Sendable () async -> Bool
    private static let engineForgetHook = Hook<EngineForget>()

    /// Closes every native operation of this process (a stream being played, a create being prepared) and
    /// waits until the engine took each cancel, so nothing the previous owner started is still running when the
    /// engine forgets. Installed with the engine forget (`installOperationRetirement`); nil in Lite and in tests.
    struct OperationRetirement: Sendable {
        let retire: @Sendable () -> Void
        let settle: @Sendable () async -> Void
    }
    private static let operationRetirementHook = Hook<OperationRetirement>()

    private final class Hook<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value?
        var current: Value? {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    static func installEngineForget(_ forget: @escaping EngineForget) {
        engineForgetHook.current = forget
    }

    static func installOperationRetirement(retire: @escaping @Sendable () -> Void,
                                           settle: @escaping @Sendable () async -> Void) {
        operationRetirementHook.current = OperationRetirement(retire: retire, settle: settle)
    }

    /// The account boundary. This device's marks go, and the engine's device-wide book with them, so the next
    /// account never reads what the previous one played or lost. Every native operation of the previous owner is
    /// closed first, then the forget is owed (and saved) before anything else, so a quit before the engine takes
    /// it still owes it at the next launch, and every answer the engine gave is dropped. Off the main thread the
    /// engine is asked to forget once it took the cancels of those operations; until one confirms, nothing it
    /// answers is taken and every lookup asks it to forget first (`UsenetReleaseOutcomes.ask`).
    func forgetAtAccountBoundary() {
        let retirement = Self.operationRetirementHook.current
        retirement?.retire()
        forgetPendingDiskConfirmation()
        guard let forget = Self.engineForgetHook.current else { return }
        let settle: @Sendable () async -> Void = { await retirement?.settle() }
        Task.detached(priority: .utility) { [self] in await payEngineForget(forget, settle: settle) }
    }

    /// `forgetAtAccountBoundary` with the engine calls given, awaited (tests).
    func forgetAtAccountBoundary(engineForget: @escaping EngineForget,
                                 retire: @Sendable () -> Void = {},
                                 settle: @Sendable () async -> Void = {}) async {
        retire()
        forgetPendingDiskConfirmation()
        await payEngineForget(engineForget, settle: settle)
    }

    /// Save the debt outside `lock` (see `scheduleSave`) before dropping the device and engine marks together.
    func forgetPendingDiskConfirmation() {
        let token = UUID().uuidString
        defaults.set(token, forKey: Self.engineForgetOwedKey)
        retireAnswers(keepingPlayed: false, owed: token)
    }

    /// Asks the engine to forget the book owed now, once it took the cancels of the operations that boundary
    /// closed. The debt is read before that wait and before the engine is asked, so only a forget asked after that
    /// boundary can pay it. The boundary and a lookup (`UsenetReleaseOutcomes.ask`) wait for those cancels first;
    /// the viewer's forget in settings (`UsenetReleaseOutcomes.forgetOnEngine`) pays it without waiting and relies
    /// on the engine's outcome epoch instead: a forget starts a new one, and the engine records nothing after it
    /// for a create admitted before it or for that create's stream.
    private func payEngineForget(_ forget: EngineForget, settle: @Sendable () async -> Void) async {
        guard let owed = owedEngineForget else { return }
        await settle()
        guard await forget() else { return }
        engineForgot(paying: owed)
    }

    /// The previous account's book may still be in the engine. Until an engine confirms it forgot, nothing it
    /// answers is taken (`applyEngineAnswers`), and a lookup asks it to forget first (`UsenetReleaseOutcomes.ask`).
    var engineForgetOwed: Bool { lock.withLock { engine.forgetOwed != nil } }

    /// The debt owed now, nil when none. Read it before asking the engine to forget, and pass it to
    /// `engineForgot(paying:)` once the engine confirmed.
    var owedEngineForget: String? { lock.withLock { engine.forgetOwed } }

    /// An engine confirmed a forget asked after `owed` was read. That debt is paid unless a newer account boundary
    /// owes another; the first confirmation clears it and saves that, any later one changes nothing. Returns
    /// whether nothing is owed now.
    @discardableResult
    func engineForgot(paying owed: String) -> Bool {
        let (cleared, settled): (Bool, Bool) = lock.withLock {
            guard engine.forgetOwed == owed else { return (false, engine.forgetOwed == nil) }
            engine.forgetOwed = nil
            changes &+= 1
            return (true, true)
        }
        guard cleared else { return settled }
        // Outside `lock` (see `scheduleSave`). A quit before this line owes the forget once more at the next launch.
        defaults.set(owed, forKey: Self.engineForgetPaidKey)
        // The lists rebuild, and a lookup that found the forget owed asks again.
        NotificationCenter.default.post(name: Self.didChange, object: nil)   // on this thread; see `didChange`
        return true
    }

    /// The settings note: what this device remembers. Missing releases are promised only where the local engine
    /// marks them; Lite (TorBox only) and an engine without release outcomes remember played releases only.
    static func rememberedReleasesNote(marksMissing: Bool) -> String {
        marksMissing
            ? "This device remembers openings for 14 days. Playback started means a first frame was shown. Releases missing on all your providers are listed last and marked Unavailable for 30 days, while your providers stay the same."
            : "This device remembers openings for 14 days. Playback started means a first frame was shown."
    }

    /// Whether the local engine last asked marks releases missing on every provider.
    var engineMarksMissing: Bool { lock.withLock { engine.marksMissing } }

    /// Notes what the local engine said about release outcomes: it answered (true) or does not advertise them.
    func noteEngineMarksMissing(_ marks: Bool) {
        lock.withLock { engine.marksMissing = marks }
    }

    // MARK: Engine answers (in memory only)

    func beginLookup(keys: [String], generation: Int) -> UUID? {
        lock.withLock {
            guard engine.generation == generation else { return nil }
            let id = UUID()
            for key in keys { pending[key] = id }
            return id
        }
    }

    func isPending(key: String, id: UUID) -> Bool {
        lock.withLock { pending[key] == id }
    }

    func finishLookup(keys: [String], id: UUID) {
        lock.withLock {
            for key in keys where pending[key] == id { pending[key] = nil }
        }
    }

    /// Recheck each link under the same lock that publishes its answer and
    /// drops any obsolete post association. Other links in the batch can still
    /// be current after a newer play or a separate overlapping lookup.
    func applyEngineAnswers(_ answers: [EngineAnswer], generation: Int? = nil, lookup: UUID? = nil) {
        let keyed = answers.map { (Self.linkKey($0.nzbURL), $0) }
        let (changed, save): (Bool, Bool) = lock.withLock {
            guard engine.forgetOwed == nil, generation == nil || generation == engine.generation else {
                return (false, false)
            }
            let current = keyed.filter { lookup == nil || pending[$0.0] == lookup }
            guard !current.isEmpty else { return (false, false) }
            let before = engine.answers
            var unlinked = false
            var posts: [String: String] = [:]
            var gaps: [String: TimeInterval] = [:]
            if engine.answers.count + current.count > Self.engineCapacity { engine.answers.removeAll() }
            for (key, answer) in current {
                pending[key] = nil
                engine.stale.remove(key)
                let hash = answer.postHash.flatMap(Self.fullPostHash)
                if scoped, let old = engine.answers[key] ?? nil, old.verdict == .dead,
                   hash == engine.posts[key], answer.at <= old.at, answer.verdict != nil { continue }
                if let hash { engine.posts[key] = hash }
                if let post = hash.flatMap(Self.postKey) {
                    posts[key] = post
                    if let old = state.links[key], old.post != post {
                        state.links[key] = nil
                        unlinked = true
                    }
                }
                if answer.verdict == .dead { gaps[key] = answer.at }
                // Even nil is an answer: the engine holds no current verdict.
                let verdict = answer.verdict.map {
                    EngineVerdict(verdict: $0, at: answer.at, expires: answer.expires)
                }
                engine.answers.updateValue(verdict, forKey: key)
            }
            frameAdmissions = frameAdmissions.filter { _, admission in
                !admission.bindings.contains { key, old in posts[key].map { $0 != old } == true }
            }
            let count = state.releases.count
            state.releases = state.releases.filter { !$0.value.contradicted(by: posts, gaps: gaps) }
            if state.releases.count != count { unlinked = true }
            if engine.posts.count > Self.engineCapacity { engine.posts.removeAll() }
            guard unlinked || before != engine.answers else { return (false, false) }
            changes &+= 1
            return (true, unlinked)
        }
        if save { scheduleSave() }
        if changed { NotificationCenter.default.post(name: Self.didChange, object: nil) }
    }

    /// Invalidate an earlier lookup before telling lists to ask about a new play.
    func engineAnswersStale(nzbURLs: [String], generation: Int? = nil) {
        let keys = nzbURLs.map(Self.linkKey)
        let changed = lock.withLock {
            if let generation, engine.generation != generation || engine.forgetOwed != nil { return false }
            var notify = false
            for key in keys {
                if pending.removeValue(forKey: key) != nil { notify = true }
                if engine.stale.insert(key).inserted { notify = true }
                if !scoped || (engine.answers[key] ?? nil)?.verdict != .dead { engine.answers[key] = nil }
            }
            if notify { changes &+= 1 }
            return notify
        }
        if changed { NotificationCenter.default.post(name: Self.didChange, object: nil) }
    }

    /// Links to ask the engine about again, by link digest.
    func staleEngineLinks() -> Set<String> { lock.withLock { engine.stale } }

    /// Advances whenever every engine answer was dropped; a list that saw another value asks again.
    var engineGeneration: Int { lock.withLock { engine.generation } }

    /// The full post hash each link is known to reach, in order, for a lookup by post.
    func knownPostHashes(forNZBURLs urls: [String]) -> [String?] {
        let keys = urls.map(Self.linkKey)
        return lock.withLock { keys.map { engine.posts[$0] } }
    }

    /// A synchronous observer must never see a new generation with old marks.
    /// Retire both under one lock. Defaults and notification observers run outside it.
    private func retireAnswers(keepingPlayed: Bool, owed: String? = nil, generation: Int? = nil) {
        let needsSave: Bool? = lock.withLock {
            if let generation, generation != engine.generation { return nil }
            let previous = state
            if keepingPlayed {
                state.releases = state.releases.filter { $0.value.verdict != .dead }
                state = Self.pruned(state, now: Date().timeIntervalSince1970)
            } else {
                state = State()
                engine.posts.removeAll()
            }
            if let owed { engine.forgetOwed = owed }
            #if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || VORTX_PROTECTED_CONTROL_TEST
            book = nil
            #endif
            frameAdmissions.removeAll()
            pending.removeAll()
            engine.answers.removeAll()
            engine.stale.removeAll()
            engine.generation &+= 1
            engine.lifetime = Lifetime()
            changes &+= 1
            return state != previous
        }
        guard let needsSave else { return }
        if needsSave { scheduleSave() }
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    private func learnPost(nzbURLs: [String], postHash: String?, generation: Int? = nil) {
        guard let hash = postHash.flatMap(Self.fullPostHash) else { return }
        let keys = nzbURLs.map(Self.linkKey)
        let changed = lock.withLock {
            if let generation, engine.generation != generation || engine.forgetOwed != nil { return false }
            guard !scoped || Set(keys).count == 1 else { return false }
            let previous = engine.answers.count
            if engine.posts.count + keys.count > Self.engineCapacity { engine.posts.removeAll() }
            for key in keys {
                if scoped && engine.posts[key] != hash { engine.answers[key] = nil }
                engine.posts[key] = hash
            }
            guard previous != engine.answers.count else { return false }
            changes &+= 1
            return true
        }
        if changed { NotificationCenter.default.post(name: Self.didChange, object: nil) }
    }

    /// Returns once every change made before the call is saved. It suspends instead of blocking a thread, so it
    /// is safe on the main actor. Tests use it before reading the saved value or opening a second memory on the
    /// same defaults; the app never needs to wait for a save.
    func savesWritten() async {
        await withCheckedContinuation { (finished: CheckedContinuation<Void, Never>) in
            saver.async { finished.resume() }
        }
    }

    // MARK: Provider changes

    /// One enabled provider as the memory compares it: host (trimmed, case-insensitive), port, user and TLS.
    static func providerIdentity(host: String, port: Int, username: String, useSSL: Bool) -> String {
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return [host, String(port), username, useSSL ? "tls" : "plain"].map { "\($0.utf8.count):\($0)" }.joined()
    }

    /// True when `current` holds a provider `previous` did not: an added, edited or re-enabled one. Removing or
    /// reordering providers cannot make a missing release appear.
    static func providersAddedOrChanged(previous: [String], current: [String]) -> Bool {
        !Set(current).isSubset(of: Set(previous))
    }

    // MARK: Keys

    /// The saved form of an NZB link: a digest, never the link. Ranking asks for the same links on every list
    /// rebuild, so recent digests are kept in memory (never saved).
    static func linkKey(_ url: String) -> String {
        digestCache.key(url)
    }

    private final class DigestCache: @unchecked Sendable {
        private let lock = NSLock()
        // Cache the same bytes we digest. Two canonically equivalent URL paths may be different files.
        private var keys: [Data: String] = [:]

        func key(_ url: String) -> String {
            let bytes = Data(url.utf8)
            if let known = lock.withLock({ keys[bytes] }) { return known }
            let digest = SHA256.hash(data: bytes)
            let key = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
            lock.withLock {
                if keys.count >= 4_096 { keys.removeAll(keepingCapacity: true) }
                keys[bytes] = key
            }
            return key
        }
    }

    private static let digestCache = DigestCache()
    /// How many engine answers and post hashes are held in memory before they are dropped and asked again.
    static let engineCapacity = 4_096

    private static func fullPostHash(_ hash: String) -> String? {
        guard hash.utf8.count == 64, hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            return nil
        }
        return hash
    }

    private static func postKey(_ hash: String) -> String? {
        fullPostHash(hash).map { "p" + $0.prefix(32) }
    }

    // MARK: Internals

    private func record(_ verdict: Verdict, nzbURLs: [String], postHash: String?, now: Date) {
        mutate(now: now) { state in
            guard !scoped || verdict != .played else { return }
            let keys = Self.attach(&state, links: nzbURLs.map(Self.linkKey), postHash: postHash, now: now)
            for key in keys { state.releases[key] = Record(verdict: verdict, at: now.timeIntervalSince1970) }
        }
    }

    /// The release keys these links reach after tying them to `postHash` when it is a valid hash. A link already
    /// tied to a post keeps reaching it; a link-only outcome moves to the post once the post is known.
    private static func attach(_ state: inout State, links: [String], postHash: String?, now: Date) -> Set<String> {
        let post = postHash.flatMap(postKey)
        var keys = Set<String>()
        if let post {
            let named = Dictionary(uniqueKeysWithValues: Set(links).map { ($0, post) })
            state.releases = state.releases.filter { !$0.value.contradicted(by: named) }
        }
        for link in links {
            if let post {
                state.links[link] = Link(post: post, at: now.timeIntervalSince1970)
                if let linkOnly = state.releases.removeValue(forKey: "l" + link),
                   linkOnly.at > (state.releases[post]?.at ?? -.infinity) {
                    state.releases[post] = linkOnly
                }
                keys.insert(post)
            } else if let known = state.links[link]?.post {
                keys.insert(known)
            } else {
                keys.insert("l" + link)
            }
        }
        return keys
    }

    /// One row's verdict from the links it lists (every mirror of its release). Played when the engine holds a
    /// played verdict for any of them. Dead only when every link the engine answered for is dead (a link it has
    /// not judged yet, never asked or asked again, does not count): another mirror may still play. A played mark
    /// this device made after the engine's newest dead verdict wins over it (the release played through TorBox).
    /// Without an engine verdict, this device's own newest mark decides.
    // A create with multiple mirrors does not identify the successful mirror. A frame belongs to the
    // exact row and file, never to its siblings, its post or every link in the submitted list.
    private static func frameKey(keys: Set<String>, fileIdx: Int?) -> String? {
        guard let fileIdx, fileIdx >= 0, (1...32).contains(keys.count) else { return nil }
        return "f" + linkKey(String(fileIdx) + "|" + keys.sorted().joined(separator: ","))
    }

    private static func scopedVerdict(in state: State, engine: [String: EngineVerdict?], keys: Set<String>,
                                      fileIdx: Int?, at: TimeInterval, includesMissing: Bool) -> Verdict? {
        guard !keys.isEmpty else { return nil }
        var missing = 0
        var lastGap = -TimeInterval.infinity
        var opened = false
        for key in keys {
            guard let entry = engine[key] ?? nil, entry.at <= at, at < entry.expires else { continue }
            if entry.verdict == .dead {
                if includesMissing { missing += 1; lastGap = max(lastGap, entry.at) }
            } else { opened = true }
        }
        if !state.releases.isEmpty, let key = frameKey(keys: keys, fileIdx: fileIdx),
           let frame = state.releases[key], frame.verdict == .played, let bindings = frame.bindings,
           keys == Set(bindings.keys), frame.at <= at, isLive(frame, now: at),
           frame.at.rounded(.down) > lastGap { return .played }
        if missing == keys.count { return .dead }
        return missing == 0 && opened ? .opened : nil
    }

    private static func verdict(in state: State, engine: [String: EngineVerdict?], keys: [String], now: Date,
                                includesMissing: Bool) -> Verdict? {
        let seconds = now.timeIntervalSince1970
        var answered = 0
        var dead = 0
        var newestDead = -TimeInterval.infinity
        for key in keys {
            guard let entry = engine[key] else { continue }
            answered += 1
            guard let answer = entry, seconds < answer.expires else { continue }
            switch answer.verdict {
            case .played, .opened: return .played
            case .dead:
                dead += 1
                newestDead = max(newestDead, answer.at)
            }
        }
        let own = state.releases.isEmpty ? nil : newestRecord(in: state, engine: engine, keys: keys, now: now)
        if !includesMissing { return own?.verdict == .played ? .played : nil }
        if answered > 0, dead == answered {
            if let own, own.verdict == .played, own.at > newestDead { return .played }
            return .dead
        }
        return own?.verdict
    }

    private static func newestRecord(in state: State, engine: [String: EngineVerdict?], keys: [String], now: Date) -> Record? {
        var newest: Record?
        for link in keys {
            for key in [state.links[link]?.post, "l" + link].compactMap({ $0 }) {
                guard let record = state.releases[key], isLive(record, now: now.timeIntervalSince1970) else { continue }
                // A direct neutral answer is stronger than a legacy sibling's post-only positive.
                if key.hasPrefix("p"), record.verdict == .played, case .some(.none) = engine[link] { continue }
                if record.at > (newest?.at ?? -.infinity) { newest = record }
            }
        }
        return newest
    }

    private static func isLive(_ record: Record, now: TimeInterval) -> Bool {
        let lifetime = record.verdict == .dead ? deadLifetime : playedLifetime
        return now - record.at < lifetime
    }

    private func mutate(generation: Int? = nil, now: Date, _ change: (inout State) -> Void) {
        let changed: Bool = lock.withLock {
            if let generation, engine.generation != generation || engine.forgetOwed != nil { return false }
            var next = state
            change(&next)
            next = Self.pruned(next, now: now.timeIntervalSince1970)
            guard next != state else { return false }
            state = next
            changes &+= 1
            return true
        }
        guard changed else { return }
        scheduleSave()
        NotificationCenter.default.post(name: Self.didChange, object: nil)   // on this thread; see `didChange`
    }

    /// CRITICAL (the Beta 10 Apple TV launch freeze, Keychain.swift): a UserDefaults write posts
    /// `UserDefaults.didChangeNotification`, and the settings sync observes it on the main queue, so the writing
    /// thread waits until the main thread has run that observer. The routed resolver changes this memory off the
    /// main thread while the main thread reads it under `lock` for every source row. A write made under `lock`
    /// would wait for a main thread that is itself waiting for `lock`. So every save runs here, on `saver`,
    /// outside `lock`, and writes the newest state: saves never land out of order, and a burst of changes is
    /// written once. Nothing ever waits on `saver` synchronously.
    private func scheduleSave() {
        saver.async { [self] in
            let (latest, revision) = lock.withLock { (state, changes) }
            guard revision != savedRevision else { return }
            savedRevision = revision
            Self.save(latest, to: defaults)
        }
    }

    /// Drops expired outcomes and links, then keeps the newest `capacity` of each. Pruning uses the wall clock
    /// with the longest lifetime as the floor, so a record stamped in the future (a test clock) is kept.
    private static func pruned(_ state: State, now: TimeInterval) -> State {
        var next = state
        next.releases = next.releases.filter { isLive($0.value, now: max(now, $0.value.at)) }
        next.links = next.links.filter { now - $0.value.at < deadLifetime || $0.value.at > now }
        if next.releases.count > capacity {
            let kept = next.releases.sorted { $0.value.at > $1.value.at }.prefix(capacity)
            next.releases = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }
        if next.links.count > capacity {
            let kept = next.links.sorted { $0.value.at > $1.value.at }.prefix(capacity)
            next.links = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }
        return next
    }

    /// The saved debt: owed while the owed token differs from the paid one. A value this build cannot read is
    /// owed too, under a fixed token, so a damaged value costs one more forget rather than taking a stale book.
    private static func loadForgetOwed(_ defaults: UserDefaults) -> String? {
        guard let saved = defaults.object(forKey: engineForgetOwedKey) else { return nil }
        let owed = saved as? String ?? "unreadable"
        return owed == defaults.string(forKey: engineForgetPaidKey) ? nil : owed
    }

    /// Reads the saved memory entry by entry: one entry this build cannot read (an unknown verdict, a damaged
    /// value) is dropped, and the rest is kept.
    private static func load(_ defaults: UserDefaults) -> State {
        guard let data = defaults.data(forKey: storeKey),
              let saved = try? JSONDecoder().decode(SavedState.self, from: data) else { return State() }
        let state = State(links: (saved.links ?? [:]).compactMapValues(\.value),
                          releases: (saved.releases ?? [:]).compactMapValues(\.value))
        return pruned(state, now: Date().timeIntervalSince1970)
    }

    /// One saved value, or nil when it cannot be read.
    private struct Lossy<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
    }

    private struct SavedState: Decodable {
        var links: [String: Lossy<Link>]?
        var releases: [String: Lossy<Record>]?
    }

    private static func save(_ state: State, to defaults: UserDefaults) {
        if state.links.isEmpty && state.releases.isEmpty {
            defaults.removeObject(forKey: storeKey)
        } else if let data = try? JSONEncoder().encode(state) {
            defaults.set(data, forKey: storeKey)
        }
    }
}
