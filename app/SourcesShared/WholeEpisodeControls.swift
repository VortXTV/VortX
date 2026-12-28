import SwiftUI

/// Only the revision is published. No series, episode, or account data is shared across views.
@MainActor final class WholeEpisodeStore: ObservableObject {
    static let shared = WholeEpisodeStore()
    @Published private(set) var revision = UUID()

    struct Snapshot {
        let target: PlaybackMutationTarget
        let revision: UUID
        let key: String
        let data: Data?
        let choices: WholeEpisodeChoices?
    }

    func key(_ target: PlaybackMutationTarget, core: CoreBridge) -> String? {
        // This gate checks the captured account epoch, the active non-kids profile, PIN state,
        // the published account and device-memory owner, including the signed-out device.
        guard let profile = PlayerAutomaticCaptionChoice.preferenceProfile(target, core: core) else { return nil }
        return "vortx.wholeEpisodes." + profile.uuidString
    }

    func snapshot(_ target: PlaybackMutationTarget, core: CoreBridge) -> Snapshot? {
        guard let key = key(target, core: core) else { return nil }
        let data = UserDefaults.standard.data(forKey: key)
        return Snapshot(target: target, revision: revision, key: key, data: data, choices: WholeEpisodeChoices.restore(data))
    }

    /// A stale menu, confirmation or sheet may never overwrite a newer choice. The device playback
    /// memory purge owns this key family and removes it when the profile or account leaves.
    func save(_ choices: WholeEpisodeChoices, replacing prior: Snapshot, core: CoreBridge) -> Bool {
        guard !core.playerActive, prior.revision == revision, prior.target.stillOwnsCurrentContext(core: core),
              key(prior.target, core: core) == prior.key, UserDefaults.standard.data(forKey: prior.key) == prior.data
        else { return false }
        if choices == WholeEpisodeChoices() {
            UserDefaults.standard.removeObject(forKey: prior.key)
        } else {
            guard let data = try? JSONEncoder().encode(choices), data.count <= 900_000 else { return false }
            UserDefaults.standard.set(data, forKey: prior.key)
        }
        revision = UUID()
        return true
    }
}

@MainActor struct WholeEpisodeDetail {
    let session: WholeEpisodeStore.Snapshot
    let series: String
    let videos: [CoreVideo]
    let defaultVideoID: String?
    let index: WholeEpisodeIndex

    func current(_ core: CoreBridge) -> Bool {
        guard !core.playerActive, let meta = core.metaDetails?.meta, meta.type == "series", meta.id == series,
              meta.behaviorHints?.hasScheduledVideos != true, meta.behaviorHints?.defaultVideoId == defaultVideoID,
              meta.videos == videos, session.revision == WholeEpisodeStore.shared.revision,
              WholeEpisodeStore.shared.key(session.target, core: core) == session.key else { return false }
        return true
    }

    func labeledTitle(_ title: String, id: String) -> String {
        guard let kind = index.labels[id] else { return title }
        let label = kind == .filler ? String(localized: "Filler") : String(localized: "Recap")
        return label + " · " + title
    }
}

/// SwiftUI can re-evaluate every visible card while focus moves. Index only a changed inventory or
/// preference snapshot. The owner and the resident series are still checked at every use.
@MainActor final class WholeEpisodeDetailCache {
    private var cached: WholeEpisodeDetail?

    func page(series: String, videos: [CoreVideo], core: CoreBridge, store: WholeEpisodeStore) -> WholeEpisodeDetail? {
        if let cached, cached.series == series, cached.videos == videos, cached.current(core) { return cached }
        cached = nil
        guard !core.playerActive, let meta = core.metaDetails?.meta, meta.type == "series", meta.id == series,
              meta.behaviorHints?.hasScheduledVideos != true, meta.videos == videos,
              let session = store.snapshot(.capture(core: core), core: core), let choices = session.choices else { return nil }
        let index = WholeEpisodeIndex(series: series, rows: videos.map {
            .init(id: $0.id, season: $0.season, episode: $0.episode)
        }, choices: choices, defaultVideoID: meta.behaviorHints?.defaultVideoId,
           excluded: Set(videos.lazy.filter { !$0.labelScope.allows(series) }.map(\.id)))
        let page = WholeEpisodeDetail(session: session, series: series, videos: videos,
                                      defaultVideoID: meta.behaviorHints?.defaultVideoId, index: index)
        cached = page
        return page
    }
}

struct WholeEpisodeActions: View {
    let page: WholeEpisodeDetail
    let video: CoreVideo
    let core: CoreBridge
    let active: () -> Bool
    let failed: () -> Void

    private var entry: AppleManualEpisodeNavigationCandidate {
        .init(id: video.id, season: video.season, episode: video.episode)
    }

    private func mark(_ kind: WholeEpisodeChoices.Kind?) {
        guard active(), page.current(core), var book = page.session.choices,
              kind == nil || ReleaseAgenda.episodeHasAired(video.released),
              book.mark(kind, episode: entry, in: page.index),
              WholeEpisodeStore.shared.save(book, replacing: page.session, core: core) else { failed(); return }
    }

    var body: some View {
        if page.index.coordinate(entry) != nil {
            let existing = page.index.labels[video.id]
            if ReleaseAgenda.episodeHasAired(video.released) {
                if existing != .filler {
                    Button("Label entire episode as filler") { mark(.filler) }
                }
                if existing != .recap {
                    Button("Label entire episode as recap") { mark(.recap) }
                }
            }
            if existing != nil {
                Button("Remove episode label") { mark(nil) }
            }
        }
    }
}

private struct WholeEpisodeSheet: Identifiable {
    let id = UUID()
    let target: PlaybackMutationTarget
    let series: String?
}

struct WholeEpisodeControls: View {
    let page: WholeEpisodeDetail
    let core: CoreBridge
    @Binding var reveal: Bool
    let begin: () -> Void
    @State private var presented: WholeEpisodeSheet?
    @FocusState private var focused: Bool

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Space.sm) { actions }.fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: Theme.Space.sm) { actions }
        }
        .sheet(item: $presented) { offer in
            WholeEpisodeSettings(target: offer.target, core: core, series: offer.series)
        }
    }

    @ViewBuilder private var actions: some View {
        Button {
            guard page.current(core) else { return }
            begin()
            presented = WholeEpisodeSheet(target: page.session.target, series: page.series)
        } label: {
            Label("Filler and recap", systemImage: "tag")
        }
        .buttonStyle(ChipButtonStyle())
        .focused($focused)
        .onValueChange(of: focused) { if $0 { begin() } }
        if !page.index.hidden.isEmpty {
            Button {
                guard page.current(core) else { return }
                begin()
                reveal.toggle()
            } label: {
                if reveal {
                    Label("Restore episode filters", systemImage: "eye.slash")
                } else {
                    Label("Reveal all episodes", systemImage: "eye")
                }
            }
            .buttonStyle(ChipButtonStyle(selected: reveal))
        }
    }
}

struct WholeEpisodeSettingsLink: View {
    let core: CoreBridge
    @State private var presented: WholeEpisodeSheet?

    var body: some View {
        let target = PlaybackMutationTarget.capture(core: core)
        if WholeEpisodeStore.shared.key(target, core: core) != nil {
            Button {
                guard !core.playerActive, target.stillOwnsCurrentContext(core: core) else { return }
                presented = WholeEpisodeSheet(target: target, series: nil)
            } label: {
                Label("Filler and recap episodes", systemImage: "tag")
            }
            #if os(tvOS)
            .buttonStyle(ChipButtonStyle())
            #endif
            .sheet(item: $presented) { offer in
                WholeEpisodeSettings(target: offer.target, core: core, series: offer.series)
            }
        }
    }
}

private struct WholeEpisodeSettings: View {
    let target: PlaybackMutationTarget
    let core: CoreBridge
    let series: String?
    @ObservedObject private var store = WholeEpisodeStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var failed = false
    @State private var reset: WholeEpisodeStore.Snapshot?

    private func toggle(_ text: LocalizedStringKey, _ key: WritableKeyPath<WholeEpisodeChoices, Bool>,
                        _ session: WholeEpisodeStore.Snapshot) -> some View {
        Toggle(text, isOn: Binding(get: { session.choices?[keyPath: key] == true }, set: { value in
            guard var updated = session.choices else { return }
            updated[keyPath: key] = value
            failed = !store.save(updated, replacing: session, core: core)
        }))
        .toggleStyle(.switch)
        .tint(Theme.Palette.accent)
    }

    private func clear(_ session: WholeEpisodeStore.Snapshot) {
        var updated = WholeEpisodeChoices()
        if let series {
            guard let meta = core.metaDetails?.meta, meta.id == series, meta.type == "series",
                  let choices = session.choices else { failed = true; return }
            updated = choices
            updated.reset(series: series)
        }
        failed = !store.save(updated, replacing: session, core: core)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                Text("Filler and recap episodes").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Text("These choices apply to this profile on this device. Only label whole episodes with no new story. Use an episode’s menu to add or remove its label.")
                    .foregroundStyle(.secondary)
                if let session = store.snapshot(target, core: core), !core.playerActive {
                    if session.choices != nil {
                        toggle("Hide filler on series pages", \.filler.hide, session)
                        toggle("Skip filler during autoplay", \.filler.omit, session)
                        Divider()
                        toggle("Hide recaps on series pages", \.recap.hide, session)
                        toggle("Skip recaps during autoplay", \.recap.omit, session)
                        Text("Hidden episodes can still play automatically. Reveal all episodes to play one manually. Skipping an episode leaves its watched status unchanged.")
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Episode labels couldn’t be read. Reset this profile’s choices to start again.")
                    }
                    Button(role: .destructive) { reset = session } label: {
                        if series == nil { Text("Reset episode choices and labels") }
                        else { Text("Clear labels for this series") }
                    }
                    .confirmationDialog("Clear episode labels?", isPresented: Binding(
                        get: { reset != nil }, set: { if !$0 { reset = nil } }
                    ), titleVisibility: .visible, presenting: reset) { original in
                        Button("Clear labels", role: .destructive) { clear(original) }
                        Button("Cancel", role: .cancel) {}
                    } message: { _ in
                        if series == nil {
                            Text("This removes all episode labels and resets autoplay and visibility for this profile on this device.")
                        } else {
                            Text("This removes the labels for this series. Your other labels and settings stay the same.")
                        }
                    }
                } else {
                    Text("The active viewer changed. Reopen episode settings.")
                }
                if failed {
                    Text("Couldn’t save the change. Reopen episode settings and try again.").foregroundStyle(.secondary)
                }
                Button("Done") { dismiss() }.buttonStyle(ChipButtonStyle())
                    #if os(macOS)
                    .keyboardShortcut(.cancelAction)
                    #endif
            }
            .frame(maxWidth: 760, alignment: .leading)
            .padding()
            .frame(maxWidth: .infinity)
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 480)
        #elseif os(tvOS)
        .onExitCommand { dismiss() }
        #endif
    }
}
