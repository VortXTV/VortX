import SwiftUI

/// Pre-download quality / language / size picker (#30 follow-up). Before a download starts, the user sees
/// the SAME ranked candidate sources the play path would choose from - each with its resolution, advertised
/// audio language(s), and estimated file size - and taps the exact one to save. Tapping a source starts its
/// download only. A different source requires a new tap.
///
/// iOS + macOS only (this file lives in SourcesiOS); Apple TV uses its own detail-page "Download best" path.
/// Self-contained: it takes a `DownloadPickerRequest` (the same ranking inputs the manual download path
/// already computes) and reuses the shared machinery end to end - `StreamRanking` for ranking + the
/// resolution / size / language readouts, `DebridCoordinator` + `prepareTorrentStream` to resolve a link,
/// and `DownloadManager` for the transfer. It never re-implements the transfer layer and writes nothing to
/// the account / `libraryItem` documents (a download is device-local).
///
/// WIRING (a later pass owns the entry point; this sheet is presentation-only): hold an optional
/// `@State var downloadPicker: DownloadPickerRequest?`, attach `.downloadQualityPicker($downloadPicker)` to
/// the detail / episode source list, and set it from a "Download..." action, building the request from the
/// SAME values the manual download path passes to `StreamRanking.best`: the display groups, the remembered
/// quality (continuity), the source pin, the confirmed cached-debrid hashes, the `PlaybackMeta`, and (for a
/// series) the `DebridEpisode`.
struct DownloadQualityPickerView: View {
    let request: DownloadPickerRequest
    @Environment(\.dismiss) private var dismiss
    @State private var selection: CoreStream?
    @State private var startFailed = false

    @ObservedObject private var settings = DownloadTripSettings.shared

    private var candidates: [CoreStream] {
        guard request.owner.isCurrent, request.owner.ownsDevice, DownloadStore.shared.permitsLibrary else { return [] }
        return settings.candidates(request.groups, meta: request.meta, continuity: request.continuity,
                                   pin: request.pin, cached: request.providers.hashes)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().overlay(Theme.Palette.hairline)
            if request.groups.contains(where: { $0.streams.contains { $0.mediaServerPlaybackURL != nil } }) {
                Text("Personal server sources are playback only. Download permission could not be verified.")
                    .font(Theme.Typography.label).padding(Theme.Space.md)
            }
            if candidates.isEmpty {
                emptyState
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: Theme.Space.sm) {
                        ForEach(Array(candidates.enumerated()), id: \.offset) { index, stream in
                            sourceRow(stream, isRecommended: index == 0)
                        }
                        footnote
                    }
                    .disabled(selection != nil)
                    .padding(Theme.Space.md)
                }
            }
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .task(id: selection) {
            guard let chosen = selection, candidates.contains(chosen) else { selection = nil; return }
            let started = await DownloadPickCoordinator.startDownload(
                chosen: chosen, providers: request.providers,
                meta: request.meta, episode: request.episode, owner: request.owner,
                episodeReleaseDate: request.episodeReleaseDate, minimum: settings.minimum(for: request.meta))
            guard !Task.isCancelled else { return }
            selection = nil
            if started { dismiss() } else { startFailed = true }
        }
        .alert("Couldn't start this download", isPresented: $startFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check Downloads for an existing transfer or choose another source here.")
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.md) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Choose a download").accessibilityAddTraits(.isHeader)
                    .font(Theme.Typography.sectionTitle)
                    .foregroundStyle(Theme.Palette.textPrimary)
                Text(verbatim: (request.subtitle ?? request.meta.name).addonDisplayText)
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: Theme.Space.md)
            if selection != nil { ProgressView() }
            Button("Done") { dismiss() }
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.accent)
        }
        .padding(.horizontal, Theme.Space.md)
        .padding(.vertical, Theme.Space.md)
    }

    // MARK: Source row

    /// One tappable candidate: source name, its quality tags, and a meta line with the advertised audio
    /// language(s) and the estimated file size. The first (best) row is badged "Recommended".
    private func sourceRow(_ stream: CoreStream, isRecommended: Bool) -> some View {
        Button {
            guard selection == nil else { return }
            selection = stream
        } label: {
            HStack(alignment: .top, spacing: Theme.Space.md) {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 26))
                    .foregroundStyle(Theme.Palette.accent)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: Theme.Space.xs) {
                        Text(verbatim: stream.name?.addonDisplayText ?? String(localized: "Source"))
                            .font(Theme.Typography.cardTitle)
                            .foregroundStyle(Theme.Palette.textPrimary)
                            .lineLimit(2)
                        if isRecommended { recommendedBadge }
                    }
                    let tags = StreamRanking.sourceDetail(stream).tags
                    if !tags.isEmpty {
                        Text(tags)
                            .font(Theme.Typography.label)
                            .foregroundStyle(Theme.Palette.textSecondary)
                            .lineLimit(1)
                    }
                    Text(metaLine(stream))
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: Theme.Space.sm)
            }
            .padding(Theme.Space.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            // Shared list-row glass (flat shadow, card-weight fill) instead of a hand-rolled surface1 +
            // hairline plate; the preset's own 1px top highlight replaces the stroke. Matches the stream
            // rows on the detail screen. The accent "Recommended" badge keeps its solid fill: meaning surface.
            .vortxGlassListRow(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var recommendedBadge: some View {
        Text("Recommended")
            .font(Theme.Typography.eyebrow)
            .textCase(.uppercase)
            .foregroundStyle(Theme.Palette.onAccent)
            .padding(.horizontal, Theme.Space.xs)
            .padding(.vertical, 2)
            .vortxGlassControl(in: Capsule(style: .continuous), active: true)
    }

    /// The audio-language + estimated-size line. Languages are the codes the source text advertises (via the
    /// ranker's own detector, so no duplicate parsing), localized to display names; size is the add-on's
    /// advertised figure, or "Size unknown" when none was given (so the row never looks empty).
    private func metaLine(_ stream: CoreStream) -> String {
        var parts: [String] = []
        if let languages = languageText(stream) { parts.append(languages) }
        parts.append(StreamRanking.sizeText(stream) ?? String(localized: "Size unknown"))
        return parts.joined(separator: "  ·  ")
    }

    /// Advertised audio language(s) as display names (at most three), or nil when the source names none.
    private func languageText(_ stream: CoreStream) -> String? {
        let codes = StreamRanking.languageCodesAdvertised(in: StreamRanking.signature(stream))
        let names = codes.compactMap { Locale.current.localizedString(forLanguageCode: $0) }.prefix(3)
        return names.isEmpty ? nil : names.joined(separator: ", ")
    }

    // MARK: Empty + footnote

    private var emptyState: some View {
        VStack(spacing: Theme.Space.sm) {
            Image(systemName: "arrow.down.circle")
                .font(.system(size: 40))
                .foregroundStyle(Theme.Palette.textTertiary)
            Group {
                if settings.quality == .all { Text("No downloadable sources for this title yet.") }
                else { Text("No available source meets your download quality.") }
            }
                .font(Theme.Typography.body)
                .foregroundStyle(Theme.Palette.textSecondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(Theme.Space.xl)
    }

    private var footnote: some View {
        Text("Only the source you choose will download. You can pick another if it fails.")
            .font(Theme.Typography.label)
            .foregroundStyle(Theme.Palette.textTertiary)
            .padding(.top, Theme.Space.xs)
            .padding(.horizontal, Theme.Space.xs)
    }
}

/// The presentation payload for `DownloadQualityPickerView`, carrying the same ranking inputs the manual
/// download path already has in hand. Identifiable so it drives a `.sheet(item:)`.
struct DownloadPickerRequest: Identifiable {
    let id = UUID()
    /// The engine playback identity for the title being downloaded (movie, or a specific series episode).
    let meta: PlaybackMeta
    /// The season/episode for a series download (used to resolve a season-pack debrid link); nil for a movie.
    let episode: DebridEpisode?
    let episodeReleaseDate: Date?
    /// The loaded, display-filtered source groups for this title (the same set the source list shows).
    let groups: [CoreStreamSourceGroup]
    /// Remembered-quality continuity hint, applied to ranking exactly as the play path does.
    let continuity: String?
    /// An applicable source pin, applied to ranking exactly as the play path does.
    let pin: ResolvedPin?
    /// Account-confirmed cached-debrid infohashes, so cached sources rank ahead of uncached peers.
    let providers: DebridProviderSnapshot
    /// Optional heading subtitle (e.g. an "S1E5" episode label); defaults to the title name.
    var subtitle: String?
    /// The account owner of the device when these sources were requested. Their addresses and headers were
    /// resolved for it, so a pick downloads for it and nothing starts once another owner took the device.
    let owner: NativeDownloadOwner

    init(meta: PlaybackMeta, episode: DebridEpisode?, groups: [CoreStreamSourceGroup],
         continuity: String?, pin: ResolvedPin?, providers: DebridProviderSnapshot, subtitle: String? = nil,
         owner: NativeDownloadOwner, episodeReleaseDate: Date? = nil) {
        self.episodeReleaseDate = episodeReleaseDate
        self.meta = meta
        self.episode = episode
        self.groups = groups
        self.continuity = continuity
        self.pin = pin
        self.providers = providers
        self.subtitle = subtitle
        self.owner = owner
    }
}

extension View {
    /// Present the download quality/language/size picker for a bound request. One-line wiring for the entry
    /// point a later pass adds (this file owns the sheet; it does not touch the detail / root views).
    func downloadQualityPicker(_ request: Binding<DownloadPickerRequest?>) -> some View {
        sheet(item: request) { DownloadQualityPickerView(request: $0) }
    }
}

/// The user picked one source, even if it was also recommended. Never give this
/// path another ranked row or keep an observer that can replace a failed transfer.
@MainActor
enum DownloadPickCoordinator {
    static func startDownload(chosen: CoreStream, providers: DebridProviderSnapshot,
                              meta: PlaybackMeta, episode: DebridEpisode?, owner: NativeDownloadOwner,
                              episodeReleaseDate: Date? = nil, minimum: Int = 0) async -> Bool {
        func current() -> Bool {
            !Task.isCancelled && owner.isCurrent && owner.allows(chosen) && !DownloadStore.shared.hasDownload(videoId: meta.videoId)
        }
        guard current(), DownloadSourcePolicy.permits(chosen, episode: episode, minimum: minimum) else { return false }
        let isEpisode = episode != nil || EpisodePlaybackIdentity.isEpisodicContext(
            type: meta.type, season: meta.season, episode: meta.episode, videoID: meta.videoId
        )
        let evidence = providers.evidence(for: chosen)
        let ref: DebridPlaybackRef?
        if isEpisode, chosen.url == nil, episode == nil {
            ref = nil
        } else {
            ref = await DebridCoordinator.shared.resolvedPlaybackRef(
                for: chosen, episode: episode, providerEvidence: evidence, permitsProviderCreate: true)
        }
        guard ref != nil || evidence == nil else { return false }
        guard current(), let url = EpisodePlaybackIdentity.resolvedEpisodeMediaURL(
            isUsenet: chosen.isUsenet, resolvedURL: ref?.url,
            fallbackURL: chosen.playableURL(isEpisode: isEpisode)
        ), DownloadSourcePolicy.permits(chosen, episode: episode, minimum: minimum, resolved: url) else {
            ref?.nativeUsenetLease?.close()
            return false
        }
        if ref == nil, chosen.isTorrent, StremioServer.isCustom,
           !NativeDownloadOwner.isLocalPeer(url.absoluteString, isTorrent: true) {
            _ = prepareTorrentStream(chosen)
        }
        let record = await DownloadManager.shared.download(
            stream: chosen, meta: meta, resolvedURL: url, sourceName: chosen.name,
            qualityText: StreamRanking.signature(chosen), nativeUsenetLease: ref?.nativeUsenetLease,
            nativeOwner: owner, requiresNativeOwner: ref?.nativeUsenetLease != nil, episodeReleaseDate: episodeReleaseDate)
        guard record.state != .failed, let saved = DownloadStore.shared.record(id: record.id) else { return false }
        return saved.state != .failed && saved.matchesPlayback(meta)
    }
}
