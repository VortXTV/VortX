import Foundation

/// Ties the on-device engine's release outcomes (`POST /nzb/outcomes`) to this device's release memory: what one
/// engine answer means for each listed link, and how a lookup is sent and taken.
enum UsenetReleaseOutcomes {
    /// The memory's reading of one engine answer, link by link. Dead comes only from the link's own entry (its
    /// NZB lists the very articles found missing); played from the link or from its post, since played stands
    /// for the whole post; a dead hint, a known link or no entry carries no verdict.
    static func engineAnswers(nzbURLs: [String], knownPostHashes: [String?],
                              outcomes: UsenetNodeClient.ReleaseOutcomes,
                              postHashes: [String]) -> [UsenetReleaseMemory.EngineAnswer] {
        var posts: [String: UsenetNodeClient.ReleaseOutcome] = [:]
        for (index, hash) in postHashes.enumerated() where index < outcomes.posts.count {
            if let outcome = outcomes.posts[index] { posts[hash] = outcome }
        }
        return nzbURLs.enumerated().map { index, url in
            let link = index < outcomes.links.count ? outcomes.links[index] : nil
            let known = index < knownPostHashes.count ? knownPostHashes[index] : nil
            let hash = link?.postHash ?? known
            let post = hash.flatMap { posts[$0] }
            switch (link, post) {
            case (.dead(let named, let at, let expires)?, _):
                return .init(nzbURL: url, postHash: named, verdict: .dead, at: at, expires: expires)
            case (.played(let named, let at, let expires)?, _), (_, .played(let named, let at, let expires)?):
                return .init(nzbURL: url, postHash: named, verdict: .played, at: at, expires: expires)
            default:
                return .init(nzbURL: url, postHash: hash, verdict: nil, at: 0, expires: 0)
            }
        }
    }

    /// The links of a list's rows the engine can judge. A row that carries its own add-on servers is created on
    /// those servers first, and a lookup judges by the viewer's saved providers only, so such a row is never
    /// asked about.
    static func judgedLinks(_ rows: [(nzbURLs: [String], addonServers: [String])]) -> [String] {
        rows.filter { $0.addonServers.isEmpty }.flatMap(\.nzbURLs)
    }

    /// The links a lookup may name: http(s) NZB links without credentials, as the routed resolver accepts them.
    static func lookupLinks(_ nzbURLs: [String]) -> [String] {
        nzbURLs.filter { value in
            guard let url = URL(string: value), let scheme = url.scheme?.lowercased() else { return false }
            return (scheme == "http" || scheme == "https") && url.host?.isEmpty == false
                && url.user == nil && url.password == nil
        }
    }

    /// Asks the engine at `base` about `nzbURLs` (with the post hashes this device knows for them) and takes its
    /// answer into `memory`, unless the memory dropped its engine answers after `generation` (a forget, an
    /// account or provider change). `servers` are the viewer's saved providers; only their endpoints are sent.
    /// With none the engine is never asked: it would judge by the providers it last used, which may be another
    /// account's, so nothing is learned and the list does not ask again until the providers change.
    ///
    /// While an account boundary's forget is owed, the engine is asked to forget first, once it took every cancel
    /// of the operations that boundary closed (`settle`). Until it confirms, nothing is asked and nothing is taken:
    /// the lookup fails, or ends as not advertised for an engine without release outcomes, and the debt stays for
    /// an engine that has them.
    static func ask(nzbURLs: [String], base: String, servers: [String], memory: UsenetReleaseMemory,
                    session: URLSession, generation: Int? = nil, lookupID: UUID? = nil,
                    settle: @Sendable () async -> Void = { await UsenetNodeClient.OperationLease.settleCancels() })
        async -> UsenetNodeClient.OutcomeLookupResult {
        let asked = generation ?? memory.engineGeneration
        let keys = nzbURLs.map(UsenetReleaseMemory.linkKey)
        guard let id = lookupID ?? memory.beginLookup(keys: keys, generation: asked) else { return .failed }
        defer { memory.finishLookup(keys: keys, id: id) }
        guard asked == memory.engineGeneration else { return .failed }
        let nothing = UsenetNodeClient.OutcomeLookupResult.answered(.init(links: [], posts: []))
        guard !UsenetNodeClient.outcomeLookup(nzbURLs: [], postHashes: [], servers: servers).servers.isEmpty else {
            return nothing
        }
        // The engine may still hold the previous account's book: it forgets first, or nothing is asked.
        if let owed = memory.owedEngineForget {
            await settle()
            guard asked == memory.engineGeneration else { return .failed }
            switch await UsenetNodeClient.releaseOutcomesForget(base: base, session: session) {
            case .forgot:
                // A newer account boundary owes another forget: the next lookup asks for that one.
                guard memory.engineForgot(paying: owed) else { return .failed }
            case .notAdvertised:
                memory.noteEngineMarksMissing(false)
                return .notAdvertised
            case .failed:
                return .failed
            }
        }
        var result = UsenetNodeClient.OutcomeLookupResult.failed
        var remaining = nzbURLs
        while !remaining.isEmpty {
            guard asked == memory.engineGeneration else { return .failed }
            let next = remaining.prefix(UsenetNodeClient.outcomeLookupLimit)
            remaining.removeFirst(next.count)
            let batch = next.filter { memory.isPending(key: UsenetReleaseMemory.linkKey($0), id: id) }
            var posts: [String] = []
            for hash in memory.knownPostHashes(forNZBURLs: batch).compactMap({ $0 }) where !posts.contains(hash) {
                posts.append(hash)
            }
            let lookup = UsenetNodeClient.outcomeLookup(nzbURLs: batch, postHashes: posts, servers: servers)
            guard !lookup.nzbURLs.isEmpty else { continue }
            let known = memory.knownPostHashes(forNZBURLs: lookup.nzbURLs)
            result = await UsenetNodeClient.releaseOutcomesLookup(base: base, lookup: lookup, session: session)
            guard asked == memory.engineGeneration else { return .failed }
            if result == .notAdvertised { memory.noteEngineMarksMissing(false) }
            guard case .answered(let outcomes) = result else { return result }
            memory.noteEngineMarksMissing(true)
            memory.applyEngineAnswers(engineAnswers(
                nzbURLs: lookup.nzbURLs, knownPostHashes: known,
                outcomes: outcomes, postHashes: lookup.postHashes), generation: asked, lookup: id)
        }
        return result
    }

    /// Asks the engine at `base` to forget every release it remembers (the viewer's "Forget remembered releases").
    static func forget(base: String, session: URLSession = UsenetReleaseLookups.sharedSession) async -> Bool {
        await UsenetNodeClient.forgetReleaseOutcomes(base: base, session: session)
    }

    /// The viewer's "Forget remembered releases", for the engine's own book: once the engine forgot, whatever the
    /// open lists learned from it meanwhile is dropped too, so they ask again. It pays the account boundary forget
    /// owed when the engine was asked, read before asking as a lookup reads it, so a newer boundary's debt stays
    /// owed. Unlike a lookup it does not wait for the cancels of the operations that boundary closed: it relies on
    /// the engine's outcome epoch, under which the engine records nothing after a forget for a create admitted
    /// before it or for that create's stream. True once the engine confirmed.
    static func forgetOnEngine(base: String, memory: UsenetReleaseMemory, generation: Int? = nil,
                               session: URLSession = UsenetReleaseLookups.sharedSession) async -> Bool {
        let asked = generation ?? memory.engineGeneration
        let owed = memory.owedEngineForget
        guard asked == memory.engineGeneration, await forget(base: base, session: session) else { return false }
        if let owed { memory.engineForgot(paying: owed) }
        memory.forgetAll(ifGeneration: asked)
        return true
    }
}

/// Asks the local engine about one source list's usenet rows, so a known-dead row is listed last and a played
/// one is labelled before anything plays. Each link is asked once per list; a link a play attempt may have
/// changed is asked again, and so is every link after the memory dropped the engine's answers (forget, a provider
/// change). Nothing is sent while no local engine runs, and an engine without release outcomes is checked once
/// per list and never asked. Lite has no engine, so it never asks.
@MainActor
final class UsenetReleaseLookups {
    /// One short-lived-request session for every list: loopback only, no cache, no cookies.
    nonisolated static let sharedSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 4
        configuration.timeoutIntervalForResource = 8
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        return URLSession(configuration: configuration)
    }()

    private let memory: UsenetReleaseMemory
    private let endpoint: @MainActor () -> String?
    private let servers: @Sendable () -> [String]
    private let session: URLSession
    private var list: AnyHashable?
    private var generation = 0
    /// Link digests asked (or being asked) for the current list.
    private var asked = Set<String>()
    /// Link digests in a lookup that has not finished.
    private var pending: [String: UUID] = [:]
    private var notAdvertised = false
    private var running: Task<Void, Never>?

    init(memory: UsenetReleaseMemory = .shared, endpoint: @escaping @MainActor () -> String?,
         servers: @escaping @Sendable () -> [String], session: URLSession = UsenetReleaseLookups.sharedSession) {
        self.memory = memory
        self.endpoint = endpoint
        self.servers = servers
        self.session = session
    }

    /// Ask about the links of `list` that were not asked yet for it, or that a play attempt may have changed.
    func ask(nzbURLs: [String], list: AnyHashable) {
        #if VORTX_NO_EMBEDDED_SERVER
        return
        #else
        let generation = memory.engineGeneration
        if list != self.list || generation != self.generation {
            self.list = list
            self.generation = generation
            asked = []
            pending.removeAll()
            notAdvertised = false
        }
        guard !notAdvertised, let base = endpoint() else { return }
        let stale = memory.staleEngineLinks()
        var wanted: [String] = []
        var keys: [String] = []
        for url in UsenetReleaseOutcomes.lookupLinks(nzbURLs) {
            let key = UsenetReleaseMemory.linkKey(url)
            if let id = pending[key], memory.isPending(key: key, id: id) { continue }
            guard !keys.contains(key), !asked.contains(key) || stale.contains(key) else { continue }
            wanted.append(url)
            keys.append(key)
        }
        guard !wanted.isEmpty, let id = memory.beginLookup(keys: keys, generation: generation) else { return }
        asked.formUnion(keys)
        for key in keys { pending[key] = id }
        let memory = self.memory, servers = self.servers, session = self.session, previous = running
        let token = list, links = wanted, asking = keys
        let lookup: @Sendable () async -> UsenetNodeClient.OutcomeLookupResult = {
            // Waiting behind the previous request can outlive the provider list.
            // Check before reading credentials as well as when taking the reply.
            guard generation == memory.engineGeneration,
                  asking.contains(where: { memory.isPending(key: $0, id: id) }) else { return .failed }
            return await UsenetReleaseOutcomes.ask(nzbURLs: links, base: base, servers: servers(), memory: memory,
                                                   session: session, generation: generation, lookupID: id)
        }
        running = Task { [weak self] in
            await previous?.value
            let result = await Task.detached(priority: .utility, operation: lookup).value
            self?.finished(keys: asking, id: id, result: result, list: token, generation: generation)
        }
        #endif
    }

    /// Returns once every lookup started so far has finished.
    func settled() async {
        await running?.value
    }

    private func finished(keys: [String], id: UUID, result: UsenetNodeClient.OutcomeLookupResult,
                          list: AnyHashable, generation: Int) {
        guard list == self.list, generation == self.generation else { return }
        let current = keys.filter { pending[$0] == id }
        guard !current.isEmpty else { return }
        for key in current { pending[key] = nil }
        switch result {
        case .answered: break
        case .notAdvertised: notAdvertised = true
        // Nothing was learned: the next rebuild of this list asks again.
        case .failed: asked.subtract(current)
        }
    }
}
