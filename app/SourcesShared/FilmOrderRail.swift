import SwiftUI

/// A viewing choice for this profile's session. No watch or library entry is created by browsing.
@MainActor
final class FilmOrderChoice: ObservableObject {
    static let shared = FilmOrderChoice()
    @Published private var releaseViewers = Set<UUID>()

    func release(for viewer: UUID) -> Bool { releaseViewers.contains(viewer) }

    func select(release: Bool, viewer: UUID) {
        guard ProfileStore.shared.activeID == viewer, PlayerBrowseMenu.viewerReady else { return }
        if release { releaseViewers.insert(viewer) } else { releaseViewers.remove(viewer) }
    }
}

struct FilmOrderRail: View {
    let match: FilmWatchOrders.Match
    let viewer: UUID
    @ObservedObject private var choice = FilmOrderChoice.shared
    @ObservedObject private var watched = WatchedIndex.shared

    #if os(tvOS)
    private let edge = Theme.Space.screenEdge
    private let spacing = Theme.Space.lg
    #else
    private let edge = Theme.Space.md
    private let spacing = Theme.Space.sm
    #endif

    var body: some View {
        let release = choice.release(for: viewer)
        let films = match.films(release: release)
        let position = (films.firstIndex(of: match.current) ?? 0) + 1
        let completed = match.completed(watched.filmMarks(for: viewer))
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                Text(verbatim: match.name).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Text("Film \(position) of \(films.count) · \(completed.count) watched").font(.subheadline)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Theme.Space.sm) { modes(release) }
                    VStack(alignment: .leading, spacing: Theme.Space.sm) { modes(release) }
                }
                DownloadTripLink(list: .collection(films.map(DownloadTripList.Film.init)))
            }
            .padding(.horizontal, edge)
            ScrollViewReader { reader in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: spacing) {
                        ForEach(films, id: \.imdb) { film in
                            VStack(alignment: .leading, spacing: 6) {
                                card(film)
                                HStack(spacing: 6) {
                                    if completed.contains(film.imdb) {
                                        Image(systemName: "checkmark.circle.fill").accessibilityLabel("Watched")
                                    }
                                    if match.current == film { Text("This film").bold() }
                                    Text(verbatim: String(film.year))
                                }
                                .font(.caption)
                                .foregroundStyle(match.current == film ? Theme.Palette.accent : Theme.Palette.textPrimary)
                            }
                            .id(film.imdb)
                        }
                    }
                    .padding(.horizontal, edge)
                    .padding(.vertical, spacing)
                }
                .id(release)
                .onAppear { reader.scrollTo(match.current.imdb, anchor: .center) }
            }
        }
        .id(match.current.imdb)
    }

    @ViewBuilder private func modes(_ release: Bool) -> some View {
        Button("Story order") { choice.select(release: false, viewer: viewer) }
            .buttonStyle(ChipButtonStyle(selected: !release))
            .accessibilityAddTraits(release ? [] : .isSelected)
        Button("Release order") { choice.select(release: true, viewer: viewer) }
            .buttonStyle(ChipButtonStyle(selected: release))
            .accessibilityAddTraits(release ? .isSelected : [])
    }

    @ViewBuilder private func card(_ film: FilmWatchOrders.Film) -> some View {
        #if os(tvOS)
        PosterCard(title: film.title, poster: film.poster, type: "movie", id: film.imdb)
        #else
        NavigationLink {
            iOSDetailView(id: film.imdb, type: "movie", title: film.title)
        } label: {
            PosterCardiOS(id: film.imdb, type: "movie", name: film.title,
                          poster: film.poster, progress: 0)
        }
        .buttonStyle(.plain)
        #endif
    }
}
