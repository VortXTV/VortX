import Combine
import Foundation
import os
import TVServices
import UIKit

/// Publishes the Apple TV **Top Shelf** snapshot: the live Continue Watching state, the titles VortX
/// recommends after it, and the wide artwork a spotlight needs.
///
/// This is the app-side half of the hand-off; `SourcesShared/TopShelfSnapshot.swift` is the wire
/// contract, and the `VortXTopShelf` extension is the reader. This file is tvOS-app only and is NOT
/// compiled into the extension, which is what keeps the extension free of the engine models.
///
/// WHY IT LIVES HERE, at the Home model layer: the shelf mirrors the SAME profile-aware Continue
/// Watching selection Home renders through `HomeContinueWatchingSelection`. Native profiles
/// use their own core buckets and eligible profiles retain the saved Trakt source choice.
/// It reads the shared singletons directly, so a call site is a bare `publishCurrent()`. Nothing in
/// the watched / sync file set is touched.
///
/// Every rule about what may be written is a function of `TopShelfPlan`. This file gathers the inputs of
/// those rules and applies their answers in a fixed order: the gate, the ownership check, the Continue
/// Watching part, then one composition. It also owns the two background passes, the private poster warm
/// and the wide-art pass.
enum TopShelfSnapshotWriter {

    private typealias WarmCandidate = TopShelfSnapshot.PrivatePublicationPolicy.ArtworkInput

    private struct ArtworkRowKey: Hashable, Sendable {
        let id: String
        let type: String
    }

    /// One in-flight private-art warm pass. An owner or artwork-set change cancels the previous pass and
    /// advances `publicationGeneration`; a progress-only publication preserves it. The generation check
    /// is the commit fence for out-of-order profile/auth refreshes. The pending queue is published before
    /// this task starts.
    @MainActor private static var warmTask: Task<Void, Never>?
    @MainActor private static var publicationGeneration: UInt64 = 0
    @MainActor private static var authBoundaryInstalled = false
    @MainActor private static var lastPrivateSessionID: TraktSessionID?
    @MainActor private static var lastPrivateContext: HomeContinueWatchingSelection.Context?
    @MainActor private static var lastPrivateArtworkInputs: [WarmCandidate]?
    @MainActor private static var lastPrivatePublished: [TopShelfSnapshot.Item]?
    @MainActor private static var lastPublishedSelectionSource: TraktPlaybackShadow.ContinueWatchingSource?
    @MainActor private static var contentNotification = TopShelfSnapshot.ContentNotification()
    // Record each write status and the resolved group class once per process.
    @MainActor private static var reportedWriteResults: Set<TopShelfSnapshot.WriteResult> = []
    @MainActor private static var reportedGroupSource = false

    /// The one wide-art pass in flight, if any. Its fence, `wideGeneration`, advances whenever the pass is
    /// cancelled or replaced, so a stale pass can neither store nor commit.
    /// `lastWideSlots` is the slot list the last pass was started for, `lastWideOutcomes` how that pass left
    /// each slot, in the same order, and `lastWidePassEnded` when it ended, which paces a retry.
    @MainActor private static var wideTask: Task<Void, Never>?
    @MainActor private static var wideGeneration: UInt64 = 0
    @MainActor private static var lastWideSlots: [TopShelfPlan.WideSlot]?
    @MainActor private static var lastWideOutcomes: [TopShelfPlan.WideOutcome] = []
    @MainActor private static var lastWidePassEnded: Date?
    /// The one fetch started when a title begins playing.
    @MainActor private static var widePrefetchTask: Task<Void, Never>?
    /// The prefetch's own fence. It advances when another prefetch replaces it and when the pass and the prefetch
    /// are cancelled together, never when a pass starts, so the prefetch of the playing title outlives the passes
    /// that publications start around it.
    @MainActor private static var widePrefetchGeneration: UInt64 = 0
    /// The address the last prefetch asked for. Every prune at the end of a pass keeps its stored file, so the title
    /// still has it when it reaches the first slot. Replaced by the next prefetch, forgotten when the folder is.
    @MainActor private static var widePrefetchAddress: String?
    /// The addresses a task of this process is fetching now, each into its one temporary file. Another task finds
    /// such an address busy until the first one has committed or removed that file.
    @MainActor private static var wideFetchesInFlight: Set<String> = []
    /// Image addresses that were refused, with when, so they are not asked again for a while. In memory only.
    @MainActor private static var failedWideAddresses: [String: Date] = [:]
    /// The profile whose titles the wide folder may hold, as `uuidString` ("" with no active profile), or nil
    /// when it holds no composition's files. Another profile's composition wipes the folder first.
    @MainActor private static var wideFolderOwner: String?
    /// Whose titles the parts last composed hold, read when they were composed: a later look at the account could
    /// name the next one.
    @MainActor private static var wideHolder: TopShelfPlan.WideHolder?
    /// Where the pictures of a shared group wait while the selection is not current. Its first use in a process
    /// removes what an earlier run left there.
    @MainActor private static var wideShelter = TopShelfWideShelter(
        home: (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory).appendingPathComponent("top-shelf-kept", isDirectory: true))
    /// Why the pass is waiting, from the moment it was refused or stopped until it starts again.
    @MainActor private static var waitingWidePass: TopShelfPlan.WidePassWait? {
        didSet { if waitingWidePass == nil { wideWaitObserver = nil } }
    }
    @MainActor private static var wideWaitObserver: AnyCancellable?
    /// A preview moved or stopped. Watched only while a pass waits.
    @MainActor private static let previewsChanged = PassthroughSubject<Void, Never>()
    /// The pages that show a moving preview now.
    @MainActor private static var movingPreviews: Set<UUID> = []
    /// The app left the foreground, where a player or preview can stay mounted without showing anything.
    @MainActor private static var inBackground = false
    /// How long players and previews stay quiet before a waiting pass is asked for again, so the change from one
    /// episode or preview to the next starts nothing in between.
    private static let wideWaitSettleDelay: TimeInterval = 2
    /// The width every wide image is encoded at on this Apple TV: its display's own width, read on the main actor,
    /// within the fetcher's bounds. An Apple TV showing 1080p never decodes, encodes or stores a 4K image.
    @MainActor private static var wideStoredPixelWidth: Int {
        let bounds = UIScreen.main.nativeBounds
        return TopShelfWideArtFetcher.storedPixelWidth(forDisplayWidth: Int(max(bounds.width, bounds.height)))
    }
    /// The parts of the last publication that had titles, so a wide commit or a return to the foreground can
    /// write them again with the wide files on disk now, without selecting anything.
    @MainActor private static var lastComposition: ShelfParts?
    @MainActor private static var lastSpotlightDay: Int?
    @MainActor private static var selectedIntent: HomeContinueWatchingSelection.Intent?
    @MainActor private static var lastEmptyIntent: HomeContinueWatchingSelection.Intent?
    @MainActor private static var lastPublicationID: TopShelfSnapshot.PublicationID?
    @MainActor private static var publishedSpotlight = false
    @MainActor private static var verifiedLocalSettings: ShelfSettings?
    static let statusDidChange = Notification.Name("TopShelfSnapshotWriter.statusDidChange")
    @MainActor private static var needsProfileRefresh = false
    @MainActor private static var syncRefresh: UUID? {
        didSet {
            if syncRefresh != nil { NotificationCenter.default.post(name: statusDidChange, object: nil) }
        }
    }
    @MainActor private static var lastAttemptResult: TopShelfSnapshot.WriteResult? {
        didSet {
            if lastAttemptResult != nil { NotificationCenter.default.post(name: statusDidChange, object: nil) }
        }
    }

    /// The For You titles Home last offered, and the profile it offered them for.
    @MainActor private static var forYouOffer: TopShelfPlan.Freshness = .pending
    @MainActor private static var forYouOfferProfileID: UUID?
    /// The retained raw candidates, read from their file once per launch and replaced whenever a newer copy is
    /// saved, so a publication reads no file.
    @MainActor private static var retainedRecommendations: TopShelfPlan.RetainedRecommendations?
    @MainActor private static var retainedRecommendationsLoaded = false
    /// The publication waiting for the For You rows to stop changing, if any.
    @MainActor private static var pendingForYouPublish: Task<Void, Never>?

    /// The settings one publication was decided under: the whole gate input and the layout asked for.
    private struct ShelfSettings: Equatable {
        let gate: TopShelfPlan.GateInput
        let style: TopShelfSnapshot.Layout
    }
    /// What the last publication was decided under, which the settings observer compares with.
    @MainActor private static var lastSettings: ShelfSettings?
    @MainActor private static var settingsObserverInstalled = false
    /// A comparison of the settings is scheduled for the next turn of the main queue.
    @MainActor private static var settingsCheckPending = false
    /// The remote spotlight switch as the last composition read it, which the remote configuration observer
    /// compares with.
    @MainActor private static var lastRemoteSpotlightOn: Bool?
    @MainActor private static var remoteConfigObserverInstalled = false

    /// How long the For You rows must stay unchanged before an offer of them is published. Home fills its interest
    /// rows one at a time, up to six, and each publication can save the retained titles, write the snapshot and
    /// restart the wide-art pass, so only the last of a burst is published.
    private static let forYouSettleDelay: TimeInterval = 1.5
    /// The longest a wide-art pass runs, in seconds. A pass that runs out leaves its remaining slots undecided.
    private static let widePassBudget: TimeInterval = 60
    /// How long the playback prefetch waits after a title starts before it asks for the image, so the decode does
    /// not compete with the player while it fills its first buffers. The prefetch still finishes long before the
    /// publication made on leaving the player needs the file.
    private static let widePrefetchDelay: TimeInterval = 20
    /// How often a pass asks again for an address another task is fetching.
    private static let wideBusyPoll: TimeInterval = 0.25
    /// How long a refused image address is not asked again, and how many such addresses are remembered.
    private static let failedWideLifetime: TimeInterval = 30 * 60
    private static let maxFailedWideAddresses = 64
    /// The most minutes a context label names. A longer remaining time comes from a duration nobody can vouch
    /// for, and the label then says only that the title is in progress.
    private static let maxRemainingMinutesShown = 10_000

    /// Redirects are admitted only while every hop remains an exact first-party Trakt image URL. The
    /// initial URL is validated before the request starts; this delegate closes the privacy gap where a
    /// trusted CDN URL could redirect the app's private image fetch to an unrelated host.
    private final class ArtworkSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let redirects = TraktArtworkPolicy.RedirectBudget()

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard let url = request.url,
                  TraktArtworkPolicy.isFirstPartyArtwork(url.absoluteString),
                  redirects.admit(taskID: task.taskIdentifier) else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            redirects.finish(taskID: task.taskIdentifier)
        }
    }

    /// Private, cookie-free image session. Trakt's CDN image bytes are written into the managed App Group
    /// cache below; the extension later reads a local file URL and never re-fetches the raw CDN URL.
    private static let artworkSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 1
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 25
        configuration.waitsForConnectivity = false
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: ArtworkSessionDelegate(), delegateQueue: nil)
    }()

    /// User setting: mirror Continue Watching onto the tvOS Home screen's Top Shelf.
    ///
    /// Opt-OUT (default on) because the shelf is the feature. It is worth a switch at all because the
    /// Top Shelf is visible to anyone who wakes the TV, without opening VortX and without passing the
    /// profile picker, so what you are part-way through is on show in the room. Someone who does not
    /// want that needs a way to say so.
    static let showKey = "vortx.topShelf.showContinueWatching"
    static let showDefault = true

    /// Whether Continue Watching may be shown, as the viewer set it. The gate decides what is published.
    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: showKey) as? Bool ?? showDefault
    }

    /// User setting: recommended titles after Continue Watching. Absent means the default of
    /// `TopShelfPlan.effectiveShowRecommended`, which follows a Hide already stored for Continue Watching.
    static let showRecommendedKey = "vortx.topShelf.showRecommended"
    /// User setting: the layout asked for, a `TopShelfSnapshot.Layout` raw value. Absent means the spotlight.
    static let styleKey = "vortx.topShelf.style"
    /// The per-install salt of the PIN opt-in marker. Device-local, never synced and never written to the group.
    static let pinOptInSaltKey = "vortx.topShelf.pinOptInSalt"
    /// The device-local opt-in of one profile with a PIN, stored as `TopShelfPlan.pinOptInMarker` of that
    /// profile's id (`uuidString`), its current PIN and the salt.
    static let pinnedProfileVisibleKeyPrefix = "vortx.topShelf.pinnedProfileVisible."
    static func pinnedProfileVisibleKey(_ profileID: UUID) -> String {
        pinnedProfileVisibleKeyPrefix + profileID.uuidString
    }
    /// The recommended titles this app last put in the snapshot, as `type/id` entries, at most
    /// `TopShelfSnapshot.maxSpotlightPool`. Device-local. A trailer link is honoured only for a title on it, because
    /// any app on the device can call the scheme.
    static let trailerLedgerKey = "vortx.topShelf.trailerLedger"

    /// Whether `type` and `id` name a title this app itself last published as recommended.
    static func isPublishedRecommendation(type: String, id: String) -> Bool {
        let ledger = UserDefaults.standard.stringArray(forKey: trailerLedgerKey) ?? []
        return ledger.prefix(TopShelfSnapshot.maxSpotlightPool).contains(trailerLedgerEntry(type: type, id: id))
    }

    /// One entry of the published list. A type is "movie" or "series" and holds no slash, so an entry names one title.
    private static func trailerLedgerEntry(type: String, id: String) -> String {
        type + "/" + id
    }

    /// The layout the viewer asked for. Anything but the rows value, an absent value included, is the spotlight.
    private static var requestedLayout: TopShelfSnapshot.Layout {
        UserDefaults.standard.string(forKey: styleKey) == TopShelfSnapshot.Layout.rows.rawValue ? .rows : .spotlight
    }

    /// The remote switch for the spotlight, on unless the remote configuration says otherwise. Off means rows
    /// for everyone without an app update.
    private static var remoteSpotlightOn: Bool {
        RemoteConfig.snapshot.isFeatureOn("topShelfSpotlight", default: true)
    }

    /// Everything the gate looks at, read from the stored settings and the active profile. It reads and
    /// changes nothing else.
    @MainActor
    static func gateInput(profiles: ProfileStore) -> TopShelfPlan.GateInput {
        let defaults = UserDefaults.standard
        let active = profiles.active
        let salt = defaults.string(forKey: pinOptInSaltKey)
        let optedIn = active.map { (profile: UserProfile) -> Bool in
            TopShelfPlan.pinOptInIsOn(storedMarker: defaults.string(forKey: pinnedProfileVisibleKey(profile.id)),
                                      profileID: profile.id.uuidString, pin: profile.pin, salt: salt)
        } ?? false
        let showRecommended = TopShelfPlan.effectiveShowRecommended(
            stored: defaults.object(forKey: showRecommendedKey) as? Bool,
            showContinueWatchingStored: defaults.object(forKey: showKey) as? Bool)
        return TopShelfPlan.GateInput(showContinueWatching: isEnabled, showRecommended: showRecommended,
                                      profileHasPIN: active?.hasPin == true, pinOptInOn: optedIn,
                                      isKids: active?.isKids == true, group: TopShelfSnapshot.appGroupSource)
    }

    /// The gate for the active profile as the settings stand now.
    @MainActor
    private static func currentGate() -> TopShelfPlan.Gate {
        TopShelfPlan.gate(gateInput(profiles: ProfileStore.shared))
    }

    /// A Hide derived from a stored Hide of Continue Watching is stored once as the viewer's own choice, so it
    /// syncs as one and does not flip when Continue Watching is shown again. A derived Show is never stored.
    @MainActor
    private static func storeDerivedHide() {
        let defaults = UserDefaults.standard
        guard TopShelfPlan.persistsDerivedHide(stored: defaults.object(forKey: showRecommendedKey) as? Bool,
                                               showContinueWatchingStored: defaults.object(forKey: showKey) as? Bool)
        else { return }
        defaults.set(false, forKey: showRecommendedKey)
    }

    /// Whether the profile `profileID` has chosen to appear on the Home screen under the PIN it has now. Off for no
    /// profile, for one that is not in the roster and for one without a PIN, and off again once its PIN changes.
    @MainActor
    static func isPinnedProfileVisible(_ profileID: UUID?) -> Bool {
        guard let profileID,
              let profile = ProfileStore.shared.profiles.first(where: { (candidate: UserProfile) -> Bool in
                  candidate.id == profileID
              }) else { return false }
        let defaults = UserDefaults.standard
        return TopShelfPlan.pinOptInIsOn(storedMarker: defaults.string(forKey: pinnedProfileVisibleKey(profileID)),
                                         profileID: profileID.uuidString, pin: profile.pin,
                                         salt: defaults.string(forKey: pinOptInSaltKey))
    }

    /// Stores the choice of the profile `profileID` as the marker of the PIN it has now, or removes it. Show is
    /// stored only for a profile that has a PIN, so the choice ends by itself when the PIN changes or goes. The
    /// caller publishes.
    @MainActor
    static func setPinnedProfileVisible(_ visible: Bool, profileID: UUID?) {
        guard let profileID else { return }
        let defaults = UserDefaults.standard
        let key = pinnedProfileVisibleKey(profileID)
        let profile = ProfileStore.shared.profiles.first { (candidate: UserProfile) -> Bool in candidate.id == profileID }
        guard visible, let pin = profile?.pin, !pin.isEmpty else {
            defaults.removeObject(forKey: key)
            return
        }
        defaults.set(TopShelfPlan.pinOptInMarker(profileID: profileID.uuidString, pin: pin, salt: pinOptInSalt()),
                     forKey: key)
    }

    /// The per-install salt of the opt-in marker, made the first time a choice is stored. It never leaves the device.
    @MainActor
    private static func pinOptInSalt() -> String {
        let defaults = UserDefaults.standard
        if let salt = defaults.string(forKey: pinOptInSaltKey), !salt.isEmpty { return salt }
        let salt = UUID().uuidString
        defaults.set(salt, forKey: pinOptInSaltKey)
        return salt
    }

    /// Removes the stored choice of every profile in the roster whose choice no longer counts: its PIN was removed
    /// or changed since. The settings observer runs this after every burst of settings writes, the roster's own
    /// included, so a PIN removed and set again with the same digits finds no choice to bring back.
    @MainActor
    private static func forgetStalePinOptIns() {
        let defaults = UserDefaults.standard
        let currentSalt = defaults.string(forKey: pinOptInSaltKey)
        for profile in ProfileStore.shared.profiles {
            let key = pinnedProfileVisibleKey(profile.id)
            guard let stored = defaults.object(forKey: key),
                  TopShelfPlan.pinOptInIsStale(storedMarker: stored as? String ?? "", profileID: profile.id.uuidString,
                                               pin: profile.pin, salt: currentSalt) else { continue }
            defaults.removeObject(forKey: key)
        }
    }

    /// The settings the next publication would be decided under, as they are stored now.
    @MainActor
    private static func currentSettings() -> ShelfSettings {
        ShelfSettings(gate: gateInput(profiles: ProfileStore.shared), style: requestedLayout)
    }

    /// Publishes again when the stored settings would decide the shelf differently, while the app runs: a setting
    /// changed on another Apple TV and synced here, a PIN added or removed, a profile made Kids. It compares the whole
    /// gate input, layout and any catalog access with what the last publication used. It publishes only on a change, so
    /// a write that changes neither, such as the one store of a derived Hide, wakes nothing and cannot loop. The
    /// comparison runs once per burst of writes, in the next turn of the main queue, never nested in a publication.
    @MainActor
    private static func installSettingsObserver() {
        guard !settingsObserverInstalled else { return }
        settingsObserverInstalled = true
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { () -> Void in
                // Every settings write in the app lands here, and a publication writes settings itself. One
                // comparison is scheduled for the next turn of the main queue, after the writes of this turn and
                // after any publication running now has recorded what it used.
                guard !settingsCheckPending else { return }
                settingsCheckPending = true
                let check: @Sendable () -> Void = { () -> Void in
                    MainActor.assumeIsolated { () -> Void in
                        settingsCheckPending = false
                        forgetStalePinOptIns()
                        guard let used = lastSettings,
                              used != currentSettings() || lastComposition?.catalogAccess?.isCurrent == false else { return }
                        publishCurrent()
                    }
                }
                DispatchQueue.main.async(execute: check)
            }
        }
    }

    /// Publishes again when a newly installed remote configuration turns the spotlight switch away from the value
    /// the last composition read, so the change shows without waiting for the titles to change. A configuration
    /// that leaves the switch as it was, such as the one installed at every launch, publishes nothing.
    @MainActor
    private static func installRemoteConfigObserver() {
        guard !remoteConfigObserverInstalled else { return }
        remoteConfigObserverInstalled = true
        NotificationCenter.default.addObserver(forName: RemoteConfig.didInstall, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { () -> Void in
                // Stays in this main-queue delivery turn: a configuration is installed once, not in bursts.
                guard let used = lastRemoteSpotlightOn, used != remoteSpotlightOn else { return }
                publishCurrent()
            }
        }
    }

    /// Home hands over the For You titles it shows for `profileID`: `.pending` while they are expected and not
    /// there yet, otherwise the titles, which may be none. This stores the offer and publishes nothing; the
    /// caller publishes. An offer counts only while `profileID` is the active profile, and every use of it goes
    /// through `TopShelfPlan.select` again.
    @MainActor
    static func offerRecommendations(profileID: UUID?, forYou: TopShelfPlan.Freshness) {
        switch forYou {
        case .pending: forYouOffer = .pending
        case let .answered(titles): forYouOffer = .answered(titles.map(boundedCandidate))
        }
        forYouOfferProfileID = profileID
    }

    /// Publishes once the For You rows have stayed unchanged for `forYouSettleDelay`. Each call replaces the
    /// publication still waiting, so a burst of interest rows is published once, from the last offer. Nothing is
    /// lost by waiting: every other publication reads the latest offer, which is stored at once.
    @MainActor
    static func publishAfterForYouSettles() {
        pendingForYouPublish?.cancel()
        pendingForYouPublish = Task { @MainActor () -> Void in
            try? await Task.sleep(for: .seconds(forYouSettleDelay))
            guard !Task.isCancelled else { return }
            pendingForYouPublish = nil
            publishCurrent()
        }
    }

    /// A user-requested refresh can wake the extension again even if the titles
    /// are unchanged. Normal Home updates still suppress duplicate notifications.
    @MainActor
    static func refreshFromSettings(publish: Bool = true) -> String {
        if publish {
            contentNotification = TopShelfSnapshot.ContentNotification()
            lastAttemptResult = nil
            publishCurrent()
        }
        if let result = lastAttemptResult, result != .written && result != .unchanged && result != .noContainer {
            return "Couldn’t update the shelf. Earlier titles may remain on Apple TV Home. Try Refresh again."
        }
        let input = gateInput(profiles: .shared)
        if let issue = TopShelfPlan.settingsIssue(input, source: TopShelfSnapshot.appGroupResolutionSource,
                                                  decision: TopShelfSnapshot.appGroupResolutionDecision) {
            return issue
        }
        if syncRefresh != nil || CoreBridge.shared.hasUnappliedTopShelfProfile {
            return "Waiting for this profile to finish syncing."
        }
        if lastAttemptResult == .noContainer {
            return TopShelfPlan.settingsPublication(.noContainer, last: nil)
        }
        let currentEmpty = lastEmptyIntent?.isCurrent() == true
        guard lastAttemptResult != nil, currentSettings() == lastSettings,
              currentEmpty || lastComposition.map(ownsComposition) == true else {
            return "No current update for this profile. Choose Refresh to try again."
        }
        let result = TopShelfSnapshot.readResult()
        guard result.status == .ready || result.status == .empty else {
            return TopShelfPlan.settingsPublication(result.status, last: nil)
        }
        guard result.publicationID == lastPublicationID, !currentEmpty || result.status == .empty else {
            return "This shelf has changed. Choose Refresh to update it for this profile."
        }
        let status = result.status
        let last = TopShelfSnapshot.lastProviderReceipt()
        if publish {
            DiagnosticsLog.log("topshelf", "manual refresh snapshot=\(status.rawValue) lastProvider=\(last?.output.rawValue ?? "unknown")")
        }
        return TopShelfPlan.settingsPublication(status, last: last, written: lastPublicationID, read: result.publicationID)
    }

    /// Rebuild and publish the shelf from the CURRENT engine + profile state.
    ///
    /// Main-actor because it reads `@Published` state off `CoreBridge` / `ProfileStore`. Cheap and
    /// idempotent: each part is capped at 8 items, and unchanged Home refreshes keep the retained bytes.
    /// The first publication and a return to Home after a missed read may request a reload of those bytes.
    @MainActor
    static func publishCurrent() {
        installAuthBoundaryObserver()
        installSettingsObserver()
        installRemoteConfigObserver()
        forgetStalePinOptIns()
        storeDerivedHide()
        let profiles = ProfileStore.shared
        let input = gateInput(profiles: profiles)
        // Recorded before anything is decided, so any later change to these settings publishes again.
        lastSettings = ShelfSettings(gate: input, style: requestedLayout)
        // The gate comes first, before anything is selected, looked up or requested. A closed gate publishes an
        // EMPTY shelf rather than skipping the write: the snapshot outlives the process, so merely not
        // refreshing would leave the last row sitting on the Home screen, the exact thing that must not show.
        let gate = TopShelfPlan.gate(input)
        guard !gate.isClosed else {
            publishEmpty(.gateClosed)
            return
        }
        let snapshot = publicationSnapshot(core: .shared, profiles: profiles)
        let selection = snapshot.selection
        let context = snapshot.context
        // Checked even when Continue Watching is hidden: the owner profile has the same id on every account, so
        // a profile id alone cannot vouch for the recommended part either.
        guard snapshot.intent.isCurrent() else {
            publishEmpty(.staleIntent)
            return
        }
        guard !CoreBridge.shared.hasUnappliedTopShelfProfile else { publishEmpty(.staleIntent); return }
        syncRefresh = nil
        needsProfileRefresh = false
        lastEmptyIntent = nil
        selectedIntent = snapshot.intent
        verifiedLocalSettings = nil
        // Continue Watching hidden: no rows and no poster pass. Recommended titles follow their own gate.
        guard gate.continueWatching else {
            cancelWarm(clearArtwork: true)
            composeAndPublish(continueWatching: [], source: nil, rows: [])
            return
        }
        // A generic signing-service group can be shared by other apps. Publish only the current
        // profile's VortX history there. Keep this write guard even when the selector uses local-only.
        guard selection.source == .local || TopShelfSnapshot.appGroupSource != .signer else {
            cancelWarm(clearArtwork: true)
            composeAndPublish(continueWatching: [], source: nil, rows: [])
            return
        }
        guard let rows = publicationRows(for: snapshot, acknowledged: CoreBridge.shared.acknowledgedShelfItems(for:)) else {
            publishEmpty(.historyUnavailable)
            return
        }
        let permitted = rows.excludingUnboundLive(LiveStationPrivacy.membership, always: true)
        let selectedRows = shelfCandidates(from: permitted, source: selection.source)
        let pending = snapshotItems(from: selectedRows, source: selection.source, displayProgress: selection.displayProgress)
        // Warm artwork for exactly the rows that qualified for publication.
        let sourceItems = selectedRows.map { WarmCandidate(id: $0.id, type: $0.type, poster: $0.poster) }

        // A private Trakt row is published immediately with nil artwork. The only later replacement is
        // a local file URL produced by the bounded first-party warm pass; joined third-party artwork is
        // intentionally not sent to the system and never triggers a new request.
        // The managed directory contains only private Trakt art. Clear it on every new selection so a
        // toggle-off, overlay switch, or fallback to engine history cannot leave an unreferenced prior
        // account's images behind in the shared container.
        if selection.source == .trakt,
           let sessionID = selection.sessionID,
           TopShelfSnapshot.containerURL != nil,
           lastPublishedSelectionSource == .trakt,
           lastPrivateContext == context,
           let previouslyPublished = lastPrivatePublished,
           // The cache folder can be emptied under a live process; a missing poster means warm again.
           TopShelfSnapshot.PrivatePublicationPolicy.retainsManagedArtwork(previouslyPublished: previouslyPublished),
           !TopShelfSnapshot.PrivatePublicationPolicy.requiresWarmRestart(
               previousSessionRaw: lastPrivateSessionID?.rawValue,
               currentSessionRaw: sessionID.rawValue,
               previousArtworkInputs: lastPrivateArtworkInputs,
               currentArtworkInputs: sourceItems
           ) {
            // Home re-seeds frequently. Progress/title changes are a new publication, not a new image
            // owner: preserve managed file posters and the in-flight warm pass, then publish the fresh
            // progress immediately. This avoids a CDN request and cache prune on every playback tick.
            let updated = TopShelfSnapshot.PrivatePublicationPolicy.mergingCurrentProgress(
                pending: pending,
                previouslyPublished: previouslyPublished
            )
            lastPrivatePublished = updated
            composeAndPublish(continueWatching: updated, source: selection.source, rows: selectedRows)
            return
        }
        cancelWarm(clearArtwork: true)
        lastPublishedSelectionSource = selection.source
        composeAndPublish(continueWatching: pending, source: selection.source, rows: selectedRows)
        guard selection.source == .trakt,
              let sessionID = selection.sessionID,
              TopShelfSnapshot.containerURL != nil else { return }

        lastPrivateSessionID = sessionID
        lastPrivateContext = context
        lastPrivateArtworkInputs = sourceItems
        lastPrivatePublished = pending
        let generation = publicationGeneration
        warmTask = Task.detached(priority: .utility) {
            await warmTraktArtwork(
                sourceItems: sourceItems,
                sessionID: sessionID,
                context: context,
                generation: generation
            )
        }
    }

    /// Clears the shelf and everything kept for it, when an account signs out. The empty publication stops the
    /// wide-art pass and the playback prefetch, removes the wide folder and the private poster folder, and empties
    /// the list of published recommended titles. Then the For You titles Home last offered, the retained
    /// recommendation candidates, every PIN profile's choice to appear on the Home screen and the salt of those
    /// choices are forgotten, so nothing kept for the account serves the next one, even under a profile with the
    /// same id. It does not publish again, and a publication still waiting for the For You rows is dropped: the next
    /// trigger composes the shelf afresh.
    @MainActor
    static func clear() {
        pendingForYouPublish?.cancel()
        pendingForYouPublish = nil
        publishEmpty(.explicitClear)
        forYouOffer = .pending
        forYouOfferProfileID = nil
        retainedRecommendations = nil
        retainedRecommendationsLoaded = true
        if !TopShelfRecommendationStore.clear() {
            DiagnosticsLog.log("topshelf", "retained recommendations not removed")
        }
        let defaults = UserDefaults.standard
        // Only stored keys are removed, so a clear with nothing kept writes nothing to the settings.
        for key in defaults.dictionaryRepresentation().keys
        where key.hasPrefix(pinnedProfileVisibleKeyPrefix) || key == pinOptInSaltKey {
            defaults.removeObject(forKey: key)
        }
    }

    /// On the way back to Apple TV Home, let the next successful write retry an unconfirmed update.
    @MainActor
    static func prepareForHome() {
        inBackground = true
        contentNotification.prepareForHome(publicationID: lastPublicationID, last: TopShelfSnapshot.lastProviderReceipt())
    }

    /// A merge can change the account generation before the app can register its callback.
    /// Re-enter the full privacy and ownership checks while the app still has execution time.
    /// A newer publication or an explicit clear has already invalidated the pending request.
    @MainActor
    static func refreshPendingPublication() {
        defer { resumeWidePass() }
        guard needsProfileRefresh || syncRefresh != nil, !CoreBridge.shared.hasUnappliedTopShelfProfile else { return }
        publishCurrent()
    }

    /// The app became active again. The parts last composed are written once more, so files a suspended pass
    /// stored are picked up, and undecided slots are tried again without waiting for the cooldown. Nothing is
    /// selected here, so this can neither widen nor clear the shelf: it runs only while the same profile is
    /// active under the same gate the parts were composed for.
    @MainActor
    static func sceneDidBecomeActive() {
        inBackground = false
        guard let parts = lastComposition, ownsComposition(parts) else { return }
        if lastSpotlightDay != currentSpotlightDay {
            queueFreshPublication()
            return
        }
        composeAndPublish(parts, ignoreCooldown: true)
    }

    /// A title has started playing. Its id-derived wide image is fetched now, so it is already stored when the
    /// publication made on leaving the player puts the title in the first slot. This changes no snapshot.
    ///
    /// Only for a Continue Watching part the gate allows, from local history, in a group no other app can
    /// read, with the spotlight asked for and the remote switch on.
    @MainActor
    static func prefetchWideArtwork(type: String, id: String) {
        let profiles = ProfileStore.shared
        let group = TopShelfSnapshot.appGroupSource
        guard group == .canonical || group == .dedicated,
              currentGate().continueWatching,
              requestedLayout == .spotlight,
              remoteSpotlightOn,
              TopShelfSnapshot.hasValidAction(type: type, id: id),
              let address = metahubBackground(for: id),
              publicationSnapshot(core: .shared, profiles: profiles).selection.source == .local else { return }
        widePrefetchTask?.cancel()
        widePrefetchGeneration &+= 1
        widePrefetchAddress = address
        let generation = widePrefetchGeneration
        let profileID = profiles.activeID
        let pixelWidth = wideStoredPixelWidth
        let delay = UInt64(widePrefetchDelay * 1_000_000_000)
        widePrefetchTask = Task.detached(priority: .utility) {
            // A prefetch cancelled while it waits asks nothing: its claim fails the fence.
            try? await Task.sleep(nanoseconds: delay)
            _ = await wideStep(address, slots: nil, profileID: profileID, generation: generation, seconds: widePassBudget,
                               pixelWidth: pixelWidth)
        }
    }

    // MARK: Mapping

    /// Exact bounded shelf content plus its original owner/source epoch. Home already captured
    /// this selection for rendering; observing this value avoids sorting history again or relying
    /// on the first title / legacy history receipt to notice native progress and interior changes.
    /// This is a change key, not publication authority: callbacks still use publishCurrent().
    struct PublicationKey: Equatable {
        let intent: HomeContinueWatchingSelection.Intent
        let items: [TopShelfSnapshot.Item]
    }

    @MainActor
    static func publicationSnapshot(
        core: CoreBridge,
        profiles: ProfileStore,
        renderedHome: HomeContinueWatchingSelection.Snapshot? = nil
    ) -> HomeContinueWatchingSelection.Snapshot {
        let localOnly = TopShelfSnapshot.appGroupSource == .signer
        if let renderedHome, !localOnly || renderedHome.context.preferences.source == .local {
            return renderedHome
        }
        return HomeContinueWatchingSelection.current(core: core, profiles: profiles, localOnly: localOnly)
    }

    /// Use the ordinary Home window and ordering with the accepted native rows. Do not
    /// substitute visible rows while the history worker still belongs to an earlier account.
    @MainActor static func publicationRows(
        for snapshot: HomeContinueWatchingSelection.Snapshot,
        acknowledged: (PlaybackMutationTarget) -> [CoreCWItem]?
    ) -> [CoreCWItem]? {
        // A service waiting for its producer also uses an empty local placeholder.
        guard !snapshot.awaitsProducer else { return nil }
        guard snapshot.context.usesNativeProfileState, snapshot.selection.source == .local else {
            return snapshot.selection.items
        }
        guard let target = snapshot.context.nativeTarget, snapshot.intent.isCurrent(),
              let items = acknowledged(target) else { return nil }
        let current = HomeContinueWatchingSelection.current(core: .shared, profiles: .shared,
            localItemsOverride: items, localOnly: true)
        guard !current.awaitsProducer, current.intent == snapshot.intent, current.intent.isCurrent() else { return nil }
        return current.selection.items
    }

    static func publicationKey(for snapshot: HomeContinueWatchingSelection.Snapshot) -> PublicationKey {
        .init(intent: snapshot.intent, items: items(from: snapshot.selection.items,
            source: snapshot.selection.source, displayProgress: snapshot.selection.displayProgress))
    }

    /// Flatten the engine's local Continue Watching into the wire items. Kept as a compatibility overload
    /// for existing call sites and tests; private Trakt rows use the source-aware overload below.
    static func items(from cw: [CoreCWItem]) -> [TopShelfSnapshot.Item] {
        items(from: cw, source: .local)
    }

    /// Flatten one profile-aware Continue Watching selection into the wire items. A local engine row keeps
    /// its raw HTTPS poster. A Trakt selection starts with nil poster fields so a third-party joined URL
    /// can never escape into the system Top Shelf.
    static func items(
        from cw: [CoreCWItem],
        source: TraktPlaybackShadow.ContinueWatchingSource,
        displayProgress: [String: Double] = [:]
    ) -> [TopShelfSnapshot.Item] {
        snapshotItems(from: shelfCandidates(from: cw, source: source), source: source, displayProgress: displayProgress)
    }

    private static func shelfCandidates(
        from cw: [CoreCWItem],
        source: TraktPlaybackShadow.ContinueWatchingSource
    ) -> [CoreCWItem] {
        Array(cw.lazy
            // The system shelf cannot hold a provider-bound Live selection. Reject
            // explicit Live evidence before allocating an artwork slot or a link.
            .filter { !$0.indicatesLive }
            // The rail's own prune rule. `CoreBridge` already applies `isFinished` before publishing
            // the rail, but the shelf re-applies it rather than trusting that, because a shelf is
            // rendered from a FILE that can outlive the process that wrote it: a title finished on
            // another device and synced down must not linger on the TV's Home screen.
            .filter {
                EpisodePlaybackIdentity.usesSeriesLifecycle(type: $0.type) || !$0.isFinished
            }
            // Removed / temp entries are not "in the library" (see CoreCWItem), so they have no
            // business on the Home screen even while the engine still carries them in the bucket.
            .filter { $0.removed != true && $0.temp != true }
            .filter { source != .simkl || SIMKLContinueWatchingFold.unavailableReason(id: $0.id, type: $0.type, videoID: $0.state.videoId) == nil }
            // Apply the extension's link rule before the cap so a bad row cannot displace a good one.
            .filter { TopShelfSnapshot.hasValidAction(type: $0.type, id: $0.id) }
            .prefix(TopShelfSnapshot.maxItems))
    }

    private static func snapshotItems(
        from rows: [CoreCWItem],
        source: TraktPlaybackShadow.ContinueWatchingSource,
        displayProgress: [String: Double]
    ) -> [TopShelfSnapshot.Item] {
        rows.map {
            TopShelfSnapshot.Item(
                id: $0.id,
                type: $0.type,
                title: $0.name,
                poster: shelfPoster($0.poster, source: source),
                progress: shelfProgress(displayProgress[$0.id] ?? $0.progress)
            )
        }
    }

    /// Watch progress, guaranteed finite and inside 0…1.
    ///
    /// `CoreCWItem.progress` already clamps, so in practice this is a pass-through. It exists because
    /// a non-finite value here would be silently CORROSIVE rather than merely wrong: JSONEncoder throws
    /// on a NaN or an infinity by default, so a single bad item would fail the whole encode, the write
    /// would return false, and the shelf would quietly freeze on its last good content forever with
    /// nothing in the log to say why. The engine feeds `progress` from add-on-supplied durations, which
    /// is not a source worth betting a silent permanent failure on for the cost of one comparison.
    /// `TVTopShelfSectionedItem.playbackProgress` documents the same 0…1 requirement on the far side.
    private static func shelfProgress(_ raw: Double) -> Double {
        guard raw.isFinite else { return 0 }
        return min(max(raw, 0), 1)
    }

    /// The poster URL to hand the system for a LOCAL engine row.
    ///
    /// This is the RAW add-on / metahub poster, deliberately NOT routed through our own
    /// `poster.vortx.tv` baked-art service, for two independent reasons:
    ///
    ///  1. The system fetches Top Shelf art itself, out of process, on its own schedule, with no
    ///     chance for us to attach headers. Our art edge is behind the `X-VX-*` signing gate, so a
    ///     header-signed URL is not an option here (that is what `PosterImageLoader` does, and it
    ///     works only because the fetch is ours).
    ///  2. The header-less variant (`VortXEdgeAuth.signedURL`) bakes a per-second `vts` that the
    ///     workers accept only within a 300s skew window. A snapshot routinely sits on disk for hours
    ///     or days between writes, and the shelf is rendered when the app is NOT running, so nothing
    ///     can re-sign it. Every signed URL we could write would be expired long before the system
    ///     asked for it, and the shelf would be permanently art-less the moment the edge leaves
    ///     OBSERVE mode. A raw poster is un-gated, needs no headers, and does not expire.
    ///
    /// Returns nil for anything but an https address with a host, the reader's own rule, so the writer never
    /// hands over a poster the reader would strip. An item with no art still renders (title + progress), so a
    /// missing poster costs a tile's picture, never the row.
    private static func shelfPoster(
        _ raw: String?,
        source: TraktPlaybackShadow.ContinueWatchingSource
    ) -> String? {
        // A Trakt row's poster is account-private input. Even if it joined a local catalog row, handing
        // that URL to the system would let Top Shelf fetch a third party outside the app's ownership and
        // would violate Trakt's cache-before-hotlink requirement. The warmer below admits only a validated
        // first-party `*.trakt.tv/images/` URL and replaces it with a managed local file URL.
        guard source == .local else { return nil }
        guard let raw, let url = URL(string: raw), url.scheme?.lowercased() == "https",
              url.host?.isEmpty == false
        else { return nil }
        return raw
    }

    // MARK: Composition

    /// Visibility can change while a wide pass is fetching, including on the same profile.
    private struct CatalogAccess: Sendable {
        let publication: CoreBridge.ShelfCatalogPublication?
        let hidden: Set<String>
        let layoutRevision: UUID

        @MainActor init() {
            layoutRevision = HomeCatalogueStore.shared.revision
            publication = CoreBridge.shared.shelfCatalogPublication
            hidden = CatalogPrefsStore.hidden()
        }

        @MainActor var isCurrent: Bool {
            publication != nil && publication == CoreBridge.shared.shelfCatalogPublication
                && layoutRevision == HomeCatalogueStore.shared.revision
                && hidden == CatalogPrefsStore.hidden() && !HomeRailPreferences.shared.isHidden(.addonCatalogs)
        }
    }

    /// One composition before the wide files on disk are looked up: both parts with their text, the spotlight
    /// slots with the addresses each may be asked from, the section titles, whether the Continue Watching part
    /// may be a spotlight's, and the profile and gate it was composed for.
    private struct ShelfParts: Sendable {
        let continueWatching: [TopShelfSnapshot.Item]
        let recommended: [TopShelfSnapshot.Item]
        let slots: [TopShelfPlan.WideSlot]
        let labels: TopShelfSnapshot.Labels
        let continueWatchingIsLocal: Bool
        let profileID: UUID?
        let gate: TopShelfPlan.Gate
        let catalogAccess: CatalogAccess?

        // A late artwork pass must not republish titles hidden since composition.
        @MainActor var recommendationsCurrent: Bool {
            guard gate.recommendations == .all, !recommended.isEmpty else { return true }
            guard let mask = RecommendationFeedback.shared.mask else { return false }
            return recommended.allSatisfy { mask.allows(type: $0.type, id: $0.id) }
        }
    }

    /// One spotlight slot, as a key into the wide files found on disk.
    private struct SlotKey: Hashable {
        let id: String
        let type: String
        let kind: TopShelfSnapshot.SpotlightKind
    }

    /// A local edit can reuse an acknowledged selection, including a valid empty one after the
    /// last card was hidden. Never recapture history or start an artwork request just for feedback.
    @MainActor
    static func recommendationsDidChange() {
        guard currentGate().recommendations == .all, currentSettings() == lastSettings,
              !CoreBridge.shared.hasUnappliedTopShelfProfile else { return }
        if let parts = lastComposition, parts.gate == currentGate(), parts.profileID == ProfileStore.shared.activeID,
           parts.catalogAccess?.isCurrent != false, let intent = selectedIntent, intent.isCurrent() {
            composeAndPublish(continueWatching: parts.continueWatching, source: intent.source,
                              rows: [], feedbackOnly: true)
        } else if let empty = lastEmptyIntent, empty.isCurrent() {
            selectedIntent = empty
            lastEmptyIntent = nil
            composeAndPublish(continueWatching: [], source: nil, rows: [], feedbackOnly: true)
        }
    }

    /// The one composition of a publication: the recommended part, the text of both parts and the spotlight
    /// slots, then (in the second half below) the wide files on disk, the layout, the write and the wide-art
    /// pass. Every publication with titles goes through here, so no part is ever written by itself.
    ///
    /// `continueWatching` is the part already built under the gate and the ownership check, `source` where it
    /// came from (nil when it is empty because it is hidden or refused), and `rows` the engine rows it was built
    /// from, which only a local part is decorated from.
    @MainActor
    private static func composeAndPublish(continueWatching: [TopShelfSnapshot.Item],
                                          source: TraktPlaybackShadow.ContinueWatchingSource?,
                                          rows: [CoreCWItem], feedbackOnly: Bool = false) {
        let profiles = ProfileStore.shared
        let gate = TopShelfPlan.gate(gateInput(profiles: profiles))
        guard !gate.isClosed else {
            publishEmpty(.gateClosed)
            return
        }
        // The wide folder holds one profile's titles at a time: another profile's files go before anything new.
        let owner = profiles.activeID?.uuidString ?? ""
        if let previous = wideFolderOwner, previous != owner { cancelWide(clear: true) }
        let shown = gate.continueWatching ? continueWatching : []
        // A part with no rows is no service's rows. A service part is not decorated and gets no wide art.
        let isLocal = source == nil || source == .local || shown.isEmpty
        let watching = isLocal && !feedbackOnly ? decorate(shown, rows: rows) : shown
        let catalogAccess = gate.recommendations == .none ? nil : CatalogAccess()
        let picked = recommendedCandidates(gate: gate, continueWatching: watching)
        let titles: [TopShelfSnapshot.Item]
        switch gate.recommendations {
        case .none: titles = []
        case .common: titles = commonItems(picked.items)
        case .all: titles = personalItems(picked.items, source: picked.source)
        }
        guard !watching.isEmpty || !titles.isEmpty else {
            publishEmpty(.nothingToShow)
            return
        }
        let slots = isLocal ? wideSlots(continueWatching: watching, recommended: titles, scope: gate.recommendations,
                                        source: picked.source, candidates: picked.items) : []
        // The first composition of a process does not know whose files the folder holds: an earlier run may have left
        // another profile's there. On a group other apps can read they go now, before anything is published.
        // Pictures kept while the selection was not current return first, to the same holder only.
        let holder = currentWideHolder(profiles)
        if wideFolderOwner == nil {
            returnShelteredWide(to: holder, slots: slots)
            pruneSignerWideFolder(keeping: wideFilesNamed(by: slots))
        }
        let parts = ShelfParts(continueWatching: watching, recommended: titles, slots: slots, labels: shelfLabels(),
                               continueWatchingIsLocal: isLocal, profileID: profiles.activeID, gate: gate,
                               catalogAccess: picked.source == .catalogs ? catalogAccess : nil)
        lastComposition = parts
        lastSpotlightDay = currentSpotlightDay
        wideFolderOwner = owner
        wideHolder = holder
        composeAndPublish(parts, ignoreCooldown: false, feedbackOnly: feedbackOnly)
    }

    /// The second half of a composition: each slot gets the wide file on disk now, the layout is decided from
    /// those files, the content is written, and the wide-art pass is started when the plan asks for it. A wide
    /// commit and a return to the foreground run this half alone, on the parts last composed.
    @MainActor
    private static func composeAndPublish(_ parts: ShelfParts, ignoreCooldown: Bool, feedbackOnly: Bool = false) {
        let requested = requestedLayout
        let remoteOn = remoteSpotlightOn
        lastRemoteSpotlightOn = remoteOn
        let directory = TopShelfSnapshot.containerURL.map { (container: URL) -> URL in
            TopShelfSnapshot.wideArtworkDirectoryURL(inContainer: container)
        }
        let stored = parts.slots.map { (slot: TopShelfPlan.WideSlot) -> String? in
            directory.flatMap { (folder: URL) -> String? in storedWide(for: slot, in: folder) }
        }
        var files: [SlotKey: String] = [:]
        for (slot, file) in zip(parts.slots, stored) {
            if let file { files[SlotKey(id: slot.id, type: slot.type, kind: slot.kind)] = file }
        }
        let watching = parts.continueWatching.map { (item: TopShelfSnapshot.Item) -> TopShelfSnapshot.Item in
            item.replacingWide(files[SlotKey(id: item.id, type: item.type, kind: .continueWatching)])
        }
        let titles = parts.recommended.map { (item: TopShelfSnapshot.Item) -> TopShelfSnapshot.Item in
            item.replacingWide(files[SlotKey(id: item.id, type: item.type, kind: .recommended)])
        }
        let sameSlots = lastWideSlots == parts.slots
        let undecided = parts.slots.indices.contains { (index: Int) -> Bool in
            index >= lastWideOutcomes.count || lastWideOutcomes[index] == .undecided
        }
        let anySlotUndecided = !parts.slots.isEmpty && (!sameSlots || wideTask != nil || undecided)
        let composed = TopShelfPlan.compose(continueWatching: watching, recommended: titles, labels: parts.labels,
                                            requested: requested, remoteSpotlightOn: remoteOn,
                                            continueWatchingIsLocal: parts.continueWatchingIsLocal,
                                            anySlotUndecided: anySlotUndecided)
        guard !CoreBridge.shared.hasUnappliedTopShelfProfile, parts.catalogAccess?.isCurrent != false else {
            queueFreshPublication()
            return
        }
        let written = publish(composed.content, reason: composed.reason.rawValue)
        if let written, !written.items.isEmpty || !written.recommended.isEmpty,
           selectedIntent?.source == .local, parts.continueWatchingIsLocal {
            verifiedLocalSettings = lastSettings
        } else {
            verifiedLocalSettings = nil
        }

        // The wide-art pass, never for a service source, the rows the viewer chose, the remote switch off or a
        // closed gate. A pass for slots that are no longer wanted is stopped; the files it stored stay, except on a
        // group other apps can read, where no pass will prune them now: there the folder keeps only the wide files
        // the file just written names, so a title that left the shelf takes its backdrop with it.
        guard requested == .spotlight, remoteOn, parts.continueWatchingIsLocal, !currentGate().isClosed,
              directory != nil, !parts.slots.isEmpty else {
            if wideTask != nil { cancelWide(clear: false) }
            if let written {
                pruneSignerWideFolder(keeping: TopShelfSnapshot.wideArtworkNamed(by: written))
            }
            return
        }
        guard !feedbackOnly else {
            if !sameSlots, wideTask != nil { cancelWide(clear: false) }
            return
        }
        let storedFilesPresent = !sameSlots || parts.slots.indices.allSatisfy { (index: Int) -> Bool in
            index >= lastWideOutcomes.count || lastWideOutcomes[index] != .stored || stored[index] != nil
        }
        let waited = lastWidePassEnded.map { (ended: Date) -> TimeInterval in Date().timeIntervalSince(ended) }
        guard TopShelfPlan.requiresWidePassRestart(previous: lastWideSlots, current: parts.slots,
                                                   outcomes: lastWideOutcomes, storedFilesPresent: storedFilesPresent,
                                                   passRunning: wideTask != nil, secondsSinceLastPassEnded: waited,
                                                   ignoreCooldown: ignoreCooldown || waitingWidePass != nil) else {
            if wideTask == nil { waitingWidePass = nil }
            return
        }
        guard !holdsWidePass() else {
            // The wait can last hours, so nothing waits with it: a pass still winding down for another list stops, and
            // on a group other apps can read a title that left the shelf takes its backdrop with it now.
            if !sameSlots { cancelWidePass() }
            pruneSignerWideFolder(keeping: wideFilesNamed(by: parts.slots))
            return
        }
        startWidePass(slots: parts.slots, profileID: parts.profileID)
    }

    /// Whether the parts last composed may be written again now: the same profile is active and the gate is the
    /// one they were composed under, so writing them again shows nothing the gate no longer allows.
    @MainActor
    private static func ownsComposition(_ parts: ShelfParts) -> Bool {
        ProfileStore.shared.activeID == parts.profileID && currentGate() == parts.gate && !parts.gate.isClosed
            && selectedIntent?.isCurrent() == true && !CoreBridge.shared.hasUnappliedTopShelfProfile
            && parts.catalogAccess?.isCurrent != false && parts.recommendationsCurrent
    }

    /// Only a current local composition with a real wide still can accept a trailer. Neither a shared
    /// signing-service group nor a private service row may receive a copy, even if its id is also on Home.
    @MainActor
    static func previewItem(for title: PosterTrailer) -> TopShelfSnapshot.Item? {
        guard publishedSpotlight, isPrivateGroup, requestedLayout == .spotlight, remoteSpotlightOn,
              let parts = lastComposition, parts.continueWatchingIsLocal, ownsComposition(parts),
              let container = TopShelfSnapshot.containerURL,
              let item = (parts.continueWatching + parts.recommended).first(where: {
                  $0.id == title.id && $0.type == title.type
              }), let slot = parts.slots.first(where: { $0.id == item.id && $0.type == item.type }),
              let wide = storedWide(for: slot, in: TopShelfSnapshot.wideArtworkDirectoryURL(inContainer: container))
        else { return nil }
        return item.replacingWide(wide)
    }

    /// The recommended titles of one publication, exactly as `TopShelfPlan.select` returned them. This is the
    /// only place that asks `TopShelfPlan.resolve` for the raw lists, and those lists go nowhere but `select`,
    /// under the current scope, rail settings, watch history and Continue Watching part.
    @MainActor
    private static func recommendedCandidates(gate: TopShelfPlan.Gate, continueWatching: [TopShelfSnapshot.Item])
        -> (source: TopShelfPlan.RecommendationSource?, items: [TopShelfPlan.RecommendationCandidate]) {
        let profiles = ProfileStore.shared
        guard gate.recommendations != .none, let active = profiles.activeID else { return (nil, []) }
        let profileID = active.uuidString
        // An offer made for another profile, or for none, is pending here: it is neither shown nor saved.
        let offer = TopShelfPlan.currentOffer(forYouOffer, madeFor: forYouOfferProfileID?.uuidString,
                                              activeProfileID: profileID)
        let candidates = TopShelfPlan.resolve(forYou: offer, catalogs: builtInCatalogs(), retained: retainedCopy(),
                                         profileID: profileID, now: Date())
        if let save = candidates.save {
            retainedRecommendations = save
            TopShelfRecommendationStore.save(save)
        }
        // Keep the retained sources intact for Restore. Common shelves never consult a private viewer.
        let mask = gate.recommendations == .all ? RecommendationFeedback.shared.mask : nil
        guard gate.recommendations != .all || mask != nil else { return (nil, []) }
        let lists = (forYou: candidates.forYou.filter { mask?.allows(type: $0.type, id: $0.id) != false },
                     catalogs: candidates.catalogs.filter { mask?.allows(type: $0.type, id: $0.id) != false })
        let rails = HomeRailPreferences.shared
        let forYouStore = ForYouStore.shared
        // Home's own rule for showing the For You rail, read at publish time.
        let forYouAllowed = !rails.isHidden(.forYou) && forYouStore.ready && forYouStore.profileID == active
            && profiles.active?.isKids != true
        return TopShelfPlan.select(forYou: lists.forYou, catalogs: lists.catalogs, scope: gate.recommendations,
                                   forYouAllowed: forYouAllowed, catalogsAllowed: !rails.isHidden(.addonCatalogs),
                                   excluding: continueWatching, watchedIDs: WatchedIndex.shared.ids,
                                   currentYear: currentYear(), spotlightDay: currentSpotlightDay)
    }

    @MainActor
    private static var currentSpotlightDay: Int? {
        guard requestedLayout == .spotlight && remoteSpotlightOn else { return nil }
        return Calendar.autoupdatingCurrent.ordinality(of: .day, in: .era, for: Date())
    }

    /// The retained copy, read from its file the first time it is needed in this launch.
    @MainActor
    private static func retainedCopy() -> TopShelfPlan.RetainedRecommendations? {
        if !retainedRecommendationsLoaded {
            retainedRecommendationsLoaded = true
            retainedRecommendations = TopShelfRecommendationStore.load()
        }
        return retainedRecommendations
    }

    /// The built-in catalog as one raw list: its first visible film row and first visible series row,
    /// interleaved. A retained list has no proof that its source is still enabled or visible.
    @MainActor
    private static func builtInCatalogs() -> TopShelfPlan.Freshness {
        let core = CoreBridge.shared
        // A catalog hidden since the board was built is left out at once.
        let hidden = CatalogPrefsStore.hidden()
        let layout = HomeCatalogueStore.shared.layout
        // The shelf has only general board content. Do not substitute it for a filtered row.
        let rows = core.builtInCatalogRows().filter {
            !hidden.contains($0.id) && layout.admitsCatalogue($0.id)
                && layout.genres[HomeCatalogueLayout.catalogue($0.id)] == nil
        }
        if currentSpotlightDay != nil {
            let discovery = ["|movie|year", "|series|year", "|movie|top", "|series|top"]
                .compactMap { suffix in rows.first { $0.id.hasSuffix(suffix) } }
                .map { Array($0.items.lazy.filter { !$0.indicatesLive }.prefix(50)).map(catalogCandidate) }
            let mixed = TopShelfPlan.roundRobin(discovery)
            if !mixed.isEmpty { return .answered(mixed) }
        }
        let films = rows.first { (row: CoreBoardRow) -> Bool in row.type == "movie" }?.items ?? []
        let series = rows.first { (row: CoreBoardRow) -> Bool in row.type == "series" }?.items ?? []
        return .answered(TopShelfPlan.interleave(films: films.filter { !$0.indicatesLive }.map(catalogCandidate),
                                                series: series.filter { !$0.indicatesLive }.map(catalogCandidate)))
    }

    /// One built-in catalog record as a raw candidate, its text within the bounds the reader applies.
    private static func catalogCandidate(_ meta: CoreMeta) -> TopShelfPlan.RecommendationCandidate {
        TopShelfPlan.RecommendationCandidate(id: meta.id, type: meta.type, title: meta.name, poster: meta.poster,
                                             background: meta.background,
                                             summary: bounded(meta.description, toScalars: TopShelfSnapshot.maxSummaryScalars),
                                             genre: bounded(genreLine(meta.genres), toScalars: TopShelfSnapshot.maxGenreScalars),
                                             releaseInfo: meta.releaseInfo)
    }

    /// A candidate with its summary and genre within the reader's bounds. Nothing else is changed.
    private static func boundedCandidate(_ candidate: TopShelfPlan.RecommendationCandidate)
        -> TopShelfPlan.RecommendationCandidate {
        TopShelfPlan.RecommendationCandidate(id: candidate.id, type: candidate.type, title: candidate.title,
                                             poster: candidate.poster, background: candidate.background,
                                             summary: bounded(candidate.summary, toScalars: TopShelfSnapshot.maxSummaryScalars),
                                             genre: bounded(candidate.genre, toScalars: TopShelfSnapshot.maxGenreScalars),
                                             releaseInfo: candidate.releaseInfo)
    }

    /// The year of `now` in UTC, the calendar the app's other release-year rule uses.
    private static func currentYear(_ now: Date = Date()) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? calendar.timeZone
        return calendar.component(.year, from: now)
    }

    // MARK: Decoration

    /// The context label, summary and genre of each local Continue Watching row. The label says how far the
    /// viewer is and the genre is the row's own. The summary is the title's cached focus hero, read without a
    /// request, and only in a group no other app can read. Each is within the reader's bounds.
    @MainActor
    private static func decorate(_ items: [TopShelfSnapshot.Item], rows: [CoreCWItem]) -> [TopShelfSnapshot.Item] {
        let heroAllowed = isPrivateGroup
        return items.map { (item: TopShelfSnapshot.Item) -> TopShelfSnapshot.Item in
            guard let row = rows.first(where: { (row: CoreCWItem) -> Bool in row.id == item.id && row.type == item.type })
            else { return item }
            let hero = heroAllowed ? cachedHero(id: item.id, type: item.type) : nil
            return item
                .replacingContext(bounded(continueLabel(for: row), toScalars: TopShelfSnapshot.maxContextScalars))
                .replacingSummary(bounded(hero?.overview, toScalars: TopShelfSnapshot.maxSummaryScalars))
                .replacingGenre(bounded(genreLine(row.genres) ?? hero?.genreLine, toScalars: TopShelfSnapshot.maxGenreScalars))
        }
    }

    /// Why an in-progress title is on the shelf: the next unstarted episode of a series, the minutes left, or
    /// only that it is in progress when the remaining time is not known.
    private static func continueLabel(for row: CoreCWItem) -> String {
        if row.isUpNext { return String(localized: "Up Next") }
        let remaining = (row.state.duration - row.state.timeOffset) / 60_000
        guard row.state.duration > 0, remaining.isFinite, remaining > 0,
              remaining <= Double(maxRemainingMinutesShown) else { return String(localized: "Continue Watching") }
        let minutes = Int(remaining.rounded(.up))
        return String(localized: "Continue Watching · \(minutes) min left")
    }

    /// The common list as rows. Everything written comes from the candidate, which in this scope is the
    /// built-in catalog's own public record with the id-derived poster, so two viewers of the same catalog get
    /// the same bytes. Nothing the viewer's own focus left behind is read here.
    private static func commonItems(_ titles: [TopShelfPlan.RecommendationCandidate]) -> [TopShelfSnapshot.Item] {
        let context = bounded(String(localized: "Recommended"), toScalars: TopShelfSnapshot.maxContextScalars)
        return titles.map { (title: TopShelfPlan.RecommendationCandidate) -> TopShelfSnapshot.Item in
            TopShelfSnapshot.Item(id: title.id, type: title.type, title: title.title, poster: title.poster, progress: 0,
                                  context: context,
                                  summary: bounded(title.summary, toScalars: TopShelfSnapshot.maxSummaryScalars),
                                  genre: bounded(title.genre, toScalars: TopShelfSnapshot.maxGenreScalars))
        }
    }

    /// Recommended titles for a group no other app can read. A For You title arrives with an id, a title and a
    /// poster only, so the cached focus hero is its only summary and genre; a built-in catalog title carries its
    /// own.
    @MainActor
    private static func personalItems(_ titles: [TopShelfPlan.RecommendationCandidate],
                                      source: TopShelfPlan.RecommendationSource?) -> [TopShelfSnapshot.Item] {
        let label = source == .forYou ? String(localized: "Recommended for You") : String(localized: "Recommended")
        let context = bounded(label, toScalars: TopShelfSnapshot.maxContextScalars)
        return titles.map { (title: TopShelfPlan.RecommendationCandidate) -> TopShelfSnapshot.Item in
            let hero = source == .forYou ? cachedHero(id: title.id, type: title.type) : nil
            return TopShelfSnapshot.Item(id: title.id, type: title.type, title: title.title, poster: title.poster,
                                         progress: 0, context: context,
                                         summary: bounded(title.summary ?? hero?.overview, toScalars: TopShelfSnapshot.maxSummaryScalars),
                                         genre: bounded(title.genre ?? hero?.genreLine, toScalars: TopShelfSnapshot.maxGenreScalars))
        }
    }

    /// The two section titles, already localized, within the reader's bound.
    private static func shelfLabels() -> TopShelfSnapshot.Labels {
        TopShelfSnapshot.Labels(
            continueWatching: TopShelfSnapshot.clipped(String(localized: "Continue Watching"),
                                                       toScalars: TopShelfSnapshot.maxLabelScalars),
            recommended: TopShelfSnapshot.clipped(String(localized: "Recommended"),
                                                  toScalars: TopShelfSnapshot.maxLabelScalars))
    }

    /// Up to three genres in one line, the form the focus hero shows.
    private static func genreLine(_ genres: [String]?) -> String? {
        guard let genres, !genres.isEmpty else { return nil }
        return genres.prefix(3).joined(separator: " · ")
    }

    /// `text` without surrounding white space and cut to `limit` Unicode scalars, or nil when nothing is left.
    private static func bounded(_ text: String?, toScalars limit: Int) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return TopShelfSnapshot.clipped(trimmed, toScalars: limit)
    }

    /// The title's cached focus hero, read without a request, when it describes the same type.
    @MainActor
    private static func cachedHero(id: String, type: String) -> FocusedHero? {
        guard let hero = FocusedItemModel.cachedHero(for: id), hero.type == type else { return nil }
        return hero
    }

    /// Whether the group is one no other app can read. What the viewer's own focus left behind is used only there.
    private static var isPrivateGroup: Bool {
        TopShelfSnapshot.appGroupSource == .canonical || TopShelfSnapshot.appGroupSource == .dedicated
    }

    // MARK: Wide art

    /// The spotlight slots of one composition, in the order the extension shows them, each with the addresses
    /// its wide image may be asked from.
    @MainActor
    private static func wideSlots(continueWatching: [TopShelfSnapshot.Item], recommended: [TopShelfSnapshot.Item],
                                  scope: TopShelfPlan.RecommendationScope, source: TopShelfPlan.RecommendationSource?,
                                  candidates: [TopShelfPlan.RecommendationCandidate]) -> [TopShelfPlan.WideSlot] {
        TopShelfSnapshot.preparationOrder(continueWatching: continueWatching, recommended: recommended)
            .map { (entry: TopShelfSnapshot.SpotlightEntry) -> TopShelfPlan.WideSlot in
                let item = entry.item
                let addresses: [String]
                switch (entry.kind, scope) {
                case (.continueWatching, _):
                    addresses = continueWide(item, scope: scope)
                case (.recommended, .none):
                    addresses = []
                case (.recommended, .common):
                    addresses = commonWide(item)
                case (.recommended, .all):
                    let candidate = candidates.first { (title: TopShelfPlan.RecommendationCandidate) -> Bool in
                        title.id == item.id && title.type == item.type
                    }
                    addresses = personalWide(item, source: source, candidate: candidate)
                }
                return TopShelfPlan.WideSlot(id: item.id, type: item.type, kind: entry.kind, candidates: addresses, title: item.title)
            }
    }

    /// A Continue Watching slot: the id-derived address, then, in a group no other app can read, the cached
    /// focus hero's backdrop.
    @MainActor
    private static func continueWide(_ item: TopShelfSnapshot.Item, scope: TopShelfPlan.RecommendationScope) -> [String] {
        let backdrop = isPrivateGroup ? cachedHero(id: item.id, type: item.type)?.backdrop : nil
        return TopShelfPlan.wideCandidates(source: nil, scope: scope, derived: metahubBackground(for: item.id),
                                           routeHint: nil, supplied: backdrop, poster: item.poster)
    }

    /// A slot of the common list: the id-derived address and nothing else, the same for every viewer.
    private static func commonWide(_ item: TopShelfSnapshot.Item) -> [String] {
        TopShelfPlan.wideCandidates(source: .catalogs, scope: .common, derived: metahubBackground(for: item.id),
                                    routeHint: nil, supplied: nil, poster: item.poster)
    }

    /// A recommended slot for a group no other app can read. A For You title is asked only from the address
    /// that came with it on its own route, then the cached focus hero's backdrop. A built-in catalog title is
    /// asked from the id-derived address, then its record's own background, or the hero's backdrop without one.
    @MainActor
    private static func personalWide(_ item: TopShelfSnapshot.Item, source: TopShelfPlan.RecommendationSource?,
                                     candidate: TopShelfPlan.RecommendationCandidate?) -> [String] {
        guard let source else { return [] }
        let backdrop = cachedHero(id: item.id, type: item.type)?.backdrop
        switch source {
        case .forYou:
            return TopShelfPlan.wideCandidates(source: .forYou, scope: .all, derived: nil,
                                               routeHint: candidate?.background, supplied: backdrop, poster: item.poster)
        case .catalogs:
            let own = candidate?.background
            let supplied = own != nil && own != item.poster ? own : backdrop
            return TopShelfPlan.wideCandidates(source: .catalogs, scope: .all, derived: metahubBackground(for: item.id),
                                               routeHint: nil, supplied: supplied, poster: item.poster)
        }
    }

    /// The final wide files every candidate address of `slots` maps to in this group's wide folder: what a pass for
    /// those slots may store, and so what a prune for them keeps.
    @MainActor
    private static func wideFilesNamed(by slots: [TopShelfPlan.WideSlot],
                                       in container: URL? = TopShelfSnapshot.containerURL) -> Set<URL> {
        guard let container else { return [] }
        let directory = TopShelfSnapshot.wideArtworkDirectoryURL(inContainer: container)
        return Set(slots.flatMap { (slot: TopShelfPlan.WideSlot) -> [URL] in
            slot.candidates.flatMap { (address: String) -> [URL] in
                guard let best = TopShelfSnapshot.preferredWideFile(for: address, in: directory, title: slot.title,
                                                                     present: isStoredWideFile) else { return [] }
                // Keep the clean source for a later logo upgrade, never composite over our wordmark.
                if let key = TopShelfSnapshot.titleVariant(for: address, title: slot.title),
                   best == TopShelfSnapshot.wideArtworkURL(for: key, in: directory),
                   let plain = TopShelfSnapshot.wideArtworkURL(for: address, in: directory), isStoredWideFile(plain) {
                    return [best, plain]
                }
                return [best]
            }
        })
    }

    /// The wide files a prune keeps whatever the slots: the stored file of the address the last prefetch asked for,
    /// and the temporary file of every address a task is fetching now, so a prune never takes the playing title's
    /// backdrop before it reaches the first slot, nor a file still being written.
    @MainActor
    private static func wideFilesInUse() -> Set<URL> {
        guard let container = TopShelfSnapshot.containerURL else { return [] }
        let directory = TopShelfSnapshot.wideArtworkDirectoryURL(inContainer: container)
        var kept = Set(wideFetchesInFlight.compactMap { (address: String) -> URL? in
            TopShelfSnapshot.temporaryWideArtworkURL(for: address, in: directory)
        })
        if let address = widePrefetchAddress,
           let file = TopShelfSnapshot.preferredWideFile(for: address, in: directory, present: isStoredWideFile) {
            kept.insert(file)
        }
        return kept
    }

    /// On a group other apps can read, removes every wide file but `kept`, while no pass or prefetch runs that could
    /// still store one. A pass prunes the folder only when it commits, so a publication that runs no pass, and the
    /// first composition of a process, prune it here. On any other group this does nothing: the folder is the app's
    /// own and the next commit prunes it.
    @MainActor
    private static func pruneSignerWideFolder(keeping kept: Set<URL>) {
        guard TopShelfSnapshot.appGroupSource == .signer, wideTask == nil, widePrefetchTask == nil,
              let container = TopShelfSnapshot.containerURL else { return }
        TopShelfSnapshot.pruneWideArtwork(keeping: kept, inContainer: container)
    }

    /// The address of a slot's stored wide file, when one of its addresses has one on disk now.
    private static func storedWide(for slot: TopShelfPlan.WideSlot, in directory: URL) -> String? {
        for address in slot.candidates {
            if let file = TopShelfSnapshot.preferredWideFile(for: address, in: directory, title: slot.title,
                                                               present: isStoredWideFile) {
                return file.absoluteString
            }
        }
        return nil
    }

    /// Whether `file` is a regular file now. A link in its place is not one.
    private static func isStoredWideFile(_ file: URL) -> Bool {
        TopShelfSnapshot.hasWideArtworkBytes(file)
    }

    /// The wide folder of `container`, made a real folder when it is missing. Anything else found in its place,
    /// such as a link, is removed first, so nothing is ever written through it.
    private static func preparedWideDirectory(inContainer container: URL) -> URL? {
        let directory = TopShelfSnapshot.wideArtworkDirectoryURL(inContainer: container)
        func isFolder() -> Bool {
            (try? FileManager.default.attributesOfItem(atPath: directory.path))?[.type] as? FileAttributeType == .typeDirectory
        }
        if !isFolder() {
            TopShelfSnapshot.clearWideArtworkCache(inContainer: container)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        return isFolder() ? directory : nil
    }

    /// The holder of a publication made now.
    @MainActor
    private static func currentWideHolder(_ profiles: ProfileStore) -> TopShelfPlan.WideHolder {
        let mark = CredentialScopeRegistry.shared.ownerMark()
        return TopShelfPlan.WideHolder(profileID: profiles.activeID?.uuidString ?? "",
                                       account: "\(mark.epoch):\(mark.scope.storageNamespace)",
                                       gate: gateInput(profiles: profiles))
    }

    /// Removes pictures an earlier run kept for a selection that was not current. Nobody can say whose they are.
    @MainActor
    static func removeLeftoverWideArt() { wideShelter.empty() }

    /// Before an empty publication wipes the shared folder: its pictures move to the app's own storage when only
    /// the selection is not current, and only while profile, account and gate are still those they were published
    /// for. Any other empty publication empties that storage too.
    @MainActor
    private static func shelterWide(onEmpty reason: TopShelfPlan.EmptyReason) {
        let current = currentWideHolder(.shared)
        guard TopShelfPlan.sheltersWideArt(onEmpty: reason, group: TopShelfSnapshot.appGroupSource),
              (wideHolder ?? wideShelter.holder) == current else {
            wideShelter.empty()
            return
        }
        // Nothing was published since the last move: what is kept waits on.
        guard wideHolder != nil, let parts = lastComposition, let container = TopShelfSnapshot.containerURL else { return }
        wideShelter.take(wideFilesNamed(by: parts.slots), from: container, for: current,
                         record: .init(slots: wideTask == nil ? lastWideSlots : nil, outcomes: lastWideOutcomes,
                                       ended: lastWidePassEnded, refused: failedWideAddresses))
        DiagnosticsLog.log("topshelf", "pictures kept for the same holder=\(wideShelter.holder != nil)")
    }

    /// The kept pictures of the titles in `slots` return to the shared folder, with what the last pass knew about
    /// them, when `holder` is the one they were kept for. All others are deleted.
    @MainActor
    private static func returnShelteredWide(to holder: TopShelfPlan.WideHolder, slots: [TopShelfPlan.WideSlot]) {
        guard wideShelter.holder != nil, let container = TopShelfSnapshot.containerURL else { return }
        let record = wideShelter.giveBack(wideFilesNamed(by: slots, in: wideShelter.home), to: holder, into: container)
        DiagnosticsLog.log("topshelf", "pictures returned=\(record != nil)")
        guard let record else { return }
        lastWideSlots = record.slots
        lastWideOutcomes = record.outcomes
        lastWidePassEnded = record.ended
        failedWideAddresses = record.refused
    }

    /// A page began or stopped showing a moving preview, or left the screen.
    @MainActor
    static func previewMoved(_ moving: Bool, on page: UUID) {
        if moving { movingPreviews.insert(page) } else { movingPreviews.remove(page) }
        previewsChanged.send()
    }

    @MainActor
    private static var widePassWait: TopShelfPlan.WidePassWait? {
        TopShelfPlan.widePassWait(playerOpen: FullscreenPlaybackGate.shared.playerActive,
                                  previewMoving: !movingPreviews.isEmpty, inBackground: inBackground,
                                  mergePending: CoreBridge.shared.hasPendingTopShelfSync)
    }

    /// Whether the pass has to wait now. The wait is remembered, and what ends it asks for the pass again: players
    /// and previews through one observer, a merge through its own settlement. Nothing polls, so a merge that never
    /// ends costs nothing, and every other publication still looks again by itself.
    @MainActor
    private static func holdsWidePass() -> Bool {
        guard let wait = widePassWait else { return false }
        if waitingWidePass != wait { DiagnosticsLog.log("topshelf", "picture pass waits for=\(wait.rawValue)") }
        waitingWidePass = wait
        if wideWaitObserver == nil {
            wideWaitObserver = FullscreenPlaybackGate.shared.$activePlayers.dropFirst().map { _ in () }.merge(with: previewsChanged)
                .debounce(for: .seconds(wideWaitSettleDelay), scheduler: DispatchQueue.main)
                .sink { _ in resumeWidePass() }
        }
        if wait == .merge, let profile = ProfileStore.shared.activeID,
           // One waiter is held at a time, so this also serves a publication that waited for the same merge.
           !CoreBridge.shared.deferTopShelfRefresh(profileID: profile, matching: nil, refresh: { refreshPendingPublication() }) {
            // The merge ended just before this could wait for it. One that still runs but takes no waiter is not asked
            // over and over: the profile update that follows it asks for the pass.
            DispatchQueue.main.async { if widePassWait != .merge { resumeWidePass() } }
        }
        return true
    }

    /// Asks once for the pass that waited. When something else holds it by now, such as a merge that began as the
    /// player closed, the pass waits for that instead. A pass that is still finishing its last picture asks by itself
    /// when it ends, and an empty shelf asks with its next composition.
    @MainActor
    private static func resumeWidePass() {
        guard waitingWidePass != nil, wideTask == nil, let parts = lastComposition, !holdsWidePass() else { return }
        if ownsComposition(parts) { composeAndPublish(parts, ignoreCooldown: true) } else { publishCurrent() }
    }

    /// Charged memory in MB, 0 when the system gives no answer.
    private static var chargedMB: Int { Int(VXProbe.chargedMemoryMB() ?? 0) }

    /// Starts the wide-art pass for `slots` in place of any earlier one, under a background task, so a pass
    /// started as the app leaves the foreground has the seconds it needs. Without that grant no pass starts and
    /// the slots stay undecided for the next trigger.
    @MainActor
    private static func startWidePass(slots: [TopShelfPlan.WideSlot], profileID: UUID?) {
        cancelWidePass()
        let generation = wideGeneration
        lastWideSlots = slots
        lastWideOutcomes = []
        DiagnosticsLog.log("topshelf", "picture pass start slots=\(slots.count) waited=\(waitingWidePass?.rawValue ?? "no") charged=\(chargedMB)MB")
        waitingWidePass = nil
        let app = UIApplication.shared
        let lease = WideBackgroundLease(app: app)
        // The system calls the expiration on the main thread and needs the task ended before the handler returns,
        // so the lease is expired right here rather than in a task that runs later.
        lease.id = app.beginBackgroundTask(withName: "vortx.topShelf.wideArt") {
            MainActor.assumeIsolated { () -> Void in lease.expire() }
        }
        guard lease.id != .invalid else {
            lastWidePassEnded = Date()
            return
        }
        let pixelWidth = wideStoredPixelWidth
        let pass = Task.detached(priority: .utility) {
            await warmWideArtwork(slots: slots, profileID: profileID, generation: generation, pixelWidth: pixelWidth)
            await lease.finish()
        }
        lease.worker = pass
        wideTask = pass
    }

    /// Stops the wide-art pass and advances its fence, so it neither stores nor commits anything after this. The
    /// playback prefetch has its own fence and runs on.
    @MainActor
    private static func cancelWidePass() {
        wideGeneration &+= 1
        guard let running = wideTask else { return }
        running.cancel()
        DiagnosticsLog.log("topshelf", "picture pass cancelled")
        wideTask = nil
        // A cancelled pass never reports, so nothing is known about the slots it was fetching.
        lastWideSlots = nil
        lastWideOutcomes = []
    }

    /// Stops the wide-art pass and the playback prefetch and advances both fences, so neither stores nor commits
    /// anything after this. `clear` also forgets every outcome, every failed address and the prefetched address,
    /// and removes the wide folder; without it the stored files stay for the next publication.
    @MainActor
    private static func cancelWide(clear: Bool) {
        cancelWidePass()
        widePrefetchGeneration &+= 1
        widePrefetchTask?.cancel()
        widePrefetchTask = nil
        guard clear else { return }
        widePrefetchAddress = nil
        lastWideSlots = nil
        lastWideOutcomes = []
        lastWidePassEnded = nil
        failedWideAddresses = [:]
        wideHolder = nil
        waitingWidePass = nil
        wideFolderOwner = nil
        TopShelfSnapshot.clearWideArtworkCache()
    }

    /// The background task one wide-art pass runs under. The system's expiration cancels the pass, which then
    /// commits nothing, and ends the task; the pass ends it itself on every other exit. It is ended once.
    @MainActor private final class WideBackgroundLease {
        let app: UIApplication
        var id: UIBackgroundTaskIdentifier = .invalid
        var worker: Task<Void, Never>?
        init(app: UIApplication) { self.app = app }
        func expire() { worker?.cancel(); finish() }
        func finish() {
            if id != .invalid { app.endBackgroundTask(id); id = .invalid }
            worker = nil
        }
    }

    /// What the main actor answers before one address is fetched.
    private enum WideClaim: Sendable {
        /// The pass or the prefetch no longer owns what it would store.
        case lost
        /// The address's image is already stored.
        case stored
        /// The address was refused a short while ago and is not asked again yet.
        case failed
        /// The wide folder cannot be made, so nothing can be stored.
        case unavailable
        /// Another task of this process is fetching the address now.
        case busy
        /// A player, a preview or an account merge needs the memory first: the pass stops here.
        case held
        /// Fetch into this temporary file.
        case fetch(URL)
    }

    /// What the main actor answers after one image was fetched.
    private enum WideCommit: Sendable { case stored, refused, lost }

    /// How one address ended for the task that asked it.
    private enum WideStep: Sendable {
        /// The fetch of the address ended so.
        case ended(TopShelfPlan.WideFetchEnd)
        /// The address was not asked: it was refused a short while ago.
        case skipped
        /// The task no longer owns what it would store, or was cancelled: it stops and commits nothing.
        case lost
    }

    /// Whether a pass for `slots`, or with nil the playback prefetch, still owns what it would store: its own
    /// generation, the same active profile and a gate that allows it. A pass also needs its slot list to be the
    /// current one; the prefetch needs Continue Watching allowed in a group no other app can read.
    @MainActor
    private static func ownsWide(generation: UInt64, profileID: UUID?, slots: [TopShelfPlan.WideSlot]?) -> Bool {
        guard isCurrentWide(generation: generation, prefetch: slots == nil),
              ProfileStore.shared.activeID == profileID else { return false }
        let gate = currentGate()
        guard let slots else { return gate.continueWatching && isPrivateGroup }
        return !gate.isClosed && lastWideSlots == slots && lastComposition?.catalogAccess?.isCurrent != false
            && lastComposition?.recommendationsCurrent != false
    }

    /// Whether `generation` is still the fence of its kind of task: the pass's, or with `prefetch` the prefetch's.
    @MainActor
    private static func isCurrentWide(generation: UInt64, prefetch: Bool) -> Bool {
        prefetch ? generation == widePrefetchGeneration : generation == wideGeneration
    }

    /// Before one fetch, on the main actor: the ownership check, then whether the image is stored already or was
    /// refused a short while ago, then the temporary file to fetch into, in a wide folder that exists.
    @MainActor
    private static func claimWideFetch(_ address: String, generation: UInt64, profileID: UUID?,
                                       slots: [TopShelfPlan.WideSlot]?) -> WideClaim {
        guard ownsWide(generation: generation, profileID: profileID, slots: slots),
              let container = TopShelfSnapshot.containerURL else { return .lost }
        let directory = TopShelfSnapshot.wideArtworkDirectoryURL(inContainer: container)
        if TopShelfSnapshot.preferredWideFile(for: address, in: directory, present: { isStoredWideFile($0) }) != nil {
            return .stored
        }
        if isFailedWide(address) { return .failed }
        if slots != nil, holdsWidePass() { return .held }
        if wideFetchesInFlight.contains(address) { return .busy }
        guard let prepared = preparedWideDirectory(inContainer: container),
              let temporary = TopShelfSnapshot.temporaryWideArtworkURL(for: address, in: prepared) else {
            return .unavailable
        }
        wideFetchesInFlight.insert(address)
        return .fetch(temporary)
    }

    /// The address a task claimed is free again: its temporary file was committed or removed.
    @MainActor
    private static func releaseWideFetch(_ address: String) {
        wideFetchesInFlight.remove(address)
    }

    /// After one accepted fetch, on the main actor: the ownership check, then the rename of the temporary file to
    /// its final name in the same turn, so nothing can clear the folder between the two.
    @MainActor
    private static func commitWideFetch(temporary: URL, for address: String, generation: UInt64, profileID: UUID?,
                                        slots: [TopShelfPlan.WideSlot]?) -> WideCommit {
        guard ownsWide(generation: generation, profileID: profileID, slots: slots),
              let container = TopShelfSnapshot.containerURL else { return .lost }
        return TopShelfSnapshot.commitWideArtwork(temporary: temporary, for: address, inContainer: container) == nil
            ? .refused : .stored
    }

    /// Whether `address` was refused less than `failedWideLifetime` ago.
    @MainActor
    private static func decorationSource(_ address: String, logo: String?, generation: UInt64,
                                         profileID: UUID?, slots: [TopShelfPlan.WideSlot]) -> URL? {
        guard ownsWide(generation: generation, profileID: profileID, slots: slots),
              let container = TopShelfSnapshot.containerURL else { return nil }
        let directory = TopShelfSnapshot.wideArtworkDirectoryURL(inContainer: container)
        if let logo, let url = TopShelfSnapshot.wideArtworkURL(for: logo, in: directory), isStoredWideFile(url) {
            return nil
        }
        guard let plain = TopShelfSnapshot.wideArtworkURL(for: address, in: directory),
              isStoredWideFile(plain) else { return nil }
        return plain
    }

    @MainActor
    private static func isFailedWide(_ address: String) -> Bool {
        guard let failedAt = failedWideAddresses[address] else { return false }
        let age = Date().timeIntervalSince(failedAt)
        return age >= 0 && age < failedWideLifetime
    }

    /// Remembers that `address` was refused, while the task that asked it still holds the fence. The list keeps
    /// only live entries and at most `maxFailedWideAddresses` of them, the oldest leaving first.
    @MainActor
    private static func noteFailedWide(_ address: String, generation: UInt64, prefetch: Bool) {
        guard isCurrentWide(generation: generation, prefetch: prefetch) else { return }
        let now = Date()
        var kept = failedWideAddresses.filter { (entry: (key: String, value: Date)) -> Bool in
            let age = now.timeIntervalSince(entry.value)
            return age >= 0 && age < failedWideLifetime
        }
        kept[address] = now
        while kept.count > maxFailedWideAddresses {
            let oldest = kept.min { (first: (key: String, value: Date), second: (key: String, value: Date)) -> Bool in
                first.value < second.value
            }
            guard let oldest else { break }
            kept.removeValue(forKey: oldest.key)
        }
        failedWideAddresses = kept
    }

    /// One address, for the pass or the prefetch: claimed on the main actor, fetched off it, and committed on it
    /// after the same ownership check. The address is held from the claim until its temporary file is committed or
    /// removed, however the fetch ends, so no other task of this process fetches it into the same file meanwhile.
    /// A pass that finds it held waits for the other task's file within its time; the prefetch gives way.
    private static func wideStep(_ address: String, slots: [TopShelfPlan.WideSlot]?, profileID: UUID?,
                                 generation: UInt64, seconds: TimeInterval, pixelWidth: Int,
                                 titleJob: (source: URL, title: String)? = nil) async -> WideStep {
        let started = ProcessInfo.processInfo.systemUptime
        let claim = await claimWhenFree(address, slots: slots, profileID: profileID, generation: generation,
                                        seconds: seconds)
        let temporary: URL
        switch claim {
        case .lost: return .lost
        case .stored: return .ended(.accepted)
        case .failed: return .skipped
        case .busy: return slots == nil || Task.isCancelled ? .lost : .ended(.budgetEnded)
        case .unavailable: return .ended(.transportError)
        // Ends the pass as one whose time is used up: what it stored stays, and the rest is undecided.
        case .held: return .ended(.budgetEnded)
        case let .fetch(url): temporary = url
        }
        let remaining = seconds - (ProcessInfo.processInfo.systemUptime - started)
        let step = await fetchAndCommit(address, into: temporary, slots: slots, profileID: profileID,
                                        generation: generation, seconds: remaining, pixelWidth: pixelWidth, titleJob: titleJob)
        await MainActor.run { () -> Void in releaseWideFetch(address) }
        return step
    }

    /// The claim of `address`, asked again every `wideBusyPoll` seconds while another task holds it, for a pass
    /// whose time lasts, so the pass picks up the file that task stores instead of fetching it a second time. The
    /// playback prefetch does not wait: a pass already fetching its title is all it would have done.
    private static func claimWhenFree(_ address: String, slots: [TopShelfPlan.WideSlot]?, profileID: UUID?,
                                      generation: UInt64, seconds: TimeInterval) async -> WideClaim {
        let started = ProcessInfo.processInfo.systemUptime
        let poll = UInt64(wideBusyPoll * 1_000_000_000)
        while true {
            let claim: WideClaim = await MainActor.run { () -> WideClaim in
                claimWideFetch(address, generation: generation, profileID: profileID, slots: slots)
            }
            let waited = ProcessInfo.processInfo.systemUptime - started
            guard case .busy = claim, slots != nil, !Task.isCancelled, waited + wideBusyPoll < seconds else {
                return claim
            }
            try? await Task.sleep(nanoseconds: poll)
        }
    }

    /// The fetch of one claimed address into its temporary file, and its commit. A fetch that is not committed
    /// leaves nothing behind: its own temporary file is removed, and no final file is ever removed from here. Only
    /// a refusal is remembered as failed.
    private static func fetchAndCommit(_ address: String, into temporary: URL, slots: [TopShelfPlan.WideSlot]?,
                                       profileID: UUID?, generation: UInt64, seconds: TimeInterval,
                                       pixelWidth: Int, titleJob: (source: URL, title: String)?) async -> WideStep {
        let before = chargedMB
        let started = ProcessInfo.processInfo.systemUptime
        let sourceWidth = OSAllocatedUnfairLock(initialState: 0)
        var end = await fetchWithinBudget(address, to: temporary, seconds: seconds, pixelWidth: pixelWidth,
                                          titleJob: titleJob) { (width: Int) -> Void in
            sourceWidth.withLock { $0 = width }
        }
        let kind = titleJob != nil ? "title" : TopShelfSnapshot.backdrop(forLogoVariant: address) != nil ? "logo" : "plain"
        let spent = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
        DiagnosticsLog.log("topshelf", "picture kind=\(kind) width=\(sourceWidth.withLock { $0 }) ms=\(spent) before=\(before)MB after=\(chargedMB)MB end=\(end)")
        var owned = true
        if end == .accepted {
            let committed: WideCommit = await MainActor.run { () -> WideCommit in
                commitWideFetch(temporary: temporary, for: address, generation: generation, profileID: profileID,
                                slots: slots)
            }
            switch committed {
            case .stored: return .ended(.accepted)
            case .refused: end = .transportError
            case .lost: owned = false
            }
        }
        try? FileManager.default.removeItem(at: temporary)
        if TopShelfPlan.entersFailedList(end) {
            await MainActor.run { () -> Void in
                noteFailedWide(address, generation: generation, prefetch: slots == nil)
            }
        }
        return owned && end != .cancelled ? .ended(end) : .lost
    }

    /// The wide-art pass: the slots in order, at most two addresses each, within `widePassBudget` seconds.
    ///
    /// Each slot ends stored, rejected or undecided, and a slot the pass did not reach stays undecided. A pass
    /// that ends by itself, its slots all decided or its time used up, records how each slot ended and commits.
    /// A cancelled pass, or one that lost ownership, commits nothing; what it stored is picked up by the next
    /// composition.
    private static func warmWideArtwork(slots: [TopShelfPlan.WideSlot], profileID: UUID?, generation: UInt64,
                                        pixelWidth: Int) async {
        let started = ProcessInfo.processInfo.systemUptime
        var outcomes: [TopShelfPlan.WideOutcome] = []
        var decorations: [(slot: Int, key: String)] = []
        var owned = true
        var budgetUsed = false
        for slot in slots {
            if !owned || budgetUsed { break }
            var ends: [TopShelfPlan.WideFetchEnd] = []
            var titlePending = false
            for address in slot.candidates {
                if Task.isCancelled { owned = false; break }
                let remaining = widePassBudget - (ProcessInfo.processInfo.systemUptime - started)
                if remaining <= 0 { budgetUsed = true; ends.append(.budgetEnded); break }
                switch await wideStep(address, slots: slots, profileID: profileID, generation: generation,
                                      seconds: remaining, pixelWidth: pixelWidth) {
                case .lost: owned = false
                case .skipped: continue
                case let .ended(end):
                    ends.append(end)
                    if end == .accepted {
                        let logo = TopShelfSnapshot.logoVariant(for: address)
                        if let source = await decorationSource(address, logo: logo, generation: generation,
                                                               profileID: profileID, slots: slots) {
                            if let logo { decorations.append((outcomes.count, logo)) }
                            let available = widePassBudget - (ProcessInfo.processInfo.systemUptime - started)
                            if let title = slot.title, let key = TopShelfSnapshot.titleVariant(for: address, title: title) {
                                if available <= 0 {
                                    titlePending = true
                                } else {
                                    let step = await wideStep(key, slots: slots, profileID: profileID, generation: generation,
                                                              seconds: min(1, available), pixelWidth: pixelWidth,
                                                              titleJob: (source, title))
                                    switch step {
                                    case .lost: owned = false
                                    case .skipped: break
                                    case let .ended(end): titlePending = TopShelfPlan.wideOutcome([end]) == .undecided
                                    }
                                }
                            }
                        }
                    }
                    if end == .budgetEnded { budgetUsed = true }
                }
                if !owned || budgetUsed || ends.last == .accepted { break }
            }
            outcomes.append(titlePending || (ends.isEmpty && (!owned || budgetUsed))
                            ? .undecided : TopShelfPlan.wideOutcome(ends))
            if owned, outcomes.count == 3, slots.count > 3, !Task.isCancelled {
                await MainActor.run { () -> Void in
                    guard ownsWide(generation: generation, profileID: profileID, slots: slots),
                          let parts = lastComposition, parts.slots == slots, ownsComposition(parts) else { return }
                    composeAndPublish(parts, ignoreCooldown: false)
                }
            }
        }
        // Publish usable art first. Logo work can only replace it with a separate, validated image.
        // Both phases share the same pass, profile fence, exclusive claims and total time budget.
        if owned, !Task.isCancelled, !decorations.isEmpty {
            await MainActor.run { () -> Void in
                guard ownsWide(generation: generation, profileID: profileID, slots: slots),
                      let parts = lastComposition, parts.slots == slots, ownsComposition(parts) else { return }
                composeAndPublish(parts, ignoreCooldown: false)
            }
            for job in decorations {
                if Task.isCancelled { owned = false; break }
                let remaining = widePassBudget - (ProcessInfo.processInfo.systemUptime - started)
                guard remaining > 0 else { outcomes[job.slot] = .undecided; continue }
                switch await wideStep(job.key, slots: slots, profileID: profileID, generation: generation,
                                      seconds: min(2, remaining), pixelWidth: pixelWidth) {
                case .lost: owned = false
                case .skipped: break
                case let .ended(end):
                    if end == .accepted { outcomes[job.slot] = .stored }
                    else if TopShelfPlan.wideOutcome([end]) == .undecided { outcomes[job.slot] = .undecided }
                }
                if !owned { break }
            }
        }
        let unreached = Array(repeating: TopShelfPlan.wideOutcome([.notReached]), count: slots.count - outcomes.count)
        let ended = outcomes + unreached
        let commit = owned && !Task.isCancelled
        await MainActor.run { () -> Void in
            finishWidePass(slots: slots, outcomes: ended, profileID: profileID, generation: generation, commit: commit)
        }
    }

    /// One fetch, encoded `pixelWidth` wide at most, cut short when the pass's remaining time runs out. Ends
    /// `budgetEnded` when the time ran out first and `cancelled` when the task itself was cancelled; otherwise as
    /// the fetch ended.
    private static func fetchWithinBudget(_ address: String, to temporary: URL, seconds: TimeInterval,
                                          pixelWidth: Int, titleJob: (source: URL, title: String)?,
                                          measured: @escaping @Sendable (Int) -> Void) async -> TopShelfPlan.WideFetchEnd {
        let limit = UInt64(min(max(seconds, 0), widePassBudget) * 1_000_000_000)
        let first = await withTaskGroup(of: TopShelfPlan.WideFetchEnd?.self,
                                        returning: TopShelfPlan.WideFetchEnd?.self) {
            (group: inout TaskGroup<TopShelfPlan.WideFetchEnd?>) async -> TopShelfPlan.WideFetchEnd? in
            group.addTask { () async -> TopShelfPlan.WideFetchEnd? in
                if let titleJob {
                    return await TopShelfWideArtFetcher.renderTitle(titleJob.title, over: titleJob.source, to: temporary,
                                                                     maxPixelWidth: pixelWidth, measured: measured)
                }
                return await TopShelfWideArtFetcher.fetch(address, to: temporary, maxPixelWidth: pixelWidth,
                                                          measured: measured)
            }
            group.addTask { () async -> TopShelfPlan.WideFetchEnd? in
                try? await Task.sleep(nanoseconds: limit)
                return nil
            }
            let winner: TopShelfPlan.WideFetchEnd? = await group.next() ?? nil
            group.cancelAll()
            return winner
        }
        if Task.isCancelled { return .cancelled }
        return first ?? .budgetEnded
    }

    /// The end of a pass, on the main actor. Only the pass that still holds the fence records anything. A pass
    /// that commits and still owns its slots prunes the wide folder to the files its slots can name, then writes
    /// the parts last composed again with the files now on disk.
    @MainActor
    private static func finishWidePass(slots: [TopShelfPlan.WideSlot], outcomes: [TopShelfPlan.WideOutcome],
                                       profileID: UUID?, generation: UInt64, commit: Bool) {
        guard generation == wideGeneration else { return }
        wideTask = nil
        lastWideOutcomes = outcomes
        lastWidePassEnded = Date()
        let stored = outcomes.filter { (outcome: TopShelfPlan.WideOutcome) -> Bool in outcome == .stored }.count
        DiagnosticsLog.log("topshelf", "picture pass end stored=\(stored) of=\(slots.count) waits=\(waitingWidePass?.rawValue ?? "no") charged=\(chargedMB)MB")
        guard commit, ownsWide(generation: generation, profileID: profileID, slots: slots),
              let container = TopShelfSnapshot.containerURL else { return }
        TopShelfSnapshot.pruneWideArtwork(keeping: wideFilesNamed(by: slots).union(wideFilesInUse()),
                                          inContainer: container)
        guard let parts = lastComposition, parts.slots == slots, ownsComposition(parts) else {
            // What held the pass may have ended while its last picture was finishing.
            resumeWidePass()
            return
        }
        composeAndPublish(parts, ignoreCooldown: false)
    }

    // MARK: Publish

    @MainActor
    private static func installAuthBoundaryObserver() {
        guard !authBoundaryInstalled else { return }
        authBoundaryInstalled = true
        SIMKLAuthBoundary.observe(key: "simkl-top-shelf") { emittedSessionID in
            Task { @MainActor in
                guard SIMKLAuth.storedSessionID == emittedSessionID else { return }
                // A SIMKL session change empties the shelf for that reason only. What the viewer chose for the
                // shelf, and the candidates kept for it, stay: `clear()` is for a sign-out of the account.
                if lastPublishedSelectionSource == .simkl { publishEmpty(.authBoundary); publishCurrent() }
            }
        }
        TraktAuthBoundary.observe(key: "trakt-top-shelf") { emittedSessionID in
            // The auth boundary is synchronous and may be announced from a credential worker. Hop to
            // the main actor before touching the generation/task state or notifying TVServices. The
            // emitted session is part of the event: an old callback must not clear a newer publication.
            Task { @MainActor in
                let observedGeneration = publicationGeneration
                handleAuthBoundary(
                    emittedSessionID: emittedSessionID,
                    observedGeneration: observedGeneration
                )
            }
        }
    }

    @MainActor
    private static func handleAuthBoundary(
        emittedSessionID: TraktSessionID?,
        observedGeneration: UInt64
    ) {
        guard observedGeneration == publicationGeneration,
              TraktAuth.storedSessionID == emittedSessionID,
              TopShelfSnapshot.PrivatePublicationPolicy.shouldClearObsoletePrivateOwner(
                  emittedSessionRaw: emittedSessionID?.rawValue,
                  currentSessionRaw: TraktAuth.storedSessionID?.rawValue,
                  privateOwnerRaw: lastPrivateSessionID?.rawValue,
                  publishedPrivateRows: lastPublishedSelectionSource == .trakt
              ) else { return }

        // Only an obsolete private owner is cleared. A stale auth event never reaches this branch, and a
        // local overlay publication is left intact rather than replaced by an empty shelf. The clear does not
        // republish by itself; the next trigger composes again.
        publishEmpty(.authBoundary)
    }

    @MainActor
    private static func cancelWarm(clearArtwork: Bool) {
        publicationGeneration &+= 1
        warmTask?.cancel()
        warmTask = nil
        if clearArtwork {
            lastPrivateSessionID = nil
            lastPrivateContext = nil
            lastPrivateArtworkInputs = nil
            lastPrivatePublished = nil
            lastPublishedSelectionSource = nil
            TopShelfSnapshot.clearArtworkCache()
        }
    }

    /// Fetch at most the eight selected private rows one at a time, then commit each response only while
    /// the original account/profile publication still owns the generation. The Top Shelf gets a pending
    /// title/progress queue immediately; a later commit merely fills local file URLs for successful art.
    private static func warmTraktArtwork(
        sourceItems: [WarmCandidate],
        sessionID: TraktSessionID,
        context: HomeContinueWatchingSelection.Context,
        generation: UInt64
    ) async {
        var replacements: [ArtworkRowKey: String] = [:]

        for candidate in sourceItems.prefix(TopShelfSnapshot.maxItems) {
            guard !Task.isCancelled,
                  let raw = candidate.poster,
                  TraktArtworkPolicy.isFirstPartyArtwork(raw),
                  let url = URL(string: raw),
                  let data = await fetchTraktArtwork(from: url) else { continue }

            // Store on the main actor so the ownership check and the file write are ordered with the auth
            // boundary/profile publication. A stale task can therefore not write an old account's image
            // after the boundary has cleared the managed directory.
            let stored: (owned: Bool, url: URL?) = await MainActor.run {
                guard generation == publicationGeneration,
                      TraktAuth.storedSessionID == sessionID,
                      lastPrivateContext == context,
                      HomeContinueWatchingSelection.permitsPrivateArtworkCommit(
                        context: context, sessionID: sessionID,
                        core: CoreBridge.shared, profiles: ProfileStore.shared
                      ),
                      isEnabled,
                      lastPrivateSessionID == sessionID,
                      lastPrivateArtworkInputs == sourceItems,
                      lastPublishedSelectionSource == .trakt else { return (false, nil) }
                return (true, TopShelfSnapshot.storeArtwork(data, for: raw))
            }
            guard stored.owned else { return }
            if let localURL = stored.url {
                replacements[ArtworkRowKey(id: candidate.id, type: candidate.type)] = localURL.absoluteString
            }
        }

        guard !Task.isCancelled else { return }
        let replacementURLs = replacements
        await MainActor.run { () -> Void in
            guard generation == publicationGeneration,
                  TraktAuth.storedSessionID == sessionID,
                  lastPrivateContext == context,
                  HomeContinueWatchingSelection.permitsPrivateArtworkCommit(
                    context: context, sessionID: sessionID,
                    core: CoreBridge.shared, profiles: ProfileStore.shared
                  ),
                  isEnabled,
                  lastPrivateSessionID == sessionID,
                  lastPrivateArtworkInputs == sourceItems,
                  lastPublishedSelectionSource == .trakt,
                  let current = lastPrivatePublished else { return }
            let updated = current.map { item -> TopShelfSnapshot.Item in
                guard let local = replacementURLs[ArtworkRowKey(id: item.id, type: item.type)] else {
                    return item
                }
                return item.replacingPoster(local)
            }
            lastPrivatePublished = updated
            // Service rows: the composition writes them as they are, with no decoration and no wide art.
            composeAndPublish(continueWatching: updated, source: .trakt, rows: [])
        }
    }

    private static func fetchTraktArtwork(from url: URL) async -> Data? {
        guard !Task.isCancelled,
              TraktArtworkPolicy.isFirstPartyArtwork(url.absoluteString) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        do {
            let (bytes, response) = try await artworkSession.bytes(for: request)
            guard let http = response as? HTTPURLResponse,
                  let finalURL = response.url,
                  TraktArtworkPolicy.isFirstPartyArtwork(finalURL.absoluteString),
                  TopShelfSnapshot.PrivatePublicationPolicy.acceptsArtworkResponse(
                      finalURLIsFirstParty: true,
                      statusCode: http.statusCode,
                      mimeType: http.mimeType,
                      expectedContentLength: http.expectedContentLength,
                      accumulatedBytes: 1
                  ) else { return nil }
            var data = Data()
            if http.expectedContentLength > 0 {
                data.reserveCapacity(min(Int(http.expectedContentLength), TopShelfSnapshot.maxArtworkBytes))
            }
            for try await byte in bytes {
                try Task.checkCancellation()
                // Returning from the AsyncBytes sequence tears down this request; do not let an
                // unknown-length response accumulate beyond the managed per-image bound.
                guard data.count < TopShelfSnapshot.maxArtworkBytes else { return nil }
                data.append(byte)
            }
            guard TopShelfSnapshot.PrivatePublicationPolicy.acceptsArtworkResponse(
                finalURLIsFirstParty: TraktArtworkPolicy.isFirstPartyArtwork(finalURL.absoluteString),
                statusCode: http.statusCode,
                mimeType: http.mimeType,
                expectedContentLength: http.expectedContentLength,
                accumulatedBytes: data.count
            ) else { return nil }
            return data
        } catch {
            return nil
        }
    }

    /// The one empty publication. Every reason clears the private poster folder and stops both passes. The wide
    /// folder is removed or kept as `TopShelfPlan.wipesWideFolder` says, so on a group other apps can read no
    /// file that names a title outlives the titles it was stored for. See `shelterWide` for where its files go.
    /// Sync revokes reads until the acknowledged state settles. Retain only
    /// the exact local composition this process just wrote for the same owner.
    /// No new history, art or provider data is read during the barrier.
    @MainActor
    private static func previousLocalTarget() -> PlaybackMutationTarget? {
        let profiles = ProfileStore.shared
        guard let profile = profiles.active, profile.id == profiles.activeID,
              let intent = selectedIntent, intent.source == .local,
              let target = intent.context.nativeTarget,
              intent.context.preferences.source == .local,
              intent.context.preferences == ContinueWatchingPreferences.value(
                source: profile.discovery?.continueWatchingSource,
                window: profile.discovery?.continueWatchingWindow),
              HomeContinueWatchingSelection.awaitsRecapture(intent),
              let settings = verifiedLocalSettings, settings == currentSettings(),
              let parts = lastComposition, parts.profileID == profile.id, parts.continueWatchingIsLocal,
              !parts.gate.isClosed, parts.gate == currentGate(), parts.catalogAccess?.isCurrent != false,
              parts.recommendationsCurrent else { return nil }
        return target
    }

    // A merge can commit while composing or settle just before a waiter
    // registers. Re-enter the full gate on the next turn, never replay old
    // parts. A newer publication or sign-out invalidates this request.
    @MainActor
    private static func queueFreshPublication() {
        let token = UUID()
        syncRefresh = token
        DispatchQueue.main.async {
            guard syncRefresh == token else { return }
            syncRefresh = nil
            publishCurrent()
        }
    }

    @MainActor
    private static func retainDuringLocalSync() -> Bool {
        guard let profile = ProfileStore.shared.active else { return false }
        // At cold start we may have no in-process receipt. Clear immediately
        // then request a fresh publication on settlement, even on merge error.
        let core = CoreBridge.shared
        let target = core.hasUnappliedTopShelfProfile ? nil : previousLocalTarget()
        let token = UUID()
        guard CoreBridge.shared.deferTopShelfRefresh(profileID: profile.id, matching: target, refresh: {
            guard syncRefresh == token else { return }
            syncRefresh = nil
            publishCurrent()
        }) else {
            // A merge may finish between the initial capture and registration.
            // Only queue if a fresh capture already passes. Never retain on this path.
            guard !core.hasUnappliedTopShelfProfile,
                  publicationSnapshot(core: core, profiles: .shared).intent.isCurrent() else { return false }
            queueFreshPublication()
            return false
        }
        let retain = target != nil && !core.hasUnappliedTopShelfProfile
        DiagnosticsLog.log("topshelf", retain ? "local snapshot retained pending sync" : "pending sync refresh")
        syncRefresh = token
        return retain
    }

    @MainActor
    private static func publishEmpty(_ reason: TopShelfPlan.EmptyReason) {
        syncRefresh = nil
        // A new account generation can prevent registration on the retiring one. Keep a request
        // for fresh data separately from a confirmed sync, never the retiring profile's titles.
        needsProfileRefresh = reason == .staleIntent || reason == .historyUnavailable
        if reason == .staleIntent && retainDuringLocalSync() { return }
        // A valid empty selection is distinct from clearing on lock, sign-out or stale data.
        lastEmptyIntent = reason == .nothingToShow ? selectedIntent : nil
        selectedIntent = nil
        verifiedLocalSettings = nil
        shelterWide(onEmpty: reason)
        cancelWarm(clearArtwork: true)
        cancelWide(clear: TopShelfPlan.wipesWideFolder(onEmpty: reason, group: TopShelfSnapshot.appGroupSource))
        lastComposition = nil
        publish(TopShelfSnapshot.Content(items: [], recommended: [], layout: .rows, labels: nil), reason: reason.rawValue)
    }

    /// Records the recommended titles of a publication once the snapshot holds them, the content written or
    /// unchanged, as the write reports them: an overflow that dropped the recommended part records none. An empty
    /// recommended part clears the list whatever the write did, because a shorter list can only refuse more links. Keeps at most `TopShelfSnapshot.maxSpotlightPool` entries and writes only when the list
    /// changed, so an unchanged publication writes nothing to the settings.
    @MainActor
    private static func recordTrailerLedger(_ recommended: [TopShelfSnapshot.Item],
                                            after result: TopShelfSnapshot.WriteResult) {
        guard recommended.isEmpty || result == .written || result == .unchanged else { return }
        var ledger: [String] = []
        for item in recommended where ledger.count < TopShelfSnapshot.maxSpotlightPool {
            let entry = trailerLedgerEntry(type: item.type, id: item.id)
            if !ledger.contains(entry) { ledger.append(entry) }
        }
        let defaults = UserDefaults.standard
        guard (defaults.stringArray(forKey: trailerLedgerKey) ?? []) != ledger else { return }
        if ledger.isEmpty {
            defaults.removeObject(forKey: trailerLedgerKey)
        } else {
            defaults.set(ledger, forKey: trailerLedgerKey)
        }
    }

    /// Writes one content and tells the system when it changed. `reason` is one closed word: the layout reason
    /// of a composition, or the reason of an empty publication. Returns what the file holds after the write, which
    /// an overflow can make smaller than `content`, or nil when the write failed and the file is as it was.
    @MainActor @discardableResult
    private static func publish(_ content: TopShelfSnapshot.Content, reason: String) -> TopShelfSnapshot.Content? {
        let content = TopShelfPreviews.attaching(to: content)
        let outcome = TopShelfSnapshot.writeOutcome(content)
        let result = outcome.result
        recordTrailerLedger(outcome.content?.recommended ?? content.recommended, after: result)
        publishedSpotlight = outcome.content?.layout == .spotlight
        lastPublicationID = outcome.publicationID
        lastAttemptResult = result
        if result != .written, reportedWriteResults.insert(result).inserted {
            // Fixed first-seen status, not an error string or a claim about the signer.
            DiagnosticsLog.log("topshelf", "write=\(result.rawValue) group=\(TopShelfSnapshot.appGroupSource.rawValue)")
        }
        if !reportedGroupSource {
            reportedGroupSource = true
            let previous = TopShelfSnapshot.lastProviderOutput()?.rawValue ?? "unknown"
            DiagnosticsLog.log("topshelf", "lastProvider=\(previous) window=24h")
            DiagnosticsLog.log("topshelf", "group=\(TopShelfSnapshot.appGroupSource.rawValue) source=\(TopShelfSnapshot.appGroupResolutionSource) decision=\(TopShelfSnapshot.appGroupResolutionDecision) candidates=\(TopShelfSnapshot.appGroupCandidateCount)")
        }
        guard contentNotification.shouldNotify(after: result) else { return outcome.content }
        TVTopShelfContentProvider.topShelfContentDidChange()
        if result == .unchanged {
            DiagnosticsLog.log("topshelf", "refresh requested for retained snapshot")
            return outcome.content
        }
        // Closed words and counts only, never a title, an id or an address. The counts are those of the content
        // written, which an overflow can make smaller than the content composed.
        let written = outcome.content ?? content
        let wide = (written.items + written.recommended).filter { (item: TopShelfSnapshot.Item) -> Bool in
            item.wide != nil
        }.count
        DiagnosticsLog.log("topshelf", "published snapshot layout=\(written.layout.rawValue) reason=\(reason) cw=\(written.items.count) rec=\(written.recommended.count) wide=\(wide)")
        return outcome.content
    }
}
