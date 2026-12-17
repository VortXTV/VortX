import Foundation

/// Keep only explicit catalogue numbers for the receiver.
struct GoogleCastEpisode {
    let season: Int?
    let episode: Int?

    init?(isSeries: Bool, season: Int?, episode: Int?) {
        guard isSeries else { return nil }
        self.season = season.flatMap { (0...Int(Int32.max)).contains($0) ? $0 : nil }
        self.episode = episode.flatMap { (1...Int(Int32.max)).contains($0) ? $0 : nil }
    }
}

/// State from a receiver is useful only after the receiver echoes this explicit load's opaque ID.
/// URL equality cannot establish ownership across account/source/episode changes or resumed sessions.
struct GoogleCastPlaybackPolicy {
    static func catalogueTitle(_ title: String?, libraryID: String?, videoID: String?) -> String {
        guard let title, title.utf16.count <= 120,
              !title.unicodeScalars.contains(where: { $0.properties.generalCategory == .control ||
                  $0.properties.generalCategory == .format }) else { return "VortX" }
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != libraryID, name != videoID,
              !name.contains("://"), !name.lowercased().contains("magnet:") else { return "VortX" }
        return name
    }

    private(set) var owner: UUID?
    private(set) var confirmedPosition: Double = 0
    private(set) var duration: Double = 0
    private(set) var pendingSeek: Double?
    private(set) var pendingPaused: Bool?
    private(set) var pauseGeneration: UInt64 = 0
    private var acknowledgedPauseGeneration: UInt64?
    private(set) var suspended = false
    private(set) var reconnectDeadline: TimeInterval?
    private(set) var initialCaptionDeadline: TimeInterval?
    private(set) var initialCaptionPaused: Bool?
    private var resumedSession: AnyObject?
    private var resumedClient: AnyObject?

    var resumePosition: Double { pendingSeek ?? confirmedPosition }

    /// A previously owned status does not authorize a later command. The SDK adapter supplies
    /// the current session/client identities and the receiver's current opaque load receipt.
    func permitsReceiverCommand(echoedOwner: String?, onCurrentSession: Bool, onBoundClient: Bool) -> Bool {
        guard let owner else { return false }
        return !suspended && onCurrentSession && onBoundClient && echoedOwner == owner.uuidString
    }

    mutating func begin(owner: UUID, position: Double, duration: Double, sharingCaption: Bool = false,
                        at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        self.owner = owner
        confirmedPosition = position.isFinite ? min(604800, max(0, position)) : 0
        self.duration = duration.isFinite ? min(604800, max(0, duration)) : 0
        pendingSeek = nil
        pendingPaused = nil
        pauseGeneration = 0
        acknowledgedPauseGeneration = nil
        initialCaptionDeadline = sharingCaption ? uptime + GoogleCastStartPolicy.loadTimeout : nil
        initialCaptionPaused = nil
        resume()
    }
    enum InitialCaptionStep: Equatable {
        case wait, align(position: Double, paused: Bool), transfer, reject
    }
    /// The receiver loads shared text paused. Once it confirms the track, align once with the
    /// moving local playhead. A request ACK alone cannot retire local playback.
    mutating func initialCaptionStep(_ action: GoogleCastCaptionPolicy.Action, localPosition: Double,
                                     localPaused: Bool, receiverPosition: Double, receiverPaused: Bool,
                                     at uptime: TimeInterval) -> InitialCaptionStep {
        guard owner != nil, !suspended else { return .reject }
        guard let deadline = initialCaptionDeadline else { return .transfer }
        guard uptime < deadline, (0...604800).contains(localPosition) else { return .reject }
        initialCaptionDeadline = min(deadline, uptime + 10)
        let aligned = (0...604800).contains(receiverPosition) && abs(localPosition - receiverPosition) <= 1
        if let initialCaptionPaused {
            guard initialCaptionPaused == localPaused, action == .active else { return .reject }
            guard receiverPaused == localPaused, aligned else { return receiverPaused ? .wait : .reject }
        } else {
            guard receiverPaused else { return .reject }
            guard action == .active else { return .wait }
            if !localPaused || !aligned {
                initialCaptionPaused = localPaused
                return .align(position: localPosition, paused: localPaused)
            }
        }
        initialCaptionDeadline = nil
        initialCaptionPaused = nil
        return .transfer
    }
    @discardableResult mutating func requestPaused(_ paused: Bool) -> UInt64 {
        pauseGeneration &+= 1
        if owner != nil { pendingPaused = paused; acknowledgedPauseGeneration = nil }
        return pauseGeneration
    }
    mutating func acknowledgePause(generation: UInt64) -> Bool {
        guard owner != nil, pauseGeneration == generation else { return false }
        acknowledgedPauseGeneration = generation
        return true
    }
    mutating func observePaused(_ paused: Bool, freshAfterAcknowledgement: Bool = false) {
        guard freshAfterAcknowledgement, acknowledgedPauseGeneration == pauseGeneration else { return }
        if pendingPaused == paused { pendingPaused = nil }
    }
    /// Repeated presses follow the last requested jump. Only a receiver sample may advance history.
    func relativeTarget(by seconds: Double) -> Double? {
        guard owner != nil, seconds.isFinite else { return nil }
        let limit = duration > 0 ? duration : 604800
        return min(limit, max(0, resumePosition + seconds))
    }
    mutating func seek(_ target: Double) -> Bool {
        guard owner != nil, target.isFinite, target >= 0, target <= 604800 else { return false }
        pendingSeek = duration > 0 ? min(target, duration) : target
        return true
    }
    mutating func sample(owner: UUID?, position: Double, duration: Double) -> Bool {
        guard let owner, self.owner == owner, !suspended,
              position.isFinite, position >= 0, position <= 604800, duration.isFinite, duration >= 0, duration <= 604800 else { return false }
        if let target = pendingSeek {
            guard abs(position - target) <= 2 else { return false }
            pendingSeek = nil
        }
        confirmedPosition = position
        if duration > 0 { self.duration = duration }
        return true
    }
    /// Suspension and repeated resume callbacks share the first attempt's monotonic bound.
    mutating func suspend(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard owner != nil else { return }
        armReconnect(at: uptime)
        resumedSession = nil; resumedClient = nil
    }
    /// Only an actual SDK didResume callback may make this exact session/client pair ready.
    mutating func didResume(session: AnyObject, client: AnyObject?, at uptime: TimeInterval) {
        guard owner != nil else { return }
        armReconnect(at: uptime)
        resumedSession = nil; resumedClient = nil
        guard !reconnectExpired(at: uptime), let client else { return }
        resumedSession = session; resumedClient = client
    }
    private mutating func armReconnect(at uptime: TimeInterval) {
        suspended = true
        if reconnectDeadline == nil { reconnectDeadline = uptime + 15 }
    }
    func reconnectExpired(at uptime: TimeInterval) -> Bool {
        reconnectDeadline.map { uptime >= $0 } == true
    }
    func permitsReconnect(session: AnyObject, client: AnyObject, echoedOwner: String?,
                          onCurrentSession: Bool, onCurrentClient: Bool, at uptime: TimeInterval) -> Bool {
        guard let owner, suspended, reconnectDeadline != nil, !reconnectExpired(at: uptime) else { return false }
        return resumedSession === session && resumedClient === client &&
            onCurrentSession && onCurrentClient && echoedOwner == owner.uuidString
    }
    mutating func resume() {
        suspended = false; reconnectDeadline = nil
        resumedSession = nil; resumedClient = nil
    }
    mutating func retire() {
        owner = nil; pendingSeek = nil; pendingPaused = nil; acknowledgedPauseGeneration = nil
        initialCaptionDeadline = nil
        initialCaptionPaused = nil
        resume()
    }
}

/// A device picker can close without ever choosing a receiver. During a real load the local player
/// keeps running until the selected receiver reports playable media for this exact command.
enum GoogleCastStartPolicy {
    static let loadTimeout: TimeInterval = 60

    static func canTransfer(playing: Bool, paused: Bool, currentReceipt: Bool) -> Bool {
        currentReceipt && (playing || paused)
    }

    static func timeout(attemptedConnection: Bool, loadIssued: Bool) -> String? {
        if loadIssued {
            return "The receiver did not start this source. Try an SDR MP4 or HLS source. Playback stays on this device."
        }
        return attemptedConnection ? "Google Cast could not connect. Check that both devices use the same Wi-Fi." : nil
    }
}

/// A displayed choice belongs to one physical receiver binding. A newly connected device or
/// an intervening local selection must never inherit permission from the old button.
struct GoogleCastLoadApproval: Equatable {
    let owner: UUID
    let binding: UUID
    let preview: UUID?

    func permits(owner: UUID, binding: UUID, currentSession: Bool, currentClient: Bool,
                 selected: UUID?, sharing: Bool) -> Bool {
        self.owner == owner && self.binding == binding && currentSession && currentClient
            && (!sharing || (preview != nil && preview == selected))
    }
}

/// Local decoder IDs and receiver IDs are separate namespaces. A shared track is
/// identified by the adapter from the exact address and ID in this load.
enum GoogleCastCaptionPolicy {
    enum Selection: Equatable {
        case off, localOnly
        case shared(UUID)
        case primary(id: Int, revision: UInt64, language: String, title: String)
    }
    struct Track {
        enum Kind { case caption, shared, text, other }
        let id: Int
        let kind: Kind
        var language = ""
        var title = ""
    }
    enum Action: Equatable {
        case off, unavailable, active
        case offer(owner: UUID, ids: [Int])
    }

    static func action(for selected: Selection, current: Selection, owner: UUID, tracks: [Track], active: [Int]?) -> Action {
        if current == .off { return .off }
        guard selected == current, tracks.count <= 128,
              let active, active.count <= tracks.count, Set(active).count == active.count,
              tracks.allSatisfy({ $0.id >= 0 }), Set(tracks.map(\.id)).count == tracks.count,
              Set(active).isSubset(of: tracks.map(\.id)) else { return .unavailable }
        let activeText = tracks.filter { $0.kind != .other && active.contains($0.id) }
        guard activeText.count <= 1 else { return .unavailable }
        if case .shared = selected {
            return activeText.first?.kind == .shared ? .active : .unavailable
        }
        guard case let .primary(_, _, language, title) = selected, !language.isEmpty,
              language.lowercased() != "und" else { return .unavailable }
        let matches = tracks.filter {
            $0.kind == .caption && $0.language.lowercased() == language.lowercased() && $0.title == title
        }
        guard matches.count == 1, let id = matches.first?.id else { return .unavailable }
        if active.contains(id) { return .active }
        // Leave the receiver's own active caption choice alone. Retain every other active ID.
        guard activeText.isEmpty else { return .unavailable }
        return .offer(owner: owner, ids: active + [id])
    }

    static func permits(_ offered: Action, now: Action, selected: Selection, current: Selection) -> Bool {
        guard case .offer = offered, case .primary = selected else { return false }
        return offered == now && selected == current
    }
}

enum GoogleCastFormatPolicy {
    // A receiver with no flags still has to acknowledge our load. A speaker cannot show the video.
    static func canSendVideo(audioOut: Bool, videoOut: Bool) -> Bool { videoOut || !audioOut }

    static func contentType(responseType: String?, url: URL) -> String? {
        let type = responseType?.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        if let type, ["video/mp4", "video/webm", "application/x-mpegurl", "application/vnd.apple.mpegurl", "application/dash+xml"].contains(type) { return type }
        // An explicit unsupported response wins over a suggestive filename.
        if let type, type != "application/octet-stream" { return nil }
        switch url.pathExtension.lowercased() {
        case "mp4", "m4v": return "video/mp4"
        case "webm": return "video/webm"
        case "m3u8": return "application/x-mpegurl"
        case "mpd": return "application/dash+xml"
        default: return nil
        }
    }

    static func unsupportedReason(dynamicRange: PlaybackMetadataFacts.DynamicRange, audioCodec: String) -> String? {
        if [.dolbyVision, .pq, .hlg].contains(dynamicRange) {
            return "This HDR source needs receiver-specific format support. Choose an SDR MP4 or HLS source for Google Cast."
        }
        if ["truehd", "audio/true-hd", "dts", "dts-hd", "dca", "audio/vnd.dts", "audio/vnd.dts.hd"].contains(audioCodec.lowercased()) {
            return "This source uses audio that the standard Cast receiver cannot play. Choose an AAC or compatible Dolby source."
        }
        return nil
    }
}

enum CastTorrentRelayPolicy {
    static func sourceIsPinned(_ url: URL, nativeBase: URL) -> Bool {
        guard url.scheme == "http", nativeBase.scheme == "http",
              ReceiverURLPolicy.normalizedHost(url.host ?? "") == "127.0.0.1",
              ReceiverURLPolicy.sameOrigin(url, nativeBase), url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { return false }
        return url.path.range(of: "^/[a-fA-F0-9]{40}/[0-9]+$", options: .regularExpression) != nil
    }

    struct Request: Equatable {
        let method: String
        let range: String?
    }
    static func request(_ header: String, token: String) -> Request? {
        guard token.count == 64, token.allSatisfy({ $0.isHexDigit && !$0.isUppercase }),
              header.utf8.count <= 8192, header.hasSuffix("\r\n\r\n") else { return nil }
        let lines = header.components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard first.count == 3, ["GET", "HEAD"].contains(String(first[0])),
              String(first[1]) == "/cast/\(token)/media.mp4", first[2] == "HTTP/1.1" || first[2] == "HTTP/1.0" else { return nil }
        var range: String?
        var hostCount = 0
        for line in lines.dropFirst() where !line.isEmpty {
            guard !line.hasPrefix(" "), !line.hasPrefix("\t"), let colon = line.firstIndex(of: ":") else { return nil }
            let name = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if name == "host" { hostCount += 1 }
            if name == "transfer-encoding" || name == "expect" || name == "content-length" { return nil }
            if name == "range" {
                guard range == nil,
                      value.range(of: "^bytes=([0-9]+-[0-9]*|-[1-9][0-9]*)$", options: .regularExpression) != nil else { return nil }
                range = value
            }
        }
        guard hostCount == 1 else { return nil }
        return Request(method: String(first[0]), range: range)
    }
}
