import Foundation
import Libavformat
import Libavutil

// MARK: - Source index cache

/// Process-wide cache of the bytes a remote Matroska source needs before it can produce its first packet: the
/// container header, the first clusters `avformat_find_stream_info` probes, and the file tail that holds the
/// Cues (and, in mkvmerge layouts, the Tags).
///
/// Every seek outside the mounted HLS window rebuilds the DV remux mount. Without this cache each rebuild reopens
/// the URL from byte 0, re-reads the header, re-probes the first clusters, then on the resume seek jumps to the
/// file tail to parse the Cues again, jumps back, and finally jumps to the target cluster: five sequential HTTP
/// connections (about 4 seconds of input-open plus a 4 second index re-read on a debrid proxy) before the first
/// frame. With the cache, a remount of the same source opens straight at the target cluster.
///
/// Memory is bounded: at most `maximumEntries` sources, each holding at most `indexByteBudget` bytes of
/// header and probe data plus one `tailWindowBytes` tail window. Keys combine the URL with the request headers
/// and are never logged.
final class VortXRemuxSourceIndexCache: @unchecked Sendable {
    static let shared = VortXRemuxSourceIndexCache()

    /// The playing title plus the next episode a binge preparation mounts alongside it.
    static let maximumEntries = 2
    /// Header and probe bytes kept per source. find_stream_info reads at most the 5 MB probesize the remux sets.
    static let indexByteBudget = 8 * 1_024 * 1_024
    /// Bytes at the end of the file fetched in one request when the demuxer first needs any of them. The Cues
    /// of a two hour 4K title (about 3,000 cue points) are well under 200 KB.
    static let tailWindowBytes: Int64 = 2 * 1_024 * 1_024

    private let lock = NSLock()
    /// Least recently used first.
    private var entries: [(key: String, entry: Entry)] = []

    func entry(forKey key: String) -> Entry {
        lock.lock()
        defer { lock.unlock() }
        if let index = entries.firstIndex(where: { $0.key == key }) {
            let found = entries.remove(at: index)
            entries.append(found)
            return found.entry
        }
        let created = Entry()
        entries.append((key, created))
        if entries.count > Self.maximumEntries {
            entries.removeFirst(entries.count - Self.maximumEntries)
        }
        return created
    }

    /// True once the tail window of a known-size source is cached.
    func coversTail(forKey key: String) -> Bool {
        lock.lock()
        let entry = entries.first(where: { $0.key == key })?.entry
        lock.unlock()
        guard let entry, let size = entry.knownSize else { return false }
        return entry.covers(Self.tailStart(size: size), size)
    }

    func discard(_ entry: Entry) {
        lock.lock()
        entries.removeAll { $0.entry === entry }
        lock.unlock()
    }

    static func tailStart(size: Int64) -> Int64 {
        max(0, size - tailWindowBytes)
    }

    /// Cached byte ranges of one source. Ranges are sorted, disjoint and never adjacent (adjacent stores merge).
    final class Entry: @unchecked Sendable {
        private struct CachedRange {
            var start: Int64
            var bytes: Data
            var end: Int64 { start + Int64(bytes.count) }
        }

        private let lock = NSLock()
        private var size: Int64 = -1
        private var ranges: [CachedRange] = []
        private var indexBytes = 0
        private var tailWarmInFlight = false

        var knownSize: Int64? {
            lock.lock()
            defer { lock.unlock() }
            return size > 0 ? size : nil
        }

        var storedByteCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return ranges.reduce(0) { $0 + $1.bytes.count }
        }

        /// Records the size of a seekable source on its first open. A later open that reports a different size
        /// means the URL now serves different bytes, so the caller must stop trusting this entry.
        func adopt(size reported: Int64) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if size <= 0 {
                size = reported
                return true
            }
            return size == reported
        }

        /// Copies cached bytes starting exactly at `position`. Returns 0 when that byte is not cached.
        func copy(at position: Int64, into buffer: UnsafeMutableRawPointer, capacity: Int) -> Int {
            guard capacity > 0 else { return 0 }
            lock.lock()
            defer { lock.unlock() }
            guard let range = ranges.first(where: { $0.start <= position && position < $0.end }) else { return 0 }
            let offset = Int(position - range.start)
            let count = min(capacity, range.bytes.count - offset)
            range.bytes.withUnsafeBytes { source in
                guard let base = source.baseAddress else { return }
                buffer.copyMemory(from: base.advanced(by: offset), byteCount: count)
            }
            return count
        }

        /// Stores bytes read at `position`. Header and probe bytes count against `indexByteBudget`; tail window
        /// bytes are bounded by the window itself. Returns false once the index budget is exhausted.
        func store(_ bytes: UnsafeRawBufferPointer, at position: Int64, countsAgainstIndexBudget: Bool) -> Bool {
            guard let base = bytes.baseAddress, !bytes.isEmpty, position >= 0 else { return true }
            lock.lock()
            defer { lock.unlock() }
            if countsAgainstIndexBudget {
                guard indexBytes + bytes.count <= VortXRemuxSourceIndexCache.indexByteBudget else { return false }
                indexBytes += bytes.count
            }
            let start = position
            let end = position + Int64(bytes.count)
            // Sequential reads extend the range that ends exactly where they begin.
            if let index = ranges.firstIndex(where: { $0.end == start }),
               index + 1 == ranges.count || ranges[index + 1].start > end {
                ranges[index].bytes.append(base.assumingMemoryBound(to: UInt8.self), count: bytes.count)
                return true
            }
            let touching = ranges.indices.filter { ranges[$0].start <= end && ranges[$0].end >= start }
            let lower = touching.map { ranges[$0].start }.reduce(start, min)
            let upper = touching.map { ranges[$0].end }.reduce(end, max)
            var merged = Data(count: Int(upper - lower))
            merged.withUnsafeMutableBytes { destination in
                guard let target = destination.baseAddress else { return }
                for index in touching {
                    ranges[index].bytes.withUnsafeBytes { source in
                        guard let from = source.baseAddress else { return }
                        target.advanced(by: Int(ranges[index].start - lower))
                            .copyMemory(from: from, byteCount: source.count)
                    }
                }
                target.advanced(by: Int(start - lower)).copyMemory(from: base, byteCount: bytes.count)
            }
            if let first = touching.first, let last = touching.last {
                ranges.removeSubrange(first...last)
            }
            let insertion = ranges.firstIndex(where: { $0.start > lower }) ?? ranges.count
            ranges.insert(CachedRange(start: lower, bytes: merged), at: insertion)
            return true
        }

        func covers(_ lower: Int64, _ upper: Int64) -> Bool {
            guard lower < upper else { return true }
            lock.lock()
            defer { lock.unlock() }
            return ranges.contains { $0.start <= lower && upper <= $0.end }
        }

        /// Claims the single background tail warm of this source. False when one is already running.
        func beginTailWarm() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !tailWarmInFlight else { return false }
            tailWarmInFlight = true
            return true
        }

        func endTailWarm() {
            lock.lock()
            tailWarmInFlight = false
            lock.unlock()
        }
    }
}

// MARK: - Per-mount input

/// The custom AVIOContext a DV remux mount demuxes through. It serves cached index bytes from
/// `VortXRemuxSourceIndexCache` and opens libav's own HTTP protocol (with the mount's options and interrupt
/// callback, so cancellation and FFmpeg's reconnect handling behave exactly as before) only for bytes the cache
/// does not hold. Seeks are lazy: a seek only moves the read position, and the next read decides whether the
/// bytes come from the cache, from the open connection (reading through a short forward gap), or from a new
/// ranged request. A source that proves not seekable, or reports no size, is passed straight through.
///
/// A warm open never reaches the upstream: its first network request happens later, inside a demuxer read.
/// `holdUntilUpstreamAnswers` lets the owner keep its open-in-flight latch raised until that request answers.
///
/// Single-threaded: libav calls the callbacks on the producer thread that owns the AVFormatContext. The owner
/// must call `close()` after `avformat_close_input` (custom IO is never freed by libav).
final class VortXRemuxSourceInput {
    struct ProtocolOption: Sendable {
        let key: String
        let value: String
    }

    /// Why a `holdUntilUpstreamAnswers` hold ended.
    enum UpstreamHoldRelease: String {
        case answered      // a read delivered bytes that came from the network
        case failedTwice   // reads failed `upstreamHoldFailureBudget` times before any network byte
        case closed        // the input closed first
    }

    /// Failed reads a hold tolerates before the first network byte: the cold attempt plus the single warm retry
    /// the open gives a cold source.
    static let upstreamHoldFailureBudget = 2

    private enum Mode {
        case undetermined   // cold source, nothing opened yet
        case indexed        // seekable source of known size: cache in use
        case passThrough    // not seekable or size unknown: plain forwarding to one connection
    }

    /// Forward gaps up to this size are read through on the open connection instead of reconnecting. At
    /// debrid speeds a megabyte costs tens of milliseconds, far less than a new ranged request.
    static let forwardReadThroughBytes: Int64 = 1_024 * 1_024
    private static let outerBufferBytes = 64 * 1_024
    private static let scratchBytes = 64 * 1_024

    private(set) var avio: UnsafeMutablePointer<AVIOContext>?
    private let url: String
    private let options: [ProtocolOption]
    private let interrupt: AVIOInterruptCB
    private let entry: VortXRemuxSourceIndexCache.Entry
    private let startedWarm: Bool
    private var mode: Mode
    private var size: Int64
    private var position: Int64 = 0
    private var inner: UnsafeMutablePointer<AVIOContext>?
    private var innerPosition: Int64 = 0
    private var scratch: UnsafeMutablePointer<UInt8>?
    private var recording = true
    private var tailFetchAttempted = false
    private var startedTailWarm = false
    private var cacheHitBytes: Int64 = 0
    private var networkBytes: Int64 = 0
    private var networkOpens = 0
    private var tailFetches = 0
    /// Bytes handed to the demuxer, which is what the outer AVIOContext's `bytes_read` counts.
    private var deliveredBytes: Int64 = 0
    private var upstreamHold: ((UpstreamHoldRelease, Int64) -> Void)?
    private var upstreamHoldFailures = 0

    /// Only remote byte-range sources benefit; local files and other protocols keep libav's direct open.
    static func isEligible(url: String) -> Bool {
        let lowered = url.lowercased()
        return lowered.hasPrefix("http://") || lowered.hasPrefix("https://")
    }

    static func cacheKey(url: String, headers: [String: String]) -> String {
        ([url] + headers.keys.sorted().map { "\($0): \(headers[$0] ?? "")" }).joined(separator: "\n")
    }

    /// `protocolOptions` is the dictionary the mount hands to `avformat_open_input`; it is copied, not consumed.
    init?(url: String, cacheKey: String, protocolOptions: OpaquePointer?, interrupt: AVIOInterruptCB) {
        self.url = url
        self.interrupt = interrupt
        var copied: [ProtocolOption] = []
        var cursor: UnsafePointer<AVDictionaryEntry>?
        while let next = av_dict_iterate(protocolOptions, cursor) {
            if let key = next.pointee.key, let value = next.pointee.value {
                copied.append(ProtocolOption(key: String(cString: key), value: String(cString: value)))
            }
            cursor = next
        }
        options = copied
        entry = VortXRemuxSourceIndexCache.shared.entry(forKey: cacheKey)
        if let known = entry.knownSize {
            mode = .indexed
            size = known
            startedWarm = true
        } else {
            mode = .undetermined
            size = -1
            startedWarm = false
        }
        guard let buffer = av_malloc(Self.outerBufferBytes)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let opaque = Unmanaged.passUnretained(self).toOpaque()
        guard let context = avio_alloc_context(
            buffer, Int32(Self.outerBufferBytes), 0, opaque,
            vortxRemuxSourceInputRead, nil, vortxRemuxSourceInputSeek
        ) else {
            av_free(buffer)
            return nil
        }
        context.pointee.seekable = sourceSeekableNormal
        avio = context
    }

    deinit {
        close()
    }

    /// Ends the header, probe and resume-seek phase: later reads are media and are never cached. Starts a
    /// background fetch of the tail window when this mount never needed it, so the first far seek finds the
    /// Cues already cached. Returns a one-line receipt for diagnostics (no URL, no headers).
    func finishIndexPhase() -> String {
        recording = false
        if mode == .indexed, size > 0 {
            let tailStart = VortXRemuxSourceIndexCache.tailStart(size: size)
            if !entry.covers(tailStart, size), entry.beginTailWarm() {
                startedTailWarm = true
                let job = VortXRemuxTailWarm(
                    url: url, options: options, start: tailStart, size: size, entry: entry)
                let thread = Thread { job.run() }
                thread.name = "vortx.dvremux.tailwarm"
                thread.qualityOfService = .utility
                thread.start()
            }
        }
        let modeName: String
        switch mode {
        case .undetermined: modeName = "undetermined"
        case .indexed: modeName = "indexed"
        case .passThrough: modeName = "passthrough"
        }
        return "source index cache start=\(startedWarm ? "warm" : "cold") mode=\(modeName) "
            + "hitBytes=\(cacheHitBytes) networkBytes=\(networkBytes) networkOpens=\(networkOpens) "
            + "tailFetches=\(tailFetches) cachedBytes=\(entry.storedByteCount) tailWarm=\(startedTailWarm ? 1 : 0) "
            + "latchHeld=\(upstreamHold != nil ? 1 : 0)"
    }

    /// Arms a one-shot `release` for an open that returned without reaching the upstream (a warm open served from
    /// the cache). It fires on the producer thread, inside the read callback, at the first of: a read that
    /// delivers bytes after any came from the network (`answered`), the `upstreamHoldFailureBudget`th failed read
    /// before any network byte (`failedTwice`), or `close()` (`closed`). Its second argument is the bytes handed to
    /// the demuxer including that read, the value the outer AVIOContext's `bytes_read` holds once libav accounts
    /// for the read. Returns false and arms nothing when the open already read from the network.
    func holdUntilUpstreamAnswers(_ release: @escaping (UpstreamHoldRelease, Int64) -> Void) -> Bool {
        guard avio != nil, networkBytes == 0 else { return false }
        upstreamHold = release
        upstreamHoldFailures = 0
        return true
    }

    private func releaseUpstreamHold(_ reason: UpstreamHoldRelease) {
        guard let release = upstreamHold else { return }
        upstreamHold = nil
        release(reason, deliveredBytes)
    }

    func close() {
        releaseUpstreamHold(.closed)
        closeInner()
        if let scratch {
            scratch.deallocate()
            self.scratch = nil
        }
        if let context = avio {
            let backing = context.pointee.buffer
            var freeing: UnsafeMutablePointer<AVIOContext>? = context
            avio_context_free(&freeing)
            if let backing { av_free(backing) }
            avio = nil
        }
    }

    // MARK: AVIO callbacks

    fileprivate func read(into buffer: UnsafeMutablePointer<UInt8>, capacity: Int32) -> Int32 {
        let result = serve(into: buffer, capacity: capacity)
        if result > 0 { deliveredBytes += Int64(result) }
        if upstreamHold != nil {
            if networkBytes > 0 {
                releaseUpstreamHold(.answered)
            } else if result < 0, result != sourceErrorEOF, result != sourceErrorExit {
                // EOF and our own interrupt end the mount anyway; only an upstream error spends the budget.
                upstreamHoldFailures += 1
                if upstreamHoldFailures >= Self.upstreamHoldFailureBudget { releaseUpstreamHold(.failedTwice) }
            }
        }
        return result
    }

    private func serve(into buffer: UnsafeMutablePointer<UInt8>, capacity: Int32) -> Int32 {
        guard capacity > 0 else { return sourceErrorEOF }
        if mode == .undetermined {
            let opened = openInner(at: 0)
            if opened < 0 { return opened }
            if mode == .passThrough, position != 0, let inner {
                let moved = avio_seek(inner, position, sourceSeekSet)
                if moved < 0 { return Int32(truncatingIfNeeded: moved) }
            }
        }
        if mode == .passThrough {
            guard let inner else { return sourceErrorEOF }
            let count = avio_read_partial(inner, buffer, capacity)
            if count == 0 || count == sourceErrorEOF { return sourceErrorEOF }
            if count > 0 {
                position += Int64(count)
                networkBytes += Int64(count)
            }
            return count
        }
        if position >= size { return sourceErrorEOF }
        let wanted = Int(min(Int64(capacity), size - position))
        let hit = entry.copy(at: position, into: UnsafeMutableRawPointer(buffer), capacity: wanted)
        if hit > 0 {
            position += Int64(hit)
            cacheHitBytes += Int64(hit)
            return Int32(hit)
        }
        let sequential = inner != nil && innerPosition == position
        if !sequential, !tailFetchAttempted, position >= VortXRemuxSourceIndexCache.tailStart(size: size) {
            let fetched = fetchTail()
            if fetched < 0 { return fetched }
            let tailHit = entry.copy(at: position, into: UnsafeMutableRawPointer(buffer), capacity: wanted)
            if tailHit > 0 {
                position += Int64(tailHit)
                cacheHitBytes += Int64(tailHit)
                return Int32(tailHit)
            }
        }
        let positioned = positionInner(at: position)
        if positioned < 0 { return positioned }
        guard let inner else { return sourceErrorEOF }
        let count = avio_read_partial(inner, buffer, Int32(wanted))
        if count == 0 || count == sourceErrorEOF { return sourceErrorEOF }
        if count < 0 {
            // Drop the connection so the next read (after the demuxer's own resync seek) starts a clean request
            // instead of inheriting this context's sticky error.
            closeInner()
            return count
        }
        record(UnsafeRawBufferPointer(start: buffer, count: Int(count)), at: position)
        position += Int64(count)
        innerPosition += Int64(count)
        networkBytes += Int64(count)
        return count
    }

    fileprivate func seek(offset: Int64, whence: Int32) -> Int64 {
        let base = whence & ~sourceSeekForce
        if base & sourceSeekSize != 0 {
            if mode == .undetermined {
                let opened = openInner(at: 0)
                if opened < 0 { return Int64(opened) }
            }
            if mode == .passThrough, let inner { return avio_size(inner) }
            return size > 0 ? size : Int64(sourceErrorENOSYS)
        }
        let target: Int64
        switch base {
        case sourceSeekSet: target = offset
        case sourceSeekCur: target = position + offset
        case sourceSeekEnd:
            guard size > 0 else { return Int64(sourceErrorENOSYS) }
            target = size + offset
        default:
            return Int64(sourceErrorEINVAL)
        }
        guard target >= 0 else { return Int64(sourceErrorEINVAL) }
        if mode == .passThrough, let inner {
            let moved = avio_seek(inner, target, sourceSeekSet)
            if moved >= 0 { position = target }
            return moved
        }
        position = target
        return target
    }

    // MARK: Network

    private func positionInner(at target: Int64) -> Int32 {
        if inner != nil, innerPosition == target { return 0 }
        if inner != nil, target > innerPosition, target - innerPosition <= Self.forwardReadThroughBytes {
            let skipped = readThroughInner(to: target)
            if skipped >= 0 { return 0 }
            if skipped == sourceErrorExit { return skipped }
        }
        closeInner()
        return openInner(at: target)
    }

    private func readThroughInner(to target: Int64) -> Int32 {
        guard let inner else { return sourceErrorEOF }
        if scratch == nil { scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: Self.scratchBytes) }
        guard let scratch else { return sourceErrorEOF }
        while innerPosition < target {
            let chunk = Int32(min(Int64(Self.scratchBytes), target - innerPosition))
            let count = avio_read_partial(inner, scratch, chunk)
            if count <= 0 { return count == 0 ? sourceErrorEOF : count }
            record(UnsafeRawBufferPointer(start: scratch, count: Int(count)), at: innerPosition)
            innerPosition += Int64(count)
            networkBytes += Int64(count)
        }
        return 0
    }

    private func openInner(at offset: Int64) -> Int32 {
        var context: UnsafeMutablePointer<AVIOContext>?
        var dictionary = Self.makeDictionary(options, offset: offset)
        let opened = withUnsafePointer(to: interrupt) { callback in
            avio_open2(&context, url, sourceAVIOFlagRead, callback, &dictionary)
        }
        av_dict_free(&dictionary)
        guard opened >= 0, let context else { return opened < 0 ? opened : sourceErrorInvalidData }
        networkOpens += 1
        inner = context
        innerPosition = offset
        let reportedSize = avio_size(context)
        switch mode {
        case .undetermined:
            let seekable = (context.pointee.seekable & sourceSeekableNormal) != 0
            if seekable, reportedSize > 0, entry.adopt(size: reportedSize) {
                mode = .indexed
                size = reportedSize
            } else {
                mode = .passThrough
                avio?.pointee.seekable = context.pointee.seekable
            }
        case .indexed:
            if reportedSize > 0, reportedSize != size {
                // The URL now serves a different file. Never mix its bytes with the cached ones.
                VortXRemuxSourceIndexCache.shared.discard(entry)
                closeInner()
                return sourceErrorInvalidData
            }
        case .passThrough:
            break
        }
        return 0
    }

    private func closeInner() {
        guard inner != nil else { return }
        avio_closep(&inner)
        inner = nil
    }

    /// One ranged request for the whole tail window, on its own connection so the main connection keeps its
    /// sequential position for the demuxer's return to the clusters.
    private func fetchTail() -> Int32 {
        tailFetchAttempted = true
        let tailStart = VortXRemuxSourceIndexCache.tailStart(size: size)
        let fetched = VortXRemuxTailWarm.fetch(
            url: url, options: options, start: tailStart, length: size - tailStart, interrupt: interrupt)
        if fetched.opened { networkOpens += 1 }
        tailFetches += 1
        if fetched.reportedSize > 0, fetched.reportedSize != size {
            VortXRemuxSourceIndexCache.shared.discard(entry)
            return sourceErrorInvalidData
        }
        networkBytes += Int64(fetched.bytes.count)
        fetched.bytes.withUnsafeBytes { bytes in
            _ = entry.store(bytes, at: tailStart, countsAgainstIndexBudget: false)
        }
        // A failed or partial fetch falls back to the ordinary read path; only cancellation stops here.
        return fetched.result == sourceErrorExit ? sourceErrorExit : 0
    }

    private func record(_ bytes: UnsafeRawBufferPointer, at offset: Int64) {
        guard recording, mode == .indexed else { return }
        let inTail = offset >= VortXRemuxSourceIndexCache.tailStart(size: size)
        if !entry.store(bytes, at: offset, countsAgainstIndexBudget: !inTail) {
            recording = false
        }
    }

    static func makeDictionary(_ options: [ProtocolOption], offset: Int64) -> OpaquePointer? {
        var dictionary: OpaquePointer?
        for option in options {
            av_dict_set(&dictionary, option.key, option.value, 0)
        }
        if offset > 0 {
            av_dict_set(&dictionary, "offset", String(offset), 0)
        }
        return dictionary
    }
}

// MARK: - Tail window fetch

/// Fetches the tail window of a source on a background thread after a mount's index phase, so the next far
/// seek parses its Cues from memory. Bounded by `deadlineSeconds` through its own interrupt callback: it
/// deliberately outlives the mount that started it (the scrub that tears that mount down is exactly when the
/// cached Cues are needed), but never a dead link.
struct VortXRemuxTailWarm: Sendable {
    static let deadlineSeconds: UInt64 = 20

    let url: String
    let options: [VortXRemuxSourceInput.ProtocolOption]
    let start: Int64
    let size: Int64
    let entry: VortXRemuxSourceIndexCache.Entry

    func run() {
        defer { entry.endTailWarm() }
        let deadline = UnsafeMutablePointer<UInt64>.allocate(capacity: 1)
        defer { deadline.deallocate() }
        deadline.pointee = DispatchTime.now().uptimeNanoseconds + Self.deadlineSeconds * 1_000_000_000
        let callback = AVIOInterruptCB(
            callback: vortxRemuxTailWarmInterrupt, opaque: UnsafeMutableRawPointer(deadline))
        let fetched = Self.fetch(url: url, options: options, start: start, length: size - start, interrupt: callback)
        if fetched.reportedSize > 0, fetched.reportedSize != size {
            VortXRemuxSourceIndexCache.shared.discard(entry)
            return
        }
        // Only a complete window is useful: a partial one would still send the Cues read to the network.
        guard fetched.bytes.count == Int(size - start) else { return }
        fetched.bytes.withUnsafeBytes { bytes in
            _ = entry.store(bytes, at: start, countsAgainstIndexBudget: false)
        }
    }

    static func fetch(
        url: String,
        options: [VortXRemuxSourceInput.ProtocolOption],
        start: Int64,
        length: Int64,
        interrupt: AVIOInterruptCB
    ) -> (bytes: Data, result: Int32, reportedSize: Int64, opened: Bool) {
        guard length > 0 else { return (Data(), 0, -1, false) }
        var context: UnsafeMutablePointer<AVIOContext>?
        var dictionary = VortXRemuxSourceInput.makeDictionary(options, offset: start)
        let opened = withUnsafePointer(to: interrupt) { callback in
            avio_open2(&context, url, sourceAVIOFlagRead, callback, &dictionary)
        }
        av_dict_free(&dictionary)
        guard opened >= 0, context != nil else { return (Data(), opened, -1, false) }
        defer { avio_closep(&context) }
        guard let input = context else { return (Data(), sourceErrorEOF, -1, true) }
        let reportedSize = avio_size(input)
        var bytes = Data(count: Int(length))
        var filled = 0
        var result: Int32 = 0
        bytes.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            while filled < Int(length) {
                let chunk = Int32(min(Int(length) - filled, 64 * 1_024))
                let count = avio_read_partial(input, base.advanced(by: filled), chunk)
                if count <= 0 {
                    if count < 0, count != sourceErrorEOF { result = count }
                    break
                }
                filled += Int(count)
            }
        }
        bytes.count = filled
        return (bytes, result, reportedSize, true)
    }
}

// MARK: - C callbacks and constants

private func vortxRemuxSourceInputRead(
    _ opaque: UnsafeMutableRawPointer?, _ buffer: UnsafeMutablePointer<UInt8>?, _ size: Int32
) -> Int32 {
    guard let opaque, let buffer else { return sourceErrorEOF }
    let input = Unmanaged<VortXRemuxSourceInput>.fromOpaque(opaque).takeUnretainedValue()
    return input.read(into: buffer, capacity: size)
}

private func vortxRemuxSourceInputSeek(_ opaque: UnsafeMutableRawPointer?, _ offset: Int64, _ whence: Int32) -> Int64 {
    guard let opaque else { return Int64(sourceErrorEINVAL) }
    let input = Unmanaged<VortXRemuxSourceInput>.fromOpaque(opaque).takeUnretainedValue()
    return input.seek(offset: offset, whence: whence)
}

/// Interrupt callback of the background tail warm: aborts once its deadline (uptime nanoseconds) passes.
private func vortxRemuxTailWarmInterrupt(_ opaque: UnsafeMutableRawPointer?) -> Int32 {
    guard let opaque else { return 0 }
    let deadline = opaque.assumingMemoryBound(to: UInt64.self).pointee
    return DispatchTime.now().uptimeNanoseconds >= deadline ? 1 : 0
}

// libav #defines and AVERROR values the Swift importer does not surface.
private let sourceErrorEOF: Int32 = -541478725          // AVERROR_EOF
private let sourceErrorExit: Int32 = -1414092869        // AVERROR_EXIT
private let sourceErrorInvalidData: Int32 = -1094995529 // AVERROR_INVALIDDATA
private let sourceErrorEINVAL: Int32 = -22              // AVERROR(EINVAL)
private let sourceErrorENOSYS: Int32 = -78              // AVERROR(ENOSYS) on Darwin
private let sourceAVIOFlagRead: Int32 = 1               // AVIO_FLAG_READ
private let sourceSeekableNormal: Int32 = 1             // AVIO_SEEKABLE_NORMAL
private let sourceSeekSet: Int32 = 0
private let sourceSeekCur: Int32 = 1
private let sourceSeekEnd: Int32 = 2
private let sourceSeekSize: Int32 = 0x10000             // AVSEEK_SIZE
private let sourceSeekForce: Int32 = 0x20000            // AVSEEK_FORCE
