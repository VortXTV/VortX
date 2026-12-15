import CryptoKit
import Foundation

/// What this device remembers about usenet releases it tried: a release whose articles were missing on every
/// provider (dead, for 30 days) and a release that played (for 14 days). The ranker sorts known-dead rows last
/// and labels both kinds; nothing is ever hidden.
///
/// A release is one post, however many NZB links reach it. An engine that advertises release outcomes returns
/// the post's hash with every create, so a second indexer's link to the same post shares a played mark once the
/// engine has read it. Without a hash a verdict is kept for the link alone.
///
/// Such an engine keeps its own book of dead and played releases (`POST /nzb/outcomes`). Its answers for the
/// links of an open source list are held here in memory only, never saved. A row lists every mirror of its
/// release: it reads played when the engine holds a played verdict for any of them, and dead only when every
/// mirror the engine answered for is dead, from the engine's answer for that very link (a dead hint, another NZB
/// of the post was dead, is never read as dead). A play this device saw after the engine's dead verdict (through
/// TorBox) still reads played. Without an engine verdict, this device's own marks decide.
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
        case dead, played
    }

    static let shared = UsenetReleaseMemory(defaults: .standard)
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

        var isEmpty: Bool { lifetime == nil || (state.releases.isEmpty && !engine.values.contains { $0 != nil }) }

        func verdict(forNZBURLs urls: [String], now: Date = Date(), includesMissing: Bool = true) -> Verdict? {
            guard !isEmpty else { return nil }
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
    /// Saves run here, one at a time and in order, outside `lock`.
    private let saver = DispatchQueue(label: "vortx.usenetReleaseMemory.save", qos: .utility)
    /// The revision the last save wrote. Read and written only on `saver`.
    private var savedRevision = 0

    init(defaults: UserDefaults) {
        self.defaults = defaults
        state = Self.load(defaults)
        engine = Engine(forgetOwed: Self.loadForgetOwed(defaults))
    }

    var revision: Int { lock.withLock { changes } }
    /// This device's own marks plus the engine verdicts the open lists were told about.
    var recordCount: Int { lock.withLock { state.releases.count + engine.answers.values.filter { $0 != nil }.count } }

    func snapshot() -> Snapshot {
        lock.withLock { Snapshot(state: state, engine: engine.answers, revision: changes, lifetime: engine.lifetime) }
    }

    func verdict(forNZBURLs urls: [String], now: Date = Date()) -> Verdict? {
        snapshot().verdict(forNZBURLs: urls, now: now)
    }

    /// Every attempt reached providers and the release's articles were missing on all of them.
    func recordDead(nzbURLs: [String], postHash: String?, now: Date = Date()) {
        record(.dead, nzbURLs: nzbURLs, postHash: postHash, now: now)
    }

    /// The release played on this device.
    func recordPlayed(nzbURLs: [String], postHash: String?, now: Date = Date()) {
        record(.played, nzbURLs: nzbURLs, postHash: postHash, now: now)
    }

    /// The release opened: tie its links to the post, and a dead verdict for it no longer holds.
    func recordOpened(nzbURLs: [String], postHash: String?, now: Date = Date(), generation: Int? = nil) {
        learnPost(nzbURLs: nzbURLs, postHash: postHash, generation: generation)
        mutate(generation: generation) { state in
            let keys = Self.attach(&state, links: nzbURLs.map(Self.linkKey), postHash: postHash, now: now)
            for key in keys where state.releases[key]?.verdict == .dead { state.releases[key] = nil }
        }
    }

    /// Tie the links to the post the engine read, without an outcome of their own.
    func link(nzbURLs: [String], postHash: String, now: Date = Date(), generation: Int? = nil) {
        learnPost(nzbURLs: nzbURLs, postHash: postHash, generation: generation)
        mutate(generation: generation) { state in _ = Self.attach(&state, links: nzbURLs.map(Self.linkKey), postHash: postHash, now: now) }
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
            ? "This device remembers releases that played for 14 days and marks them Played fine. Releases missing on all your providers are listed last and marked Unavailable for 30 days, while your providers stay the same."
            : "This device remembers releases that played for 14 days and marks them Played fine."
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
            if engine.answers.count + current.count > Self.engineCapacity { engine.answers.removeAll() }
            for (key, answer) in current {
                pending[key] = nil
                engine.stale.remove(key)
                if let hash = answer.postHash.flatMap(Self.fullPostHash) { engine.posts[key] = hash }
                if let post = answer.postHash.flatMap(Self.postKey), let old = state.links[key], old.post != post {
                    state.links[key] = nil
                    unlinked = true
                }
                // Even nil is an answer: the engine holds no current verdict.
                let verdict = answer.verdict.map {
                    EngineVerdict(verdict: $0, at: answer.at, expires: answer.expires)
                }
                engine.answers.updateValue(verdict, forKey: key)
            }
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
                engine.answers[key] = nil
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
        lock.withLock {
            if let generation, engine.generation != generation || engine.forgetOwed != nil { return }
            if engine.posts.count + keys.count > Self.engineCapacity { engine.posts.removeAll() }
            for key in keys { engine.posts[key] = hash }
        }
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
        private var keys: [String: String] = [:]

        func key(_ url: String) -> String {
            if let known = lock.withLock({ keys[url] }) { return known }
            let digest = SHA256.hash(data: Data(url.utf8))
            let key = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
            lock.withLock {
                if keys.count >= 4_096 { keys.removeAll(keepingCapacity: true) }
                keys[url] = key
            }
            return key
        }
    }

    private static let digestCache = DigestCache()
    /// How many engine answers and post hashes are held in memory before they are dropped and asked again.
    private static let engineCapacity = 4_096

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
        mutate { state in
            let keys = Self.attach(&state, links: nzbURLs.map(Self.linkKey), postHash: postHash, now: now)
            for key in keys { state.releases[key] = Record(verdict: verdict, at: now.timeIntervalSince1970) }
        }
    }

    /// The release keys these links reach after tying them to `postHash` when it is a valid hash. A link already
    /// tied to a post keeps reaching it; a link-only outcome moves to the post once the post is known.
    private static func attach(_ state: inout State, links: [String], postHash: String?, now: Date) -> Set<String> {
        let post = postHash.flatMap(postKey)
        var keys = Set<String>()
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
            case .played: return .played
            case .dead:
                dead += 1
                newestDead = max(newestDead, answer.at)
            }
        }
        let own = state.releases.isEmpty ? nil : newestRecord(in: state, keys: keys, now: now)
        if !includesMissing { return own?.verdict == .played ? .played : nil }
        if answered > 0, dead == answered {
            if let own, own.verdict == .played, own.at > newestDead { return .played }
            return .dead
        }
        return own?.verdict
    }

    private static func newestRecord(in state: State, keys: [String], now: Date) -> Record? {
        var newest: Record?
        for link in keys {
            for key in [state.links[link]?.post, "l" + link].compactMap({ $0 }) {
                guard let record = state.releases[key], isLive(record, now: now.timeIntervalSince1970) else { continue }
                if record.at > (newest?.at ?? -.infinity) { newest = record }
            }
        }
        return newest
    }

    private static func isLive(_ record: Record, now: TimeInterval) -> Bool {
        let lifetime = record.verdict == .dead ? deadLifetime : playedLifetime
        return now - record.at < lifetime
    }

    private func mutate(generation: Int? = nil, _ change: (inout State) -> Void) {
        let changed: Bool = lock.withLock {
            if let generation, engine.generation != generation || engine.forgetOwed != nil { return false }
            var next = state
            change(&next)
            next = Self.pruned(next, now: Date().timeIntervalSince1970)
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
