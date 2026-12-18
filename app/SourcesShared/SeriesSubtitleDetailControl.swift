import SwiftUI

/// A pre-play edit of this device's memory. Saving a choice to the profile is a separate player action.
struct SeriesSubtitleDetailControl: View {
    let series: String
    let title: String
    var onFocus: () -> Void = {}
    #if os(tvOS)
    @FocusState private var focused: Bool
    #endif
    @VisibleCore private var core
    @EnvironmentObject private var profiles: ProfileStore

    private struct Confirmation {
        let review: SeriesSubtitleMemory.Review
        let owner: CoreBridge.NativePlaybackReadCapability
    }

    @State private var pending: Confirmation?
    @State private var failed = false
    @State private var visible = false

    private var current: Bool {
        !profiles.needsPicker && !core.playerActive &&
            core.metaDetails?.meta?.type == "series" && core.metaDetails?.meta?.id == series
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            if current, let review = SeriesSubtitleMemory.review(for: series) {
                if review.choice == nil {
                    Label("Subtitles · Profile defaults", systemImage: "captions.bubble")
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textSecondary)
                } else {
                    Button {
                        guard visible, current, SeriesSubtitleMemory.review(for: series) == review,
                              let owner = core.captureNativePlaybackReadCapability(.capture(core: core)),
                              owner.binding.profileID == review.profile else { failed = true; return }
                        failed = false
                        pending = Confirmation(review: review, owner: owner)
                    } label: {
                        Label("Series subtitles · \(review.summary)", systemImage: "captions.bubble")
                    }
                    .buttonStyle(ChipButtonStyle())
                    #if os(tvOS)
                    .focused($focused)
                    .onChange(of: focused) { if focused { onFocus() } }
                    #endif
                    .accessibilityHint("Review the choice for this show or return to profile defaults.")
                    .confirmationDialog("Use profile defaults for subtitles?", isPresented: Binding(
                        get: { pending != nil }, set: { if !$0 { pending = nil } }
                    ), titleVisibility: .visible, presenting: pending) { item in
                        Button("Use profile defaults") {
                            failed = !SeriesSubtitleMemory.reset(item.review, for: series) {
                                visible && current && item.owner.isCurrent()
                            }
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: { item in
                        Text("This clears “\(item.review.summary)” for \(title) on this device. Other shows and devices keep their settings.")
                    }
                    if failed {
                        Text("Couldn’t reset subtitles. Check the current choice and try again.")
                            .font(Theme.Typography.label)
                    }
                }
            }
        }
        .onAppear { visible = true }
        .onDisappear { visible = false; pending = nil; failed = false }
    }
}
