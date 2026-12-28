import SwiftUI

/// No sample is fetched. Reveal the local index only on request, and enter
/// ordinary downloaded playback only after the viewer chooses Play.
struct PlaybackCheckLocalFiles: View {
    let check: PlaybackCheck
    @State private var showingFiles = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Local format test").font(.headline).accessibilityAddTraits(.isHeader)
            Text("Play a completed download saved in this app. Open Playback info to check the actual codec, player and output. Normal watch history and playback settings apply.")
                .font(.subheadline).foregroundStyle(Theme.Palette.textSecondary)
            Button {
                guard check.isCurrent() else { return }
                showingFiles.toggle()
            } label: {
                Label(showingFiles ? "Hide local files" : "Choose a local file", systemImage: "film")
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .padding(Theme.Space.sm)
                    .vortxSettingsCard()
            }
            .vortxCardButton()
            if showingFiles { LocalChoices(check: check) }
        }
    }

    private struct LocalChoices: View {
        let check: PlaybackCheck
        @ObservedObject private var store = DownloadStore.shared
        @Environment(\.scenePhase) private var phase
        @Environment(\.engineObservationActive) private var visible
        @State private var request: UUID?
        @State private var task: Task<Void, Never>?
        @State private var failed = false
        #if os(tvOS)
        @EnvironmentObject private var presenter: PlayerPresenter
        #else
        @EnvironmentObject private var account: StremioAccount
        @State private var player: iOSPlayerLaunch?
        #endif

        private func eligible(_ record: DownloadRecord) -> Bool {
            guard store.permitsLibrary, record.queuedSignedOut != true, record.ownerUnknown != true,
                  record.heldForOwner != true, record.remoteURL != "vortx-offline://server",
                  DownloadRecord.isManagedProgressiveFilename(record.localFilename, id: record.id),
                  PlaybackCheck.progressiveExtension((record.localFilename as NSString).pathExtension) else { return false }
            return check.permits(.init(account: record.ownerAccountID.flatMap(UUID.init(uuidString:)),
                profile: record.peerProfileID, isComplete: record.state == .completed,
                isInternal: record.macDownloadLocationID == nil, isProgressive: !record.isHLSPackage))
        }

        var body: some View {
            let files = store.records.filter(eligible)
            LazyVStack(alignment: .leading, spacing: Theme.Space.sm) {
                if files.isEmpty {
                    Text("No eligible local files. Only completed video files in this app’s storage for this account are listed.")
                }
                if failed { Text("This file is no longer available for playback. Try another local file.") }
                if request != nil {
                    Button("Cancel opening file") { cancel() }.buttonStyle(ChipButtonStyle())
                }
                ForEach(files) { record in
                    Button { play(record) } label: {
                        Label("Play \(record.displayTitle)", systemImage: "play.fill")
                            .lineLimit(3)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .padding(Theme.Space.sm)
                            .vortxSettingsCard()
                    }
                    .vortxCardButton()
                    .disabled(request != nil)
                }
            }
            #if !os(tvOS)
            .iOSPlayerCover($player, account: account, core: .shared)
            #endif
            .onValueChange(of: visible && phase == .active) { if !$0 { cancel() } }
            .onDisappear { cancel() }
        }

        private func cancel() {
            request = nil
            task?.cancel()
            task = nil
        }

        private func play(_ record: DownloadRecord) {
            guard request == nil, visible, phase == .active, check.isCurrent() else { return }
            #if os(tvOS)
            let generation = presenter.requestGeneration
            guard presenter.request == nil else { return }
            #else
            guard player == nil else { return }
            #endif
            guard eligible(record), store.record(id: record.id) == record,
                  let candidate = store.playableDownload(id: record.id, expected: record.playbackMeta),
                  candidate.url.isFileURL, candidate.record == record else { failed = true; return }
            let ticket = UUID()
            request = ticket
            failed = false
            task = Task { @MainActor in
                defer {
                    if request == ticket { request = nil; task = nil }
                }
                guard !Task.isCancelled, request == ticket, check.isCurrent() else { return }
                let prepared = await candidate.prepareForPlayback(core: .shared, refreshSeasonBoundary: false)
                guard !Task.isCancelled, request == ticket, check.isCurrent() else { return }
                guard eligible(record), let prepared, let copy = prepared.copy.revalidated(),
                      copy.url == candidate.url, copy.record == record else { failed = true; return }
                #if os(tvOS)
                guard presenter.request == nil, presenter.requestGeneration == generation else { return }
                presenter.request = .downloaded(copy, resume: prepared.resume)
                #else
                guard player == nil else { return }
                player = .downloaded(copy, resume: prepared.resume)
                #endif
            }
        }
    }
}
