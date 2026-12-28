import Foundation

/// One explicit subtitle selection. Only plain, locally parsed SRT bytes cross
/// into a player. Neither the share URL nor its login is a subtitle identity.
@MainActor
struct NetworkShareCaptionSelection {
    static func preferred(_ choices: [NetworkShareSubtitle], preferences: TrackPreferences,
                          language: String? = nil) -> NetworkShareSubtitle? {
        guard !choices.isEmpty else { return nil }
        let hearing = preferences.hearing
        let rejected = preferences.rejectTerms.filter { hearing == .auto || $0.lowercased() != "sdh" }
        for hint in language.map({ [$0] }) ?? preferences.subtitleLanguages {
            if let match = NetworkSharePolicy.preferredSubtitle(choices, language: hint, rejected: rejected,
                    preferHearing: hearing == .auto ? nil : hearing == .prefer,
                    canonical: TrackSelector.canonical) { return match }
        }
        return nil
    }

    let player: any PlayerEngine
    let load: PlayerLoadToken
    let owner: PlayerSubtitleAlignmentOwner
    let presentation: SubtitleAlignmentPresentationRequest
    private let captions: NetworkShareCaptions
    private let revision: UInt64
    private let permitted: @Sendable () -> Bool

    init?(captions: NetworkShareCaptions, player: any PlayerEngine, target: PlaybackMutationTarget) {
        guard let load = player.activeLoadToken, let revision = player.subtitleAlignmentRevision,
              let lifetime = player.captureSubtitleContributionLoad(for: load),
              let access = CoreBridge.shared.captureNativePlaybackReadCapability(target),
              let owner = PlayerSubtitleAlignmentOwner.capture(core: .shared, target: target) else { return nil }
        self.player = player
        self.load = load
        self.revision = revision
        self.owner = owner
        self.captions = captions
        let request = SubtitleAlignmentPresentationRequest(player: player, url: "share-caption:" + UUID().uuidString,
                                                           selectsRequestedFile: true)
        presentation = request
        let cancellation = request.preparationCancellation
        permitted = {
            !cancellation.isCancelled && lifetime.isCurrent && captions.isActive && access.isCurrent()
                && LegacyWatchOwnership.applicationEpochIsCurrent(owner.applicationEpoch)
        }
    }

    typealias Mount = @MainActor (PlayerLocalSubtitleSource, String, String,
                                  @escaping (PlayerExternalSubtitleSelectionResult) -> Void) -> UInt64?

    func start(_ choice: NetworkShareSubtitle, timing: SubtitleTimingCoordinator,
               presented: @escaping @MainActor () -> Bool,
               mount: @escaping Mount, registered: @escaping @MainActor (UInt64?) -> Void,
               finished: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        let current: @MainActor () -> Bool = { permitted() && presented() && player.activeLoadToken == load }
        return Task { @MainActor in
            guard !Task.isCancelled, current(), player.subtitleAlignmentRevision == revision else { finished(); return }
            let file: ViewerSubtitleFile.Loaded
            do {
                let bytes = try await NetworkShareStore.shared.readSubtitle(choice, captions: captions, permitted: permitted)
                guard !Task.isCancelled, current() else { finished(); return }
                let permit = permitted
                let title = String(localized: "Network share") + " · " + choice.label
                file = try await Task.detached(priority: .userInitiated) {
                    guard permit() else { throw CancellationError() }
                    return try ViewerSubtitleFile.load(bytes, fileName: title, permitsUse: permit).get()
                }.value
            } catch {
                if !Task.isCancelled, current(), player.subtitleAlignmentRevision == revision {
                    timing.viewerFileNotice(SubtitleTimingContract.N_FILE_UNREADABLE)
                }
                finished()
                return
            }
            guard !Task.isCancelled, current(), player.subtitleAlignmentRevision == revision else { finished(); return }
            let apply: SubtitleTimingMountAction = { _, done in
                guard current() else { done(false); finished(); return }
                let request = mount(file.source, file.subtitleKey, file.title) { result in
                    let valid = current()
                    done(valid && result.succeeded)
                    if valid, case .failed = result { timing.viewerFileNotice(SubtitleTimingContract.N_FILE_UNREADABLE) }
                    finished()
                }
                registered(request)
            }
            // Local files are never posted to the subtitle pool. Do not request
            // community timing or automatic alignment for a private share.
            timing.didMount(subtitleKey: file.subtitleKey, kind: .file, url: file.source.identityURL.absoluteString,
                            eligible: false, mount: apply)
        }
    }
}
