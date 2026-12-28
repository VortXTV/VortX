import SwiftUI

private struct MovieWatchProjectionKey: EnvironmentKey {
    static let defaultValue = MovieWatchProjection.empty
}

extension EnvironmentValues {
    var movieWatchCounts: MovieWatchProjection {
        get { self[MovieWatchProjectionKey.self] }
        set { self[MovieWatchProjectionKey.self] = newValue }
    }
}

/// The window owns viewer admission. Poster cells receive a value, never a
/// subscription to profile changes or a reader for playback history.
struct MovieWatchScope: ViewModifier {
    let playerActive: Bool
    @Environment(\.scenePhase) private var phase
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @ObservedObject private var counts = MovieWatchCounts.shared
    @ObservedObject private var watched = WatchedIndex.shared
    @ObservedObject private var home = HomeCatalogueStore.shared

    private var snapshot: MovieWatchProjection {
        guard phase == .active, !playerActive, let viewer = feedback.viewer,
              case .native(let binding?) = viewer.target else { return .empty }
        return counts.projection(watched: watched.filmMarks(for: binding.profileID),
                                 hidden: home.layout.watching.visibility == .hide)
    }

    func body(content: Content) -> some View {
        content.environment(\.movieWatchCounts, snapshot)
    }
}

struct MovieWatchCountSettings: View {
    let target: PlaybackMutationTarget
    let hidden: Bool
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @ObservedObject private var counts = MovieWatchCounts.shared
    @State private var confirmation: RecommendationFeedback.Viewer?
    @State private var failed = false

    var body: some View {
        if let viewer = feedback.viewer, viewer.target == target,
           CoreBridge.shared.isUnrestrictedActiveAdult(target) {
            let enabled = counts.enabled(for: viewer)
            Button {
                if enabled { confirmation = viewer }
                else { failed = !counts.setEnabled(true, for: viewer) }
            } label: {
                Label("Count movie rewatches", systemImage: enabled ? "checkmark.circle.fill" : "circle")
            }
            .buttonStyle(ChipButtonStyle(selected: enabled))
            .accessibilityValue(enabled ? Text("On") : Text("Off"))
            .confirmationDialog("Erase movie counts?", isPresented: Binding(
                get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
            ), titleVisibility: .visible, presenting: confirmation) { original in
                Button("Turn off and erase counts", role: .destructive) {
                    failed = !counts.setEnabled(false, for: original)
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("This removes this profile’s movie counts from this device. Your watch history stays unchanged.")
            }
            Text("Count completed plays for this profile on this device from now on. A badge appears after two plays. Private playback and imported history are excluded.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            if enabled && hidden {
                Text("Counts are hidden while Watched on Home is set to Hide.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            }
            if failed {
                Text("Couldn’t change movie counts. Check your profile and try again.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.warn)
            }
        }
    }
}

struct MovieWatchBadge: View {
    let count: Int

    static func label(_ count: Int) -> String {
        String(localized: "Watched \(count) times on this device")
    }

    static func title(_ title: String, count: Int?) -> String {
        guard let count else { return title }
        return [title, label(count)].joined(separator: ", ")
    }

    var body: some View {
        Text(verbatim: "×" + count.formatted())
            .font(.caption2.weight(.bold).monospacedDigit())
            .lineLimit(1).minimumScaleFactor(0.75)
            .foregroundStyle(.white)
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(.black.opacity(0.87), in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(0.5), lineWidth: 1))
            .padding(6)
            .accessibilityLabel(Text(Self.label(count)))
            .privacySensitive()
            .allowsHitTesting(false)
    }
}

struct MovieWatchDetail: View {
    let type: String
    let id: String
    @Environment(\.movieWatchCounts) private var counts

    var body: some View {
        if let count = counts.count(type: type, id: id) {
            Label(MovieWatchBadge.label(count), systemImage: "repeat")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                .privacySensitive()
        }
    }
}
