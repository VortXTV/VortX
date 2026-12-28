import SwiftUI

/// The "I'm watching this" detail-page action: tell Trakt you are watching this RIGHT NOW, somewhere
/// VortX cannot see. A cinema, a friend's TV, a broadcast.
///
/// Cross-platform by construction (iPhone / iPad / Mac / Apple TV): it lives in `SourcesShared`, which is
/// compiled into every app target, and both detail pages mount this same view, so there is no per-platform
/// copy to keep in step.
///
/// DORMANCY: renders nothing unless Trakt is configured, connected, the user turned the action on, and the
/// title carries an id Trakt can match. On the shipped credential-less build it is invisible and silent.
///
/// It never fires by itself. In-app playback is already covered end to end by the scrobble path, which
/// owns every play VortX can observe; this exists only for the plays it cannot.
struct TraktCheckinChip: View {
    let expectedID: String
    let expectedType: String
    /// Season + episode of the episode to check into. Series only: Trakt checks into an EPISODE, never a
    /// whole show, so a series page passes the same episode its Play button would start, and the chip
    /// hides when none has resolved. Movies pass nil.
    var season: Int?
    var episode: Int?
    var videoID: String?
    @ObservedObject private var playback = FullscreenPlaybackGate.shared

    @EnvironmentObject private var core: CoreBridge
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var model = TraktCheckinModel.shared

    /// Default MUST stay `false` to match `ExternalSyncToggle.traktCheckin`'s documented default, or a
    /// never-touched switch and the runtime gate would disagree.
    @AppStorage(ExternalSyncToggle.traktCheckin) private var enabled = false

    private struct Prompt {
        let confirmation: TraktCheckinModel.Confirmation
        let receipt: TrackerCheckInReceipt
    }
    @State private var prompt: Prompt?
    @State private var endPrompt: Prompt?
    @State private var request: Task<Void, Never>?
    @State private var showConflict = false
    @State private var errorMessage: String?
    @State private var showError = false

    var body: some View {
        if enabled, TraktAuth.storedSessionID != nil, let meta = core.metaDetails?.advisoryMetadata,
           meta.id == expectedID, meta.type == expectedType, stillDisplayed {
            let isSeries = EpisodePlaybackIdentity.usesSeriesLifecycle(type: meta.type)
            let key = TraktCheckinModel.key(id: meta.id, season: season, episode: episode)
            if TraktCheckinModel.canOffer(isSeries: isSeries, season: season, episode: episode),
               let displayed = TraktCheckinModel.confirmation(key: key) {
                let active = model.isActive(key) ? model.active?.receipt : nil
                let isActive = active != nil
                Button {
                    if let active { endPrompt = Prompt(confirmation: displayed, receipt: active) }
                    else { act(meta, isSeries: isSeries, active: nil, displayed: displayed) }
                } label: {
                    Label(label(isActive: isActive), systemImage: isActive ? "eye.fill" : "eye")
                }
                .buttonStyle(ChipButtonStyle(selected: isActive))
                .disabled(model.working)
                .onDisappear { retire() }
                .onValueChange(of: scenePhase) { if $0 == .background { retire() } }
                .onValueChange(of: displayed) { _ in retire() }
                .onValueChange(of: videoID) { _ in retire() }
                .confirmationDialog("End Trakt check-in?", isPresented: Binding(
                    get: { endPrompt != nil }, set: { if !$0 { endPrompt = nil } }
                ), titleVisibility: .visible, presenting: endPrompt) { shown in
                    Button("End Trakt check-in", role: .destructive) {
                        guard shown.confirmation == displayed, active == shown.receipt, scenePhase == .active else { return }
                        act(meta, isSeries: isSeries, active: shown.receipt, displayed: shown.confirmation)
                    }
                    Button("Cancel", role: .cancel) {}
                } message: { _ in
                    Text("Trakt may save your current progress when you end a check-in early.")
                }
                .alert("Already watching something", isPresented: $showConflict, presenting: prompt) { shown in
                    Button("Keep it", role: .cancel) { prompt = nil }
                    Button("Replace on Trakt", role: .destructive) { replace(meta, isSeries: isSeries, displayed: displayed, shown: shown) }
                } message: { shown in
                    Text(conflictMessage(until: shown.receipt.expiresAt))
                }
                .alert("Trakt check-in", isPresented: $showError) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(errorMessage ?? "Trakt could not be reached.")
                }
            }
        }
    }

    private func label(isActive: Bool) -> String {
        guard isActive else {
            if let season, let episode { return String(localized: "Check in on Trakt · S\(season) E\(episode)") }
            return String(localized: "Check in on Trakt")
        }
        if let until = model.active?.expiresAt {
            return String(localized: "Trakt · Watching until \(until.formatted(date: .omitted, time: .shortened))")
        }
        return String(localized: "Trakt · Watching")
    }

    /// The conflict copy names the obstacle and its clock, so "Check in here" is a decision rather than a
    /// guess. The vaguer no-expiry wording is used when Trakt did not tell us when the slot frees.
    private func conflictMessage(until: Date?) -> String {
        guard let until else {
            return String(localized: "Replacing your current Trakt check-in ends it and may save its progress.")
        }
        return String(localized: "Your Trakt check-in lasts until \(until.formatted(date: .omitted, time: .shortened)). Replacing it may save progress.")
    }

    private var stillDisplayed: Bool {
        guard !playback.playerActive, !core.playerActive, let details = core.metaDetails,
              let selection = details.selected, selection.liveProvider == nil, selection.metaPath.resource == "meta",
              selection.metaPath.id == expectedID, selection.metaPath.type == expectedType,
              let meta = details.advisoryMetadata, meta.id == expectedID, meta.type == expectedType,
              meta.showDetailCredits, meta.permitsRelease,
              meta.behaviorHints?.hasScheduledVideos != true,
              let target = TrackerRatingTarget(catalogID: expectedID, type: expectedType,
                                               season: season, episode: episode) else { return false }
        guard target.isSeries else { return videoID == nil }
        guard let videoID, let videos = meta.videos else { return false }
        return target.matches(videoID: videoID, rows: videos.map {
            ($0.id, $0.season, $0.episode, $0.permitsDetailPreview && $0.permitsRelease && $0.labelScope.allows(expectedID))
        })
    }

    private func retire() {
        request?.cancel()
        request = nil
        prompt = nil
        endPrompt = nil
        showConflict = false
        showError = false
        errorMessage = nil
    }

    private func act(_ meta: CoreMetaItem, isSeries: Bool, active: TrackerCheckInReceipt?, displayed: TraktCheckinModel.Confirmation) {
        request = Task {
            guard !Task.isCancelled, stillDisplayed else { return }
            if let active {
                if !(await model.cancelActive(confirmation: displayed, receipt: active)) {
                    explainExpiry(active, displayed: displayed)
                }
                return
            }
            let outcome = await model.checkIn(confirmation: displayed, id: meta.id, isSeries: isSeries,
                                              season: season, episode: episode, title: meta.name)
            handle(outcome, displayed: displayed)
        }
    }

    private func replace(_ meta: CoreMetaItem, isSeries: Bool, displayed: TraktCheckinModel.Confirmation, shown: Prompt) {
        guard shown.confirmation == displayed, prompt?.receipt == shown.receipt else { return }
        prompt = nil
        request = Task {
            guard !Task.isCancelled, stillDisplayed else { return }
            let outcome = await model.replaceActive(confirmation: displayed, receipt: shown.receipt, id: meta.id,
                                                    isSeries: isSeries, season: season, episode: episode)
            if outcome == .unavailable {
                explainExpiry(shown.receipt, displayed: displayed)
            } else {
                handle(outcome, displayed: displayed)
            }
        }
    }

    private func explainExpiry(_ receipt: TrackerCheckInReceipt, displayed: TraktCheckinModel.Confirmation) {
        guard scenePhase == .active, !Task.isCancelled, stillDisplayed,
              TraktCheckinModel.confirmation(key: displayed.item) == displayed else { return }
        errorMessage = receipt.valid()
            ? String(localized: "Couldn’t confirm the change. Check Trakt before trying again.")
            : String(localized: "This confirmation is out of date. Check Trakt before trying again.")
        showError = true
    }

    private func handle(_ outcome: TraktCheckinOutcome, displayed: TraktCheckinModel.Confirmation) {
        guard !Task.isCancelled else { return }
        switch outcome {
        case .checkedIn:
            // The chip's own label flips to "Watching until …", which is the confirmation. No extra popup.
            break
        case .conflict(let receipt):
            prompt = Prompt(confirmation: displayed, receipt: receipt)
            showConflict = true
        case .failed(let message):
            errorMessage = message
            showError = true
        case .unavailable:
            // The action should not have been offered; saying nothing beats a popup the user cannot act on.
            break
        }
    }
}
