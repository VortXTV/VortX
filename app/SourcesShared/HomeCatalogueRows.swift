import Combine
import SwiftUI

/// Keep gestures bound to the viewer who opened the editor. The storage key survives a
/// relaunch, whereas the captured target also fences an account or profile round trip.
@MainActor final class HomeCatalogueStore: ObservableObject {
    struct Owner: Identifiable, Equatable {
        let id: UUID
        let target: PlaybackMutationTarget
        let key: String
        static let watchingSuffix = ".continue.v1"
        var watchingKey: String { key + Self.watchingSuffix }
    }
    static let shared = HomeCatalogueStore()
    @Published private(set) var revision = UUID()
    @Published private var position: (owner: Owner, window: HomeCatalogueWindow)?
    let editorClosed = PassthroughSubject<Owner, Never>()
    private var cached: (key: String, layout: HomeCatalogueLayout)?
    private var publication: AnyCancellable?
    private var historyPublication: AnyCancellable?
    @Published private(set) var watchRevision: UInt64 = 0
    @Published private(set) var releaseRevision: UInt64 = 0

    private init() {
        historyPublication = CoreBridge.shared.homeHistoryPublished.sink { [weak self] target in
            guard let self, let cached = self.cached, cached.layout.watching.requiresHistory,
                  let owner = self.owner, owner.key == cached.key, owner.target == target else { return }
            self.watchRevision &+= 1
        }
        // ProfileStore publishes in willSet, before the acknowledged viewer becomes readable.
        publication = CoreBridge.shared.homeProfilePublished.receive(on: DispatchQueue.main)
            .sink { [weak self] target in
                guard target.stillOwnsCurrentContext(core: .shared) else { return }
                self?.objectWillChange.send()
            }
    }

    var owner: Owner? { ProfileStore.shared.needsPicker ? nil : planningOwner }

    // The acknowledged viewer's board may be installed before the picker dismisses.
    // Only a plan identity is available here. The editor, layout and rows remain gated.
    var planningOwner: Owner? {
        let profiles = ProfileStore.shared
        guard let profile = profiles.active, !profile.isKids,
              !ProfileStore.activeIsKids() else { return nil }
        let target = PlaybackMutationTarget.capture(core: .shared)
        guard case let .native(binding?) = target, binding.profileID == profile.id,
              target.stillOwnsCurrentContext(core: .shared) else { return nil }
        let key = HomeCatalogueLayout.storageKey(account: binding.credential.namespace, profile: profile.id)
        return .init(id: binding.sessionGeneration, target: target, key: key)
    }

    var window: HomeCatalogueWindow {
        guard let position, owner == position.owner else { return .init() }
        return position.window
    }

    func show(_ next: HomeCatalogueWindow, replacing previous: HomeCatalogueWindow,
              for original: Owner, revision originalRevision: UUID) {
        guard !Task.isCancelled, owner == original, revision == originalRevision,
              window == previous, next != previous else { return }
        position = (original, next)
        CoreBridge.shared.refreshHomeCatalogueDemand()
    }

    var layout: HomeCatalogueLayout {
        guard let owner else { return .init() }
        if let cached, cached.key == owner.key { return cached.layout }
        let document = UserDefaults.standard.data(forKey: owner.key).flatMap(HomeCatalogueLayout.read) ?? .init()
        cached = (owner.key, document)
        return document
    }

    func purge(account: String, profileID: UUID) {
        let key = HomeCatalogueLayout.storageKey(account: account, profile: profileID)
        UserDefaults.standard.removeObject(forKey: key)
        UserDefaults.standard.removeObject(forKey: key + Owner.watchingSuffix)
        if position?.owner.key == key { position = nil }
        if cached?.key == key {
            cached = nil
            revision = UUID()
        }
    }

    func save(_ layout: HomeCatalogueLayout, for original: Owner, retainingWindow: Bool = false) -> Bool {
        guard owner == original else { return false }
        var previous = self.layout
        let watchChanged = previous.watching != layout.watching
        previous.watching = layout.watching
        let releasesChanged = previous.releaseSources != layout.releaseSources
        previous.releaseSources = layout.releaseSources
        guard layout.persist(in: .standard, key: original.key, current: { owner == original }) else { return false }
        cached = (original.key, layout)
        // A retained card must stay retired after toggling off and on, even if playback
        // changed while the reader was off. Keep the open folder and Top Shelf intact.
        if watchChanged { watchRevision &+= 1 }
        if releasesChanged { releaseRevision &+= 1 }
        if previous == layout { return true }
        if !retainingWindow { position = nil }
        revision = UUID()
        CoreBridge.shared.refreshHomeCatalogueDemand()
        #if os(tvOS)
        TopShelfSnapshotWriter.publishCurrent()
        #endif
        return true
    }
}

struct HomeCatalogueVisibility: Equatable {
    let revision: UUID
    let owner: UUID?
    let expanded: String?
    let railHidden: Bool
    let hidden: Set<String>
}

/// Keep the actual engine rows and their page generations intact. Only their presentation changes.
struct HomeCataloguePresentation {
    let groups: [HomeCatalogueLayout.Group]
    let rows: [String: CoreBoardRow]
    let genres: [String: HomeCatalogueLayout.Genre]
    let folders: [String: String]
    let customised: Bool
    let demand: HomeCatalogueDemand?

    init(board: [CoreBoardRow], layout: HomeCatalogueLayout, hidden: Set<String>,
         demand: HomeCatalogueDemand? = nil) {
        var ids: [String] = []
        var rows: [String: CoreBoardRow] = [:]
        self.demand = demand
        genres = layout.genres
        let customised = demand != nil || layout.customisesCatalogues
        for row in board where !hidden.contains(row.id) {
            let id = HomeCatalogueLayout.catalogue(row.id)
            guard rows[id] == nil else { continue }
            ids.append(id)
            if genres[id] == nil { rows[id] = row }
        }
        self.rows = rows
        self.customised = customised
        folders = Dictionary(uniqueKeysWithValues: layout.folders.map { ($0.id, $0.title) })
        groups = demand?.groups ?? (customised ? layout.groups(ids) : ids.map { .init(id: $0, children: []) })
    }

    /// If a refresh removed the last member, there is no longer a focusable header to restore.
    func collapse(_ expanded: inout String?) -> String? {
        defer { expanded = nil }
        guard let id = expanded, folders[id] != nil, groups.contains(where: { $0.id == id }) else { return nil }
        return id
    }

    func visibleRows(expanded: String?) -> [CoreBoardRow] {
        groups.flatMap { group -> [CoreBoardRow] in
            if let row = rows[group.id] { return [row] }
            return group.id == expanded ? group.children.compactMap { rows[$0] } : []
        }
    }

    #if os(macOS)
    static func genreRail(_ row: String) -> String { "\u{1F}genre:" + row }

    /// Keep the keyboard in display order without admitting filtered titles to the
    /// ordinary board or the hero's artwork and metadata lookups.
    func keyboardRails(expanded: String?, genreIDs: [String: [String]],
                       boardLabel: (CoreBoardRow) -> String = { $0.title },
                       boardIDs: (CoreBoardRow) -> [String]) -> [(title: String, ids: [String])] {
        var rails: [(String, [String])] = []
        for group in groups {
            for id in group.id == expanded ? group.children : [group.id] {
                if genres[id] != nil {
                    if let ids = genreIDs[id], !ids.isEmpty { rails.append((Self.genreRail(id), ids)) }
                } else if let row = rows[id] {
                    let ids = boardIDs(row)
                    if !ids.isEmpty { rails.append((boardLabel(row), ids)) }
                }
            }
        }
        return rails
    }
    #endif
}

/// Inline disclosure keeps real poster navigation, retry controls, wall layout and scroll position.
/// The same folder button remains mounted through expansion and receives focus again on Menu.
struct HomeCatalogueRows<Content: View>: View {
    let presentation: HomeCataloguePresentation
    let isActive: Bool
    let watchHistory: HomeWatchHistory
    let watchRequest: HomeWatchRequest?
    let onRelease: (HomeSurpriseRoute) -> Void
    @ViewBuilder let content: (CoreBoardRow) -> Content
    @State private var releasePages: [String: HomeReleasePage] = [:]
    @FocusState private var focused: String?
    @ObservedObject private var store = HomeCatalogueStore.shared
    private var expanded: String? { store.window.expanded }

    var body: some View {
        let original = store.owner
        let revision = store.revision
        let window = presentation.demand?.window ?? store.window
        if let original, !store.layout.releaseSources.isEmpty {
            HomeReleaseRail(owner: original, presentation: presentation, history: watchHistory,
                            watchRequest: watchRequest, filtered: releasePages, onOpen: onRelease)
                .id(original.id).id(original.key).id(store.releaseRevision)
        }
        ForEach(presentation.groups) { group in
            if let title = presentation.folders[group.id], let original {
                folder(group, title: title, window: window, original: original, revision: revision)
                if expanded == group.id {
                    ForEach(group.children, id: \.self) { id in
                        catalogue(id, owner: original, revision: revision)
                    }
                    if let demand = presentation.demand, demand.hasMoreChildren {
                        more(demand, folder: group.id, original: original, revision: revision)
                    }
                }
            } else {
                catalogue(group.id, owner: original, revision: revision)
            }
        }
        .onPreferenceChange(HomeReleasePages.self) { releasePages = $0 }
        #if os(tvOS)
        .onExitCommand(perform: exitAction(window, original: original, revision: revision))
        #endif
        if let demand = presentation.demand, let original {
            if demand.hasMore {
                more(demand, folder: nil, original: original, revision: revision)
            } else if demand.busy && !demand.hasMoreChildren {
                ProgressView().accessibilityLabel("Loading catalogues")
            }
        }
    }

    @ViewBuilder private func catalogue(_ id: String, owner: HomeCatalogueStore.Owner?, revision: UUID) -> some View {
        if let filter = presentation.genres[id], let owner {
            HomeGenreView(row: id, filter: filter, owner: owner, revision: revision, isActive: isActive)
                .id(revision).id(owner.id).id(owner.key)
        } else if let row = presentation.rows[id] {
            content(row)
        }
    }

    @ViewBuilder private func more(_ demand: HomeCatalogueDemand, folder: String?,
                                   original: HomeCatalogueStore.Owner, revision: UUID) -> some View {
        if demand.busy {
            ProgressView().accessibilityLabel("Loading catalogues")
        } else {
            // Keep an explicit, focusable fallback for empty or unusually short batches.
            // Automatically paging these on appearance could drain the entire board at launch.
            let advance = {
                var next = demand.window
                next.advance(folder: folder)
                store.show(next, replacing: demand.window, for: original, revision: revision)
            }
            Button("Load more catalogues", action: advance)
                .buttonStyle(ChipButtonStyle())
                .padding(.horizontal, Theme.Space.screenInset)
                .onAppear {
                    // Raw catalogue counts can overstate the visible page after hiding finished cards.
                    guard store.layout.watching.allowsAutomaticCatalogueBatches else { return }
                    if folder == nil ? demand.autoAdvance : demand.autoAdvanceChildren { advance() }
                }
        }
    }

    private func folder(_ group: HomeCatalogueLayout.Group, title: String, window: HomeCatalogueWindow,
                        original: HomeCatalogueStore.Owner, revision: UUID) -> some View {
        let isOpen = expanded == group.id
        let count = isOpen ? presentation.demand?.expandedCount ?? group.children.count : group.children.count
        return Button {
            if isOpen { collapse(window, original: original, revision: revision) }
            else {
                var next = window
                next.open(group.id)
                store.show(next, replacing: window, for: original, revision: revision)
            }
        } label: {
            HStack(spacing: Theme.Space.md) {
                Image(systemName: isOpen ? "folder.fill" : "folder")
                    .foregroundStyle(Theme.Palette.accent)
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    Text(title).font(Theme.Typography.cardTitle)
                    Text("\(count) catalogues").font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textSecondary)
                }
                Spacer()
                Image(systemName: isOpen ? "chevron.up" : "chevron.down")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Theme.Space.md)
            .vortxSettingsCard()
        }
        .buttonStyle(RowFocusStyle())
        .focused($focused, equals: group.id)
        .accessibilityLabel(Text(title))
        .accessibilityValue(isOpen ? Text("Expanded") : Text("Collapsed"))
        .accessibilityHint(isOpen ? Text("Collapse catalogues") : Text("Show catalogues"))
        .padding(.horizontal, Theme.Space.screenInset)
    }

    #if os(tvOS)
    private func exitAction(_ window: HomeCatalogueWindow, original: HomeCatalogueStore.Owner?,
                            revision: UUID) -> (() -> Void)? {
        guard let original, let id = window.expanded, presentation.folders[id] != nil,
              presentation.groups.contains(where: { $0.id == id }) else { return nil }
        return { collapse(window, original: original, revision: revision) }
    }
    #endif

    private func collapse(_ window: HomeCatalogueWindow, original: HomeCatalogueStore.Owner, revision: UUID) {
        var next = window
        var folder = window.expanded
        focused = presentation.collapse(&folder)
        next.open(nil)
        store.show(next, replacing: window, for: original, revision: revision)
    }
}
