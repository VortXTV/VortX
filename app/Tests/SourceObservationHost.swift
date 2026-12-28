// The test script inserts one player's real source callbacks at the marker below.
@MainActor final class ObservationHost {
    struct Track { let isSelectable: Bool }
    struct Player {
        var activeLoadToken: Int? = 1
        func audioAndSubtitleTracks() -> (audio: [Track], subtitles: [Track]) {
            ([Track(isSelectable: true)], [Track(isSelectable: false)])
        }
    }
    struct Coordinator { var player: Player? = Player() }
    struct Target {
        var current = true
        func stillOwnsCurrentContext(core: Int) -> Bool { current }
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
    var core = 0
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
        curMeta = PlaybackMeta(libraryId: id, videoId: "episode")
        curSourceStream = sample
        mountedSourceEvidence = [group]
        func lookup() -> SourcePlaybackNotes.Status? {
            SourcePlaybackNotes.shared.status(viewer: .current, meta: curMeta, group: "one", stream: sample)
        }
        func blocked(_ reason: String) {
            observeSourceStart()
            observeSourceFailure()
            SourceExplanationTests.expect(lookup() == nil && sourceNoteStarted == nil, id + " ignores " + reason)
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
        observeSourceFailure()
        observeSourceStart()
        SourceExplanationTests.expect(lookup()?.failure == .interrupted, id + " repeated duration cannot erase the interruption")
    }
}
