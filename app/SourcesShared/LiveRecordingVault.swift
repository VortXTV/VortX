import Foundation

/// Whole milliseconds on the original recording timeline. The end is playable.
struct LiveRecordingBreak: Codable, Hashable, Sendable {
    let start: Int
    let end: Int

    static func position(_ seconds: Double, limit: Double) -> Int? {
        guard seconds.isFinite, limit.isFinite, seconds >= 0, seconds < limit else { return nil }
        return Int(exactly: (seconds * 1000).rounded(.down))
    }

    static func valid(_ ranges: [Self], duration: Int) -> Bool {
        guard duration > 0, ranges.count <= 64 else { return false }
        var previous = 0
        for range in ranges {
            guard previous <= range.start, range.start < range.end, range.end < duration else { return false }
            previous = range.end
        }
        return true
    }

    static func active(_ ranges: [Self], at position: Int, duration: Int) -> Self? {
        guard valid(ranges, duration: duration) else { return nil }
        return ranges.first { $0.start <= position && position < $0.end }
    }

    static func stamp(_ ms: Int) -> String {
        String(format: "%d:%02d.%03d", ms / 60_000, ms / 1000 % 60, ms % 1000)
    }
}

/// One serial writer owns this profile directory while the recording screen holds its
/// viewer lease. A mount is never reused, even when the same station is selected again.
actor LiveRecordingVault {
    struct Limits: Sendable {
        var seconds: Double = 30 * 60
        var rolling = 512 * 1024 * 1024
        var saved = 2 * 1024 * 1024 * 1024
        var reserve = 128 * 1024 * 1024
        static let retention = LiveRecordingStorage.retention
    }

    struct Part: Codable, Equatable, Sendable {
        let bytes: Int
        let seconds: Double
        let offset: Int
    }

    struct Clip: Codable, Equatable, Identifiable, Sendable {
        let id: UUID
        let station: String
        let created: Date
        let target: Int
        let event: String?
        let episode: String?
        var parts: [Part] = []
        var bytes: Int { parts.last.map { $0.offset + $0.bytes } ?? 0 }
        var duration: Double { parts.reduce(0) { $0 + $1.seconds } }

        func retained(_ now: Date) -> Bool { (0..<Limits.retention).contains(now.timeIntervalSince(created)) }

        func valid(limit: Int) -> Bool {
            guard (1...30).contains(target), (1...43_200).contains(parts.count),
                  station.range(of: #"^station\.[0-9a-f]{64}\z"#, options: .regularExpression) != nil,
                  [event, episode].compactMap({ $0 }).allSatisfy({
                      $0.range(of: #"^[0-9a-f]{64}\z"#, options: .regularExpression) != nil
                  }) else { return false }
            var offset = 0
            for part in parts {
                guard part.offset == offset, (564...16_777_216).contains(part.bytes), part.bytes.isMultiple(of: 188),
                      part.seconds >= 0.5, part.seconds.rounded() <= Double(target), offset <= limit - part.bytes else { return false }
                offset += part.bytes
            }
            return true
        }
    }

    struct Library: Codable, Sendable {
        var clips: [Clip] = []
        var rules: [LiveRecordingRule] = []
        var used: Int { clips.reduce(0) { $0 + $1.bytes } }
        var completed: Set<String> { Set(clips.flatMap { [$0.event, $0.episode].compactMap { $0 } }) }
    }

    struct Window: Sendable {
        let seconds: Double
        let saving: Int
        let ready: Bool
    }

    private let folder: URL
    private let limits: Limits
    private let manager = FileManager.default
    private var library = Library()
    private var mount: UUID?
    private var station = ""
    private var target = 0
    private var playing: Clip?
    private var playingRevision: String?
    private var breakCapture: String?
    private var writing: Clip?
    private var ring: [Part] = []
    private var first = 0
    private var bytes = 0
    private var duration = 0.0
    private var index: URL { folder.appendingPathComponent("library.json") }
    private var scratch: URL { folder.appendingPathComponent("buffer", isDirectory: true) }
    private var opened = false
    private let owner: String

    init(root: URL, owner: String, limits: Limits = .init()) {
        self.owner = owner
        folder = root.appendingPathComponent(owner, isDirectory: true)
        self.limits = limits
    }

    private func prepare(_ url: URL) throws {
        var dir = url
        try manager.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let info = try dir.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard info.isDirectory == true, info.isSymbolicLink != true else { throw LiveRecordingFailure.restricted }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try dir.setResourceValues(values)
        #if os(iOS)
        try manager.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: dir.path)
        #endif
    }

    private func file(_ clip: Clip) -> URL { folder.appendingPathComponent(clip.id.uuidString + ".ts") }
    private func segment(_ number: Int) -> URL { scratch.appendingPathComponent("\(number).ts") }

    private func length(_ url: URL) -> Int? {
        guard let info = try? manager.attributesOfItem(atPath: url.path), info[.type] as? FileAttributeType == .typeRegular,
              info[.referenceCount] as? Int == 1 else { return nil }
        return info[.size] as? Int
    }

    private func persist(_ value: Library) throws {
        let data = try JSONEncoder().encode(value)
        guard data.count <= 8 * 1024 * 1024 else { throw LiveRecordingFailure.full }
        try data.write(to: index, options: .atomic)
        library = value
    }

    /// Failed writes and force-quits leave no indexed partial recording. Reconcile those
    /// orphan files, system cache eviction and retention before admitting any playback.
    func open(now: Date) throws -> Library {
        guard mount == nil, owner.range(of: #"^[0-9a-f]{64}\z"#, options: .regularExpression) != nil else {
            throw LiveRecordingFailure.restricted
        }
        try prepare(folder.deletingLastPathComponent())
        try prepare(folder)
        if manager.fileExists(atPath: scratch.path) { try manager.removeItem(at: scratch) }
        var result = Library()
        if manager.fileExists(atPath: index.path) {
            guard let size = length(index), size <= 8 * 1024 * 1024 else { throw LiveRecordingFailure.restricted }
            result = try JSONDecoder().decode(Library.self, from: Data(contentsOf: index))
            guard result.rules.count <= LiveRecordingRule.limit, result.rules.allSatisfy(\.valid),
                  Set(result.rules.map(\.id)).count == result.rules.count, result.clips.count <= 128,
                  Set(result.clips.map(\.id)).count == result.clips.count else { throw LiveRecordingFailure.restricted }
            result.clips = result.clips.filter { clip in
                clip.retained(now) && clip.valid(limit: limits.saved) && length(file(clip)) == clip.bytes
            }
            guard result.used <= limits.saved else { throw LiveRecordingFailure.full }
        }
        let keep = Set(result.clips.map { $0.id.uuidString })
        for item in try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            where ["ts", "breaks"].contains(item.pathExtension) && UUID(uuidString: item.deletingPathExtension().lastPathComponent) != nil &&
                !keep.contains(item.deletingPathExtension().lastPathComponent) {
            if item.pathExtension == "breaks" { try? manager.removeItem(at: item) }
            else { try manager.removeItem(at: item) }
        }
        try persist(result)
        opened = true
        return result
    }

    func save(_ rules: [LiveRecordingRule]) throws {
        guard opened, rules.count <= LiveRecordingRule.limit, rules.allSatisfy(\.valid),
              Set(rules.map(\.id)).count == rules.count else { throw LiveRecordingFailure.full }
        try persist(.init(clips: library.clips, rules: rules))
    }

    func begin(_ id: UUID, station: String, target: Int) throws {
        guard opened, mount == nil, (1...30).contains(target) else { throw LiveRecordingFailure.conflict }
        try prepare(scratch)
        mount = id
        self.station = station
        self.target = target
    }

    func record(_ id: UUID, plan: LiveRecordingPlan?, now: Date) throws {
        guard mount == id, playing == nil, writing == nil else { throw LiveRecordingFailure.conflict }
        guard library.clips.count < 128, library.used < limits.saved else { throw LiveRecordingFailure.full }
        let clip = Clip(id: UUID(), station: station, created: now, target: target, event: plan?.event, episode: plan?.episode)
        try Data().write(to: file(clip), options: .withoutOverwriting)
        writing = clip
    }

    /// Media is already validated by the single upstream reader. Keep the ring and the
    /// append-only capture separate so evicting an old seek position never truncates a save.
    func append(_ data: Data, seconds: Double, mount id: UUID) throws -> Window {
        guard mount == id, playing == nil, (564...16_777_216).contains(data.count), data.count.isMultiple(of: 188),
              seconds >= 0.5, seconds.rounded() <= Double(target) else { throw LiveRecordingFailure.changed }
        let needed = data.count * (writing == nil ? 1 : 2)
        guard data.count <= limits.rolling, seconds <= limits.seconds,
              let free = try manager.attributesOfFileSystem(forPath: folder.path)[.systemFreeSize] as? NSNumber,
              free.int64Value >= Int64(needed + limits.reserve) else { throw LiveRecordingFailure.full }
        if let writing {
            guard writing.bytes + data.count <= limits.saved - library.used, writing.parts.count < 43_200 else {
                throw LiveRecordingFailure.full
            }
        }
        while !ring.isEmpty && (bytes + data.count > limits.rolling || duration + seconds > limits.seconds) {
            try manager.removeItem(at: segment(first))
            let removed = ring.removeFirst()
            bytes -= removed.bytes
            duration -= removed.seconds
            first += 1
        }
        try data.write(to: segment(first + ring.count), options: .withoutOverwriting)
        ring.append(.init(bytes: data.count, seconds: seconds, offset: 0))
        duration += seconds
        bytes += data.count
        if let url = writing.map(file), let offset = writing?.bytes {
            guard length(url) == offset else { throw LiveRecordingFailure.missing }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(offset))
            try handle.write(contentsOf: data)
            writing?.parts.append(.init(bytes: data.count, seconds: seconds, offset: offset))
        }
        return .init(seconds: duration, saving: writing?.bytes ?? 0, ready: duration >= Double(target * 3))
    }

    func finish(_ id: UUID, keep: Bool) throws -> Library {
        guard mount == id else { throw LiveRecordingFailure.changed }
        if let clip = writing {
            writing = nil
            if !keep || clip.parts.isEmpty || length(file(clip)) != clip.bytes {
                try manager.removeItem(at: file(clip))
            } else {
                var next = library
                next.clips.insert(clip, at: 0)
                do { try persist(next) } catch {
                    try? manager.removeItem(at: file(clip))
                    throw error
                }
            }
        }
        return library
    }

    func stop(_ id: UUID, keep: Bool) throws -> Library {
        guard mount == id else { throw LiveRecordingFailure.changed }
        defer {
            mount = nil
            playing = nil
            playingRevision = nil
            breakCapture = nil
            station = ""
            ring.removeAll()
            first = 0
            bytes = 0
            duration = 0
            try? manager.removeItem(at: scratch)
        }
        return try finish(id, keep: keep)
    }

    func export(_ clip: Clip, now: Date) throws -> URL {
        guard opened, library.clips.contains(clip), clip.retained(now), length(file(clip)) == clip.bytes else {
            throw LiveRecordingFailure.missing
        }
        return file(clip)
    }

    func delete(_ clip: Clip) throws -> Library {
        guard opened, playing == nil, library.clips.contains(clip) else { throw LiveRecordingFailure.changed }
        let url = file(clip)
        if manager.fileExists(atPath: url.path) { try manager.removeItem(at: url) }
        try? manager.removeItem(at: breakFile(clip))
        try persist(.init(clips: library.clips.filter { $0.id != clip.id }, rules: library.rules))
        return library
    }

    func play(_ clip: Clip, mount id: UUID, now: Date) throws {
        guard mount == nil else { throw LiveRecordingFailure.conflict }
        _ = try export(clip, now: now)
        mount = id
        station = clip.station
        target = clip.target
        playing = clip
        playingRevision = revision(clip)
    }

    // Keep optional notes separate from the media and catalogue. A bad sidecar cannot block playback.
    private struct BreakSheet: Codable {
        let capture: String
        let ranges: [LiveRecordingBreak]
    }

    private func breakFile(_ clip: Clip) -> URL { folder.appendingPathComponent(clip.id.uuidString + ".breaks") }

    private func revision(_ clip: Clip) -> String? {
        let url = file(clip)
        guard length(url) == clip.bytes, let info = try? manager.attributesOfItem(atPath: url.path),
              let modified = info[.modificationDate] as? Date, let number = info[.systemFileNumber] as? NSNumber
        else { return nil }
        return "\(number):\(modified.timeIntervalSinceReferenceDate.bitPattern)"
    }

    func breaks(mount id: UUID, now: Date, replacing: [LiveRecordingBreak]? = nil) throws -> [LiveRecordingBreak] {
        guard mount == id, let clip = playing, clip.retained(now), let playingRevision,
              revision(clip) == playingRevision, !Task.isCancelled else { throw LiveRecordingFailure.changed }
        let url = breakFile(clip), duration = Int(clip.duration * 1000)
        if replacing == nil, length(url) == nil { return [] }
        let encoder = JSONEncoder()
        if breakCapture == nil {
            encoder.outputFormatting = [.sortedKeys]
            let identity = try encoder.encode(clip)
            breakCapture = LiveGuideChannel.digest(owner + playingRevision + String(decoding: identity, as: UTF8.self))
        }
        guard let capture = breakCapture else { throw LiveRecordingFailure.changed }
        if let replacing {
            guard LiveRecordingBreak.valid(replacing, duration: duration) else { throw LiveRecordingFailure.changed }
            if replacing.isEmpty {
                if manager.fileExists(atPath: url.path) { try manager.removeItem(at: url) }
            } else {
                let data = try encoder.encode(BreakSheet(capture: capture, ranges: replacing))
                try data.write(to: url, options: .atomic)
            }
            return replacing
        }
        guard let size = length(url), size <= 8192,
              let sheet = try? JSONDecoder().decode(BreakSheet.self, from: Data(contentsOf: url)),
              sheet.capture == capture, LiveRecordingBreak.valid(sheet.ranges, duration: duration) else { return [] }
        return sheet.ranges
    }

    /// Only the local playlist and an exact numbered entry in its current window are routable.
    /// No supplied path is ever used as a filename or forwarded to a provider.
    func resource(_ name: String, mount id: UUID) throws -> Data {
        guard mount == id else { throw LiveRecordingFailure.changed }
        let parts = playing?.parts ?? ring
        guard !parts.isEmpty else { throw LiveRecordingFailure.missing }
        if name == "live.m3u8" {
            var text = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:\(target)\n#EXT-X-MEDIA-SEQUENCE:\(first)\n"
            if playing != nil { text += "#EXT-X-PLAYLIST-TYPE:VOD\n" }
            for (index, part) in parts.enumerated() {
                text += "#EXTINF:\(part.seconds),\n\(first + index).ts\n"
            }
            if playing != nil { text += "#EXT-X-ENDLIST\n" }
            return Data(text.utf8)
        }
        guard let number = Int(name.dropLast(3)), name == "\(number).ts", (first..<(first + parts.count)).contains(number)
        else { throw LiveRecordingFailure.missing }
        let part = parts[number - first]
        let url = playing.map(file) ?? segment(number)
        guard length(url) == (playing?.bytes ?? part.bytes) else { throw LiveRecordingFailure.missing }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(part.offset))
        guard let data = try handle.read(upToCount: part.bytes), data.count == part.bytes else { throw LiveRecordingFailure.missing }
        return data
    }
}
