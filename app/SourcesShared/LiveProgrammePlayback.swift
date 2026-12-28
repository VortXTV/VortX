import AVFoundation
import Foundation

extension LiveProgrammeSchedule {
    /// Use only the selected provider's ready meta. A retained guide or a neighbouring channel
    /// can supply display text, but cannot authorise a rewind.
    @MainActor static func capture(type: String, id: String, origin: SourceOrigin?) -> Self? {
        guard let base = origin?.engineBase else { return nil }
        return capture(type: type, id: id, base: base)
    }

    /// An open station menu can outlive a changed or withdrawn programme.
    @MainActor func stillListed(on station: LiveGuideChannel) -> Bool {
        base.utf8.elementsEqual(station.addonBase.utf8) &&
            Self.capture(type: station.type, id: station.id, base: base)?.rows == rows
    }

    @MainActor private static func capture(type: String, id: String, base: String) -> Self? {
        guard let entries = CoreBridge.shared.metaDetails?.metaItems.filter({
                  $0.request.base.utf8.elementsEqual(base.utf8) && $0.request.path.resource == "meta" &&
                  $0.request.path.type.utf8.elementsEqual(type.utf8) && $0.request.path.id.utf8.elementsEqual(id.utf8)
              }), entries.count == 1, let meta = entries.first?.content?.ready,
              meta.type.utf8.elementsEqual(type.utf8), meta.id.utf8.elementsEqual(id.utf8), !meta.scheduleDisabled,
              let videos = meta.videos, videos.count > 1,
              videos.allSatisfy({ LiveGuidePolicy.exactProgrammeTime($0.released) }) else { return nil }
        let rows = LiveGuidePolicy.programmes(from: videos.map {
            .init(id: $0.id, title: $0.title, name: nil, released: $0.released, overview: $0.overview)
        })
        guard rows.count == videos.count else { return nil }
        return Self(base: base, rows: rows)
    }
}

/// Only the original, dated, continuously seekable live item grants rewind access. No new
/// request, fallback URL, playback lease, recording or VOD resume position is involved.
@MainActor
struct LiveProgrammePlayback {
    struct Mount: Equatable {
        let load: PlayerLoadToken
        let generation: UInt64
        let item: ObjectIdentifier
    }

    let mount: Mount
    let programme: LiveGuideProgramme?
    private let target: Date
    private weak var item: AVPlayerItem?

    var label: String {
        programme == nil ? String(localized: "Return to live") : String(localized: "Restart programme")
    }

    init?(navigation: LiveChannelNavigation?, player: AVPlayerEngineController?, meta: PlaybackMeta?,
          source: CoreStream?, initial: CoreStream?, url: URL?, delayed: Mount?) {
        guard let navigation, navigation.isCurrent, let schedule = navigation.schedule,
              let meta, meta.videoId == meta.libraryId, meta.videoId == navigation.steps.current.id,
              meta.type == navigation.steps.current.type, schedule.base == navigation.steps.current.addonBase,
              let source, source == initial, let url, source.url == url.absoluteString,
              url.scheme?.lowercased() == "https", !source.isTorrent, !source.isUsenet,
              let player, !player.isRemuxMounted, player.nativeMediaAdmission?() != false,
              let load = player.activeLoadToken, !player.player.isExternalPlaybackActive,
              let item = player.player.currentItem, item.status == .readyToPlay, item.duration.isIndefinite,
              (item.asset as? AVURLAsset)?.url == url, let date = item.currentDate() else { return nil }
        let ranges = item.seekableTimeRanges
        let now = Date()
        guard ranges.count == 1, let range = ranges.first?.timeRangeValue,
              let window = LiveGuidePolicy.SeekWindow(start: range.start.seconds, position: item.currentTime().seconds,
                                                      end: range.end.seconds, date: date,
                                                      recommendedDelay: item.recommendedTimeOffsetFromLive.seconds, now: now),
              LiveStationAccess().catalogue?.visible.channelSteps(for: navigation.steps.current) != nil
        else { return nil }
        self.item = item
        mount = Mount(load: load, generation: player.currentItemGeneration, item: ObjectIdentifier(item))
        if mount == delayed {
            programme = nil
            target = window.live
        } else {
            guard LiveStationAccess().allowsSchedule(navigation.steps.current),
                  let show = LiveGuidePolicy.restartProgramme(in: schedule.rows, channelID: meta.videoId, at: now),
                  LiveGuidePolicy.restartOffset(for: show, from: window.first, to: window.edge, now: now) != nil
            else { return nil }
            programme = show
            target = show.start
        }
    }

    /// Settings rows are snapshots. Recompute the grant after the asynchronous asset check
    /// and let AVFoundation reject any final boundary drift using the actual programme date.
    func seek(current: @MainActor () -> Self?) async -> Bool {
        guard let item, let initial = current(), initial.mount == mount, initial.programme == programme,
              (try? await item.asset.load(.hasProtectedContent)) == false, !Task.isCancelled,
              let fresh = current(), fresh.mount == mount, fresh.item === item,
              fresh.programme == programme else { return false }
        return item.seek(to: fresh.target, completionHandler: nil)
    }
}
