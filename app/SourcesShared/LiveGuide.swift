import Foundation
import CryptoKit

/// The TV guide: channels down the side, a few hours of programmes across, built from the schedule each live
/// channel's add-on already publishes in its meta (`videos`, one per programme, `released` = start time; the
/// VortX IPTV converter fills it from the playlist's XMLTV). Schedules load lazily, only for the rows on screen.
/// Android implements the same rules in `LiveGuide.kt`.
struct LiveGuideChannel: Identifiable, Hashable, Sendable {
    let id: String
    let type: String
    let name: String
    let logo: String?
    /// The add-on transport URL (`.../manifest.json`) whose catalog listed this channel.
    let addonBase: String
    /// A manifest may contain a credential. Keep it out of navigation, preferences and reminder keys.
    let stationKey: String
    fileprivate(set) var legacyKey: String?

    init(id: String, type: String, name: String, logo: String?, addonBase: String) {
        self.id = id
        self.type = type
        self.name = name
        self.logo = logo
        self.addonBase = addonBase
        let identity = "\(addonBase.utf16.count):\(addonBase)\(type.utf16.count):\(type)\(id)"
        stationKey = "station." + Self.digest(identity)
        legacyKey = "\(type)|\(id)"
    }

    /// Mixed Live rails also carry sports, events and on-demand titles.
    var isLinearStation: Bool {
        ["tv", "channel", "channels", "linear", "iptv", "live"].contains(type.lowercased())
    }

    static func digest(_ value: String) -> String {
        let hex = Array("0123456789abcdef".utf8)
        var result: [UInt8] = []
        result.reserveCapacity(64)
        for byte in SHA256.hash(data: Data(value.utf8)) {
            result.append(hex[Int(byte >> 4)])
            result.append(hex[Int(byte & 15)])
        }
        return String(decoding: result, as: UTF8.self)
    }
}

struct LiveGuideProgramme: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let start: Date
    let end: Date
    let overview: String?

    func isOn(at now: Date) -> Bool { start <= now && now < end }
}

/// One programme placed on the guide's time axis: offset and width in points from the window's start.
struct LiveGuideCell: Identifiable, Equatable, Sendable {
    let programme: LiveGuideProgramme
    let x: Double
    let width: Double
    var id: String { programme.id }
}

/// Captured from the same resource as the selected stream. Never persist the provider address.
struct LiveProgrammeSchedule {
    let base: String
    let rows: [LiveGuideProgramme]
}

enum LiveGuidePolicy {
    /// A programme without a following one is assumed to run this long.
    static let defaultLength: TimeInterval = 3600
    /// Cells narrower than this are dropped from the strip; they cannot hold a title or take focus usefully.
    static let minimumCellWidth: Double = 24

    struct VideoInput: Decodable, Sendable {
        let id: String
        let title: String?
        let name: String?
        let released: String?
        let overview: String?
    }

    /// Programmes from a channel's `videos`, in start order. Each ends where the next begins (the converter
    /// does not send stop times); the last runs `defaultLength`. Entries without a valid start are dropped.
    static func programmes(from videos: [VideoInput]) -> [LiveGuideProgramme] {
        let dated = videos.compactMap { video -> (VideoInput, Date)? in
            guard let raw = video.released, let start = parseDate(raw) else { return nil }
            return (video, start)
        }.sorted { $0.1 < $1.1 }
        return dated.enumerated().compactMap { index, pair in
            let (video, start) = pair
            let next = dated.dropFirst(index + 1).first { $0.1 > start }?.1
            let end = next ?? start.addingTimeInterval(defaultLength)
            let title = (video.title ?? video.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return LiveGuideProgramme(id: video.id, title: title.isEmpty ? String(localized: "Programme") : title,
                                      start: start, end: end, overview: video.overview)
        }
    }

    /// The window the guide opens on: from the current half hour, `hours` long.
    static func window(now: Date, hours: Double) -> ClosedRange<Date> {
        let halfHour: TimeInterval = 1800
        let start = Date(timeIntervalSince1970: (now.timeIntervalSince1970 / halfHour).rounded(.down) * halfHour)
        return start...start.addingTimeInterval(hours * 3600)
    }

    /// The window moved by `halfHours` half hours (negative = earlier).
    static func shifted(_ window: ClosedRange<Date>, halfHours: Int) -> ClosedRange<Date> {
        let delta = TimeInterval(halfHours) * 1800
        return window.lowerBound.addingTimeInterval(delta)...window.upperBound.addingTimeInterval(delta)
    }

    /// The programmes overlapping `window`, clipped to it and laid out at `pointsPerMinute`.
    static func cells(_ programmes: [LiveGuideProgramme], window: ClosedRange<Date>, pointsPerMinute: Double) -> [LiveGuideCell] {
        programmes.compactMap { programme in
            let start = max(programme.start, window.lowerBound)
            let end = min(programme.end, window.upperBound)
            guard end > start else { return nil }
            let x = start.timeIntervalSince(window.lowerBound) / 60 * pointsPerMinute
            let width = end.timeIntervalSince(start) / 60 * pointsPerMinute
            guard width >= minimumCellWidth else { return nil }
            return LiveGuideCell(programme: programme, x: x, width: width)
        }
    }

    /// A row's layout left to right: empty time as spacer widths, programmes as cells, so a focus engine sees
    /// real frames rather than offsets.
    enum Segment: Equatable, Sendable {
        case gap(Double)
        case cell(LiveGuideCell)
    }

    static func segments(_ cells: [LiveGuideCell]) -> [Segment] {
        var result: [Segment] = []
        var cursor = 0.0
        for cell in cells.sorted(by: { $0.x < $1.x }) where cell.x + cell.width > cursor {
            let start = max(cell.x, cursor)
            if start - cursor > 0.5 { result.append(.gap(start - cursor)) }
            result.append(.cell(LiveGuideCell(programme: cell.programme, x: start, width: cell.x + cell.width - start)))
            cursor = cell.x + cell.width
        }
        return result
    }

    /// Half-hour marks inside `window`, for the time ruler.
    static func marks(_ window: ClosedRange<Date>) -> [Date] {
        stride(from: window.lowerBound.timeIntervalSince1970, to: window.upperBound.timeIntervalSince1970, by: 1800)
            .map { Date(timeIntervalSince1970: $0) }
    }

    /// `<add-on>/meta/<type>/<id>.json` for a channel, or nil when the add-on address is not a manifest URL.
    static func metaURL(for channel: LiveGuideChannel) -> URL? {
        guard channel.addonBase.hasSuffix("/manifest.json"),
              !channel.addonBase.contains("?"), !channel.addonBase.contains("#"),
              let type = channel.type.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/"])),
              let id = channel.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/"])) else { return nil }
        let base = String(channel.addonBase.dropLast("manifest.json".count))
        return URL(string: "\(base)meta/\(type)/\(id).json")
    }

    /// Unique channels from the live catalog rows, in row order.
    static func channels(from rows: [(base: String, items: [(id: String, type: String, name: String, logo: String?)])]) -> [LiveGuideChannel] {
        var seen = Set<String>()
        var result: [LiveGuideChannel] = []
        var first: [String: Int] = [:]
        for row in rows {
            for item in row.items {
                var channel = LiveGuideChannel(id: item.id, type: item.type, name: item.name, logo: item.logo, addonBase: row.base)
                guard seen.insert(channel.stationKey).inserted else { continue }
                // An old type/id entry has no provider. Keep it dormant when more than one could claim it.
                if let key = channel.legacyKey {
                    if let index = first[key] {
                        result[index].legacyKey = nil
                        channel.legacyKey = nil
                    } else { first[key] = result.count }
                }
                result.append(channel)
            }
        }
        return result
    }

    static func nowAndNext(_ programmes: [LiveGuideProgramme], at instant: Date)
        -> (current: LiveGuideProgramme?, next: LiveGuideProgramme?) {
        (programmes.first { $0.isOn(at: instant) }, programmes.first { $0.start > instant })
    }

    /// Check raw boundaries before Foundation can round a nonzero fraction down to a second.
    static func exactProgrammeTime(_ raw: String?) -> Bool {
        guard let raw else { return false }
        return raw.range(of: #"^\d{4}-\d\d-\d\dT(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.0+)?(?:Z|[+-]\d\d:\d\d)\z"#,
                         options: .regularExpression) != nil
    }

    /// A guide's last, estimated hour is for display only. Restart needs a unique occurrence
    /// and an independently dated following slot on the same provider's channel.
    static func restartProgramme(in rows: [LiveGuideProgramme], channelID: String, at now: Date) -> LiveGuideProgramme? {
        let active = rows.filter { $0.isOn(at: now) }
        guard active.count == 1, let show = active.first, !show.id.isEmpty, show.id != channelID,
              show.id.lowercased() != "null", show.id == show.id.trimmingCharacters(in: .whitespacesAndNewlines),
              rows.filter({ $0.id == show.id }).count == 1,
              show.start.timeIntervalSince1970 > 0, show.start.timeIntervalSince1970.rounded() == show.start.timeIntervalSince1970,
              show.end.timeIntervalSince1970.rounded() == show.end.timeIntervalSince1970,
              rows.filter({ $0.start == show.end }).count == 1 else { return nil }
        return show
    }

    /// The provider's dated, continuously seekable range must still include the first second.
    /// A wall clock or a guide entry on its own never implies access to earlier media.
    static func restartOffset(for show: LiveGuideProgramme, from first: Date, to edge: Date, now: Date) -> TimeInterval? {
        guard show.isOn(at: now), first.timeIntervalSince1970 > 0, first <= show.start,
              edge.timeIntervalSince(show.start) >= 1, (0...30).contains(now.timeIntervalSince(edge)) else { return nil }
        return show.start.timeIntervalSince(first)
    }

    /// Convert the player's dated media clock to a window of programme dates. A seek back to
    /// the live presentation uses the provider's recommended latency, never the unbuffered edge.
    struct SeekWindow {
        let first: Date
        let edge: Date
        let live: Date

        init?(start: Double, position: Double, end: Double, date: Date, recommendedDelay: Double, now: Date) {
            guard start.isFinite, end.isFinite, end > start, start <= position, position <= end else { return nil }
            first = date.addingTimeInterval(start - position)
            edge = date.addingTimeInterval(end - position)
            guard first.timeIntervalSince1970 > 0, (0...30).contains(now.timeIntervalSince(edge)) else { return nil }
            let delay = recommendedDelay.isFinite && recommendedDelay > 0 ? recommendedDelay : 3
            live = edge.addingTimeInterval(-min(delay, (end - start) / 2))
        }
    }

    /// Capture both neighbours once, in guide order. A changed provider or a reordered row
    /// must never turn a press on the visible station into a request for a different one.
    struct ChannelSteps: Equatable {
        let current: LiveGuideChannel
        let previous: LiveGuideChannel?
        let next: LiveGuideChannel?

        func permits(_ station: LiveGuideChannel, in channels: [LiveGuideChannel]) -> Bool {
            guard let fresh = LiveGuidePolicy.channelSteps(in: channels, type: current.type, id: current.id,
                                                          stationKey: current.stationKey),
                  fresh.current == current else { return false }
            return (station == previous && station == fresh.previous) || (station == next && station == fresh.next)
        }
    }

    static func channelSteps(in channels: [LiveGuideChannel], type: String, id: String,
                             stationKey: String? = nil, includingSingle: Bool = false) -> ChannelSteps? {
        // The live board may also include events, sports and mixed catalogues. Only
        // explicitly linear stations can be the start or destination of a channel change.
        func station(_ item: LiveGuideChannel) -> Bool {
            item.isLinearStation && !item.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                !item.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        // Detail and source selection can reuse metadata by ID alone. Suppress
        // ambiguous neighbours after selection so we never skip over a station.
        func unambiguous(_ item: LiveGuideChannel) -> LiveGuideChannel? {
            channels.contains(where: { $0.id == item.id && $0.stationKey != item.stationKey }) ? nil : item
        }
        let matches = channels.indices.filter {
            let item = channels[$0]
            return item.type == type && item.id == id && (stationKey == nil || item.stationKey == stationKey)
        }
        guard matches.count == 1, let index = matches.first, station(channels[index]),
              stationKey != nil || unambiguous(channels[index]) != nil else { return nil }
        let previous = channels[..<index].last(where: station).flatMap(unambiguous)
        let next = channels[(index + 1)...].first(where: station).flatMap(unambiguous)
        guard previous != nil || next != nil || includingSingle else { return nil }
        return ChannelSteps(current: channels[index], previous: previous, next: next)
    }

    private static func parseDate(_ raw: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }
}

/// Loads channel schedules on demand, a few at a time, and keeps them for a while.
@MainActor
final class LiveGuideModel: ObservableObject {
    enum Schedule: Equatable {
        case loading
        case loaded([LiveGuideProgramme])
        case unavailable

        func unexpired(at now: Date) -> Schedule? {
            guard case let .loaded(rows) = self else { return nil }
            let remaining = rows.filter { $0.end > now }
            return remaining.isEmpty ? nil : .loaded(remaining)
        }

        func hasRemaining(at now: Date) -> Bool {
            guard case let .loaded(rows) = self, let last = rows.last else { return false }
            return last.end > now
        }
    }

    @Published private(set) var schedules: [LiveGuideChannel: Schedule] = [:]
    private var attempts: [LiveGuideChannel: (at: Date, failed: Bool)] = [:]
    private var pending: [LiveGuideChannel: UUID] = [:]
    private var queue: [LiveGuideChannel] = []
    private var jobs: [UUID: Task<Void, Never>] = [:]
    private static let maxConcurrent = 4
    private static let freshFor: TimeInterval = 15 * 60
    private static let retryAfter: TimeInterval = 30

    private let clock: () -> Date
    private let read: (URLRequest) async throws -> (Data, URLResponse)
    let current: () -> Bool
    private let listed: (LiveGuideChannel) -> Bool

    init(current: @escaping () -> Bool, listed: @escaping (LiveGuideChannel) -> Bool = { _ in true },
         clock: @escaping () -> Date = Date.init,
         read: ((URLRequest) async throws -> (Data, URLResponse))? = nil) {
        self.current = current
        self.listed = listed
        self.clock = clock
        if let read {
            self.read = read
        } else {
            let configuration = URLSessionConfiguration.default
            configuration.timeoutIntervalForRequest = 15
            let session = URLSession(configuration: configuration)
            self.read = { try await session.data(for: $0) }
        }
    }

    /// Asks for `channel`'s schedule; a fresh copy is reused and a request already queued is not repeated.
    func request(_ channel: LiveGuideChannel) {
        guard current() else { retire(); return }
        guard listed(channel) else { discard(channel); return }
        guard pending[channel] == nil else { return }
        let now = clock()
        if let attempt = attempts[channel] {
            let interval = attempt.failed ? Self.retryAfter : Self.freshFor
            if (0..<interval).contains(now.timeIntervalSince(attempt.at)) {
                if attempt.failed {
                    let retained = schedules[channel]?.unexpired(at: now) ?? .unavailable
                    if schedules[channel] != retained { schedules[channel] = retained }
                    return
                }
                if schedules[channel]?.hasRemaining(at: now) == true { return }
            }
        }
        pending[channel] = UUID()
        let retained = attempts[channel].map { now >= $0.at } == true ? schedules[channel]?.unexpired(at: now) : nil
        schedules[channel] = retained ?? .loading
        queue.append(channel)
        pump()
    }

    private func discard(_ channel: LiveGuideChannel) {
        if let id = pending.removeValue(forKey: channel) {
            jobs[id]?.cancel()
            queue.removeAll { $0 == channel }
        }
        attempts[channel] = nil
        schedules[channel] = nil
    }

    /// Leave valid responses cached on a trip into a channel. A cancelled task still
    /// occupies its slot until the transport unwinds, even if the viewer returns first.
    func suspendReads() {
        for job in jobs.values { job.cancel() }
        for channel in pending.keys where schedules[channel] == .loading { schedules[channel] = nil }
        queue.removeAll()
        pending.removeAll()
    }

    private func retire() {
        suspendReads()
        attempts.removeAll()
        schedules.removeAll()
    }

    private func pump() {
        while jobs.count < Self.maxConcurrent, !queue.isEmpty {
            let channel = queue.removeFirst()
            guard let id = pending[channel] else { continue }
            jobs[id] = Task { [weak self] in
                guard let self else { return }
                defer { self.jobs[id] = nil; self.pump() }
                guard !Task.isCancelled, self.pending[channel] == id else { return }
                guard self.current() else { self.retire(); return }
                guard self.listed(channel) else { self.discard(channel); return }
                let response = await self.fetch(channel)
                guard !Task.isCancelled, self.pending[channel] == id else { return }
                guard self.current() else { self.retire(); return }
                guard self.listed(channel) else { self.discard(channel); return }
                let finished = self.clock()
                let result: Schedule = response.hasRemaining(at: finished) ? response : .unavailable
                self.pending[channel] = nil
                self.attempts[channel] = (finished, result == .unavailable)
                // A timeout changes the retry deadline, never the end of an on-air programme.
                self.schedules[channel] = result == .unavailable
                    ? self.schedules[channel]?.unexpired(at: finished) ?? .unavailable
                    : result
            }
        }
    }

    private func fetch(_ channel: LiveGuideChannel) async -> Schedule {
        guard let url = LiveGuidePolicy.metaURL(for: channel) else { return .unavailable }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        VortXEdgeAuth.sign(&request)   // no-op except for VortX's own services (the IPTV converter)
        struct Envelope: Decodable {
            struct Meta: Decodable {
                let id, type: String?
                let videos: [LiveGuidePolicy.VideoInput]
            }
            let meta: Meta
        }
        guard let (data, response) = try? await read(request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              envelope.meta.id.map({ $0 == channel.id }) != false,
              envelope.meta.type.map({ $0 == channel.type }) != false else { return .unavailable }
        let programmes = LiveGuidePolicy.programmes(from: envelope.meta.videos)
        return programmes.isEmpty ? .unavailable : .loaded(programmes)
    }
}
