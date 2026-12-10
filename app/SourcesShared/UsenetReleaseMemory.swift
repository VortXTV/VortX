import CryptoKit
import Foundation

/// What this device remembers about usenet releases it tried: a release whose articles were missing on every
/// provider (dead, for 30 days) and a release that played (for 14 days). The ranker sorts known-dead rows last
/// and labels both kinds; nothing is ever hidden.
///
/// A release is one post, however many NZB links reach it. An engine that advertises release outcomes returns
/// the post's hash with every create, so a second indexer's link to the same post shares the verdict once the
/// engine has read it. Without a hash a verdict is kept for the link alone.
///
/// Per device, never synced. Only digests are saved: an NZB link can carry an indexer API key, so neither a
/// link nor its host is ever written. Dead verdicts are cleared when a usenet provider is added or changed
/// (a new provider may carry what the old ones lost), and the whole memory goes at an account boundary with
/// the rest of the device playback memory. Thread-safe; reads never block on disk, and no thread ever waits
/// on a save while holding the memory's lock (see `scheduleSave`).
final class UsenetReleaseMemory: @unchecked Sendable {
    enum Verdict: String, Codable, Sendable {
        case dead, played
    }

    static let shared = UsenetReleaseMemory(defaults: .standard)
    static let storeKey = "vortx.usenetReleaseMemory.v1"
    /// Posted after every change, from the thread that made it.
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

    /// A captured, immutable view for ranking work off the main thread.
    struct Snapshot: Sendable, Equatable {
        static let empty = Snapshot(state: State(), revision: 0)
        fileprivate let state: State
        let revision: Int

        var isEmpty: Bool { state.releases.isEmpty }

        func verdict(forNZBURLs urls: [String], now: Date = Date()) -> Verdict? {
            guard !state.releases.isEmpty else { return nil }
            return UsenetReleaseMemory.verdict(in: state, keys: urls.map(UsenetReleaseMemory.linkKey), now: now)
        }
    }

    private let defaults: UserDefaults
    /// Guards `state` and `changes` only. Never held across a UserDefaults call (see `scheduleSave`).
    private let lock = NSLock()
    private var state: State
    private var changes = 0
    /// Saves run here, one at a time and in order, outside `lock`.
    private let saver = DispatchQueue(label: "vortx.usenetReleaseMemory.save", qos: .utility)
    /// The revision the last save wrote. Read and written only on `saver`.
    private var savedRevision = 0

    init(defaults: UserDefaults) {
        self.defaults = defaults
        state = Self.load(defaults)
    }

    var revision: Int { lock.withLock { changes } }
    var recordCount: Int { lock.withLock { state.releases.count } }

    func snapshot() -> Snapshot {
        lock.withLock { Snapshot(state: state, revision: changes) }
    }

    func verdict(forNZBURLs urls: [String], now: Date = Date()) -> Verdict? {
        lock.withLock {
            guard !state.releases.isEmpty else { return nil }
            return Self.verdict(in: state, keys: urls.map(Self.linkKey), now: now)
        }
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
    func recordOpened(nzbURLs: [String], postHash: String?, now: Date = Date()) {
        mutate { state in
            let keys = Self.attach(&state, links: nzbURLs.map(Self.linkKey), postHash: postHash, now: now)
            for key in keys where state.releases[key]?.verdict == .dead { state.releases[key] = nil }
        }
    }

    /// Tie the links to the post the engine read, without an outcome of their own.
    func link(nzbURLs: [String], postHash: String, now: Date = Date()) {
        mutate { state in _ = Self.attach(&state, links: nzbURLs.map(Self.linkKey), postHash: postHash, now: now) }
    }

    /// A usenet provider was added or changed: what was missing everywhere may be found now.
    func clearDead() {
        mutate { state in state.releases = state.releases.filter { $0.value.verdict != .dead } }
    }

    /// The viewer's "Forget remembered releases".
    func forgetAll() {
        mutate { state in state = State() }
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

    private static func postKey(_ hash: String) -> String? {
        guard hash.utf8.count == 64, hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            return nil
        }
        return "p" + hash.prefix(32)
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

    private static func verdict(in state: State, keys: [String], now: Date) -> Verdict? {
        var newest: Record?
        for link in keys {
            for key in [state.links[link]?.post, "l" + link].compactMap({ $0 }) {
                guard let record = state.releases[key], isLive(record, now: now.timeIntervalSince1970) else { continue }
                if record.at > (newest?.at ?? -.infinity) { newest = record }
            }
        }
        return newest?.verdict
    }

    private static func isLive(_ record: Record, now: TimeInterval) -> Bool {
        let lifetime = record.verdict == .dead ? deadLifetime : playedLifetime
        return now - record.at < lifetime
    }

    private func mutate(_ change: (inout State) -> Void) {
        let changed: Bool = lock.withLock {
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
        NotificationCenter.default.post(name: Self.didChange, object: nil)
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

    private static func load(_ defaults: UserDefaults) -> State {
        guard let data = defaults.data(forKey: storeKey),
              let state = try? JSONDecoder().decode(State.self, from: data) else { return State() }
        return pruned(state, now: Date().timeIntervalSince1970)
    }

    private static func save(_ state: State, to defaults: UserDefaults) {
        if state.links.isEmpty && state.releases.isEmpty {
            defaults.removeObject(forKey: storeKey)
        } else if let data = try? JSONEncoder().encode(state) {
            defaults.set(data, forKey: storeKey)
        }
    }
}
