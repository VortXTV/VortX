import SwiftUI

extension WatchTimePlan {
    /// Capture once per projection. If a profile is changing, never fall back to an older
    /// global watch dictionary or the previous viewer's cached Library.
    @MainActor static func current(core: CoreBridge, profiles: ProfileStore, enabled: Bool = true) -> Self {
        guard enabled, !profiles.needsPicker, let profile = profiles.active else { return Self(playback: nil) }
        let owner = PlaybackMutationTarget.capture(core: core)
        guard case .native(let binding?) = owner, binding.profileID == profile.id else { return Self(playback: nil) }
        let playback: VortxJSON, library: VortxJSON?
        if profile.isKids {
            // The private history snapshot is unavailable to Kids. Use only visible playback.
            guard let visible = core.nativePlaybackSnapshot() else { return Self(playback: nil) }
            playback = visible
            library = nil
        } else {
            // Playback and retirement clocks must come from one accepted in-memory revision.
            guard let reader = core.captureNativePlaybackReadCapability(owner),
                  let snapshot = core.historyFileSnapshot(for: reader) else { return Self(playback: nil) }
            playback = snapshot.playback
            library = snapshot.library
        }
        let plan = Self(playback: playback, library: library,
                        previews: core.boardRows.flatMap(\.items), detail: core.metaDetails?.meta)
        guard owner.stillOwnsCurrentContext(core: core), profiles.activeID == profile.id,
              !profiles.needsPicker else { return Self(playback: nil) }
        return plan
    }
}

/// Time controls never trigger file checks. Reuse the store's Ready result until the
/// completed inventory, viewer, foreground state or mounted Mac drives change.
struct DownloadTimeQuery: Equatable {
    let profile: UUID?
    let owner: PlaybackMutationTarget
    let completed: [DownloadRecord]
    let enabled: Bool
    let volumeRevision: Int

    @MainActor init(core: CoreBridge, profiles: ProfileStore, store: DownloadStore, active: Bool) {
        profile = profiles.activeID
        owner = PlaybackMutationTarget.capture(core: core)
        enabled = active && store.permitsLibrary
        completed = enabled ? store.records.filter { $0.state == .completed } : []
        #if os(macOS)
        volumeRevision = MacDownloadLocations.shared.volumeRevision
        #else
        volumeRevision = 0
        #endif
    }
}

private extension FinishWithin {
    var label: String {
        self == .off ? String(localized: "Off") : String(localized: "\(rawValue) min")
    }
}

struct FinishWithinBar: View {
    @Binding var limit: FinishWithin
    var timedTitles: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            #if os(tvOS)
            HStack(spacing: Theme.Space.sm) {
                Label("Finish within", systemImage: "clock")
                    .font(Theme.Typography.label)
                ForEach(FinishWithin.allCases, id: \.self) { option in
                    Button(option.label) { limit = option }
                        .buttonStyle(ChipButtonStyle(selected: limit == option))
                        .accessibilityLabel(Text("Finish within · \(option.label)"))
                        .accessibilityAddTraits(limit == option ? .isSelected : [])
                }
            }
            #else
            Menu {
                Picker("Finish within", selection: $limit) {
                    ForEach(FinishWithin.allCases, id: \.self) { option in
                        Text(option.label).tag(option)
                    }
                }
            } label: {
                Label("Finish within · \(limit.label)", systemImage: "clock")
            }
            .buttonStyle(ChipButtonStyle(selected: limit != .off, menu: true))
            #endif
            if limit != .off {
                VStack(alignment: .leading, spacing: 2) {
                    if let timedTitles {
                        if timedTitles == 0 { Text("No timed titles fit.") }
                        Text("Series use the current episode only.")
                    }
                    Text("Finished videos use their full runtime.")
                }
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .foregroundStyle(Theme.Palette.textPrimary)
    }
}

struct UnknownDurationHeading: View {
    let count: Int
    var body: some View {
        Text("Duration unknown (\(count))")
            .font(Theme.Typography.cardTitle)
            .foregroundStyle(Theme.Palette.textPrimary)
            .accessibilityAddTraits(.isHeader)
            .padding(.horizontal, Theme.Space.screenInset)
            .padding(.top, Theme.Space.md)
    }
}

func watchTimeLabel(_ milliseconds: UInt64) -> String {
    let minutes = milliseconds == 0 ? 0 : Int64((milliseconds - 1) / 60_000 + 1)
    return Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
}

struct DownloadTimeSummary: View {
    let offline: WatchTimePlan.Offline
    @Binding var limit: FinishWithin
    let checking: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            if offline.playableMS > 0 {
                Text("Playable offline · \(watchTimeLabel(offline.playableMS))")
                    .font(Theme.Typography.cardTitle)
                    .foregroundStyle(Theme.Palette.textPrimary)
            }
            if offline.knownMS > 0 {
                Text("Known time left across all ready downloads · \(watchTimeLabel(offline.knownMS))")
                    .font(Theme.Typography.body)
                    .foregroundStyle(Theme.Palette.textPrimary)
            }
            if offline.unknownCount > 0 {
                Text("Ready downloads with unknown duration · \(offline.unknownCount)")
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textSecondary)
            }
            if checking || !offline.readyIDs.isEmpty || limit != .off {
                FinishWithinBar(limit: $limit)
                if !checking, limit != .off, !offline.remaining.values.contains(where: limit.includes) {
                    Text("No timed downloads fit.")
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textSecondary)
                }
            }
        }
    }
}

struct DownloadTimeLabel: View {
    let record: DownloadRecord
    let offline: WatchTimePlan.Offline

    var body: some View {
        if offline.checked, record.state == .completed {
            Group {
                if !offline.readyIDs.contains(record.id) {
                    Text("Unavailable offline")
                } else if let time = offline.remaining[record.id] {
                    Text("\(watchTimeLabel(time)) left")
                } else {
                    Text("Duration unknown")
                }
            }
            .font(Theme.Typography.label)
            .foregroundStyle(Theme.Palette.textSecondary)
        }
    }
}
