import Foundation

/// How the player reaches one load's media.
enum PlayerLoadTransportKind: String, Sendable {
    /// The add-on's own URL. The player follows any redirect itself, inside its open.
    case addon
    /// A final media URL resolved ahead of the load: the prepared next episode's captured transport.
    case final
    /// A server or proxy on this device (torrent engine, NNTP, trailer proxy).
    case loopback

    static func classify(_ url: URL, resolvedFinal: Bool = false) -> Self {
        if let host = url.host?.lowercased(), isLoopback(host) { return .loopback }
        return resolvedFinal ? .final : .addon
    }

    private static func isLoopback(_ host: String) -> Bool {
        let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return bare == "localhost" || bare == "::1" || bare.hasPrefix("127.") || bare.hasSuffix(".localhost")
    }
}

/// The release lines that time one load. A media URL can carry a token in its user info, path or query, so a
/// line names the host and a short per-run hash of the whole URL, never the URL itself.
enum PlayerLoadDiagnostics {
    private static let maxFormatLength = 32

    static func issuedLine(token: String, entryID: Int64, kind: PlayerLoadTransportKind, url: URL, start: Double?) -> String {
        let host = url.host?.lowercased() ?? "-"
        let startText = start.map { String(format: "%.3f", $0) } ?? "-"
        return "loadfile issued token=\(token) entry=\(entryID) kind=\(kind.rawValue) host=\(host) "
            + "url=\(VXProbeRedaction.token("url", url.absoluteString)) start=\(startText)"
    }

    static func startFileLine(token: String?, entryID: Int64, sinceLoadfileMs: Int?) -> String {
        "start-file token=\(token ?? "-") entry=\(entryID) afterLoadfileMs=\(text(sinceLoadfileMs))"
    }

    static func openStatsLine(token: String, fileFormat: String?, openMs: Int?, byteSeeks: Int?) -> String {
        let format = fileFormat.map(sanitizedFormat).flatMap { $0.isEmpty ? nil : $0 } ?? "-"
        return "open stats token=\(token) format=\(format) openMs=\(text(openMs)) byteSeeks=\(text(byteSeeks))"
    }

    /// A demuxer name is a short plain word list ("matroska,webm"). Anything else is dropped, and the result
    /// is capped, so an unexpected property value cannot carry text into the log.
    static func sanitizedFormat(_ raw: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789,_-")
        return String(raw.lowercased().filter { allowed.contains($0) }.prefix(maxFormatLength))
    }

    static func elapsedMs(fromNs start: UInt64, toNs end: UInt64) -> Int {
        guard end > start else { return 0 }
        return Int((end - start) / 1_000_000)
    }

    private static func text(_ value: Int?) -> String { value.map(String.init) ?? "-" }
}

/// One point of a binge handoff, from the end of an episode to the next one's first frame and audio.
enum BingeHandoffMark: String, Sendable, CaseIterable {
    case loadfile
    case startFile = "start"
    case loaded
    case frame
    case audio
}

/// Whether the libmpv prefetch of the next file opened it (BingePrefetchHandoff.swift).
enum BingeHandoffPrefetch: String, Sendable {
    case used
    case missed
    case notArmed = "not-armed"
}

/// What the next episode's load opened: the add-on URL, or a final URL resolved ahead of it.
enum BingeHandoffTransport: String, Sendable {
    case final
    case addon
}

/// The state of one handoff summary. Marks can arrive before the player binds the issued load (the controller
/// marks loadfile and START_FILE synchronously inside the load), so the latest load's marks wait in one slot
/// until the bind adopts them. Only a load bound within `maxArmAgeMs` of an end of episode is summarized.
struct BingeHandoffTimeline<Owner: Hashable & Sendable>: Sendable {
    static var maxArmAgeMs: UInt64 { 120_000 }

    private var eofAtMs: UInt64?
    private var prefetch = BingeHandoffPrefetch.notArmed
    private var transport = BingeHandoffTransport.addon
    private var owner: Owner?
    private var marks: [BingeHandoffMark: UInt64] = [:]
    /// The loadfile mark is the bind time, standing in until the engine marks the real loadfile. Apple marks
    /// it before the bind; Android builds the next engine after the accepted switch, so its mark comes later.
    private var loadfileProvisional = false
    private var stagedOwner: Owner?
    private var stagedMarks: [BingeHandoffMark: UInt64] = [:]
    private var written = false

    mutating func armAtEOF(nowMs: UInt64, prefetch: BingeHandoffPrefetch = .notArmed) {
        eofAtMs = nowMs
        self.prefetch = prefetch
        transport = .addon
        owner = nil
        marks = [:]
        loadfileProvisional = false
        written = false
    }

    /// Binds the issued load of the advance. A retry of the same advance binds its newer load and drops the
    /// older load's marks; the end-of-episode anchor stays.
    mutating func bind(owner: Owner, nowMs: UInt64, transport: BingeHandoffTransport = .addon) {
        guard let eofAtMs, !written, nowMs >= eofAtMs, nowMs - eofAtMs <= Self.maxArmAgeMs else { return }
        self.owner = owner
        self.transport = transport
        marks = stagedOwner == owner ? stagedMarks : [:]
        loadfileProvisional = marks[.loadfile] == nil
        if loadfileProvisional { marks[.loadfile] = nowMs }
        if stagedOwner == owner {
            stagedOwner = nil
            stagedMarks = [:]
        }
    }

    /// Records the first time `owner` reached `mark`. Returns the summary once the bound load has both its
    /// first frame and its audio.
    mutating func mark(_ mark: BingeHandoffMark, owner: Owner, nowMs: UInt64, label: String) -> String? {
        if owner == self.owner, !written {
            if mark == .loadfile, loadfileProvisional {
                marks[.loadfile] = nowMs
                loadfileProvisional = false
            } else if marks[mark] == nil {
                marks[mark] = nowMs
            }
            guard marks[.frame] != nil, marks[.audio] != nil else { return nil }
            written = true
            return summary(label: label)
        }
        if mark == .loadfile {
            stagedOwner = owner
            stagedMarks = [.loadfile: nowMs]
        } else if owner == stagedOwner, stagedMarks[mark] == nil {
            stagedMarks[mark] = nowMs
        }
        return nil
    }

    /// The controller's verdict on the prefetch for the load `owner`, once its open completed. Ignored for any
    /// other load, so a stale verdict never labels the bound handoff.
    mutating func notePrefetch(_ prefetch: BingeHandoffPrefetch, owner: Owner) {
        guard eofAtMs != nil, !written, owner == self.owner || owner == stagedOwner else { return }
        self.prefetch = prefetch
    }

    /// The deadline of a lane that never marks audio. Writes what is known, once.
    mutating func finish(owner: Owner, label: String) -> String? {
        guard owner == self.owner, !written else { return nil }
        written = true
        return summary(label: label)
    }

    private func summary(label: String) -> String {
        let anchor = eofAtMs ?? 0
        func offset(_ mark: BingeHandoffMark) -> String {
            guard let at = marks[mark] else { return "-" }
            return at >= anchor ? "+\(at - anchor)ms" : "-\(anchor - at)ms"
        }
        return "handoff token=\(label) eof=+0ms loadfile=\(offset(.loadfile)) start=\(offset(.startFile)) "
            + "loaded=\(offset(.loaded)) frame=\(offset(.frame)) audio=\(offset(.audio)) "
            + "prefetch=\(prefetch.rawValue) transport=\(transport.rawValue)"
    }
}

/// Thread-safe owner of one handoff timeline. The player marks from the main actor, the mpv controller from
/// its event thread; the summary is written outside the lock.
final class BingeHandoffRecorder<Owner: Hashable & Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var timeline = BingeHandoffTimeline<Owner>()
    private let nowMs: @Sendable () -> UInt64
    private let label: @Sendable (Owner) -> String
    private let emit: @Sendable (String) -> Void

    init(nowMs: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds / 1_000_000 },
         label: @escaping @Sendable (Owner) -> String,
         emit: @escaping @Sendable (String) -> Void) {
        self.nowMs = nowMs
        self.label = label
        self.emit = emit
    }

    func armAtEOF(prefetch: BingeHandoffPrefetch = .notArmed) {
        let now = nowMs()
        locked { $0.armAtEOF(nowMs: now, prefetch: prefetch) }
    }

    func bind(owner: Owner, transport: BingeHandoffTransport = .addon) {
        let now = nowMs()
        locked { $0.bind(owner: owner, nowMs: now, transport: transport) }
    }

    func mark(_ mark: BingeHandoffMark, owner: Owner) {
        let now = nowMs()
        let name = label(owner)
        if let line = locked({ $0.mark(mark, owner: owner, nowMs: now, label: name) }) { emit(line) }
    }

    func notePrefetch(_ prefetch: BingeHandoffPrefetch, owner: Owner) {
        locked { $0.notePrefetch(prefetch, owner: owner) }
    }

    func finish(owner: Owner) {
        let name = label(owner)
        if let line = locked({ $0.finish(owner: owner, label: name) }) { emit(line) }
    }

    private func locked<Value>(_ body: (inout BingeHandoffTimeline<Owner>) -> Value) -> Value {
        lock.lock(); defer { lock.unlock() }
        return body(&timeline)
    }
}
