import SwiftUI

/// Stremio's "paste a link" feature: play a direct video URL or a magnet.
/// Magnets ride the embedded torrent engine; the create call blocks until the
/// torrent's metadata arrives, then the largest video file plays.
struct OpenLinkView: View {
    @EnvironmentObject private var presenter: PlayerPresenter
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var working = false
    @State private var status: String?
    @StateObject private var magnetFiles = MovieFileChooser()
    @State private var magnetLink: String? = nil                     // the magnet the open picker belongs to (#81)
    @State private var saved: [SavedLinksStore.Entry] = []           // saved magnets/links for this profile (#81)
    @State private var resolveTask: Task<Void, Never>? = nil          // in-flight resolve (Twitch/YouTube/magnet), cancelled on dismiss
    @AppStorage(PlaybackSettings.Key.directLinksOnly) private var directLinksOnly = false

    var body: some View {
        Group {
            if let choices = magnetFiles.linkFiles {
                filePicker(choices)
            } else {
                inputForm
            }
        }
        .padding(Theme.Space.xxl)
        .onAppear { saved = SavedLinksStore.all(profileID: ProfileStore.shared.activeID) }
        .onDisappear { resolveTask?.cancel(); magnetFiles.cancel() }
    }

    private var inputForm: some View {
        VStack(alignment: .leading, spacing: Theme.Space.lg) {
            Text("Play a link")
                .font(Theme.Typography.sectionTitle)
                .foregroundStyle(Theme.Palette.textPrimary)
            Text(directLinksOnly
                 ? "A direct video URL (mp4, mkv, m3u8 and friends), a debrid or usenet link your service resolved to http(s), or a live Twitch channel link."
                 : "A direct video URL (mp4, mkv, m3u8 and friends), a debrid or usenet link your service resolved to http(s), a live Twitch channel link, or a magnet link.")
                .font(Theme.Typography.body)
                .foregroundStyle(Theme.Palette.textSecondary)
            TextField(directLinksOnly ? "https://..." : "https://...  or  magnet:?xt=...", text: $input)
                .font(Theme.Typography.body)
                .disableAutocorrection(true)
            if !working, let preview = LinkResolver.playLinkPreview(
                input, torrentsDisabled: PlaybackSettings.torrentsDisabled, validMagnet: { LinkOpener.parseMagnet($0) != nil }
            ) {
                Text(preview)
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textSecondary)
            }
            HStack(spacing: Theme.Space.md) {
                Button(working ? "Working…" : "Play") { play() }
                    .buttonStyle(PrimaryActionStyle())
                    .disabled(working || input.trimmingCharacters(in: .whitespaces).isEmpty)
                Button("Save") { saveCurrent() }
                    .buttonStyle(ChipButtonStyle(selected: false))
                    .disabled(working || input.trimmingCharacters(in: .whitespaces).isEmpty)
                Button("Cancel") { dismiss() }
                    .buttonStyle(ChipButtonStyle(selected: false))
            }
            if let status {
                Text(status)
                    .font(Theme.Typography.label)
                    .foregroundStyle(working ? Theme.Palette.textSecondary : Theme.Palette.danger)
            }
            if !saved.isEmpty { savedSection }
            Spacer()
        }
    }

    /// Saved magnets and links (#81): tap one to play it again; a pack reopens its file picker.
    private var savedSection: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Saved")
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textSecondary)
            ScrollView {
                VStack(spacing: Theme.Space.sm) {
                    ForEach(saved) { entry in
                        HStack(spacing: Theme.Space.md) {
                            Button { playSaved(entry) } label: {
                                HStack(spacing: Theme.Space.md) {
                                    Image(systemName: entry.isMagnet ? "bolt.horizontal.circle" : "link")
                                    Text(entry.name).lineLimit(1)
                                    Spacer(minLength: Theme.Space.md)
                                    Image(systemName: "play.fill")
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(RowFocusStyle())
                            Button { removeSaved(entry) } label: { Image(systemName: "trash") }
                                .buttonStyle(ChipButtonStyle(selected: false))
                        }
                    }
                }
            }
            .frame(maxHeight: 360)
        }
    }

    private func play() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("magnet:") {
            guard !PlaybackSettings.torrentsDisabled else {
                status = "Torrenting is disabled. Use a direct or debrid http(s) link."
                return
            }
            guard let magnet = LinkOpener.parseMagnet(text) else {
                status = "That magnet link has no usable info hash."
                return
            }
            playMagnet(magnet, link: text)
            return
        }
        // Recognise a streaming-service link (0.3.9 Phase 1: Twitch resolves in-app to HLS; YouTube is
        // detected but not yet resolved). Everything else falls through to the existing direct-link path.
        switch LinkResolver.detect(text) {
        case .twitch(let channel):
            playTwitch(channel: channel)
            return
        case .youtube(let videoID):
            playYouTube(videoID: videoID)
            return
        case .unsupported(let note):
            if let note { status = note; return }
            // Fall through: an unsupported classification just means "not a service link"; try it as a
            // plain http(s) / bare-host link below so existing direct-link behaviour is unchanged.
        case .direct:
            break
        }
        guard let url = LinkResolver.directURL(text) else {
            status = directLinksOnly
                ? "Not a playable link. Paste a direct http(s) stream link (debrid and usenet links count)."
                : "Not a playable link. Paste a direct http(s) stream link (debrid and usenet links count) or a magnet."
            return
        }
        let title = url.lastPathComponent.isEmpty ? (url.host ?? "Stream") : url.lastPathComponent
        dismiss()
        presenter.request = PlaybackRequest(url: url, title: title)
    }

    /// Play a pasted YouTube link. DEVICE-DIRECT FIRST (yt-direct: InnerTube resolved on the user's own IP,
    /// full streamingData on a residential IP; an adaptive 1080p+ pair rides mpv's audio-file sidecar), then
    /// the remote resolver (trailer.vortx.tv/yt) EXACTLY as before when the direct resolve misses.
    private func playYouTube(videoID: String) {
        working = true
        status = "Resolving YouTube video…"
        resolveTask = Task { @MainActor in
            defer { working = false }
            let resolved = await YouTubeDirectResolver.resolve(videoID: videoID, maxHeight: 1080)
            guard !Task.isCancelled else { return }   // sheet closed mid-resolve → don't present the player
            if let resolved {
                NSLog("[yt-direct] tvOS paste-link: %@ h=%d", resolved.isMuxed ? "direct-muxed" : "direct-pair", resolved.height)
                dismiss()
                presenter.request = PlaybackRequest(url: resolved.videoURL, title: "YouTube",
                                                    audioSidecarURL: resolved.audioURL)
            } else if let url = URL(string: "\(StremioServer.trailerResolverBase)/yt/\(videoID)") {
                NSLog("[yt-direct] tvOS paste-link: fallback-worker")
                dismiss()
                presenter.request = PlaybackRequest(url: url, title: "YouTube")
            } else {
                status = "Couldn't open that YouTube link."
            }
        }
    }

    /// Resolve a live Twitch channel to its HLS master playlist (best-effort, off-main) and present the
    /// existing player. A Twitch channel is LIVE, so the resolved `.m3u8` rides the same adaptive-HLS path
    /// as any live stream: the player's runtime non-seekable detection treats it as live, and the launch
    /// carries no `meta`, so no Continue Watching entry or progress is ever written.
    private func playTwitch(channel: String) {
        working = true
        status = "Resolving Twitch channel…"
        resolveTask = Task { @MainActor in
            defer { working = false }
            let resolved = await LinkResolver.resolveTwitch(channel: channel)
            guard !Task.isCancelled else { return }   // sheet closed mid-resolve → don't present the player
            guard let url = resolved else {
                status = "Couldn't open that Twitch channel. It may be offline, or Twitch changed its API."
                return
            }
            dismiss()
            presenter.request = PlaybackRequest(url: url, title: "Twitch: \(channel)")
        }
    }

    private func playMagnet(_ magnet: LinkOpener.Magnet, link: String) {
        working = true
        status = "Fetching torrent info… this can take up to a minute"
        let request = magnetFiles.beginMagnet()
        resolveTask = Task { @MainActor in
            defer { working = false }
            let result = await magnetFiles.magnet(request, hash: magnet.infoHash, name: magnet.name, trackers: magnet.trackers)
            guard magnetFiles.permits(request) else {
                if !Task.isCancelled { status = String(localized: "The selection changed. Select the link again.") }
                return
            }
            guard let file = result else {
                status = magnetFiles.message
                magnetLink = magnetFiles.linkFiles == nil ? nil : link
                return
            }
            let savedName = magnet.name ?? file.name
            SavedLinksStore.bindPlayedFile(magnetLink: link, playURL: file.url, profileID: ProfileStore.shared.activeID)
            guard magnetFiles.consume(request) else { return }
            dismiss()
            presenter.request = PlaybackRequest(url: file.url, title: savedName, torrent: true)
            Task { await PlayedLinkLibrary.savePlayedTorrent(displayName: savedName) }
        }
    }

    // MARK: - Saved links (#81)

    private func saveCurrent() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let isMagnet = text.lowercased().hasPrefix("magnet:")
        let last = URL(string: text)?.lastPathComponent ?? ""
        let name = isMagnet ? (LinkOpener.parseMagnet(text)?.name ?? "Magnet link") : (last.isEmpty ? text : last)
        SavedLinksStore.save(.init(id: text, link: text, name: name, poster: nil, isMagnet: isMagnet, savedAt: Date()),
                             profileID: ProfileStore.shared.activeID)
        saved = SavedLinksStore.all(profileID: ProfileStore.shared.activeID)
        status = "Saved."
    }

    private func playSaved(_ entry: SavedLinksStore.Entry) {
        // #81: a magnet bound to an exact file replays THAT file directly, skipping re-resolution and the
        // Cinemeta re-match (which could land on a different show / re-show the picker / play the biggest
        // file). Direct/debrid links and not-yet-bound magnets fall through to the normal resolve path.
        if entry.isMagnet, !PlaybackSettings.torrentsDisabled,
           let infoHash = entry.infoHash, let fileIdx = entry.fileIdx,
           let url = URL(string: "\(StremioServer.base)/\(infoHash)/\(fileIdx)") {
            if let magnet = LinkOpener.parseMagnet(entry.link) {
                LinkOpener.warmUp(magnet)   // re-create the torrent on the server so the file endpoint is ready
            }
            dismiss()
            presenter.request = PlaybackRequest(url: url, title: entry.name, torrent: true)
            return
        }
        input = entry.link
        play()
    }

    private func removeSaved(_ entry: SavedLinksStore.Entry) {
        SavedLinksStore.remove(entry.id, profileID: ProfileStore.shared.activeID)
        saved = SavedLinksStore.all(profileID: ProfileStore.shared.activeID)
    }

    /// The multi-file magnet picker: each video file in the pack as a focusable row (name + size).
    @ViewBuilder private func filePicker(_ files: [MovieFileChooser.MagnetFile]) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.lg) {
            Text("Pick a file")
                .font(Theme.Typography.sectionTitle)
                .foregroundStyle(Theme.Palette.textPrimary)
            Text("Check the file and quality before playing.")
                .font(Theme.Typography.body)
                .foregroundStyle(Theme.Palette.textSecondary)
            ScrollView {
                VStack(spacing: Theme.Space.md) {
                    ForEach(files) { file in
                        Button {
                            guard magnetFiles.owns(file.request) else { return }
                            guard magnetFiles.permits(file.request) else {
                                status = String(localized: "The selection changed. Select the link again.")
                                magnetFiles.cancel()
                                return
                            }
                            if let link = magnetLink {   // #81: bind the saved magnet to this chosen file
                                SavedLinksStore.bindPlayedFile(magnetLink: link, playURL: file.url,
                                                               profileID: ProfileStore.shared.activeID)
                            }
                            guard magnetFiles.consume(file.request) else { return }
                            dismiss()
                            presenter.request = PlaybackRequest(url: file.url, title: file.name, torrent: true)
                            Task { await PlayedLinkLibrary.savePlayedTorrent(displayName: file.name) }   // #81
                        } label: {
                            HStack(spacing: Theme.Space.md) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("File \(file.id + 1) · \(file.name)\(file.qualityHint)").lineLimit(2)
                                    if file.sizeBytes > 0 {
                                        Text(ByteCountFormatter.string(fromByteCount: file.sizeBytes, countStyle: .file))
                                            .font(Theme.Typography.label)
                                            .foregroundStyle(Theme.Palette.textSecondary)
                                    }
                                }
                                Spacer(minLength: Theme.Space.md)
                                Image(systemName: "play.fill")
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(RowFocusStyle())
                    }
                }
            }
            Button("Back") {
                guard let request = files.first?.request, magnetFiles.owns(request) else { return }
                magnetFiles.cancel()
                magnetLink = nil
            }
                .buttonStyle(ChipButtonStyle(selected: false))
        }
    }
}

enum LinkOpener {
    struct Magnet {
        let infoHash: String
        let name: String?
        let trackers: [String]
    }

    static func parseMagnet(_ text: String) -> Magnet? {
        guard let comps = URLComponents(string: text), comps.scheme?.lowercased() == "magnet" else { return nil }
        var hash: String?
        var name: String?
        var trackers: [String] = []
        for item in comps.queryItems ?? [] {
            switch item.name.lowercased() {
            case "xt":
                guard let value = item.value, value.lowercased().hasPrefix("urn:btih:") else { break }
                let raw = String(value.dropFirst("urn:btih:".count))
                if raw.count == 40, raw.allSatisfy(\.isHexDigit) {
                    hash = raw.lowercased()
                } else if raw.count == 32 {
                    hash = base32ToHex(raw)
                }
            case "dn": name = item.value
            case "tr": if let t = item.value, !t.isEmpty { trackers.append("tracker:\(t)") }
            default: break
            }
        }
        guard let hash else { return nil }
        return Magnet(infoHash: hash, name: name, trackers: trackers)
    }

    /// #81: re-create the torrent on the embedded server (fire-and-forget) so a saved magnet's already
    /// bound file endpoint `/{infoHash}/{fileIdx}` is ready to serve. The engine ignores peerSearch on a
    /// torrent it already has, so this is a no-op if it's still alive and a cheap re-arm if it was reaped.
    static func warmUp(_ magnet: Magnet) {
        guard !PlaybackSettings.torrentsDisabled,
              let url = URL(string: "\(StremioServer.base)/\(magnet.infoHash)/create") else { return }
        let sources = TorrentTrackers.sources(forHash: magnet.infoHash,
                                              streamSources: nil,
                                              addonTrackers: magnet.trackers)
        let payload: [String: Any] = [
            "torrent": ["infoHash": magnet.infoHash],
            "peerSearch": ["sources": sources, "min": 40, "max": 150],
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        URLSession.shared.dataTask(with: request).resume()
    }

    /// RFC 4648 base32 (the older magnet info-hash encoding) to lowercase hex.
    static func base32ToHex(_ raw: String) -> String? {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var bits = 0
        var value = 0
        var bytes: [UInt8] = []
        for ch in raw.uppercased() {
            guard let idx = alphabet.firstIndex(of: ch) else { return nil }
            value = (value << 5) | idx
            bits += 5
            if bits >= 8 {
                bytes.append(UInt8((value >> (bits - 8)) & 0xFF))
                bits -= 8
            }
        }
        guard bytes.count == 20 else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
