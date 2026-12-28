import SwiftUI

struct ServerOriginalSaveButton: View {
    let source: MediaServerSource
    let stream: CoreStream
    let target: SourceIndexIdentity.MediaServerTarget?
    let meta: PlaybackMeta?
    @ObservedObject private var store = ServerOriginalStore.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var registry = MediaServerStore.shared
    @State private var pending: ServerOriginalConfirmation?
    @State private var confirming = false

    var body: some View {
        let preview = pending
        VStack(alignment: .leading, spacing: 4) {
            if let active = store.transfer, active.edition == stream.mediaServerEditionDigest {
                Button("Cancel download", role: .cancel) { store.cancel(active) }
                ProgressView(value: Double(store.received), total: Double(active.bytes))
                DownloadRateLabel(transfer: active.id, bytes: store.received)
            } else {
                Button {
                    let offer = ServerOriginalOffer(source: source, stream: stream, target: target, meta: meta)
                    pending = offer.map { ServerOriginalConfirmation($0, previous: store.partial(for: $0)) }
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
        .onValueChange(of: MediaServerOwner.current) { _ in dismissPrompt() }
        .onDisappear { dismissPrompt() }
        .alert(preview == nil ? "Download unavailable" : "Save this server version?", isPresented: Binding(
            get: { confirming && (preview?.isCurrent ?? true) },
            set: { if !$0 { dismissPrompt() } }
        )) {
            if let preview, preview.isCurrent {
                if preview.previous != nil {
                    Button("Resume") { save(preview, resume: true) }
                    Button("Start Over", role: .destructive) { save(preview) }
                } else {
                    Button("Save") { save(preview) }
                }
                Button("Cancel", role: .cancel) {}
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: {
            if let preview, preview.isCurrent {
                let copy = preview.copy
                if let previous = preview.previous {
                    Text("\(copy.title) · \(copy.quality)\n\(ByteCountFormatter.string(fromByteCount: previous.received, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: copy.bytes, countStyle: .file)) saved. Resume checks the original file again. Start Over downloads the entire file.\n\(instructions)")
                } else {
                    Text("\(copy.title) · \(copy.quality) · \(ByteCountFormatter.string(fromByteCount: copy.bytes, countStyle: .file))\n\(instructions)")
                }
            } else {
                Text("The server must allow downloads and identify one exact original file. Refresh Sources or choose another version.")
            }
        }
    }

    private func dismissPrompt() {
        confirming = false
        pending = nil
    }

    private func save(_ preview: ServerOriginalConfirmation, resume: Bool = false) {
        guard let fresh = ServerOriginalOffer(source: source, stream: stream, target: target, meta: meta),
              preview.matches(fresh) else { return }
        store.save(fresh, previous: preview.previous, resume: resume)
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
    @State private var clearing: ServerOriginalArchive.Interrupted?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let active = store.transfer {
                Text(active.title).font(.headline)
                ProgressView(value: Double(store.received), total: Double(active.bytes))
                DownloadRateLabel(transfer: active.id, bytes: store.received)
                Button("Cancel download", role: .cancel) { store.cancel(active) }
            }
            if let notice = store.notice { Text(notice).font(.caption) }
            if let snapshot = store.interrupted {
                Button("Clear interrupted server downloads", role: .destructive) { clearing = snapshot }
            }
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
        .task(id: store.viewer) {
            clearing = nil
            removing = nil
            store.refresh()
        }
        .alert("Clear interrupted server downloads?", isPresented: Binding(
            get: { clearing != nil && clearing == store.interrupted },
            set: { if !$0 { clearing = nil } }
        ), presenting: clearing) { snapshot in
            Button("Clear", role: .destructive) { store.clearInterrupted(snapshot) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This removes unfinished server files for this profile on this device. Completed downloads stay available.")
        }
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
        details.append(String(localized: "Duration unknown"))
        return details.joined(separator: " · ")
    }
}
