import Combine
import SwiftUI
#if !os(tvOS)
import UniformTypeIdentifiers
#endif

/// A single explicit review. Assignments and original names disappear when the sheet closes.
@MainActor
struct SeasonSubtitleEditor: View {
    typealias Batch = SeasonSubtitleBatch
    let review: SeasonSubtitlePlayback.Review
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var profiles = ProfileStore.shared
    @State private var batch: Batch
    @State private var revisions: [Batch.Episode: UInt64] = [:]
    @State private var language = "und"
    @State private var message = ""
    @State private var busy = true
    @State private var retired = false
    @State private var operation: Task<Void, Never>?
    @State private var removing: Batch.Episode?
    #if os(tvOS)
    @Environment(\.scenePhase) private var scene
    @StateObject private var transfer = TVSubtitleTransfer()
    @State private var destination: Batch.Episode?
    #else
    @State private var picking = false
    #endif

    init(review: SeasonSubtitlePlayback.Review) {
        self.review = review
        _batch = State(initialValue: Batch(season: review.season))
        let preferred = TrackPreferences.current.subtitleLanguages.first ?? ""
        _language = State(initialValue: AppLanguage.supported.first { TrackSelector.matches(preferred, $0.code) }?.code ?? "und")
    }

    private var current: Bool { !retired && !Task.isCancelled && review.access.viewerCurrent && review.current() }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Season \(review.season.current.season) subtitles").font(.title2.bold()).accessibilityAddTraits(.isHeader)
            if busy { ProgressView("Checking subtitles…") }
            if !message.isEmpty { Text(verbatim: message).font(.callout).fixedSize(horizontal: false, vertical: true) }
            #if os(tvOS)
            if transfer.phase != .idle { receiving } else {
                NavigationStack { assignments.pickerStyle(.navigationLink) }
            }
            #else
            assignments
            #endif
            HStack {
                Button("Done") { close() }
                    #if !os(tvOS)
                    .keyboardShortcut(.cancelAction)
                    #endif
                Spacer()
                if !batch.items.isEmpty {
                    Button("Save assignments (\(batch.assigned.count))") { save() }
                        .disabled(busy || !batch.canSave || transferring)
                }
            }
        }
        .padding(24)
        .privacySensitive()
        #if os(macOS)
        .frame(minWidth: 500, idealWidth: 600, minHeight: 500, idealHeight: 660)
        #endif
        #if os(tvOS)
        .onExitCommand { if transferring { transfer.cancel() } else { close() } }
        .onChange(of: scene) { if scene != .active { transfer.cancel() } }
        #else
        .fileImporter(isPresented: $picking, allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
            guard current else { close(); return }
            switch result {
            case .success(let urls): read(urls)
            case .failure: message = String(localized: "Couldn’t open these files. Try again.")
            }
        }
        #endif
        .confirmationDialog("Remove this episode’s saved subtitles?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), titleVisibility: .visible, presenting: removing) { episode in
            Button("Remove", role: .destructive) { remove(episode) }
            Button("Cancel", role: .cancel) {}
        }
        .task { await refresh() }
        .onReceive(profiles.$activeID) { if $0 != review.access.capability.binding.profileID { close() } }
        .onReceive(profiles.$profiles) { rows in
            if rows.first(where: { $0.id == review.access.capability.binding.profileID })?.isKids != false { close() }
        }
        .onReceive(profiles.$pickedThisLaunch.dropFirst()) { if !$0 { close() } }
        .onReceive(CoreBridge.shared.$nativePlaylistChangeRevision.dropFirst()) { _ in if !current { close() } }
        .onReceive(NotificationCenter.default.publisher(for: VortXSyncManager.credentialScopeDidChangeNote)
            .merge(with: NotificationCenter.default.publisher(for: SceneCareAccess.ownerChanged))) { _ in
            if !current { close() }
        }
        .onDisappear { retire() }
    }

    private var transferring: Bool {
        #if os(tvOS)
        transfer.phase != .idle
        #else
        false
        #endif
    }

    private var assignments: some View {
        List {
            Section {
                Text("Save plain captions for this profile on this device. Each episode can have one season copy.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                #if os(tvOS)
                Text("Apple TV may clear local copies when it needs space.").font(.callout)
                #endif
                #if os(tvOS)
                Picker("Episode to receive", selection: $destination) { episodeChoices }
                Button("Receive a file") { receive() }.disabled(destination == nil || batch.items.count >= Batch.maxFiles)
                #else
                Button("Choose subtitle files") { picking = true }
                #endif
                Text("SRT, VTT, ASS or SSA · Up to 64 files, 8 MiB each and 32 MiB total.")
                    .font(.callout)
            }
            if !batch.items.isEmpty {
                Section("Review assignments") {
                    Picker("Language for these files", selection: $language) {
                        Text("Unspecified").tag("und")
                        ForEach(AppLanguage.supported.indices, id: \.self) { index in
                            let option = AppLanguage.supported[index]
                            Text(verbatim: option.name).tag(option.code)
                        }
                    }
                    Text("Unassigned files are skipped. Saving replaces the marked copies. Playback follows your subtitle preferences.")
                        .font(.callout)
                    ForEach($batch.items) { $item in
                        VStack(alignment: .leading) {
                            Picker(selection: $item.episode) { episodeChoices } label: {
                                Text(verbatim: item.title).lineLimit(2)
                            }
                            if let episode = item.episode {
                                if batch.assigned.filter({ $0 == episode }).count > 1 {
                                    Label("Choose a different episode or skip this file.", systemImage: "exclamationmark.triangle")
                                } else if revisions[episode] != nil {
                                    Label("Replaces saved copy", systemImage: "arrow.triangle.2.circlepath")
                                }
                            }
                        }
                    }
                    Button("Discard assignments", role: .destructive) {
                        batch = Batch(season: review.season)
                        message = ""
                    }
                }
            }
            if !revisions.isEmpty {
                Section("Saved on this device") {
                    if revisions[review.season.current] != nil {
                        Button("Use saved subtitles for this episode") {
                            guard current else { close(); return }
                            guard revisions[review.season.current] == review.access.slot.revision,
                                  review.use(true) else {
                                message = String(localized: "Wait for playback to settle, then try again.")
                                return
                            }
                            close()
                        }
                        .disabled(!batch.items.isEmpty)
                    }
                    ForEach(review.season.episodes.filter { revisions[$0] != nil }) { episode in
                        Button(role: .destructive) { removing = episode } label: {
                            Label("Remove episode \(episode.number) subtitles", systemImage: "trash")
                        }
                    }
                }
            }
        }
        .disabled(busy)
    }

    @ViewBuilder private var episodeChoices: some View {
        Text("Unassigned").tag(Batch.Episode?.none)
        ForEach(review.season.episodes) { episode in
            Text("Episode \(episode.number)").tag(Optional(episode))
        }
    }

    private func refresh() async {
        let store = review.access.store, episodes = review.season.episodes
        let saved = await Task.detached(priority: .userInitiated) { store.revisions(episodes) }.value
        guard current else { close(); return }
        revisions = saved
        busy = false
    }

    #if os(tvOS)
    @ViewBuilder private var receiving: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            switch transfer.phase {
            case .starting, .checking:
                ProgressView("Checking subtitles…")
            case .waiting:
                Text("Scan with a phone on your home network. The code expires in two minutes.")
                Text("Local HTTP is unencrypted. Use a trusted network only.")
                if let image = transfer.qrImage { TVSubtitleTransferCode(image: image) }
            case .review(let count):
                Text("Received \(count) subtitle cues. Only continue if you sent them.")
                if let ticket = transfer.ticket {
                    Button("Add to review") { transfer.confirm(ticket) }
                }
            case .unreadable: Text(SubtitleTimingContract.N_FILE_UNREADABLE.text)
            case .unavailable: Text("Check your home network and allow local network access for this app.")
            case .closed, .idle: Text("Transfer ended. Scan a new code to try again.")
            }
            Button("Back to assignments") { transfer.cancel() }
        }
        .frame(maxHeight: .infinity)
    }

    private func receive() {
        guard current, let episode = destination, scene == .active else { return }
        let access = review.access
        message = ""
        transfer.start(live: { current && scene == .active && destination == episode },
                       permitsUse: { access.permitted }, confirmed: { file in
            defer { file.retire() }
            guard current, scene == .active, file.source.permitsUse() else { return }
            do {
                let label = String(localized: "Transfer \(batch.items.count + 1) · Sent for episode \(episode.number)")
                try batch.append(title: label, srt: file.source.data, episode: episode)
                destination = nil
            } catch { limitMessage() }
        })
    }
    #else
    private func read(_ urls: [URL]) {
        guard !busy, !urls.isEmpty, current else { return }
        let season = review.season, access = review.access
        busy = true
        message = ""
        operation = Task { @MainActor in
            defer { busy = false }
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try Batch.read(urls, season: season, permits: { access.permitted })
                }.value
                guard current else { close(); return }
                if result.refused > 0 {
                    message = String(localized: "Couldn’t read \(result.refused) files. Check their format and size.")
                }
                var combined = batch
                for item in result.items {
                    try combined.append(title: item.title, srt: item.srt, episode: item.episode)
                }
                batch = combined
            } catch {
                if current { limitMessage() }
            }
        }
    }
    #endif

    private func limitMessage() {
        message = String(localized: "Too many files or too much data. Choose a smaller group.")
    }

    private func save() {
        guard current, !busy, batch.canSave else { return }
        let original = revisions, approved = batch, choice = language, access = review.access
        busy = true
        message = ""
        operation = Task { @MainActor in
            do {
                let staged = try await Task.detached(priority: .userInitiated) {
                    try approved.stage(in: access.store, language: choice, replacing: original, permits: { access.permitted })
                }.value
                defer { staged.discard() }
                guard current else { close(); return }
                try staged.commit(isCurrent: { current })
                batch = Batch(season: review.season)
                message = String(localized: "Saved subtitles for \(approved.assigned.count) episodes.")
                if approved.assigned.contains(review.season.current) { _ = review.use(false) }
            } catch {
                guard current else { close(); return }
                message = String(localized: "Couldn’t save every assignment. Check the saved episodes before retrying.")
            }
            await refresh()
        }
    }

    private func remove(_ episode: Batch.Episode) {
        guard current, !busy, let revision = revisions[episode] else { return }
        do {
            try review.access.store.slot(episode).remove(replacing: revision)
            revisions[episode] = nil
            message = String(localized: "Subtitles removed.")
        } catch {
            message = String(localized: "Couldn’t remove subtitles. Try again.")
            busy = true
            operation = Task { await refresh() }
        }
    }

    private func retire() {
        retired = true
        review.access.retirement.retire()
        operation?.cancel()
        #if os(tvOS)
        transfer.cancel()
        #endif
    }

    private func close() {
        retire()
        dismiss()
    }
}
