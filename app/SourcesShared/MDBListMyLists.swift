import Combine
import Foundation

/// The viewer's own MDBList lists as Home rows, read with the API key they already saved for ratings.
///
/// - Rows are LIVE and memory only: their titles are never written to preferences, a backup or the account.
///   Only the choice of which lists to show is kept, as `MDBListUserLists.shownListsKey` (device-local).
/// - Nothing is fetched until the viewer picks a list, and nothing at all on a Kids profile.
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

    /// Rows are read again at most this often unless the viewer asks.
    static let refreshInterval: TimeInterval = 30 * 60

    private let transport: any MDBListTransport
    private let defaults: UserDefaults
    private var keyFingerprint: String?
    private var lastRowsRefresh: Date?
    private var work: Task<Void, Never>?
    private var generation = 0
    private var observers: Set<AnyCancellable> = []
    private var started = false
    private var rows: [Int: ImportedListCatalog] = [:]

    private enum RowMode { case none, missing, all }

    init(transport: any MDBListTransport = MDBListURLSessionTransport(), defaults: UserDefaults = .standard) {
        self.transport = transport
        self.defaults = defaults
        shownIDs = MDBListUserLists.decodeShownLists(defaults.string(forKey: MDBListUserLists.shownListsKey))
    }

    /// Begin following key and profile changes and paint the chosen rows. Safe to call more than once.
    func start() {
        guard !started else { return }
        started = true
        ApiKeys.shared.$mdblist
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in
                // `@Published` emits before the new key is stored; read it once the setter finishes.
                Task { @MainActor in self?.credentialsChanged() }
            }
            .store(in: &observers)
        ProfileStore.shared.$activeID
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in
                Task { @MainActor in self?.credentialsChanged() }
            }
            .store(in: &observers)
        if !shownIDs.isEmpty { schedule(lists: true, rows: .all, throttled: true) }
    }

    /// The picker opened: read the viewer's lists and any chosen row not yet on Home.
    func loadForPicker() { schedule(lists: true, rows: .missing, throttled: false) }

    /// The viewer asked for fresh lists and rows.
    func refreshNow() { schedule(lists: true, rows: .all, throttled: false) }

    func isShown(_ id: Int) -> Bool { shownIDs.contains(id) }

    /// Show or hide one list. Hiding drops its row at once with no request; showing reads only that list.
    func setShown(_ id: Int, _ shown: Bool) {
        guard id > 0 else { return }
        var next = shownIDs.filter { $0 != id }
        if shown { next.append(id) }
        shownIDs = next
        defaults.set(MDBListUserLists.encodeShownLists(next), forKey: MDBListUserLists.shownListsKey)
        if !shown {
            rows[id] = nil
            publishRows()
            return
        }
        schedule(lists: lists.isEmpty, rows: .missing, throttled: false)
    }

    /// How many more lists can be shown before the limit.
    var remainingSlots: Int { max(MDBListUserLists.maxShownLists - shownIDs.count, 0) }

    // MARK: - Work

    private func credentialsChanged() {
        let fingerprint = MDBListUserLists.usableKey(ApiKeys.mdblistKey()).map(MDBListUserLists.keyFingerprint)
        let current = try? fingerprint.get()
        if current != keyFingerprint || ProfileStore.activeIsKids() {
            dropEverything()
        }
        keyFingerprint = current
        schedule(lists: true, rows: .all, throttled: false)
    }

    private func dropEverything() {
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
        if throttled, let last = lastRowsRefresh, Date().timeIntervalSince(last) < Self.refreshInterval { return }
        work?.cancel()
        generation += 1
        let ticket = generation
        work = Task { @MainActor [weak self] in
            await self?.run(ticket: ticket, fetchLists: fetchLists, rowMode: rowMode)
        }
    }

    private func isCurrent(_ ticket: Int) -> Bool { ticket == generation && !Task.isCancelled }

    private func run(ticket: Int, fetchLists: Bool, rowMode: RowMode) async {
        if ProfileStore.activeIsKids() {
            rows = [:]
            publishRows()
            phase = .kids
            return
        }
        let key: String
        switch MDBListUserLists.usableKey(ApiKeys.mdblistKey()) {
        case .success(let usable):
            key = usable
        case .failure(let failure):
            keyFingerprint = nil
            rows = [:]
            lists = []
            quota = nil
            publishRows()
            phase = .failed(failure)
            return
        }
        let fingerprint = MDBListUserLists.keyFingerprint(key)
        if fingerprint != keyFingerprint {
            rows = [:]
            lists = []
            quota = nil
            publishRows()
            keyFingerprint = fingerprint
        }

        if fetchLists || lists.isEmpty {
            phase = .loading
            let result = await MDBListUserLists.fetchMyLists(key: key, transport: transport)
            guard isCurrent(ticket) else { return }
            switch result {
            case .success(let page):
                lists = page.lists
                quota = page.quota ?? quota
                phase = .loaded
            case .failure(let failure):
                phase = .failed(failure)
                quota = Self.spent(quota, failure)
                // A refused key or account can no longer read these lists; a busy or offline moment can.
                if failure == .invalidKey || failure == .forbidden {
                    rows = [:]
                    publishRows()
                }
                return
            }
        }

        let shown = MDBListUserLists.effectiveShown(stored: shownIDs, available: lists.map(\.id))
        rows = rows.filter { shown.contains($0.key) }
        publishRows()
        guard rowMode != .none else { return }

        rowFailure = nil
        rowLoop: for id in shown {
            if rowMode == .missing, rows[id] != nil { continue }
            guard let list = lists.first(where: { $0.id == id }) else { continue }
            loadingRows.insert(id)
            let result = await MDBListUserLists.fetchItems(listID: id, key: key, cap: MDBListUserLists.itemCap,
                                                           transport: transport)
            guard isCurrent(ticket) else { loadingRows.remove(id); return }
            switch result {
            case .success(let read):
                quota = read.quota ?? quota
                let items = await ListImport.resolve(read.entries.map(Self.rawEntry))
                guard isCurrent(ticket) else { loadingRows.remove(id); return }
                rows[id] = items.isEmpty ? nil : Self.catalog(for: list, items: items)
                loadingRows.remove(id)
                publishRows()
            case .failure(let failure):
                loadingRows.remove(id)
                rowFailure = failure
                quota = Self.spent(quota, failure)
                // Out of requests or no longer allowed: stop here and keep the rows already on Home.
                if failure == .dailyLimit || failure == .rateLimited || failure == .invalidKey { break rowLoop }
            }
        }
        if rowMode == .all, rowFailure == nil { lastRowsRefresh = Date() }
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
