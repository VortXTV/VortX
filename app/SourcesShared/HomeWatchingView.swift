import SwiftUI

extension CoreCWItem: HomeWatchCard {}
extension CoreMeta: HomeWatchCard {}
extension MetaPreview: HomeWatchCard {}
extension ImportedListItem: HomeWatchCard {}
extension TraktNextEpisodeTarget: HomeWatchCard {
    var id: String { metaID }
}
#if !os(tvOS)
extension RailItem: HomeWatchCard {}
#endif

@MainActor struct HomeWatchRequest: Equatable {
    let owner: HomeCatalogueStore.Owner
    let revision: UInt64
    let options: HomeWatchOptions
}

@MainActor extension HomeCatalogueStore {
    var watchRequest: HomeWatchRequest? {
        let options = layout.watching
        guard options.requiresHistory, let owner else { return nil }
        return .init(owner: owner, revision: watchRevision, options: options)
    }
}

/// One local snapshot for the whole Home, held only while its original viewer and
/// publication are current. Never consult a previous profile or a remote watch service.
@MainActor struct HomeWatchSnapshot {
    let request: HomeWatchRequest
    private let history: HomeWatchHistory

    var current: HomeWatchHistory {
        request == HomeCatalogueStore.shared.watchRequest ? history : .init()
    }

    static func load(_ request: HomeWatchRequest) async -> Self? {
        guard !Task.isCancelled, request == HomeCatalogueStore.shared.watchRequest,
              let playback = CoreBridge.shared.nativePlaybackSnapshot(),
              request == HomeCatalogueStore.shared.watchRequest else { return nil }
        let options = request.options
        let result = await withTaskGroup(of: HomeWatchHistory.self) { group in
            group.addTask(priority: .utility) {
                HomeWatchHistory.read(playback, options: options, now: UInt64(max(0, Date().timeIntervalSince1970)))
            }
            return await group.next()
        }
        guard let result, !Task.isCancelled, request == HomeCatalogueStore.shared.watchRequest else { return nil }
        return Self(request: request, history: result)
    }
}

@MainActor extension HomeWatchSnapshot {
    func presentation(for selection: HomeContinueWatchingSelection.Snapshot) -> HomeWatchHistory {
        let result = current
        guard selection.selection.source.isPrivate, selection.intent.isCurrent() else { return result }
        return result.protecting(selection.selection.items)
            .protecting(selection.nextEpisodes.filter(TraktNextEpisodeHomeRow.permitsOpening).map(\.target),
                        spellings: { $0.titleSpellings })
    }

    /// Share the existing profile-checked Home detail destination. No hero, metadata or
    /// artwork lookup runs merely because a private history card appears or receives focus.
    func detail(for card: some HomeWatchCard) -> HomeSurpriseRoute? {
        guard request == HomeCatalogueStore.shared.watchRequest else { return nil }
        let selection = HomeContinueWatchingSelection.current(core: .shared, profiles: .shared)
        guard let item = presentation(for: selection).recent.first(where: { $0.type == card.type && $0.id == card.id }),
              let access = RandomPickUIAccess.capture(profiles: .shared, core: .shared),
              request == HomeCatalogueStore.shared.watchRequest else { return nil }
        let preview = MetaPreview(id: item.id, type: item.type, name: item.name,
                                  poster: nil, posterShape: nil, popularity: nil)
        return .init(item: HomeSurpriseItem(preview), access: access)
    }
}

extension HomeWatchHistory {
    @MainActor func interestRows(_ rows: [ForYouRowsModel.Row]) -> [ForYouRowsModel.Row] {
        guard hidesCards else { return rows }
        return rows.compactMap { row in
            let cards = visible(row.items)
            guard !cards.isEmpty else { return nil }
            return .init(id: row.id, eyebrow: row.eyebrow, title: row.title, items: cards)
        }
    }
}

extension View {
    @MainActor func homeWatchReading(_ request: HomeWatchRequest?, into snapshot: Binding<HomeWatchSnapshot?>) -> some View {
        task(id: request) {
            guard !Task.isCancelled else { return }
            guard let request else {
                if snapshot.wrappedValue != nil { snapshot.wrappedValue = nil }
                return
            }
            let next = await HomeWatchSnapshot.load(request)
            guard !Task.isCancelled, request == HomeCatalogueStore.shared.watchRequest else { return }
            snapshot.wrappedValue = next
        }
    }
}

/// A hidden trailing page needs an explicit next step. Never auto-drain a catalogue
/// as successive pages are filtered. The original row retains its exact page generation.
struct HomeWatchPageControl: View {
    let row: CoreBoardRow
    let lastBoardRow: Bool
    let owner: HomeCatalogueStore.Owner?
    private var core: CoreBridge { .shared }

    var body: some View {
        if let owner, owner == HomeCatalogueStore.shared.owner {
            if core.canLoadHomeWatchPage(row) {
                Button {
                    guard owner == HomeCatalogueStore.shared.owner else { return }
                    core.loadBoardRowNextPage(row)
                } label: {
                    Label("Load more from \(row.title)", systemImage: "plus.circle")
                }
                .buttonStyle(ChipButtonStyle())
                .padding(.horizontal, Theme.Space.screenInset)
            }
            if lastBoardRow && core.boardHasNextPage {
                Button("Load more catalogues") {
                    guard owner == HomeCatalogueStore.shared.owner else { return }
                    core.loadBoardNextPage()
                }
                .buttonStyle(ChipButtonStyle())
                .padding(.horizontal, Theme.Space.screenInset)
            }
        }
    }
}
