import SwiftUI

struct ServerOriginalSaveButton: View {
    let source: MediaServerSource
    let stream: CoreStream
    let target: SourceIndexIdentity.MediaServerTarget?
    let meta: PlaybackMeta?
    @ObservedObject private var store = ServerOriginalStore.shared
    @State private var pending: ServerOriginalOffer?
    @State private var confirming = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let active = store.transfer, active.edition == stream.mediaServerEditionDigest {
                Button("Cancel download", role: .cancel) { store.cancel(active) }
                ProgressView(value: Double(store.received), total: Double(active.bytes))
            } else {
                Button {
                    pending = ServerOriginalOffer(source: source, stream: stream, target: target, meta: meta)
                    confirming = true
                } label: {
                    #if os(tvOS)
                    Label("Save this version", systemImage: "arrow.down.circle")
                    #else
                    Image(systemName: "arrow.down.circle").font(.system(size: 22))
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                    #endif
                }
                .accessibilityLabel("Save this server version for offline playback")
            }
            if let note = store.notice(for: stream.mediaServerEditionDigest) {
                Text(note).font(.caption).fixedSize(horizontal: false, vertical: true)
            }
        }
        .alert(pending == nil ? "Download unavailable" : "Save this server version?", isPresented: $confirming) {
            if let pending {
                Button("Save") { store.save(pending) }
                Button("Cancel", role: .cancel) {}
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: {
            if let pending {
                let copy = pending.copy
                Text("\(copy.title) · \(copy.quality) · \(ByteCountFormatter.string(fromByteCount: copy.bytes, countStyle: .file))\n\(instructions)")
            } else {
                Text("The server must allow downloads and identify one exact original file. Refresh Sources or choose another version.")
            }
        }
    }

    private var instructions: String {
        #if os(tvOS)
        String(localized: "Keep VortX open. The server checks download permission again. Only embedded tracks are saved. Apple TV can remove this copy when storage is low.")
        #else
        String(localized: "Keep VortX open. The server checks download permission again. Only embedded tracks are saved on this device.")
        #endif
    }
}

/// A title-only play action cannot choose between different saved server editions.
struct ServerOriginalDownloads: View {
    let onPlay: (DownloadRecord) -> Void
    @ObservedObject private var store = ServerOriginalStore.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @State private var removing: ServerSavedOriginal?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let active = store.transfer {
                Text(active.title).font(.headline)
                ProgressView(value: Double(store.received), total: Double(active.bytes))
                Button("Cancel download", role: .cancel) { store.cancel(active) }
            }
            if let notice = store.notice { Text(notice).font(.caption) }
            ForEach(store.copies) { copy in
                VStack(alignment: .leading, spacing: 6) {
                    Text(copy.title).font(.headline)
                    Text(summary(copy)).font(.subheadline)
                    HStack(spacing: 18) {
                        Button { onPlay(copy.downloadRecord) } label: { Label("Play", systemImage: "play.fill") }
                        Button(role: .destructive) { removing = copy } label: { Label("Delete", systemImage: "trash") }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .task(id: store.viewer) { store.refresh() }
        .alert("Delete this saved version?", isPresented: Binding(
            get: { removing != nil && removing?.viewer == store.viewer },
            set: { if !$0 { removing = nil } }
        ), presenting: removing) { copy in
            Button("Delete", role: .destructive) { store.remove(copy) }
            Button("Cancel", role: .cancel) {}
        } message: { copy in
            Text("\(copy.title) · \(copy.quality)\nOnly the copy on this device will be deleted.")
        }
    }

    private func summary(_ copy: ServerSavedOriginal) -> String {
        var details = [String(localized: "Server original")]
        if let season = copy.season, let episode = copy.episode { details.append("S\(season) E\(episode)") }
        details.append(copy.quality)
        details.append(ByteCountFormatter.string(fromByteCount: copy.bytes, countStyle: .file))
        return details.joined(separator: " · ")
    }
}
