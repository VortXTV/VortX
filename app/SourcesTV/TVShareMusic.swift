import SwiftUI

/// A listing is inert until a viewer adds a file and starts playback. Keep the
/// login at the share store. Neither file addresses nor headers go to the player.
@MainActor
struct TVShareMusic: View {
    private let viewer: OfflineViewer
    private let source: NetworkShareViewer
    private let scan: NetworkShareScan
    private let files: [NetworkMusicFile]
    private let share: NetworkShare

    init?(share: NetworkShare, folder: URL?, listing: NetworkShareListing?) {
        guard let viewer = OfflineViewer.current, MusicRoomAccess.allowed(viewer),
              let listing, viewer.target == listing.viewer.target, let scan = listing.scan,
              let location = folder ?? share.rootURL, NetworkShareStore.shared.permitsMusic(
                share, scan: scan, viewer: listing.viewer
              ) else { return nil }
        let files = listing.directory.musicFiles(in: location, share: share, maxBytes: MusicTrack.maxBytes)
        guard !files.isEmpty else { return nil }
        self.viewer = viewer
        self.source = listing.viewer
        self.scan = scan
        self.files = files
        self.share = share
    }

    private func allowed() -> Bool {
        NetworkShareStore.shared.permitsMusic(share, scan: scan, viewer: source)
    }

    var body: some View {
        NavigationLink {
            MusicRoom(viewer: viewer, additionalAccess: allowed) { queue in
                ShareTrackButtons(queue: queue, files: files, track: track)
            }
            .id(scan.id)
        } label: {
            Label("Music in this folder", systemImage: "music.note.list")
        }
        .buttonStyle(ChipButtonStyle(selected: false))
    }

    private func track(_ file: NetworkMusicFile) -> MusicTrack {
        let owner = viewer, source = source, scan = scan
        return MusicTrack(name: file.name) {
            try await NetworkShareStore.shared.readMusic(file, scan: scan, viewer: source, maxBytes: MusicTrack.maxBytes,
                                                         permitted: { owner.leaseActive })
        }
    }
}

private struct ShareTrackButtons: View {
    @ObservedObject var queue: MusicQueue
    let files: [NetworkMusicFile]
    let track: (NetworkMusicFile) -> MusicTrack
    @State private var choosing = false

    var body: some View {
        let ticket = queue.ticket
        let remaining = MusicTrack.maxCount - queue.tracks.count
        let added = Set(queue.tracks.map { Data($0.name.utf8) })
        let available = files.filter { !added.contains(Data($0.name.utf8)) }
        HStack(spacing: Theme.Space.md) {
            Button { choosing.toggle() } label: {
                if choosing { Text("Done") } else { Text("Choose tracks") }
            }
            .buttonStyle(ChipButtonStyle(selected: choosing))
            if !available.isEmpty, available.count <= remaining {
                Button("Add all tracks") {
                    queue.add(available.map(track), ticket: ticket)
                    choosing = false
                }
                .buttonStyle(ChipButtonStyle(selected: false))
            }
        }
        if choosing {
            LazyVStack(alignment: .leading, spacing: Theme.Space.sm) {
                ForEach(files) { file in
                    let queued = added.contains(Data(file.name.utf8))
                    Button {
                        queue.add([track(file)], ticket: ticket)
                    } label: {
                        Label { Text(verbatim: file.name).lineLimit(1) } icon: {
                            Image(systemName: queued ? "checkmark.circle.fill" : "plus.circle")
                        }
                    }
                    .buttonStyle(ChipButtonStyle(selected: queued))
                    .accessibilityAddTraits(queued ? .isSelected : [])
                    .disabled(queued || remaining == 0)
                }
            }
        }
    }
}
