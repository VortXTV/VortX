import SwiftUI

struct DownloadTripLink: View {
    let list: DownloadTripList
    @ObservedObject private var audience = RecommendationFeedback.shared
    @ObservedObject private var profiles = ProfileStore.shared

    var body: some View {
        if let viewer = DownloadTripViewer.current {
            NavigationLink {
                DownloadTripView(list: list, viewer: viewer)
            } label: {
                switch list {
                case .device: Label("Plan a trip", systemImage: "suitcase")
                case .collection: Label("Collection downloads", systemImage: "checklist")
                case .series: Label("Unwatched downloads", systemImage: "list.number")
                }
            }
            .buttonStyle(ChipButtonStyle(profileTinted: true))
        }
    }
}

extension DownloadTrip.Quality {
    var title: String {
        switch self {
        case .all: return String(localized: "Any quality")
        case .hd: return "720p+"
        case .fullHD: return "1080p+"
        case .ultraHD: return "4K"
        }
    }
}

struct DownloadTripQualityControl: View {
    let current: DownloadTripSettings.Snapshot
    let update: (DownloadTrip.Preferences) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Text("Minimum download quality")
                .font(Theme.Typography.cardTitle)
                .accessibilityAddTraits(.isHeader)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Theme.Space.sm) { options }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: Theme.Space.xs) { options }
            }
            Text("Filters download recommendations and batches on this device. Playback settings stay the same.")
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var options: some View {
        ForEach(DownloadTrip.Quality.allCases, id: \.self) { quality in
            let selected = quality == current.preferences.quality
            Button(quality.title) {
                var next = current.preferences
                next.quality = quality
                update(next)
            }
            .buttonStyle(ChipButtonStyle(selected: selected))
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }
}

/// A synced preference alone cannot authorize removing files. Confirm on this device in the
/// original viewer's acknowledged session, and record when that permission began.
struct DownloadTripSettingsControls: View {
    @ObservedObject private var audience = RecommendationFeedback.shared
    @ObservedObject private var settings = DownloadTripSettings.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @AppStorage(DownloadManager.autoDeleteWatchedDefaultsKey) private var policy = false
    @State private var proposed: DownloadTripSettings.Snapshot?
    @State private var failed = false

    var body: some View {
        if let viewer = DownloadTripViewer.current, let current = settings.read(viewer) {
            let enabled = policy && current.preferences.consent != nil
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                DownloadTripLink(list: .device)
                DownloadTripQualityControl(current: current) { next in
                    failed = !settings.save(next, from: current)
                }
                Button {
                    if enabled { set(false, from: current) }
                    else { proposed = current }
                } label: {
                    if enabled {
                        Label("Auto-delete watched downloads · On", systemImage: "checkmark.circle.fill")
                    } else {
                        Label("Auto-delete watched downloads · Off", systemImage: "circle")
                    }
                }
                .buttonStyle(ChipButtonStyle(selected: enabled))
                .accessibilityAddTraits(enabled ? .isSelected : [])
                if !policy, current.preferences.consent != nil {
                    Button("Revoke permission on this device") { set(false, from: current) }
                        .buttonStyle(ChipButtonStyle())
                }
                Text("Only completed files you downloaded with this profile can be removed. Shared server copies, offline packages and older downloads without owner details stay on the device. Turning this off revokes permission here only.")
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if failed {
                    Text("Couldn’t save your download choices. Reopen this page and try again.")
                        .font(Theme.Typography.label)
                }
            }
            .alert("Delete files after watching?", isPresented: Binding(
                get: { proposed != nil }, set: { if !$0 { proposed = nil } }
            ), presenting: proposed) { previous in
                Button("Delete after watching", role: .destructive) { set(true, from: previous) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("After you finish or mark a movie or episode watched, its download and saved subtitles can be permanently removed for everyone on this device. This includes watched marks from sync. Turning this on also enables the synced setting on other compatible devices. It never starts a download.")
            }
        } else {
            Text("Choose an adult profile to manage download preferences.")
                .foregroundStyle(Theme.Palette.textSecondary)
        }
    }

    private func set(_ enabled: Bool, from snapshot: DownloadTripSettings.Snapshot) {
        var next = snapshot.preferences
        next.consent = enabled ? Date() : nil
        guard settings.save(next, from: snapshot), snapshot.viewer.isCurrent else { failed = true; return }
        // Local revocation must not change another profile's consent.
        if enabled { policy = true }
        failed = false
    }
}

struct DownloadTripBudgetControls: View {
    let current: DownloadTripSettings.Snapshot
    let seriesKey: String?
    let update: (DownloadTrip.Preferences) -> Void

    private var preferences: DownloadTrip.Preferences { current.preferences }
    private func change(_ edit: (inout DownloadTrip.Preferences) -> Void) {
        var next = preferences
        edit(&next)
        update(next)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Trip budget").font(Theme.Typography.cardTitle).accessibilityAddTraits(.isHeader)
            HStack(spacing: Theme.Space.sm) {
                Button("Time") { change { $0.useTime = true } }
                    .buttonStyle(ChipButtonStyle(selected: preferences.useTime))
                    .accessibilityAddTraits(preferences.useTime ? .isSelected : [])
                Button("Size") { change { $0.useTime = false } }
                    .buttonStyle(ChipButtonStyle(selected: !preferences.useTime))
                    .accessibilityAddTraits(!preferences.useTime ? .isSelected : [])
            }
            if preferences.useTime {
                counter(watchTimeLabel(UInt64(preferences.minutes) * 60_000),
                        value: preferences.minutes, range: 15...10_080, step: 15) { value in
                    change { $0.minutes = value }
                }
            } else {
                counter(tripSize(Int64(preferences.megabytes) * 1_000_000),
                        value: preferences.megabytes, range: 250...1_000_000, step: 250) { value in
                    change { $0.megabytes = value }
                }
            }
            if let seriesKey {
                let count = preferences.keep[seriesKey] ?? 0
                Text("Keep next for review").font(Theme.Typography.cardTitle)
                counter(count == 0 ? String(localized: "Off") : String(localized: "\(count) episodes"),
                        value: count, range: 0...20, step: 1) { value in
                    change { $0.keep[seriesKey] = value == 0 ? nil : value }
                }
                Text("Off shows all aired unwatched episodes. Pick a count to refresh this list when you return or a watch is confirmed. Only reviewed transfers that fit the trip count towards your total.")
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func counter(_ title: String, value: Int, range: ClosedRange<Int>, step: Int,
                         set: @escaping (Int) -> Void) -> some View {
        HStack(spacing: Theme.Space.sm) {
            Button { set(max(range.lowerBound, value - step)) } label: {
                Image(systemName: "minus").frame(minWidth: 24, minHeight: 24)
            }
            .buttonStyle(ChipButtonStyle())
            .disabled(value <= range.lowerBound)
            .accessibilityLabel("Decrease")
            .accessibilityValue(title)
            Text(verbatim: title).monospacedDigit().font(Theme.Typography.body)
            Button { set(min(range.upperBound, value + step)) } label: {
                Image(systemName: "plus").frame(minWidth: 24, minHeight: 24)
            }
            .buttonStyle(ChipButtonStyle())
            .disabled(value >= range.upperBound)
            .accessibilityLabel("Increase")
            .accessibilityValue(title)
        }
    }
}

func tripSize(_ bytes: Int64) -> String {
    bytes.formatted(.byteCount(style: .decimal, allowedUnits: [.gb, .mb, .kb, .bytes]))
}
