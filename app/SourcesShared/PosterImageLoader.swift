import CryptoKit
import Foundation

#if !POSTER_NEGATIVE_CACHE_POLICY_TESTING
import SwiftUI
#if canImport(UIKit)
import UIKit
public typealias VXPosterImage = UIImage
#elseif canImport(AppKit)
import AppKit
public typealias VXPosterImage = NSImage
#endif
import ImageIO
import CoreGraphics
#endif

/// Failure identity for poster bytes. The normalized URL is retained only as a SHA-256 digest so signed
/// query values or title identifiers never become long-lived diagnostic or cache metadata.
struct PosterImageNegativeCacheKey: Hashable, Sendable {
    enum Variant: String, Sendable {
        case poster
        case averageColor
    }

    let normalizedURLDigest: String
    let variant: Variant
    let maxPixel: Int
    let grant: UUID?

    init(url: URL, variant: Variant, maxPixel: Int, grant: UUID? = nil) {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        if var resolved = components {
            resolved.scheme = resolved.scheme?.lowercased()
            resolved.host = resolved.host?.lowercased()
            resolved.fragment = nil
            if (resolved.scheme == "http" && resolved.port == 80)
                || (resolved.scheme == "https" && resolved.port == 443) {
                resolved.port = nil
            }
            components = resolved
        }
        let normalized = components?.string ?? url.absoluteString
        let digest = SHA256.hash(data: Data(normalized.utf8))
        normalizedURLDigest = digest.map { String(format: "%02x", $0) }.joined()
        self.variant = variant
        self.maxPixel = maxPixel
        self.grant = grant
    }
}

enum PosterImageNegativeCacheFailure: Sendable {
    case transient
    case terminal
}

enum PosterImageNegativeCachePolicy {
    static let transientTTL: TimeInterval = 5
    static let terminalTTL: TimeInterval = 10 * 60

    static func ttl(for failure: PosterImageNegativeCacheFailure) -> TimeInterval {
        switch failure {
        case .transient: transientTTL
        case .terminal: terminalTTL
        }
    }

    /// A response that cannot become an image without the resource changing gets the longer expiry.
    /// Authentication, throttling, timeouts, and server failures retry after the short backoff.
    static func failure(forHTTPStatus status: Int) -> PosterImageNegativeCacheFailure? {
        guard !(200..<300).contains(status) else { return nil }
        switch status {
        case 400, 404, 405, 406, 410, 411, 413, 414, 415, 416, 422:
            return .terminal
        default:
            return .transient
        }
    }

    static func failure(
        forNetworkError error: Error,
        taskIsCancelled: Bool
    ) -> PosterImageNegativeCacheFailure? {
        if taskIsCancelled { return nil }
        if let urlError = error as? URLError, urlError.code == .cancelled { return nil }
        return .transient
    }
}

/// Small actor-isolated expiry map. It has no timer or persistence: expired entries are removed lazily,
/// and insertion order provides deterministic bounded eviction when many distinct artwork hosts fail.
actor PosterImageNegativeCache {
    private struct Entry: Sendable {
        let expiresAt: TimeInterval
        let sequence: UInt64
    }

    private let capacity: Int
    private var entries: [PosterImageNegativeCacheKey: Entry] = [:]
    private var nextSequence: UInt64 = 0

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    func shouldSuppress(
        _ key: PosterImageNegativeCacheKey,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        guard let entry = entries[key] else { return false }
        if entry.expiresAt <= now {
            entries.removeValue(forKey: key)
            return false
        }
        return true
    }

    func record(
        _ key: PosterImageNegativeCacheKey,
        failure: PosterImageNegativeCacheFailure,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        purgeExpired(now: now)
        let sequence = nextSequence
        nextSequence &+= 1
        entries[key] = Entry(
            expiresAt: now + PosterImageNegativeCachePolicy.ttl(for: failure),
            sequence: sequence
        )
        if entries.count > capacity,
           let oldest = entries.min(by: { $0.value.sequence < $1.value.sequence })?.key {
            entries.removeValue(forKey: oldest)
        }
    }

    func clear(_ key: PosterImageNegativeCacheKey) {
        entries.removeValue(forKey: key)
    }

    func entryCount(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Int {
        purgeExpired(now: now)
        return entries.count
    }

    private func purgeExpired(now: TimeInterval) {
        var expired: [PosterImageNegativeCacheKey] = []
        for (key, entry) in entries where entry.expiresAt <= now {
            expired.append(key)
        }
        for key in expired {
            entries.removeValue(forKey: key)
        }
    }
}

/// A synchronous, explicit LRU for decoded images. `NSCache` is intentionally not used here: its limits are
/// eviction hints, while decoded 4K images need hard count and byte ceilings alongside playback buffers.
///
/// `@unchecked Sendable` is safe because every mutable field below is accessed only while `lock` is held.
/// Stored values are returned as the platform image objects the caller already owns; the cache never mutates
/// a value after insertion.
final class DecodedImageLRU<Value>: @unchecked Sendable {
    private struct Entry {
        let value: Value
        let cost: Int
        var tick: UInt64
    }

    private let lock = NSLock()
    private let countCapacity: Int
    private let byteCapacity: Int
    private var entries: [String: Entry] = [:]
    /// What `releaseAll` let go of. An image that a view still shows is found here and kept again.
    private struct Released {
        weak var object: AnyObject?
        let cost: Int
    }
    private var released: [String: Released] = [:]
    private var totalCost = 0
    private var nextTick: UInt64 = 0

    init(countCapacity: Int, byteCapacity: Int) {
        self.countCapacity = max(1, countCapacity)
        self.byteCapacity = max(1, byteCapacity)
    }

    func value(forKey key: String) -> Value? {
        lock.lock()
        defer { lock.unlock() }
        guard var entry = entries[key] else {
            guard let left = released.removeValue(forKey: key), let value = left.object as? Value else { return nil }
            _ = store(value, forKey: key, cost: left.cost)
            return value
        }
        entry.tick = nextTick
        nextTick &+= 1
        entries[key] = entry
        return entry.value
    }

    /// Inserts only when the actual decoded cost fits. A replacement first releases its old cost, then least
    /// recently used entries are evicted until both hard limits permit the new image.
    @discardableResult
    func insert(_ value: Value, forKey key: String, cost: Int) -> Bool {
        guard cost > 0, cost <= byteCapacity else { return false }
        lock.lock()
        defer { lock.unlock() }
        released.removeValue(forKey: key)
        return store(value, forKey: key, cost: cost)
    }

    /// Lets go of every image. One that a view still holds costs nothing more to keep, so it can still be looked
    /// up: a card that asks again while its picture is on screen gets that picture and not an empty frame.
    /// With a budget the most recently used images whose key `keeps` accepts stay, up to `total` together.
    func releaseAll(keepingUpTo total: Int = 0, where keeps: (String) -> Bool = { _ in false }) {
        lock.lock()
        defer { lock.unlock() }
        var kept: [String: Entry] = [:]
        var keptCost = 0
        for (key, entry) in entries.filter({ keeps($0.key) }).sorted(by: { $0.value.tick > $1.value.tick }) {
            guard entry.cost <= total - keptCost else { break }
            kept[key] = entry
            keptCost += entry.cost
        }
        released = released.filter { $0.value.object != nil }
            .merging(entries.filter { kept[$0.key] == nil }
                .mapValues { Released(object: $0.value as AnyObject, cost: $0.cost) }) { $1 }
        entries = kept
        totalCost = keptCost
    }

    /// Called while the lock is held.
    private func store(_ value: Value, forKey key: String, cost: Int) -> Bool {
        if let old = entries.removeValue(forKey: key) { totalCost -= old.cost }
        while entries.count >= countCapacity || totalCost > byteCapacity - cost {
            guard let oldest = entries.min(by: { $0.value.tick < $1.value.tick })?.key,
                  let evicted = entries.removeValue(forKey: oldest) else { break }
            totalCost -= evicted.cost
        }
        guard entries.count < countCapacity, totalCost <= byteCapacity - cost else { return false }
        entries[key] = Entry(value: value, cost: cost, tick: nextTick)
        nextTick &+= 1
        totalCost += cost
        return true
    }

    func residentCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    func residentCost() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return totalCost
    }
}

#if !POSTER_NEGATIVE_CACHE_POLICY_TESTING
/// The single poster / catalog-art byte loader shared by every native Apple surface (iPhone, iPad, Mac,
/// tvOS). It exists because the app was decoding poster bytes ON the main actor and fetching every poster
/// through `URLSession.shared`, whose default `URLCache` is far too small to hold a catalog page. The result
/// was the "half the posters stay blank + the whole app is laggy on open" report: posters thrashed the tiny
/// shared cache (constant re-fetch), competed with trickplay / ratings / sync on the same connection pool,
/// and each decode blocked the main thread while the user scrolled.
///
/// This loader fixes all three:
///   1. A DEDICATED, generously-sized `URLCache` owned only by this loader's session (built once at launch via
///      `configureSharedCache`) so a whole catalog page of poster bytes stays cached across scrolls and
///      relaunches instead of evicting. It never replaces `URLCache.shared`, so unrelated requests (sync,
///      ratings, l10n, config) keep the small system default and are not pulled into the 512 MB poster store.
///   2. A BOUNDED-concurrency gate (`ConcurrencyGate`) so a grid appearing fires a handful of fetches at a
///      time, never hundreds at once (which is what starved individual posters into coming back empty).
///   3. OFF-MAIN decode + downsample via ImageIO, so the main thread never decodes a poster while scrolling.
///
/// A decoded in-memory LRU sits on top so a poster shown in several rails decodes once. Every miss is
/// retried on the next appear (a scroll-away cancel is not a failure), so a transient miss never latches a
/// permanently blank card. Callers keep their own frame / crop / clip; this only returns the decoded image.
enum PosterImageLoader {
    private static let negativeCache = PosterImageNegativeCache(capacity: 512)

    // MARK: dedicated poster URLCache (built once, owned by this loader's session only)

    /// The loader's OWN generously-sized `URLCache`, wired only into `PosterImageLoader.session` below. The
    /// default iOS shared cache is ~4 MB memory / ~20 MB disk, which cannot hold one catalog page of posters,
    /// so `.returnCacheDataElseLoad` re-fetched nearly every poster on every scroll. Sized here to comfortably
    /// hold many pages of poster JPEGs so the cache actually serves them. This deliberately does NOT touch
    /// `URLCache.shared`: replacing the process-wide cache would swallow every unrelated request (sync,
    /// ratings, l10n, config) into this 512 MB poster store. Kept separate so posters get their big cache and
    /// everything else keeps the system default.
    private static let cache: URLCache = {
        // 64 MB memory / 512 MB disk: posters are small JPEGs, so this holds thousands of them and survives
        // relaunch (disk), which is exactly what turns the poster grid from "re-fetch everything" into
        // "serve from cache". Well within the increased-memory entitlement the native targets already carry.
        let memoryCapacity = 64 * 1024 * 1024
        let diskCapacity = 512 * 1024 * 1024
        return URLCache(memoryCapacity: memoryCapacity, diskCapacity: diskCapacity, diskPath: "vortx-images")
    }()

    /// Retained for call-site compatibility: forces the dedicated cache + session to build once at launch,
    /// before any image request, so the first poster page is served warm. Idempotent (lazy statics build once).
    static func configureSharedCache() {
        _ = session
        _ = releasesOnMemoryWarning
        VXProbe.log("poster", "configureSharedCache built dedicated poster cache memory=64MB disk=512MB diskPath=vortx-images")
    }

    /// Privacy: a poster URL can carry a title id (and, for some art sources, signed query params) in its path,
    /// so probe logs only ever record the HOST, never the raw URL. Enough to tell which art source served a
    /// poster without leaking what the user is browsing. Evaluated lazily inside `VXProbe.log`'s autoclosure.
    private static func probeHost(_ urlString: String?) -> String {
        guard let raw = urlString, let host = URL(string: raw)?.host else { return "?" }
        return host
    }

    private static func probeError(_ error: Error) -> String {
        if let urlError = error as? URLError {
            return "url-\(urlError.code.rawValue)"
        }
        return String(describing: type(of: error))
    }

    // MARK: bounded-concurrency image session

    /// A dedicated session for image bytes so poster fetches share a connection pool sized for many small
    /// GETs and do NOT contend with `URLSession.shared` (sync, ratings, trickplay, add-on manifests). Uses the
    /// loader's OWN large `cache` (not `URLCache.shared`) for disk persistence; `.returnCacheDataElseLoad` is
    /// set per request.
    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.timeoutIntervalForRequest = 20
        cfg.urlCache = cache
        cfg.requestCachePolicy = .returnCacheDataElseLoad
        return URLSession(configuration: cfg)
    }()

    // A provider can serve different bytes at the same URL for different viewers.
    // Scoped images reuse the bounded decoded cache only, never shared HTTP responses.
    private static let scopedSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.timeoutIntervalForRequest = 20
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.urlCredentialStorage = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg)
    }()

    /// Fetch bytes and own the shared response/error policy for both poster and tint variants.
    private static func fetchData(
        for request: URLRequest,
        key: PosterImageNegativeCacheKey,
        rawURL: String
    ) async -> Data? {
        do {
            let transport = key.grant == nil ? session : scopedSession
            let (data, response) = try await transport.data(for: request)
            if Task.isCancelled { return nil }
            if let http = response as? HTTPURLResponse,
               let failure = PosterImageNegativeCachePolicy.failure(forHTTPStatus: http.statusCode) {
                if key.grant == nil { cache.removeCachedResponse(for: request) }
                await negativeCache.record(key, failure: failure)
                VXProbe.log(
                    "poster",
                    "fetch HTTP host=\(probeHost(rawURL)) status=\(http.statusCode) -> negative-cache"
                )
                return nil
            }
            return data
        } catch {
            if let failure = PosterImageNegativeCachePolicy.failure(
                forNetworkError: error,
                taskIsCancelled: Task.isCancelled
            ) {
                await negativeCache.record(key, failure: failure)
            }
            if !Task.isCancelled {
                VXProbe.log(
                    "poster",
                    "fetch ERROR host=\(probeHost(rawURL)) error=\(probeError(error)) -> nil-because-failed"
                )
            }
            return nil
        }
    }

    /// Caps how many poster fetches run at once. A grid appearing enqueues dozens of loads; without a cap they
    /// all hit the network simultaneously and starve each other (the blank-poster symptom). 6 in flight keeps
    /// the pipe full without the stampede.
    private actor ConcurrencyGate {
        private let limit: Int
        private var active = 0
        // Waiters are FIFO but keyed by id so a cancelled waiter can be pulled out of the middle of the queue
        // (a scrolled-off cell whose .task is cancelled while still waiting for a permit) without disturbing the
        // others. `order` preserves the hand-off order; `pending` holds the suspended continuations. Each
        // continuation resumes with a Bool: true = permit granted, false = removed by cancellation.
        private var pending: [UInt64: CheckedContinuation<Bool, Never>] = [:]
        private var order: [UInt64] = []
        private var nextID: UInt64 = 0
        init(limit: Int) { self.limit = limit }

        /// Acquire a permit. Returns `true` if a permit was granted, `false` if the caller was cancelled while
        /// waiting (in which case NO permit is held and the caller must not call `release()`). Cancellation-safe:
        /// a cancelled waiter removes itself from the queue and hands its already-counted permit to the next
        /// waiter, so a scroll-away cancel never leaks a permit and slowly starves the grid.
        func acquire() async -> Bool {
            if active < limit { active += 1; return true }
            if Task.isCancelled { return false }
            let id = nextID
            nextID &+= 1
            // Wait for a permit HANDED OFF by release() or pulled by cancelWaiter(); the permit is already
            // counted in `active`, so we must NOT increment again on the grant path (doing so, plus a fresh
            // acquire slipping in during the decrement/resume gap, let `active` exceed `limit` and over-admit
            // loads, the very stampede this gate prevents). The continuation resumes with the outcome exactly
            // once: true = permit held, false = removed by cancellation. Enqueue and removal are actor-
            // serialized, so there is no double-resume.
            return await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    order.append(id)
                    pending[id] = continuation
                }
            } onCancel: {
                Task { await self.cancelWaiter(id) }
            }
        }

        func release() {
            // Hand the permit to the next waiter if any (active unchanged - the permit just moves); otherwise
            // free it. `order` may hold ids already removed by cancellation, so skip past those.
            while let id = order.first {
                order.removeFirst()
                if let continuation = pending.removeValue(forKey: id) { continuation.resume(returning: true); return }
            }
            active -= 1
        }

        /// A waiter cancelled while suspended: pull it from the queue and resume it with `false` so it holds no
        /// permit, then hand the place it held in line to the NEXT waiter (or free it). No-op if it was already
        /// granted a permit or already removed (release ran first): its id is gone from `pending`.
        private func cancelWaiter(_ id: UInt64) {
            guard let continuation = pending.removeValue(forKey: id) else { return }
            order.removeAll { $0 == id }
            continuation.resume(returning: false)
            // A suspended waiter holds NO permit: `active` is incremented only on acquire's fast path or by
            // release's hand-off, never on enqueue. So there is nothing to free or hand off here. Calling
            // release() would spuriously drop a permit the waiter never held and drive `active` negative.
        }
    }
    private static let gate = ConcurrencyGate(limit: 6)
    /// A single large ImageIO decode at a time avoids a hero transition competing with another 4K decode for
    /// CPU and transient bitmap memory. Normal poster work retains the six-request pipeline above.
    private static let ultraHDGate = ConcurrencyGate(limit: 1)

    // MARK: decoded-image memory cache

    /// In-memory decoded cache on top of the URLCache (bytes). A key includes the decode ceiling, so a warm
    /// 1280 px backdrop cannot satisfy a later 4K hero request. The LRU enforces hard count and byte limits.
    ///
    /// Bounded by BOTH count and bytes, because a count alone bounds nothing that matters. 500 entries of
    /// decoded bitmap is a memory figure only if every entry is the same size, and they are not: `maxPixel`
    /// is per-call (a hero backdrop is far larger than a rail card), so the same 500 entries can be tens of
    /// MB or, at the largest sizes this loader hands out, on the order of a gigabyte. The explicit LRU makes
    /// the byte figure the real ceiling and keeps the entry count as a separate hard guard on tiny images.
    ///
    private static let memory = DecodedImageLRU<VXPosterImage>(
        countCapacity: 500,
        byteCapacity: HeroArtworkQualityPolicy.standardDecodedCacheBytes
    )

    /// 4K is a property of the active hero, not of the catalog. Keep it isolated from card artwork and cap it
    /// to the current hero plus one immediate replacement, avoiding a carousel-wide decoded 4K residency.
    private static let ultraHDMemory = DecodedImageLRU<VXPosterImage>(
        countCapacity: HeroArtworkQualityPolicy.maximumResident4KImages,
        byteCapacity: HeroArtworkQualityPolicy.ultraHDDecodedCacheBytes
    )

    /// Lets go of every decoded image, up to the whole budget of both caches. The bytes stay in the disk cache, and
    /// a picture on screen stays on screen because its view holds it.
    ///
    /// `keepingStills` leaves the last thirty or so pictures decoded at the size of an episode still. The prompt for
    /// the next episode only looks for one that is already decoded. The size is asked for by name, because small
    /// posters and logos the viewer passed later would otherwise push the still out.
    static func releaseDecodedImages(reason: String, keepingStills: Bool = false) {
        let resident = memory.residentCost() + ultraHDMemory.residentCost()
        let still = HeroArtworkQualityPolicy.decodedCacheSuffix(maxPixel: HeroArtworkQualityPolicy.episodeStillLongEdge)
        memory.releaseAll(keepingUpTo: keepingStills ? 24 * 1024 * 1024 : 0) { $0.hasSuffix(still) }
        ultraHDMemory.releaseAll()
        let kept = memory.residentCost()
        VXProbe.log("poster", "decoded images released reason=\(reason) budget=\(resident / (1024 * 1024))MB kept=\(kept / (1024 * 1024))MB")
    }

    /// The per-app memory warning of iPhone, iPad and Apple TV. A Mac app has no such warning and no limit it is
    /// stopped at, so nothing is released there. The observer lives as long as the process.
    private static let releasesOnMemoryWarning: Void = {
        #if canImport(UIKit)
        _ = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                                   object: nil, queue: nil) { @Sendable _ in
            releaseDecodedImages(reason: "memory-warning")
        }
        #endif
    }()

    private static func decodedMemory(maxPixel: Int) -> DecodedImageLRU<VXPosterImage> {
        maxPixel >= HeroArtworkQualityPolicy.ultraHDLongEdge ? ultraHDMemory : memory
    }

    /// Bytes one decoded poster occupies, measured from the backing bitmap's `bytesPerRow * height`. This is
    /// more accurate than assuming four bytes per pixel because Core Graphics may align rows. Falls back to a
    /// conservative point-size estimate when no CGImage is reachable, and never returns 0 so LRU accounting
    /// cannot admit an uncounted image.
    private static func decodedCost(_ image: VXPosterImage) -> Int {
        #if canImport(UIKit)
        if let cg = image.cgImage { return decodedCost(bytesPerRow: cg.bytesPerRow, height: cg.height) }
        let scale = image.scale
        return pointCost(width: image.size.width * scale, height: image.size.height * scale)
        #elseif canImport(AppKit)
        if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return decodedCost(bytesPerRow: cg.bytesPerRow, height: cg.height)
        }
        return pointCost(width: image.size.width, height: image.size.height)
        #else
        return 1
        #endif
    }

    private static func decodedCost(bytesPerRow: Int, height: Int) -> Int {
        guard bytesPerRow > 0, height > 0, bytesPerRow <= Int.max / height else { return Int.max }
        return bytesPerRow * height
    }

    /// The point-size fallback, guarded. `Int(Double)` TRAPS on a non-finite or out-of-range value, and this
    /// path runs only when no CGImage was reachable - exactly the degenerate-image case where a NaN or infinite
    /// `size` is plausible. Falling back to the floor of 1 keeps the entry countable instead of crashing on it.
    private static func pointCost(width: Double, height: Double) -> Int {
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return 1 }
        // Clamp before converting: the product (and its 4-byte multiply) must not overflow either. A million
        // points a side is orders of magnitude past any real poster and keeps both well inside Int.
        let pixelsWide = Int(min(width, 1_000_000))
        let pixelsHigh = Int(min(height, 1_000_000))
        return max(1, pixelsWide * pixelsHigh * 4)
    }

    /// A synchronous decoded-cache peek so a view can paint instantly on a cache hit without a task hop.
    static func cached(_ url: URL, maxPixel: CGFloat = 900) -> VXPosterImage? {
        let pixel = Int(maxPixel)
        return decodedMemory(maxPixel: pixel).value(
            forKey: HeroArtworkQualityPolicy.decodedCacheIdentity(url: url, maxPixel: pixel)
        )
    }

    // MARK: load

    /// Load + decode a poster image for `urlString`, off the main thread, bounded, cached. Returns nil on a
    /// real failure OR on cancellation (the caller treats nil-from-cancel as "retry next appear", so a
    /// scroll-away never latches a blank card). `maxPixel` downsamples very large art to a sane on-card size.
    static func load(_ urlString: String?, maxPixel: CGFloat = 900, grant: UUID? = nil) async -> VXPosterImage? {
        guard let raw = urlString, !raw.isEmpty, let url = URL(string: raw) else {
            VXProbe.log("poster", "load BAIL bad/empty host=\(probeHost(urlString)) -> nil")
            return nil
        }
        let pixel = Int(maxPixel)
        let identity = HeroArtworkQualityPolicy.decodedCacheIdentity(url: url, maxPixel: pixel)
        let cacheKey = grant.map { "\(identity)#grant=\($0)" } ?? identity
        let imageMemory = decodedMemory(maxPixel: pixel)
        if let hit = imageMemory.value(forKey: cacheKey) {
            return hit
        }
        let key = PosterImageNegativeCacheKey(
            url: url,
            variant: .poster,
            maxPixel: pixel,
            grant: grant
        )
        if await negativeCache.shouldSuppress(key) {
            return nil
        }

        // Serialize large decodes before taking one of the six normal image permits. Otherwise several 4K
        // waiters could occupy the normal pipeline while queued behind the one large-decode slot.
        let needsUltraHDPermit = pixel >= HeroArtworkQualityPolicy.ultraHDLongEdge
        if needsUltraHDPermit {
            guard await ultraHDGate.acquire() else { return nil }
        }
        // Function-scoped: a defer inside the if block released the permit before the load/decode.
        defer { if needsUltraHDPermit { Task { await ultraHDGate.release() } } }
        // A cancelled acquire holds NO permit, so return without releasing (releasing here would free a permit
        // we never took and let `active` drift below zero, over-admitting loads). Only release when granted.
        guard await gate.acquire() else {
            return nil
        }
        defer { Task { await gate.release() } }
        // A cancel between acquiring the gate and starting the fetch: bail without a network hit.
        if Task.isCancelled {
            return nil
        }
        // A queued request may have waited behind an identical failure or success. Recheck after acquiring
        // so the queue does not immediately repeat work that completed while this task was suspended.
        if let hit = imageMemory.value(forKey: cacheKey) {
            return hit
        }
        if await negativeCache.shouldSuppress(key) {
            return nil
        }

        var req = URLRequest(url: url)
        req.cachePolicy = grant == nil ? .returnCacheDataElseLoad : .reloadIgnoringLocalCacheData
        // Sign via HEADERS (not a query signature) for our gated art hosts (poster.vortx.tv / erdb.vortx.tv):
        // this path owns the URLRequest, and headers are NOT part of the URLCache key, so the large disk
        // cache above stays warm. A query-signed URL would carry a per-second `vts` and change the cache key
        // every second, reintroducing the "re-fetch every poster" thrash this loader exists to fix. No-op
        // (fail-open) for any non-gated host (tmdb / metahub / add-on art) and for an unprovisioned build.
        VortXEdgeAuth.sign(&req)
        guard let data = await fetchData(for: req, key: key, rawURL: raw) else {
            return nil
        }
        // Decode + downsample OFF the main thread so scrolling never blocks on a poster decode.
        guard !Task.isCancelled else { return nil }
        guard let image = decode(data, maxPixel: maxPixel) else {
            if grant == nil { cache.removeCachedResponse(for: req) }
            await negativeCache.record(key, failure: .terminal)
            VXProbe.log("poster", "decode FAILED host=\(probeHost(raw)) bytes=\(data.count) -> nil-because-failed")
            return nil
        }
        guard !Task.isCancelled else { return nil }
        await negativeCache.clear(key)
        guard !Task.isCancelled else { return nil }
        imageMemory.insert(image, forKey: cacheKey, cost: decodedCost(image))
        return image
    }

    // MARK: dominant (average) color for the hero / detail backdrop tint

    private struct Tint: Sendable {
        let red: CGFloat, green: CGFloat, blue: CGFloat
    }

    /// Keep Foundation's non-Sendable NSCache and its object boxes inside one checked actor owner. Only
    /// immutable scalar tints cross the boundary; networking, decoding and averaging stay outside the actor.
    /// NSCache retains its existing URL keys, count limit and pressure-driven eviction behavior.
    private actor TintCache {
        private final class TintBox {
            let value: Tint
            init(_ value: Tint) { self.value = value }
        }
        private let cache: NSCache<NSURL, TintBox> = {
            let cache = NSCache<NSURL, TintBox>()
            cache.countLimit = 300
            return cache
        }()

        func value(for url: URL) -> Tint? {
            cache.object(forKey: url as NSURL)?.value
        }

        func insert(_ value: Tint, for url: URL) {
            cache.setObject(TintBox(value), forKey: url as NSURL)
        }
    }
    private static let tintCache = TintCache()

    /// The average color of the art at `urlString`, for the dynamic hero/detail backdrop tint. CHEAP by
    /// construction: bytes come from the same dedicated poster URLCache (so a backdrop the screen is
    /// already showing re-serves from disk), the decode is ImageIO downsampled to ~32 px, and the average
    /// is read from an 8x8 render of that thumbnail (64 pixels). Returns nil on any miss (no art, fetch or
    /// decode failure, fully transparent image) so every caller keeps its current fixed-gradient fallback.
    /// Never touches the decoded poster `memory` cache (a 32 px thumbnail must not replace a card's image).
    static func averageColor(_ urlString: String?) async -> Color? {
        guard let raw = urlString, !raw.isEmpty, let url = URL(string: raw) else { return nil }
        if let hit = await tintCache.value(for: url) {
            return Color(red: hit.red, green: hit.green, blue: hit.blue)
        }
        let key = PosterImageNegativeCacheKey(url: url, variant: .averageColor, maxPixel: 32)
        if await negativeCache.shouldSuppress(key) {
            return nil
        }
        var req = URLRequest(url: url)
        req.cachePolicy = .returnCacheDataElseLoad   // art is immutable; the big poster disk cache serves repeats
        VortXEdgeAuth.sign(&req)                      // headers only, so the cache key stays stable (see load())
        guard let data = await fetchData(for: req, key: key, rawURL: raw) else {
            return nil
        }
        guard let image = decode(data, maxPixel: 32) else {
            cache.removeCachedResponse(for: req)
            await negativeCache.record(key, failure: .terminal)
            return nil
        }
        #if canImport(UIKit)
        let cg = image.cgImage
        #elseif canImport(AppKit)
        let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        #endif
        guard let cg, let tint = averageColor(of: cg) else {
            await negativeCache.record(key, failure: .terminal)
            return nil
        }
        await negativeCache.clear(key)
        await tintCache.insert(Tint(red: tint.red, green: tint.green, blue: tint.blue), for: url)
        return Color(red: tint.red, green: tint.green, blue: tint.blue)
    }

    /// Draw the (already tiny) image into an 8x8 RGBA context and average the 64 pixels, alpha-weighted so
    /// transparent regions (logo art) don't drag the tint toward black. nil when everything is transparent.
    private static func averageColor(of cg: CGImage) -> (red: CGFloat, green: CGFloat, blue: CGFloat)? {
        let side = 8
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let ctx = CGContext(data: &pixels, width: side, height: side, bitsPerComponent: 8,
                                  bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
        var r = 0.0, g = 0.0, b = 0.0, a = 0.0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = Double(pixels[i + 3])
            guard alpha > 0 else { continue }
            // Premultiplied components sum directly; dividing the totals by the alpha total un-premultiplies.
            r += Double(pixels[i]); g += Double(pixels[i + 1]); b += Double(pixels[i + 2]); a += alpha
        }
        guard a > 0 else { return nil }
        return (CGFloat(min(1, r / a)), CGFloat(min(1, g / a)), CGFloat(min(1, b / a)))
    }

    // MARK: off-main ImageIO decode + downsample

    /// Decode `data` to a downsampled image using ImageIO's thumbnail path, which decodes straight to the
    /// target size (cheaper than full-decode-then-resize) and never touches UIKit/AppKit on the main thread.
    private static func decode(_ data: Data, maxPixel: CGFloat) -> VXPosterImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else {
            let fallback = VXPosterImage(data: data)   // fall back to the platform decoder (e.g. a format ImageIO thumbnails oddly)
            VXProbe.log("poster", "decode ImageIO source-create FAILED bytes=\(data.count) -> platform-decoder fallback=\(fallback != nil ? "ok" : "nil")")
            return fallback
        }
        let downsampleOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(maxPixel),
        ] as [CFString: Any] as CFDictionary
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, downsampleOptions) else {
            let fallback = VXPosterImage(data: data)
            VXProbe.log("poster", "decode ImageIO thumbnail FAILED bytes=\(data.count) -> platform-decoder fallback=\(fallback != nil ? "ok" : "nil")")
            return fallback
        }
        #if canImport(UIKit)
        return UIImage(cgImage: cg)
        #elseif canImport(AppKit)
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        #endif
    }
}
#endif
