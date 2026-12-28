import Combine
import SwiftUI

extension PlaybackInfo {
    /// Advertised metadata belongs in a separate section, captured just once per
    /// presentation. Only an exact, unique match can name the supplying add-on.
    @MainActor static func sourceRows(title: String, stream: CoreStream?,
                                      groups: [CoreStreamSourceGroup], url: URL? = nil,
                                      installation: String? = nil, profile: String = "") -> [(String, String)] {
        var rows: [(String, String)] = []
        func add(_ key: String, _ name: String?, _ description: String? = nil) {
            guard let line = AddonSourceDisplay.lines(name: name, description: description,
                filename: nil).first(where: { !$0.contains("/") && !$0.contains("\\") }) else { return }
            rows.append((key, AddonDisplayText.isolate(String(line.withoutDisplayIsolates.prefix(128)))))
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
    var outputRows: @MainActor ((Int) -> Void) -> [(String, String)] = ApplePlaybackOutput.rows
    var observeOutput: @MainActor (@escaping @MainActor () -> Void) -> AnyCancellable? = ApplePlaybackOutput.observeChanges
    let currentPlayer: @MainActor () -> (any PlayerEngine)?

    func refresh(_ owner: PlaybackInfoOwner, source: [(String, String)] = [],
                 history: PlaybackMeterHistory = PlaybackMeterHistory(),
                 now: Double = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard !Task.isCancelled, let player = currentPlayer(), PlaybackInfoOwner(player) == owner else {
            history.reset()
            if sample?.owner == owner { sample = nil }
            return false
        }
        var reading: PlaybackMeterInput?
        let capture: (PlaybackMeterInput) -> Void = { reading = $0 }
        var rows: [(String, String)]
        switch player {
        case let av as AVPlayerEngineController: rows = av.playbackStats(readMeter: capture)
        case let mpv as MPVMetalViewController: rows = mpv.playbackStats(readMeter: capture)
        #if VORTX_AETHER_ENGINE
        case let adapter as AetherEngineController: rows = adapter.playbackStats(readMeter: capture)
        #endif
        default: rows = player.playbackStats()
        }
        var routeStamp: Int?
        if !rows.isEmpty, !rows.contains(where: { $0.0 == "Output route" }) {
            rows += outputRows { routeStamp = $0 }
        }
        guard !Task.isCancelled, PlaybackInfoOwner(currentPlayer()) == owner else {
            history.reset()
            if sample?.owner == owner { sample = nil }
            return false
        }
        var sections = PlaybackInfo.sections(rows.isEmpty ? [] : rows + source)
        if !rows.isEmpty, let reading {
            // Only the allowlisted output facts can invalidate a route. Never
            // retain the title, release or other identifying source fields.
            let fields = ["Output route", "System output", "Session format", "Device rate", "Video path",
                          "Audio driver", "Audio output", "Video decoder", "Renderer range", "Speed"]
            let output = rows.compactMap { fields.contains($0.0) ? $0.0 + "=" + $0.1 : nil }
            let meters = history.sample(reading, output: output, routeStamp: routeStamp, now: now,
                                        thermal: ProcessInfo.processInfo.thermalState)
            sections.insert(contentsOf: meters, at: 0)
        } else {
            history.reset()
        }
        let next = PlaybackInfoSample(owner: owner, sections: sections)
        if sample != next { sample = next }
        return true
    }

    func observe(_ owner: PlaybackInfoOwner, history: PlaybackMeterHistory = PlaybackMeterHistory()) async {
        guard !Task.isCancelled, PlaybackInfoOwner(currentPlayer()) == owner else { return }
        let source = sourceRows()
        let changes = observeOutput { [weak history] in history?.reset() }
        defer { changes?.cancel(); history.reset() }
        while !Task.isCancelled, refresh(owner, source: source, history: history) {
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
                let primary = ["Playback", "Video", "Source details"]
                let secondary = ["Audio", "Output", "Performance"]
                HStack(alignment: .top, spacing: 22) {
                    column(sections.filter { primary.contains($0.id) })
                    column(sections.filter { secondary.contains($0.id) })
                    column(sections.filter { !primary.contains($0.id) && !secondary.contains($0.id) })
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
                            .accessibilityValue(row.spokenValue)
                        if !row.trend.isEmpty { graph(row.trend) }
                    }
                    if let note = section.note {
                        Text(note)
                            .foregroundStyle(.white.opacity(0.82))
                            .fixedSize(horizontal: false, vertical: true)
                            #if !os(tvOS)
                            .font(.footnote)
                            #endif
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Each bar represents one sample. Gaps stay blank, a measured zero
    /// has a visible baseline, and the adjacent text gives the numeric range.
    private func graph(_ values: [Double?]) -> some View {
        Canvas { context, size in
            let peak = values.compactMap { $0 }.max() ?? 0
            let step = size.width / 31
            for (index, value) in values.reversed().enumerated() {
                guard let value else { continue }
                let height = max(2, peak > 0 ? size.height * value / peak : 0)
                let rect = CGRect(x: size.width - CGFloat(index + 1) * step, y: size.height - height,
                                  width: max(1, step - 2), height: height)
                context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(.white.opacity(0.9)))
            }
        }
        .frame(height: 32)
        .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 4))
        .accessibilityHidden(true)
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
