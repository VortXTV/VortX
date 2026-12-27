import SwiftUI

extension PlaybackInfo {
    /// Advertised metadata belongs in a separate section, captured just once per
    /// presentation. Only an exact, unique match can name the supplying add-on.
    @MainActor static func sourceRows(title: String, stream: CoreStream?,
                                      groups: [CoreStreamSourceGroup], url: URL? = nil,
                                      installation: String? = nil, profile: String = "") -> [(String, String)] {
        var rows: [(String, String)] = []
        func add(_ key: String, _ name: String?, _ description: String? = nil) {
            guard let line = SourcePresentationPolicy.playerText(name: name, description: description,
                filename: nil).first(where: { !$0.contains("/") && !$0.contains("\\") }) else { return }
            rows.append((key, String(line.prefix(128))))
        }
        add("Now playing", title)
        // Match the Sources panel, including the viewer-scoped installation and
        // the resume identifier that exists only on the mounted copy.
        var mounted = stream
        mounted?.mediaServerResumeID = nil
        let selected = SourcePresentationPolicy.playerSelection(
            groups: groups.map { ($0.id, $0.streams) }, stream: mounted, url: url,
            eligible: { id in
                guard !id.isEmpty else { return false }
                guard let installation else { return true }
                return PlaybackInstallation.token(for: id, profile: profile) == installation
            }, direct: { $0.url.flatMap(URL.init(string:)) }
        )
        if let stream = mounted ?? selected?.row {
            add("Release", stream.name, stream.description)
            if let selected {
                add("Add-on", groups.first { $0.id == selected.id && $0.streams.contains(selected.row) }?.addon)
            }
            if let bytes = stream.behaviorHints?.videoSize, bytes > 0 {
                rows.append(("Size", ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)))
            }
        }
        return rows
    }
}

/// An engine or its physical mount can change without changing the logical request.
struct PlaybackInfoOwner: Equatable {
    private let engine: ObjectIdentifier
    private let load: PlayerLoadToken
    private let generation: UInt64

    @MainActor init?(_ player: (any PlayerEngine)?) {
        guard let player, let load = player.activeLoadToken else { return nil }
        self.engine = ObjectIdentifier(player)
        self.load = load
        switch player {
        case let av as AVPlayerEngineController:
            guard !av.isPictureInPictureActive, !av.isPictureInPictureTransitioning else { return nil }
            generation = av.currentItemGeneration
        case let mpv as MPVMetalViewController:
            guard let entry = mpv.playbackInfoGeneration else { return nil }
            generation = entry
        #if VORTX_AETHER_ENGINE
        case let adapter as AetherEngineController:
            #if os(iOS) || os(tvOS)
            guard !adapter.pictureInPicture.isPictureInPictureActive,
                  !adapter.pictureInPicture.isPictureInPictureTransitioning else { return nil }
            #endif
            guard let mount = adapter.playbackInfoGeneration else { return nil }
            generation = mount
        #endif
        default: return nil
        }
    }
}

struct PlaybackInfoSample: Equatable {
    let owner: PlaybackInfoOwner
    let sections: [PlaybackInfo.Section]
}

/// Both Apple player surfaces use this view. Its task only exists while the
/// panel is presented. Never retain a player across the sleep.
@MainActor struct PlaybackInfoReadout: View {
    @Binding var sample: PlaybackInfoSample?
    var sourceRows: @MainActor () -> [(String, String)] = { [] }
    let currentPlayer: @MainActor () -> (any PlayerEngine)?

    func refresh(_ owner: PlaybackInfoOwner, source: [(String, String)] = []) -> Bool {
        guard !Task.isCancelled, let player = currentPlayer(), PlaybackInfoOwner(player) == owner else {
            if sample?.owner == owner { sample = nil }
            return false
        }
        var rows = player.playbackStats()
        if !rows.isEmpty, !rows.contains(where: { $0.0 == "Output route" }) {
            rows += ApplePlaybackOutput.rows()
        }
        guard !Task.isCancelled, PlaybackInfoOwner(currentPlayer()) == owner else {
            if sample?.owner == owner { sample = nil }
            return false
        }
        let next = PlaybackInfoSample(owner: owner, sections: PlaybackInfo.sections(rows.isEmpty ? [] : rows + source))
        if sample != next { sample = next }
        return true
    }

    func observe(_ owner: PlaybackInfoOwner) async {
        guard !Task.isCancelled, PlaybackInfoOwner(currentPlayer()) == owner else { return }
        let source = sourceRows()
        while !Task.isCancelled, refresh(owner, source: source) {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }

    var body: some View {
        let owner = PlaybackInfoOwner(currentPlayer())
        let sections = sample?.owner == owner ? sample?.sections ?? [] : []
        Group {
            if sections.isEmpty {
                Text("Waiting for playback details…")
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                #if os(tvOS)
                HStack(alignment: .top, spacing: 22) {
                    column(sections.filter { $0.id == "Playback" || $0.id == "Video" || $0.id == "Source details" })
                    column(sections.filter { $0.id != "Playback" && $0.id != "Video" && $0.id != "Source details" })
                }
                #else
                column(sections)
                #endif
            }
        }
        .foregroundStyle(.white)
        .task(id: owner) {
            guard let owner else { sample = nil; return }
            await observe(owner)
        }
        .onDisappear { if sample?.owner == owner { sample = nil } }
    }

    private func column(_ sections: [PlaybackInfo.Section]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(sections) { section in
                VStack(alignment: .leading, spacing: 6) {
                    Text(section.title)
                        .fontWeight(.semibold)
                        .accessibilityAddTraits(.isHeader)
                    Rectangle().fill(.white.opacity(0.24)).frame(height: 1)
                    ForEach(section.rows) { row in
                        field(row)
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel(row.label)
                            .accessibilityValue(row.value)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func field(_ row: PlaybackInfo.Row) -> some View {
        let label = Text(row.label).foregroundStyle(.white.opacity(0.82))
        let value = Text(verbatim: row.value).monospacedDigit().fontWeight(.medium)
        #if os(tvOS)
        HStack(spacing: 8) {
            label.fixedSize()
            Spacer(minLength: 0)
            value.multilineTextAlignment(.trailing).lineLimit(2).minimumScaleFactor(0.86)
        }
        #else
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                label.fixedSize()
                Spacer(minLength: 0)
                value.fixedSize()
            }
            VStack(alignment: .leading, spacing: 3) {
                label
                value.fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.subheadline)
        .padding(.vertical, 2)
        #endif
    }
}
