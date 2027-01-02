import Combine
import SwiftUI

/// The ambient billboard hero's per-screen model, the touch/Mac analogue of the tvOS
/// `FocusedItemModel`, adapted for a focus-less platform. Where tvOS tracks the *focused* card, touch
/// has no pointer to follow, so the hero is a SELF-DRIVEN ambient billboard (Netflix/Disney+ style):
///
///   - A small randomized pool of candidates (the top items of the screen) cross-fades every
///     `heroRotateInterval`, as a still backdrop with the Play + detail overlay.
///   - The hero is fully DECOUPLED from the catalog grid/rails: it does NOT auto-select, focus, or
///     ring any poster, and tapping a poster opens that title's detail through normal navigation;
///     it never "features" the tapped title in the hero.
///   - Rotation STOPS the moment the user interacts (scroll / hover / select) and resumes only after
///     a spell of inactivity (`heroResumeAfter`). Reduce Motion disables rotation entirely.
///
/// Each featured item is enriched with a logo, trailer and synopsis from the viewer's installed,
/// enabled metadata providers. Continue-Watching seeds carry no catalog meta,
/// so this enrichment is what gives a CW hero its title/rating/year/genres/synopsis. Enrichment is
/// cached by id so re-showing a title (rotation looping, or returning to the screen) is instant.
@MainActor
final class FeaturedHeroModel: ObservableObject {
    /// The item currently filling the hero (seed-grade until enrichment lands, then upgraded in place).
    @Published private(set) var hero: FeaturedHeroItem?

    /// The number of items in the rotating pool, and which one is showing, published so the hero view can
    /// render pager dots. `page` tracks the ambient rotation index; a specifically-featured item (macOS
    /// keyboard browse) is not in the pool so `page` simply holds its last rotation value (dots stay valid).
    @Published private(set) var pageCount = 0
    @Published private(set) var page = 0

    /// Ambient auto-advance cadence. 12s: each hero holds 12 seconds (raised from 10s);
    /// with the ~0.4s clip reveal the visible clip window is the interval minus the reveal delay, so 12s
    /// here lands ~11-12s of visible clip. (was 10s; #53 earlier raised it from 3.5s via 7s.)
    static let heroRotateInterval: Duration = .seconds(12)
    /// Cross-fade duration for the backdrop + overlay swap.
    static let heroCrossfade: Double = 0.45
    /// How many candidates the rotating pool holds at most.
    static let heroPoolCap = 5
    /// After the user interacts (scroll / hover / select), rotation pauses and only resumes once this
    /// much time has passed with no further interaction, so the billboard never yanks the page out
    /// from under someone who is reading or browsing.
    static let heroResumeAfter: Duration = .seconds(12)
    /// Coalescing window for changed-content re-seeds. At app open the engine emits one revision per
    /// catalog row streaming in, so `seed` arrives in a rapid burst; applying each burst member used to
    /// reshuffle the pool and re-show a hero PER EMIT (the launch "hero cycles constantly" flicker).
    /// Changed-content seeds within this window collapse into a single pool refresh.
    static let seedDebounce: Duration = .milliseconds(500)

    /// The randomized rotation pool (seed-grade items; each is enriched lazily when shown).
    private var pool: [FeaturedHeroItem] = []
    private var rotationIndex = 0
    private var rotationTask: Task<Void, Never>?

    /// The candidate ids of the last APPLIED seed, in CALLER order. The idempotence check compares
    /// against this, never against the (shuffled) `pool` order: comparing caller-order ids to the
    /// shuffled pool made an IDENTICAL re-seed look like new content almost every time (a 5-item shuffle
    /// is the identity 1 in 120 tries), so every routine engine re-emit reshuffled + re-showed the hero.
    private var seededIds: [String] = []
    /// The latest changed-content candidates waiting out `seedDebounce` (launch-burst coalescing), and
    /// the task that applies them after the quiet window.
    private var pendingSeed: [FeaturedHeroItem]?
    private var pendingSeedTask: Task<Void, Never>?

    /// Set while the user is actively interacting with the screen: the rotation loop holds the current
    /// item instead of advancing. A pending resume task clears it after `heroResumeAfter` of quiet.
    private var interactionHeld = false
    // A preview can outlive the interaction timer. Never block an explicit swipe.
    private var audiblePreview = false
    private var trailerLookup: UUID?

    /// Keep the pressed title still across a slow lookup. Explicit swipes,
    /// a cleared shelf and a change of viewer must still take effect.
    func beginTrailerLookup() -> UUID {
        let ticket = UUID()
        trailerLookup = ticket
        pendingSeedTask?.cancel()
        pendingSeedTask = nil
        pendingSeed = nil
        return ticket
    }

    func endTrailerLookup(_ ticket: UUID) {
        guard trailerLookup == ticket else { return }
        trailerLookup = nil
        if screenLive, !playbackSuspended, let request = latestSeed {
            seed(request.candidates, reduceMotion: request.reduceMotion)
        }
    }

    private var lightweightBrowsing = false

    func setLightweightBrowsing(_ lightweight: Bool) {
        guard lightweightBrowsing != lightweight else { return }
        lightweightBrowsing = lightweight
        releaseInteractionHold()
        if lightweight {
            rotationTask?.cancel()
            rotationTask = nil
            cancelObsoleteEnrichments(keeping: Set([hero?.id].compactMap { $0 }))
        } else if screenLive && !playbackSuspended {
            startRotation()
        }
    }

    func setAudiblePreview(_ playing: Bool) {
        audiblePreview = playing && screenLive && !playbackSuspended
    }

    /// The debounced "resume rotation after inactivity" task; restarted on every interaction.
    private var resumeTask: Task<Void, Never>?

    /// Whether motion (auto-rotate + cross-fade) is allowed. Driven by the view's
    /// `accessibilityReduceMotion`; when false, the hero shows a single static featured item.
    private var motionEnabled = true

    /// The clock behind the rotation cadence, the interaction resume and the seed debounce. Production uses
    /// `ContinuousClock` (what `Task.sleep(for:)` uses); a test injects a manual clock to step the timers.
    private let clock: any Clock<Duration>

    /// Set while a fullscreen player covers the screen (`FullscreenPlaybackGate`). The billboard is frozen:
    /// no rotation, interaction resume, seed debounce or enrichment runs, and seeds are only remembered.
    private var playbackSuspended = false
    /// Whether the owning screen has the billboard up: a seed arrived and no `stop()` (screen hidden) followed.
    /// A player closing re-seeds only a live screen, so a tab hidden before playback stays quiet.
    private var screenLive = false
    /// The newest seed a screen offered, in caller order. Applied once when a player closes.
    private var latestSeed: (candidates: [FeaturedHeroItem], reduceMotion: Bool)?
    private var playbackObservation: AnyCancellable?
    private var stationObservation: AnyCancellable?

    init(clock: any Clock<Duration> = ContinuousClock()) {
        self.clock = clock
        stationObservation = LiveStationPrivacy.shared.$revision.dropFirst().sink { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.stop()
                self.displayedAccess = nil
                self.pool = []
                self.seededIds = []
                self.hero = nil
                self.pageCount = 0
                self.page = 0
            }
        }
        // The gate publishes on the main actor (its mutators are MainActor-isolated).
        playbackObservation = FullscreenPlaybackGate.shared.$activePlayers
            .map { $0 > 0 }
            .removeDuplicates()
            .sink { [weak self] active in
                MainActor.assumeIsolated { self?.setPlaybackActive(active) }
            }
    }

    /// Freeze the billboard while a fullscreen player covers its screen, then re-seed it once when the player
    /// closes. macOS keeps the whole browse shell mounted (opacity 0) under the root player overlay and iOS keeps
    /// it under the cover, so the 12 s rotation, its animated cross-fade and the enrichment publications kept
    /// re-rendering a hidden screen (on Mac, laying out the entire window) behind the video for the whole
    /// session. Seeds offered meanwhile are only remembered; close applies the newest one through `seed`, which
    /// keeps the visible hero and simply re-arms rotation when the pool did not change.
    func setPlaybackActive(_ active: Bool) {
        guard active != playbackSuspended else { return }
        playbackSuspended = active
        if active {
            rotationTask?.cancel(); rotationTask = nil
            resumeTask?.cancel(); resumeTask = nil
            pendingSeedTask?.cancel(); pendingSeedTask = nil; pendingSeed = nil
            cancelAllEnrichments()
            audiblePreview = false
            interactionHeld = false
        } else if screenLive, let request = latestSeed {
            seed(request.candidates, reduceMotion: request.reduceMotion)
        }
    }

    /// Session-wide enrichment cache (logo + trailer + synopsis + better art), keyed by id, shared
    /// across all three screens' models so a title enriched on Home is instant on Discover. Bounded by
    /// `enrichmentCacheCap` (FIFO) so it cannot grow for the whole process lifetime under heavy browsing.
    private static var enrichmentCache: [String: FeaturedHeroItem] = [:]
    // The grant outlives its request so same-title merges, re-entry and cache hits all check
    // the original viewer and exact eligible providers. It captures no model or task.
    private static var cachedAccess: [String: @MainActor () -> Bool] = [:]
    private var displayedAccess: (@MainActor () -> Bool)?
    private var pendingAccess: [String: @MainActor () -> Bool] = [:]

    private static func cachedItem(_ item: FeaturedHeroItem) -> FeaturedHeroItem? {
        guard let cached = enrichmentCache[item.id] else { return nil }
        guard cached.type == item.type, cachedAccess[item.id]?() == true else {
            enrichmentCache[item.id] = nil
            cachedAccess[item.id] = nil
            enrichmentOrder.removeAll { $0 == item.id }
            return nil
        }
        return cached
    }

    /// First-insert order of the cached ids, for the FIFO eviction in `cacheEnrichment`.
    private static var enrichmentOrder: [String] = []
    /// Max enriched titles kept across the session. Pools are tiny (<= 5 per screen) and a title enriches
    /// once, so a few hundred entries comfortably cover heavy browsing while bounding the static cache.
    private static let enrichmentCacheCap = 300

    /// Store an enriched item, evicting the oldest entries once the cache passes its cap (FIFO). Re-enriching
    /// an id already present refreshes its value without duplicating its order slot.
    private static func cacheEnrichment(_ item: FeaturedHeroItem, for id: String) {
        if enrichmentCache[id] == nil { enrichmentOrder.append(id) }
        enrichmentCache[id] = enrichmentCache[id]?.mergingSeed(item) ?? item
        while enrichmentOrder.count > enrichmentCacheCap {
            let oldest = enrichmentOrder.removeFirst()
            enrichmentCache.removeValue(forKey: oldest)
            cachedAccess.removeValue(forKey: oldest)
        }
    }

    /// The owned enrichment request for each title. The task is retained so `stop()`/`deinit` can cancel
    /// every eager pool fetch; the token fences a completion that races with a retry or a successor seed.
    /// Both dictionaries are MainActor-isolated with the model.
    private var enrichmentTasks: [String: Task<Void, Never>] = [:]
    private var enrichmentTokens: [String: UInt64] = [:]
    private var nextEnrichmentToken: UInt64 = 0

    // MARK: Seeding + rotation

    /// (Re)seed the rotation pool from a screen's top items, randomize order, and start auto-rotating.
    /// Idempotent for the same pool: if the candidate ids are unchanged we keep the current hero and
    /// timer running, so a routine engine re-emit (revision bump) never resets the rotation or yanks
    /// the backdrop out from under the viewer. Changed-content seeds are DEBOUNCED (`seedDebounce`) and
    /// applied without replacing a visible hero that survives into the new pool, so the launch burst of
    /// per-row engine emits refreshes the pool quietly instead of cycling the billboard.
    func seed(_ candidates: [FeaturedHeroItem], reduceMotion: Bool) {
        latestSeed = (candidates, reduceMotion)
        screenLive = true
        // Under a fullscreen player only the newest request is kept; `setPlaybackActive(false)` applies it once.
        guard !playbackSuspended else { return }
        motionEnabled = !reduceMotion
        let capped = Array(candidates.prefix(Self.heroPoolCap))
        if displayedAccess?() == false {
            // A stable id is insufficient: rebuilding from the new bare seed also retires
            // the previously displayed title if its entry has already fallen out of the FIFO.
            displayedAccess = nil
            hero = nil
        }
        for item in capped where Self.cachedItem(item) != nil {
            Self.cacheEnrichment(item, for: item.id)
        }
        if capped.contains(where: { fresh in pool.contains { $0.id == fresh.id && $0.type != fresh.type } }) {
            cancelAllEnrichments()
        }
        // An empty pool means the screen has no content (e.g. after sign-out clears the rows). Clear
        // the hero and halt rotation so a stale featured title, with a working Play button, can't
        // linger. Home renders the hero unconditionally, so without this it would keep cycling
        // stale data; Discover/Library already gate on content but benefit from the cleanup too.
        guard !capped.isEmpty else {
            stop()
            seededIds = []
            pool = []
            rotationIndex = 0
            pageCount = 0
            page = 0
            hero = nil
            return
        }

        if trailerLookup != nil, hero != nil { return }
        if capped.map(\.id) == seededIds && hero != nil
            && capped.allSatisfy({ fresh in pool.contains { $0.id == fresh.id && $0.type == fresh.type } }) {
            // Membership is stable, not metadata: a later catalog emit can supply a missing score.
            // Upgrade in place without shuffling the pool, resetting the timer or changing the title.
            pool = pool.map { old in
                capped.first(where: { $0.id == old.id && $0.type == old.type }).map { old.mergingSeed($0) } ?? old
            }
            if let current = hero,
               let fresh = capped.first(where: { $0.id == current.id && $0.type == current.type }) {
                hero = current.mergingSeed(fresh)
            }
            // Same screen content, so don't churn the pool or yank the backdrop. BUT a prior stop() (a tab
            // switch / disappear) cancels rotationTask, and this early-return used to leave it dead, so the
            // hero froze on one item when the screen reappeared with unchanged content (the "iOS hero stuck,
            // not rotating like Mac" report). Re-arm the timer if it isn't running.
            if rotationTask == nil { startRotation() }
            // This identical-content emit supersedes any changed-content seed still waiting out the
            // debounce; a stale pending pool must not land later.
            pendingSeedTask?.cancel(); pendingSeedTask = nil; pendingSeed = nil
            // A prior stop() cancels every in-flight enrichment so a hidden screen cannot retain network
            // work. Re-arm the unfinished pool immediately when the same screen reappears; the cache and
            // per-id task lease guards keep already-complete/in-flight titles from duplicating work.
            for item in pool { enrichIfNeeded(item) }
            // macOS keyboard browse can feature an item outside the ambient pool. It is still the visible hero
            // after a hide/reappear, so give that item the same immediate retry opportunity when stop() retired
            // its request; the cache/task guard keeps this a no-op when it already completed or is in flight.
            if let visible = hero, !pool.contains(where: { $0.id == visible.id }) {
                enrichIfNeeded(visible)
            }
            return
        }

        // First content for this screen: apply immediately so the billboard fills at once.
        guard hero != nil else {
            pendingSeedTask?.cancel(); pendingSeedTask = nil; pendingSeed = nil
            applySeed(capped)
            return
        }

        // Content changed while a hero is showing: coalesce the launch burst (one engine re-emit per
        // catalog row) into a single pool refresh after a quiet window, instead of reshuffling +
        // re-showing per emit.
        pendingSeed = capped
        pendingSeedTask?.cancel()
        let clock = clock
        pendingSeedTask = Task { [weak self] in
            try? await clock.sleep(for: Self.seedDebounce)
            guard !Task.isCancelled else { return }
            self?.applyPendingSeed()
        }
    }

    /// The seed debounce elapsed with no newer emit: install the coalesced candidates.
    private func applyPendingSeed() {
        pendingSeedTask = nil
        guard let capped = pendingSeed else { return }
        pendingSeed = nil
        applySeed(capped)
    }

    /// Install a new candidate pool. The currently-visible hero KEEPS showing when it survives into the
    /// new pool (rotation continues from its slot at the normal cadence), so content streaming in at
    /// launch never yanks the backdrop; only a hero that dropped out of the pool is replaced.
    private func applySeed(_ capped: [FeaturedHeroItem]) {
        seededIds = capped.map(\.id)
        pool = capped.shuffled()
        cancelObsoleteEnrichments(keeping: Set(pool.map(\.id)))
        pageCount = pool.count
        // Fresh content: drop any interaction hold carried over from the previous pool so it can't
        // suppress the new rotation.
        resumeTask?.cancel(); resumeTask = nil
        interactionHeld = false
        if let currentID = hero?.id, let idx = pool.firstIndex(where: { $0.id == currentID }) {
            rotationIndex = idx
            page = idx
            hero = hero?.mergingSeed(pool[idx])
        } else {
            rotationIndex = 0
            page = 0
            show(pool[rotationIndex], animated: hero != nil)
        }
        startRotation()
        // Eagerly enrich the WHOLE pool now, not just the visible item. Continue-Watching seeds carry
        // only a name + poster, so a CW hero (e.g. Game of Thrones) showed bare; its enrichment used to
        // start only when it rotated in and often lost the apply-race against the ~7s rotation. Pre-fetching
        // every pool item means each is already cached (rating/year/genres/synopsis/logo) by the time it
        // appears, so the meta row is there on first show. The cache + in-flight guards de-dup the work.
        for item in pool { enrichIfNeeded(item) }
    }

    /// Kick off (or restart) the auto-advance loop. No-op when motion is disabled, the pool has a
    /// single item, or a fullscreen player covers the screen.
    private func startRotation() {
        rotationTask?.cancel()
        guard !lightweightBrowsing, motionEnabled, pool.count > 1, !playbackSuspended else { return }
        let clock = clock
        rotationTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await clock.sleep(for: Self.heroRotateInterval)
                guard !Task.isCancelled else { return }
                self?.advanceIfNotHeld()
            }
        }
    }

    /// One rotation tick: advance unless the user is currently interacting. While held we keep the
    /// timer alive (so the cadence resumes immediately once the inactivity window elapses) but leave
    /// the hero put.
    private func advanceIfNotHeld() {
        guard !interactionHeld, !audiblePreview, trailerLookup == nil else { return }
        advance()
    }

    private func advance() {
        guard motionEnabled, pool.count > 1, !playbackSuspended else { return }
        rotationIndex = (rotationIndex + 1) % pool.count
        page = rotationIndex
        show(pool[rotationIndex], animated: true)
    }

    /// The user paged the billboard by hand (swipe, trackpad, arrow or dot): step through the pool and hold
    /// the ambient rotation for the inactivity window like any other interaction. Works under Reduce Motion
    /// as well, since a page the user asked for is not ambient motion (`show` then swaps without the fade).
    func step(by delta: Int) {
        guard pool.count > 1, delta != 0 else { return }
        rotationIndex = ((rotationIndex + delta) % pool.count + pool.count) % pool.count
        page = rotationIndex
        show(pool[rotationIndex], animated: true)
        noteInteraction()
    }

    /// Jump straight to a pager dot.
    func select(page target: Int) {
        guard pool.indices.contains(target) else { return }
        step(by: target - rotationIndex)
    }

    /// Stop the timer when the screen disappears (re-armed on the next `seed`).
    func stop() {
        trailerLookup = nil
        rotationTask?.cancel()
        rotationTask = nil
        // Drop any pending resume so a re-seed/disappear can't leave the loop pinned, and any pending
        // debounced seed so an off-screen pool refresh can't fire after disappear.
        resumeTask?.cancel(); resumeTask = nil
        pendingSeedTask?.cancel(); pendingSeedTask = nil; pendingSeed = nil
        cancelAllEnrichments()
        audiblePreview = false
        interactionHeld = false
        // A hidden screen is not re-seeded when a player closes; its next appearance seeds it again.
        screenLive = false
        latestSeed = nil
    }

    /// A popped screen must not leave the ambient billboard's wake tasks looping (the tasks capture self
    /// weakly, so they no-op after dealloc, but an uncancelled rotation still wakes every 12s forever). The
    /// view calls stop() on disappear; this is the belt-and-suspenders for a model dropped without it.
    deinit {
        rotationTask?.cancel()
        resumeTask?.cancel()
        pendingSeedTask?.cancel()
        for task in enrichmentTasks.values { task.cancel() }
    }

    /// Cancel requests for candidates that are no longer in the active pool. A retained candidate keeps its
    /// in-flight work so a quiet re-seed does not create another request; a removed candidate cannot publish
    /// stale metadata into a later successor screen.
    private func cancelObsoleteEnrichments(keeping ids: Set<String>) {
        let obsolete = enrichmentTasks.keys.filter { !ids.contains($0) }
        for id in obsolete {
            enrichmentTasks[id]?.cancel()
            enrichmentTasks.removeValue(forKey: id)
            enrichmentTokens.removeValue(forKey: id)
            pendingAccess.removeValue(forKey: id)
        }
    }

    /// Cancel every owned enrichment and invalidate its tokens before a screen is hidden. Cancellation is
    /// cooperative, so token removal makes a response already returning from URLSession fail its final
    /// current-request check before it can touch the shared cache or visible hero.
    private func cancelAllEnrichments() {
        for task in enrichmentTasks.values { task.cancel() }
        enrichmentTasks.removeAll()
        enrichmentTokens.removeAll()
        pendingAccess.removeAll()
    }

    /// Feature a SPECIFIC item in the hero (macOS keyboard browse: the focused poster drives the hero, the
    /// touch analogue of the tvOS focused-card hero). Holds the ambient rotation while the user navigates so
    /// the billboard doesn't yank to a different title mid-browse; `noteInteraction()` (called when focus
    /// leaves the cards) re-arms the resume timer. Enriches the item so its meta row fills in like rotation.
    func feature(_ item: FeaturedHeroItem) {
        guard trailerLookup == nil else { return }
        interactionHeld = true
        resumeTask?.cancel(); resumeTask = nil
        show(item, animated: true)
    }

    // MARK: User interaction (pause rotation; resume after inactivity)

    /// The user touched the screen (scroll / hover / select). Pause the ambient rotation immediately
    /// and (re)start the inactivity timer; rotation resumes only once `heroResumeAfter` passes with no
    /// further interaction. No-op when motion is disabled. Decoupled from selection: this never pins,
    /// rings, or opens any poster; it only quiets the billboard while the user is busy (issue #53).
    func noteInteraction() {
        // Under a fullscreen player there is no rotation to hold; close re-arms it through `seed`.
        guard !lightweightBrowsing, motionEnabled, !playbackSuspended else { return }
        interactionHeld = true
        resumeTask?.cancel()
        let clock = clock
        resumeTask = Task { [weak self] in
            try? await clock.sleep(for: Self.heroResumeAfter)
            guard !Task.isCancelled else { return }
            self?.releaseInteractionHold()
        }
    }

    /// Inactivity elapsed: release the hold so the rotation loop resumes advancing at its cadence.
    private func releaseInteractionHold() {
        interactionHeld = false
        resumeTask?.cancel(); resumeTask = nil
    }

    // MARK: Showing + enrichment

    /// Swap the hero to `item`, upgrading to the cached enriched version when available, and kick off
    /// a background enrichment fetch when it isn't.
    private func show(_ item: FeaturedHeroItem, animated: Bool) {
        if hero?.id == item.id, hero?.type != item.type {
            enrichmentTasks.removeValue(forKey: item.id)?.cancel()
            enrichmentTokens.removeValue(forKey: item.id)
            pendingAccess.removeValue(forKey: item.id)
        }
        let cached = Self.cachedItem(item)
        let resolved = cached?.mergingSeed(item) ?? item
        displayedAccess = cached == nil ? nil : Self.cachedAccess[item.id]
        if cached != nil {
            Self.cacheEnrichment(resolved, for: item.id)
        }
        if lightweightBrowsing { cancelObsoleteEnrichments(keeping: [item.id]) }
        if animated && motionEnabled && !lightweightBrowsing {
            withAnimation(.easeOut(duration: Self.heroCrossfade)) { hero = resolved }
        } else {
            hero = resolved
        }
        enrichIfNeeded(item)
    }

    /// Fill in logo / trailer / synopsis / rating / year / runtime / genres (and better 16:9 art) for
    /// a seed-grade item by fetching its meta from enabled providers. This is what
    /// gives Continue-Watching heroes (which carry only a name + poster) a real meta row and synopsis
    /// (issue #54). Cached to the session cache; applied live only if the title is still the one on
    /// screen. Self-contained (no dependency on the tvOS `FocusedItemModel`), so tvOS is untouched.
    private func enrichIfNeeded(_ item: FeaturedHeroItem) {
        guard !lightweightBrowsing || (hero?.id == item.id && hero?.type == item.type) else { return }
        guard Self.cachedItem(item) == nil else { return }
        if let pending = enrichmentTasks[item.id] {
            guard pendingAccess[item.id]?() == false else { return }
            pending.cancel()
            if let token = enrichmentTokens[item.id] { finishEnrichment(id: item.id, token: token) }
        }
        let candidates = Self.metaURLs(for: item)
        guard !candidates.isEmpty else {
            NSLog("%@", "[Hero] no meta candidates for \(item.name) (id=\(item.id), type=\(item.type)); id scheme not covered by Cinemeta or any installed meta add-on")
            return
        }
        let owner = PlaybackMutationTarget.capture(core: .shared)
        let token = nextEnrichmentToken
        nextEnrichmentToken &+= 1
        enrichmentTokens[item.id] = token
        let revision = LiveStationPrivacy.shared.revision
        let granted: @MainActor () -> Bool = { [id = item.id, type = item.type] in
            revision == LiveStationPrivacy.shared.revision &&
            owner.stillOwnsCurrentContext(core: .shared)
                && PosterTrailerSession.metadataSources(type: type, id: id) == candidates
        }
        pendingAccess[item.id] = granted
        let current: @MainActor () -> Bool = { [weak self] in
            !Task.isCancelled && self?.isCurrentEnrichment(id: item.id, token: token) == true && granted()
        }
        let task = Task { [weak self] in
            defer { self?.finishEnrichment(id: item.id, token: token) }
            if self?.lightweightBrowsing == true {
                do { try await self?.clock.sleep(for: .milliseconds(160)) } catch { return }
            }
            guard current() else { return }
            guard let result = await Self.fetchEnrichment(candidates: candidates, item: item, current: current) else {
                guard current() else { return }
                NSLog("%@", "[Hero] enrich FAILED for \(item.name) (id=\(item.id)); all \(candidates.count) candidate fetch(es) failed/empty")
                return
            }
            guard current() else { return }
            self?.publishEnrichment(item: item, result: result, token: token)
        }
        enrichmentTasks[item.id] = task
    }

    /// Fetch the first useful meta response without retaining the model. URLSession itself is asynchronous; the
    /// JSON decode is explicitly detached because the owner is MainActor-isolated and decoding an add-on response
    /// synchronously there would steal the UI actor. The caller fences the result before publication.
    private static func fetchEnrichment(candidates: [URL], item: FeaturedHeroItem,
                                        current: @MainActor () -> Bool) async -> EnrichmentResult? {
        for url in candidates {
            guard current() else { return nil }
            var request = URLRequest(url: url)
            request.timeoutInterval = 6
            request.cachePolicy = .returnCacheDataElseLoad
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  current(), response.url == url,
                  (response as? HTTPURLResponse)?.statusCode == 200 else {
                if !current() { return nil }
                continue
            }

            // `AddonMetaResponse` remains a regular Decodable model. Only the small value DTO crosses back
            // from the detached decoder, avoiding a broad unchecked-Sendable annotation on the response tree.
            guard await LiveStationPrivacy.permitsArtwork(data, id: item.id, type: item.type, endpoint: url),
                  current(), let meta = await Self.decodeMetaOffMain(data, id: item.id, type: item.type) else {
                if !current() { return nil }
                continue
            }
            guard current() else { return nil }
            return EnrichmentResult(meta: meta, host: url.host ?? "?")
        }
        return nil
    }

    /// Publish only while this exact request still owns the id. A canceled/obsolete task may return a held
    /// response after a retry has already installed a newer token; in that case this method is a no-op and its
    /// defer removes nothing belonging to the newer task.
    private func publishEnrichment(
        item: FeaturedHeroItem,
        result: EnrichmentResult,
        token: UInt64
    ) {
        guard isCurrentEnrichment(id: item.id, token: token), !Task.isCancelled,
              let granted = pendingAccess[item.id], granted() else { return }
        // The request may have started from a sparse preview. Merge the latest seed before publishing
        // so its newly supplied rating cannot be lost to this otherwise-current async completion.
        let latest = pool.first(where: { $0.id == item.id && $0.type == item.type })
            ?? (hero?.id == item.id && hero?.type == item.type ? hero : nil)
        let enriched = item.enriched(with: result.meta).mergingSeed(latest ?? item)
        NSLog("%@", "[Hero] enriched \(item.name): rating=\(enriched.imdbRating ?? "-") year=\(enriched.releaseInfo ?? "-") runtime=\(enriched.runtime ?? "-") genres=\(enriched.genres.count) via \(result.host)")
        _ = Self.cachedItem(item)
        Self.cacheEnrichment(enriched, for: item.id)
        Self.cachedAccess[item.id] = granted
        guard hero?.id == item.id, hero?.type == item.type else { return }
        displayedAccess = granted
        // No animation here: this is an in-place content upgrade of the SAME hero, not a swap, so
        // cross-fading would flicker the already-visible backdrop.
        hero = enriched
    }

    /// Decode only the fields the hero can render, off the MainActor. `FeaturedHeroMetaTransfer` is a narrow
    /// Sendable value object made entirely of Foundation value types, so no unchecked transfer is needed.
    private static func decodeMetaOffMain(_ data: Data, id: String, type: String) async -> FeaturedHeroMetaTransfer? {
        await Task.detached(priority: .utility) {
            guard let decoded = try? JSONDecoder().decode(AddonMetaResponse.self, from: data),
                  let meta = decoded.meta, meta.id == id, meta.type == type,
                  meta.description != nil || meta.background != nil || meta.logo != nil else { return nil }
            return FeaturedHeroMetaTransfer(
                description: meta.description,
                imdbRating: meta.imdbRating,
                releaseInfo: meta.releaseInfo,
                background: meta.background,
                runtime: meta.runtime,
                genres: meta.genres,
                logo: meta.logo,
                trailerYouTubeID: meta.trailerYouTubeID,
                defaultVideoId: meta.defaultVideoId
            )
        }.value
    }

    private func isCurrentEnrichment(id: String, token: UInt64) -> Bool {
        enrichmentTokens[id] == token
    }

    /// Remove only the completion's own lease. A stale completion must not clear a newer retry's task/token.
    private func finishEnrichment(id: String, token: UInt64) {
        guard isCurrentEnrichment(id: id, token: token) else { return }
        enrichmentTasks.removeValue(forKey: id)
        enrichmentTokens.removeValue(forKey: id)
        pendingAccess.removeValue(forKey: id)
    }

    /// Read the live per-title registry, including profile exclusions and same-count replacements.
    private static func metaURLs(for item: FeaturedHeroItem) -> [URL] {
        PosterTrailerSession.metadataSources(type: item.type, id: item.id)
    }
}

// MARK: - The hero's data model

/// The exact value fields needed to upgrade a hero after decoding. This transfer is deliberately narrower
/// than `AddonMetaResponse` and is the only value returned from the detached JSON decoder.
struct FeaturedHeroMetaTransfer: Sendable {
    let description: String?
    let imdbRating: String?
    let releaseInfo: String?
    let background: String?
    let runtime: String?
    let genres: [String]?
    let logo: String?
    let trailerYouTubeID: String?
    let defaultVideoId: String?
}

private struct EnrichmentResult: Sendable {
    let meta: FeaturedHeroMetaTransfer
    let host: String
}

/// One featured title for the touch/Mac hero. Built seed-grade from the sparse catalog/library data a
/// screen already has, then upgraded in place once enrichment resolves logo + trailer + synopsis.
/// `Hashable` so it can drive a `NavigationStack(path:)` route to the detail page.
struct FeaturedHeroItem: Identifiable, Equatable, Hashable {
    let id: String
    let type: String
    let name: String
    let poster: String?
    let backdrop: String?       // 16:9 art (catalog `background`, else metahub by IMDB id, else poster)
    let logo: String?           // add-on logo, present only after enrichment
    let description: String?
    let releaseInfo: String?    // year
    let runtime: String?
    let imdbRating: String?
    let genres: [String]
    /// The first trailer's YouTube id, surfaced by enrichment. Nil until (and unless) a fetched meta
    /// carries a trailer; drives the hero's Trailer chip.
    let trailerYouTubeID: String?
    /// The title's canonical imdb id (`behaviorHints.defaultVideoId`), surfaced by enrichment. For a
    /// TMDB/Kitsu catalog title the `id` is tmdb:/kitsu: which fanart.tv/ERDB can't map, so the hero
    /// logo never resolves; the imdb id here is what lets `ResolvedTitleLogo` find a logo (mirrors the
    /// detail page's `meta.behaviorHints?.defaultVideoId ?? meta.id`). Nil on the seed-grade item (the
    /// catalog/CW/rail source types don't carry behaviorHints) until enrichment fills it in.
    let defaultVideoId: String?

    /// Standard Stremio 16:9 background art for an IMDB-identified title (mirrors the tvOS helper).
    static func metahubBackground(forId id: String) -> String? {
        guard id.hasPrefix("tt") else { return nil }
        return "https://images.metahub.space/background/big/\(id)/img"
    }

    /// Stremio's standard logo art (transparent PNG) for an IMDB-identified title, so the hero can show
    /// the show's LOGO as its title immediately, without waiting on (or depending on) the async meta
    /// enrichment. Enrichment still upgrades it to the add-on's own logo when one resolves; if metahub
    /// has no logo for the id the bounded logo loader fails and `titleOrLogo` falls back to the styled serif name.
    /// Nil for non-IMDB ids (tmdb:/tvdb:/kitsu:), which only metahub-by-IMDB can't cover.
    static func metahubLogo(forId id: String) -> String? {
        PosterArtwork.metahubLogo(forID: id)
    }

    /// The VortX `/clip` URL for this title's ambient hero trailer (libmpv plays the muted mp4; the still
    /// backdrop + Ken Burns are the fallback). Keys on the imdb id when enrichment surfaced one (the worker
    /// matches via KinoCheck), else title + year + type.
    ///
    /// NOTE: this is retained ONLY as the Trailer BUTTON's last-resort fallback (`trailerButton`, gated by
    /// `TrailerClipProbe.isReady`). The muted in-hero AMBIENT loop no longer uses it (see `ambientTrailerURL`).
    var clipURL: URL? {
        var c = URLComponents(string: "https://trailer.vortx.tv/clip")
        let yr = releaseInfo.map { String($0.prefix(4)) }
        let year = (yr?.count == 4 && yr?.allSatisfy(\.isNumber) == true) ? yr : nil
        c?.queryItems = [
            URLQueryItem(name: "id", value: (defaultVideoId?.hasPrefix("tt") == true) ? defaultVideoId : nil),
            URLQueryItem(name: "title", value: name),
            URLQueryItem(name: "year", value: year),
            URLQueryItem(name: "type", value: type),
        ].filter { ($0.value?.isEmpty == false) }
        return c?.url
    }

    /// The muted, looping in-hero AMBIENT trailer URL (owner directive: the ambient background loop now plays
    /// the SAME `/yt/{id}` full trailer as the Trailer button, just muted + looping, NOT the retired R2 `/clip`
    /// snippet). Builds the native `/yt` resolver URL from the enriched `trailerYouTubeID`
    /// (`StremioServer.trailerResolverBase` + `/yt/{id}`, the same path our YouTube URL playback uses). Carries
    /// the resolved trailer-language base code as a `?lang=` hint so the resolver's fallback chain matches the
    /// picker. FAIL-SOFT: no YouTube id -> nil, and the hero keeps its still backdrop + Ken Burns (no error).
    var ambientTrailerURL: URL? {
        guard let yt = trailerYouTubeID, !yt.isEmpty else { return nil }
        return nativeTrailerURL(youTubeID: yt, languageCode: TMDBClient.trailerLanguageBaseCode)
    }

    /// The NATIVE FULL-trailer URL for the hero Trailer BUTTON (owner FINAL architecture): the remote resolver's
    /// `/yt/{id}` route (trailer.vortx.tv -> a direct stream libmpv/AVPlayer plays natively), the SAME path our
    /// YouTube URL playback uses. NOT the `/clip` route (that is only the 10s ambient billboard loop). `youTubeID`
    /// may be a language-preferred id (D11). The remote resolver needs no embedded server, so it works on EVERY
    /// scheme including Lite. `?lang=` carries the resolved base language so the resolver's fallback chain matches
    /// the client pick.
    func nativeTrailerURL(youTubeID: String, languageCode: String) -> URL? {
        guard !youTubeID.isEmpty else { return nil }
        var c = URLComponents(string: "\(StremioServer.trailerResolverBase)/yt/\(youTubeID)")
        if !languageCode.isEmpty { c?.queryItems = [URLQueryItem(name: "lang", value: languageCode)] }
        return c?.url
    }

    /// Seed from a catalog meta (carries its own `background` + preview fields when the add-on filled
    /// them; falls back to metahub-by-IMDB / poster otherwise).
    static func from(meta: CoreMeta) -> FeaturedHeroItem {
        FeaturedHeroItem(
            id: meta.id, type: meta.type, name: meta.name, poster: meta.poster,
            backdrop: meta.background ?? metahubBackground(forId: meta.id) ?? meta.poster,
            logo: metahubLogo(forId: meta.id), description: meta.description, releaseInfo: meta.releaseInfo,
            runtime: nil, imdbRating: meta.imdbRating, genres: meta.genres ?? [],
            // CoreMeta (a catalog preview) carries no behaviorHints, so the imdb id is nil until
            // enrichment fills it in from the fetched meta.
            trailerYouTubeID: nil, defaultVideoId: nil)
    }

    /// Seed from a Continue Watching / library entry, which carries only a poster: real 16:9 art comes
    /// from metahub for IMDB ids, falling back to the poster (mirrors tvOS `CoreCWItem.focusedHero`).
    /// The title/rating/year/genres/synopsis are filled in by the model's background enrichment (#54).
    static func from(cw: CoreCWItem) -> FeaturedHeroItem {
        FeaturedHeroItem(
            id: cw.id, type: cw.type, name: cw.name, poster: cw.poster,
            backdrop: metahubBackground(forId: cw.id) ?? cw.poster,
            logo: metahubLogo(forId: cw.id), description: nil, releaseInfo: nil,
            runtime: nil, imdbRating: nil, genres: [],
            // CoreCWItem (a library entry) carries no behaviorHints, so the imdb id is nil until
            // enrichment fills it in from the fetched meta.
            trailerYouTubeID: nil, defaultVideoId: nil)
    }

    /// Build from the lightweight `RailItem` carried through the rails/grid (so the hero can seed
    /// richly from catalog preview fields). `RailItem` now carries the catalog preview fields.
    static func from(rail: RailItem) -> FeaturedHeroItem {
        FeaturedHeroItem(
            id: rail.id, type: rail.type, name: rail.name, poster: rail.poster,
            backdrop: rail.background ?? metahubBackground(forId: rail.id) ?? rail.poster,
            logo: metahubLogo(forId: rail.id), description: rail.description, releaseInfo: rail.releaseInfo,
            runtime: nil, imdbRating: rail.imdbRating, genres: rail.genres ?? [],
            // RailItem carries no behaviorHints, so the imdb id is nil until enrichment fills it in
            // from the fetched meta.
            trailerYouTubeID: nil, defaultVideoId: nil)
    }

    /// Return a copy upgraded with a fetched add-on meta response (keeps existing seed values when the
    /// response omits a field).
    func enriched(with meta: AddonMetaResponse.Meta) -> FeaturedHeroItem {
        enriched(with: FeaturedHeroMetaTransfer(
            description: meta.description,
            imdbRating: meta.imdbRating,
            releaseInfo: meta.releaseInfo,
            background: meta.background,
            runtime: meta.runtime,
            genres: meta.genres,
            logo: meta.logo,
            trailerYouTubeID: meta.trailerYouTubeID,
            defaultVideoId: meta.defaultVideoId
        ))
    }

    /// Apply the detached decoder's value transfer on the MainActor, retaining every seed field the response
    /// omitted. Keeping this transformation pure also makes a stale-completion fence easy to audit.
    func enriched(with meta: FeaturedHeroMetaTransfer) -> FeaturedHeroItem {
        FeaturedHeroItem(
            id: id, type: type, name: name, poster: poster,
            backdrop: meta.background ?? backdrop,
            logo: meta.logo ?? logo,
            description: meta.description ?? description,
            releaseInfo: meta.releaseInfo ?? releaseInfo,
            runtime: meta.runtime ?? runtime,
            imdbRating: meta.imdbRating ?? imdbRating,
            genres: (meta.genres?.isEmpty == false) ? meta.genres! : genres,
            trailerYouTubeID: meta.trailerYouTubeID ?? trailerYouTubeID,
            defaultVideoId: meta.defaultVideoId ?? defaultVideoId)
    }

    /// A cached enrichment augments a fresh preview; it never substitutes for it wholesale. A supplied
    /// finite IMDb score wins over the cached score, while a sparse preview retains known enrichment.
    func mergingSeed(_ fresh: FeaturedHeroItem) -> FeaturedHeroItem {
        guard id == fresh.id, type == fresh.type else { return fresh }
        let supplied = fresh.imdbRating?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rating = supplied.flatMap { text -> String? in
            guard let value = Double(text), value.isFinite, (0...10).contains(value) else { return nil }
            return text
        } ?? imdbRating
        return FeaturedHeroItem(
            id: id, type: type, name: fresh.name, poster: fresh.poster ?? poster,
            backdrop: backdrop ?? fresh.backdrop, logo: logo ?? fresh.logo,
            description: description ?? fresh.description, releaseInfo: fresh.releaseInfo ?? releaseInfo,
            runtime: runtime ?? fresh.runtime, imdbRating: rating,
            genres: fresh.genres.isEmpty ? genres : fresh.genres,
            trailerYouTubeID: trailerYouTubeID ?? fresh.trailerYouTubeID,
            defaultVideoId: defaultVideoId ?? fresh.defaultVideoId)
    }

    /// A copy of this seed item with its catalog id replaced by a resolved IMDb `tt` id (tmdb:->tt done
    /// BEFORE pushing detail, so Cinemeta meta, stream add-ons and the ratings service all key on the tt id
    /// the way tvOS already does). Keeps the seed art/preview fields so the hero paints immediately, upgrades
    /// the 16:9 backdrop + logo to metahub-by-IMDB when the tmdb-derived ones were nil (fixes the blank
    /// hub-item hero art), and records the tt as `defaultVideoId` so logo/clip resolution keys on it.
    func withResolvedIMDbID(_ tt: String) -> FeaturedHeroItem {
        FeaturedHeroItem(
            id: tt, type: type, name: name, poster: poster,
            backdrop: backdrop ?? FeaturedHeroItem.metahubBackground(forId: tt) ?? poster,
            logo: logo ?? FeaturedHeroItem.metahubLogo(forId: tt),
            description: description, releaseInfo: releaseInfo, runtime: runtime,
            imdbRating: imdbRating, genres: genres,
            trailerYouTubeID: trailerYouTubeID, defaultVideoId: tt)
    }
}

// MARK: - The Stremio add-on meta response

/// The add-on protocol's meta response, the fields the hero uses. Self-contained copy (the tvOS one
/// in SharedUI.swift is tvOS-only + private), extended with `logo` + `trailerStreams` so the touch
/// hero can surface the editorial logo and the Trailer chip. Same JSON shape for Cinemeta and every
/// catalog add-on.
struct AddonMetaResponse: Decodable {
    struct Meta: Decodable {
        let id: String
        let type: String
        let description: String?
        let imdbRating: String?
        let releaseInfo: String?
        let background: String?
        let runtime: String?
        let genres: [String]?
        let logo: String?
        let trailerStreams: [CoreStream.Trailer]?
        /// Meta-level `behaviorHints`; carries `defaultVideoId` (the imdb id for a tmdb:/kitsu: title),
        /// which the hero needs so `ResolvedTitleLogo` can map a logo for a non-IMDb catalog title.
        let behaviorHints: BehaviorHints?

        /// First trailer's YouTube id, if the meta carries one (`trailerStreams[].ytId`).
        var trailerYouTubeID: String? {
            (trailerStreams ?? []).compactMap(\.ytId).first { !$0.isEmpty }
        }

        /// The title's canonical imdb id (`behaviorHints.defaultVideoId`), when the fetched meta carries it.
        var defaultVideoId: String? {
            guard let id = behaviorHints?.defaultVideoId, !id.isEmpty else { return nil }
            return id
        }
    }

    /// Meta-level `behaviorHints`, only `defaultVideoId` (the imdb id for a tmdb:/kitsu: title) is read.
    struct BehaviorHints: Decodable {
        let defaultVideoId: String?
    }

    let meta: Meta?
}
