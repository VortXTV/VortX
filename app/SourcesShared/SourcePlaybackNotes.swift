import Foundation
import CryptoKit

/// Process-only observations. A visit change immediately retires access, including a
/// return to the same profile. Neither ranking nor resume reads this ledger.
@MainActor final class SourcePlaybackNotes {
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

    private struct Entry {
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
        guard meta.libraryId.utf8.count <= 2048, meta.videoId.utf8.count <= 2048,
              let media = try? JSONEncoder().encode([meta.libraryId, meta.videoId]),
              let source = try? JSONEncoder().encode(fields) else { return nil }
        return Lookup(title: Data(HMAC<SHA256>.authenticationCode(for: media, using: salt)),
                   offer: Data(HMAC<SHA256>.authenticationCode(for: source, using: salt)))
    }

    func record(_ event: Event, viewer: Viewer?, meta: PlaybackMeta, group: String, stream: CoreStream,
                now: Date = Date()) {
        guard !Task.isCancelled, let viewer, viewer == .current, let key = key(meta, group, stream) else { return }
        if owner != viewer { entries.removeAll(); owner = viewer }
        var entry = entries[key] ?? Entry()
        guard entry.latest <= now else { return }
        switch event {
        case let .started(audio, captions):
            entry = Entry(started: now, audio: audio, captions: captions)
        case .failedToStart, .interrupted, .mismatch:
            entry.failed = now
            entry.failure = event
        }
        if entries[key] == nil, entries.count >= Self.capacity,
           let oldest = entries.min(by: { $0.value.latest < $1.value.latest })?.key {
            entries.removeValue(forKey: oldest)
        }
        entries[key] = entry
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
