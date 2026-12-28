import Combine
import SwiftUI

private struct SeriesMixStartKey: EnvironmentKey {
    static let defaultValue: SeriesMixStart? = nil
}

extension EnvironmentValues {
    var seriesMixStart: SeriesMixStart? {
        get { self[SeriesMixStartKey.self] }
        set { self[SeriesMixStartKey.self] = newValue }
    }
}

/// One Library visit. A preview can read metadata, but only its Play action can create a playback intent.
@MainActor
private final class SeriesMixSession: ObservableObject {
    struct Preview: Identifiable {
        let id = UUID()
        let mix: SeriesMix
        let show: SeriesMix.Show
        let title: String
        let meta: CoreMetaItem
        let video: CoreVideo
        let access: RandomPickUIAccess
    }

    struct Route {
        let episode: Preview
        let intent: RandomPickPlayIntent
        let start: SeriesMixStart
        let orderedEpisodes: [CoreVideo]
    }

    @Published private(set) var book: SeriesMixBook? = .init()
    @Published private(set) var library: [SeriesMix.LibraryShow] = []
    @Published private(set) var loading: UUID?
    @Published private(set) var preview: Preview?
    @Published private(set) var route: Route?
    @Published var message: String?

    private let profiles = ProfileStore.shared
    private let core = CoreBridge.shared
    private let gate = FullscreenPlaybackGate.shared
    private let visit = ProfileStore.shared.editableBadgeVisit
    private let access = RandomPickUIAccess.capture(profiles: .shared, core: .shared)
    private var lookup: Task<Void, Never>?
    private var request: UUID?
    private var ownsMetadata: (@MainActor () -> Bool)?
    private var playing: UUID?

    var current: Bool {
        guard let visit, let access, profiles.editableBadgeVisit == visit,
              !ProfileStore.activeIsKids(), !VortXSyncManager.shared.accountReconnectRequired else { return false }
        return access.isNavigationCurrent(profiles: profiles, core: core)
            && access.target.stillOwnsCurrentContext(core: core)
    }

    var canStart: Bool {
        current && !gate.playerActive && !core.playerActive
            && PlaybackTitleQueue.shared.route == nil && PlaybackTitleQueue.shared.editorID == nil
    }

    private var saved: [SeriesMix.LibraryShow] {
        guard current else { return [] }
        let rows = core.usesNativeProfileState || profiles.activeUsesEngineHistory
            ? (core.library?.catalog ?? []) : profiles.libraryItems
        return SeriesMix.library(rows)
    }

    func open() {
        guard current, let visit else { return }
        book = SeriesMixBook.load(viewer: visit.viewer.key)
        refreshLibrary()
    }

    func refreshLibrary() {
        let next = saved
        if library != next {
            cancelPreview()
            library = next
        }
    }

    private func persist(_ updated: SeriesMixBook) -> Bool {
        guard let visit, let book, updated.persist(replacing: book, viewer: visit.viewer.key,
                                                   current: { self.current }) else {
            message = String(localized: "Couldn’t save your mixes. Reopen Series Mixes and try again.")
            return false
        }
        self.book = updated
        return true
    }

    func edit(_ original: SeriesMix?, replacement: SeriesMix?) -> Bool {
        guard current, var updated = book,
              original.map({ updated.mixes.contains($0) }) != false else { return false }
        if let replacement {
            guard updated.save(replacement, available: Set(saved.map(\.id))) else {
                message = String(localized: "Check the mix name and select 2 to 20 saved shows.")
                return false
            }
        } else if let original {
            updated.remove(original.id)
        } else { return false }
        return persist(updated)
    }

    func suspend() {
        cancelPreview()
        // An already admitted player keeps its session. A pending source cannot start in the background.
        route?.intent.revoke()
        route?.start.cancelUnlessPresented()
    }

    func cancelPreview() {
        request = nil
        lookup?.cancel()
        lookup = nil
        loading = nil
        preview = nil
        let owns = ownsMetadata
        ownsMetadata = nil
        if current, !gate.playerActive, !core.playerActive, owns?() == true { core.unloadMeta() }
    }

    func queueRound(_ mix: SeriesMix) {
        let queue = PlaybackTitleQueue.shared
        guard canStart, queue.canEditQueue, let target = queue.capturePlaylistImportTarget(),
              queue.playlistSnapshot(for: target)?.candidates.isEmpty == true else {
            message = String(localized: "Finish or clear the playback queue before adding a mix.")
            return
        }
        choose(mix, queueTarget: target)
    }

    func choose(_ mix: SeriesMix, after previous: String? = nil,
                queueTarget: PlaybackTitleQueue.PlaylistImportTarget? = nil) {
        guard canStart, route == nil, book?.mixes.contains(mix) == true,
              let access = RandomPickUIAccess.capture(profiles: profiles, core: core) else { return }
        cancelPreview()
        refreshLibrary()
        let shows = mix.rotation(available: Set(library.map(\.id)), after: previous)
        guard !shows.isEmpty else {
            message = String(localized: "This mix needs at least two shows still in your Library.")
            return
        }
        let id = UUID()
        request = id
        loading = mix.id
        lookup = Task { [weak self] in
            await self?.resolve(mix, shows: shows, access: access, requestID: id, queueTarget: queueTarget)
        }
    }

    private func resolve(_ mix: SeriesMix, shows: [SeriesMix.Show], access: RandomPickUIAccess,
                         requestID: UUID, queueTarget: PlaybackTitleQueue.PlaylistImportTarget?) async {
        let deadline = ContinuousClock.now + .seconds(queueTarget == nil ? 16 : 45)
        var round: [PlaybackTitleQueuePolicy.Candidate] = []
        func valid() -> Bool {
            !Task.isCancelled && request == requestID && canStart
                && access.isCurrent(profiles: profiles, core: core)
        }
        for show in shows {
            guard valid(), ContinuousClock.now < deadline, ownsMetadata?() != false,
                  let title = saved.first(where: { $0.id == show.id })?.name,
                  let owns = core.beginSeriesMixPreview(id: show.id) else { break }
            ownsMetadata = owns
            let inventory = await core.awaitCWLaunchEpisodes(for: show.id,
                deadline: min(deadline, .now + .seconds(4)), isCurrent: { valid() && owns() },
                sourceReady: { self.core.metaDetails?.appleCWTerminalFullMeta(for: show.id) != nil })
            guard valid(), owns(), let inventory else { break }
            guard !inventory.isEmpty, inventory.count <= SeriesMix.episodeLimit,
                  let details = core.metaDetails, details.selected?.streamPath == nil, details.selected?.liveProvider == nil,
                  let meta = details.appleCWTerminalFullMeta(for: show.id), meta.type == "series",
                  meta.behaviorHints?.hasScheduledVideos != true, meta.videos == inventory else { continue }
            let watched = show.mode == .unwatched ? watchedIDs(details, meta: meta) : []
            let defaultID = meta.behaviorHints?.defaultVideoId
            let draw = Task.detached(priority: .userInitiated) {
                var generator = SystemRandomNumberGenerator()
                return show.pick(videos: inventory, watched: watched, now: Date(),
                                 defaultVideoID: defaultID, using: &generator)
            }
            let result = await withTaskCancellationHandler { await draw.value } onCancel: { draw.cancel() }
            guard valid(), owns(), ContinuousClock.now < deadline else { break }
            guard let video = result, let current = core.metaDetails,
                  current.appleCWLaunchEpisodes(for: show.id) == inventory,
                  let latest = current.appleCWTerminalFullMeta(for: show.id), latest.behaviorHints == meta.behaviorHints,
                  show.mode != .unwatched || !watchedIDs(current, meta: latest).contains(video.id) else { continue }
            if queueTarget != nil {
                guard let entry = show.candidate(title: title, video: video) else { break }
                round.append(entry)
                continue
            }
            loading = nil
            lookup = nil
            preview = Preview(mix: mix, show: show, title: title, meta: meta, video: video, access: access)
            return
        }
        guard request == requestID else { return }
        if let queueTarget {
            let queue = PlaybackTitleQueue.shared
            let empty = queue.playlistSnapshot(for: queueTarget)?.candidates.isEmpty == true
            guard valid(), ownsMetadata?() == true, let visit,
                  SeriesMixBook.load(viewer: visit.viewer.key) == book, round.count == shows.count,
                  mix.admitsRound(round, available: Set(saved.map(\.id)), emptyQueue: empty),
                  queue.appendCandidates(round, target: queueTarget) else {
                cancelPreview()
                if current { message = String(localized: "Couldn’t queue a full round. Check that each show has an eligible episode and the queue is empty.") }
                return
            }
            cancelPreview()
            if current, canStart { queue.showEditor() }
            return
        }
        cancelPreview()
        if current {
            message = String(localized: "No eligible episode was found. Check your saved shows and available episodes, then try again.")
        }
    }

    private func watchedIDs(_ details: CoreMetaDetails, meta: CoreMetaItem) -> Set<String> {
        let local: Set<String>
        if core.usesNativeProfileState { local = Set(details.watchedVideoIds ?? []) }
        else if profiles.activeUsesEngineHistory { local = core.effectiveWatchedVideoIDs(for: details) }
        else { local = profiles.watchedVideoIds(forMeta: meta.id) }
        return local.union(TraktEpisodeShadow.watchedVideoIDs(showIdentity: meta.id, videos: meta.videos ?? []))
    }

    private func accepts(_ pick: Preview, forPlay: Bool = false) -> Bool {
        guard preview?.id == pick.id, canStart, ownsMetadata?() == true,
              pick.access.isCurrent(profiles: profiles, core: core),
              saved.contains(.init(id: pick.show.id, name: pick.title)),
              let details = core.metaDetails,
              forPlay ? details.seriesMixPlayReady(showID: pick.show.id, video: pick.video)
                      : details.selected?.streamPath == nil && details.selected?.liveProvider == nil,
              details.appleCWLaunchEpisodes(for: pick.show.id) == pick.meta.videos,
              let meta = details.appleCWTerminalFullMeta(for: pick.show.id), meta.behaviorHints == pick.meta.behaviorHints,
              RandomPickPolicy.EpisodeSource(meta) == RandomPickPolicy.EpisodeSource(pick.meta),
              ReleaseAgenda.episodeHasAired(pick.video.released) else { return false }
        return pick.show.mode != .unwatched || !watchedIDs(details, meta: meta).contains(pick.video.id)
    }

    private func stillSaved(_ pick: Preview) -> Bool {
        guard let book, let visit, book.mixes.contains(pick.mix),
              SeriesMixBook.load(viewer: visit.viewer.key) == book else { return false }
        return pick.mix.rotation(available: Set(saved.map(\.id))).contains(pick.show)
    }

    func play(_ pick: Preview) {
        guard !Task.isCancelled, preview?.id == pick.id, loading == nil else { return }
        guard accepts(pick), stillSaved(pick),
              let owns = core.beginSeriesMixPlay(id: pick.show.id, videoID: pick.video.id) else {
            stalePreview()
            return
        }
        request = pick.id
        ownsMetadata = owns
        loading = pick.mix.id
        lookup = Task { [weak self] in await self?.openEpisode(pick, owns: owns) }
    }

    /// A stream request clears the metadata-only preview synchronously. Bind only after the new
    /// owner's terminal episode frame arrives, before handing it to the normal source resolver.
    private func openEpisode(_ pick: Preview, owns: @escaping @MainActor () -> Bool) async {
        let episodes = await core.awaitCWLaunchEpisodes(for: pick.show.id, deadline: .now + .seconds(8),
            isCurrent: { !Task.isCancelled && self.request == pick.id && owns() && self.canStart
                && pick.access.isCurrent(profiles: self.profiles, core: self.core) },
            sourceReady: { self.core.metaDetails?.seriesMixPlayReady(showID: pick.show.id, video: pick.video) == true })
        guard request == pick.id else { return }
        guard !Task.isCancelled, owns(), episodes == pick.meta.videos,
              accepts(pick, forPlay: true), stillSaved(pick) else {
            stalePreview()
            return
        }
        playing = pick.id
        let intent = RandomPickPlayIntent(ticketID: pick.id, access: pick.access) { [weak self] in
            guard let self, self.playing == pick.id, self.canStart, owns(),
                  self.core.metaDetails?.seriesMixSelected(showID: pick.show.id, videoID: pick.video.id) == true
            else { return false }
            return self.library.contains(.init(id: pick.show.id, name: pick.title))
        }
        guard intent.bind(meta: pick.meta, video: pick.video, core: core, profiles: profiles) else {
            intent.revoke()
            playing = nil
            stalePreview()
            return
        }
        // Transfer the resident inventory to the normal episode page without unloading it.
        lookup = nil
        ownsMetadata = nil
        cancelPreview()
        let start = SeriesMixStart(ticketID: pick.id, showID: pick.show.id, video: pick.video) { [weak self] in
            self?.acceptedStart(pick)
        }
        route = Route(episode: pick, intent: intent, start: start,
                      orderedEpisodes: (pick.meta.videos ?? []).orderedBySeasonEpisode)
    }

    private func acceptedStart(_ pick: Preview) {
        guard current, playing == pick.id, route?.episode.id == pick.id,
              pick.access.isNavigationCurrent(profiles: profiles, core: core), let visit, var updated = book,
              SeriesMixBook.load(viewer: visit.viewer.key) == updated else { return }
        let rows = saved
        guard rows.contains(.init(id: pick.show.id, name: pick.title)),
              updated.advance(pick.mix, show: pick.show, video: pick.video,
                              available: Set(rows.map(\.id))) else { return }
        _ = persist(updated)
    }

    private func stalePreview() {
        cancelPreview()
        message = String(localized: "This preview changed. Choose another episode.")
    }

    func closeRoute(_ expected: UUID?) {
        guard playing == expected else { return }
        playing = nil
        route?.start.revoke()
        route?.intent.revoke()
        route = nil
    }
}

@MainActor
struct SeriesMixLibraryView: View {
    @StateObject private var session = SeriesMixSession()
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var sync = VortXSyncManager.shared
    @ObservedObject private var gate = FullscreenPlaybackGate.shared
    @ObservedObject private var queue = PlaybackTitleQueue.shared
    @Environment(\.engineObservationActive) private var active
    @Environment(\.scenePhase) private var phase
    @State private var queuing: SeriesMix?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.lg) {
                Label("Series Mixes", systemImage: "rectangle.stack.play.fill")
                    .font(Theme.Typography.screenTitle)
                if !session.current {
                    Text("Choose an unlocked profile, then reopen Series Mixes.")
                } else if let book = session.book {
                    content(book)
                } else {
                    Text("Couldn’t read your saved mixes on this device.")
                    Button("Retry") { session.open() }
                }
            }
            .buttonStyle(ChipButtonStyle())
            .padding(Theme.Space.lg)
            .frame(maxWidth: 1_100, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        #if os(macOS)
        .macBackAffordance(reservingSpace: true)
        #endif
        .navigationDestination(isPresented: presentingEpisode) { episodePage }
        .confirmationDialog("Queue one round?", isPresented: Binding(get: { queuing != nil },
            set: { if !$0 { queuing = nil } }), titleVisibility: .visible, presenting: queuing) { mix in
                Button("Add to queue") { session.queueRound(mix) }
            } message: { _ in
                Text("Add one episode per saved show to an empty queue. Review it before playing. Your mix position stays the same.")
            }
        .onAppear { session.open() }
        .onDisappear { if session.route == nil { session.cancelPreview() } }
        .onValueChange(of: active) { if !$0 { session.suspend() } }
        .onValueChange(of: phase) { phase in
            if phase != .active { session.suspend() }
            if phase == .background { session.route?.start.revoke() }
        }
        .onValueChange(of: gate.playerActive) { if $0 { session.suspend() } }
        .onValueChange(of: queue.change) { _ in
            if queue.editorID != nil || queue.route != nil { session.suspend() }
        }
        .onValueChange(of: profiles.editableBadgeVisit) { _ in checkVisit() }
        .onValueChange(of: sync.accountReconnectRequired) { _ in checkVisit() }
        .onReceive(CoreBridge.shared.$library.receive(on: DispatchQueue.main)) { _ in session.refreshLibrary() }
        .onReceive(profiles.$watch.receive(on: DispatchQueue.main)) { _ in
            if !CoreBridge.shared.usesNativeProfileState && !profiles.activeUsesEngineHistory { session.refreshLibrary() }
        }
        .onReceive(CoreBridge.shared.$revision.receive(on: DispatchQueue.main)) { _ in checkVisit() }
        .alert("Series Mixes", isPresented: Binding(get: { session.message != nil },
            set: { if !$0 { session.message = nil } })) { Button("OK", role: .cancel) {} }
            message: { Text(verbatim: session.message ?? "") }
    }

    private func checkVisit() {
        guard !session.current else { return }
        session.cancelPreview()
        session.closeRoute(session.route?.episode.id)
    }

    @ViewBuilder private func content(_ book: SeriesMixBook) -> some View {
        Text("Choose two or more saved shows. Preview an episode, then press Play. The mix advances when playback starts. Return here for the next show.")
            .foregroundStyle(.secondary)
        Text("Saved on this device for this profile.").font(.callout).foregroundStyle(.secondary)
        if session.library.count < 2 {
            Text("Save at least two series in your Library to create a mix.")
        } else if book.mixes.count >= SeriesMixBook.capacity {
            Text("You have 20 mixes. Delete one to make room for another.")
        } else {
            NavigationLink { SeriesMixEditor(session: session, original: nil) } label: {
                Label("New mix", systemImage: "plus")
            }
            .buttonStyle(PrimaryActionStyle())
        }
        let titles = Dictionary(uniqueKeysWithValues: session.library.map { ($0.id, $0.name) })
        ForEach(book.mixes) { mix in
            Divider()
            mixCard(mix, titles: titles)
        }
    }

    private func mixCard(_ mix: SeriesMix, titles: [String: String]) -> some View {
        let available = mix.shows.compactMap { titles[$0.id] }
        return VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text(verbatim: mix.name).font(.title2.bold()).accessibilityAddTraits(.isHeader)
            Text(verbatim: available.joined(separator: " · ")).foregroundStyle(.secondary).lineLimit(3)
            if available.count < mix.shows.count {
                Text("Some shows are no longer in your Library. Edit the mix to replace them.").font(.callout)
            }
            if session.loading == mix.id {
                ProgressView("Finding an episode…")
                Button("Cancel") { session.cancelPreview() }
            } else if let pick = session.preview, pick.mix.id == mix.id {
                Text(verbatim: pick.title).font(.headline)
                Text("S\(pick.video.season ?? 0) · E\(pick.video.episode ?? 0)")
                    .foregroundStyle(Theme.Palette.accent)
                FlowLayout(constrainOversizedItems: true) {
                    Button { session.play(pick) } label: { Label("Play", systemImage: "play.fill") }
                        .buttonStyle(PrimaryActionStyle())
                        .disabled(!session.canStart)
                    Button("Pick again") { session.choose(mix, after: pick.show.id) }
                    Button("Cancel") { session.cancelPreview() }
                }
            } else {
                FlowLayout(constrainOversizedItems: true) {
                    Button { session.choose(mix) } label: {
                        if mix.shows.contains(where: { $0.last != nil }) {
                            Label("Next episode", systemImage: "forward.end.fill")
                        } else {
                            Label("Start mix", systemImage: "play.circle")
                        }
                    }
                    .disabled(available.count < 2 || !session.canStart)
                    Button { queuing = mix } label: { Label("Queue a round", systemImage: "text.badge.plus") }
                        .disabled(available.count < 2 || !session.canStart)
                    NavigationLink { SeriesMixEditor(session: session, original: mix) } label: {
                        Label("Edit mix", systemImage: "pencil")
                    }
                }
            }
        }
    }

    private var presentingEpisode: Binding<Bool> {
        let expected = session.route?.episode.id
        return Binding(get: { session.route != nil }, set: { if !$0 { session.closeRoute(expected) } })
    }

    @ViewBuilder private var episodePage: some View {
        if let route = session.route, session.current,
           route.intent.routeIsCurrent(core: .shared, profiles: profiles) {
            let pick = route.episode
            let episodes = route.orderedEpisodes
            #if os(tvOS)
            CoreEpisodeStreams(meta: pick.meta, video: pick.video, season: pick.video.season ?? 0,
                               episodes: episodes, autoPlayOnAppear: true, randomPlayIntent: route.intent,
                               suppressPreferenceAutoPlay: true)
                .environment(\.seriesMixStart, route.start)
                .onDisappear { route.start.cancelUnlessPresented() }
            #else
            iOSEpisodeStreams(meta: pick.meta, video: pick.video, season: pick.video.season ?? 0,
                              seasonEpisodes: episodes, autoPlayOnAppear: true, randomPickPlayIntent: route.intent,
                              suppressPreferenceAutoPlay: true)
                .environment(\.seriesMixStart, route.start)
                .onDisappear { route.start.cancelUnlessPresented() }
            #endif
        }
    }
}

/// Every edit stays in a draft until Save, including mode changes and resetting a cursor.
@MainActor
private struct SeriesMixEditor: View {
    @ObservedObject var session: SeriesMixSession
    let original: SeriesMix?
    @State private var draft: SeriesMix
    @State private var filter = ""
    @State private var confirmDelete = false
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var sync = VortXSyncManager.shared

    init(session: SeriesMixSession, original: SeriesMix?) {
        self.session = session
        self.original = original
        _draft = State(initialValue: original ?? SeriesMix(name: ""))
    }

    private var edited: SeriesMix {
        var copy = draft
        copy.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return copy
    }

    var body: some View {
        ScrollView {
            if session.current && profiles.editableBadgeVisit != nil && !sync.accountReconnectRequired {
                editor
            } else {
                Text("Choose an unlocked profile, then reopen Series Mixes.")
            }
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        #if os(macOS)
        .macBackAffordance(reservingSpace: true)
        #endif
        .confirmationDialog("Delete this mix?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete mix", role: .destructive) {
                if session.edit(original, replacement: nil) { dismiss() }
            }
        } message: { Text("Your Library and watch history will stay the same.") }
        .alert("Series Mixes", isPresented: Binding(get: { session.message != nil },
            set: { if !$0 { session.message = nil } })) { Button("OK", role: .cancel) {} }
            message: { Text(verbatim: session.message ?? "") }
    }

    private var editor: some View {
        let titles = Dictionary(uniqueKeysWithValues: session.library.map { ($0.id, $0.name) })
        let selected = Set(draft.shows.map(\.id))
        let canSave = edited.isValid && selected.isSubset(of: titles.keys)
        return LazyVStack(alignment: .leading, spacing: Theme.Space.md) {
            if original == nil { Text("New mix").font(Theme.Typography.screenTitle) }
            else { Text("Edit mix").font(Theme.Typography.screenTitle) }
            TextField("Mix name", text: $draft.name)
                .onValueChange(of: draft.name) { name in
                    if name.count > 60 { draft.name = String(name.prefix(60)) }
                }
            Text("Choose 2 to 20 shows. Episodes rotate in the order below.")
                .font(.callout).foregroundStyle(.secondary)
            FlowLayout(constrainOversizedItems: true) {
                Button("Save mix") { if session.edit(original, replacement: edited) { dismiss() } }
                    .buttonStyle(ChipButtonStyle(selected: true)).disabled(!canSave)
                Button("Cancel") { dismiss() }
                if original != nil {
                    if draft.shows.contains(where: { $0.last != nil }) {
                        Button("Reset mix progress") { draft.resetProgress() }
                    }
                    Button("Delete mix", role: .destructive) { confirmDelete = true }
                }
            }

            ForEach(Array(draft.shows.enumerated()), id: \.element.id) { index, show in
                Divider()
                member(show, index: index, title: titles[show.id])
            }
            Divider()
            Text("Add saved shows").font(.title2.bold()).accessibilityAddTraits(.isHeader)
            if selected.count == SeriesMix.capacity {
                Text("Remove a show to add another.").foregroundStyle(.secondary)
            } else {
                TextField("Filter saved shows", text: $filter)
                let results = session.library.filter {
                    !selected.contains($0.id) && (filter.isEmpty || $0.name.localizedCaseInsensitiveContains(filter))
                }
                if results.isEmpty { Text("No more matching shows.").foregroundStyle(.secondary) }
                ForEach(results) { item in
                    Button { draft.add(item.id) } label: {
                        Label { Text(verbatim: item.name) } icon: { Image(systemName: "plus.circle") }
                    }
                    .accessibilityHint("Add this show to the mix")
                }
            }
        }
        .buttonStyle(ChipButtonStyle())
        .padding(Theme.Space.lg)
        .frame(maxWidth: 1_100, alignment: .leading)
        .frame(maxWidth: .infinity)
    }

    private func member(_ show: SeriesMix.Show, index: Int, title: String?) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            if let title {
                Text(verbatim: "\(index + 1). \(title)").font(.headline).accessibilityAddTraits(.isHeader)
            } else {
                Text("No longer saved. Remove this show to save your changes.").foregroundStyle(.secondary)
            }
            FlowLayout(constrainOversizedItems: true) {
                ForEach(SeriesMix.Mode.allCases, id: \.self) { mode in
                    Button {
                        if let slot = draft.shows.firstIndex(where: { $0.id == show.id }) {
                            draft.shows[slot].mode = mode
                        }
                    } label: {
                        switch mode {
                        case .inOrder: Label("In order", systemImage: "list.number")
                        case .shuffle: Label("Shuffle", systemImage: "shuffle")
                        case .unwatched: Label("Unwatched", systemImage: "eye.slash")
                        }
                    }
                    .buttonStyle(ChipButtonStyle(selected: show.mode == mode))
                    .accessibilityAddTraits(show.mode == mode ? .isSelected : [])
                    .disabled(title == nil)
                }
            }
            FlowLayout(constrainOversizedItems: true) {
                Button { draft.move(show.id, by: -1) } label: { Label("Move up", systemImage: "arrow.up") }
                    .disabled(index == 0)
                Button { draft.move(show.id, by: 1) } label: { Label("Move down", systemImage: "arrow.down") }
                    .disabled(index + 1 == draft.shows.count)
                Button(role: .destructive) { draft.remove(show.id) } label: {
                    Label("Remove", systemImage: "minus.circle")
                }
            }
        }
        .accessibilityElement(children: .contain)
    }
}
