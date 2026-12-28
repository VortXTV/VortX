import AVFoundation

enum AVReplayPolicy {
    /// Accept a contiguous half-open window, including adjoining or overlapping native ranges.
    /// Remux positions are source seconds and use the existing served-window/remount policy.
    static func covers(_ ranges: [NSValue], from start: Double, through end: Double, remux: Bool) -> Bool {
        guard start.isFinite, end.isFinite, start >= 0, start <= end else { return false }
        if remux { return true }
        let windows = ranges.compactMap { value -> Range<Double>? in
            let range = value.timeRangeValue
            let lower = range.start.seconds, upper = range.end.seconds
            guard range.isValid, lower.isFinite, upper.isFinite, lower < upper else { return nil }
            return lower..<upper
        }.sorted { $0.lowerBound < $1.lowerBound }
        var edge = start
        for window in windows {
            if window.lowerBound > edge { return false }
            edge = max(edge, window.upperBound)
            if end < edge { return true }
        }
        return false
    }

    /// A legible option on a playlist may be an unrequested remote rendition. Only a local,
    /// self-contained movie with remote references forbidden supports dormant native picks.
    static func localLegible(_ asset: URL, restrictions: AVAssetReferenceRestrictions) -> Bool {
        asset.isFileURL && (asset.host ?? "").isEmpty && ["mov", "mp4", "m4v"].contains(asset.pathExtension.lowercased())
            && restrictions.contains(.forbidLocalReferenceToRemote)
    }
}

/// Dispatch against the mounted driver. A preferred engine may have already handed off.
extension PlayerEngine {
    var replayEligible: Bool {
        if let mpv = self as? MPVMetalViewController { return mpv.replayMediaEligible }
        if let av = self as? AVPlayerEngineController { return av.replayMediaEligible }
        #if VORTX_AETHER_ENGINE
        if let bridge = self as? AetherEngineController { return bridge.replayMediaEligible }
        #endif
        return false
    }

    func permitsReplay(from start: Double, through end: Double) -> Bool {
        guard let av = self as? AVPlayerEngineController else { return replayEligible }
        return av.replayAllowsSeek(from: start, through: end)
    }

    var replayReady: Bool {
        if let mpv = self as? MPVMetalViewController { return mpv.replayTransportReady }
        if let av = self as? AVPlayerEngineController { return av.replayTransportReady }
        #if VORTX_AETHER_ENGINE
        if let bridge = self as? AetherEngineController { return bridge.replayTransportReady }
        #endif
        return false
    }

    var replayMute: Bool? {
        if let mpv = self as? MPVMetalViewController { return mpv.replayAudioMuted }
        if let av = self as? AVPlayerEngineController { return av.replayAudioMuted }
        #if VORTX_AETHER_ENGINE
        if let bridge = self as? AetherEngineController { return bridge.replayAudioMuted }
        #endif
        return nil
    }

    func canStepReplayFrame(_ direction: Int) -> Bool {
        guard direction == 1 || direction == -1 else { return false }
        if let mpv = self as? MPVMetalViewController { return mpv.replayStepReady }
        guard let item = (self as? AVPlayerEngineController)?.replayStepItem else { return false }
        return direction > 0 ? item.canStepForward : item.canStepBackward
    }

    func stepReplayFrame(_ direction: Int) -> Bool {
        guard canStepReplayFrame(direction) else { return false }
        if let mpv = self as? MPVMetalViewController {
            var accepted = false
            mpv.command(direction > 0 ? "frame-step" : "frame-back-step", checkForErrors: false) {
                accepted = $0 >= 0
            }
            return accepted
        }
        guard let item = (self as? AVPlayerEngineController)?.replayStepItem else { return false }
        item.step(byCount: direction)
        return true
    }

    var replaySubtitleRevision: UInt64? {
        if let av = self as? AVPlayerEngineController { return av.replaySelectionRevision }
        return subtitleAlignmentRevision
    }

    var replayPrimaryID: Int {
        if let av = self as? AVPlayerEngineController { return av.replaySelectedSubtitle }
        return primarySubtitleID
    }

    func canUseReplaySubtitle(_ id: Int) -> Bool {
        if let mpv = self as? MPVMetalViewController { return mpv.replaySubtitleAvailable(id) }
        if let av = self as? AVPlayerEngineController { return av.replaySubtitleAvailable(id) }
        #if VORTX_AETHER_ENGINE
        // A stored external ID requires a new file preparation and publication grant.
        if self is AetherEngineController { return (0..<100_000).contains(id) }
        #endif
        return false
    }

    func restoreReplaySubtitle(hidden: Int) {
        // Off must reach the queue even if the file grant for an earlier held track is
        // withdrawn between this check and the driver's independent dispatch check.
        let selected = replayPrimaryID
        setReplaySubtitle(-1)
        if hidden > 0, hidden != selected, let mpv = self as? MPVMetalViewController,
           mpv.replayMediaEligible, mpv.replaySubtitleAvailable(hidden) {
            mpv.setSubtitleTrack(hidden, visible: false)
        }
    }

    func setReplaySubtitle(_ id: Int) {
        if let av = self as? AVPlayerEngineController { av.applyReplaySubtitle(id) }
        else { setSubtitleTrack(id) }
    }
}
