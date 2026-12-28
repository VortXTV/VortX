import SwiftUI

/// A menu can outlive a profile visit, including a return to the same profile.
struct EpisodeWatchViewer: Equatable, Sendable {
    let target: PlaybackMutationTarget
    let lock: PreparedEpisodePickPolicy.ProfileLock
    let epoch: UUID

    @MainActor static func current(core: CoreBridge) -> Self? {
        let profiles = ProfileStore.shared
        guard !profiles.needsPicker, let profile = profiles.active, profiles.activeID == profile.id,
              !profile.isKids, !ProfileStore.activeIsKids(), !core.playerActive,
              !FullscreenPlaybackGate.shared.playerActive,
              let epoch = LegacyWatchOwnership.captureApplicationEpoch() else { return nil }
        let target = PlaybackMutationTarget.capture(core: core)
        guard case .native(let binding?) = target, binding.profileID == profile.id,
              target.stillOwnsCurrentContext(core: core) else { return nil }
        return Self(target: target, lock: .init(profileID: profile.id, pin: profile.pin, isKids: profile.isKids),
                    epoch: epoch)
    }

    @MainActor func isCurrent(core: CoreBridge) -> Bool { self == Self.current(core: core) }
}

struct EpisodeWatchReview: Identifiable {
    let id = UUID()
    let plan: EpisodeWatchPrefix
    let viewer: EpisodeWatchViewer
    let title: String
    let save: @MainActor () async throws -> Void
}

struct EpisodeWatchPrefixButton: View {
    let core: CoreBridge
    let title: String
    let video: CoreVideo
    @Binding var review: EpisodeWatchReview?
    @ObservedObject var action: ProfileMutationPresentation
    let begin: () -> Bool

    var body: some View {
        if let season = video.season, season > 0, let episode = video.episode, episode > 0,
           let date = ReleaseAgenda.automaticEpisodeDate(video.released), date <= Date(),
           let viewer = EpisodeWatchViewer.current(core: core) {
            Button {
                guard !action.isRunning, review == nil, viewer.isCurrent(core: core), begin() else { return }
                action.start(operation: {
                    do {
                        let result = try await core.reviewEpisodeWatchPrefix(video, title: title, viewer: viewer)
                        guard !Task.isCancelled, viewer.isCurrent(core: core) else { return false }
                        review = result
                        return true
                    } catch { return false }
                }, failureMessage: {
                    String(localized: "Couldn’t verify these episodes. Check the series and active profile, then try again.")
                })
            } label: {
                Label("Mark watched through this episode", systemImage: "checklist")
            }
            .disabled(action.isRunning || review != nil)
        }
    }
}

/// Present on the stable list container. A lazy row or its context menu can disappear
/// while the review is being prepared. No row needs its own dialog or history snapshot.
struct EpisodeWatchPrefixConfirmation: ViewModifier {
    let core: CoreBridge
    let title: String
    let available: Bool
    @Binding var review: EpisodeWatchReview?
    @ObservedObject var action: ProfileMutationPresentation

    func body(content: Content) -> some View {
        let viewer = available ? EpisodeWatchViewer.current(core: core) : nil
        let visible = review.flatMap { $0.title == title && $0.viewer == viewer ? $0 : nil }
        return content
            .alert("Mark watched through this episode", isPresented: Binding(
                get: { visible != nil }, set: { if !$0 { review = nil } }
            ), presenting: visible) { item in
                if !item.plan.ids.isEmpty {
                    Button("Mark watched") {
                        guard available, item.viewer.isCurrent(core: core), item.title == title else { return }
                        action.start(operation: {
                            do { try await item.save(); return true }
                            catch { return false }
                        }, failureMessage: {
                            String(localized: "Couldn’t confirm the update. Check the episode list and your history before trying again.")
                        })
                    }
                    Button("Cancel", role: .cancel) {}
                } else {
                    Button("OK", role: .cancel) {}
                }
            } message: { review in
                message(review)
            }
            .onValueChange(of: viewer) { _ in review = nil; action.cancel() }
            .onValueChange(of: title) { _ in review = nil; action.cancel() }
            .onDisappear { review = nil }
    }

    private func message(_ review: EpisodeWatchReview) -> Text {
        let count = review.plan.ids.count
        let season = review.plan.season, episode = review.plan.episode
        guard count > 0 else {
            return Text("No eligible episodes to mark through S\(season) E\(episode). Your existing history stays unchanged.")
        }
        let question = count == 1
            ? String(localized: "Mark 1 episode through S\(season) E\(episode) as watched?")
            : String(localized: "Mark \(count) episodes through S\(season) E\(episode) as watched?")
        let scope = review.plan.hasGaps
            ? String(localized: "There are gaps in the list. Only verified, released episodes are included.")
            : String(localized: "Only listed, released episodes are included. Some seasons may be incomplete.")
        let history = String(localized: "Your saved progress and previous choices stay unchanged.")
        return Text(verbatim: [question, scope, history].joined(separator: "\n\n"))
    }
}
