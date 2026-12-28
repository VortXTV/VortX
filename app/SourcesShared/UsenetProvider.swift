import SwiftUI

// MARK: - Keychain-only store (owner-scoped, multiple servers)

/// Durable store for the user's usenet-provider servers. KEYCHAIN ONLY, on the SAME account key across
/// iOS / tvOS / Mac (settings parity, same-key mandate). Never touches UserDefaults, so `SettingsBackup`
/// (which snapshots only the app's UserDefaults domain) can never carry or export it, exactly like the
/// account token and the debrid keys.
///
/// The account name is scoped to the current VortX owner (mirroring `DebridService.keychainAccount`), so
/// signing out and a different account signing in on the same device can never inherit — or re-use — the
/// previous account's usenet passwords. The owner is captured ONCE at the start of every operation and the
/// SAME account string is used for the read and the write, so an account switch during an operation can
/// never splice one owner's servers into another owner's entry.
///
/// The payload is the versioned `UsenetProviderServerList`; an older single-server JSON still decodes (see
/// `UsenetProviderServerList.decode`), and because both shapes live at the SAME key a failed write simply
/// leaves the previous value intact — the old data is never lost to a failed save.
enum UsenetProviderStore {
    /// Keychain account prefix; the current owner id is appended so credentials never cross accounts.
    static let accountPrefix = UsenetProviderConfiguration.accountPrefix

    /// The owner-scoped Keychain account for the CURRENT VortX owner, captured once per call. Read
    /// synchronously from the process owner authority, the same source `DebridKeys` scopes against.
    static func account() -> String {
        guard let scoped = account(CredentialScopeRegistry.shared.capture()) else { return accountPrefix }
        return scoped
    }

    static func account(_ capture: CredentialScopeRegistry.Capture) -> String? {
        guard CredentialScopeRegistry.shared.isCurrent(capture) else { return nil }
        return UsenetProviderConfiguration.keychainAccount(ownerID: capture.scope.keychainOwnerID)
    }

    /// Load and decode the current owner's FULL saved server list (priority order, enabled and disabled),
    /// empty for a confirmed missing item, nil for an unreadable one. The Keychain boundary is
    /// lock-backed. A legacy single-server value migrates transparently into a one-server list here.
    static func loadServerList() -> UsenetProviderServerList? {
        loadServerList(ownerCapture: CredentialScopeRegistry.shared.capture())
    }

    static func loadServerList(ownerCapture capture: CredentialScopeRegistry.Capture) -> UsenetProviderServerList? {
        guard let ownerAccount = account(capture) else { return nil }
        let decoded: UsenetProviderServerList?
        switch Keychain.confirmedString(ownerAccount) {
        case .missing: decoded = UsenetProviderServerList(servers: [])
        case .failure: return nil
        case .value(let json): decoded = UsenetProviderServerList.decode(Data(json.utf8))
        }
        guard CredentialScopeRegistry.shared.isCurrent(capture) else { return nil }
        return decoded
    }

    /// ALL enabled servers in priority order, snapshotted in one synchronous owner-scoped read. Callers
    /// must capture this BEFORE their first await and pass the array through, never re-read the account
    /// mid-flight.
    static func loadEnabledServers() -> [UsenetProviderServer] {
        loadEnabledServers(ownerCapture: CredentialScopeRegistry.shared.capture()) ?? []
    }

    static func loadEnabledServers(ownerCapture capture: CredentialScopeRegistry.Capture) -> [UsenetProviderServer]? {
        loadServerList(ownerCapture: capture)?.enabledServers
    }

    /// Compatibility entry point for existing callers: the FIRST enabled server as a legacy single
    /// credential, or nil when none is set / valid. The playback resolver itself snapshots
    /// `loadEnabledServers()` instead, so it routes through every saved server, not just the first.
    static func loadCredentials() -> UsenetProviderCredentials? {
        loadServerList()?.firstEnabledCredentials
    }

    /// True when at least one enabled valid provider is configured for the current owner.
    static var isConfigured: Bool {
        let enabled = loadEnabledServers()
        return enabled.contains { $0.canConnect && $0.usage == .unmetered }
            && (UsenetLocalResolver.usesProtectedControl || enabled.allSatisfy { $0.usage == .unmetered })
    }

    /// Persist the whole ordered server list (Keychain only, one JSON blob, one write). Returns false on
    /// an encoding failure or a Keychain write failure; a failed write leaves the previous value — old or
    /// legacy-shaped — untouched and still loadable, so no save can lose the user's servers. Republishes
    /// usenet playback availability so usenet rows light up immediately.
    @discardableResult
    @MainActor
    static func save(_ list: UsenetProviderServerList) -> Bool {
        // Capture the owner ONCE at operation start; the same account string is used for this whole
        // mutation, so a concurrent account transition can never splice owners.
        save(list, ownerCapture: CredentialScopeRegistry.shared.capture())
    }

    @MainActor
    static func save(_ list: UsenetProviderServerList, ownerCapture capture: CredentialScopeRegistry.Capture) -> Bool {
        guard let ownerAccount = account(capture), let data = list.encoded(),
              let json = String(data: data, encoding: .utf8) else { return false }
        guard CredentialScopeRegistry.shared.isCurrent(capture) else { return false }
        // Never overwrite an unreadable or malformed existing item during an ordinary edit.
        // Explicit clear() is the deliberate recovery path for such data.
        let previous: [UsenetProviderServer]
        switch Keychain.confirmedString(ownerAccount) {
        case .failure: return false
        case .value(let existing):
            guard let existingData = existing.data(using: .utf8),
                  let decoded = UsenetProviderServerList.decode(existingData) else { return false }
            previous = decoded.enabledServers
        case .missing: previous = []
        }
        let ok = Keychain.set(json, for: ownerAccount) == .success
        if ok { UsenetLocalResolver.providersChanged() }
        // A changed login can change access even at the same endpoint. Keep
        // played marks, and discard answers from the previous provider set.
        let enabled = list.enabledServers
        if ok, previous.sorted(by: { $0.id < $1.id }) != enabled.sorted(by: { $0.id < $1.id }) {
            UsenetReleaseMemory.shared.clearDead()
        }
        refreshAvailability()
        return ok
    }

    /// Remove the current owner's saved servers and republish availability.
    @discardableResult
    @MainActor
    static func clear() -> Bool {
        clear(ownerCapture: CredentialScopeRegistry.shared.capture())
    }

    @MainActor
    static func clear(ownerCapture capture: CredentialScopeRegistry.Capture) -> Bool {
        guard let ownerAccount = account(capture), CredentialScopeRegistry.shared.isCurrent(capture) else { return false }
        let ok = Keychain.set(nil, for: ownerAccount) == .success
        if ok {
            UsenetLocalResolver.providersChanged()
            UsenetReleaseMemory.shared.clearDead()
        }
        refreshAvailability()
        return ok
    }

    /// Publish whether a usenet provider is configured into the shared availability gate. Called once at app
    /// launch and on every credential mutation. Cheap (one Keychain read) and never holds a lock across I/O.
    static func refreshAvailability() {
        DebridPlaybackAvailability.shared.publishUsenetProvider(isConfigured)
    }
}

/// A paused player may have no clock ticks. Recheck ownership while Info is on screen,
/// without retaining the report in the cached source rows or changing any controls.
struct UsenetMediaGapRow: View {
    let currentCount: @MainActor () -> Int?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            if let count = currentCount() {
                HStack(spacing: 12) {
                    Text("Missing parts")
                    Spacer(minLength: 8)
                    Text(verbatim: String(count)).monospacedDigit()
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

// MARK: - Local NNTP resolver

/// Turns a bare-NZB source into a loopback stream URL by driving the embedded streaming server's dormant
/// native NNTP engine (Stremio's bundled `nzb-http`, mounted at `/nzb`). FULL TARGETS ONLY: the resolve is
/// compiled out where the embedded server is absent (`VORTX_NO_EMBEDDED_SERVER`, the Lite build), so Lite
/// stays TorBox-only.
///
/// Flow (server.js `/nzb` router): POST `{servers:[nntp urls], nzbUrl}` to `127.0.0.1:<port>/nzb/create`; the
/// engine fetches the NZB and probes the first + last segment against the user's providers, then returns
/// `{"key":"<key>"}` on success (or a 5xx when the source cannot stream, e.g. missing segments / unrepaired
/// par2). The playable URL is `/nzb/stream?key=<key>`, which the engine 302-redirects to the served file;
/// libmpv follows the redirect and streams it exactly like any direct link.
///
/// The engine accepts a WHOLE ORDERED `servers` ARRAY per create and performs real per-article failover
/// across it (a backup server supplies exactly the articles the primary lacks, verified by
/// `test/server-nntp.test.js`). Local routing therefore submits the user's enabled servers in priority
/// order as ONE saved-route create instead of blindly re-downloading the NZB once per server.
enum UsenetLocalResolver {
    /// Test the original membership before choosing the usable backups.
    /// One malformed slot must not disappear inside a later deduplication.
    private static func providers(_ candidates: [String], preservingOrdinals: Bool = false)
        -> (usable: [String], complete: Bool) {
        guard candidates.count <= UsenetNodeClient.providerLimit else { return ([], false) }
        var valid: [String] = []
        var seen = Set<String>()
        var complete = true
        for raw in candidates {
            guard let server = UsenetStreamValidation.nntpServers([raw]).first,
                  UsenetNodeClient.outcomeServer(server) != nil else {
                complete = false
                continue
            }
            if preservingOrdinals || seen.insert(UsenetRoutingPolicy.normalizedServerIdentity(server)).inserted {
                valid.append(server)
            }
        }
        return (valid, complete)
    }

    /// The release report each routed attempt ended with (nil for an attempt whose engine sent none).
    /// Attempts run one at a time, so one current slot is enough.
    private final class ReleaseReports: @unchecked Sendable {
        private let lock = NSLock()
        private var current: UsenetNodeClient.ReleaseReport?
        private var finished: [UsenetNodeClient.ReleaseReport?] = []
        private var reasons: [String] = []
        func begin() { lock.withLock { current = nil } }
        func heard(_ report: UsenetNodeClient.ReleaseReport) { lock.withLock { current = report } }
        func finish(failure: String? = nil) {
            lock.withLock {
                finished.append(current)
                if let failure { reasons.append(failure) }
            }
        }
        var failures: [String] { lock.withLock { reasons } }
        var attempts: [UsenetNodeClient.ReleaseReport?] { lock.withLock { finished } }
    }

    /// Teach the device memory what one resolve learned. Only an engine that advertises release outcomes sends
    /// reports, so an older engine leaves the memory untouched. Such an engine keeps the dead and played book
    /// itself (dead only for the very articles found missing on every provider), so the memory never records
    /// dead from a report: it ties the links to the post the engine read and asks the engine about these links
    /// again, which marks the row in every open list.
    static func rememberRelease(nzbURLs: [String], attempts: [UsenetNodeClient.ReleaseReport?], opened: Bool,
                                memory: UsenetReleaseMemory, generation: Int? = nil) {
        guard let report = attempts.last ?? nil else { return }
        // A pending create may finish after Forget or a provider edit. Retain the
        // same generation across notifications as observers may edit memory too.
        let asked = generation ?? memory.engineGeneration
        if opened, report.opened, report.postHash != nil {
            memory.engineAnswersStale(nzbURLs: nzbURLs, generation: asked)
            memory.recordOpened(nzbURLs: nzbURLs, postHash: report.postHash, generation: asked)
        } else if !opened, let hash = report.postHash,
                  attempts.allSatisfy({ $0?.missingOnEveryProvider == true && $0?.postHash == hash }) {
            memory.engineAnswersStale(nzbURLs: nzbURLs, generation: asked)
            memory.link(nzbURLs: nzbURLs, postHash: hash, generation: asked)
        }
    }

    enum ResolveError: Error, Equatable {
        case unavailable          // compiled out (Lite) or no usable servers
        case createFailed(Int)    // engine could not start the stream (e.g. segments missing) -> clear failure
        case badResponse          // engine answered without a usable key
        case attemptsFailed(String, complete: Bool)
    }

    /// Bounded network budget, just above the engine's own 30 s preparation window (NZB fetch plus a probe
    /// of every volume) so the engine's typed timeout arrives instead of a client-side cut-off. A source that
    /// cannot stream 5xx-fails fast; this ceiling only guards a stalled provider so a tap can never hang.
    static let requestTimeout: TimeInterval = 35

    struct RoutedStream: Sendable {
        let url: URL
        let route: DebridUsenetRoute
        let nativeLease: UsenetNodeClient.OperationLease?
    }

    /// Resolve `nzbUrl` to a lease-bearing loopback stream, or throw. Consumers retain the result,
    /// not just its URL, until playback/download retirement. The nntp URL (carrying the user's provider
    /// password) is POSTed ONLY to `StremioServer.usenetEndpoint` (the selected local runtime),
    /// never `StremioServer.base`. Native capabilities are validated first. Secrets are never logged.
    @MainActor static func resolve(nzbUrl: String, credentials: UsenetProviderCredentials) async throws -> RoutedStream {
        try await resolve(nzbURLs: [nzbUrl], servers: [], credentials: credentials)
    }

    /// Submit validated add-on mirrors and NNTP hints to the local NZB control endpoint. A saved VortX
    /// provider is appended when present; add-on credentials are never copied into preferences or logs.
    @MainActor static func resolve(nzbURLs: [String], servers: [String],
                        credentials: UsenetProviderCredentials? = nil,
                        waitForNode: Bool = false) async throws -> RoutedStream {
        let savedServers = credentials.map { [UsenetProviderServer(legacy: $0)] } ?? []
        let owner = captureNativeOwner().forUsenet()
        guard let resolved = try await resolveRouted(nzbURLs: nzbURLs, servers: servers,
                                                     savedServers: savedServers,
                                                     waitForNode: waitForNode,
                                                     owner: owner, ownerIsCurrent: owner.isCurrent) else {
            throw ResolveError.unavailable
        }
        return resolved
    }

    @MainActor private static var providerRevision = UUID()
    @MainActor static var invalidateRecovery: (() -> Void)?

    @MainActor static func providersChanged() {
        providerRevision = UUID()
        invalidateRecovery?()
        #if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || VORTX_PROTECTED_CONTROL_TEST
        VortxNativeServer.protectedSession?.invalidateOwner()
        #endif
    }

    struct NativeOwner: Sendable {
        let credential: CredentialScopeRegistry.Capture
        let isCurrent: @Sendable () async -> Bool
        /// Which check no longer holds ("credential", "profile" or "playback_context"), nil while current.
        /// Fixed labels only, for diagnostics; `isCurrent` is false exactly when this is non-nil.
        let failedCheck: @Sendable () async -> String?
        #if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || VORTX_PROTECTED_CONTROL_TEST
        fileprivate var admission: ProtectedNzbSession.Admission?
        fileprivate var providerFence: ProtectedNzbControl.Current?
        fileprivate var viewerFence: ProtectedNzbControl.Current?
        #endif
        fileprivate var providers: UUID?
        fileprivate var limitsViewer: String?
        fileprivate(set) var displayCurrent: (@MainActor @Sendable () -> Bool)?

        func forUsenet() -> Self {
            guard let providers else { return self }
            let providerFailure: @MainActor @Sendable () -> String? = {
                #if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || VORTX_PROTECTED_CONTROL_TEST
                if viewerFence?() == false { return "profile" }
                if providerFence?() == false { return "provider_revision" }
                if let limitsViewer, VortxNativeServer.limitsViewer(credential) != limitsViewer { return "profile" }
                #endif
                return UsenetLocalResolver.providerRevision == providers ? nil : "provider_revision"
            }
            let failure: @Sendable () async -> String? = {
                if let stale = await failedCheck() { return stale }
                return await providerFailure()
            }
            let current: @MainActor @Sendable () -> Bool = { displayCurrent?() == true && providerFailure() == nil }
            #if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || VORTX_PROTECTED_CONTROL_TEST
            return Self(credential: credential, isCurrent: { await failure() == nil },
                        failedCheck: failure, admission: admission, limitsViewer: limitsViewer, displayCurrent: current)
            #else
            return Self(credential: credential, isCurrent: { await failure() == nil }, failedCheck: failure, displayCurrent: current)
            #endif
        }

        func validate() async throws {
            guard !Task.isCancelled, await isCurrent(), !Task.isCancelled else { throw CancellationError() }
        }

        func permitsRecovery(from previous: UsenetNodeClient.OperationLease?) async -> Bool {
            guard !Task.isCancelled else { return false }
            if let previous, !(await previous.authorityIsCurrent()) { return false }
            guard !Task.isCancelled else { return false }
            return await isCurrent()
        }
    }

    /// Public resolve entry captures both identities in one uninterrupted MainActor turn, before
    /// warm-up or provider suspension. The actor worker never replaces this with a later owner.
    @MainActor
    static func captureNativeOwner() -> NativeOwner {
        let credential = CredentialScopeRegistry.shared.capture()
        let failure = nativeOwnerFailure(capture: credential)
        let coherent = CredentialScopeRegistry.shared.isCurrent(credential)
        #if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || (os(macOS) && !VORTX_NO_EMBEDDED_SERVER) || VORTX_PROTECTED_CONTROL_TEST
        // A round trip through the picker may retain the same profile ID. On legacy
        // routes the fence retires only the display proof, never a playable stream.
        let viewer = UsenetViewerFence.capture() ?? { false }
        #else
        let viewer: @Sendable () -> Bool = { false }
        #endif
        let captured = NativeOwner(credential: credential,
                           isCurrent: {
                               guard coherent else { return false }
                               return await failure() == nil
                           },
                           failedCheck: {
                               guard coherent else { return "credential" }
                               return await failure()
                           }, providers: providerRevision, displayCurrent: { coherent && viewer() && failure() == nil })
        #if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || VORTX_PROTECTED_CONTROL_TEST
        var owner = captured
        guard let session = VortxNativeServer.protectedSession else { return captured }
        owner.limitsViewer = VortxNativeServer.limitsViewer(credential)
        owner.providerFence = session.providerFence()
        owner.viewerFence = viewer
        if coherent, let epoch = LegacyWatchOwnership.captureApplicationEpoch(),
           let witness = CoreBridge.shared.captureNativePlaybackReadCapability(.capture(core: CoreBridge.shared)) {
            // Negative worker fence only. Keep the initiating actor's full playback
            // owner checks before admission and whenever a result is published.
            owner.admission = session.capture {
                viewer() && CredentialScopeRegistry.shared.isCurrent(credential)
                    && LegacyWatchOwnership.applicationEpochIsCurrent(epoch) && witness.isCurrent()
            }
        }
        return owner
        #else
        return captured
        #endif
    }

    static var usesProtectedControl: Bool {
        #if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || VORTX_PROTECTED_CONTROL_TEST
        return VortxNativeServer.protectedSession != nil
        #else
        return false
        #endif
    }

    private static func permitsLimits(_ owner: NativeOwner?, servers: [UsenetProviderServer]) -> Bool {
        #if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || VORTX_PROTECTED_CONTROL_TEST
        return VortxNativeServer.permitsLimits(owner?.limitsViewer, servers: servers)
        #else
        return false
        #endif
    }

    private static func channel(for owner: NativeOwner?, wait: Bool,
                                deadline: ContinuousClock.Instant) async throws -> UsenetNodeClient.Channel {
        #if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || VORTX_PROTECTED_CONTROL_TEST
        if let session = VortxNativeServer.protectedSession {
            guard let owner, let admission = owner.admission else { throw ResolveError.unavailable }
            try await owner.validate()
            let binding = try await session.binding(for: admission)
            try await owner.validate()
            return .native(binding)
        }
        #endif
        let endpoint = if wait { try await waitForLocalEndpoint(until: deadline) } else { StremioServer.usenetEndpoint }
        guard let endpoint else { throw ResolveError.unavailable }
        return .legacy(endpoint)
    }

    /// Add-on route first, then the saved servers in the user's priority order as ONE create each.
    /// Cancellation and a caller-selected exclusion are terminal: neither can quietly spend another account.
    /// `savedServers` must be the caller's ONE-TIME snapshot (captured before any await), never re-read
    /// from the Keychain inside this function.
    static func resolveRouted(nzbURLs: [String], servers: [String],
                              savedServers: [UsenetProviderServer]? = [],
                              waitForNode: Bool = false,
                              excluding: Set<DebridUsenetRoute> = [],
                              selection: UsenetNodeClient.Selection = .init(),
                              onAttempt: @escaping @Sendable (DebridUsenetRoute, String, Int) -> Void = { _, _, _ in },
                              routeTimeout: TimeInterval = requestTimeout,
                              releaseMemory: UsenetReleaseMemory = .shared,
                              owner: NativeOwner? = nil,
                              ownerIsCurrent: @escaping @Sendable () async -> Bool) async throws -> RoutedStream? {
        #if VORTX_NO_EMBEDDED_SERVER
        throw ResolveError.unavailable
        #else
        let validNZBs = nzbURLs.filter { value in
            guard let url = URL(string: value), let scheme = url.scheme?.lowercased() else { return false }
            return (scheme == "http" || scheme == "https") && url.host?.isEmpty == false
                && url.user == nil && url.password == nil
        }
        let addon = providers(servers)
        let enabled = (savedServers ?? []).filter(\.enabled)
        let restricted = enabled.contains { $0.usage != .unmetered }
        let saved = providers(enabled.filter(\.canConnect).map(\.nntpServerURL), preservingOrdinals: restricted)
        let representable = enabled.count <= UsenetNodeClient.providerLimit && enabled.allSatisfy(\.canConnect) && saved.complete
        let complete = savedServers != nil && !restricted && representable && addon.complete
            && (!excluding.contains(.addonNNTP) || servers.isEmpty)
            && (!excluding.contains(.savedNNTP) || enabled.isEmpty)
        let ordinary = !restricted && enabled.count <= UsenetNodeClient.providerLimit
        var attempts = UsenetRoutingPolicy.localAttempts(addonServers: addon.usable,
                                                         savedServers: ordinary ? saved.usable : [],
                                                         excluding: excluding)
        // Eligibility addresses every enabled account in its original position,
        // including duplicates. Never send a subset or an unlabelled retry.
        if restricted, usesProtectedControl, representable, permitsLimits(owner, servers: enabled),
           !excluding.contains(.savedNNTP),
           enabled.contains(where: { $0.usage == .unmetered }) {
            attempts.append(.init(route: .savedNNTP, servers: saved.usable))
        }
        guard !validNZBs.isEmpty, let first = attempts.first, routeTimeout.isFinite, routeTimeout > 0 else { throw ResolveError.unavailable }
        let generation = releaseMemory.engineGeneration
        let allowance = Duration.seconds(min(requestTimeout, routeTimeout))
        // Initial listener readiness and the owner binding belong to the first permitted route,
        // which can be saved-only. Subsequent attempts reuse the channel.
        let firstStart = ContinuousClock.now
        let channel = try await channel(for: owner, wait: waitForNode, deadline: firstStart.advanced(by: allowance))
        #if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || VORTX_PROTECTED_CONTROL_TEST
        let history: ProtectedNzbSession.History? = {
            guard case .native(let binding) = channel, releaseMemory.releaseOutcomes, complete,
                  servers.isEmpty, !enabled.isEmpty, validNZBs.count == nzbURLs.count,
                  let proof = VortxNativeServer.protectedSession?.readableHistory, proof.belongs(to: binding)
            else { return nil }
            return proof
        }()
        #endif
        let playbackOwner = owner?.isCurrent ?? ownerIsCurrent
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = requestTimeout
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let releases = ReleaseReports()
        let hearRelease: @Sendable (UsenetNodeClient.ReleaseReport) -> Void = { releases.heard($0) }

        let requireTimely: @Sendable (UsenetNodeClient.CreatedStream, ContinuousClock.Instant) throws -> Void = { stream, deadline in
            guard !Task.isCancelled, ContinuousClock.now < deadline else {
                stream.lease?.close()
                try Task.checkCancellation()
                if usesProtectedControl { throw UsenetNodeClient.ClientError.nativeUnavailable }
                throw URLError(.timedOut)
            }
        }
        // This is the same serial/cancellation policy exercised by the injected transport regression test.
        guard let (route, (created, deadline, index)) = try await UsenetRoutingPolicy.firstSuccessful(attempts, terminal: { error in
            // A channel refusal is final even when another local provider exists.
            usesProtectedControl && (error as? UsenetNodeClient.ClientError) == .nativeUnavailable
        }, create: { attempt in
            // A different route gets its own allowance. Selector retries on this route share it.
            let started = attempt.route == first.route ? firstStart : ContinuousClock.now
            let deadline = started.advanced(by: allowance)
            func elapsed() -> Int {
                let parts = started.duration(to: .now).components
                return Int(parts.seconds * 1_000 + parts.attoseconds / 1_000_000_000_000_000)
            }
            func create(_ chosen: UsenetNodeClient.Selection) async throws -> UsenetNodeClient.CreatedStream {
                releases.begin()
                return try await UsenetNodeClient.createStream(
                    channel: channel, addon: attempt.route == .addonNNTP, nzbURLs: validNZBs,
                    servers: attempt.servers,
                    savedEligibility: restricted && attempt.route == .savedNNTP ? enabled.map { $0.usage.rawValue } : nil,
                    session: session, timeout: requestTimeout, routeDeadline: deadline,
                    selection: chosen, onRelease: hearRelease,
                    segmentHealth: .init(enabled: {
                        RemoteConfig.serverSnapshot.isFeatureOn("usenetSegmentHealth", default: true)
                    }, warn: { count in
                        DiagnosticsLog.log("usenet", "Selected media may be incomplete. Missing parts=\(count)")
                    }, warnBytes: { count, bytes in
                        DiagnosticsLog.log("usenet", "Selected media may be incomplete. Missing parts=\(count), selected gap bytes=\(bytes)")
                    }, displayCurrent: owner?.displayCurrent), complete: complete, ownerIsCurrent: playbackOwner
                )
            }
            do {
                let result: UsenetNodeClient.CreatedStream
                let admittedIndex: Int?
                do {
                    result = try await create(selection)
                    admittedIndex = selection.fileIdx
                } catch let miss as UsenetNodeClient.ClientError where miss.isEpisodeSelectionMiss {
                    // Our episode numbers matched no file. Follow the add-on's own file pattern first (its
                    // episode mapping, e.g. an anime pack numbered differently from the catalogue), then the
                    // episode's absolute number, which is how most anime is released.
                    var retried: UsenetNodeClient.CreatedStream?
                    if miss == .selectionUnmatched, let addonOnly = selection.addonPatternOnly {
                        onAttempt(attempt.route, "selection_unmatched_retry_addon_pattern", elapsed())
                        do { retried = try await create(addonOnly) }
                        catch let again as UsenetNodeClient.ClientError where again.isEpisodeSelectionMiss { retried = nil }
                    }
                    if retried == nil, let absolute = selection.absoluteNumberRetry {
                        onAttempt(attempt.route, "selection_retry_absolute_episode", elapsed())
                        retried = try await create(absolute)
                    }
                    guard let retried else { throw miss }
                    result = retried
                    admittedIndex = nil // The relaxed selector discarded the requested index.
                }
                onAttempt(attempt.route, "ready", elapsed())
                try requireTimely(result, deadline)
                releases.finish()
                return (result, deadline, admittedIndex)
            } catch {
                let reason = UsenetNodeClient.failureReason(error)
                onAttempt(attempt.route, reason, elapsed())
                releases.finish(failure: reason)
                #if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || VORTX_PROTECTED_CONTROL_TEST
                if let history, attempt.route == .savedNNTP {
                    releaseMemory.ownerAttempt(history, generation: generation, nzbURLs: validNZBs)
                }
                #endif
                throw error
            }
        }) else {
            let reasons = releases.failures
            let reports = releases.attempts
            let post = reports.first.flatMap { $0?.postHash }
            let covered = complete && reasons.count == attempts.count && reports.count == attempts.count
                && !reasons.contains(where: { UsenetLocalFailure(reason: $0) == .providerTimeout })
                && post != nil && reports.allSatisfy { $0?.postHash == post }
            let allMissing = covered && reasons.allSatisfy { $0 == "http_502_missing_on_every_provider" }
            if allMissing {
                rememberRelease(nzbURLs: validNZBs, attempts: reports, opened: false, memory: releaseMemory, generation: generation)
            }
            // The last backup cannot turn an earlier refusal or an unclassified
            // error into consent. A mixed result never means missing everywhere.
            let reason = reasons.first(where: UsenetLocalFailure.isIndexerRefusal)
                ?? reasons.first(where: { !UsenetLocalFailure.cloudCanRecover($0) })
                ?? reasons.last(where: { UsenetLocalFailure(reason: $0) != .missingOnEveryProvider })
                ?? (allMissing ? "http_502_missing_on_every_provider" : "provider_coverage_incomplete")
            throw ResolveError.attemptsFailed(reason, complete: covered)
        }
        try await created.lease?.validateOwner()
        try requireTimely(created, deadline)
        rememberRelease(nzbURLs: validNZBs, attempts: releases.attempts, opened: true, memory: releaseMemory, generation: generation)
        try requireTimely(created, deadline)
        #if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || VORTX_PROTECTED_CONTROL_TEST
        if let history, route == .savedNNTP {
            releaseMemory.ownerAttempt(history, generation: generation, nzbURLs: validNZBs,
                                       playbackURL: created.url.absoluteString, fileIdx: index, postHash: created.postHash)
        }
        #endif
        if !usesProtectedControl, let index {
            releaseMemory.admitFirstFrame(playbackURL: created.url.absoluteString, nzbURLs: validNZBs,
                                          fileIdx: index, generation: generation)
        }
        return RoutedStream(url: created.url, route: route, nativeLease: created.lease)
        #endif
    }

    /// Captures profile/account/session authority once, before any local create. A new resolve job,
    /// E+1 preparation, or a source-list refresh is not an account or playback-owner retirement.
    @MainActor
    static func nativeOwnerCheck(capture: CredentialScopeRegistry.Capture) -> @Sendable () async -> Bool {
        let failure = nativeOwnerFailure(capture: capture)
        return { await failure() == nil }
    }

    /// The same captured authority as `nativeOwnerCheck`, naming the first check that no longer holds.
    @MainActor
    static func nativeOwnerFailure(capture: CredentialScopeRegistry.Capture) -> @MainActor @Sendable () -> String? {
        let target = PlaybackMutationTarget.capture(core: CoreBridge.shared)
        let profileID = ProfileStore.shared.activeID
        return { @MainActor in
            if !CredentialScopeRegistry.shared.isCurrent(capture) { return "credential" }
            if ProfileStore.shared.activeID != profileID { return "profile" }
            if !target.stillOwnsCurrentContext(core: CoreBridge.shared) { return "playback_context" }
            return nil
        }
    }

    /// Lets the account boundary (`DevicePlaybackMemory`) ask the running local engine to forget its device-wide
    /// book of releases, so the next account never reads what the previous one played or lost. The boundary first
    /// closes every native operation and the engine is asked once it took their cancels. Installed once at
    /// launch; Lite has no engine and installs nothing.
    static func installAccountBoundaryForget() {
        #if !VORTX_NO_EMBEDDED_SERVER
        UsenetReleaseMemory.installEngineForget {
            guard let base = StremioServer.usenetEndpoint?.base else { return false }
            return await UsenetReleaseOutcomes.forget(base: base)
        }
        let retire: @Sendable () -> Void = {
            #if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || VORTX_PROTECTED_CONTROL_TEST
            VortxNativeServer.protectedSession?.invalidateOwner()
            #endif
            UsenetNodeClient.OperationLease.retireAll()
        }
        let settle: @Sendable () async -> Void = { await UsenetNodeClient.OperationLease.settleCancels() }
        UsenetReleaseMemory.installOperationRetirement(retire: retire, settle: settle)
        #endif
    }

    /// An explicit tap waits briefly for the selected local engine to publish its endpoint.
    /// It never starts a different runtime or forwards credentials to the custom remote server.
    private static func waitForLocalEndpoint(until deadline: ContinuousClock.Instant) async throws -> UsenetNodeClient.Endpoint? {
        // Delayed wakeups and endpoint reads spend the same 1.5 seconds as the polls.
        // The caller's route deadline can be shorter and always wins.
        let readinessLimit = ContinuousClock.now.advanced(by: .milliseconds(1_500))
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            let endpoint = StremioServer.usenetEndpoint
            try Task.checkCancellation()
            let now = ContinuousClock.now
            guard now < deadline else { throw URLError(.timedOut) }
            if let endpoint { return endpoint }
            guard now < readinessLimit else { return nil }
            try await Task.sleep(until: min(deadline, readinessLimit, now.advanced(by: .milliseconds(100))),
                                 clock: .continuous)
        }
    }
}

// MARK: - Settings screen

/// Settings screen to manage the user's usenet-provider SERVERS (add, edit, enable, reorder, delete).
/// ONE file mounted by BOTH the tvOS and iOS/iPad/Mac settings screens (settings parity). Mirrors
/// `DebridKeysView` (ScrollView + card list).
///
/// The saved list is kept in UI state with every password BLANKED: the stored secret is never
/// re-materialised into UI state. A blank password on save retains exactly the password already stored for
/// THAT server id (never another server's, never another owner's — the Keychain entry is owner-scoped).
/// Delete is explicit (confirm tap) and recoverable (Undo restores the server with its saved password at
/// its original priority slot). Move Up / Move Down are plain focusable buttons, so a tv remote drives the
/// whole screen. The Node connection contract used at playback is untouched.
struct UsenetProviderView: View {
    @ObservedObject private var accountSession = VortXSyncManager.shared
    @State private var ownerCapture = CredentialScopeRegistry.shared.capture()
    /// UI copy of the saved list. Passwords are ALWAYS "" here; the stored secret is only merged back at
    /// save time, keyed by the server's stable id.
    @State private var servers: [UsenetProviderServer] = []
    /// Ids of servers that currently have a stored password (drives the "leave blank to keep" hint).
    @State private var storedPasswordIDs: Set<String> = []
    #if (os(iOS) && VORTX_ENGINE_SERVER) || (os(macOS) && !VORTX_NO_EMBEDDED_SERVER)
    @State private var repairReady = false
    #endif
    /// A server pending undoable deletion, with its original index, kept only until the next action.
    @State private var pendingUndo: (server: UsenetProviderServer, index: Int)?

    @State private var isAdding = false
    @State private var editingID: String?
    @State private var usage: UsenetProviderServer.AutomaticUse = .unmetered
    @State private var confirmingDeleteID: String?

    // Editor form state (used by both Add and Edit).
    @State private var name = ""
    @State private var host = ""
    @State private var portText = "563"
    @State private var username = ""
    @State private var password = ""
    @State private var maxConnText = "10"

    @State private var statusMessage: String?
    @State private var isError = false
    #if (os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER
    @State private var limitsRequested = false
    @State private var limitsViewer: String?
    #endif
    @State private var rememberedReleases = 0
    @State private var forgetOrigin: (@Sendable (@escaping @MainActor @Sendable (Bool) -> Void) -> Bool)?
    @State private var forgetRequest: UUID?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.lg) {
                Text("Usenet providers").screenTitleStyle()
                Text(UsenetProviderCopy.intro)
                    .font(Theme.Typography.body)
                    .foregroundStyle(Theme.Palette.textSecondary)

                if servers.isEmpty {
                    Text("No servers saved yet. Add one below.")
                        .font(Theme.Typography.body)
                        .foregroundStyle(Theme.Palette.textTertiary)
                } else {
                    serverList
                }

                if isAdding || editingID != nil {
                    editorCard
                } else {
                    Button("Add server") { beginAdd() }
                        .buttonStyle(PrimaryActionStyle())
                }

                if let statusMessage {
                    Text(statusMessage)
                        .font(Theme.Typography.label)
                        .foregroundStyle(isError ? Theme.Palette.danger : Theme.Palette.accent)
                }
                if pendingUndo != nil {
                    Button("Undo remove") { undoDelete() }
                        .buttonStyle(ChipButtonStyle(selected: false))
                }
                rememberedReleasesSection
            }
            .padding(.horizontal, Theme.Space.screenInset)
            .padding(.vertical, Theme.Space.xl)
            .frame(maxWidth: 720, alignment: .leading)
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .onAppear(perform: load)
        .onReceive(accountSession.$account) { _ in
            Task { @MainActor in
                if !CredentialScopeRegistry.shared.isCurrent(ownerCapture) { boundaryReset() }
            }
        }
        .onDisappear { password = ""; pendingUndo = nil; forgetOrigin = nil; forgetRequest = nil }
    }

    // MARK: Remembered releases

    /// Lite plays usenet only through TorBox, which never says a release is missing on every provider, so Lite
    /// remembers played releases only and its note promises nothing more. A full build promises missing
    /// releases only once the local engine has said it marks them (an engine without release outcomes does not).
    #if VORTX_NO_EMBEDDED_SERVER
    private static var rememberedReleasesNote: String { UsenetReleaseMemory.rememberedReleasesNote(marksMissing: false) }
    #else
    private static var rememberedReleasesNote: String {
        if UsenetLocalResolver.usesProtectedControl {
            return "These marks last only for this session. Opened means the player found the release. Playback started requires a first frame for the selected file. Unavailable means every listed link was missing on all saved providers."
        }
        return UsenetReleaseMemory.rememberedReleasesNote(marksMissing: UsenetReleaseMemory.shared.engineMarksMissing)
    }
    #endif

    private var rememberedReleasesSection: some View {
        let origin = ownerCapture, authorise = forgetOrigin
        return VStack(alignment: .leading, spacing: Theme.Space.md) {
            Text(Self.rememberedReleasesNote)
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textTertiary)
            Button("Forget remembered releases") {
                guard CredentialScopeRegistry.shared.isCurrent(origin) else { boundaryReset(); return }
                if UsenetLocalResolver.usesProtectedControl {
                    let request = UUID()
                    guard authorise?({ confirmed in
                        guard forgetRequest == request, CredentialScopeRegistry.shared.isCurrent(origin) else { return }
                        forgetRequest = nil
                        statusMessage = confirmed
                            ? "Device and active session marks cleared. Stored server history still needs confirmation."
                            : "Device marks cleared. Active session and stored server history still need confirmation."
                        isError = !confirmed
                    }) == true else {
                        fail("Playback settings changed. Reopen this screen to forget remembered releases.")
                        return
                    }
                    forgetRequest = request
                    UsenetReleaseMemory.shared.forgetPendingDiskConfirmation()
                    statusMessage = "Device marks cleared. Checking active session history…"
                } else {
                    UsenetReleaseMemory.shared.forgetAll()
                    Self.forgetEngineReleases()
                    statusMessage = "Remembered releases forgotten."
                }
                rememberedReleases = UsenetReleaseMemory.shared.recordCount
                isError = false
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            .disabled(rememberedReleases == 0 && !Self.engineMayRemember)
        }
    }

    /// The local engine keeps its own book of releases, which this screen cannot count, so the control stays
    /// available while one runs. Lite has no engine.
    private static var engineMayRemember: Bool {
        #if VORTX_NO_EMBEDDED_SERVER
        return false
        #else
        return UsenetLocalResolver.usesProtectedControl || StremioServer.usenetEndpoint != nil
        #endif
    }

    /// Ask the local engine to forget its book too. Once it did, the forget owed since an account boundary is paid
    /// and whatever the open lists learned from it meanwhile is dropped (`UsenetReleaseOutcomes.forgetOnEngine`).
    private static func forgetEngineReleases() {
        #if !VORTX_NO_EMBEDDED_SERVER
        guard let base = StremioServer.usenetEndpoint?.base else { return }
        let memory = UsenetReleaseMemory.shared
        let generation = memory.engineGeneration
        Task.detached(priority: .utility) {
            _ = await UsenetReleaseOutcomes.forgetOnEngine(base: base, memory: memory, generation: generation)
        }
        #endif
    }

    // MARK: Saved server list

    private var canRequestLimits: Bool {
        #if (os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER
        return VortxNativeServer.permitsLimits(VortxNativeServer.limitsViewer(ownerCapture), servers: servers)
        #else
        return false
        #endif
    }

    #if (os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER
    private func updateLimits(_ requested: Bool, viewer: String) {
        guard viewer == VortxNativeServer.limitsViewer(ownerCapture),
              let stored = UsenetProviderStore.loadServerList(ownerCapture: ownerCapture)?.servers,
              stored.map({ row in var copy = row; copy.password = ""; return copy }) == servers else {
            load()
            return
        }
        let updated = requested ? VortxNativeServer.requestLimits(ownerCapture, servers: stored)
                                : VortxNativeServer.cancelLimits(ownerCapture, servers: stored)
        if updated { limitsRequested = requested }
        isError = !updated
        statusMessage = updated ? nil : "Could not change the next launch. Check the saved servers and try again."
    }
    #endif

    private var serverList: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            #if (os(iOS) && VORTX_ENGINE_SERVER) || (os(macOS) && !VORTX_NO_EMBEDDED_SERVER)
            UsenetRepairToggle(capture: ownerCapture, ready: repairReady)
            #endif
            #if (os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER
            if let viewer = limitsViewer, viewer == VortxNativeServer.limitsViewer(ownerCapture),
               limitsRequested || VortxNativeServer.mayRequestLimits(servers) {
                Toggle("Use saved server limits on next launch", isOn: Binding(
                    get: { limitsRequested }, set: { updateLimits($0, viewer: viewer) }))
                Text("Open the app again within 12 hours. Only this profile and list can use backups for that launch. Metered and blocked servers stay off. Unsupported lists stay paused.")
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textSecondary)
            }
            #endif
            if servers.contains(where: { $0.usage != .unmetered }),
               let note = UsenetProviderCopy.restrictionNote(
                   canRequestLimits: canRequestLimits, active: servers.contains { $0.enabled && $0.usage != .unmetered }) {
                Text(note)
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.danger)
            }
            ForEach(Array(servers.enumerated()), id: \.element.id) { index, server in
                serverCard(server, index: index)
            }
            if UsenetProviderCopy.playsOnDevice {
                Text("List order sets the priority of your unmetered primaries.")
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textTertiary)
            }
            if canRequestLimits && servers.contains(where: { $0.enabled && $0.usage == .backup }) {
                if !servers.contains(where: { $0.enabled && $0.useSSL && $0.usage == .unmetered && storedPasswordIDs.contains($0.id) }) {
                    Text("Backups are paused. Enable an unmetered primary with a secure login.")
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.danger)
                }
            }
        }
    }

    private func serverCard(_ server: UsenetProviderServer, index: Int) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(server.name.isEmpty ? server.host : server.name)
                        .font(Theme.Typography.body)
                    // Redacted, credential-free line; the stored password is never rendered.
                    Text("\(server.host):\(server.port) \(server.useSSL ? "SSL" : "plain")\(server.enabled ? "" : " · off")")
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textTertiary)
                }
                Spacer()
                if editingID != server.id {
                    Toggle("Enabled", isOn: Binding(
                        get: { server.enabled },
                        set: { toggle(server, enabled: $0) }))
                        .tint(Theme.Palette.accent)
                        .labelsHidden()
                }
            }
            Text("Saved connection limit · \(server.maxConnections)")
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textSecondary)
            if server.usage == .backup {
                Text("Backup · confirmed missing articles only")
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textSecondary)
            } else if server.usage != .unmetered {
                Text(server.usage == .metered ? "Metered · automatic use paused" : "Blocked · automatic use paused")
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textSecondary)
            }
            if !server.useSSL {
                Text("Login paused. Edit this server to use its secure port.")
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textSecondary)
            }
            if editingID != server.id {
                HStack(spacing: Theme.Space.md) {
                    Button("Edit") { beginEdit(server) }
                        .buttonStyle(ChipButtonStyle(selected: false))
                    Button("Up") { move(server, offset: -1) }
                        .buttonStyle(ChipButtonStyle(selected: false))
                        .disabled(index == 0)
                    Button("Down") { move(server, offset: 1) }
                        .buttonStyle(ChipButtonStyle(selected: false))
                        .disabled(index == servers.count - 1)
                    if confirmingDeleteID == server.id {
                        Button("Confirm remove") { delete(server, at: index) }
                            .buttonStyle(ChipButtonStyle(selected: true))
                        Button("Keep") { confirmingDeleteID = nil; pendingUndo = nil }
                            .buttonStyle(ChipButtonStyle(selected: false))
                    } else {
                        Button("Remove") { confirmingDeleteID = server.id }
                            .buttonStyle(ChipButtonStyle(selected: false))
                    }
                }
            }
        }
        .padding(Theme.Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .vortxSettingsCard()
    }

    // MARK: Add / Edit form

    private var editorCard: some View {
        VStack(alignment: .leading, spacing: Theme.Space.lg) {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                fieldLabel("Name")
                TextField("My provider", text: $name)

                fieldLabel("Server host")
                TextField("news.example.com", text: $host)
                    .font(.system(size: 15, design: .monospaced))
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    #endif

                fieldLabel("Username")
                TextField("Your provider username", text: $username)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    #endif

                fieldLabel("Password")
                SecureField(canKeepStoredPassword
                            ? "Saved - leave blank to keep" : "Your provider password", text: $password)
                    .font(.system(size: 15, design: .monospaced))
                    #if os(iOS)
                    .textContentType(.password)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    #endif
            }
            .padding(Theme.Space.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .vortxSettingsCard()

            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                Picker("Server use", selection: $usage) {
                    Text("Unmetered primary").tag(UsenetProviderServer.AutomaticUse.unmetered)
                    Text("Backup when missing").tag(UsenetProviderServer.AutomaticUse.backup)
                    Text("Metered").tag(UsenetProviderServer.AutomaticUse.metered)
                    Text("Blocked").tag(UsenetProviderServer.AutomaticUse.blocked)
                }
                if usage != .unmetered,
                   let note = UsenetProviderCopy.restrictionNote(canRequestLimits: canRequestLimits, active: false) {
                    Text(note)
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.danger)
                }
                if canRequestLimits && usage == .backup {
                    Text("Choose an unmetered account. A supported backup is used only after every primary confirms the same article is missing. Timeouts and login errors never trigger it.")
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textSecondary)
                } else if canRequestLimits && usage != .unmetered {
                    Text("Metered and blocked servers stay out of automatic playback.")
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textTertiary)
                }

                fieldLabel("Port")
                TextField("563", text: $portText)
                    .font(.system(size: 15, design: .monospaced))
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    #endif

                fieldLabel("Max connections")
                TextField("10", text: $maxConnText)
                    .font(.system(size: 15, design: .monospaced))
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    #endif

                if UsenetProviderCopy.playsOnDevice {
                    Text("Choose 1–100 connections. Leave room for other devices on your plan. Lower this limit if the server refuses connections.")
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textSecondary)
                } else {
                    Text("You can save 1–100 connections. Lite uses TorBox, so this setting does not change playback here.")
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textSecondary)
                }

                Text("Logins are encrypted. Most providers use port 563. Check your provider’s secure port before saving.")
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textTertiary)
            }
            .padding(Theme.Space.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .vortxSettingsCard()

            HStack(spacing: Theme.Space.md) {
                Button(editingID == nil ? "Add" : "Save") { saveEditor() }
                    .buttonStyle(PrimaryActionStyle())
                    .disabled(!canSaveEditor)
                Button("Cancel") { closeEditor() }
                    .buttonStyle(ChipButtonStyle(selected: false))
            }
        }
    }

    private func fieldLabel(_ text: String) -> some View {
        Text(text)
            .font(Theme.Typography.label)
            .foregroundStyle(Theme.Palette.textTertiary)
    }

    // MARK: Load / persist

    /// Reload the saved list with passwords blanked. Only structural + non-secret fields enter UI state.
    private func load() {
        guard CredentialScopeRegistry.shared.isCurrent(ownerCapture) else {
            boundaryReset()
            return
        }
        let stored = UsenetProviderStore.loadServerList(ownerCapture: ownerCapture)?.servers ?? []
        #if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || VORTX_PROTECTED_CONTROL_TEST
        forgetOrigin = nil
        forgetRequest = nil
        if let session = VortxNativeServer.protectedSession, let epoch = LegacyWatchOwnership.captureApplicationEpoch(),
           let viewer = UsenetViewerFence.capture() {
            let origin = ownerCapture
            forgetOrigin = session.captureForget {
                viewer() && CredentialScopeRegistry.shared.isCurrent(origin) && LegacyWatchOwnership.applicationEpochIsCurrent(epoch)
            }
        }
        #endif
        #if (os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER
        let active = stored.filter(\.enabled)
        let eligible = active.count <= UsenetNodeClient.providerLimit && active.allSatisfy(\.canConnect)
            && active.contains { $0.usage == .unmetered } && active.contains { $0.usage != .unmetered }
        limitsViewer = eligible ? VortxNativeServer.limitsViewer(ownerCapture) : nil
        limitsRequested = eligible && VortxNativeServer.hasRequestedLimits(ownerCapture, servers: active)
        #endif
        rememberedReleases = UsenetReleaseMemory.shared.recordCount
        storedPasswordIDs = Set(stored.filter { !$0.password.isEmpty }.map(\.id))
        #if (os(iOS) && VORTX_ENGINE_SERVER) || (os(macOS) && !VORTX_NO_EMBEDDED_SERVER)
        repairReady = UsenetRepairAccess.eligibleServers(stored) != nil
        #endif
        servers = stored.map { var redacted = $0; redacted.password = ""; return redacted }
        if servers.isEmpty, !isAdding, editingID == nil { closeEditor() }
    }

    /// Merge UI state (blank passwords) with the stored secrets for the SAME ids only, then persist the
    /// whole ordered list. A blank password therefore retains exactly that server's saved password; a
    /// server with no stored secret must carry a non-empty entered password (enforced in `canSaveEditor`).
    private func persist() -> Bool {
        guard CredentialScopeRegistry.shared.isCurrent(ownerCapture) else { boundaryReset(); return false }
        let stored = UsenetProviderStore.loadServerList(ownerCapture: ownerCapture)?.servers ?? []
        let merged = servers.map { server in
            var full = server
            if full.password.isEmpty, let old = stored.first(where: { $0.id == server.id }),
               old.canKeepPassword(host: server.host, port: server.port, username: server.username) {
                full.password = old.password
            }
            return full
        }
        let ok = UsenetProviderStore.save(UsenetProviderServerList(servers: merged), ownerCapture: ownerCapture)
        // Always resync from the Keychain: a failed write left the previous value in place, so the UI must
        // reflect reality rather than an unsaved in-memory mutation. The editor's typed fields survive.
        load()
        if !ok { fail("Could not save to the keychain. Nothing was changed; try again.") }
        return ok
    }

    // MARK: Actions

    private func beginAdd() {
        pendingUndo = nil
        closeEditor()
        isAdding = true
        name = ""; host = ""; username = ""; password = ""
        portText = "563"; maxConnText = "10"
    }

    private func beginEdit(_ server: UsenetProviderServer) {
        pendingUndo = nil
        closeEditor()
        editingID = server.id
        usage = server.usage
        name = server.name
        host = server.host
        portText = String(server.suggestedSecurePort)
        username = server.username
        maxConnText = String(server.maxConnections)
        password = "" // never prefill the stored secret; blank keeps it
    }

    private func closeEditor() {
        password = ""
        usage = .unmetered
        isAdding = false
        editingID = nil
        confirmingDeleteID = nil
    }

    private var canKeepStoredPassword: Bool {
        guard let id = editingID, storedPasswordIDs.contains(id), let port = Int(portText),
              let old = servers.first(where: { $0.id == id }) else { return false }
        return old.canKeepPassword(host: host, port: port, username: username)
    }

    private var canSaveEditor: Bool {
        return UsenetProviderConfiguration.isBareHost(host)
            && !username.isEmpty
            && (!password.isEmpty || canKeepStoredPassword)
            && (Int(portText).map { (1...65535).contains($0) } ?? false)
            && (Int(maxConnText).map { (1...100).contains($0) } ?? false)
    }

    private func saveEditor() {
        guard let port = Int(portText), let maxConns = Int(maxConnText) else {
            fail("Enter a valid port and connection count.")
            return
        }
        let trimmedHost = host.trimmingCharacters(in: .whitespaces)
        let structural = UsenetProviderConfiguration.isBareHost(trimmedHost) && !username.isEmpty
            && (1...65535).contains(port) && (1...100).contains(maxConns)
        if let id = editingID, let index = servers.firstIndex(where: { $0.id == id }) {
            // Blank password keeps exactly THIS server's stored password; id, position and enabled state
            // are preserved so the stable identity (and priority slot) survive the edit.
            guard structural, !password.isEmpty || canKeepStoredPassword else {
                fail("Fill in the host, username, and password.")
                return
            }
            var edited = servers[index]
            edited.name = name.isEmpty ? trimmedHost : name
            edited.host = trimmedHost
            edited.port = port
            edited.username = username
            if !password.isEmpty { edited.password = password }
            edited.maxConnections = maxConns
            edited.useSSL = true
            edited.usage = usage
            servers[index] = edited
            if persist() {
                closeEditor()
                statusOk("Saved. \(edited.name) keeps its priority slot.")
            }
        } else {
            // Add: an empty password is invalid - a NEW server has nothing to retain.
            guard structural, !password.isEmpty else {
                fail("Fill in the host, username, and password.")
                return
            }
            var added = UsenetProviderServer(name: name.isEmpty ? trimmedHost : name, host: trimmedHost,
                                             port: port, username: username, password: password,
                                             maxConnections: maxConns, useSSL: true, enabled: true)
            added.usage = usage
            servers.append(added)
            if persist() {
                closeEditor()
                statusOk("Added \(added.name) at priority \(servers.count).")
            }
        }
    }

    private func toggle(_ server: UsenetProviderServer, enabled: Bool) {
        pendingUndo = nil
        guard let index = servers.firstIndex(where: { $0.id == server.id }) else { return }
        servers[index].enabled = enabled
        confirmingDeleteID = nil
        if persist() {
            statusOk("\(servers[index].name) \(enabled ? "enabled" : "disabled").")
        }
    }

    /// Move Up / Down are plain focusable buttons: a tv remote selects them exactly like every other
    /// control on this screen. Reordering rewrites the whole ordered list, i.e. the saved priority.
    private func move(_ server: UsenetProviderServer, offset: Int) {
        pendingUndo = nil
        guard let index = servers.firstIndex(where: { $0.id == server.id }) else { return }
        let target = index + offset
        guard servers.indices.contains(target) else { return }
        servers.swapAt(index, target)
        confirmingDeleteID = nil
        if persist() { statusOk("Priority updated.") }
    }

    /// Delete is explicit (a second confirming tap) and recoverable: the removed server, its stored
    /// password and its exact priority slot are held for Undo until the next action.
    private func delete(_ server: UsenetProviderServer, at index: Int) {
        pendingUndo = nil
        // Capture the full server (with its stored secret) from the Keychain before removal, for Undo.
        guard CredentialScopeRegistry.shared.isCurrent(ownerCapture) else { boundaryReset(); return }
        let stored = UsenetProviderStore.loadServerList(ownerCapture: ownerCapture)?.servers.first { $0.id == server.id } ?? server
        servers.removeAll { $0.id == server.id }
        confirmingDeleteID = nil
        if persist() {
            pendingUndo = (server: stored, index: min(index, servers.count))
            statusOk("Removed \(stored.name). Tap Undo remove to restore it.")
        }
    }

    private func undoDelete() {
        guard let undo = pendingUndo else { return }
        let index = min(undo.index, servers.count)
        servers.insert(undo.server, at: index)
        pendingUndo = nil
        if persist() {
            statusOk("Restored \(undo.server.name) at its priority slot.")
        }
    }

    private func statusOk(_ message: String) {
        isError = false
        statusMessage = message
    }

    private func fail(_ message: String) {
        isError = true
        statusMessage = message
    }

    private func boundaryReset() {
        #if (os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER
        limitsViewer = nil
        limitsRequested = false
        #endif
        servers = []
        storedPasswordIDs = []
        #if (os(iOS) && VORTX_ENGINE_SERVER) || (os(macOS) && !VORTX_NO_EMBEDDED_SERVER)
        repairReady = false
        #endif
        pendingUndo = nil
        password = ""
        usage = .unmetered
        isAdding = false
        editingID = nil
        ownerCapture = CredentialScopeRegistry.shared.capture()
        load()
    }
}
