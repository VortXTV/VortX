import Combine
import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// The viewer's own MDBList lists as Home rows, read with the API key they already saved for ratings.
///
/// - Rows are LIVE and memory only: their titles are never written to preferences, a backup or the account.
///   Only the choice of which lists to show is kept, as `MDBListUserLists.shownListsKey` (device-local).
/// - Nothing is fetched until the viewer picks a list, and nothing at all on a Kids profile.
/// - The requests are the viewer's own small daily MDBList allowance, shared with ratings. Key edits settle for a
///   moment before they count, syncs with the same viewer and key read nothing, and rows refresh on return
///   to the foreground, at most every half hour.
/// - Every request goes to api.mdblist.com through `MDBListURLSessionTransport`, which refuses redirects.
/// - A key change (typed, cleared, or a different account's key after a profile switch) drops every row at
///   once, and only lists the current key's `/lists/user` returns are ever read, so one account's list can
///   never show under another.
/// Shared by Apple TV and iPhone, iPad and Mac: the picker lives in `MDBListMyListsView`, rows paint through
/// `ImportedCatalogs.catalogs` like every other imported list.
@MainActor
final class MDBListMyListsModel: ObservableObject {
    static let shared = MDBListMyListsModel()

    enum Phase: Equatable {
        case idle
        case loading
        case loaded
        case kids
        case failed(MDBListFailure)
    }

    @Published private(set) var lists: [MDBListUserList] = []
    @Published private(set) var quota: MDBListQuota?
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var shownIDs: [Int]
    /// Lists whose titles are being read right now.
    @Published private(set) var loadingRows: Set<Int> = []
    /// The last failure while reading a list's titles (the list rows keep what they had).
    @Published private(set) var rowFailure: MDBListFailure?

    /// A typed key counts once it has stopped changing for this long, so no request goes out with half a key.
    static let keyEditSettle: DispatchQueue.SchedulerTimeType.Stride = .seconds(1)

    private let transport: any MDBListTransport
    private let defaults: UserDefaults
    private var keyFingerprint: String?
    private var boundViewer: String?
    private static func currentViewer() -> String? {
        let profiles = ProfileStore.shared
        guard !profiles.needsPicker, let profile = profiles.active, !profile.isKids,
              !ProfileStore.activeIsKids() else { return nil }
        return MDBListUserLists.viewerScope(account: ApiKeys.shared.owner.storageNamespace, profile: profile.id)
    }

    private static func currentFingerprint() -> String? {
        try? MDBListUserLists.usableKey(ApiKeys.mdblistKey()).map(MDBListUserLists.keyFingerprint).get()
    }

    /// The last full read of the rows, or the last automatic attempt, so a failing service is not asked again
    /// on every return to the app.
    private var lastRowsRefresh: Date?
    private var pickerOpen = false
    private var work: Task<Void, Never>?
    private var generation = 0
    private var observers: Set<AnyCancellable> = []
    private var started = false
    private var rows: [Int: ImportedListCatalog] = [:]

    private enum RowMode { case none, missing, all }

    init(transport: any MDBListTransport = MDBListURLSessionTransport(), defaults: UserDefaults = .standard) {
        self.transport = transport
        self.defaults = defaults
        boundViewer = Self.currentViewer()
        shownIDs = MDBListUserLists.choices(defaults.string(forKey: MDBListUserLists.shownListsKey), viewer: boundViewer)
    }

    /// Begin following key and profile changes and paint the chosen rows. Safe to call more than once.
    func start() {
        guard !started else { return }
        started = true
        // Retire the old owner immediately. Only the new lookup waits for typing to settle.
        ApiKeys.shared.$mdblist.dropFirst().sink { [weak self] incoming in
            guard let self, let old = self.keyFingerprint else { return }
            let next = try? MDBListUserLists.usableKey(incoming).map(MDBListUserLists.keyFingerprint).get()
            if next != old || self.boundViewer != Self.currentViewer() {
                self.dropEverything()
                self.shownIDs = []
                self.phase = .idle
            }
        }.store(in: &observers)
        // The key field writes on every keystroke: wait until typing stops, so a half typed key is never sent.
        ApiKeys.shared.$mdblist
            .dropFirst()
            .debounce(for: Self.keyEditSettle, scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                // `@Published` emits before the new key is stored; read it once the setter finishes.
                Task { @MainActor in self?.credentialsChanged() }
            }
            .store(in: &observers)
        let profiles = ProfileStore.shared
        profiles.$activeID.combineLatest(profiles.$profiles, profiles.$pickedThisLaunch)
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.boundViewer != Self.currentViewer() else { return }
                    self.credentialsChanged()
                }
            }
            .store(in: &observers)
        NotificationCenter.default.publisher(for: Self.foregroundNotification)
            .sink { [weak self] _ in
                Task { @MainActor in self?.appForegrounded() }
            }
            .store(in: &observers)
        schedule(lists: true, rows: .all, throttled: true)
    }

    #if os(macOS)
    private static let foregroundNotification = NSApplication.didBecomeActiveNotification
    #else
    private static let foregroundNotification = UIApplication.willEnterForegroundNotification
    #endif

    /// The picker opened: read the viewer's lists and any chosen row not yet on Home.
    func loadForPicker() {
        pickerOpen = true
        schedule(lists: true, rows: .missing, throttled: false)
    }

    /// The picker left the screen: a later key change with nothing chosen waits until it opens again.
    func pickerClosed() { pickerOpen = false }

    /// The app came back to the foreground: read the chosen rows again if the last read is half an hour old.
    func appForegrounded() { schedule(lists: true, rows: .all, throttled: true) }

    /// The viewer asked for fresh lists and rows.
    func refreshNow() { schedule(lists: true, rows: .all, throttled: false) }

    func isShown(_ id: Int) -> Bool { shownIDs.contains(id) }

    /// Show or hide one list. Hiding drops its row at once with no request; showing reads only that list.
    func setShown(_ id: Int, _ shown: Bool) {
        guard boundViewer != nil, boundViewer == Self.currentViewer(), keyFingerprint != nil,
              keyFingerprint == Self.currentFingerprint(), lists.contains(where: { $0.id == id }),
              shown != isShown(id), !shown || remainingSlots > 0 else { return }
        var next = shownIDs.filter { $0 != id }
        if shown { next.append(id) }
        saveChoices(next)
        if !shown {
            loadingRows.remove(id)
            rows[id] = nil
            publishRows()
            return
        }
        schedule(lists: lists.isEmpty, rows: .missing, throttled: false)
    }

    /// How many more lists can be shown before the limit.
    var remainingSlots: Int { max(MDBListUserLists.maxShownLists - shownIDs.count, 0) }

    // MARK: - Work

    private func saveChoices(_ ids: [Int]) {
        guard let boundViewer, boundViewer == Self.currentViewer() else { return }
        let key = MDBListUserLists.shownListsKey
        defaults.set(MDBListUserLists.updatingChoices(defaults.string(forKey: key), viewer: boundViewer, ids: ids), forKey: key)
        shownIDs = ids
    }

    @discardableResult private func bindViewer() -> Bool {
        let next = Self.currentViewer()
        guard boundViewer != next else { return false }
        dropEverything()
        keyFingerprint = nil
        boundViewer = next
        shownIDs = MDBListUserLists.choices(defaults.string(forKey: MDBListUserLists.shownListsKey), viewer: next)
        phase = ProfileStore.activeIsKids() ? .kids : .idle
        return true
    }

    private func credentialsChanged() {
        let moved = bindViewer()
        guard boundViewer != nil else { return }
        let current = Self.currentFingerprint()
        guard moved || keyFingerprint != current || (lists.isEmpty && phase == .idle) else { return }
        if keyFingerprint != nil && keyFingerprint != current { saveChoices([]) }
        dropEverything()
        keyFingerprint = current
        shownIDs = MDBListUserLists.choices(defaults.string(forKey: MDBListUserLists.shownListsKey), viewer: boundViewer)
        phase = .idle
        if pickerOpen || !shownIDs.isEmpty {
            schedule(lists: true, rows: .all, throttled: false)
        }
    }

    private func dropEverything() {
        ServiceHealthHistory.shared.retire([.mdblist])
        work?.cancel()
        generation += 1
        rows = [:]
        lists = []
        quota = nil
        loadingRows = []
        rowFailure = nil
        lastRowsRefresh = nil
        publishRows()
    }

    private func schedule(lists fetchLists: Bool, rows rowMode: RowMode, throttled: Bool) {
        bindViewer()
        guard boundViewer != nil else {
            phase = ProfileStore.activeIsKids() ? .kids : .failed(.missingKey)
            return
        }
        if throttled {
            let now = Date()
            guard MDBListUserLists.shouldAutoRefresh(lastRefresh: lastRowsRefresh, now: now,
                                                     hasShownLists: !shownIDs.isEmpty) else { return }
            lastRowsRefresh = now
        }
        work?.cancel()
        generation += 1
        let ticket = generation
        loadingRows = []
        let client = AddonClient.forTitleSearch()
        let permit = ServiceHealthHistory.shared.batchPermit()
        work = Task { @MainActor [weak self] in
            await ServiceHealthHistory.$batch.withValue(permit) {
                await self?.run(ticket: ticket, fetchLists: fetchLists, rowMode: rowMode, client: client)
            }
        }
    }

    private func isCurrent(_ ticket: Int) -> Bool {
        ticket == generation && !Task.isCancelled && boundViewer != nil && boundViewer == Self.currentViewer()
            && keyFingerprint == Self.currentFingerprint()
    }

    private func run(ticket: Int, fetchLists: Bool, rowMode: RowMode, client: AddonClient) async {
        guard ticket == generation, !Task.isCancelled, boundViewer != nil, boundViewer == Self.currentViewer() else { return }
        let key: String
        switch MDBListUserLists.usableKey(ApiKeys.mdblistKey()) {
        case .success(let usable):
            key = usable
        case .failure(let failure):
            keyFingerprint = nil
            revoke(failure)
            return
        }
        let fingerprint = MDBListUserLists.keyFingerprint(key)
        if fingerprint != keyFingerprint {
            if keyFingerprint != nil { saveChoices([]) }
            rows = [:]
            lists = []
            quota = nil
            publishRows()
            keyFingerprint = fingerprint
        }

        if fetchLists || lists.isEmpty {
            phase = .loading
            let health = ServiceHealthHistory.shared.begin(.mdblist)
            let result = await MDBListUserLists.fetchMyLists(key: key, transport: transport)
            guard isCurrent(ticket) else { return }
            switch result {
            case .success(let page):
                ServiceHealthHistory.shared.finish(health, page.quota?.remaining == 0 ? .quota : .responded)
                lists = page.lists
                let shown = MDBListUserLists.effectiveShown(stored: shownIDs, available: lists.map(\.id))
                // A legacy device-wide array belongs to the first viewer who verifies membership.
                if shown != shownIDs || defaults.string(forKey: MDBListUserLists.shownListsKey)?.first == "[" {
                    saveChoices(shown)
                }
                quota = page.quota
                rowFailure = nil
                phase = .loaded
            case .failure(let failure):
                ServiceHealthHistory.shared.finish(health, Self.healthOutcome(failure))
                phase = .failed(failure)
                quota = Self.spent(quota, failure)
                // A refused key or account can no longer read these lists; a busy or offline moment can.
                if failure == .invalidKey || failure == .forbidden {
                    revoke(failure)
                }
                return
            }
        }

        let shown = MDBListUserLists.effectiveShown(stored: shownIDs, available: lists.map(\.id))
        rows = rows.filter { shown.contains($0.key) }
        publishRows()
        guard rowMode != .none else { return }

        if quota?.remaining == 0 {
            rowFailure = .dailyLimit
            return
        }
        rowFailure = nil
        for id in shown {
            if rowMode == .missing, rows[id] != nil { continue }
            guard isShown(id), let list = lists.first(where: { $0.id == id }) else { continue }
            loadingRows.insert(id)
            let health = ServiceHealthHistory.shared.begin(.mdblist)
            let result = await MDBListUserLists.fetchItems(listID: id, key: key, cap: MDBListUserLists.itemCap,
                                                           transport: transport) {
                self.isCurrent(ticket) && self.isShown(id)
            }
            guard isCurrent(ticket) else { return }
            let failure: MDBListFailure?
            switch result {
            case .success(let read):
                ServiceHealthHistory.shared.finish(health, read.quota?.remaining == 0 ? .quota :
                    read.partialFailure.map(Self.healthOutcome) ?? .responded)
                quota = read.quota ?? quota
                if isShown(id), read.partialFailure == nil || rows[id] == nil {
                    let items = await ListImport.resolve(read.entries.map(Self.rawEntry), client: client)
                    guard isCurrent(ticket) else { return }
                    if isShown(id) {
                        rows[id] = items.isEmpty ? nil : Self.catalog(for: list, items: items)
                        publishRows()
                    }
                }
                failure = read.quota?.remaining == 0 ? .dailyLimit : read.partialFailure
            case .failure(let error):
                ServiceHealthHistory.shared.finish(health, Self.healthOutcome(error))
                failure = error
            }
            loadingRows.remove(id)
            guard let failure else { continue }
            let limited = failure == .dailyLimit || failure == .rateLimited
            let refused = failure == .invalidKey || failure == .forbidden
            guard limited || refused || isShown(id) else { continue }
            rowFailure = failure
            quota = Self.spent(quota, failure)
            if refused {
                revoke(failure)
                break
            }
            if limited { break }
        }
        if rowMode == .all, rowFailure == nil { lastRowsRefresh = Date() }
    }

    private nonisolated static func healthOutcome(_ failure: MDBListFailure) -> ServiceHealthHistory.Outcome {
        switch failure {
        case .dailyLimit: .quota
        case .rateLimited: .rateLimited
        case .missingKey, .invalidKey: .authRequired
        case .forbidden: .blocked
        case .network, .badResponse, .unavailable: .requestFailed
        }
    }

    private func revoke(_ failure: MDBListFailure) {
        saveChoices([])
        rows = [:]
        lists = []
        loadingRows = []
        quota = nil
        rowFailure = failure
        phase = .failed(failure)
        publishRows()
    }

    /// The daily limit means nothing is left today, whatever the last successful answer said.
    private static func spent(_ quota: MDBListQuota?, _ failure: MDBListFailure) -> MDBListQuota? {
        guard failure == .dailyLimit else { return quota }
        return MDBListQuota(limit: quota?.limit, remaining: 0, resetEpochSeconds: quota?.resetEpochSeconds)
    }

    /// Hands the rows to Home in the viewer's MDBList order.
    private func publishRows() {
        let ordered = MDBListUserLists.effectiveShown(stored: shownIDs, available: lists.map(\.id)).compactMap { rows[$0] }
        ImportedCatalogs.shared.publishMDBListLive(ordered)
    }

    private static func rawEntry(_ entry: MDBListItemEntry) -> RawListEntry {
        RawListEntry(imdbID: entry.imdbID, tmdbID: entry.tmdbID, tmdbType: entry.isSeries ? "tv" : "movie",
                     title: entry.title, year: entry.year, typeHint: entry.isSeries ? "series" : "movie")
    }

    private static func catalog(for list: MDBListUserList, items: [ImportedListItem]) -> ImportedListCatalog {
        ImportedListCatalog(id: list.rowID, title: list.name, provider: .mdblist, sourceURL: list.sourceURL,
                            items: items, addedAt: Date(), requiresConnection: true, connectionSessionID: nil)
    }
}
