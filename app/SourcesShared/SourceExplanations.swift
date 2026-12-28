import Foundation
import VideoToolbox

extension SourceQuickFilterPolicy.Device {
    static let local: Self = {
        var available = Set<SourceQuickFilterPolicy.Codec>()
        if VTIsHardwareDecodeSupported(kCMVideoCodecType_H264) { available.insert(.h264) }
        if VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) { available.insert(.hevc) }
        if VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) { available.insert(.av1) }
        return Self(hardware: available)
    }()
}

/// Each batch owns its ranking inputs and a bounded memo for rows actually displayed.
/// Projecting a reason never resolves a URL or submits a candidate to the picker.
@MainActor final class SourceExplanations {
    typealias Policy = SourceQuickFilterPolicy
    private let preferences: StreamRanking.WorkerPreferences
    private let best: CoreStream?
    private let bestGroup: String?
    private let bestAddon: String?
    private let manualOnly: Set<String>
    private let pin: ResolvedPin?
    private let continuity: String?
    private let sticky: (addon: String?, bingeGroup: String?)?
    private let viewer: SourcePlaybackNotes.Viewer?
    private var memo: [UUID: [String]] = [:]
    private var bestLabels: [String]?

    init(preferences: StreamRanking.WorkerPreferences, best: CoreStream?, bestGroup: String?, bestAddon: String? = nil,
         manualOnly: Set<String>, pin: ResolvedPin?, continuity: String?,
         sticky: (addon: String?, bingeGroup: String?)?, viewer: SourcePlaybackNotes.Viewer?) {
        self.preferences = preferences
        self.best = best
        self.bestGroup = bestGroup
        self.bestAddon = bestAddon
        self.manualOnly = manualOnly
        self.pin = pin
        self.continuity = continuity
        self.sticky = sticky
        self.viewer = viewer
    }

    /// The optional shortlist may only use the same visit and policy as these admitted rows.
    func shortlistInputs(for owner: SourcePlaybackNotes.Viewer)
        -> (preferences: StreamRanking.WorkerPreferences, group: String?, manualOnly: Set<String>)? {
        guard viewer == owner, owner == .current, !preferences.isKids else { return nil }
        return (preferences, bestGroup, manualOnly)
    }

    private static func report(_ stream: CoreStream) -> Policy.Device.Video {
        let codecs = Set(StreamRanking.flavorTags(stream).compactMap(Policy.Codec.init(rawValue:)))
        return .report(stream, codecs: codecs)
    }

    private static func route(_ stream: CoreStream, video: Policy.Device.Video) -> String {
        switch video {
        case .reported:
            return Policy.Device.local.matches(video) ? String(localized: "Reported codec fits hardware")
                : String(localized: "May need software decoding")
        case .unknown: return String(localized: "Codec uncertain")
        case .unresolved:
            if stream.isUsenet { return String(localized: "Usenet needs resolution") }
            if stream.isTorrent {
                return stream.fileIdx == nil ? String(localized: "File selection needed")
                    : String(localized: "Torrent needs resolution")
            }
            if stream.isYouTubeTrailer { return String(localized: "Trailer only") }
            return String(localized: "Device support uncertain")
        }
    }

    private func factors(_ stream: CoreStream, group: String?, addon: String?) -> [String] {
        var parts: [String] = []
        if let group, manualOnly.contains(group) { return [String(localized: "Manual choice while servers reply")] }
        if let group, let addon, StreamRanking.pinBonus(stream, addon: addon, groupID: group, pin: pin) > 0 {
            parts.append(String(localized: "Matches your pin"))
        }
        let fit = StreamRanking.choiceFactors(stream, preferences: preferences)
        if preferences.source.useAddonOrder {
            parts.append(String(localized: "Follows add-on order"))
        } else {
            if fit.linkBoost { parts.append(String(localized: "Ranked as a ready link")) }
            if fit.av1Penalty { parts.append(String(localized: "Lower rank for AV1")) }
            if fit.avoided { parts.append(String(localized: "Lower rank from Avoid")) }
            if fit.preferred { parts.append(String(localized: "Matches a preferred keyword")) }
            if fit.preferredType { parts.append(String(localized: "First source type in your order")) }
            if let addon, StreamRanking.callerBonuses(stream, addon: addon, hint: continuity, binge: nil,
                                                      sticky: sticky, stickyAuthoritative: false) > 0 {
                parts.append(String(localized: "Matches earlier playback"))
            }
            if preferences.indexerRefused(stream) { parts.append(String(localized: "Recent provider refusal")) }
        }
        if fit.audioPenalty { parts.append(String(localized: "Lower rank for other audio")) }
        else if fit.audioMatch { parts.append(String(localized: "Preferred audio reported")) }
        else if !preferences.audioLanguages.isEmpty { parts.append(String(localized: "Preferred audio uncertain")) }
        if fit.cacheClaim { parts.append(String(localized: "Add-on reports cached")) }
        else if StreamRanking.deniesInstant(stream, StreamRanking.signature(stream)) {
            parts.append(String(localized: "Add-on reports a wait"))
        }
        if !stream.streamSubtitles.isEmpty { parts.append(String(localized: "Subtitle options supplied")) }
        return parts
    }

    func recommendation(_ stream: CoreStream) -> String? {
        guard let viewer, viewer == .current else { return nil }
        if stream != best {
            // An explicit early Watch link can differ from the settled automatic choice.
            return Self.route(stream, video: Self.report(stream))
        }
        if let bestLabels { return bestLabels.joined(separator: " · ") }
        let labels = factors(stream, group: bestGroup, addon: bestAddon) + [Self.route(stream, video: Self.report(stream))]
        bestLabels = labels
        return labels.joined(separator: " · ")
    }

    func lastStarted(_ row: Policy.Row, meta: PlaybackMeta?) -> Bool {
        SourcePlaybackNotes.shared.status(viewer: viewer, meta: meta, group: row.groupID, stream: row.stream)?.lastStarted == true
    }

    func caption(_ row: Policy.Row, available: Bool, confirmed: Bool, meta: PlaybackMeta?) -> String {
        let stream = row.stream
        guard available else {
            if stream.isTorrent { return String(localized: "Unavailable without a torrent route or file") }
            if stream.isUsenet { return String(localized: "Unavailable without a Usenet provider") }
            return String(localized: "No playable route here")
        }
        guard let viewer, viewer == .current else {
            return Self.route(stream, video: row.video ?? Self.report(stream))
        }
        var parts: [String]
        if let labels = memo[row.id] { parts = labels }
        else {
            parts = []
            if row.groupID == bestGroup && stream == best { parts.append(String(localized: "Top pick for autoplay")) }
            if !stream.isYouTubeTrailer {
                parts += factors(stream, group: row.groupID, addon: row.addon)
            }
            parts.append(Self.route(stream, video: row.video ?? Self.report(stream)))
            if memo.count >= 512 { memo.removeAll(keepingCapacity: true) }
            memo[row.id] = parts
        }
        if confirmed { parts.insert(String(localized: "Account cache hit"), at: 0) }
        if let seen = SourcePlaybackNotes.shared.status(viewer: viewer, meta: meta, group: row.groupID, stream: stream) {
            parts.insert(contentsOf: seen.labels, at: 0)
        }
        return parts.joined(separator: " · ")
    }

    /// The player lists manual alternatives. Only the explicit audio selection
    /// moves matching rows ahead within an add-on, independently of Watch.
    static func player(stream: CoreStream, group: String, meta: PlaybackMeta?, audio: String?,
                       viewer: SourcePlaybackNotes.Viewer?) -> @MainActor () -> String {
        var parts = [route(stream, video: report(stream))]
        if let audio, !audio.isEmpty {
            parts.append(StreamRanking.advertisesAudio(stream, language: audio)
                ? String(localized: "Selected audio reported") : String(localized: "Selected audio uncertain"))
        }
        if !stream.streamSubtitles.isEmpty { parts.append(String(localized: "Subtitle options supplied")) }
        let lookup = SourcePlaybackNotes.shared.lookup(viewer: viewer, meta: meta, group: group, stream: stream)
        return {
            guard let viewer, viewer == .current else { return "" }
            let notes = SourcePlaybackNotes.shared.status(viewer: viewer, lookup: lookup)
            return ((notes?.labels ?? []) + parts).joined(separator: " · ")
        }
    }
}
