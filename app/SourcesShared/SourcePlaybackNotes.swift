import Foundation
import CryptoKit
import Combine

/// Process-only observations. A visit change immediately retires access, including a
/// return to the same profile. Neither ranking nor resume reads this ledger.
@MainActor final class SourcePlaybackNotes: ObservableObject {
    static let shared = SourcePlaybackNotes()

    struct Viewer: Equatable {
        let visit: SourceBadgeVisit
        let account, provider: UInt64

        @MainActor static var current: Self? {
            guard let visit = ProfileStore.shared.editableBadgeVisit else { return nil }
            return Self(visit: visit, account: CredentialScopeRegistry.shared.capture().generation,
                        provider: DebridKeys.shared.revision)
        }
    }

    enum Event: Equatable {
        case started(audio: Bool, captions: Bool)
        case failedToStart, interrupted, mismatch
    }

    struct Status: Equatable {
        var lastStarted = false
        var audio: Bool?
        var captions: Bool?
        var failure: Event?

        var labels: [String] {
            var text: [String] = []
            if failure == .mismatch { text.append(String(localized: "Recent title mismatch")) }
            if failure == .failedToStart { text.append(String(localized: "Recently failed to start")) }
            if failure == .interrupted { text.append(String(localized: "Playback was interrupted")) }
            if lastStarted { text.append(String(localized: "Last to start here")) }
            else if audio != nil { text.append(String(localized: "Started here before")) }
            if audio == true { text.append(String(localized: "Audio seen at start")) }
            if captions == true { text.append(String(localized: "Subtitles seen at start")) }
            return text
        }
    }

    struct Lookup: Hashable {
        fileprivate let title: Data
        fileprivate let offer: Data
    }

    enum Quality { case hd, ultraHD }

    /// A local opt-in has its own generation. Old readings cannot surface if the
    /// viewer turns indicators off and on or replaces the installed sources.
    struct Measurement {
        let quality: Quality
        let consent: UUID
        let registry: UUID

        init?(width: Int, height: Int, consent: UUID?, registry: UUID?) {
            guard let consent, let registry, (1280...16384).contains(width), (720...8640).contains(height) else { return nil }
            self.consent = consent
            self.registry = registry
            quality = width >= 3840 && height >= 2160 ? .ultraHD : .hd
        }
    }

    private struct Entry {
        var measurement: Measurement?
        var started: Date?
        var audio = false
        var captions = false
        var failed: Date?
        var failure: Event?
        var latest: Date { max(started ?? .distantPast, failed ?? .distantPast) }
    }

    private let salt = SymmetricKey(size: .bits256)
    private var owner: Viewer?
    private var entries: [Lookup: Entry] = [:]
    static let capacity = 96
    var count: Int { entries.count }
    @Published private(set) var qualityRevision: UInt64 = 0

    /// Invalidate visible badges at the same instant as the underlying proof.
    var qualityDeadlines: [Date] {
        guard owner == .current else { return [] }
        return Set(entries.values.compactMap { entry -> Date? in
            guard entry.measurement != nil, entry.failure == nil else { return nil }
            return entry.started?.addingTimeInterval(86_400)
        }).sorted()
    }

    private func title(_ type: String, _ id: String, _ video: String) -> Data? {
        guard id.utf8.count <= 2048, video.utf8.count <= 2048, type.utf8.count <= 128,
              let media = try? JSONEncoder().encode([type, id, video]) else { return nil }
        return Data(HMAC<SHA256>.authenticationCode(for: media, using: salt))
    }

    /// Proof can cross from a source provider to a metadata provider only
    /// for a canonical title and an unambiguous matching video.
    private func admitsMeasurement(_ meta: PlaybackMeta) -> Bool {
        guard meta.libraryId.range(of: #"^tt[0-9]{7,10}\z"#, options: .regularExpression) != nil else { return false }
        if meta.type == "movie" { return meta.videoId == meta.libraryId && meta.season == nil && meta.episode == nil }
        guard meta.type == "series", let season = meta.season, let episode = meta.episode,
              (0...9999).contains(season), (1...99999).contains(episode) else { return false }
        return meta.videoId == "\(meta.libraryId):\(season):\(episode)"
    }

    /// Show one badge for the highest tier with a current successful start.
    /// Labels, cached flags and unsuccessful attempts carry no dimensions.
    func firstQuality(viewer: Viewer?, type: String, titleID: String, videoID: String,
                      consent: UUID?, registry: UUID?, now: Date = Date()) -> Quality? {
        guard let consent, let registry, let viewer, viewer == owner, viewer == .current,
              let media = title(type, titleID, videoID) else { return nil }
        var hd = false
        for (key, entry) in entries where key.title == media {
            guard entry.failure == nil, let time = entry.started, (0..<86_400).contains(now.timeIntervalSince(time)),
                  let reading = entry.measurement, reading.consent == consent, reading.registry == registry else { continue }
            if reading.quality == .ultraHD { return .ultraHD }
            hd = true
        }
        return hd ? .hd : nil
    }

    /// Only keyed digests survive this call. Bind the exact provider, file selector,
    /// request headers and release. Never infer a pack member from an info hash alone.
    private func key(_ meta: PlaybackMeta, _ group: String, _ row: CoreStream) -> Lookup? {
        guard !group.isEmpty, !meta.libraryId.isEmpty, !meta.videoId.isEmpty, row.archive == nil,
              row.ytId == nil, row.externalUrl == nil,
              row.url?.isEmpty == false || row.isUsenet || (row.isTorrent && row.fileIdx != nil),
              (row.sources?.count ?? 0) <= 64, (row.servers?.count ?? 0) <= 64,
              (row.nzbUrls?.count ?? 0) <= 64, row.streamSubtitles.count <= 48 else { return nil }
        let hints = row.behaviorHints
        let headers = hints?.proxyHeaders?.request
        guard (headers?.count ?? 0) <= 64 else { return nil }
        let identity: [String?] = [group, row.url, row.name, row.description, row.infoHash,
            row.fileIdx.map(String.init), row.nzbUrl, row.fileMustInclude, row.vortxProvider,
            row.mediaServerPlaybackURL?.absoluteString, row.mediaServerSelectionID?.uuidString,
            row.mediaServerGrantRevision?.uuidString, row.mediaServerEditionDigest,
            row.communityPlaybackGrant?.uuidString, row.installedServiceID?.uuidString,
            hints?.filename, hints?.bingeGroup, hints?.videoHash, hints?.videoSize.map(String.init),
            hints?.notWebReady.map(String.init)]
        let requests = headers?.keys.sorted().flatMap { [$0, headers?[$0]] }
        let subtitles: [String?] = row.streamSubtitles.flatMap { [$0.id, $0.url, $0.lang, $0.label, String($0.forced)] }
        let fields: [[String?]?] = [identity, row.sources, row.nzbUrls, row.servers, requests, subtitles]
        var budget = 65_536
        for list in fields {
            for field in list ?? [] {
                budget -= field?.utf8.count ?? 0
                if budget < 0 { return nil }
            }
        }
        guard let media = title(meta.type, meta.libraryId, meta.videoId),
              let source = try? JSONEncoder().encode(fields) else { return nil }
        return Lookup(title: media,
                   offer: Data(HMAC<SHA256>.authenticationCode(for: source, using: salt)))
    }

    func record(_ event: Event, viewer: Viewer?, meta: PlaybackMeta, group: String, stream: CoreStream,
                measurement: Measurement? = nil, now: Date = Date()) {
        guard !Task.isCancelled, let viewer, viewer == .current, let key = key(meta, group, stream) else { return }
        let prior = entries[key]?.measurement != nil
        if owner != viewer { entries.removeAll(); owner = viewer }
        var entry = entries[key] ?? Entry()
        guard entry.latest <= now else { return }
        switch event {
        case let .started(audio, captions):
            let reading = measurement != nil && admitsMeasurement(meta) ? measurement : nil
            entry = Entry(measurement: reading, started: now, audio: audio, captions: captions)
        case .failedToStart, .interrupted, .mismatch:
            entry.measurement = nil
            entry.failed = now
            entry.failure = event
        }
        if entries[key] == nil, entries.count >= Self.capacity,
           let oldest = entries.min(by: { $0.value.latest < $1.value.latest })?.key {
            if entries.removeValue(forKey: oldest)?.measurement != nil { qualityRevision &+= 1 }
        }
        entries[key] = entry
        if prior || entry.measurement != nil { qualityRevision &+= 1 }
    }

    /// Menu rows can outlive the currently mounted load. Capture only opaque digests
    /// with their text, and recheck the active viewer and expiry when the row is read.
    func lookup(viewer: Viewer?, meta: PlaybackMeta?, group: String, stream: CoreStream) -> Lookup? {
        guard let viewer, viewer == .current, let meta else { return nil }
        return key(meta, group, stream)
    }

    func status(viewer: Viewer?, meta: PlaybackMeta?, group: String, stream: CoreStream, now: Date = Date()) -> Status? {
        guard !entries.isEmpty, let viewer, viewer == owner, let meta else { return nil }
        return status(viewer: viewer, lookup: key(meta, group, stream), now: now)
    }

    func status(viewer: Viewer?, lookup: Lookup?, now: Date = Date()) -> Status? {
        guard let viewer, viewer == owner, viewer == .current,
              let key = lookup, let entry = entries[key] else { return nil }
        var result = Status()
        if let date = entry.started, (0..<86_400).contains(now.timeIntervalSince(date)) {
            result.audio = entry.audio
            result.captions = entry.captions
            result.lastStarted = !entries.contains { other, value in
                other.title == key.title && (value.started ?? .distantPast) > date && (value.started ?? .distantPast) <= now
            }
        }
        if let date = entry.failed, (0..<1800).contains(now.timeIntervalSince(date)) {
            result.failure = entry.failure
        }
        return result == Status() ? nil : result
    }
}
