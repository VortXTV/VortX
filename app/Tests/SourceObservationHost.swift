import Foundation

// The test script inserts one player's real source callbacks at the marker below.
@MainActor final class ObservationHost {
    struct Track { let isSelectable: Bool }
    struct Player {
        var activeLoadToken: Int? = 1
        func playbackMetadataFacts() -> (width: Int, height: Int) { (3840, 2160) }
        func audioAndSubtitleTracks() -> (audio: [Track], subtitles: [Track]) {
            ([Track(isSelectable: true)], [Track(isSelectable: false)])
        }
    }
    struct Coordinator { var player: Player? = Player() }
    struct Target {
        var current = true
        func stillOwnsCurrentContext(core: Core) -> Bool { current }
    }
    struct Attempt {
        var owner: Int? = 1
        var rejected = false
        func isAccepted(owner: Int?) -> Bool { owner == self.owner && !rejected }
        func isRejected(owner: Int?) -> Bool { owner == self.owner && rejected }
    }
    var assetSanityAttempt = Attempt()
    var playbackMutationTarget = Target()
    var coordinator = Coordinator()
    var sourceNoteViewer = SourcePlaybackNotes.Viewer.current
    struct Core {
        struct Registry { let generation = UUID() }
        let nativeRegistryBinding: Registry? = .init()
    }
    var core = Core()
    var castOwnsPlayback = false
    var hasStartedPlaying = true
    var historyStartEffectsToken: Int? = 1, assetSanityStartEffectsToken: Int? = 1
    var assetSanityDeferredStartToken: Int? = 1, sourceNoteStarted: Int?
    var privatePlayback: Int?, pendingAdvance: Int?, supersededAdvance: Int?, downloadedPlayback: Int?
    var failedEpisodeResolutionTarget: Int?, failedEpisodeResolutionID: Int?
    var playbackExited = false, effectivelyLive = false, isCurrentLiveStream = false, leftPlayback = false
    var hasUncommittedIssuedMedia = false, loadFailed = false, isTrailer = false
    var mountedSourceEvidence: [CoreStreamSourceGroup] = []
    var curSourceStream: CoreStream?, curMeta: PlaybackMeta?, mountedInstallation: String?

    // CALLBACKS

    func exercise(_ sample: CoreStream, _ id: String) {
        let group = CoreStreamSourceGroup(id: "one", addon: "One", streams: [sample])
        let title = id == "touch" ? "tt1234567" : "tt7654321"
        curMeta = PlaybackMeta(libraryId: title, videoId: title + ":1:1")
        curSourceStream = sample
        mountedSourceEvidence = [group]
        func lookup() -> SourcePlaybackNotes.Status? {
            SourcePlaybackNotes.shared.status(viewer: .current, meta: curMeta, group: "one", stream: sample)
        }
        func quality() -> SourcePlaybackNotes.Quality? {
            SourcePlaybackNotes.shared.firstQuality(viewer: .current, type: "series", titleID: title, videoID: title + ":1:1",
                consent: EpisodeReminderCenter.shared.qualityConsent, registry: core.nativeRegistryBinding?.generation)
        }
        func blocked(_ reason: String) {
            observeSourceStart()
            observeSourceFailure()
            SourceExplanationTests.expect(lookup() == nil && sourceNoteStarted == nil && quality() == nil, id + " ignores " + reason)
        }
        privatePlayback = 1
        blocked("private playback")
        privatePlayback = nil
        pendingAdvance = 2
        blocked("pending episode")
        pendingAdvance = nil
        assetSanityAttempt.owner = 3
        blocked("retired owner")
        assetSanityAttempt.owner = 1
        playbackMutationTarget.current = false
        blocked("lost account")
        playbackMutationTarget.current = true
        mountedSourceEvidence.append(.init(id: "two", addon: "Two", streams: [sample]))
        blocked("ambiguous provider")
        mountedSourceEvidence = [group]
        assetSanityAttempt.rejected = true
        observeSourceStart()
        observeSourceFailure()
        SourceExplanationTests.expect(lookup()?.labels == ["Recent title mismatch"], id + " identifies a rejected asset without claiming a start")
        assetSanityAttempt.rejected = false
        observeSourceStart()
        SourceExplanationTests.expect(lookup()?.lastStarted == true && lookup()?.audio == true && lookup()?.captions == false
            && lookup()?.failure == nil, id + " successful retry reports only selectable tracks")
        SourceExplanationTests.expect(quality() == .ultraHD, id + " accepted start lends measured quality")
        observeSourceFailure()
        observeSourceStart()
        SourceExplanationTests.expect(quality() == nil, id + " terminal failure retires the quality indicator")
        SourceExplanationTests.expect(lookup()?.failure == .interrupted, id + " repeated duration cannot erase the interruption")
    }
}
