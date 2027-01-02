import Foundation
import Libavformat
import Libavcodec
import Libavutil
// Libdovi (libdovi's C API, vendored inside MPVKit-GPL alongside FFmpeg) is used to convert a Dolby Vision
// Profile 7 RPU to Profile 8.1 in-flight so AVPlayer/VideoToolbox can decode it as TRUE DV. It is linked into
// every native Apple target (and the legacy web-host target) transitively via MPVKit-GPL, the same package that
// provides Libavcodec/format/util above, so the import resolves wherever this file compiles.
import Libdovi

/// DV-for-MKV STREAMING remux (Phase 1). Opens an MKV from a debrid HTTP(S) URL and stream-copies it into a
/// fragmented MP4, writing the muxed bytes to an in-memory `VortXRemuxBuffer` via a CUSTOM AVIO write callback
/// (no file, no disk). `VortXRemuxHLSServer` serves that buffer to AVPlayer as local HLS (the b166 default
/// delivery; the legacy `VortXRemuxResourceLoader` progressive path stays compiled for rollback), so AVPlayer
/// plays TRUE Dolby Vision (Profile 5 / 8.1 / 8.4) out of an MKV that AVFoundation cannot demux directly.
/// Stream-copy re-wraps the exact HEVC access units, so the DV RPU (SEI NALs) + the DOVI config box survive;
/// only the container changes.
///
/// What the output CARRIES is constrained by what AVPlayer can actually play:
///   - Video: single-layer DV Profile 5 / 8.x plays as a pure stream-copy. Dual-layer Profile 7 (BL+EL, i.e.
///     ~every UHD-BluRay DV rip) is CONVERTED on the fly to Profile 8.1: AVPlayer/VideoToolbox cannot decode
///     Profile 7's enhancement layer, but it CAN decode the Profile 8.1 base layer as true DV. We drop the EL
///     (whether a separate MKV track or an in-band UNSPEC63 sublayer NAL) and convert the DV RPU NAL to
///     Profile 8.1 via libdovi, then advertise dv_profile=8 / bl_compat=1 on the output so the mov muxer emits
///     a Profile-8 `dvvC` box and AVPlayer engages true DV. A stream whose DV label lied (no DOVI config) still
///     FAILS FAST (before any video mounts) so the chrome demotes to libmpv's HDR10 tone-map; a Profile-7
///     conversion that errors at runtime also fails soft to that same demotion, never a crash or a hang.
///   - Audio: AVPlayer-decodable codecs (AAC/AC3/EAC3/ALAC/MP3/FLAC) stream-copy through, always preferred.
///     When a source's ONLY audio is a codec AVPlayer cannot decode (TrueHD, DTS/DTS-HD MA, MLP, Opus,
///     Vorbis, PCM variants), that ONE track is TRANSCODED in-flight by `VortXAudioTranscoder` (EAC3-first,
///     else AAC with today's bundled FFmpeg) so the DV lane no longer bails to libmpv's HDR10 tone-map over
///     audio alone. A source with no decodable AND no transcodable audio still fails fast to libmpv.
///     Initial HLS publishes only the selected in-band primary. The complete source inventory stays available
///     to the picker, whose source choices remount that track as the next in-band primary.
///   - Subtitles: never mapped. Behind a default-on rollback flag, bounded text tracks become separate WebVTT HLS
///     renditions. Bitmap subtitle codecs remain out of scope.
///
/// This mirrors `MKVRemuxSession`'s proven file-based remux (open input, map video/audio/subtitle streams,
/// `avcodec_parameters_copy`, fragmented-mp4 movflags, `av_read_frame` -> `av_interleaved_write_frame`) but
/// swaps the file sink for `avio_alloc_context` with a write callback appending to the buffer.
///
/// FORWARD-ONLY DELIVERY FROM A CHOSEN ORIGIN. `startAtSeconds` may seek the input exactly once, before any
/// byte is muxed, to the keyframe at or before a stored resume position. Every packet is rebased by the first
/// mapped base-video timestamp so the produced HLS still begins at player clock zero; that timestamp is exposed
/// as `timelineOriginSeconds`. Production then remains forward-only, and later seeks are bounded to produced
/// content. The custom AVIO IS seekable on the WRITE side, but ONLY so the muxer can backpatch box-size placeholders once a box length is known (see
/// `avioSeek` / `avioWrite`); it never re-reads and never repositions the source. The remux loop runs on one
/// dedicated background thread; `cancel()` requests a clean stop and the loop tears down in the correct
/// AVIO/AVFormatContext free order.
final class VortXMKVRemuxStream: @unchecked Sendable {

    /// What this remux session is FOR (#147). `.dolbyVision` is the original lane: classify REQUIRES an
    /// AVPlayer-decodable DV profile (5/8, or 7 converted to 8.1), forces the dvh1/hvc1 sample entry,
    /// sanitizes/synthesizes the DOVI config box, and signals DV in the HLS master (SUPPLEMENTAL-CODECS +
    /// VIDEO-RANGE + the tvOS panel switch). `.plain` is the non-DV lane: a STRAIGHT container re-wrap
    /// (MKV -> fMP4/HLS) so AVPlayer can demux a non-DV MKV and keep Picture in Picture - no DV requirement
    /// (classify instead requires an AVPlayer stream-copyable VIDEO codec: H.264 or HEVC), no DOVI handling,
    /// no panel switch, and honest range-unlabeled single-variant signaling. Everything else (audio pick +
    /// transcode, hvc1 extradata repair for HEVC, segmenting, buffer, fail-soft demotes) is shared unchanged.
    enum Mode { case dolbyVision, plain }

    let buffer: VortXRemuxBuffer

    private let input: String
    private let headers: [String: String]?
    private let mode: Mode
    /// Optional immutable source-container audio identity requested for this mount. Validation happens after
    /// libav has enumerated the source; an absent or incompatible index falls back to the existing ranking.
    private let requestedAudioStreamIndex: Int?
    /// Optional means the caller predates initial preference forwarding. A present empty chain explicitly
    /// requests English fallback; a present nonempty chain preserves its tier order.
    private let preferredAudioLanguages: [String]?
    /// Source-title terms excluded only from automatic selection. An explicit source identity still wins.
    private let audioRejectTerms: [String]?
    /// Frozen once during construction. Current production deliberately has no validated complete index, so
    /// every mount uses the conservative 12-second authority for its whole lifetime.
    private let hlsTarget: VortXHLSFrozenTarget
    /// One cross-rendition disk coordinator for every closed video, alternate-audio and rendered subtitle
    /// resource in this playback. nil only on the legacy non-HLS delivery or an initialization failure.
    private let hlsSpool: VortXHLSSessionSpool?
    /// Session-owned mutable backing attached only to the primary HLS buffer. nil on the progressive rollback
    /// path. Parser claims from this exact object cross the proof -> publication callback synchronously.
    private let hlsOpenStage: VortXHLSSessionSpool.OpenStage?
    /// Versioned owner of primary-init, alternate-init and subtitle resident charges. It publishes the local
    /// component tuple with the coordinator generation before open-stage filesystem activation can begin.
    private let hlsAuxiliaryAccounting: VortXHLSAuxiliaryAccounting?
    private var thread: Thread?
    private let cancelledFlag = ManagedAtomicFlag()
    private let producerTerminalLock = NSLock()
    private var producerTerminalState = VortXRemuxProducerTerminalState()
    private let onProducerTerminal: @Sendable () -> Void
    private let preparationGate = VortXRemuxPreparationGate()
    /// Producer-lead backpressure (root-cause report section 6). Internal, not private: `VortXRemuxHLSServer`
    /// is the one object with a live playhead, so it drives `setPaused` directly from its publication cycle;
    /// this stream only checks it at closed-segment boundaries. See `VortXRemuxProducerLeadPolicy` for why this
    /// is a SEPARATE gate from `preparationGate` rather than a reuse of it.
    let producerLeadGate = VortXRemuxProducerLeadGate()
    /// A closed-segment receipt is the only safe point to re-evaluate the local consumer's producer lead.
    /// The server installs this before `start()`, and the closure never receives an open or unproven fragment.
    var onHLSSegmentPublished: (@Sendable (VortXHLSSegment) -> Void)?

    /// F1: stable C11-atomic probe the INPUT context's `interrupt_callback` polls to abort a blocking network
    /// open/read/reconnect-sleep the instant cancel() fires. Without it a demote on a STALLED CDN leaves the
    /// remux thread (and its up-to-128 MiB buffer) parked in avformat_open_input / av_read_frame for the full
    /// rw_timeout (10s) x the reconnect retries, 10-20s AFTER demoteAVPlayerToMPV, exactly while mpv re-opens
    /// the same 4K stream and both lanes stack into the one Apple TV jetsam budget. Plain trivial memory (not
    /// the ManagedAtomicFlag) because the `@convention(c)` callback captures nothing and must read it through
    /// the opaque pointer without a Swift lock or actor hop. It MUST outlive the C callback: allocated here, set by
    /// cancel(), freed ONLY in deinit, which cannot run until the last reference drops and the remux thread
    /// (which strong-captures self for run()'s lifetime) has exited. C11 atomics are lock-free on supported
    /// Apple 64-bit targets and provide acquire/release visibility across cancellation and watchdog polling.
    ///
    /// W2-A: the same probe now also carries the INPUT-SIDE startup receipts (see `VortXRemuxInputProbe`).
    /// The interrupt callback is the only place that can observe the input while `avformat_open_input` is still
    /// blocked inside it, and it runs ON the producer thread, so sampling the AVFormatContext from there keeps
    /// every C-struct access single-threaded; the chrome only ever reads the resulting scalars.
    private let interruptProbe: OpaquePointer = {
        guard let probe = VortXRemuxInputProbeCreate() else {
            fatalError("VortX remux input probe allocation failed")
        }
        return probe
    }()

    /// AVIO write scratch: libav wants an aligned malloc'd buffer it owns for the AVIO context. The callback's
    /// opaque is an UNRETAINED pointer to `self`, kept alive for the whole session by the remux thread's strong
    /// capture (see `start()`), so the C callback never touches a freed object.
    /// This size NO LONGER bounds correctness. movenc writes every box as a 32-bit size PLACEHOLDER + fourcc and
    /// backpatches it via update_size() -> avio_seek() once the length is known. The AVIO is now WRITE-SEEKABLE
    /// (a real `avioSeek`/`avioWrite` pair), so a backpatch that lands OUTSIDE this buffer rewrites the already-
    /// produced bytes in place (VortXRemuxBuffer.overwrite) instead of failing EPIPE and leaving a size-0 moov.
    /// The old requirement "the whole moov must fit this buffer or its size field ships unpatched" is gone: the
    /// moov (and its children) backpatch correctly at ANY size, and the init segment is read back from the
    /// produced bytes, not from this scratch, so it is deliberately DECOUPLED from hlsHeadCap now. The size is
    /// therefore just the write-flush granularity (bigger = fewer, larger appends). Kept at 4 MiB so every file
    /// whose moov already fit produces bit-identical bytes: those seeks stay in-buffer and never reach avioSeek.
    private static let avioBufferSize = 4 << 20   // 4 MiB; write-flush batch granularity only (not a moov ceiling)

    /// HLS delivery mode (b166). AVFoundation does NOT support a plain progressive fragmented MP4: it treats
    /// the vortxremux:// asset as a regular file, cannot index an open-ended fMP4, and either fails the item
    /// "Cannot Open" or scans forever without producing a frame (the ozdek b165 log: ~0% first-frame rate on
    /// this lane). The one supported way to feed AVPlayer a GROWING fMP4 stream, and the one Apple documents
    /// for Dolby Vision 8.1, is HLS. When this flag is set the stream additionally indexes its own muxed
    /// output into an init segment (ftyp+moov) plus closed media segments (byte ranges + exact durations,
    /// cut by this class at keyframe boundaries), which `VortXRemuxHLSServer` serves to AVPlayer as local
    /// HLS from 127.0.0.1. When false (the legacy vortxremux:// loader path, kept for rollback) none of the
    /// indexing runs and the produced byte stream is byte-identical to before.
    private let hlsIndexingEnabled: Bool

    /// The muxer's logical write position (absolute output offset of the next byte the AVIO layer will hand us).
    /// Mirrors the AVIO context's own `pos`: `avioWrite` advances it by each write, `avioSeek` sets it. When it
    /// is behind the produced high-water mark a write is a box-size BACKPATCH (overwrite already-stored bytes);
    /// at the mark it is a normal forward append. Touched ONLY from the remux thread (movenc calls the AVIO
    /// write/seek callbacks synchronously on it), so it needs no lock.
    private var avioWriteCursor: Int = 0

    /// True when this session's spool retains its ENTIRE produced timeline instead of sliding a window, which is
    /// what lets a client seek backwards anywhere into what has been produced. Only ever requested by an engine
    /// host, and only granted when the machine actually has the disk, so a caller must READ this rather than
    /// assume its request was honoured.
    private let hlsRetainsFullTimeline: Bool
    var retainsFullTimeline: Bool { hlsRetainsFullTimeline }

    /// `retainFullTimeline` is requested only by a host serving another device. It is silently downgraded to
    /// the ordinary sliding spool when the machine cannot support it, because a host short of disk should still
    /// serve, just without seek-anywhere.
    init(input: String, headers: [String: String]?, indexForHLS: Bool = false,
         mode: Mode = .dolbyVision, startAtSeconds: Double = 0,
         retainFullTimeline: Bool = false, selectedAudioStreamIndex: Int? = nil,
         preferredAudioLanguages: [String]? = nil, audioRejectTerms: [String]? = nil,
         onProducerTerminal: @escaping @Sendable () -> Void = {}) {
        let primaryBuffer = VortXRemuxBuffer()
        let retaining = (indexForHLS && retainFullTimeline)
            ? VortXHLSSessionSpool.makeRetaining() : nil
        let spool = retaining ?? (indexForHLS ? VortXHLSSessionSpool.makeDefault() : nil)
        self.hlsRetainsFullTimeline = retaining != nil
        self.buffer = primaryBuffer
        self.input = input
        self.headers = headers
        self.hlsIndexingEnabled = indexForHLS
        self.mode = mode
        self.requestedAudioStreamIndex = selectedAudioStreamIndex
        self.preferredAudioLanguages = preferredAudioLanguages
        self.audioRejectTerms = audioRejectTerms
        self.onProducerTerminal = onProducerTerminal
        self.hlsTarget = VortXHLSTargetPolicy.conservativeTarget
        self.requestedOriginSeconds = RemuxResumePolicy.isEnabledByDefault
            ? RemuxResumePolicy.originRequest(resumeSeconds: startAtSeconds)
            : 0
        self.hlsSpool = spool
        self.hlsOpenStage = spool?.attachOpenStage(to: primaryBuffer)
        self.hlsAuxiliaryAccounting = spool.map(VortXHLSAuxiliaryAccounting.init)
        if indexForHLS, hlsOpenStage == nil {
            buffer.fail("HLS backing spool could not be created")
        }
    }

    // MARK: - HLS output index (b166; populated only when `hlsIndexingEnabled`)

    typealias HLSSegment = VortXHLSSegment

    var hlsTargetDuration: Int { hlsTarget.seconds }
    var frozenHLSTarget: VortXHLSFrozenTarget { hlsTarget }

    /// What the master playlist needs to advertise so tvOS engages TRUE Dolby Vision: the RFC-6381 codec
    /// strings, the DV SUPPLEMENTAL-CODECS compatibility brand, and VIDEO-RANGE. Apple's HLS authoring spec
    /// calls the brand + VIDEO-RANGE mandatory cross-checks for DV 8.1.
    struct HLSSignaling {
        let videoCodec: String         // "hvc1.2.4.L153.B0" (P8) or "dvh1.05.06" (P5) or "avc1.640028" (plain H.264)
        let supplementalCodec: String? // "dvh1.08.06/db1p" for P8.1; nil when not applicable
        let videoRange: String?        // "PQ" / "HLG"; nil on the plain lane (range-unlabeled, the b170 survivor shape)
        let audioCodec: String?        // "ec-3" / "ac-3" / "mp4a.40.2" / ...
        let width: Int
        let height: Int
        let bandwidth: Int
        let fps: Double                // base video frame rate; 0 when unknown (FRAME-RATE then omitted)
        /// #147: whether this is a Dolby Vision session (`Mode.dolbyVision`). The HLS server keys the tvOS DV
        /// panel switch AND the two-variant (DV + lifeboat) master rendering on THIS, so a plain-mode mount
        /// can never switch the panel or declare DV. Mode-derived, not profile-derived, so DV-mode behavior is
        /// bit-identical (a P8 with an unknown compat id still counts as DV, exactly as before).
        let dolbyVision: Bool

        // File facts stay separate from the converted output and the playlist attributes.
        let sourceContainer: String?
        let sourceDolbyVisionProfile: Int?
        let sourceTransfer: String?
        var displayVideoRange: String? { dolbyVision ? videoRange : sourceTransfer }
    }

    /// Verified source-level facts that let tvOS begin preparing its Dolby Vision output while the remux thread
    /// performs a resume seek and constructs the final mux. This is not master-playlist signaling: the server
    /// still waits for `HLSSignaling`, the output header, init bytes and startup media before publishing anything.
    struct HLSDisplayIntent: Equatable, Sendable {
        let fps: Double
        let width: Int
        let height: Int
    }

    /// Guards the four published index fields below (written on the remux thread, read from the HLS server's
    /// serve queue). The head-scan / cut state further down is remux-thread-only and needs no lock.
    private let hlsLock = NSLock()
    /// Sanitized source second production was asked to begin at. Zero means the ordinary beginning-of-title
    /// path and disables every seek/rebase branch, preserving its byte shape.
    private let requestedOriginSeconds: Double
    /// `AVSEEK_FLAG_BACKWARD` and AV_TIME_BASE declarations are macros in libav headers and do not reliably
    /// import into Swift, so keep their exact values local to the single pre-mux seek.
    private static let avseekFlagBackward: Int32 = 1
    private static let avTimeBase: Int64 = 1_000_000
    /// FFmpeg returns this from any blocking call aborted by the interrupt callback we install in
    /// `makeInterruptibleInputContext`. It means WE cancelled, not that the source failed. Field
    /// diagnostic 2026-07-27 logged it twice as "refusing zero restart", which reads as an unseekable
    /// source and sent a whole investigation down the wrong path; the Unload had in fact been dispatched
    /// 23ms earlier. FFERRTAG('E','X','I','T').
    static let avErrorExit: Int32 = -1414092869

    private static let avTimeBaseQ = AVRational(num: 1, den: 1_000_000)
    /// Value-only copy of one already-loaded libavformat index entry. The C pointer returned by
    /// avformat_index_get_entry* is invalidated by later calls on the stream/context, so telemetry must copy
    /// the safe scalar facts immediately and never retain that pointer across either input seek.
    private struct ResumeIndexEntrySnapshot: Equatable {
        let timestamp: Int64
        let position: Int64
        let flags: Int32

        var logField: String {
            "ts=\(timestamp),pos=\(position),key=\((flags & 0x0001) != 0 ? 1 : 0)"
        }
    }

    /// Read-only snapshot of the input and base-video cue/index state surrounding the two existing resume
    /// attempts. Every field comes from metadata already resident in AVFormatContext/AVIOContext/AVStream.
    /// In particular this performs no reads, no size query and no seek of its own.
    private struct ResumeSeekSnapshot {
        let formatName: String
        let formatFlags: Int32
        let formatContextFlags: Int32
        let formatContextStateFlags: Int32
        let pbSeekable: Int32?
        let pbPosition: Int64?
        let timeBase: AVRational?
        let targetTicks: Int64?
        let indexCount: Int32
        let first: ResumeIndexEntrySnapshot?
        let last: ResumeIndexEntrySnapshot?
        let backwardKeyframe: ResumeIndexEntrySnapshot?
        let forwardKeyframe: ResumeIndexEntrySnapshot?

        private var coverage: [ResumeIndexEntrySnapshot?] {
            [first, last, backwardKeyframe, forwardKeyframe]
        }

        func coverageChanged(from prior: ResumeSeekSnapshot) -> Bool {
            indexCount != prior.indexCount || coverage != prior.coverage
        }

        var logFields: String {
            let tb = timeBase.map { "\($0.num)/\($0.den)" } ?? "none"
            let target = targetTicks.map(String.init) ?? "none"
            let seekable = pbSeekable.map(String.init) ?? "none"
            let position = pbPosition.map(String.init) ?? "none"
            let firstField = first?.logField ?? "none"
            let lastField = last?.logField ?? "none"
            let backwardField = backwardKeyframe?.logField ?? "none"
            let forwardField = forwardKeyframe?.logField ?? "none"
            return "format=\(formatName) formatFlags=\(formatFlags) "
                + "formatContextFlags=\(formatContextFlags) ctxFlags=\(formatContextStateFlags) "
                + "pbSeekable=\(seekable) pbPos=\(position) videoTB=\(tb) targetTicks=\(target) "
                + "indexCount=\(indexCount) first={\(firstField)} last={\(lastField)} "
                + "backwardKey={\(backwardField)} forwardKey={\(forwardField)}"
        }
    }

    private static func resumeIndexEntry(
        _ entry: UnsafePointer<AVIndexEntry>?
    ) -> ResumeIndexEntrySnapshot? {
        guard let entry else { return nil }
        let value = entry.pointee
        return ResumeIndexEntrySnapshot(
            timestamp: value.timestamp,
            position: value.pos,
            flags: value.flags)
    }

    /// Query only libavformat's currently loaded index. avformat_index_get_entry* searches AVStream state and
    /// does not touch the underlying protocol, unlike avio_size/avio_seek/read calls which are intentionally
    /// forbidden here because diagnostics must not alter resume timing or transport behavior.
    private static func resumeSeekSnapshot(
        context: UnsafeMutablePointer<AVFormatContext>,
        baseVideoStreamIndex: Int,
        targetUsec: Int64
    ) -> ResumeSeekSnapshot {
        let formatName: String
        if let format = context.pointee.iformat, let name = format.pointee.name {
            formatName = String(cString: name)
        } else {
            formatName = "unknown"
        }
        let formatFlags = context.pointee.iformat?.pointee.flags ?? 0
        let pbSeekable = context.pointee.pb.map { $0.pointee.seekable }
        let pbPosition = context.pointee.pb.map { $0.pointee.pos }

        guard baseVideoStreamIndex >= 0,
              baseVideoStreamIndex < Int(context.pointee.nb_streams),
              let stream = context.pointee.streams[baseVideoStreamIndex] else {
            return ResumeSeekSnapshot(
                formatName: formatName,
                formatFlags: formatFlags,
                formatContextFlags: context.pointee.flags,
                formatContextStateFlags: context.pointee.ctx_flags,
                pbSeekable: pbSeekable,
                pbPosition: pbPosition,
                timeBase: nil,
                targetTicks: nil,
                indexCount: 0,
                first: nil,
                last: nil,
                backwardKeyframe: nil,
                forwardKeyframe: nil)
        }

        let timeBase = stream.pointee.time_base
        let targetTicks = (timeBase.num > 0 && timeBase.den > 0)
            ? av_rescale_q(targetUsec, avTimeBaseQ, timeBase) : nil
        let count = avformat_index_get_entries_count(stream)
        let first = count > 0
            ? resumeIndexEntry(avformat_index_get_entry(stream, 0)) : nil
        let last = count > 0
            ? resumeIndexEntry(avformat_index_get_entry(stream, count - 1)) : nil
        let backward = targetTicks.flatMap {
            resumeIndexEntry(
                avformat_index_get_entry_from_timestamp(stream, $0, avseekFlagBackward))
        }
        let forward = targetTicks.flatMap {
            resumeIndexEntry(
                avformat_index_get_entry_from_timestamp(stream, $0, 0))
        }
        return ResumeSeekSnapshot(
            formatName: formatName,
            formatFlags: formatFlags,
            formatContextFlags: context.pointee.flags,
            formatContextStateFlags: context.pointee.ctx_flags,
            pbSeekable: pbSeekable,
            pbPosition: pbPosition,
            timeBase: timeBase,
            targetTicks: targetTicks,
            indexCount: count,
            first: first,
            last: last,
            backwardKeyframe: backward,
            forwardKeyframe: forward)
    }

    /// Remux-thread-only resume state. This block also holds the separate fresh-HLS packet shift. A successful
    /// input seek and a fresh HLS mount both establish one shift from a mapped base-video packet before any
    /// buffered packet is processed, so early audio/subtitle arrivals cannot choose their own clocks. Fresh
    /// mounts keep the published source origin at zero.
    private var originSeekApplied = false
    private var freshTimelineRebaseActive = false
    private var freshPrimaryAudioStartLogged = false
    private var originShiftUsec: Int64 = 0
    private var originShiftLatched = false
    /// Source second represented by produced player clock zero. Written once on the remux thread and read by
    /// AVPlayer through the same lock as the rest of the published session metadata.
    private var _timelineOriginSeconds: Double = 0
    var timelineOriginSeconds: Double {
        hlsLock.lock(); defer { hlsLock.unlock() }
        return _timelineOriginSeconds
    }
    private var _hlsInitData: Data?
    /// The recovery variant's init segment: the same ftyp+moov with every dvcC/dvvC declaration and the dby1
    /// compatibility brand surgically removed. nil means there is no proven HDR recovery asset and must never
    /// be replaced with `_hlsInitData`, because those primary bytes still declare Dolby Vision.
    private var _hlsInitDataHDR: Data?
    /// Distinguishes "surgery has not run yet" from "surgery ran and failed". The HLS route waits for this edge
    /// before returning either the recovery master or a definitive 404.
    private var _hlsInitHDRRecoverySettled = false
    private var _hlsSegments: [HLSSegment] = []
    private var _hlsEnded = false
    private var _hlsSignaling: HLSSignaling?
    private var _hlsDisplayIntent: HLSDisplayIntent?
    private var _primaryDec3Observation: MultiAudioPolicy.Dec3Observation?
    /// Every source audio track the remux can deliver, plus the one actually mapped into the primary output.
    /// Source indices are stable across remounts and are the picker IDs. Stream-copy and decode-only rows are
    /// both present; delivery metadata tells the UI which path the selected remount will take.
    private var _sourceAudioTracks: [VortXEngineProtocol.AudioTrack] = []
    private var _selectedSourceAudioIndex: Int?
    /// Stable source indices whose demuxed E-AC3 parameters carried FFmpeg profile 30. This source witness is
    /// retained until the selected output init arrives, where it is joined with route and `dec3` witnesses.
    private var _sourceProfile30AudioIndices: Set<Int> = []
    private var _sourceSubtitleTracks: [VortXEngineProtocol.SubtitleTrack] = []

    var sourceAudioTracks: [VortXEngineProtocol.AudioTrack] {
        hlsLock.lock(); defer { hlsLock.unlock() }
        return _sourceAudioTracks
    }

    var selectedSourceAudioIndex: Int? {
        hlsLock.lock(); defer { hlsLock.unlock() }
        return _selectedSourceAudioIndex
    }

    var sourceSubtitleTracks: [VortXEngineProtocol.SubtitleTrack] {
        hlsLock.lock(); defer { hlsLock.unlock() }
        return _sourceSubtitleTracks
    }

    /// Publish output truth only for the source row that became the produced in-band primary. Inventory rows
    /// retain their source codec and channel count; the optional output fields record the codecpar after copy
    /// or transcoder setup.
    private func publishSelectedAudioOutputCodec(
        sourceIndex: Int,
        outputCodecID: AVCodecID,
        outputChannels: Int
    ) {
        hlsLock.lock(); defer { hlsLock.unlock() }
        guard sourceIndex == _selectedSourceAudioIndex,
              let selected = _sourceAudioTracks.firstIndex(where: {
                  $0.sourceIndex == sourceIndex
              }) else { return }
        let track = _sourceAudioTracks[selected]
        _sourceAudioTracks[selected] = VortXEngineProtocol.AudioTrack(
            sourceIndex: track.sourceIndex,
            codec: track.codec,
            channels: track.channels,
            language: track.language,
            title: track.title,
            isAtmosJOC: track.isAtmosJOC,
            delivery: track.delivery,
            outputCodec: Self.codecName(outputCodecID),
            outputChannels: outputChannels > 0 ? outputChannels : nil)
    }

    // Optional rendition state. Every field is published under hlsLock, and every feature starts empty so the
    // flag-off master/media bytes follow the exact pre-feature rendering path.
    private var _alternateAudioPlan: MultiAudioPolicy.RenditionPlan?
    private var _alternateAudioCandidatePlan: MultiAudioPolicy.RenditionPlan?
    private var _alternateAudioState: MultiAudioPolicy.StartupState = .failed
    /// Metadata of the ONE in-band audio track, published after its output codec is known so the master can
    /// label the muxed primary with a URI-less EXT-X-MEDIA row when no separately-muxed alternate qualifies.
    private var _primaryAudioLabel: (languageRaw: String, title: String,
                                     channels: Int, usesDec3: Bool,
                                     sourceProfile30: Bool, isStreamCopy: Bool)?
    private var _alternateAudioResources: [MultiAudioPolicy.AudioResource] = []
    private var _alternateAudioMuxer: VortXAlternateAudioMuxer?
    private var _subtitleRenditions: [SubtitleRenditionPolicy.Rendition] = []
    private var _subtitleCues: [[SubtitleRenditionPolicy.Cue]] = []
    private var _subtitleSettlement = SubtitleRenditionPolicy.SettlementState()

    /// Input stream index -> rendition decoding policy. Remux-thread only and empty with the flag off.
    private var subtitleCollectors: [Int: (renditionID: Int, format: SubtitleRenditionPolicy.TextFormat)] = [:]
    /// Per-source-stream count of subtitle packets the parser or bitmap recognizer rejected. Diagnostic only.
    private var subtitleRejectedPackets: [Int: Int] = [:]
    /// Per-source-stream count of BENIGN PGS non-cues: HDMV clear-screen/erase compositions (num_rects==0),
    /// Vision empty-OCR outcomes (bitmap fine, no text), and worker-backpressure drops. About half of PGS
    /// packets are these; they are normal traffic, NOT failures, so they are tallied here instead of on the
    /// reject counter (which they used to inflate to 50-64%). Remux-thread only. Diagnostic only.
    private var subtitleEmptyPackets: [Int: Int] = [:]
    /// Per-source-stream count of subtitle packets that REACHED the collector. Paired with the
    /// rejection count this separates "the demuxer delivered nothing" from "the parser refused
    /// everything", which static reading cannot distinguish and which decides the whole fix.
    private var subtitleArrivedPackets: [Int: Int] = [:]
    /// Per-source evidence that distinguishes a valid silent interval from a track whose delivered packets
    /// all failed text parsing or bitmap recognition. Initialized by the producer, then guarded by `hlsLock`
    /// because OCR completions arrive from the worker.
    private var subtitleCueTruthBySource: [Int: SubtitleRenditionPolicy.CueTruthState] = [:]
    /// PGS recognition switch. The production default is safe because Vision runs only on one bounded worker,
    /// while an explicit false remains a fleet escape hatch.
    static var pgsRecognitionEnabled: Bool {
        PGSOCRPolicy.isEnabled()
    }
    /// Created only after classification proves at least one admitted PGS rendition.
    private var pgsOCR: VortXPGSSubtitleOCR?
    private let pgsEpoch = UInt64.random(in: UInt64.min...UInt64.max)
    /// Producer admission closes at normal EOF, while the completion generation stays active until every
    /// admitted token resolves or reaches its existing deadline. Cancel and failure retire both immediately.
    private var pgsAcceptingPackets = false
    private var pgsAcceptingCompletions = false
    private var pgsDrainRequestedAtEOF = false
    private var pgsTallyLogged = false
    /// Worker tokens that still hold the subtitle settlement frontier. Guarded by hlsLock.
    private var pgsPendingSources: [UInt64: Int] = [:]
    /// Producer-confined monotonic token allocator. Zero is skipped after integer wrap.
    private var nextPGSToken: UInt64 = 1
    private var pgsCompleted = 0
    private var pgsTimedOut = 0
    private var pgsFailed = 0
    /// Guarded by hlsLock because worker completions and producer text cues both update it.
    private var subtitleBytesStored: [Int: Int] = [:]
    /// Per-rendition memo for the served-document normalization (`ensureSubtitleBacking`). Its own lock, not
    /// `hlsLock`: this is taken around a sort that can run for milliseconds on a 20k-cue title, and hlsLock is
    /// the hot snapshot lock every playlist read contends for. Nothing else takes this lock, so it can never
    /// participate in an ordering cycle with hlsLock or the spool's.
    private var subtitleCueCaches: [Int: SubtitleRenditionPolicy.NormalizedCueCache] = [:]
    private let subtitleCueCacheLock = NSLock()
    /// Non-file resident HLS state participates in the same ordinary admission ceiling as durable media and
    /// outstanding `.part` reservations through `hlsAuxiliaryAccounting`.
    // Known source runtime, read from the demuxer at find_stream_info time. Published under hlsLock (written
    // once on the remux thread, read from the player thread). 0 means "unknown / not yet parsed". The HLS
    // delivery advertises no ENDLIST while producing, so AVPlayerItem.duration stays INDEFINITE mid-play; the
    // engine reads this value to synthesize the real VOD duration for the chrome. See AVPlayerEngine.readyToPlay.
    private var _sourceDurationSeconds: Double = 0

    /// The source MKV runtime in seconds (0 when the demuxer could not report one). Thread-safe.
    var sourceDurationSeconds: Double { hlsLock.lock(); defer { hlsLock.unlock() }; return _sourceDurationSeconds }

    // Source chapter markers (start seconds + title), read once from the libav chapter list at
    // find_stream_info time. Published under hlsLock (written once on the remux thread, read from the player
    // thread), exactly like _sourceDurationSeconds. Empty for a source with no chapters. The forward-only
    // fMP4/HLS delivery carries no chapter metadata of its own, so the engine reads these to give the AVPlayer
    // DV lane the same Chapters panel + scrubber ticks libmpv shows for the same MKV. See AVPlayerEngine.loadChapters.
    private var _chapters: [(start: Double, title: String)] = []

    /// The source MKV chapter markers (start seconds + title, start-sorted; empty when none). Thread-safe.
    var chapters: [(start: Double, title: String)] { hlsLock.lock(); defer { hlsLock.unlock() }; return _chapters }

    /// Consistent snapshot of the published HLS index for the local server. `initDataHDR` is non-nil only when
    /// the DV-config plus dby1 surgery produced a validated recovery init. `hdrRecoveryInitSettled` makes a
    /// failed surgery distinguishable from a still-pending init.
    func hlsSnapshot() -> (
        initData: Data?,
        initDataHDR: Data?,
        hdrRecoveryInitSettled: Bool,
        segments: [HLSSegment],
        ended: Bool,
        signaling: HLSSignaling?,
        displayIntent: HLSDisplayIntent?
    ) {
        hlsLock.lock(); defer { hlsLock.unlock() }
        return (
            _hlsInitData,
            _hlsInitDataHDR,
            _hlsInitHDRRecoverySettled,
            _hlsSegments,
            _hlsEnded,
            _hlsSignaling,
            _hlsDisplayIntent)
    }

    func openHLSResource(_ key: VortXHLSSessionSpool.ResourceKey,
                         now: TimeInterval = ProcessInfo.processInfo.systemUptime)
        -> VortXHLSSessionSpool.ResourceLease? {
        hlsSpool?.openResource(key, now: now)
    }

    func hasHLSResource(_ key: VortXHLSSessionSpool.ResourceKey) -> Bool {
        hlsSpool?.contains(key) == true
    }

    /// The playlist receipt is the publication linearization edge. Every named backing must already be durable;
    /// recording happens before the HTTP body is sent, and only then may expired resources be reclaimed.
    @discardableResult
    func recordHLSPlaylist(_ playlistID: String,
                           resourceKeys: [VortXHLSSessionSpool.ResourceKey],
                           now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard let hlsSpool,
              hlsSpool.recordPlaylistGeneration(
                  playlistID: playlistID, resourceKeys: resourceKeys, now: now) != nil else { return false }
        hlsSpool.collectExpired(now: now)
        return true
    }

    /// Render and durably register every WebVTT URI before a subtitle playlist can advertise it. An empty cue
    /// overlap still produces a legal `WEBVTT` document, so each video segment ID has an atomic subtitle cohort.
    enum SubtitleBackingOutcome: Equatable {
        case ready
        case pendingAdmission
        case fatal(String)
    }

    func ensureSubtitleBacking(renditionID: Int,
                               window: VortXHLSWindow,
                               cues: [SubtitleRenditionPolicy.Cue]) -> SubtitleBackingOutcome {
        ensureSubtitleBackings(window: window, renditions: [(renditionID, cues)])
    }

    /// Atomically materialize one coordinator-selected subtitle publication. A pending spool admission must not
    /// leave the earlier rendition's newly written files unreferenced while a later rendition could not fit: the
    /// caller either receives a complete durable cohort it can record, or no new subtitle backing at all.
    func ensureSubtitleBackings(window: VortXHLSWindow,
                                renditions: [(id: Int, cues: [SubtitleRenditionPolicy.Cue])])
        -> SubtitleBackingOutcome {
        guard let hlsSpool,
              !window.segments.isEmpty,
              !renditions.isEmpty,
              Set(renditions.map(\.id)).count == renditions.count,
              renditions.allSatisfy({ $0.id >= 0 }) else {
            return .fatal("invalid subtitle backing request")
        }
        // Reclaim only entries whose prior playlist deadline has elapsed before examining this all-rendition
        // cohort. A retained subtitle generation remains protected by its receipt; departed video generations
        // are then free to make room for a later subtitle retry. This must precede the `contains` scan, since a
        // stale existing key could otherwise be collected between that scan and its next receipt.
        hlsSpool.collectExpired(now: ProcessInfo.processInfo.systemUptime)
        var resources: [VortXHLSSessionSpool.SpillResource] = []
        for rendition in renditions {
            // Normalize ONCE for this array, not once per segment (FAIL-260804-06). The pure normalization is a
            // sort plus two copies of everything the collector has stored, and this runs on the producer thread
            // for every segment of every published window; memoizing it turns a per-segment, per-publication
            // cost into one pass per distinct cue array. `cues(_:overlapping:end:)` is the same two steps.
            let normalized = normalizedSubtitleCues(renditionID: rendition.id, cues: rendition.cues)
            for segment in window.segments {
                let key = VortXHLSSessionSpool.ResourceKey.subtitle(
                    renditionID: rendition.id, segmentID: segment.id)
                if hlsSpool.contains(key) { continue }
                guard let duration = DVPlaybackPolicy.renderedDurationMilliseconds(
                    of: VortXHLSWindow(segments: [segment])) else {
                    return .fatal("invalid subtitle segment duration")
                }
                let selected = SubtitleRenditionPolicy.normalizedCues(
                    normalized, overlapping: segment.start, end: segment.end)
                let data = Data(SubtitleRenditionPolicy.webVTTDocument(
                    cues: selected,
                    segmentStart: segment.start,
                    segmentEnd: segment.end).utf8)
                resources.append(.init(key: key, data: data, durationMilliseconds: duration))
            }
        }
        // Repeated playlist reads normally find every URI already durable. `spillOutcome([])` correctly
        // rejects an invalid producer cohort, but this caller has already proved its nonempty requested cohort
        // and only needs the idempotent no-write result.
        guard !resources.isEmpty else { return .ready }
        switch hlsSpool.spillOutcome(resources) {
        case .committed: return .ready
        case .pendingAdmission: return .pendingAdmission
        case .fatal: return .fatal("subtitle backing durable write failed")
        }
    }

    /// `SubtitleRenditionPolicy.normalizedCues` for one rendition, computed at most once per distinct cue array.
    /// The memo is a value type held per rendition, so two renditions never invalidate each other; the lock is
    /// held across the (possibly expensive) normalization deliberately, so two publications racing on the same
    /// rendition pay for it once instead of twice. Fail-open by construction: a miss just recomputes.
    private func normalizedSubtitleCues(renditionID: Int,
                                        cues: [SubtitleRenditionPolicy.Cue])
        -> [SubtitleRenditionPolicy.Cue] {
        subtitleCueCacheLock.lock()
        defer { subtitleCueCacheLock.unlock() }
        var cache = subtitleCueCaches[renditionID] ?? SubtitleRenditionPolicy.NormalizedCueCache()
        let normalized = cache.normalized(cues)
        subtitleCueCaches[renditionID] = cache
        return normalized
    }

    func failHLS(_ reason: String) { buffer.fail(reason) }

    func listenerDidRetire() { hlsSpool?.listenerDidRetire() }

    @discardableResult
    private func updateHLSAuxiliaryBytes(primaryInit: Int? = nil,
                                         alternateAudioInit: Int? = nil,
                                         subtitles: Int? = nil) -> Bool {
        guard let hlsAuxiliaryAccounting else { return !hlsIndexingEnabled }
        return hlsAuxiliaryAccounting.update(
            primaryInit: primaryInit,
            alternateAudioInit: alternateAudioInit,
            subtitles: subtitles)
    }

    /// The primary init copies and every already-produced open media byte enter one versioned coordinator
    /// transaction. Filesystem activation begins only after that component tuple and generation are published.
    @discardableResult
    private func armPrimaryOpenStage(base: Int, primaryInitBytes: Int) -> Bool {
        guard let hlsOpenStage, let hlsAuxiliaryAccounting else { return false }
        return hlsAuxiliaryAccounting.armPrimary(
            stage: hlsOpenStage,
            base: base,
            primaryInitBytes: primaryInitBytes)
    }

    struct HLSWindowSnapshot {
        let initData: Data?
        let initDataHDR: Data?
        let window: VortXHLSWindow
        let ended: Bool
        let signaling: HLSSignaling?
        let audioPlan: MultiAudioPolicy.RenditionPlan?
        let audioInitData: Data?
        let audioWindow: VortXHLSWindow?
        let audioState: MultiAudioPolicy.StartupState
        let audioBuffer: VortXRemuxBuffer?
        /// URI-less EXT-X-MEDIA row labeling the muxed in-band primary; the master emits it ONLY when no
        /// separately-muxed alternate is advertised (`audioPlan == nil`). nil when the source names nothing.
        let primaryAudioTag: String?
        let subtitleRenditions: [SubtitleRenditionPolicy.Rendition]
        let subtitleCues: [[SubtitleRenditionPolicy.Cue]]
        let subtitleWindow: VortXHLSWindow?
        let subtitleFailureReason: SubtitleRenditionPolicy.InvalidationReason?
        let frozenTarget: VortXHLSFrozenTarget
    }

    /// One immutable playlist/request view. The absolute resident video window is the base. Alternate audio
    /// requires complete resident coverage before its first advertisement; after that receipt is latched, a
    /// late newest audio packet exposes the still-valid aligned prefix instead of transiently removing the
    /// rendition. Subtitles expose only the prefix settled by the global demux watermark. Holding hlsLock binds
    /// all feature state to one base snapshot.
    func hlsWindowSnapshot() -> HLSWindowSnapshot {
        hlsSpool?.collectExpired(now: ProcessInfo.processInfo.systemUptime)
        hlsLock.lock(); defer { hlsLock.unlock() }
        let durableVideo = _hlsSegments.filter {
            hlsSpool?.contains(.video(segmentID: $0.id)) == true
        }
        let videoWindow = VortXHLSWindow(segments: durableVideo)

        let audioMuxer = _alternateAudioMuxer
        let audioInit = audioMuxer?.initSnapshot()
        var audioWindow: VortXHLSWindow?
        if _alternateAudioState != .failed,
           _alternateAudioPlan != nil,
           audioInit != nil,
           !videoWindow.segments.isEmpty {
            let residentIDs = Set(videoWindow.segments.map(\.id))
            let resources = _alternateAudioResources.filter {
                residentIDs.contains($0.segmentID)
                    && hlsSpool?.contains(.audio(
                        renditionID: _alternateAudioPlan?.alternate.id ?? -1,
                        segmentID: $0.segmentID)) == true
            }
            let videoFrameDuration = (_hlsSignaling?.fps ?? 0) > 0
                ? 1 / (_hlsSignaling?.fps ?? 0) : 0
            let aligned = _alternateAudioState == .pending
                ? MultiAudioPolicy.alignedWindow(
                    videoWindow: videoWindow,
                    audioResources: resources,
                    videoFrameDuration: videoFrameDuration)
                : MultiAudioPolicy.alignedPrefix(
                    videoWindow: videoWindow,
                    audioResources: resources,
                    videoFrameDuration: videoFrameDuration)
            if let aligned,
               aligned.segments.allSatisfy({ segment in
                   hlsSpool?.contains(.audio(
                       renditionID: _alternateAudioPlan?.alternate.id ?? -1,
                       segmentID: segment.id)) == true
               }) { audioWindow = aligned }
            _alternateAudioState = MultiAudioPolicy.snapshotState(
                current: _alternateAudioState,
                planFinalized: _alternateAudioPlan != nil,
                fullWindowResident: audioWindow?.segments.map(\.id) == videoWindow.segments.map(\.id))
        }

        let subtitleWindow = _subtitleSettlement.settledWindow(videoWindow: videoWindow)
        let subtitleValid = _subtitleSettlement.isValid
        let audioPublished = _alternateAudioState == .ready && _alternateAudioPlan != nil
        let primaryAudioTag = _primaryAudioLabel.flatMap {
            MultiAudioPolicy.inBandPrimaryTag(
                languageRaw: $0.languageRaw,
                title: $0.title,
                physicalChannels: $0.channels,
                usesDec3: $0.usesDec3,
                sourceProfile30: $0.sourceProfile30,
                isStreamCopy: $0.isStreamCopy,
                dec3: _primaryDec3Observation)
        }
        return HLSWindowSnapshot(
            initData: _hlsInitData,
            initDataHDR: _hlsInitDataHDR,
            window: videoWindow,
            ended: _hlsEnded,
            signaling: _hlsSignaling,
            audioPlan: audioPublished ? _alternateAudioPlan : nil,
            audioInitData: audioPublished ? audioInit : nil,
            audioWindow: audioPublished ? audioWindow : nil,
            audioState: _alternateAudioState,
            audioBuffer: audioPublished ? audioMuxer?.buffer : nil,
            primaryAudioTag: primaryAudioTag,
            subtitleRenditions: subtitleValid ? _subtitleRenditions : [],
            subtitleCues: subtitleValid ? _subtitleCues : [],
            subtitleWindow: subtitleWindow,
            subtitleFailureReason: _subtitleSettlement.invalidationReason,
            frozenTarget: hlsTarget)
    }

    /// Monotonic mount-progress counters for the chrome's PROGRESS-AWARE start watchdog. Every field only
    /// ever moves forward (bytes/segments grow, stage flags flip once), so a ~1 Hz poller can tell a
    /// slow-but-alive 4K source (something moved since the last poll -> extend the start window) from a TRUE
    /// stall (nothing moved across the whole stall window -> demote). Thread-safe; cheap (two lock hops).
    struct MountProgress: Equatable {
        let producedBytes: Int       // muxed output bytes; grows for as long as source bytes keep arriving
        let segmentCount: Int        // closed HLS segments published (0 on the legacy loader delivery)
        let initPublished: Bool      // ftyp+moov indexed and served (false on the legacy loader delivery)
        let signalingPublished: Bool // classify finished (master-playlist signaling exists)
        let ended: Bool              // trailer written (the whole source remuxed)
        let failed: Bool             // remux failed; item failure or item-end classification owns that demote
        // ---- INPUT-SIDE receipts (W2-A). nil / false on any delivery that cannot report them (a REMOTE mount
        // answers over the engine protocol and has no local producer), which is why the byte counter is an
        // Optional rather than 0: "no receipts" must never read as "the socket delivered nothing".
        /// High-water `AVIOContext.bytes_read` on the INPUT, sampled from the interrupt callback so it is live
        /// even while `avformat_open_input` is still blocked. nil = this delivery reports no input receipts.
        let inputBytesRead: Int64?
        /// `avformat_open_input` returned 0 (startup phase "input-open").
        let inputOpened: Bool
        /// `avformat_find_stream_info` returned >= 0 (startup phase "stream-info").
        let streamInfoDone: Bool
        /// An open attempt (cold or the single cold-debrid warm retry) is running right now. A source may never
        /// be called dead while this is true: the documented healthy shape is a 10s cold timeout followed by a
        /// warm retry that connects, which straddles the 15s stall window with zero bytes on the record. A mount
        /// whose open the source index cache served from memory reports true until the upstream answers its first
        /// request, since that request is the open's network contact moved into the first read.
        let inputOpenInFlight: Bool

        init(producedBytes: Int,
             segmentCount: Int,
             initPublished: Bool,
             signalingPublished: Bool,
             ended: Bool,
             failed: Bool,
             inputBytesRead: Int64? = nil,
             inputOpened: Bool = false,
             streamInfoDone: Bool = false,
             inputOpenInFlight: Bool = false) {
            self.producedBytes = producedBytes
            self.segmentCount = segmentCount
            self.initPublished = initPublished
            self.signalingPublished = signalingPublished
            self.ended = ended
            self.failed = failed
            self.inputBytesRead = inputBytesRead
            self.inputOpened = inputOpened
            self.streamInfoDone = streamInfoDone
            self.inputOpenInFlight = inputOpenInFlight
        }

        /// The ONE conservative verdict the start watchdog is allowed to act on: the producer FAILED, and the
        /// upstream never delivered a single byte, never completed an open, and is not being opened right now.
        /// Anything else - any input byte, an open that succeeded, an attempt still running, a producer still
        /// working, or a delivery that reports no receipts at all - is NOT proof of death and keeps today's
        /// engine demote (MIS-260731-03: any doubt fails open).
        ///
        /// `failed` is load-bearing, not decoration. Without it the predicate also matches the HEALTHY fast-fail
        /// shape: the producer is between its cold open and its warm retry (or has not reached its first open at
        /// all), which reports zero bytes, no completed open and - for the instant between the two attempts - no
        /// open in flight. A poll that lands in that gap would read "provably dead" on a source that connects a
        /// second later. `failed` is the producer's own terminal receipt (`buffer.fail`), the only field here
        /// that says the attempt is OVER rather than in progress, and it is also the one field the fields below
        /// cannot contradict on a torn sample: a hop is only ever taken on a mount that already gave up.
        var inputProvablyDead: Bool {
            guard let inputBytesRead else { return false }   // no receipts on this delivery: never conclude death
            return failed && inputBytesRead == 0 && !inputOpened && !inputOpenInFlight
        }
    }

    /// Current mount progress. See `MountProgress`.
    func mountProgress() -> MountProgress {
        let snap = hlsSnapshot()
        let st = buffer.status()
        let ended = VortXRemuxItemEndPolicy.producerEnded(
            indexedHLS: hlsIndexingEnabled,
            indexedEnd: snap.ended,
            streamFinished: st.finished,
            streamFailureReason: st.failure)
        // The C bridge snapshots each cross-thread receipt with acquire loads. Individual fields are monotonic;
        // this intentionally is not a transactional multi-field snapshot, but it is race-free.
        var probe = VortXRemuxInputProbeSnapshot()
        VortXRemuxInputProbeSnapshotRead(interruptProbe, &probe)
        return MountProgress(producedBytes: st.produced,
                             segmentCount: snap.segments.count,
                             initPublished: snap.initData != nil,
                             signalingPublished: snap.signaling != nil,
                             ended: ended,
                             failed: st.failure != nil,
                             inputBytesRead: probe.input_bytes_read,
                             inputOpened: probe.opened != 0,
                             streamInfoDone: probe.stream_info_done != 0,
                             inputOpenInFlight: probe.open_in_flight != 0)
    }

    /// When this stream was created (== the AVPlayer mount instant for either delivery). Anchors the
    /// time-to-init / time-to-first-segment diagnostics so the next device log carries startup timing.
    private let mountedAt = Date()
    private let mountedAtUptime = ProcessInfo.processInfo.systemUptime

    /// Monotonic elapsed time for stage receipts shared by the producer, local server and AVPlayer engine.
    var startupElapsedMilliseconds: Int {
        max(0, Int((ProcessInfo.processInfo.systemUptime - mountedAtUptime) * 1_000))
    }

    private func logStartupPhase(_ phase: String) {
        DiagnosticsLog.log("dv", "startup phase=\(phase) elapsedMs=\(startupElapsedMilliseconds)")
    }

    // Init-segment head scan state (remux thread only). Accumulates ONLY the leading top-level box headers until
    // the `moov` box is LOCATED; the init CONTENT (ftyp+moov, any size) is then read straight from the produced
    // buffer (`hlsFinalizeInit`), so the scan is size-agnostic and never has to hold the whole moov. The moov's
    // 32-bit size is usually an UNPATCHED placeholder when first seen (movenc backpatches it after writing the
    // box); `hlsMoovStart` remembers where it is, and the size backpatch (`hlsNoteBackpatch`) publishes the init.
    private var hlsHeadBuf: [UInt8] = []
    private var hlsInitState = VortXHLSInitPublicationState()
    private var hlsMoovStart: Int?            // absolute offset of the top-level moov box, once its header is seen
    private var hlsMoovLocatedAt: Date?       // when the moov placeholder was located while awaiting its size
                                              // backpatch; the init-starve guard (#76) fires if it never finalizes
    private static let hlsHeadCap = 4 << 20   // cap on the box-header WALK to locate moov (ftyp is tiny, so the
                                              // moov header lands almost immediately); moov CONTENT is unbounded

    // Segment-cut state (remux thread only).
    private var hlsSegmentStartSec: Double?   // first video DTS of the OPEN segment (input timebase seconds)
    private var hlsSegmentStartByte: Int?     // byte offset the open segment starts at (nil until init known)
    /// Exact mutable-stage claim produced by the parser closure and synchronously consumed by hlsCloseSegment.
    /// The pending FIFO transports only the endpoint, so this private handoff preserves the same base/end
    /// snapshot across its immediate prove -> publish callback without changing the pure policy API.
    private var hlsParserOpenClaim: VortXHLSSessionSpool.OpenStage.OpenClaim?
    private var hlsSegmentStartPacketProven = false
    private var hlsPendingBoundaries =
        VortXHLSPendingPublicationMachine<MultiAudioPolicy.AudioResource?>()
    private var hlsVideoTrackID: UInt32?
    private var hlsOutputVideoFormat: VortXFMP4FragmentParser.VideoSampleFormat?
    private var hlsLastVideoSec: Double = 0   // last written video DTS, used by the init-progress watchdog
    private var hlsVideoEndState = MultiAudioPolicy.MediaEndState()
    private var hlsSignaledVideoFrameDuration: Double?
    private static let hlsTargetSegmentSecs = 1.0   // cut at the first keyframe past this
    /// Init-starve guard (#76/#134): if a moov size-0 placeholder is located but its size backpatch never
    /// lands within this window while packets still flow, the init is starved and the mount is dead; fail so
    /// the demotion runs in ~1s rather than at the start watchdog. With the pre-init cut gate (#134) the only
    /// legitimate way a placeholder reaches the scan is a >AVIO-buffer moov flushed mid-write (whose backpatch
    /// arrives via the seekable-AVIO overwrite path); this guard catches that path wedging.
    private static let hlsInitStarveSecs = 4.0
    /// Pre-init moov deadline (#134 correction): fail fast when this much MEDIA time has been muxed since
    /// the first video packet and movenc has still not even STARTED the moov (no placeholder armed). That
    /// shape means some mapped track has never delivered a parseable packet, so the force=0 auto-flush
    /// defers forever and no init can ever publish. Measured on the MEDIA clock, not wall time, on
    /// purpose: a slow chunked mount advances media slowly and must never be failed early (the
    /// progress-aware start watchdog owns that call); this trips only while packets are flowing briskly
    /// and the moov is provably uncompletable. movenc attempts its force=0 auto-flush at each eligible
    /// keyframe after the one-second minimum, and the DV pre-scan drain is capped at 240 packets (under ~10s
    /// of media even if all-video), so 12s of pure deferral is conclusive without tripping inside the drain.
    private static let hlsPreInitMoovDeadlineSecs = 12.0

    // MARK: - Default-on Beta 7 subtitle rendition flag

    static let subtitleRenditionsKey = "stremiox.dvRemuxSubtitles"
    static var subtitleRenditionsEnabled: Bool {
        if UserDefaults.standard.object(forKey: subtitleRenditionsKey) != nil {
            return UserDefaults.standard.bool(forKey: subtitleRenditionsKey)
        }
        return RemoteConfig.snapshot.isFeatureOn("dvRemuxSubtitles", default: true)
    }

    private static let avDispositionDefault: Int32 = 1 << 0
    private static let avDispositionForced: Int32 = 1 << 6
    private static let maxCuesPerRendition = 20_000

    /// Start the remux on a dedicated background thread. Idempotent-ish: call once per session.
    ///
    /// CRASH-SAFETY: the closure captures `self` STRONGLY on purpose. The C AVIO write callback holds an
    /// unretained opaque pointer to `self` and runs on this thread; if the only owning reference (the resource
    /// loader) is niled on the main thread mid-mux (a title switch / player dismiss), a weak capture would let
    /// `self` deallocate while `av_interleaved_write_frame` / `av_write_trailer` is still re-entering that
    /// callback -> use-after-free. The strong capture forms a deliberate, TEMPORARY retain cycle
    /// (self -> thread -> closure -> self) that keeps `self` alive for exactly the lifetime of `run()`;
    /// Foundation releases the block when the thread exits, breaking the cycle. `cancel()` sets the flag so the
    /// write callback returns AVERROR_EXIT and the loop unwinds promptly, so this never leaks past teardown.
    func start() {
        producerTerminalLock.lock()
        let shouldStart = producerTerminalState.begin()
        producerTerminalLock.unlock()
        guard shouldStart else { return }
        let t = Thread { self.run() }
        t.name = "vortx.dvremux"
        t.stackSize = 1 << 20      // 1 MiB; libav muxing is not deeply recursive but give it headroom
        t.qualityOfService = .userInitiated
        thread = t
        t.start()
    }

    /// Request a clean stop. The read loop checks this between packets and bails, then frees in order. Safe to
    /// call more than once and from any thread. Does NOT block; teardown completes on the remux thread.
    func cancel() {
        cancelledFlag.set()
        preparationGate.cancel()
        producerLeadGate.cancel()
        // F1: trip the INPUT context's interrupt flag too, so a thread blocked inside avformat_open_input /
        // av_read_frame / a reconnect sleep on a stalled CDN aborts in milliseconds (AVERROR_EXIT) instead of
        // waiting out rw_timeout x reconnects. Set-after cancelledFlag so isCancelled is already true when the
        // interrupt lands. Never freed here: only in deinit, after the thread has exited (see interruptProbe).
        VortXRemuxInputProbeRequestCancel(interruptProbe)
        hlsLock.lock()
        pgsAcceptingPackets = false
        pgsAcceptingCompletions = false
        pgsDrainRequestedAtEOF = false
        pgsPendingSources.removeAll(keepingCapacity: false)
        let subtitleOCR = pgsOCR
        hlsLock.unlock()
        _ = subtitleOCR?.invalidateAndStop()
        // Wake any buffer reader blocked in AVPlayer's loader so it stops waiting on bytes that won't come.
        buffer.fail("cancelled")
        hlsSpool?.invalidateSession()
        hlsLock.lock(); let audioMuxer = _alternateAudioMuxer; hlsLock.unlock()
        audioMuxer?.abort()
        producerTerminalLock.lock()
        let shouldNotify = producerTerminalState.cancelBeforeStart()
        producerTerminalLock.unlock()
        if shouldNotify {
            hlsSpool?.producerDidTerminate()
            onProducerTerminal()
        }
    }

    var isCancelled: Bool { cancelledFlag.get() }

    @discardableResult
    func requestPreparationProducerPark() -> Bool {
        preparationGate.requestParkAfterBoundary()
    }

    var isPreparationProducerParked: Bool { preparationGate.isParked }

    func resumePreparationProducer() {
        preparationGate.resume()
    }

    func markEngineReady() {
        buffer.markEngineReady()
        hlsLock.lock(); let audioMuxer = _alternateAudioMuxer; hlsLock.unlock()
        audioMuxer?.markEngineReady()
    }

    deinit {
        // Safe to free the interrupt probe only now: deinit cannot run until the last reference to self drops,
        // and the remux thread strong-captures self for the whole of run(), so the C interrupt callback can no
        // longer be executing. Ordered after every AVFormatContext teardown (all inside run()).
        VortXRemuxInputProbeDestroy(interruptProbe)
    }

    // MARK: - Remux loop (background thread)

    private var timelineRebaseRequired: Bool {
        originSeekApplied || freshTimelineRebaseActive
    }

    /// Establish one shared output shift from the first timestamped, mapped BASE-VIDEO packet. Audio, subtitles,
    /// attachments, and an unmapped enhancement-layer packet may arrive first, but none can define the timeline.
    private func establishTimelineShift(
        from packet: UnsafeMutablePointer<AVPacket>,
        timeBase: AVRational,
        packetStreamIndex: Int,
        baseVideoStreamIndex: Int,
        isMapped: Bool
    ) {
        guard timelineRebaseRequired, !originShiftLatched,
              RemuxResumePolicy.canEstablishOrigin(
                packetStreamIndex: packetStreamIndex,
                baseVideoStreamIndex: baseVideoStreamIndex,
                isMapped: isMapped) else { return }
        // Latch from the DTS-TIMELINE FLOOR, not the landing IRAP's pts. After a Matroska seek the demuxer
        // leaves the first (reordered) base-video packets with NO dts, and the real dts timeline resumes a
        // reorder-depth BELOW the IRAP's presentation time. An origin latched at that pts made every later
        // real dts NEGATIVE on the rebased output timeline, which movenc rejects as non-monotonic against
        // the auto-filled leading dts ("invalid, non monotonically increasing dts", rc=-22) - the build 189
        // resume death. Holding for the first dts-carrying base-video packet reproduces the exact shape a
        // from-the-head mux sees (dts from zero, pts at or above it). The first pts-only packet is kept as a
        // FALLBACK origin for sources that never deliver a dts inside the bounded pre-scan.
        if packet.pointee.dts != AV_NOPTS_VALUE_CONST {
            latchTimelineShift(timestamp: packet.pointee.dts, timeBase: timeBase, basis: "dts")
        } else if packet.pointee.pts != AV_NOPTS_VALUE_CONST, originPtsFallbackUsec == nil {
            originPtsFallbackUsec = max(0, av_rescale_q(packet.pointee.pts, timeBase, Self.avTimeBaseQ))
        }
    }

    /// First pts-only origin candidate observed while waiting for a dts-carrying base-video packet.
    private var originPtsFallbackUsec: Int64?

    private func latchTimelineShift(timestamp: Int64, timeBase: AVRational, basis: String) {
        originShiftUsec = max(0, av_rescale_q(timestamp, timeBase, Self.avTimeBaseQ))
        originShiftLatched = true
        let shift = Double(originShiftUsec) / Double(Self.avTimeBase)
        let publishedOrigin = RemuxTimelineOriginPolicy.publishedOriginSeconds(
            mode: originSeekApplied ? .resume : .fresh,
            achievedShiftSeconds: shift)
        hlsLock.lock(); _timelineOriginSeconds = publishedOrigin; hlsLock.unlock()
        if originSeekApplied {
            VXProbe.log(
                "dv",
                "resume: base-video timeline origin \(String(format: "%.3f", shift))s [\(basis)] (asked \(Int(requestedOriginSeconds))s)")
        } else {
            VXProbe.log(
                "dv",
                "fresh: base-video timeline shift \(String(format: "%.3f", shift))s [\(basis)]")
        }
    }

    /// End-of-pre-scan fallback: no dts-carrying base-video packet arrived inside the bounded scan, so the
    /// first pts-only candidate becomes the origin (the pre-fix behavior, correct for containers that carry
    /// no reordering). Returns whether ANY origin could be latched.
    private func latchTimelineShiftFromFallbackIfNeeded() -> Bool {
        guard timelineRebaseRequired else { return true }
        if originShiftLatched { return true }
        guard let fallback = originPtsFallbackUsec else { return false }
        originShiftUsec = fallback
        originShiftLatched = true
        let shift = Double(originShiftUsec) / Double(Self.avTimeBase)
        let publishedOrigin = RemuxTimelineOriginPolicy.publishedOriginSeconds(
            mode: originSeekApplied ? .resume : .fresh,
            achievedShiftSeconds: shift)
        hlsLock.lock(); _timelineOriginSeconds = publishedOrigin; hlsLock.unlock()
        if originSeekApplied {
            VXProbe.log(
                "dv",
                "resume: base-video timeline origin \(String(format: "%.3f", shift))s [pts fallback] (asked \(Int(requestedOriginSeconds))s)")
        } else {
            VXProbe.log(
                "dv",
                "fresh: base-video timeline shift \(String(format: "%.3f", shift))s [pts fallback]")
        }
        return true
    }

    /// Shift one packet by the already-established base-video origin. This runs before subtitle settlement,
    /// alternate-audio alignment, segment cutting, transcoding, or mux timestamp rescaling, so every consumer
    /// sees the same zero-based produced timeline and cross-rendition sync is preserved.
    private func rebaseFromTimelineShift(_ packet: UnsafeMutablePointer<AVPacket>, timeBase: AVRational) {
        guard timelineRebaseRequired, originShiftLatched else { return }
        let shift = av_rescale_q(originShiftUsec, Self.avTimeBaseQ, timeBase)
        if packet.pointee.pts != AV_NOPTS_VALUE_CONST { packet.pointee.pts -= shift }
        if packet.pointee.dts != AV_NOPTS_VALUE_CONST { packet.pointee.dts -= shift }
    }

    /// One numeric receipt proves the shared shift reached primary audio unchanged. It intentionally carries no
    /// source identifier, URL, title, or track label.
    private func logFreshPrimaryAudioStartIfNeeded(
        _ packet: UnsafeMutablePointer<AVPacket>,
        timeBase: AVRational,
        packetStreamIndex: Int,
        primaryAudioStreamIndex: Int
    ) {
        guard freshTimelineRebaseActive, !freshPrimaryAudioStartLogged,
              packetStreamIndex == primaryAudioStreamIndex else { return }
        let timestamp = packet.pointee.dts != AV_NOPTS_VALUE_CONST
            ? packet.pointee.dts : packet.pointee.pts
        guard timestamp != AV_NOPTS_VALUE_CONST else { return }
        freshPrimaryAudioStartLogged = true
        let seconds = Double(timestamp) * Double(timeBase.num) / Double(timeBase.den)
        VXProbe.log(
            "dv",
            "fresh: primary-audio first timestamp \(String(format: "%.3f", seconds))s after shared shift")
    }

    /// Allocate an input AVFormatContext with the F1 interrupt callback installed, so a blocking network
    /// open/read/reconnect aborts promptly once cancel() trips the cell's `cancel`. Returns nil if libav cannot
    /// allocate. Used for BOTH the cold open and the warm retry: avformat_open_input frees and NULLs the
    /// context on a failed open, so the retry must allocate a fresh one.
    ///
    /// W2-A: the context is also published into the interrupt cell so the callback can sample its AVIOContext's
    /// `bytes_read` while the open is still blocked. Publishing it HERE (rather than after a successful open) is
    /// the whole point: the ambiguous window is the open itself. Cleared by `clearProbeInputContext()`.
    private func makeInterruptibleInputContext() -> UnsafeMutablePointer<AVFormatContext>? {
        guard let ctx = avformat_alloc_context() else { return nil }
        ctx.pointee.interrupt_callback.callback = vortxRemuxInterruptCallback
        ctx.pointee.interrupt_callback.opaque = UnsafeMutableRawPointer(interruptProbe)
        VortXRemuxInputProbeSetInputContext(interruptProbe, UnsafeMutableRawPointer(ctx))
        return ctx
    }

    /// Install the source index cache input as the context's custom IO for a remote source. It forwards the same
    /// protocol options (headers, timeouts, reconnect flags) and the context's interrupt callback to every HTTP
    /// request it makes, so cancellation and FFmpeg's reconnect handling are unchanged. Returns nil, leaving
    /// libav to open the URL itself, for local or non-HTTP inputs. The caller closes it after the context.
    private func attachSourceInput(
        to context: UnsafeMutablePointer<AVFormatContext>?,
        options: OpaquePointer?,
        headers safeHeaders: [String: String]
    ) -> VortXRemuxSourceInput? {
        guard let context, VortXRemuxSourceInput.isEligible(url: input),
              let source = VortXRemuxSourceInput(
                url: input,
                cacheKey: VortXRemuxSourceInput.cacheKey(url: input, headers: safeHeaders),
                protocolOptions: options,
                interrupt: context.pointee.interrupt_callback) else { return nil }
        context.pointee.pb = source.avio
        return source
    }

    /// Keeps the open-in-flight latch raised after a warm open until the upstream answers this mount's first
    /// request (see `VortXRemuxSourceInput.holdUntilUpstreamAnswers`). The release runs on the producer thread,
    /// and at the latest when the input closes as the producer unwinds. Returns false, holding nothing, for a
    /// local input or an open that already read from the network.
    private func holdOpenLatchUntilUpstreamAnswers(_ sourceInput: VortXRemuxSourceInput?) -> Bool {
        guard let sourceInput else { return false }
        let probe = interruptProbe
        return sourceInput.holdUntilUpstreamAnswers { [self] reason, deliveredBytes in
            // Bytes before the latch: the snapshot loads the latch first, so a watchdog that sees it drop also
            // sees the bytes that answered and counts them as progress instead of reading a silent stall.
            VortXRemuxInputProbeObserveInputBytes(probe, deliveredBytes)
            VortXRemuxInputProbeSetOpenInFlight(probe, false)
            DiagnosticsLog.log(
                "dv",
                "source index cache open latch released reason=\(reason.rawValue) "
                    + "elapsedMs=\(startupElapsedMilliseconds)")
        }
    }

    /// Stop sampling the input context. Called before every `avformat_close_input` and on every open-failure
    /// return, so the callback's only reader can never observe a context libav has freed. Producer thread only.
    private func clearProbeInputContext() {
        VortXRemuxInputProbeSetInputContext(interruptProbe, nil)
    }

    /// Matroska exposes its track headers during `avformat_open_input`. When those headers already contain every
    /// fact needed for a safe DV route, publish display intent before the slower bitstream analysis begins. A
    /// sparse or incomplete header returns nil and the ordinary post-analysis path remains authoritative.
    private func containerHeaderDisplayIntent(
        _ inputContext: UnsafeMutablePointer<AVFormatContext>
    ) -> HLSDisplayIntent? {
        guard hlsIndexingEnabled, mode == .dolbyVision else { return nil }
        var source = SourceInfo()
        var baseVideoStream: UnsafeMutablePointer<AVStream>?
        var audioTracks: [MultiAudioPolicy.AudioTrack] = []
        for index in 0..<Int(inputContext.pointee.nb_streams) {
            guard let stream = inputContext.pointee.streams[index],
                  let parameters = stream.pointee.codecpar else { continue }
            switch parameters.pointee.codec_type {
            case AVMEDIA_TYPE_VIDEO where baseVideoStream == nil:
                baseVideoStream = stream
                source.width = Int(parameters.pointee.width)
                source.height = Int(parameters.pointee.height)
                Self.readDoVi(parameters, into: &source)
            case AVMEDIA_TYPE_AUDIO:
                let isStreamCopy = Self.avPlayerDecodableAudio.contains(
                    parameters.pointee.codec_id.rawValue)
                if isStreamCopy || avcodec_find_decoder(parameters.pointee.codec_id) != nil {
                    let isAtmos = parameters.pointee.codec_id == AV_CODEC_ID_EAC3
                        && parameters.pointee.profile == Self.eac3AtmosProfile
                    audioTracks.append(MultiAudioPolicy.AudioTrack(
                        index: index,
                        codecID: parameters.pointee.codec_id.rawValue,
                        channels: Int(parameters.pointee.ch_layout.nb_channels),
                        language: Self.streamLanguage(stream),
                        title: Self.streamMetadata(stream, key: "title"),
                        sourceProfile30: isAtmos,
                        usesDec3: parameters.pointee.codec_id == AV_CODEC_ID_EAC3,
                        isStreamCopy: isStreamCopy,
                        codecRank: isStreamCopy
                            ? Self.audioCopyRank(parameters.pointee.codec_id) : .max))
                }
            default:
                break
            }
        }
        guard let baseVideoStream, let baseParameters = baseVideoStream.pointee.codecpar else { return nil }
        let frameRate = Self.frameRate(baseVideoStream)
        let initialAudio = MultiAudioPolicy.initialSourceTrack(
            from: audioTracks,
            requestedSourceIndex: requestedAudioStreamIndex,
            preferredLanguages: preferredAudioLanguages,
            rejectTerms: audioRejectTerms)
        // Nil means the additive policy did not apply, so the later classifier keeps its existing default:
        // any stream-copy candidate wins before the transcode fallback.
        let selectedAudioIsStreamCopy = initialAudio?.isStreamCopy
            ?? audioTracks.contains(where: \.isStreamCopy)
        guard DVPlaybackPolicy.canPublishEarlyDisplayIntent(
            requiresDolbyVision: true,
            dolbyVisionProfile: source.dvProfile,
            width: source.width,
            height: source.height,
            frameRate: frameRate,
            hasBaseVideo: true,
            hvc1ExtradataReady: Self.checkHvc1Extradata(baseParameters).eligible,
            hasStreamCopyAudio: selectedAudioIsStreamCopy
        ) else { return nil }
        return HLSDisplayIntent(
            fps: frameRate,
            width: source.width,
            height: source.height)
    }

    private func publishDisplayIntentIfAbsent(_ intent: HLSDisplayIntent, phase: String) {
        hlsLock.lock()
        let shouldPublish = _hlsDisplayIntent == nil
        if shouldPublish { _hlsDisplayIntent = intent }
        hlsLock.unlock()
        if shouldPublish { logStartupPhase(phase) }
    }

    private func run() {
        logStartupPhase("producer-start")
        // Every guard/early return, cancellation, demotion and successful EOF reaches the real producer-terminal
        // edge only as this remux thread unwinds. Cancellation itself merely requests abort and cannot claim it.
        defer {
            hlsLock.lock()
            let preservesNormalEOFDrain = pgsDrainRequestedAtEOF && pgsAcceptingCompletions
            if !preservesNormalEOFDrain {
                pgsAcceptingPackets = false
                pgsAcceptingCompletions = false
                pgsDrainRequestedAtEOF = false
                pgsPendingSources.removeAll(keepingCapacity: false)
            }
            let subtitleOCR = pgsOCR
            hlsLock.unlock()
            if !preservesNormalEOFDrain {
                _ = subtitleOCR?.invalidateAndStop()
            }
            subtitleOCR?.closeProducerResources()
            if !preservesNormalEOFDrain { logSubtitleTallyIfNeeded() }
            releaseHLSParserOpenClaim()
            hlsSpool?.producerDidTerminate()
            notifyProducerDidUnwind()
        }
        var info = SourceInfo()

        // Open the source. libav's protocol layer handles http/https directly; pass request headers (debrid
        // links sometimes need auth / a UA) through the demuxer options as a CRLF-joined "headers" string.
        // F1: pre-allocate the context so its interrupt_callback is set BEFORE the (blocking) open, letting
        // cancel() abort a stalled open in milliseconds.
        var ifmt: UnsafeMutablePointer<AVFormatContext>? = makeInterruptibleInputContext()
        guard ifmt != nil else { buffer.fail("avformat_alloc_context failed"); return }
        var openOpts: OpaquePointer? = nil    // AVDictionary*
        let safeHeaders = StreamRequestHeaderPolicy.sanitized(headers)
        if !safeHeaders.isEmpty {
            let joined = safeHeaders.map { "\($0.key): \($0.value)" }.joined(separator: "\r\n") + "\r\n"
            av_dict_set(&openOpts, "headers", joined, 0)
        }
        // Reasonable network timeouts so a dead debrid link fails instead of hanging the thread forever. Kept
        // at 10s (not longer) so a cold-open timeout PLUS the single warm retry below still lands inside the
        // start-watchdog window rather than tripping a source hop.
        av_dict_set(&openOpts, "rw_timeout", "10000000", 0)   // 10s in microseconds
        // Cap how much the probe reads before classifying. rw_timeout bounds each syscall, but without these
        // avformat_find_stream_info can read many seconds of a high-bitrate 4K DV bitstream off a slow debrid
        // CDN before the DV / audio fail-fast guard below runs, leaving AVPlayer on frameless chrome (no bytes,
        // no error) so the start-watchdog and the AVPlayer -> libmpv demotion cannot fire yet. A few MB / a
        // couple seconds is plenty to read the DOVI config and audio codecs and keeps the pre-start window bounded.
        av_dict_set(&openOpts, "probesize", "5000000", 0)         // ~5 MB
        av_dict_set(&openOpts, "analyzeduration", "2000000", 0)   // 2s in microseconds
        // Debrid CDNs answer with chunked / redirected slow-start responses that FFmpeg's plain HTTP open gives
        // up on (rc=-60), where libmpv, which sets exactly these flags, succeeds on the same URL. Reconnect on
        // transient/network errors and keep the connection persistent across the redirect + range requests so
        // the remux open matches mpv's resilience. Unknown keys are ignored by older protocol builds, not fatal.
        Self.applyDebridHTTPResilience(&openOpts)
        // Remote sources demux through the index cache input so a remount of the same title reuses the header,
        // probe and Cues bytes instead of re-reading them over the network (see VortXRemuxSourceIndexCache).
        var sourceInput = attachSourceInput(to: ifmt, options: openOpts, headers: safeHeaders)
        VortXRemuxInputProbeSetOpenInFlight(interruptProbe, true)
        var openRc = avformat_open_input(&ifmt, input, nil, &openOpts)
        // The latch is NOT dropped here: it stays raised across the cold -> warm-retry gap and is cleared once,
        // below, after the retry decision is made. Clearing it at this line left an observable window in which a
        // source that is mid-recovery (cold open just timed out, warm retry about to run) reported zero bytes,
        // no completed open AND no open in flight - the exact shape `MountProgress.inputProvablyDead` reads as
        // proof of death. A ~1 Hz poller landing in that window would have hopped away from a healthy source.
        av_dict_free(&openOpts)
        // Cold-debrid warm-up retry. The FIRST open of a debrid link frequently fails transiently: it times out
        // (rc=-60 ETIMEDOUT) OR the still-warming CDN answers the first request with HTTP 400 (rc=-808465656,
        // AVERROR_HTTP_BAD_REQUEST) while the provider pulls the file into cache. The first request primes it and
        // an immediate retry connects in a couple seconds; this is exactly why libmpv (which opens the link AFTER
        // our probe demotes) plays where the probe failed. Retry ONCE, on either transient class, with a fresh
        // options dict; a warm retry lands inside the start-watchdog window, a genuinely dead link fails twice
        // and demotes to libmpv HDR10 as before. (400 is the proven cold-CDN class here; ETIMEDOUT already was.)
        if openRc == AVERROR_ETIMEDOUT_CONST || openRc == AVERROR_HTTP_BAD_REQUEST_CONST {
            VXProbe.log("dv", "probe open failed rc=\(openRc) (transient); retrying once (cold-debrid warm-up)")
            clearProbeInputContext()   // libav freed the cold-open context; never leave a dangling sample target
            sourceInput?.close()       // custom IO survives a failed open; the retry gets a fresh one
            sourceInput = nil
            var retryOpts: OpaquePointer? = nil
            if !safeHeaders.isEmpty {
                let joined = safeHeaders.map { "\($0.key): \($0.value)" }.joined(separator: "\r\n") + "\r\n"
                av_dict_set(&retryOpts, "headers", joined, 0)
            }
            av_dict_set(&retryOpts, "rw_timeout", "10000000", 0)      // 10s on the warm retry
            av_dict_set(&retryOpts, "probesize", "5000000", 0)
            av_dict_set(&retryOpts, "analyzeduration", "2000000", 0)
            Self.applyDebridHTTPResilience(&retryOpts)
            // The failed cold open freed and NULLed ifmt; allocate a fresh interruptible context for the retry.
            ifmt = makeInterruptibleInputContext()
            guard ifmt != nil else {
                // The alloc failure ends the open sequence: drop the latch before the terminal receipt so the
                // watchdog never sees "failed, zero bytes, still opening" and holds off forever.
                VortXRemuxInputProbeSetOpenInFlight(interruptProbe, false)
                av_dict_free(&retryOpts); buffer.fail("avformat_alloc_context failed (retry)"); return
            }
            sourceInput = attachSourceInput(to: ifmt, options: retryOpts, headers: safeHeaders)
            VortXRemuxInputProbeSetOpenInFlight(interruptProbe, true)   // already raised; each attempt states its own phase
            openRc = avformat_open_input(&ifmt, input, nil, &retryOpts)
            av_dict_free(&retryOpts)
            if openRc == 0 { VXProbe.log("dv", "probe open retry SUCCEEDED (warm debrid)") }
        }
        // One clear covering BOTH attempts: the open phase is over here whatever it returned, and this runs
        // before the failure guard below so a dead link's terminal receipt is never paired with a raised latch.
        // A warm mount is the one exception: the source index cache served its whole open from memory, so the
        // upstream has not answered yet and the first request happens later, inside a demuxer read. The latch
        // stays raised until that request delivers bytes (or fails twice, the budget this open gives a cold
        // source), so a slow cold origin is not called a true stall the moment a cached open returns. It is
        // released at the latest when the input closes as this producer unwinds. A terminal receipt in that
        // short window still never reads as dead input: this open succeeded, so `inputOpened` is already set.
        let latchHeldForUpstream = openRc == 0 && holdOpenLatchUntilUpstreamAnswers(sourceInput)
        if !latchHeldForUpstream {
            VortXRemuxInputProbeSetOpenInFlight(interruptProbe, false)
        }
        guard openRc == 0, let inCtx = ifmt else {
            // libav already freed the failed context; stop sampling it before anything else.
            clearProbeInputContext()
            sourceInput?.close()
            // W2-A fix (4): AVERROR_EXIT is OUR OWN interrupt callback firing, i.e. this session was being
            // cancelled or torn down (the demote itself does exactly that, one hop after deciding to demote).
            // Printing it as "HDR10 FALLBACK: probe open failed" libelled the SOURCE for our teardown and sent a
            // whole diagnosis chasing a phantom network failure. The seek path already discriminates this
            // (see the AVERROR_EXIT wording on the resume-seek telemetry); the open path now does too.
            // Log-only: the buffer failure and the return are unchanged, so no control flow moves here.
            if openRc == AVERROR_EXIT_CONST || isCancelled {
                VXProbe.log(
                    "dv",
                    "probe open cancelled (teardown/interrupt) rc=\(openRc) "
                        + "(AVERROR_EXIT: OUR interrupt callback fired, i.e. this session was being cancelled or "
                        + "torn down. Not a source limitation.)")
            } else {
                // [dv] could not open the source at all (dead debrid link / network / timed out twice) -> libmpv HDR10.
                VXProbe.log("dv", "HDR10 FALLBACK: probe open failed rc=\(openRc)")
            }
            buffer.fail("avformat_open_input failed (\(openRc))")
            return
        }
        VortXRemuxInputProbeSetOpened(interruptProbe)
        logStartupPhase("input-open")
        // Custom IO is never freed by libav: release it only after avformat_close_input (registered first, so it
        // runs last as the defers unwind).
        let openedSourceInput = sourceInput
        defer { openedSourceInput?.close() }
        defer { var p: UnsafeMutablePointer<AVFormatContext>? = inCtx; avformat_close_input(&p) }
        // Registered AFTER the close defer so it runs BEFORE it (defers unwind LIFO): the interrupt callback
        // must stop sampling this context strictly before libav frees it.
        defer { clearProbeInputContext() }
        if let intent = containerHeaderDisplayIntent(inCtx) {
            publishDisplayIntentIfAbsent(intent, phase: "display-intent-container")
        }

        let si = avformat_find_stream_info(inCtx, nil)
        if si < 0 {
            // [dv] opened but could not read stream info -> demote to libmpv HDR10.
            VXProbe.log("dv", "HDR10 FALLBACK: find_stream_info failed rc=\(si)")
            buffer.fail("avformat_find_stream_info failed (\(si))")
            return
        }
        VortXRemuxInputProbeSetStreamInfoDone(interruptProbe)
        logStartupPhase("stream-info")

        // Capture the source runtime while the demuxer context is open. AVFormatContext.duration is in
        // AV_TIME_BASE units (microseconds); a valid file reports a positive value, AV_NOPTS_VALUE (negative)
        // or 0 means unknown. Publish it so the AVPlayer engine can synthesize a finite VOD duration for the
        // forward-only HLS remux (whose EVENT playlist advertises no ENDLIST, so AVPlayerItem.duration is
        // INDEFINITE for the whole session). Harmless on the libmpv path, which never reads it.
        let rawDurationUsec = inCtx.pointee.duration
        if rawDurationUsec > 0 {
            let secs = Double(rawDurationUsec) / 1_000_000.0
            hlsLock.lock(); _sourceDurationSeconds = secs; hlsLock.unlock()
            VXProbe.log("dv", "remux source duration \(String(format: "%.1f", secs))s")
        }

        // Source chapter markers (AVPlayer parity, Gap 3): libav populates AVFormatContext.chapters from the
        // MKV ChapterAtom list. Read them in the SAME open window as duration so, whenever the engine has a
        // finite duration to synthesize, it also has the chapters. The forward-only HLS delivery carries none.
        readSourceChapters(inCtx)

        // Output context: fragmented MP4, NO file (custom IO).
        var ofmt: UnsafeMutablePointer<AVFormatContext>? = nil
        let ao = avformat_alloc_output_context2(&ofmt, nil, "mp4", nil)
        guard ao >= 0, let outCtx = ofmt else { buffer.fail("avformat_alloc_output_context2 failed (\(ao))"); return }

        // Custom AVIO. libav wants an aligned buffer it owns; av_malloc it and hand ownership to the context.
        // `opaque` is an unretained pointer to self (self outlives the thread: the thread holds a strong ref
        // via the closure until run() returns, and callers keep the stream alive for the session).
        let avioBuf = av_malloc(Self.avioBufferSize)?.assumingMemoryBound(to: UInt8.self)
        guard let avioBuf else { buffer.fail("av_malloc(avio) failed"); avformat_free_context(outCtx); return }
        let opaque = Unmanaged.passUnretained(self).toOpaque()
        let avio = avio_alloc_context(
            avioBuf, Int32(Self.avioBufferSize),
            1,          // write_flag
            opaque,
            nil,        // read_packet: not needed for a write-only muxer
            { (opaque, buf, size) -> Int32 in
                // Write callback: route the muxed bytes to the growing buffer (append at the head, or overwrite
                // an already-produced box-size placeholder on a backpatch). Runs on the remux thread.
                guard let opaque, let buf, size > 0 else { return 0 }
                let me = Unmanaged<VortXMKVRemuxStream>.fromOpaque(opaque).takeUnretainedValue()
                if me.isCancelled { return AVERROR_EXIT_CONST }   // abort muxing on cancel
                return me.avioWrite(buf, Int(size)) ? size : AVERROR_EXIT_CONST
            },
            { (opaque, offset, whence) -> Int64 in
                // Seek callback: makes the AVIO WRITE-seekable so movenc's update_size() can backpatch box-size
                // placeholders (chiefly the init moov) even after they flush out of the AVIO buffer. Never used
                // to re-read or reposition the source. Runs on the remux thread.
                guard let opaque else { return -1 }
                let me = Unmanaged<VortXMKVRemuxStream>.fromOpaque(opaque).takeUnretainedValue()
                return me.avioSeek(offset, whence)
            }
        )
        guard let avio else {
            av_free(avioBuf)
            avformat_free_context(outCtx)
            buffer.fail("avio_alloc_context failed")
            return
        }
        outCtx.pointee.pb = avio
        // We manage the AVIO ourselves, so make sure the muxer never tries to open/close a file for it.
        outCtx.pointee.flags |= AVFMT_FLAG_CUSTOM_IO_CONST

        // Ordered teardown: free the muxer context's streams first (avformat_free_context), then the AVIO
        // context, then its backing buffer. avio_context_free may reallocate ctx->buffer internally, so we
        // read the CURRENT buffer pointer back from the context right before freeing it (never free avioBuf
        // directly, or we risk a double-free / stale-pointer free).
        defer {
            // Detach pb so avformat_free_context does not touch the AVIO (we own it under CUSTOM_IO).
            let pb = outCtx.pointee.pb
            outCtx.pointee.pb = nil
            avformat_free_context(outCtx)
            if let pb {
                // The muxer may have swapped ctx->buffer for a new av_malloc'd block; free the CURRENT one
                // (read it before avio_context_free frees the struct), then the struct. Exactly one free each,
                // in this order, so no double-free of avioBuf.
                let backing = pb.pointee.buffer
                var pbOpt: UnsafeMutablePointer<AVIOContext>? = pb
                avio_context_free(&pbOpt)
                if let backing { av_free(backing) }
            }
        }

        // Inspect BEFORE mapping: read the DV profile and classify audio so an impossible session fails FAST
        // (seconds in, before AVPlayer mounts any video). A fast buffer.fail here is what drives the chrome's
        // seamless AVPlayer -> libmpv demotion; the alternative was a hard AVPlayer error screen mid-remux.
        let nb = Int(inCtx.pointee.nb_streams)
        var mappable = Set<Int>()
        var audioSeen: [String] = []
        var hasDecodableAudio = false
        // Gap A: collect EVERY audio track (not just the first), then pick the best AFTER the scan. A UHD
        // remux commonly orders a stereo or commentary track BEFORE the multichannel bed; picking the first
        // decodable track silently dropped the real (often EAC3-JOC Atmos) audio. Each tuple carries the track's
        // channel count, its stream-copy codec rank, and its language tag (the pick keeps to the source's
        // target language so raising the channel/EAC3 preference can never swap in a same-channel foreign dub).
        // `decodableAudio` = AVPlayer stream-copyable tracks; `transcodableAudio` = FFmpeg-decodable-only tracks
        // that must be transcoded (TrueHD/DTS/... - the b160 lane).
        var decodableAudio: [(index: Int, channels: Int32, rank: Int, lang: String,
                              title: String, atmos: Bool, codecID: UInt32)] = []
        var transcodableAudio: [(index: Int, channels: Int32, lang: String,
                                 title: String, codecID: UInt32)] = []
        // The audio track AVPlayer canNOT decode but the bundled FFmpeg CAN (TrueHD/MLP/DTS/Opus/Vorbis/PCM...,
        // a generic decoder check, no allowlist). Used ONLY when the scan finds no stream-copyable track:
        // stream-copy always beats a transcode. Chosen (below) as the highest-channel transcodable track.
        var transcodeAudioIn = -1
        // The base-layer (primary) video track. For DUAL-TRACK Profile 7 (separate BL + EL video streams), the
        // FIRST video stream is the base layer we keep; any later video stream is the enhancement layer, which
        // AVPlayer can't decode and which we DROP (never mapped). Single-track sources have exactly one video
        // stream, so this is a no-op for them. `baseVideoIn` also tells the mux loop which packets to convert.
        var baseVideoIn = -1
        var subtitleTracks: [SubtitleRenditionPolicy.SourceTrack] = []
        var subtitleMetadata: [(index: Int, codec: String, language: String, title: String,
                                forced: Bool, textFormat: SubtitleRenditionPolicy.TextFormat?,
                                isKnownBitmap: Bool)] = []
        for i in 0..<nb {
            guard let inStream = inCtx.pointee.streams[i], let par = inStream.pointee.codecpar else { continue }
            switch par.pointee.codec_type {
            case AVMEDIA_TYPE_VIDEO:
                if baseVideoIn < 0 {
                    baseVideoIn = i
                    info.width = Int(par.pointee.width)
                    info.height = Int(par.pointee.height)
                    info.videoCodec = Self.codecName(par.pointee.codec_id)
                    Self.readDoVi(par, into: &info)
                    mappable.insert(i)   // map ONLY the base-layer video track
                }
                // Additional video streams (a dual-track P7 enhancement layer) are intentionally NOT mapped.
            case AVMEDIA_TYPE_AUDIO:
                audioSeen.append(Self.codecName(par.pointee.codec_id))
                // Collect the track; the single best one is mapped after the scan. Only ONE audio track is ever
                // mapped: a UHD remux can carry 10+ dubs, and mapping several makes the fragmented muxer's
                // delay_moov wait for a first packet from EVERY audio stream before it can write the moov, but
                // frag_keyframe cuts the first fragment at the opening video keyframe before the sparse later
                // tracks deliver one, so the moov write fails ("Cannot write moov before AC3 packets") and the
                // mux aborts. AVPlayer plays one track anyway.
                let audioChannels = par.pointee.ch_layout.nb_channels
                let audioLang = Self.streamLanguage(inStream)
                if Self.avPlayerDecodableAudio.contains(par.pointee.codec_id.rawValue) {
                    // FFmpeg's EAC3 probe sets codecpar.profile to DDP_ATMOS when the bitstream carries the
                    // Dolby Atmos JOC extension; tvOS lights Atmos ONLY from a 5.1-core+JOC E-AC3 track, so
                    // the pick below must prefer this over raw channel count (a 7.1/8ch non-JOC E-AC3 or PCM
                    // track must never shadow the 6ch EAC3-JOC bed).
                    let isAtmosJOC = par.pointee.codec_id == AV_CODEC_ID_EAC3
                        && par.pointee.profile == Self.eac3AtmosProfile
                    decodableAudio.append((i, audioChannels, Self.audioCopyRank(par.pointee.codec_id),
                                           audioLang, Self.streamMetadata(inStream, key: "title"),
                                           isAtmosJOC, par.pointee.codec_id.rawValue))
                } else if avcodec_find_decoder(par.pointee.codec_id) != nil {
                    transcodableAudio.append(
                        (i, audioChannels, audioLang,
                         Self.streamMetadata(inStream, key: "title"),
                         par.pointee.codec_id.rawValue))
                }
            case AVMEDIA_TYPE_SUBTITLE:
                let disposition = inStream.pointee.disposition
                let format = Self.textSubtitleFormat(par.pointee.codec_id)
                let language = Self.streamLanguage(inStream)
                let title = Self.streamMetadata(inStream, key: "title")
                let forced = (disposition & Self.avDispositionForced) != 0
                subtitleMetadata.append(
                    (i, Self.codecName(par.pointee.codec_id), language, title, forced, format,
                     Self.isKnownBitmapSubtitle(par.pointee.codec_id)))
                if Self.subtitleRenditionsEnabled, hlsIndexingEnabled, let format {
                    subtitleTracks.append(SubtitleRenditionPolicy.SourceTrack(
                        index: i,
                        format: format,
                        language: language,
                        title: title,
                        isDefault: (disposition & Self.avDispositionDefault) != 0,
                        isForced: forced))
                }
            default:
                break   // data/attachments are never mapped
            }
        }

        let admittedSubtitleTracks = SubtitleRenditionPolicy.admittedTracks(
            from: subtitleTracks,
            maximumPGSStreams: VortXPGSSubtitleOCR.maximumStreams,
            preferredLanguages: TrackPreferences.current.subtitleLanguages)
        let subtitleRenditions = SubtitleRenditionPolicy.renditions(
            from: admittedSubtitleTracks)
        let admittedPGSSourceIndices = Set(
            admittedSubtitleTracks.filter { $0.format == .pgs }.map(\.index))
        let capacityLimitedPGSSourceIndices = Set(
            subtitleTracks.filter { $0.format == .pgs }.map(\.index))
            .subtracting(admittedPGSSourceIndices)
        if !subtitleRenditions.isEmpty {
            hlsLock.lock()
            _subtitleRenditions = subtitleRenditions
            _subtitleCues = Array(repeating: [], count: subtitleRenditions.count)
            hlsLock.unlock()
            for rendition in subtitleRenditions {
                subtitleCollectors[rendition.sourceIndex] = (rendition.id, rendition.format)
                subtitleCueTruthBySource[rendition.sourceIndex] =
                    SubtitleRenditionPolicy.CueTruthState()
            }
            if subtitleRenditions.contains(where: { $0.format == .pgs }) {
                let ocr = VortXPGSSubtitleOCR(
                    epoch: pgsEpoch,
                    completion: { [weak self] completion in
                        self?.completePGSOCR(completion)
                    })
                hlsLock.lock()
                pgsOCR = ocr
                pgsAcceptingPackets = true
                pgsAcceptingCompletions = true
                hlsLock.unlock()
            }
            DiagnosticsLog.log(
                "dv",
                "subtitles: renditions-ready count=\(subtitleRenditions.count) pgs-capacity-refused=\(capacityLimitedPGSSourceIndices.count)")
        }
        let renditionBySource = Dictionary(
            uniqueKeysWithValues: subtitleRenditions.map {
                ($0.sourceIndex, $0.id)
            })
        let sourceSubtitleTracks = subtitleMetadata.map { metadata in
            let renditionIndex = renditionBySource[metadata.index]
            let pgsCapacityLimited = capacityLimitedPGSSourceIndices.contains(metadata.index)
            let unavailableKind: VortXEngineProtocol.SubtitleUnavailableKind? =
                renditionIndex == nil
                    ? (metadata.isKnownBitmap ? .bitmap : .unsupported)
                    : nil
            return VortXEngineProtocol.SubtitleTrack(
                sourceIndex: metadata.index,
                codec: metadata.codec,
                language: metadata.language,
                title: metadata.title,
                isForced: metadata.forced,
                delivery: renditionIndex == nil ? .bitmapUnavailable : .webVTT,
                renditionIndex: renditionIndex,
                unavailableReason: renditionIndex == nil
                    ? (pgsCapacityLimited
                        ? SubtitleRenditionPolicy.pgsCapacityUnavailableReason
                        : MultiAudioPolicy.unavailableSubtitleReason(
                            codecName: metadata.codec,
                            isKnownBitmap: metadata.isKnownBitmap))
                    : nil,
                unavailableKind: unavailableKind)
        }
        hlsLock.lock()
        _sourceSubtitleTracks = sourceSubtitleTracks
        hlsLock.unlock()
        // The target language each pick keeps to: the language of the FIRST track of its OWN kind in scan order,
        // which is exactly the track the old first-decodable / first-transcodable code played. Keeping to it
        // means the new channel/EAC3 ordering reorders only WITHIN that language and can never swap in a
        // same-channel foreign dub. When the source tags no language the demuxer substitutes ONE default value
        // for every track (matroska -> "eng"), so untagged tracks all match and the pick collapses to pure
        // channel/codec order, exactly as intended.
        let decodableTargetLang = decodableAudio.first?.lang ?? ""
        let transcodeTargetLang = transcodableAudio.first?.lang ?? ""
        let copyablePolicyAudioTracks = MultiAudioPolicy.selectableSourceTracks(from: decodableAudio.map {
            MultiAudioPolicy.AudioTrack(
                index: $0.index,
                codecID: $0.codecID,
                channels: Int($0.channels),
                language: $0.lang,
                title: $0.title,
                sourceProfile30: $0.atmos,
                usesDec3: $0.codecID == AV_CODEC_ID_EAC3.rawValue,
                codecRank: $0.rank)
        })
        let transcodablePolicyAudioTracks = MultiAudioPolicy.selectableSourceTracks(from: transcodableAudio.map {
            MultiAudioPolicy.AudioTrack(
                index: $0.index,
                codecID: $0.codecID,
                channels: Int($0.channels),
                language: $0.lang,
                title: $0.title,
                isStreamCopy: false)
        })
        let policyAudioTracks = MultiAudioPolicy.selectableSourceTracks(
            from: copyablePolicyAudioTracks + transcodablePolicyAudioTracks)
        // Audio pick: keep to the TARGET LANGUAGE first (the original / main-program language), so a
        // higher-channel FOREIGN dub never displaces the original-language track - a Japanese 2.0 original must
        // beat an English 5.1 dub for a sub-watcher, and the remux maps only ONE track so there is no in-player
        // recovery. WITHIN the target language then prefer an EAC3-JOC (Dolby Atmos) track BEFORE raw channel
        // count: tvOS renders Atmos only from a 5.1-core+JOC E-AC3 bed, so a 7.1/8ch non-JOC track (E-AC3 or
        // otherwise) must never shadow the 6ch EAC3-JOC bed. Then the MOST channels, so the real 6-8ch surround
        // bed is never masked by a 1-2ch stereo downmix or commentary ordered ahead of it (the "Atmos plays as
        // stereo" report), then EAC3 (beating AC3, then lossy), then file order.
        var mappedAudioIn = -1
        let requestedAudio = MultiAudioPolicy.initialSourceTrack(
            from: policyAudioTracks,
            requestedSourceIndex: requestedAudioStreamIndex,
            preferredLanguages: preferredAudioLanguages,
            rejectTerms: audioRejectTerms)
        let requestedCopyable = requestedAudio.flatMap { requested in
            decodableAudio.first { $0.index == requested.index }
        }
        let defaultCopyable = decodableAudio.min(by: { a, b in
            let am = a.lang == decodableTargetLang, bm = b.lang == decodableTargetLang
            if am != bm { return am }
            if a.atmos != b.atmos { return a.atmos }
            if a.channels != b.channels { return a.channels > b.channels }
            if a.rank != b.rank { return a.rank < b.rank }
            return a.index < b.index
        })
        if requestedAudio == nil || requestedCopyable != nil,
           let best = requestedCopyable ?? defaultCopyable {
            hasDecodableAudio = true
            mappedAudioIn = best.index
            mappable.insert(best.index)
        }
        let publishedAudioTracks: [VortXEngineProtocol.AudioTrack] = policyAudioTracks.compactMap { track in
            guard let source = inCtx.pointee.streams[track.index],
                  let parameters = source.pointee.codecpar else { return nil }
            let delivery: VortXEngineProtocol.AudioDelivery =
                Self.avPlayerDecodableAudio.contains(parameters.pointee.codec_id.rawValue)
                    ? .streamCopy : .transcode
            return VortXEngineProtocol.AudioTrack(
                sourceIndex: track.index,
                codec: Self.codecName(parameters.pointee.codec_id),
                channels: track.channels,
                language: track.language,
                title: track.title,
                // JOC becomes true only after hlsFinalizeInit parses the selected output's real dec3 box.
                isAtmosJOC: false,
                delivery: delivery)
        }
        // The transcode candidate follows the same target-language-then-highest-channel order (a 5.1 DTS bed in
        // the original language over a 2.0 DTS commentary or a foreign dub), used ONLY when nothing is
        // stream-copyable.
        let requestedTranscodable = requestedAudio.flatMap { requested in
            transcodableAudio.first { $0.index == requested.index }
        }
        let defaultTranscodable = transcodableAudio.min(by: { a, b in
            let am = a.lang == transcodeTargetLang, bm = b.lang == transcodeTargetLang
            if am != bm { return am }
            if a.channels != b.channels { return a.channels > b.channels }
            return a.index < b.index
        })
        if requestedAudio != nil {
            transcodeAudioIn = requestedTranscodable?.index ?? -1
        } else if !hasDecodableAudio {
            transcodeAudioIn = defaultTranscodable?.index ?? -1
        }
        // A decode-only picker row deliberately selects the existing bounded transcoder even when another
        // stream-copyable source track exists. The default remains stream-copy-first.
        let transcodeActive = transcodeAudioIn >= 0
        if transcodeActive { mappable.insert(transcodeAudioIn) }
        hlsLock.lock()
        _sourceAudioTracks = publishedAudioTracks
        _sourceProfile30AudioIndices = Set(
            copyablePolicyAudioTracks.lazy.filter { $0.sourceProfile30 }.map(\.index))
        _selectedSourceAudioIndex = mappedAudioIn >= 0
            ? mappedAudioIn : (transcodeActive ? transcodeAudioIn : nil)
        hlsLock.unlock()

        // Initial playback publishes only the selected in-band primary. Keep every source row above so a
        // picker choice can remount that source as the new primary without an eager alternate producer.
        let alternateAudioTracks: [MultiAudioPolicy.AudioTrack] = []
        let alternateAudioIn = -1
        var transcodeAudioName = "none"
        if transcodeActive, let s = inCtx.pointee.streams[transcodeAudioIn], let p = s.pointee.codecpar {
            transcodeAudioName = Self.codecName(p.pointee.codec_id)
        }
        // The exact stream-copied audio track + its channel count + its codec profile (the JOC/Atmos proof),
        // so an on-device probe log reveals whether the multichannel EAC3-JOC bed (not a stereo dub, not a
        // non-JOC track) is what actually reached AVPlayer.
        var mappedAudioName = "none"
        if hasDecodableAudio, mappedAudioIn >= 0, let s = inCtx.pointee.streams[mappedAudioIn], let p = s.pointee.codecpar {
            let profile = p.pointee.profile
            let joc = p.pointee.codec_id == AV_CODEC_ID_EAC3 && profile == Self.eac3AtmosProfile
            mappedAudioName = "\(Self.codecName(p.pointee.codec_id))/\(p.pointee.ch_layout.nb_channels)ch profile=\(profile) joc=\(joc)"
            // Publish the in-band primary's labeling metadata for the master's URI-less EXT-X-MEDIA row
            // (see MultiAudioPolicy.inBandPrimaryTag). Written once, before any master can serve.
            let primaryLabel = (languageRaw: Self.streamLanguage(s),
                                title: Self.streamMetadata(s, key: "title"),
                                channels: Int(p.pointee.ch_layout.nb_channels),
                                usesDec3: p.pointee.codec_id == AV_CODEC_ID_EAC3,
                                sourceProfile30: joc,
                                isStreamCopy: true)
            hlsLock.lock()
            _primaryAudioLabel = primaryLabel
            hlsLock.unlock()
            // Arm the one-time dec3 verification scan for a stream-copied E-AC3 track: the produced init
            // segment's dec3 box must carry the JOC extension for tvOS to light Atmos, and the log proves in
            // one diagnostics export whether the muxer wrote it (see scanForDec3). Message-only, fail-soft.
            if p.pointee.codec_id == AV_CODEC_ID_EAC3 { dec3ScanDone = false }
        }
        // [dv] classify probe: one greppable line of what the source actually carries (DV profile, dims, and
        // the audio codecs seen / whether any is AVPlayer-decodable). This is the line that explains WHY a DV
        // source did or did not stay on the true-DV AVPlayer lane. Gated, so free in shipping builds.
        VXProbe.log("dv", "remux classify \(info.width)x\(info.height) dvProfile=\(info.dvProfile) blCompat=\(info.dvBLCompatId) audio=[\(audioSeen.joined(separator: ","))] decodableAudio=\(hasDecodableAudio) mappedAudio=\(mappedAudioName) transcodeAudio=\(transcodeAudioName)")

        // The forced 'hvc1' sample entry (below) requires the HEVC parameter sets (VPS/SPS/PPS) OUT-OF-BAND
        // in the sample entry's hvcC box. Validate the base track's extradata NOW, before the packet pre-scan,
        // so a deficient record (WEB-DL-derived MKVs whose CodecPrivate carries EMPTY parameter-set arrays, or
        // no usable record at all, with the parameter sets riding in-band instead) can be repaired from the
        // first access unit's in-band parameter sets. Without this, movenc's mov_write_hvcc_tag IGNORES
        // ff_isom_write_hvcc's AVERROR_INVALIDDATA and writes an EMPTY hvcC into an otherwise-valid moov
        // (verified against the shipped libavformat 62); AVPlayer then cannot build a video format description
        // ('hvc1' forbids the in-band parameter-set fallback 'hev1' allows) and fails the mounted item with
        // "Cannot Open", the SLOW demotion. This is why one DV P8 MKV failed post-mount while others played.
        var hvc1Check = Hvc1ExtradataCheck()
        hvc1Check.eligible = true   // non-HEVC / no-video default: the guards below act only on a real HEVC failure
        if baseVideoIn >= 0, let bpar = inCtx.pointee.streams[baseVideoIn]?.pointee.codecpar,
           bpar.pointee.codec_id == AV_CODEC_ID_HEVC {
            hvc1Check = Self.checkHvc1Extradata(bpar)
        }
        let classifiedFrameRate = baseVideoIn >= 0
            ? Self.frameRate(inCtx.pointee.streams[baseVideoIn]) : 0
        if hlsIndexingEnabled,
           DVPlaybackPolicy.canPublishEarlyDisplayIntent(
               requiresDolbyVision: mode == .dolbyVision,
               dolbyVisionProfile: info.dvProfile,
               width: info.width,
               height: info.height,
               frameRate: classifiedFrameRate,
               hasBaseVideo: baseVideoIn >= 0,
               hvc1ExtradataReady: hvc1Check.eligible,
               hasStreamCopyAudio: hasDecodableAudio
            ) {
            let intent = HLSDisplayIntent(
                fps: classifiedFrameRate,
                width: info.width,
                height: info.height)
            publishDisplayIntentIfAbsent(intent, phase: "display-intent-classified")
        }
        // In-band VPS/SPS/PPS harvested from the first base-video access unit (raw NALs), used to REBUILD the
        // output hvcC when the source's CodecPrivate carries empty parameter-set arrays. nil = not needed,
        // or nothing usable was found (the stream setup then fails fast, BEFORE write_header).
        var hvc1Harvest: (nals: [(type: UInt8, bytes: [UInt8])], vps: Int, sps: Int, pps: Int)? = nil

        // RESUME ORIGIN: seek the INPUT once, after container metadata/stream classification and before the
        // packet pre-scan or any output byte. The request is bounded and converted by executable policy before
        // crossing into Int64. A source that cannot seek simply keeps the ordinary beginning-of-title path.
        if let target = RemuxResumePolicy.seekTimestampMicroseconds(
            resumeSeconds: requestedOriginSeconds) {
            let seekable = inCtx.pointee.pb.map { $0.pointee.seekable != 0 } ?? false
            if !seekable {
                VXProbe.log(
                    "dv",
                    "resume: source is not seekable, refusing zero restart (asked \(Int(requestedOriginSeconds))s)")
                buffer.fail(
                    "resume input is not seekable at \(Int(requestedOriginSeconds)) seconds")
                return
            } else {
                // stream_index -1 makes min/target/max AV_TIME_BASE timestamps. BACKWARD lands at or before
                // the request so the first produced base-video packet is independently decodable.
                let resumeTelemetryEnabled = VXProbe.enabled
                let primaryBefore = resumeTelemetryEnabled
                    ? Self.resumeSeekSnapshot(
                        context: inCtx,
                        baseVideoStreamIndex: baseVideoIn,
                        targetUsec: target)
                    : nil
                if let primaryBefore {
                    VXProbe.log(
                        "dv",
                        "resume seek telemetry phase=range-before \(primaryBefore.logFields)")
                }
                let primaryResult = avformat_seek_file(
                    inCtx, -1, Int64.min, target, target, Self.avseekFlagBackward)
                let primaryAfter = resumeTelemetryEnabled
                    ? Self.resumeSeekSnapshot(
                        context: inCtx,
                        baseVideoStreamIndex: baseVideoIn,
                        targetUsec: target)
                    : nil
                if let primaryBefore, let primaryAfter {
                    VXProbe.log(
                        "dv",
                        "resume seek telemetry phase=range-after rc=\(primaryResult) "
                            + "indexDelta=\(primaryAfter.indexCount - primaryBefore.indexCount) "
                            + "coverageChanged=\(primaryAfter.coverageChanged(from: primaryBefore) ? 1 : 0) "
                            + primaryAfter.logFields)
                }
                var fallbackResult: Int32?
                if primaryResult < 0 {
                    // Some Matroska/HTTP demuxers reject avformat_seek_file's exact min/target/max window while
                    // still supporting the simpler keyframe seek. Flush the failed attempt's buffered parser
                    // state before the one fallback so a successful resume cannot inherit stale packets.
                    avformat_flush(inCtx)
                    let fallbackBefore = resumeTelemetryEnabled
                        ? Self.resumeSeekSnapshot(
                            context: inCtx,
                            baseVideoStreamIndex: baseVideoIn,
                            targetUsec: target)
                        : nil
                    if let fallbackBefore {
                        VXProbe.log(
                            "dv",
                            "resume seek telemetry phase=keyframe-before \(fallbackBefore.logFields)")
                    }
                    fallbackResult = av_seek_frame(
                        inCtx, -1, target, Self.avseekFlagBackward)
                    let fallbackAfter = resumeTelemetryEnabled
                        ? Self.resumeSeekSnapshot(
                            context: inCtx,
                            baseVideoStreamIndex: baseVideoIn,
                            targetUsec: target)
                        : nil
                    if let fallbackBefore, let fallbackAfter {
                        VXProbe.log(
                            "dv",
                            "resume seek telemetry phase=keyframe-after rc=\(fallbackResult ?? Int32.min) "
                                + "indexDelta=\(fallbackAfter.indexCount - fallbackBefore.indexCount) "
                                + "coverageChanged=\(fallbackAfter.coverageChanged(from: fallbackBefore) ? 1 : 0) "
                                + fallbackAfter.logFields)
                    }
                }
                switch RemuxResumePolicy.inputSeekOutcome(
                    seekable: true,
                    primaryResult: primaryResult,
                    fallbackResult: fallbackResult
                ) {
                case .primary:
                    originSeekApplied = true
                    VXProbe.log(
                        "dv",
                        "resume: input range seek requested \(Int(requestedOriginSeconds))s "
                            + "(awaiting base-video origin)")
                case .fallback:
                    originSeekApplied = true
                    VXProbe.log(
                        "dv",
                        "resume: input range seek rc=\(primaryResult), keyframe fallback accepted "
                            + "\(Int(requestedOriginSeconds))s (awaiting base-video origin)")
                case .unavailable:
                    let fallback = fallbackResult.map { String($0) } ?? "not-attempted"
                    VXProbe.log(
                        "dv",
                        "resume: both input seeks failed primary=\(primaryResult) fallback=\(fallback)"
                            + (primaryResult == Self.avErrorExit || fallbackResult == Self.avErrorExit
                               ? " (AVERROR_EXIT: OUR interrupt callback fired, i.e. this session was being"
                                 + " cancelled or torn down. Not a source limitation.)"
                               : " (source rejected both seeks)")
                            + ", refusing zero restart")
                    buffer.fail(
                        "resume input seek failed at \(Int(requestedOriginSeconds)) seconds "
                            + "(primary \(primaryResult), fallback \(fallback))")
                    return
                }
            }
        }
        // Header, probe and resume-seek reads are done: stop caching (media bytes are never cached) and, when
        // this mount never needed the file tail, warm it in the background so the next far seek finds the Cues.
        if let receipt = openedSourceInput?.finishIndexPhase() {
            VXProbe.log("dv", receipt)
        }

        // A fresh HLS mount still needs a zero-based produced timeline when its container starts at a positive
        // timestamp. This mode does not seek and never changes the published source origin. It only causes the
        // bounded pre-scan to derive one base-video shift shared by every mapped packet.
        freshTimelineRebaseActive =
            hlsIndexingEnabled && requestedOriginSeconds == 0 && baseVideoIn >= 0

        // Profile 5 / 8.x are single-layer and stream-copy straight through (pure re-wrap, RPU untouched).
        // Profile 7 (BL+EL, ~every UHD-BluRay DV rip) has no VideoToolbox dual-layer decode, so we CONVERT its
        // RPU to Profile 8.1 and drop the EL (see the mux loop). A stream with no DOVI config (the filename
        // label lied) still gains nothing from AVPlayer and fails fast to the libmpv tone-map.
        // The matroska demuxer only surfaces a DOVI config from a container dvcC/dvvC BlockAdditionMapping. A
        // source that labels DV solely via IN-BAND HEVC RPU NALs (UNSPEC62) leaves dvProfile at -1 above, and
        // real Stremio (mpv, which reads the in-band RPU) still shows DV. When the container gave no profile,
        // probe the bitstream: read a bounded run of packets into a small buffer (NO av_seek - the debrid HTTP
        // AVIO is not reliably byte-seekable) and read the profile from the FIRST base-video packet's RPU. Those
        // packets are DRAINED into the mux loop below (in order) so nothing is re-read and no rewind is needed;
        // a function-scope defer frees any packet the mux loop never got to (early return / non-DV fall-through).
        var prebuffered: [UnsafeMutablePointer<AVPacket>] = []
        defer { for p in prebuffered { var pp: UnsafeMutablePointer<AVPacket>? = p; av_packet_free(&pp) } }
        // Root-cause report section 3: the classified pre-scan read failure (nil when the scan simply
        // exhausted its bound without a hard read error - the "malformed" bucket, which still falls through
        // to the existing generic message + libmpv demote below, now with more evidence attached). Hoisted
        // above the pre-scan's own `if` so the post-scan fallback below (well outside that block's scope) can
        // still see it.
        var firstReadFailure: RemuxFirstPacketFailure?
        var firstReadFailureMessage: String?
        // The pre-scan also runs when the base track's extradata cannot yield a valid hvcC (not only when the
        // DV profile is unknown): the SAME first access unit that would carry an in-band RPU also carries the
        // in-band VPS/SPS/PPS a parameter-sets-in-band stream repeats ahead of its IDR slice, so one bounded,
        // seek-free read serves both needs. Files whose extradata is already hvc1-ready skip this exactly as
        // before, so nothing that opens today reads a single extra packet.
        // #147: in `.plain` mode the DV half of the pre-scan is meaningless (no DV requirement), so the scan
        // runs ONLY for the HEVC extradata repair (`!hvc1Check.eligible`); an H.264 or clean-extradata HEVC
        // plain source reads zero extra packets. `.dolbyVision` mode keeps the exact original condition.
        if baseVideoIn >= 0,
           timelineRebaseRequired || (mode == .dolbyVision && info.dvProfile < 0) || !hvc1Check.eligible {
            let scanNalLen = Self.hevcNalLengthSize(inCtx.pointee.streams[baseVideoIn]?.pointee.codecpar)
            let maxScan = RemuxTimelineOriginPolicy.preScanPacketLimit
            var scanned = 0
            var mappedBaseScanned = 0
            var prescanDTS: Int64?
            // Bounded reopen budget for a timeout/transient-IO read failure (root-cause report section 3):
            // retrying the SAME already-open AVIOContext IS the reopen, because the reconnect flags already
            // set on this input (see the live mid-stream read loop's retry comment below) re-establish the
            // connection transparently. `firstReadFailure`/`firstReadFailureMessage` are the OUTER, function-
            // scope variables declared above the pre-scan; this loop only writes them.
            var readRetriesUsed = 0
            while scanned < maxScan, !isCancelled {
                guard let p = av_packet_alloc() else { break }
                let readRC = av_read_frame(inCtx, p)
                if readRC < 0 {
                    // Preserve the exact failure evidence the old `if av_read_frame(...) < 0 { ...; break }`
                    // discarded: the rc itself, whether the input's AVIOContext is at genuine EOF, and its
                    // sticky I/O error code, all sampled BEFORE the packet is freed and before any retry can
                    // overwrite them.
                    let pb = inCtx.pointee.pb
                    let avioEOF = pb.map { avio_feof($0) != 0 } ?? false
                    let avioError = pb?.pointee.error ?? 0
                    let classification = RemuxFirstPacketFailure.classify(
                        readResult: readRC, avioEOF: avioEOF, avioError: avioError, isCancelled: isCancelled)
                    var pp: UnsafeMutablePointer<AVPacket>? = p
                    av_packet_free(&pp)
                    if classification.deservesOneBoundedRetry,
                       readRetriesUsed < RemuxFirstPacketFailure.maxPreScanReadRetries {
                        readRetriesUsed += 1
                        DiagnosticsLog.log(
                            "dv",
                            "pre-scan read failed rc=\(readRC) avioEOF=\(avioEOF) avioError=\(avioError) "
                                + "scanned=\(scanned)/\(maxScan) mappedBase=\(mappedBaseScanned) -> "
                                + "bounded retry \(readRetriesUsed)/\(RemuxFirstPacketFailure.maxPreScanReadRetries)")
                        continue
                    }
                    firstReadFailure = classification
                    firstReadFailureMessage = classification.failureMessage(
                        isResume: originSeekApplied,
                        evidence: "scanned=\(scanned)/\(maxScan) mappedBase=\(mappedBaseScanned) "
                            + "rc=\(readRC) avioEOF=\(avioEOF) avioError=\(avioError)")
                    break
                }
                scanned += 1
                prebuffered.append(p)
                if Int(p.pointee.stream_index) == baseVideoIn {
                    let isMappedBasePacket = mappable.contains(baseVideoIn)
                    if isMappedBasePacket {
                        mappedBaseScanned += 1
                        if p.pointee.dts != AV_NOPTS_VALUE_CONST {
                            prescanDTS = p.pointee.dts
                        }
                    }
                    if let baseStream = inCtx.pointee.streams[baseVideoIn] {
                        establishTimelineShift(
                            from: p,
                            timeBase: baseStream.pointee.time_base,
                            packetStreamIndex: baseVideoIn,
                            baseVideoStreamIndex: baseVideoIn,
                            isMapped: isMappedBasePacket)
                    }
                    if mode == .dolbyVision, info.dvProfile < 0 {
                        let prof = Self.inBandDoViProfile(p, nalLengthSize: scanNalLen)
                        if prof >= 0 {
                            info.dvProfile = prof
                            VXProbe.log("dv", "in-band RPU detected dvProfile=\(prof) (no container DOVI config)")
                        }
                    }
                    // Extradata repair harvest: collect the access unit's raw VPS/SPS/PPS NALs so the stream
                    // setup below can rebuild the output hvcC's parameter-set arrays in place. NOT Annex-B
                    // extradata (the b164 shape): movenc treats Annex-B extradata as proof the BITSTREAM is
                    // Annex-B too and runs ff_hevc_annexb2mp4 over every already-length-prefixed packet
                    // (movenc.c:6851-6861), which would corrupt every sample. A failed walk just leaves the
                    // harvest nil; the setup loop then fails fast BEFORE write_header rather than mux a moov
                    // AVPlayer cannot open.
                    if !hvc1Check.eligible, hvc1Harvest == nil {
                        hvc1Harvest = Self.harvestParameterSets(p, nalLengthSize: scanNalLen)
                    }
                    // A timestamp-less first base packet cannot establish either the fresh or resume shift.
                    // Keep buffering until a real DTS arrives, bounded by maxScan like the DV/hvc1 probe.
                    let headerTimelineReady = hvc1Check.eligible || (
                        mappedBaseScanned >= RemuxTimelineOriginPolicy.headerRepairLookahead(
                            videoDelay: Int(inCtx.pointee.streams[baseVideoIn]?.pointee.codecpar.pointee.video_delay ?? 0))
                        && p.pointee.dts != AV_NOPTS_VALUE_CONST)
                    if headerTimelineReady, RemuxTimelineOriginPolicy.shouldStopAfterMappedBasePacket(
                        isMappedBasePacket: isMappedBasePacket,
                        timelineRebaseRequired: timelineRebaseRequired,
                        originLatched: originShiftLatched) {
                        break
                    }
                }
            }
            let mode: RemuxTimelineOriginPolicy.Mode = originSeekApplied ? .resume : .fresh
            let basis = RemuxTimelineOriginPolicy.originBasis(
                dts: prescanDTS,
                ptsFallback: originPtsFallbackUsec)
            let knownShiftUsec: Int64? = originShiftLatched
                ? originShiftUsec
                : (basis == .ptsFallback ? originPtsFallbackUsec : nil)
            let knownShiftSeconds = knownShiftUsec.map { Double($0) / Double(Self.avTimeBase) }
            let receipt = RemuxTimelineOriginPolicy.PrescanOutcome(
                mode: mode,
                scanned: scanned,
                mappedBase: mappedBaseScanned,
                basis: basis,
                exhausted: scanned >= maxScan,
                achievedShiftSeconds: knownShiftSeconds)
            DiagnosticsLog.log("dv", receipt.receipt)
        }
        if let mismatch = DVPlaybackPolicy.sourceCapabilityMismatch(
            requiresDolbyVision: mode == .dolbyVision,
            width: info.width,
            height: info.height,
            dolbyVisionProfile: info.dvProfile,
            audioTrackCount: audioSeen.count
        ) {
            VXProbe.log("dv", "HDR10 FALLBACK: \(mismatch)")
            buffer.fail(mismatch)
            return
        }
        if !latchTimelineShiftFromFallbackIfNeeded() {
            // Root-cause report section 3: route through the classified pre-scan read failure when one exists,
            // instead of always collapsing to the one generic string. `firstReadFailure` is nil exactly for
            // the "malformed" bucket - the scan exhausted its bound (or found no mapped base packet) WITHOUT a
            // hard read error - which still falls through to the original generic message below and still
            // permits the existing libmpv demote, now carrying more evidence in the same message.
            if let firstReadFailure {
                // cancel() already publishes `buffer.fail("cancelled")` itself the moment it runs, on
                // whichever thread called it; publishing a SECOND, source-blaming failure here would either
                // no-op against that first write or - on the losing side of the race - be the one message a
                // reader sees, wrongly blaming the source for our own teardown. Silent return either way.
                guard !firstReadFailure.isCancellation else { return }
                buffer.fail(firstReadFailureMessage ?? (originSeekApplied
                    ? "resume input seek produced no timestamped base-video packet"
                    : "fresh input produced no timestamped base-video packet"))
                return
            }
            buffer.fail(originSeekApplied
                ? "resume input seek produced no timestamped base-video packet"
                : "fresh input produced no timestamped base-video packet")
            return
        }
        // Missing startup DTS also occurs on a FRESH empty-hvcC source: the first provisional DTS is zero,
        // followed by missing timestamps as the in-band SPS reveals B-frame ordering. Repair the entire
        // leading prefix (including that provisional zero), anchored to the first DTS after the gap. Otherwise
        // movenc synthesizes later DTS from PTS and rejects the next real DTS as non-monotonic (-22).
        // Ordinary headers and established mid-stream timestamps are never rewritten.
        if (originSeekApplied || !hvc1Check.eligible), originShiftLatched, baseVideoIn >= 0,
           let baseStream = inCtx.pointee.streams[baseVideoIn] {
            let videoPackets = prebuffered.filter { Int($0.pointee.stream_index) == baseVideoIn }
            let timestamps = videoPackets.map { $0.pointee.dts == AV_NOPTS_VALUE_CONST ? nil : $0.pointee.dts }
            if !hvc1Check.eligible, timestamps.contains(nil),
               RemuxTimelineOriginPolicy.leadingDTSAnchor(timestamps) == nil {
                buffer.fail("HEVC startup decode timestamps lacked a bounded leading-gap anchor")
                return
            }
            if let anchor = RemuxTimelineOriginPolicy.leadingDTSAnchor(timestamps) {
                let firstRealDts = videoPackets[anchor].pointee.dts
                let tb = baseStream.pointee.time_base
                let rate = av_guess_frame_rate(inCtx, baseStream, nil)
                guard rate.num > 0, rate.den > 0, tb.num > 0, tb.den > 0 else {
                    buffer.fail("startup decode timestamps missing and frame duration unavailable")
                    return
                }
                let frameTimeBase = AVRational(num: rate.den, den: rate.num)
                for index in 0..<anchor {
                    let packet = videoPackets[index]
                    let repaired = firstRealDts - av_rescale_q(Int64(anchor - index), frameTimeBase, tb)
                    guard packet.pointee.pts == AV_NOPTS_VALUE_CONST || repaired <= packet.pointee.pts else {
                        buffer.fail("startup decode timestamp repair would exceed presentation timestamp")
                        return
                    }
                    packet.pointee.dts = repaired
                }
                latchTimelineShift(
                    timestamp: videoPackets[0].pointee.dts,
                    timeBase: tb,
                    basis: "dts-ramp floor k=\(anchor)")
            }
        }

        if originSeekApplied {
            let achievedOriginSeconds = Double(originShiftUsec) / Double(Self.avTimeBase)
            if !RemuxResumePolicy.inputSeekLandingIsUsable(
                requestedSourceSeconds: requestedOriginSeconds,
                achievedOriginSeconds: achievedOriginSeconds
            ) {
                let requested = String(format: "%.3f", requestedOriginSeconds)
                let achieved = String(format: "%.3f", achievedOriginSeconds)
                VXProbe.log(
                    "dv",
                    "resume: input seek landed at \(achieved)s for \(requested)s request; refusing incorrect restart")
                buffer.fail(
                    "resume input seek landed at \(achieved) seconds for requested \(requested) seconds")
                return
            }
        }

        let convertP7 = (mode == .dolbyVision && info.dvProfile == 7)
        if mode == .dolbyVision {
            guard info.dvProfile == 5 || info.dvProfile == 8 || convertP7 else {
                // [dv] the DV source is not an AVPlayer-decodable profile -> fail fast so the chrome demotes to
                // libmpv HDR10. Logs the exact reason (no DOVI config vs an undecodable profile like 4/9).
                VXProbe.log("dv", "HDR10 FALLBACK: dvProfile=\(info.dvProfile) not AVPlayer-decodable")
                buffer.fail(info.dvProfile < 0
                    ? "source has no Dolby Vision configuration (label mismatch)"
                    : "Dolby Vision profile \(info.dvProfile) is not AVPlayer-decodable")
                return
            }
            // Reject an obviously-malformed base video track up front so the conversion path has a valid stream to
            // work on and a bad source still fails soft to the libmpv demotion rather than mid-loop.
            if convertP7, baseVideoIn < 0 {
                buffer.fail("Dolby Vision profile 7 source has no base-layer video track")
                return
            }
        } else {
            // PLAIN lane (#147): no DV requirement. Gate the VIDEO codec instead: only H.264 and HEVC are
            // stream-copyable into an fMP4 AVPlayer decodes (the lane exists to keep a plain MKV on AVPlayer
            // for PiP). Anything else (VP8/VP9/AV1/MPEG-4/...) fails fast into the SAME fail-soft demote the
            // DV guards use, so libmpv (which decodes everything) still plays it exactly as today.
            var plainVideoID = AV_CODEC_ID_NONE
            if baseVideoIn >= 0, let vpar = inCtx.pointee.streams[baseVideoIn]?.pointee.codecpar {
                plainVideoID = vpar.pointee.codec_id
            }
            guard plainVideoID == AV_CODEC_ID_H264 || plainVideoID == AV_CODEC_ID_HEVC else {
                VXProbe.log("dv", "PLAIN REMUX FALLBACK: video codec \(info.videoCodec) is not AVPlayer stream-copyable")
                buffer.fail("video codec \(info.videoCodec) is not AVPlayer-decodable (plain remux)")
                return
            }
        }
        // AVPlayer cannot decode TrueHD/DTS, but a TrueHD/DTS-only source no longer fails here: its one audio
        // track is transcoded in-flight (see `transcodeActive`), which was the DOMINANT real-world reason a
        // premium 4K DV remux tone-mapped to HDR10. Only a source with NO decodable and NO transcodable audio
        // (or none at all) still fails fast so the chrome demotes to libmpv, which decodes everything.
        guard hasDecodableAudio || transcodeActive else {
            VXProbe.log("dv", "HDR10 FALLBACK: no AVPlayer-decodable or transcodable audio, source=[\(audioSeen.joined(separator: ","))]")
            buffer.fail("no AVPlayer-decodable audio track (source audio: \(audioSeen.joined(separator: ",")))")
            return
        }
        logStartupPhase("source-preflight")
        var streamMap = [Int](repeating: -1, count: nb)
        var outIndex: Int32 = 0
        var baseVideoOut = -1        // output index of the base-layer video track (packets to convert)
        // The one-track audio transcoder (TrueHD/DTS/... -> EAC3-or-AAC), created in the setup loop below when
        // `transcodeActive`. Owns its decoder/encoder/resampler; its deinit cleans up on every exit path.
        var transcoder: VortXAudioTranscoder? = nil
        for i in 0..<nb where mappable.contains(i) {
            guard let inStream = inCtx.pointee.streams[i] else { continue }
            let par = inStream.pointee.codecpar
            guard let outStream = avformat_new_stream(outCtx, nil) else { VXProbe.log("dv", "HDR10 FALLBACK: avformat_new_stream returned nil (inStream=\(i))"); buffer.fail("avformat_new_stream returned nil"); return }
            if transcodeActive, i == transcodeAudioIn {
                // Transcode track: the transcoder stamps outStream.codecpar (incl. a real frame_size, so the
                // frame_size fixup below is bypassed) INSTEAD of avcodec_parameters_copy. Fail-soft: a source
                // whose decoder/encoder cannot open demotes to libmpv exactly like the old no-audio bail.
                guard let par,
                      let t = VortXAudioTranscoder(sourcePar: par, outStream: outStream,
                                                   sourceTimeBase: inStream.pointee.time_base,
                                                   globalHeader: true) else {
                    VXProbe.log("dv", "HDR10 FALLBACK: audio transcode init failed (inStream=\(i), codec=\(transcodeAudioName))")
                    buffer.fail("audio transcode init failed (source audio: \(audioSeen.joined(separator: ",")))")
                    return
                }
                transcoder = t
                let outputParameters = outStream.pointee.codecpar.pointee
                publishSelectedAudioOutputCodec(
                    sourceIndex: i,
                    outputCodecID: outputParameters.codec_id,
                    outputChannels: Int(outputParameters.ch_layout.nb_channels))
                let primaryLabel = (
                    languageRaw: Self.streamLanguage(inStream),
                    title: Self.streamMetadata(inStream, key: "title"),
                    channels: Int(outputParameters.ch_layout.nb_channels),
                    usesDec3: outputParameters.codec_id == AV_CODEC_ID_EAC3,
                    sourceProfile30: false,
                    isStreamCopy: false)
                hlsLock.lock()
                _primaryAudioLabel = primaryLabel
                hlsLock.unlock()
                // A transcoded E-AC-3 primary may expose its physical channel count only after the produced
                // init segment proves a valid dec3 box. It must never inherit the source's Atmos/JOC label.
                if outputParameters.codec_id == AV_CODEC_ID_EAC3 { dec3ScanDone = false }
                VXProbe.log("dv", "audio transcode armed: \(transcodeAudioName) -> \(t.encoderName) (inStream=\(i))")
                streamMap[i] = Int(outIndex)
                outIndex += 1
                info.mappedStreams += 1
                continue
            }
            let cp = avcodec_parameters_copy(outStream.pointee.codecpar, par)
            if cp < 0 { VXProbe.log("dv", "HDR10 FALLBACK: avcodec_parameters_copy rc=\(cp) (inStream=\(i))"); buffer.fail("avcodec_parameters_copy failed (\(cp))"); return }
            outStream.pointee.codecpar.pointee.codec_tag = 0
            if i == mappedAudioIn {
                publishSelectedAudioOutputCodec(
                    sourceIndex: i,
                    outputCodecID: outStream.pointee.codecpar.pointee.codec_id,
                    outputChannels: Int(outStream.pointee.codecpar.pointee.ch_layout.nb_channels))
            }
            if i == baseVideoIn {
                baseVideoOut = Int(outIndex)
                // A Dolby Vision config box (dvcC/dvvC) demands a sample entry whose parameter sets are
                // OUT-OF-BAND: on an 'hev1' entry (in-band parameter sets) movenc's mov_init rejects it with
                // EINVAL, and the codec_tag=0 above lets the muxer derive 'hev1' for some rips (the convertP7
                // write_header rc=-22). Force the correct entry (MKTAG little-endian): 'dvh1' for the DV-ONLY
                // Profile 5 (per Dolby's ISOBMFF spec + Apple authoring rule 1.10, a P5 stream is not
                // cross-compatible so it takes the DV sample entry), and 'hvc1' for the cross-compatible 8.x
                // profiles so a non-DV decoder can still read the base layer. movenc accepts both tags for HEVC
                // in mp4; the hvcC parameter sets stay out-of-band either way, so the extradata-repair gate
                // below still applies.
                // #147: the forced tag applies ONLY to an HEVC base track (every DV source the profile guard
                // admits, 5/7/8, is HEVC-based by spec, so `.dolbyVision` behavior is unchanged). A plain-lane
                // H.264 track keeps codec_tag 0 so movenc derives the standard 'avc1' sample entry from its
                // avcC extradata (H.264 MKVs carry the parameter sets out-of-band in CodecPrivate; a source
                // without them fails write_header into the same fail-soft demote). 'dvh1' additionally
                // requires `.dolbyVision` mode, which is implied today (a plain source has dvProfile -1) and
                // made explicit so the plain lane can never mint a DV sample entry.
                if outStream.pointee.codecpar.pointee.codec_id == AV_CODEC_ID_HEVC {
                    outStream.pointee.codecpar.pointee.codec_tag = (mode == .dolbyVision && info.dvProfile == 5)
                        ? (UInt32(UInt8(ascii: "d")) | UInt32(UInt8(ascii: "v")) << 8
                            | UInt32(UInt8(ascii: "h")) << 16 | UInt32(UInt8(ascii: "1")) << 24)
                        : (UInt32(UInt8(ascii: "h")) | UInt32(UInt8(ascii: "v")) << 8
                            | UInt32(UInt8(ascii: "c")) << 16 | UInt32(UInt8(ascii: "1")) << 24)
                }
                // 'hvc1' is only valid when the hvcC box carries the parameter sets OUT-OF-BAND, and movenc
                // does NOT enforce that: it ignores ff_isom_write_hvcc's error and writes an EMPTY hvcC, a
                // structurally-fine moov AVPlayer then fails with "Cannot Open" AFTER mounting. So when the
                // source extradata cannot produce a valid hvcC (validated in the classify step), REBUILD the
                // hvcC: keep the source record's header bytes (profile/tier/level/lengthSize, which the
                // WEB-DL-derived MKVs this repairs carry correctly even with empty arrays) and graft in the
                // parameter sets harvested from the first access unit. NEVER install Annex-B extradata here:
                // movenc takes Annex-B extradata as proof the bitstream is Annex-B too and would run
                // ff_hevc_annexb2mp4 over the already-length-prefixed packets, corrupting every sample (the
                // b164 latent bug). If no rebuild is possible, fail fast BEFORE write_header, the same
                // fail-soft shape as the no-audio bail above: the chrome demotes to libmpv within the probe
                // window, quickly and cleanly, instead of after a mounted-then-rejected AVPlayer item.
                if !hvc1Check.eligible {
                    if let h = hvc1Harvest,
                       let rebuilt = Self.buildRepairedHvcC(source: outStream.pointee.codecpar, nals: h.nals),
                       Self.installExtradata(outStream.pointee.codecpar, rebuilt) {
                        DiagnosticsLog.log("dv", "hvc1 extradata repaired: hvcC arrays rebuilt from in-band parameter sets vps=\(h.vps) sps=\(h.sps) pps=\(h.pps) hvcC=\(rebuilt.count)B (source extradata \(hvc1Check.form)/\(hvc1Check.size)B vps=\(hvc1Check.vps) sps=\(hvc1Check.sps) pps=\(hvc1Check.pps))")
                    } else {
                        DiagnosticsLog.log("dv", "remux output rejected pre-mux: hvc1 needs out-of-band VPS/SPS/PPS and the source has none usable (extradata \(hvc1Check.form)/\(hvc1Check.size)B vps=\(hvc1Check.vps) sps=\(hvc1Check.sps) pps=\(hvc1Check.pps); in-band harvest empty or not hvcC-rebuildable) -> demoting to libmpv HDR10")
                        VXProbe.log("dv", "HDR10 FALLBACK: hvc1 parameter sets unavailable (extradata \(hvc1Check.form)/\(hvc1Check.size)B vps=\(hvc1Check.vps) sps=\(hvc1Check.sps) pps=\(hvc1Check.pps))")
                        buffer.fail("HEVC parameter sets unavailable for the hvc1 sample entry")
                        return
                    }
                }
                // #147: everything DOVI below is `.dolbyVision`-mode only. The plain lane carries no DOVI
                // record (its classify skipped the RPU probe and admitted non-DV sources), and it must never
                // synthesize one: a dvvC/dvcC box on a non-DV stream would be a lie AVPlayer may reject.
                if mode == .dolbyVision {
                // For a Profile 7 conversion, re-label the OUTPUT DOVI configuration record as Profile 8.1 so
                // FFmpeg's mov muxer writes a Profile-8 `dvvC` box (dv_profile>7 selects dvvC) and AVPlayer
                // engages true DV. The RPU itself is converted per-packet in the mux loop; this makes the
                // container box agree with the converted bitstream. The EL-present flag is cleared in the relabel.
                if convertP7 {
                    Self.sanitizeOutputDoVi(outStream.pointee.codecpar, relabelProfile81: true)
                } else {
                    // P5 / P8 stream-copy lane: sanitize only the structural fields (version, level, el/rpu/bl
                    // present), WITHOUT relabeling the profile/compatibility id and WITHOUT touching
                    // md_compression. The source record used to ride through verbatim here, so a hybrid
                    // dovi_tool-injected rip carrying el_present=1 or dv_level=0 produced a dvvC AVPlayer's
                    // strict open-time parser can refuse; those structural forces are proven no-ops on a
                    // conformant source and corrective on a malformed one. md_compression is left at the source
                    // value because this lane copies the RPU byte-for-byte (rewriting the box to NONE would
                    // desync it from a metadata-compressed bitstream); the common rip is already NONE, so the
                    // box stays byte-identical to today for it.
                    Self.sanitizeOutputDoVi(outStream.pointee.codecpar, relabelProfile81: false)
                }
                // The mov muxer writes the dvcC/dvvC box and the dby1 ftyp brand ONLY from an
                // AV_PKT_DATA_DOVI_CONF record on the output codecpar; it never parses the bitstream RPUs to
                // derive one. A source that signalled Dolby Vision solely through in-band HEVC RPUs (no
                // container dvcC/dvvC) reaches here with no such record, so both sanitize calls above were
                // no-ops: without synthesis the moov ships as plain HEVC and AVPlayer decodes it as HDR10
                // silently. Build the record the muxer needs from the fields already known (converted-to-8.1
                // for a P7 source, else the detected profile). It is built already-conformant, so
                // sanitizeOutputDoVi is NOT re-run over it.
                if !Self.hasDoViSideData(outStream.pointee.codecpar) {
                    guard Self.attachSyntheticDoVi(outStream.pointee.codecpar,
                                             profile: convertP7 ? 8 : info.dvProfile,
                                             width: info.width, height: info.height,
                                             fps: Self.frameRate(inStream)) else {
                        buffer.fail("required Dolby Vision configuration could not be attached")
                        return
                    }
                }
                }   // end mode == .dolbyVision (#147)
            }
            // fMP4 requires each AUDIO track to carry a frame_size; a matroska stream-copy usually leaves it 0,
            // and movenc then rejects write_header with EINVAL ("track N: codec frame size is not set"). This,
            // NOT the DV config box, is the real Profile-7 write_header failure (the source's AC3 tracks all
            // report frame_size 0). Set the codec's known constant when absent so the mov muxer accepts them.
            if outStream.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_AUDIO,
               outStream.pointee.codecpar.pointee.frame_size == 0 {
                switch outStream.pointee.codecpar.pointee.codec_id {
                case AV_CODEC_ID_AAC: outStream.pointee.codecpar.pointee.frame_size = 1024
                case AV_CODEC_ID_MP3: outStream.pointee.codecpar.pointee.frame_size = 1152
                default: outStream.pointee.codecpar.pointee.frame_size = 1536   // AC3/EAC3, and a safe non-zero fallback
                }
            }
            streamMap[i] = Int(outIndex)
            outIndex += 1
            info.mappedStreams += 1
        }
        if info.mappedStreams == 0 { VXProbe.log("dv", "HDR10 FALLBACK: no playable streams mapped"); buffer.fail("no playable streams in source"); return }
        if convertP7, baseVideoOut < 0 { VXProbe.log("dv", "HDR10 FALLBACK: P7 base-layer video not mapped (baseVideoIn=\(baseVideoIn))"); buffer.fail("Dolby Vision profile 7 base-layer video was not mapped"); return }

        // The HEVC NAL length prefix size (1/2/4 bytes) lives in the base track's hvcC extradata; read it once
        // so the per-packet RPU converter can walk the length-prefixed access units. Defaults to 4 (the near
        // universal value) if extradata is missing or malformed.
        let nalLengthSize: Int = convertP7
            ? Self.hevcNalLengthSize(inCtx.pointee.streams[baseVideoIn]?.pointee.codecpar)
            : 4
        guard baseVideoIn >= 0,
              let baseVideoParameters = inCtx.pointee.streams[baseVideoIn]?.pointee.codecpar else {
            buffer.fail("base video parameters unavailable")
            return
        }
        let hlsIDRCodec: VortXVideoIDRClassifier.Codec =
            baseVideoParameters.pointee.codec_id == AV_CODEC_ID_H264 ? .h264 : .hevc
        let hlsPacketFormat = Self.videoPacketFormat(
            baseVideoParameters, codec: hlsIDRCodec)

        // Fragmented MP4 so playback starts before the whole file is muxed, and so it can stream. `faststart`
        // is a no-op for custom-IO (it needs a seekable sink) but harmless; the frag flags are what matter.
        var opts: OpaquePointer? = nil   // AVDictionary*
        defer { av_dict_free(&opts) }
        // delay_moov is REQUIRED here: with empty_moov the muxer would try to write the moov at write_header,
        // but an AC3 audio track's parameters are only known once the first AC3 packet arrives, so movenc
        // rejects write_header with EINVAL ("Cannot write moov atom before AC3 packets. Set the delay_moov flag
        // to fix this."). delay_moov defers the moov to the first fragment, which is exactly what fMP4 wants.
        // Keyframe-triggered fragmentation makes every completed movenc fragment boundary coincide with the
        // packet that can legally open the next HLS segment. The trigger runs only when the incoming key packet
        // reaches movenc and the video track already has a sample, then mov_flush_fragment(force=0) still defers
        // the delayed moov until every mapped track has data. That preserves the AC3/EAC3 parsed-packet runway
        // which issue #134 requires. `min_frag_duration` is only a one-second floor on that key trigger. The
        // production-linked MPVKit 62.12.102 harness executes video-first and audio-first HEVC+AC3 orderings and
        // proves both tracks survive in the delayed init before this option set is accepted.
        let movflagsRc = av_dict_set(&opts, "movflags", VortXHLSMovencPolicy.movflags, 0)
        let minFragDurationRc = av_dict_set(
            &opts, "min_frag_duration", VortXHLSMovencPolicy.minimumFragmentDurationMicroseconds, 0)
        // FLAC-in-mp4 is spec'd (and AVPlayer decodes it) but FFmpeg's mov muxer gates it behind strict
        // experimental; without this a FLAC-audio DV MKV would die at avformat_write_header.
        let strictRc = av_dict_set(&opts, "strict", "experimental", 0)
        // av_dict_set returns <0 on allocation failure and omits the option. Fail into the existing libmpv
        // fallback instead of silently running a muxer with a different fragmentation contract.
        if movflagsRc < 0 || minFragDurationRc < 0 || strictRc < 0 {
            VXProbe.log("dv", "HDR10 FALLBACK: muxer option not applied (movflags rc=\(movflagsRc) min_frag_duration rc=\(minFragDurationRc) strict rc=\(strictRc))")
            buffer.fail("muxer options could not be set (movflags \(movflagsRc), min_frag_duration \(minFragDurationRc), strict \(strictRc))")
            return
        }

        // [dv] one-line dump of exactly what the muxer is about to validate, for EVERY DV lane (it was
        // convertP7-gated once, which left a failing P8 stream-copy with zero visibility into precisely the
        // fields that matter): the base-video sample-entry fourcc (must be hvc1 for a DV config box, NOT
        // hev1), the output dimensions, the DOVI record fields, and the hvcC parameter-set counts from the
        // OUTPUT extradata (post-repair). Disambiguates a codec_tag problem from a record-field problem from
        // an empty-hvcC problem in a single device log export, whether write_header then succeeds or fails.
        // DiagnosticsLog (not the gated probe) so an owner export always carries it.
        if baseVideoOut >= 0, let vpar = outCtx.pointee.streams[baseVideoOut]?.pointee.codecpar {
            let tag = vpar.pointee.codec_tag
            let fourcc = String(bytes: [UInt8(tag & 0xFF), UInt8((tag >> 8) & 0xFF),
                                        UInt8((tag >> 16) & 0xFF), UInt8((tag >> 24) & 0xFF)],
                                encoding: .ascii) ?? "?"
            var prof = -1, maj = -1, lvl = -1, comp = -1, blc = -1, elp = -1
            let n = Int(vpar.pointee.nb_coded_side_data)
            if n > 0, let arr = vpar.pointee.coded_side_data {
                for i in 0..<n where arr[i].type == AV_PKT_DATA_DOVI_CONF {
                    if let d = arr[i].data {
                        d.withMemoryRebound(to: AVDOVIDecoderConfigurationRecord.self, capacity: 1) { r in
                            prof = Int(r.pointee.dv_profile)
                            maj = Int(r.pointee.dv_version_major); lvl = Int(r.pointee.dv_level)
                            comp = Int(r.pointee.dv_md_compression)
                            blc = Int(r.pointee.dv_bl_signal_compatibility_id); elp = Int(r.pointee.el_present_flag)
                        }
                    }
                }
            }
            let ex = Self.checkHvc1Extradata(vpar)
            DiagnosticsLog.log("dv", "pre-write_header video tag=\(fourcc) \(vpar.pointee.width)x\(vpar.pointee.height) dvProfile=\(prof) dvMaj=\(maj) dvLevel=\(lvl) blCompat=\(blc) el=\(elp) mdComp=\(comp) extradata=\(ex.form)/\(ex.size)B vps=\(ex.vps) sps=\(ex.sps) pps=\(ex.pps) hvc1Ready=\(ex.eligible)")
        }

        let wh = avformat_write_header(outCtx, &opts)
        if wh < 0 { VXProbe.log("dv", "HDR10 FALLBACK: avformat_write_header rc=\(wh) (convertP7=\(convertP7); the relabel-8.1 dvvC box or the fMP4 muxer rejected the mapped streams)"); buffer.fail("avformat_write_header failed (\(wh))"); return }
        logStartupPhase("output-header")

        // HLS lane: publish the master-playlist signaling now that the OUTPUT streams are final (post
        // extradata repair + DOVI sanitize/relabel). The local server blocks its master.m3u8 answer on this.
        if hlsIndexingEnabled { hlsBuildSignaling(outCtx: outCtx, inCtx: inCtx, info: info, baseVideoOut: baseVideoOut, baseVideoIn: baseVideoIn) }

        guard let pkt = av_packet_alloc() else { buffer.fail("av_packet_alloc returned nil"); return }
        defer { var p: UnsafeMutablePointer<AVPacket>? = pkt; av_packet_free(&p) }
        var audioAlignment = MultiAudioPolicy.AlignmentState()
        var heldAudioPackets: [Int: UnsafeMutablePointer<AVPacket>] = [:]
        var nextAudioToken = 0
        defer {
            discardHeldAudio(alignment: &audioAlignment, packets: &heldAudioPackets)
        }

        NSLog("[dv-remux-stream] start: %@ %dx%d dvProfile=%d blCompat=%d streams=%d convertP7=%d nalLen=%d",
              info.videoCodec, info.width, info.height, info.dvProfile, info.dvBLCompatId,
              info.mappedStreams, convertP7 ? 1 : 0, nalLengthSize)

        // [dv] tally the P7->8.1 RPU conversion outcome across the whole session and emit ONE greppable summary
        // on every exit (trailer, cancel, or an AVPlayer-rejected write that breaks the loop). This is the line
        // that distinguishes "libdovi converted fine, AVPlayer still refused it" from "libdovi rejected the RPU".
        var rpuStats = RPUConvStats()
        defer {
            if convertP7 {
                VXProbe.log("dv", "P7 RPU convert exit: converted=\(rpuStats.rpuConverted) fellBack=\(rpuStats.rpuFellBack) elNalsDropped=\(rpuStats.elDropped) pktBailed=\(rpuStats.pktBailed) bytes=\(buffer.producedCount)")
            }
        }

        // AVERROR_EOF = FFERRTAG('E','O','F',' ') = -541478725. Distinguish a genuine end-of-stream from a
        // MID-STREAM read failure (a debrid CDN dropping mid-film once the reconnect attempts are exhausted).
        // The old `av_read_frame >= 0` loop condition treated BOTH as EOF and fell through to write_trailer +
        // buffer.finish(), so a truncated stream ended playback cleanly with no error and no AVPlayer -> libmpv
        // demotion. A mid-stream error now fails the buffer so the loader errors the request and the chrome
        // can re-open the link on libmpv.
        // Drain the DV-detection read-ahead packets FIRST, in order, before any live read. Each was
        // av_packet_alloc'd in the pre-scan; the per-iteration defer frees it however this iteration exits, and
        // removeFirst drops it from `prebuffered` so the function-scope defer never double-frees it. This is the
        // seek-free half: the buffered packets are the exact bytes the loop would have read, so muxing them in
        // order reproduces a full stream. Same streamMap / convertP7 / rescale path as the live loop below.
        while !prebuffered.isEmpty, !isCancelled {
            if let starve = hlsInitStarved() { buffer.fail(starve); return }
            let p = prebuffered.removeFirst()
            defer { var pp: UnsafeMutablePointer<AVPacket>? = p; av_packet_free(&pp) }
            let inIdx = Int(p.pointee.stream_index)
            if inIdx >= 0, inIdx < nb, let inputStream = inCtx.pointee.streams[inIdx] {
                rebaseFromTimelineShift(p, timeBase: inputStream.pointee.time_base)
                logFreshPrimaryAudioStartIfNeeded(
                    p,
                    timeBase: inputStream.pointee.time_base,
                    packetStreamIndex: inIdx,
                    primaryAudioStreamIndex: mappedAudioIn)
                observeSubtitleWatermark(packet: p, stream: inputStream)
                if collectSubtitlePacket(packet: p, inputStream: inputStream, inIdx: inIdx) { continue }
                if inIdx == alternateAudioIn {
                    holdAlternateAudioPacket(p, inputStream: inputStream,
                                             tracks: alternateAudioTracks,
                                             primaryIndex: mappedAudioIn,
                                             alignment: &audioAlignment,
                                             packets: &heldAudioPackets,
                                             nextToken: &nextAudioToken)
                    continue
                }
            }
            guard inIdx >= 0, inIdx < nb, streamMap[inIdx] >= 0,
                  let inStream = inCtx.pointee.streams[inIdx],
                  let outStream = outCtx.pointee.streams[streamMap[inIdx]] else { continue }
            let outIdx = streamMap[inIdx]
            // Transcode-track packets go through the transcoder (which decodes, re-encodes, and stamps
            // stream_index + timestamps itself), NEVER the stream-copy rescale below.
            if let transcoder, inIdx == transcodeAudioIn {
                guard transcoder.feed(p, write: { av_interleaved_write_frame(outCtx, $0) }) else {
                    if isCancelled { break }
                    DiagnosticsLog.log("dv", "audio transcode feed FAILED preMoov=\(buffer.producedCount == 0) [prebuffered drain]")
                    buffer.fail("audio transcode failed mid-stream [prebuffered drain]")
                    return
                }
                continue
            }
            if convertP7, outIdx == baseVideoOut {
                guard Self.convertPacketRPUToProfile81(p, nalLengthSize: nalLengthSize, stats: &rpuStats) else {
                    buffer.fail("Profile 7 metadata conversion failed before muxing [prebuffered drain]")
                    return
                }
            }
            // Classify before muxing so alternate audio can partition at the exact video timestamp. Publication
            // happens only after this packet has passed through the one interleaved write API and the post-write
            // drain has made movenc's preceding keyframe fragment complete.
            var hlsStep: HLSVideoStep?
            var audioResource: MultiAudioPolicy.AudioResource?
            if hlsIndexingEnabled, outIdx == baseVideoOut {
                guard let step = hlsVideoStep(
                    pkt: p,
                    timeBase: inStream.pointee.time_base,
                    codec: hlsIDRCodec,
                    packetFormat: hlsPacketFormat) else {
                    buffer.fail("HLS base video boundary classification was unavailable")
                    return
                }
                hlsStep = step
                if let failure = step.failure {
                    buffer.fail(failure)
                    return
                }
                audioResource = drainAlternateAudio(
                    to: step.seconds, boundary: step.boundary,
                    alignment: &audioAlignment, packets: &heldAudioPackets)
            }
            p.pointee.stream_index = Int32(outIdx)
            av_packet_rescale_ts(p, inStream.pointee.time_base, outStream.pointee.time_base)
            p.pointee.pos = -1
            let wf = av_interleaved_write_frame(outCtx, p)
            if wf < 0 {
                if isCancelled { break }
                // Case-A visibility (#76 b166): this abort used to be the ONLY silent death path between
                // write_header and the delayed moov, so ozdek's "Cannot Open ~130ms after write_header" plays
                // carried no clue which stream/rc killed the mux. preMoov=true means AVPlayer got ZERO bytes.
                DiagnosticsLog.log("dv", "av_interleaved_write_frame FAILED rc=\(wf) stream=\(outIdx == baseVideoOut ? "video" : "audio") outIdx=\(outIdx) preMoov=\(buffer.producedCount == 0) [prebuffered drain]")
                buffer.fail("av_interleaved_write_frame failed (\(wf)) [prebuffered drain]")
                return
            }
            if let hlsStep {
                guard hlsApplyVideoStep(
                    outCtx: outCtx, step: hlsStep, audioResource: audioResource) else { return }
            }
        }

        var readRetries = 0
        let maxReadRetries = 4
        // One-shot startup diagnostic (#134): the stalled-mount logs froze with produced at a few KB and NO
        // further remux activity for 15s+, which means av_read_frame itself sat blocked on the source (a
        // sizeless/chunked debrid link going quiet right after the probe read-ahead, rw_timeout x reconnect
        // in play). That input-side stall is otherwise invisible in a device export; log the FIRST live read
        // that takes pathologically long so the next diagnostics export separates "source went quiet"
        // (network) from "muxer wedged" (code) in one line. Keep monotonic timing for every read because a
        // later source-error receipt must never claim a false zero duration after this one-shot log fires.
        var slowReadLogged = false
        // Do not proactively interrupt a quiet read. FFmpeg's HTTP protocol owns stall recovery through
        // rw_timeout + reconnect. Returning AVERROR_EXIT from our callback bypasses that reconnect path and
        // leaves the AVIOContext's error sticky, so only hard cancellation may trip the callback.
        readLoop: while !isCancelled {
            if let starve = hlsInitStarved() { buffer.fail(starve); return }
            let readBegan = ProcessInfo.processInfo.systemUptime
            let rf = av_read_frame(inCtx, pkt)
            let took = ProcessInfo.processInfo.systemUptime - readBegan
            if !slowReadLogged, took > 3.0 {
                slowReadLogged = true
                DiagnosticsLog.log("dv", "live source read stalled \(String(format: "%.1f", took))s (rc=\(rf), produced=\(buffer.producedCount)B)")
            }
            if rf < 0 {
                switch VortXRemuxReadFailurePolicy.classify(
                    readResult: rf,
                    isCancelled: isCancelled
                ) {
                case .endOfFile:
                    break readLoop   // genuine EOF: write the trailer + finish() below
                case .cancelled:
                    break readLoop
                case .unexpectedInterrupt:
                    // AVERROR_EXIT without our cancellation flag is not a retryable CDN error. Retrying the
                    // same poisoned AVIOContext hot-loops the same sticky result and cannot reconnect.
                    buffer.fail("source read interrupted unexpectedly (rc=\(rf))")
                    return
                case .sourceError:
                    break
                }
                // A debrid CDN stall/drop mid-stream (rw_timeout rc=-60, or EIO) returns a non-EOF error. The
                // reconnect flags re-establish the connection, so RETRY the read a few times before giving up,
                // rather than failing on the first stall - libmpv tolerates the same chunked/slow debrid delivery
                // and plays these links fine, which is why DV that classified + wrote its header still stopped
                // early (8 MB, or 0 bytes). A genuinely dead link errors every retry and then demotes to libmpv.
                readRetries += 1
                if readRetries <= maxReadRetries {
                    let backoff = VortXRemuxReadRetryPolicy.backoffSeconds(readRetries: readRetries)
                    let inputBytes = inCtx.pointee.pb.map { $0.pointee.bytes_read }
                    let bytesReceipt = inputBytes.map { String($0) } ?? "unavailable"
                    let contextID = UInt(bitPattern: inCtx)
                    let readElapsed = ProcessInfo.processInfo.systemUptime - readBegan
                    VXProbe.log(
                        "dv",
                        "mid-stream read rc=\(rf) retry=\(readRetries)/\(maxReadRetries) "
                            + "readElapsedMs=\(Int(readElapsed * 1_000)) backoffMs=\(Int(backoff * 1_000)) "
                            + "inputBytes=\(bytesReceipt) "
                            + "context=0x\(String(contextID, radix: 16)) cancelled=\(isCancelled)"
                    )
                    let completedBackoff = VortXRemuxReadRetryPolicy.sleepAbortableSlices(
                        seconds: backoff,
                        isCancelled: { self.isCancelled }
                    )
                    if !completedBackoff {
                        VXProbe.log(
                            "dv",
                            "mid-stream retry cancelled rc=\(rf) retry=\(readRetries)/\(maxReadRetries) "
                                + "context=0x\(String(contextID, radix: 16)) cancelled=\(isCancelled)"
                        )
                        break readLoop
                    }
                    continue
                }
                buffer.fail("source read failed mid-stream (rc=\(rf)) after \(maxReadRetries) retries")
                return
            }
            readRetries = 0   // a successful read resets the streak
            let inIdx = Int(pkt.pointee.stream_index)
            if inIdx >= 0, inIdx < nb, let inputStream = inCtx.pointee.streams[inIdx] {
                rebaseFromTimelineShift(pkt, timeBase: inputStream.pointee.time_base)
                logFreshPrimaryAudioStartIfNeeded(
                    pkt,
                    timeBase: inputStream.pointee.time_base,
                    packetStreamIndex: inIdx,
                    primaryAudioStreamIndex: mappedAudioIn)
                observeSubtitleWatermark(packet: pkt, stream: inputStream)
                if collectSubtitlePacket(packet: pkt, inputStream: inputStream, inIdx: inIdx) {
                    av_packet_unref(pkt)
                    continue
                }
                if inIdx == alternateAudioIn {
                    holdAlternateAudioPacket(pkt, inputStream: inputStream,
                                             tracks: alternateAudioTracks,
                                             primaryIndex: mappedAudioIn,
                                             alignment: &audioAlignment,
                                             packets: &heldAudioPackets,
                                             nextToken: &nextAudioToken)
                    av_packet_unref(pkt)
                    continue
                }
            }
            guard inIdx >= 0, inIdx < nb, streamMap[inIdx] >= 0,
                  let inStream = inCtx.pointee.streams[inIdx],
                  let outStream = outCtx.pointee.streams[streamMap[inIdx]] else {
                av_packet_unref(pkt); continue
            }
            let outIdx = streamMap[inIdx]
            // Transcode-track packets go through the transcoder (which stamps stream_index + timestamps
            // itself), never the stream-copy rescale. Fail-soft: a mid-stream decode/encode/write error fails
            // the buffer for the same AVPlayer -> libmpv demotion as a stream-copy write failure.
            if let transcoder, inIdx == transcodeAudioIn {
                let fed = transcoder.feed(pkt, write: { av_interleaved_write_frame(outCtx, $0) })
                av_packet_unref(pkt)
                if !fed {
                    if isCancelled { break }
                    DiagnosticsLog.log("dv", "audio transcode feed FAILED preMoov=\(buffer.producedCount == 0)")
                    buffer.fail("audio transcode failed mid-stream")
                    return
                }
                continue
            }
            // Profile 7 -> 8.1: rewrite the DV RPU NAL (and drop any in-band EL sublayer NAL) in the base-layer
            // video packets before muxing. Only the base video track is touched; audio and every other packet
            // pass through byte-for-byte. A failed conversion must not mux original P7 metadata under the
            // output's already-published P8.1 configuration. Fail explicitly so recovery retains truthful input.
            if convertP7, outIdx == baseVideoOut {
                guard Self.convertPacketRPUToProfile81(pkt, nalLengthSize: nalLengthSize, stats: &rpuStats) else {
                    av_packet_unref(pkt)
                    buffer.fail("Profile 7 metadata conversion failed before muxing")
                    return
                }
            }
            // Classify before muxing so alternate audio can partition at the exact video timestamp. Publication
            // remains post-write, after movenc has seen this key packet and completed the preceding fragment.
            var hlsStep: HLSVideoStep?
            var audioResource: MultiAudioPolicy.AudioResource?
            if hlsIndexingEnabled, outIdx == baseVideoOut {
                guard let step = hlsVideoStep(
                    pkt: pkt,
                    timeBase: inStream.pointee.time_base,
                    codec: hlsIDRCodec,
                    packetFormat: hlsPacketFormat) else {
                    buffer.fail("HLS base video boundary classification was unavailable")
                    av_packet_unref(pkt)
                    return
                }
                hlsStep = step
                if let failure = step.failure {
                    buffer.fail(failure)
                    av_packet_unref(pkt)
                    return
                }
                audioResource = drainAlternateAudio(
                    to: step.seconds, boundary: step.boundary,
                    alignment: &audioAlignment, packets: &heldAudioPackets)
            }
            pkt.pointee.stream_index = Int32(outIdx)
            av_packet_rescale_ts(pkt, inStream.pointee.time_base, outStream.pointee.time_base)
            pkt.pointee.pos = -1
            let wf = av_interleaved_write_frame(outCtx, pkt)
            if wf < 0 {
                av_packet_unref(pkt)
                if isCancelled { break }     // our write callback returned EXIT; expected on cancel
                // Case-A visibility (#76 b166): the one silent death path between write_header and the delayed
                // moov. preMoov=true means AVPlayer got ZERO bytes when the item then fails "Cannot Open"; the
                // rc + stream name the exact movenc rejection (expected: handle_eac3 on unparseable DDP).
                DiagnosticsLog.log("dv", "av_interleaved_write_frame FAILED rc=\(wf) stream=\(outIdx == baseVideoOut ? "video" : "audio") outIdx=\(outIdx) preMoov=\(buffer.producedCount == 0)")
                buffer.fail("av_interleaved_write_frame failed (\(wf))")
                return
            }
            if let hlsStep {
                guard hlsApplyVideoStep(
                    outCtx: outCtx, step: hlsStep, audioResource: audioResource) else {
                    av_packet_unref(pkt)
                    return
                }
            }
            av_packet_unref(pkt)
        }

        if isCancelled {
            NSLog("[dv-remux-stream] cancelled after %d bytes", buffer.producedCount)
            // buffer already marked failed("cancelled") by cancel(); defers handle libav teardown.
            return
        }

        // EOF: drain the transcoder's decoder/FIFO/encoder tail into the muxer BEFORE the trailer so the last
        // second of audio is not lost. Best-effort (the file already reached EOF; the trailer is still written).
        if let transcoder {
            _ = transcoder.flush(write: { av_interleaved_write_frame(outCtx, $0) })
        }
        var finalEnd: Double?
        if hlsIndexingEnabled {
            switch MultiAudioPolicy.finalizationDecision(observedEnd: hlsVideoEndState.latestEnd) {
            case .close(let observedEnd):
                finalEnd = observedEnd
            case .failUnproven:
                markAlternateAudioFailed(.incompleteCoverage)
                buffer.fail("final video packet end was not observed")
                DiagnosticsLog.log(
                    "dv", "hls EOF left playlist open: final video end lacks packet duration or observed cadence")
                return
            }
        }
        // Resolve every boundary whose fragment can be completed before the trailer. If init is still delayed,
        // retain the FIFO untouched and let the trailer publish the missing bytes before the terminal pass.
        if hlsIndexingEnabled, hlsInitState.mayPublishMedia {
            guard hlsPublishPendingBoundaries(outCtx: outCtx) else { return }
        }
        // Flush the muxer trailer (writes the final fragment metadata), then mark the buffer complete.
        av_write_trailer(outCtx)
        if hlsIndexingEnabled, let finalEnd {
            avio_flush(outCtx.pointee.pb)
            // Trailer output can be the first complete delayed init plus several queued fragments. Consume those
            // parser-proven ranges in FIFO order before assigning the final segment ID or audio interval.
            guard hlsInitState.mayPublishMedia,
                  hlsPublishPendingBoundaries(
                      outCtx: outCtx,
                      allowPostInitDrain: false,
                      incompleteIsTerminal: true),
                  !hlsPendingBoundaries.hasPendingBoundary,
                  let start = hlsSegmentStartSec else {
                buffer.fail("HLS pending boundaries did not settle before final segment publication")
                return
            }
            hlsLock.lock(); let finalID = _hlsSegments.count; hlsLock.unlock()
            let finalAudioResource = finishAlternateAudio(
                id: finalID, start: start, end: finalEnd,
                alignment: &audioAlignment, packets: &heldAudioPackets)
            // Close the final segment after pending IDs and starts have advanced. `finalEnd` is packet/cadence
            // evidence; an unproved tail returned above and deliberately leaves the playlist open.
            guard hlsCloseSegment(
                endSec: finalEnd, audioResource: finalAudioResource) else { return }
            if preparationGate.waitAtClosedSegmentBoundary() == .cancelled { return }
            hlsLock.lock()
            pgsAcceptingPackets = false
            pgsDrainRequestedAtEOF = true
            let subtitleOCR = pgsOCR
            hlsLock.unlock()
            subtitleOCR?.finishAdmissionAndDrain()
            finishHLSAtEOFIfPGSSettled()
        }
        buffer.finish()
        NSLog("[dv-remux-stream] done: %d bytes muxed", buffer.producedCount)
    }

    private func notifyProducerDidUnwind() {
        producerTerminalLock.lock()
        let shouldNotify = producerTerminalState.producerDidUnwind()
        producerTerminalLock.unlock()
        if shouldNotify { onProducerTerminal() }
    }

    // MARK: - Custom AVIO write/seek (the muxer's file emulation; remux-thread only)

    /// AVIO write callback body. Routes `count` muxed bytes to the buffer at the current `avioWriteCursor`:
    /// a forward write at (or beyond) the produced high-water mark APPENDS; a write behind it is movenc
    /// backpatching a box-size placeholder, so it OVERWRITES the already-stored bytes in place. The muxer only
    /// ever seeks back to rewrite a size field it already emitted, so the overwrite target is always within the
    /// produced region (and, before the init is published, always still resident). Cursor advances by `count`,
    /// mirroring the AVIO context's own `pos`. The one-time Atmos (dec3) scan and the HLS init-head walk run on
    /// the forward-append path only, where bytes arrive in order; a backpatch feeds neither (it only corrects a
    /// size field), except that patching the moov's own size finalizes the init segment (hlsNoteBackpatch).
    private func avioWrite(_ buf: UnsafePointer<UInt8>, _ count: Int) -> Bool {
        let cursor = avioWriteCursor
        let head = buffer.producedCount   // produced high-water mark (overwrite never advances it)
        if cursor >= head {
            // Forward write at the head (cursor == head is the only shape movenc produces; a cursor strictly
            // beyond head would require a seek past EOF then a write, which it never does with these movflags).
            buffer.append(buf, count: count)
            scanForDec3(buf, count: count)   // one-time Atmos-signaling verification; no-op once done
            hlsIndexHead(buf, count: count)  // HLS lane: locate the ftyp+moov init segment; no-op once done
        } else {
            // Backpatch: rewrite an already-produced box-size placeholder now that the box length is known.
            let overlap = min(count, head - cursor)
            if buffer.overwrite(at: cursor, bytes: buf, count: overlap) {
                hlsNoteBackpatch(at: cursor, bytes: buf, count: overlap)
            } else if hlsIndexingEnabled, !hlsInitState.scanTerminated {
                // A backpatch below the sliding window BEFORE the init is even published should be impossible
                // (nothing is served or evicted pre-init). If it ever happens the init is likely doomed; surface
                // it once. After the init is published a dropped backpatch is the expected, harmless
                // trailer-time case (an evicted moov/mehd patch movenc ignores anyway), so it stays silent.
                DiagnosticsLog.log("dv", "hls init: box-size backpatch at \(cursor) fell below the window (pre-init eviction?)")
            }
            // A pure size patch never spills past the head; stay total in case a future movflag ever does.
            if count > overlap {
                let tail = buf + overlap
                buffer.append(tail, count: count - overlap)
                scanForDec3(tail, count: count - overlap)
                hlsIndexHead(tail, count: count - overlap)
            }
        }
        avioWriteCursor += count
        return buffer.status().failure == nil
    }

    /// AVIO seek callback body. movenc drives this ONLY to backpatch box-size placeholders (update_size seeks
    /// back to a box start, rewrites its 32-bit size, then seeks forward to resume). We emulate a file cursor:
    /// SEEK_SET/CUR/END move `avioWriteCursor` and the next writes land there (patching produced bytes via
    /// avioWrite's overwrite path, or appending at the head). Returning a valid offset is what sets the context
    /// AVIO_SEEKABLE_NORMAL so update_size actually runs; a nil seek returned EPIPE and shipped a size-0 moov the
    /// instant the moov outgrew the AVIO buffer. AVSEEK_SIZE reports the current produced length. Never touches
    /// the source. Remux-thread only, so `avioWriteCursor` needs no lock.
    private func avioSeek(_ offset: Int64, _ whence: Int32) -> Int64 {
        if (whence & AVSEEK_SIZE_CONST) != 0 {
            return Int64(buffer.producedCount)   // current logical file size (the high-water mark)
        }
        let w = whence & ~AVSEEK_FORCE_CONST
        let target: Int64
        switch w {
        case SEEK_SET_CONST: target = offset
        case SEEK_CUR_CONST: target = Int64(avioWriteCursor) + offset
        case SEEK_END_CONST: target = Int64(buffer.producedCount) + offset
        default: return -1
        }
        guard target >= 0 else { return -1 }
        avioWriteCursor = Int(target)
        return target
    }

    // MARK: - dec3 (E-AC3 / Atmos JOC signaling) verification, message-only and fail-soft

    /// Accumulates the FIRST bytes of muxed output until the `dec3` sample-entry box is found (it rides in
    /// the moov, which movenc writes with the first fragment under delay_moov) or the cap is hit. Touched
    /// only on the remux thread (the AVIO write callback). Armed (dec3ScanDone = false) whenever the produced
    /// primary is E-AC-3, whether stream-copied or transcoded; otherwise the scan never runs. A transcoded
    /// receipt may label physical channels, but the source-track update below still forbids inherited JOC.
    private var dec3ScanBuf: [UInt8] = []
    private var dec3ScanDone = true
    private static let dec3ScanCap = 1 << 20   // the moov lands with the first fragment, well inside 1 MiB

    /// One-time raw scan for the `dec3` box. This breadcrumb logs bytes only; JOC classification is deliberately
    /// deferred to `hlsFinalizeInit`, whose structured parser first proves the complete sample-entry box path and
    /// consumes the entire EC3SpecificBox grammar. A tail-byte heuristic falsely labeled ordinary LFE payloads.
    private func scanForDec3(_ bytes: UnsafePointer<UInt8>, count: Int) {
        guard !dec3ScanDone else { return }
        dec3ScanBuf.append(contentsOf: UnsafeBufferPointer(start: bytes, count: count))
        let needle: [UInt8] = [0x64, 0x65, 0x63, 0x33]   // 'd' 'e' 'c' '3'
        if let pos = Self.firstIndex(of: needle, in: dec3ScanBuf) {
            dec3ScanDone = true
            var detail = "found, payload unreadable"
            if pos >= 4 {
                // The 4 bytes before the fourcc are the big-endian box size (header 8 bytes + payload).
                let size = (Int(dec3ScanBuf[pos - 4]) << 24) | (Int(dec3ScanBuf[pos - 3]) << 16)
                         | (Int(dec3ScanBuf[pos - 2]) << 8) | Int(dec3ScanBuf[pos - 1])
                let payloadStart = pos + 4
                let payloadLen = size - 8
                if payloadLen > 0, payloadLen <= 64, payloadStart + payloadLen <= dec3ScanBuf.count {
                    let payload = Array(dec3ScanBuf[payloadStart..<(payloadStart + payloadLen)])
                    let hex = payload.map { String(format: "%02x", $0) }.joined()
                    detail = "payload=\(hex) classification=deferred-to-structured-init-parser"
                }
            }
            DiagnosticsLog.log("dv", "dec3 box in muxed init segment: \(detail)")
            dec3ScanBuf = []
        } else if dec3ScanBuf.count >= Self.dec3ScanCap {
            dec3ScanDone = true
            DiagnosticsLog.log("dv", "no dec3 box in the first \(Self.dec3ScanCap) muxed bytes (moov landed later than expected)")
            dec3ScanBuf = []
        }
    }

    /// Naive first-occurrence search (the haystack is capped at 1 MiB and scanned at most ~16 times, so
    /// O(n*m) is fine and avoids any stdlib-availability dependency).
    private static func firstIndex(of needle: [UInt8], in haystack: [UInt8]) -> Int? {
        guard haystack.count >= needle.count else { return nil }
        let end = haystack.count - needle.count
        for i in 0...end {
            var match = true
            for j in 0..<needle.count where haystack[i + j] != needle[j] { match = false; break }
            if match { return i }
        }
        return nil
    }

    // MARK: - HLS output indexing (b166; every method no-ops unless `hlsIndexingEnabled`)

    /// Locate the init segment's `moov` box by walking the leading top-level boxes. Runs on the forward-append
    /// path of the AVIO write callback. Once `moov` is located we STOP accumulating and wait for the muxer to
    /// backpatch its 32-bit size (a >AVIO-buffer moov is patched via the seekable AVIO's overwrite path, not in
    /// the AVIO buffer); that patch (`hlsNoteBackpatch`) publishes the init. If the moov already fit the AVIO
    /// buffer it was patched in-buffer before this flush, so a valid size here finalizes immediately. The init
    /// CONTENT is read from the produced buffer, so this walk never has to hold the moov and is size-agnostic.
    /// Fail-soft: a malformed walk gives up (the server never gets an init, the playlist starves, and the start
    /// watchdog demotes to libmpv exactly like any other dead mount).
    private func hlsIndexHead(_ bytes: UnsafePointer<UInt8>, count: Int) {
        guard hlsIndexingEnabled, !hlsInitState.scanTerminated,
              hlsMoovStart == nil, count > 0 else { return }
        hlsHeadBuf.append(contentsOf: UnsafeBufferPointer(start: bytes, count: count))
        var pos = 0
        while pos + 8 <= hlsHeadBuf.count {
            var size = (Int(hlsHeadBuf[pos]) << 24) | (Int(hlsHeadBuf[pos + 1]) << 16)
                     | (Int(hlsHeadBuf[pos + 2]) << 8) | Int(hlsHeadBuf[pos + 3])
            let fourcc = String(bytes: hlsHeadBuf[(pos + 4)...(pos + 7)], encoding: .ascii) ?? "?"
            var headerLen = 8
            if size == 1 {   // ISO-BMFF largesize: real 64-bit size in bytes pos+8..pos+15
                guard pos + 16 <= hlsHeadBuf.count else { return }   // wait for the largesize field
                var big: UInt64 = 0
                for i in 0..<8 { big = (big << 8) | UInt64(hlsHeadBuf[pos + 8 + i]) }
                guard big >= 16, big <= UInt64(Int.max - pos) else {
                    hlsAbortInitScan("malformed largesize \(big) type=\(fourcc)"); return
                }
                size = Int(big)
                headerLen = 16
            }
            if fourcc == "moov" {
                // Located. Remember it and STOP accumulating (guard above short-circuits future calls). The size
                // field is very likely an unpatched 0 placeholder right now; the muxer backpatches it once the
                // whole moov is written, and hlsNoteBackpatch finalizes on that patch. If it is ALREADY valid
                // (the moov fit the AVIO buffer and was patched in-buffer before this flush) finalize now.
                hlsMoovStart = pos
                hlsHeadBuf = []
                if size >= headerLen {
                    hlsFinalizeInit(moovStart: pos, moovSize: size)
                } else {
                    hlsMoovLocatedAt = Date()   // start the init-starve clock (#76): finalize must land soon
                    armInitStarveTimeout()      // #148: wall-clock backstop, fires even if packets go quiet
                    DiagnosticsLog.log("dv", "hls init: moov located at byte \(pos), awaiting size backpatch (placeholder size field=\(size))")
                }
                return
            }
            if fourcc == "moof" || fourcc == "styp" || fourcc == "mdat" {   // fragment data before any moov
                hlsAbortInitScan("\(fourcc) arrived before moov"); return
            }
            guard size >= headerLen else {   // zero/malformed size on a box we must walk PAST: give up
                hlsAbortInitScan("unparseable top-level box size=\(size) type=\(fourcc)"); return
            }
            pos += size   // skip ftyp/free/... ; loop waits for more bytes if the next header is not in yet
        }
        if hlsHeadBuf.count > Self.hlsHeadCap {
            hlsAbortInitScan("no moov header in the first \(Self.hlsHeadCap) bytes")
        }
    }

    /// The muxer backpatched a box-size placeholder (the seekable-AVIO overwrite path, `avioWrite`). If it
    /// patched the TOP-LEVEL moov's size field, the init length is now known, so publish the init segment. A
    /// no-op for every other backpatch (a nested box inside the moov, or a trailer-time patch): only the moov's
    /// own size (the 4 bytes at [hlsMoovStart, +4)) triggers finalization, and it is written in a single wb32.
    private func hlsNoteBackpatch(at offset: Int, bytes: UnsafePointer<UInt8>, count: Int) {
        guard hlsIndexingEnabled, !hlsInitState.scanTerminated,
              let m = hlsMoovStart else { return }
        guard offset <= m, offset + count >= m + 4 else { return }   // must fully cover the moov size field
        let o = m - offset
        let size = (Int(bytes[o]) << 24) | (Int(bytes[o + 1]) << 16) | (Int(bytes[o + 2]) << 8) | Int(bytes[o + 3])
        guard size >= 8 else { return }   // still a placeholder: keep waiting for the real wb32
        hlsFinalizeInit(moovStart: m, moovSize: size)
    }

    /// Publish the init segment (ftyp .. end-of-moov) read back from the produced buffer. One-shot. Nothing is
    /// served until this sets `_hlsInitData`, so the whole init is still resident from offset 0 (no eviction
    /// yet) and `snapshotPrefix` returns it regardless of moov size.
    ///
    /// #143 (-12927 device rejections): the SERVED inits are rewritten copies so each master variant's init
    /// agrees with that variant's declarations - CoreMedia rejected every DV mount right after fetching
    /// /init.mp4 (master + media + init all served, seg0 never requested), the signature of a declaration /
    /// content cross-check failure, and both b182/b181 logs show it deterministically on healthy mounts:
    ///  - DV variant (/init.mp4): the master declares SUPPLEMENTAL-CODECS="dvh1.08.LL/db1p" but FFmpeg's
    ///    movenc has no way to write the Dolby Vision CMAF media-profile brand into ftyp (it writes only the
    ///    generic 'dby1'; ftyp here is exactly [iso5, iso5, iso6, dby1, mp41], 32B). Apple's authoring spec:
    ///    the SUPPLEMENTAL-CODECS fields "must be compatibility brands that pertain to that codec's
    ///    bitstream" and for DV "the compatibility brand and the VIDEO-RANGE attribute act as cross-checks.
    ///    Leaving out either one is incorrect." Reference packagers (shaka) write db1p/db4h into the init
    ///    ftyp from the DOVI record for exactly this reason. So the DECLARED brand is appended to the served
    ///    copy's ftyp. Byte surgery on the retained Data only: buffer offsets, segment byte ranges, and the
    ///    legacy loader delivery are untouched.
    ///  - Lifeboat variant (/init-hdr.mp4): the b170 filter-survivor declares plain HEVC (no
    ///    SUPPLEMENTAL-CODECS, no VIDEO-RANGE) but used to serve the SAME init whose dvvC box DECLARES
    ///    Dolby Vision - the exact "leaving out either one" mismatch, on whichever variant the selector
    ///    lands when the pipeline is not provably HDR at master-parse. Its served copy has the dvcC/dvvC
    ///    box stripped (ancestor box sizes fixed), making it honestly the HDR10 base layer; the in-band
    ///    RPU NALs remaining in the shared segments are ignorable ES metadata for a non-DV decode. P5 is
    ///    exempt (its CODECS is dvh1.05.LL: DV IS declared, and a dvh1 sample entry requires its dvcC).
    private func hlsFinalizeInit(moovStart: Int, moovSize: Int) {
        guard !hlsInitState.scanTerminated,
              moovStart >= 0,
              moovSize >= 8,
              moovStart <= Int.max - moovSize else {
            hlsAbortInitScan("invalid or overflowing moov bounds")
            return
        }
        let initLen = moovStart + moovSize
        guard let initData = buffer.snapshotPrefix(length: initLen) else {
            hlsAbortInitScan("init \(initLen)B (moov \(moovSize)B @\(moovStart)) not fully resident")
            return
        }
        guard let videoTrackID = VortXFMP4FragmentParser.videoTrackID(inInit: initData),
              let outputVideoFormat = VortXFMP4FragmentParser.videoSampleFormat(
                  inInit: initData, trackID: videoTrackID) else {
            hlsAbortInitScan("init video track or sample format could not be proven")
            return
        }
        hlsLock.lock(); let sig = _hlsSignaling; hlsLock.unlock()
        // "dvh1.08.06/db1p" -> "db1p" (nil for P5 / plain-HEVC signaling: nothing declared, nothing to add).
        let declaredBrand: String? = sig?.supplementalCodec.flatMap { s in
            let fields = s.split(separator: "/")
            return fields.count >= 2 ? String(fields[1]) : nil
        }
        var servedDV = initData
        var dvNote = "brand n/a"
        var servedHDR: Data?
        var hdrNote = "unavailable"
        if let brand = declaredBrand {
            // DV-declared lane (P8.1/8.4, incl. converted P7): brand the DV init, strip the lifeboat's.
            if let branded = Self.appendFtypCompatibleBrand(initData, brand: brand) {
                servedDV = branded
                dvNote = "+\(brand)"
            } else {
                hlsAbortInitScan("declared Dolby Vision brand \(brand) could not be verified in init")
                return
            }
            if let recovered = Self.makeHDRRecoveryInit(initData) {
                servedHDR = recovered
                hdrNote = "dovi + dby1 stripped"
            } else {
                hdrNote = "surgery failed closed"
            }
        } else if sig?.videoCodec.hasPrefix("hvc1") == true,
                  let recovered = Self.makeHDRRecoveryInit(initData) {
            // P8 with an unknown compat id: the master deliberately declares plain HEVC HDR on BOTH variants,
            // so neither may serve a dvvC-bearing init (same undeclared-DV mismatch, same -12927 exposure).
            servedDV = recovered
            servedHDR = recovered
            dvNote = "dovi + dby1 stripped (undeclared P8)"
            hdrNote = "same as dv"
        }
        let primaryDec3 = MultiAudioPolicy.dec3Observation(in: initData)
        let dec3Receipt: String
        if let complexity = primaryDec3?.jocComplexityIndex {
            dec3Receipt = "JOC complexity_index_type_a=\(complexity)"
        } else if primaryDec3 != nil {
            dec3Receipt = "valid non-JOC"
        } else {
            dec3Receipt = "absent or malformed"
        }
        let (servedInitBytes, servedInitOverflow) = servedDV.count.addingReportingOverflow(
            servedHDR?.count ?? 0)
        guard !servedInitOverflow,
              armPrimaryOpenStage(base: initLen, primaryInitBytes: servedInitBytes) else {
            hlsAbortInitScan("served init copies exceeded HLS session admission")
            return
        }
        hlsLock.lock()
        _hlsInitData = servedDV
        _hlsInitDataHDR = servedHDR
        _hlsInitHDRRecoverySettled = true
        _primaryDec3Observation = primaryDec3
        if let selectedSourceAudioIndex = _selectedSourceAudioIndex,
           let selected = _sourceAudioTracks.firstIndex(where: {
               $0.sourceIndex == selectedSourceAudioIndex
           }),
           _sourceAudioTracks[selected].delivery != .transcode {
            let track = _sourceAudioTracks[selected]
            let sourceProfile30 = _sourceProfile30AudioIndices.contains(track.sourceIndex)
            _sourceAudioTracks[selected] = VortXEngineProtocol.AudioTrack(
                sourceIndex: track.sourceIndex,
                codec: track.codec,
                channels: track.channels,
                language: track.language,
                title: track.title,
                // Picker authorization joins all three witnesses. No filename, title, profile alone, or
                // transcoded output can inherit an Atmos label.
                isAtmosJOC: MultiAudioPolicy.verifiedJOC(
                    sourceProfile30: sourceProfile30,
                    isStreamCopy: track.delivery != .transcode,
                    usesDec3: track.activeCodec.lowercased() == "eac3",
                    observation: primaryDec3),
                delivery: track.delivery,
                outputCodec: track.outputCodec,
                outputChannels: track.outputChannels)
        }
        hlsLock.unlock()
        hlsVideoTrackID = videoTrackID
        hlsOutputVideoFormat = outputVideoFormat
        hlsSegmentStartByte = initLen   // segment 0 starts right after the init (BUFFER offsets: original length)
        hlsInitState.publish(); hlsHeadBuf = []
        logStartupPhase("init-published")
        DiagnosticsLog.log("dv", "dec3 structured mux receipt: \(dec3Receipt)")
        DiagnosticsLog.log("dv", "hls init segment indexed: \(initLen)B (ftyp+moov, moov=\(moovSize)B, \(Self.describeInitDoVi(initData))) served dv=\(servedDV.count)B [\(dvNote)] hdr=\(servedHDR?.count ?? 0)B [\(hdrNote)]" + String(format: " +%.1fs after mount", Date().timeIntervalSince(mountedAt)))
    }

    // MARK: - #143 served-init byte surgery (pure, fail-soft: nil keeps the original bytes)

    /// Big-endian 32-bit read/write on a byte array (bounds are the caller's responsibility; every caller
    /// below validates `i + 4 <= count` via its box-size checks first).
    private static func be32(_ b: [UInt8], _ i: Int) -> Int {
        (Int(b[i]) << 24) | (Int(b[i + 1]) << 16) | (Int(b[i + 2]) << 8) | Int(b[i + 3])
    }
    private static func putBE32(_ b: inout [UInt8], _ i: Int, _ v: Int) {
        b[i] = UInt8((v >> 24) & 0xFF); b[i + 1] = UInt8((v >> 16) & 0xFF)
        b[i + 2] = UInt8((v >> 8) & 0xFF); b[i + 3] = UInt8(v & 0xFF)
    }
    private static func fourccAt(_ b: [UInt8], _ i: Int) -> String {
        guard i + 4 <= b.count else { return "" }
        return String(bytes: b[i ..< i + 4], encoding: .ascii) ?? ""
    }

    /// Append one compatibility brand (e.g. "db1p") to the ftyp of a captured ftyp+moov init segment.
    /// Returns nil when the data does not open with a sane ftyp immediately followed by moov. An already
    /// present major/compatible brand returns the original bytes, so nil always means an invalid init.
    static func appendFtypCompatibleBrand(_ data: Data, brand: String) -> Data? {
        let brandBytes = Array(brand.utf8)
        guard brandBytes.count == 4 else { return nil }
        var b = [UInt8](data)
        let n = b.count
        guard n >= 24 else { return nil }
        let ftypSize = be32(b, 0)
        // ftyp: size + 'ftyp' + major + minor (16B) then 4-byte brands; moov must follow immediately.
        guard ftypSize >= 16, ftypSize % 4 == 0, ftypSize + 8 <= n,
              fourccAt(b, 4) == "ftyp", fourccAt(b, ftypSize + 4) == "moov" else { return nil }
        if Array(b[8..<12]) == brandBytes { return data }
        var off = 16  // compatible brands only; bytes 12...15 are the numeric minor version, not a brand
        while off + 4 <= ftypSize {
            if b[off] == brandBytes[0], b[off + 1] == brandBytes[1],
               b[off + 2] == brandBytes[2], b[off + 3] == brandBytes[3] { return data }
            off += 4
        }
        b.insert(contentsOf: brandBytes, at: ftypSize)
        putBE32(&b, 0, ftypSize + 4)
        return Data(b)
    }

    /// Remove one compatibility brand from the ftyp compatible-brands list without changing the major brand
    /// or any following box. A missing brand returns the original bytes, making the transform idempotent.
    /// Malformed input returns nil so callers can fail soft.
    static func removeFtypCompatibleBrand(_ data: Data, brand: String) -> Data? {
        let brandBytes = Array(brand.utf8)
        guard brandBytes.count == 4 else { return nil }
        var b = [UInt8](data)
        let n = b.count
        guard n >= 24 else { return nil }
        let ftypSize = be32(b, 0)
        guard ftypSize >= 16, ftypSize % 4 == 0, ftypSize + 8 <= n,
              fourccAt(b, 4) == "ftyp", fourccAt(b, ftypSize + 4) == "moov" else { return nil }
        var off = 16
        while off + 4 <= ftypSize {
            if b[off] == brandBytes[0], b[off + 1] == brandBytes[1],
               b[off + 2] == brandBytes[2], b[off + 3] == brandBytes[3] {
                b.removeSubrange(off ..< off + 4)
                putBE32(&b, 0, ftypSize - 4)
                return Data(b)
            }
            off += 4
        }
        return data
    }

    /// Remove the dvcC/dvvC box from a captured ftyp+moov init segment, fixing the size of every enclosing
    /// box (moov/trak/mdia/minf/stbl/stsd/<visual sample entry>). Returns nil when the layout is not the
    /// movenc shape this remux produces (the caller then serves the unmodified bytes).
    static func stripDoViConfigBox(_ data: Data) -> Data? {
        var b = [UInt8](data)
        let n = b.count
        guard n >= 24 else { return nil }
        let ftypSize = be32(b, 0)
        guard ftypSize >= 8, ftypSize + 8 <= n, fourccAt(b, 4) == "ftyp", fourccAt(b, ftypSize + 4) == "moov" else { return nil }
        let moovSize = be32(b, ftypSize)
        guard moovSize >= 8, ftypSize + moovSize <= n else { return nil }
        var ancestors: [Int] = []          // box-start offsets whose 32-bit sizes must shrink
        var target: (start: Int, size: Int)?
        // Descend ONLY the fixed container path movenc writes; every other child is skipped opaquely.
        // Payload offsets: plain containers 8; stsd 16 (FullBox header + entry_count); visual sample entry 86
        // (8B box header + 78B fixed VisualSampleEntry fields before its child boxes).
        func search(boxStart: Int, boxSize: Int, type: String) -> Bool {
            let payload: Int
            switch type {
            case "moov", "trak", "mdia", "minf", "stbl": payload = 8
            case "stsd": payload = 16
            case "hvc1", "hev1", "dvh1", "dvhe": payload = 86
            default: return false
            }
            let end = boxStart + boxSize
            var p = boxStart + payload
            while p + 8 <= end {
                let s = be32(b, p)
                guard s >= 8, p + s <= end else { return false }   // malformed child: abort the whole strip
                let t = fourccAt(b, p + 4)
                if t == "dvcC" || t == "dvvC" {
                    target = (p, s)
                    ancestors.append(boxStart)
                    return true
                }
                if search(boxStart: p, boxSize: s, type: t) {
                    ancestors.append(boxStart)
                    return true
                }
                p += s
            }
            return false
        }
        guard search(boxStart: ftypSize, boxSize: moovSize, type: "moov"), let hit = target else { return nil }
        for off in ancestors { putBE32(&b, off, be32(b, off) - hit.size) }
        b.removeSubrange(hit.start ..< hit.start + hit.size)
        return Data(b)
    }

    /// Build the only init bytes the HDR recovery route may publish. Both transformations must succeed, the
    /// resulting ftyp must contain no dby1 compatibility brand, and no dvcC/dvvC marker may remain anywhere in
    /// the init. Any uncertainty returns nil so the route fails closed instead of serving the primary DV init
    /// under an HDR-only playlist.
    static func makeHDRRecoveryInit(_ data: Data) -> Data? {
        guard let stripped = stripDoViConfigBox(data),
              let recovered = removeFtypCompatibleBrand(stripped, brand: "dby1") else {
            return nil
        }
        let bytes = [UInt8](recovered)
        guard bytes.count >= 24 else { return nil }
        let ftypSize = be32(bytes, 0)
        guard ftypSize >= 16, ftypSize % 4 == 0, ftypSize + 8 <= bytes.count,
              fourccAt(bytes, 4) == "ftyp",
              fourccAt(bytes, ftypSize + 4) == "moov" else {
            return nil
        }
        var brandOffset = 16
        while brandOffset + 4 <= ftypSize {
            guard fourccAt(bytes, brandOffset) != "dby1" else { return nil }
            brandOffset += 4
        }
        guard recovered.range(of: Data("dvcC".utf8)) == nil,
              recovered.range(of: Data("dvvC".utf8)) == nil else {
            return nil
        }
        return recovered
    }

    /// Decode the DV carriage straight out of the SERVED init bytes (not the codecpar we handed the muxer) so
    /// the marker proves what actually shipped: the dvcC/dvvC box's profile, level, and BL-compatibility id, or
    /// `dovi=MISSING` when neither box is present (an in-band-only source that reached the muxer with no record).
    /// dvcC/dvvC are plain boxes, so the 24-byte DOVIDecoderConfigurationRecord starts right after the fourcc.
    private static func describeInitDoVi(_ data: Data) -> String {
        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> String in
            guard let base = raw.baseAddress else { return "dovi=MISSING" }
            let b = base.assumingMemoryBound(to: UInt8.self)
            let n = raw.count
            let d = UInt8(ascii: "d"), v = UInt8(ascii: "v"), c = UInt8(ascii: "c"), C = UInt8(ascii: "C")
            var f = 0
            while f + 4 + 5 <= n {   // fourcc (4) + at least 5 record bytes to read profile/level/compat
                if b[f] == d, b[f + 1] == v, (b[f + 2] == v || b[f + 2] == c), b[f + 3] == C {
                    let name = b[f + 2] == v ? "dvvC" : "dvcC"
                    let p = f + 4
                    let profile = (Int(b[p + 2]) >> 1) & 0x7F
                    let level = ((Int(b[p + 2]) & 1) << 5) | ((Int(b[p + 3]) >> 3) & 0x1F)
                    let compat = (Int(b[p + 4]) >> 4) & 0x0F
                    return "dovi=\(name) p\(profile) l\(level) c\(compat)"
                }
                f += 1
            }
            return "dovi=MISSING"
        }
    }

    /// Give up on the init scan (fail-soft): the playlist starves and the start watchdog demotes to libmpv.
    private func hlsAbortInitScan(_ reason: String) {
        guard !hlsInitState.scanTerminated else { return }
        hlsInitState.abort(reason: reason)
        hlsHeadBuf = []
        buffer.fail("hls init scan aborted: \(reason)")
        DiagnosticsLog.log("dv", "hls init scan aborted: \(reason)")
    }

    /// Init-starve guard (#76/#134): returns the fail-fast reason once the init provably can no longer
    /// publish, or nil while it is still viable (or already published). Checked between packets while data
    /// still flows, so a stalled source can never trip it (remux thread only). Two independent trips:
    /// backpatch starve (#76), the moov placeholder was located but its size backpatch never landed within
    /// `hlsInitStarveSecs` (with the pre-init cut gate this only arms on the legitimate >AVIO-buffer moov
    /// path, so it means finalization is wedged); and the pre-init moov deadline (#134),
    /// `hlsPreInitMoovDeadlineSecs` of media muxed and movenc never even started the moov (see the
    /// constant). The caller fails the buffer so demotion runs in ~1s rather than at the start watchdog.
    private func hlsInitStarved() -> String? {
        guard hlsIndexingEnabled, !hlsInitState.scanTerminated else { return nil }
        if hlsMoovStart != nil, let located = hlsMoovLocatedAt,
           Date().timeIntervalSince(located) > Self.hlsInitStarveSecs {
            return "init starved: moov size backpatch never landed"
        }
        if hlsMoovStart == nil, let start = hlsSegmentStartSec {
            let media = hlsLastVideoSec - start
            if media > Self.hlsPreInitMoovDeadlineSecs {
                return "init starved: moov never began after \(String(format: "%.1f", media))s of media (a mapped track never parsed)"
            }
        }
        return nil
    }

    /// FIX A (#148): wall-clock backstop for the backpatch-starve trip above. `hlsInitStarved()` is evaluated
    /// ONLY between packets in the mux loop, so a moov placeholder that wedges while the source goes QUIET
    /// right after it (the Housemaid EAC3 profile=-99 half-moov orphan) is never re-checked and the demote
    /// falls through to the ~15s progress-aware start watchdog. Armed ONCE when the placeholder is located
    /// (hlsIndexHead's `hlsMoovStart == nil` guard makes that branch fire at most once), this fires the demote
    /// ~hlsInitStarveSecs later even with zero further packets, cutting the visible cache-gone/rebuffer gap
    /// ~3x. Self-contained: dispatched on a global queue with a weak self, and `failIfInitStarved` re-reads
    /// PUBLISHED state under hlsLock (race-free) before failing the buffer.
    private func armInitStarveTimeout() {
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + Self.hlsInitStarveSecs) { [weak self] in
            self?.failIfInitStarved()
        }
    }

    /// Fail the buffer iff the located moov placeholder still has not published its init segment. Callable from
    /// ANY thread: `isCancelled` is atomic, `hlsSnapshot()` reads published state under hlsLock, and
    /// `buffer.fail` is any-thread-safe and idempotent (a no-op once the buffer already failed/ended). No-ops
    /// when the init published (initData != nil) or the stream ended, so a healthy mount is never demoted; a
    /// still-nil init this far past the placeholder is the exact wedged state the packet-driven guard treats
    /// as fatal, so the two paths agree on the same 4s threshold.
    private func failIfInitStarved() {
        guard !isCancelled else { return }
        let snap = hlsSnapshot()
        guard snap.initData == nil, !snap.ended else { return }
        buffer.fail("init starved: moov size backpatch never landed (time-based backstop, source went quiet)")
        DiagnosticsLog.log("dv", "hls init-starve backstop fired: moov placeholder never finalized within \(Self.hlsInitStarveSecs)s and packets stopped; demoting to libmpv")
    }

    private func alternateAudioState() -> MultiAudioPolicy.StartupState {
        hlsLock.lock(); defer { hlsLock.unlock() }
        return _alternateAudioState
    }

    private func markAlternateAudioFailed(_ category: MultiAudioPolicy.AlternateFailureCategory,
                                          line: Int = #line) {
        hlsLock.lock()
        let wasActive = _alternateAudioState != .failed
        _alternateAudioState = .failed
        let muxer = _alternateAudioMuxer
        _alternateAudioMuxer = nil
        hlsLock.unlock()
        muxer?.abort()
        _ = updateHLSAuxiliaryBytes(alternateAudioInit: 0)
        if wasActive {
            // `line` is the CALL SITE (Swift default arguments evaluate there); shared categories were not
            // enough to tell WHICH stage omitted the rendition in a device export (build 189 field lesson).
            DiagnosticsLog.log("dv", "multi-audio omitted category=\(category.rawValue) site=\(line)")
        }
    }

    /// Called by the server when its hard startup wait expires. The category is fixed and source-free; the
    /// primary mux/buffer are never touched.
    func omitPendingAlternateAudioOnTimeout() {
        hlsLock.lock()
        guard _alternateAudioState == .pending else {
            hlsLock.unlock()
            return
        }
        _alternateAudioState = .failed
        let muxer = _alternateAudioMuxer
        _alternateAudioMuxer = nil
        hlsLock.unlock()
        muxer?.abort()
        _ = hlsAuxiliaryAccounting?.omitAlternateAudioInitOnTimeout()
        DiagnosticsLog.log("dv", "multi-audio omitted category=\(MultiAudioPolicy.AlternateFailureCategory.deadline.rawValue)")
    }

    private func holdAlternateAudioPacket(_ packet: UnsafeMutablePointer<AVPacket>,
                                          inputStream: UnsafeMutablePointer<AVStream>,
                                          tracks: [MultiAudioPolicy.AudioTrack],
                                          primaryIndex: Int,
                                          alignment: inout MultiAudioPolicy.AlignmentState,
                                          packets: inout [Int: UnsafeMutablePointer<AVPacket>],
                                          nextToken: inout Int) {
        guard alternateAudioState() != .failed else { return }
        guard packet.pointee.size > 0 else { return }
        guard let provenPlan = MultiAudioPolicy.renditionPlan(
            from: tracks,
            primaryIndex: primaryIndex,
            provenPacketStreamIndices: [Int(packet.pointee.stream_index)]) else {
            markAlternateAudioFailed(.discontinuity)
            return
        }

        hlsLock.lock()
        if _alternateAudioState == .failed {
            hlsLock.unlock()
            return
        }
        _alternateAudioCandidatePlan = provenPlan
        let existingMuxer = _alternateAudioMuxer
        hlsLock.unlock()
        let muxer: VortXAlternateAudioMuxer
        if let existingMuxer {
            muxer = existingMuxer
        } else {
            guard let created = VortXAlternateAudioMuxer(sourceStream: inputStream) else {
                markAlternateAudioFailed(.muxer)
                return
            }
            hlsLock.lock()
            if _alternateAudioState == .failed {
                hlsLock.unlock()
                created.abort()
                return
            }
            _alternateAudioMuxer = created
            hlsLock.unlock()
            muxer = created
        }
        _ = muxer

        let timestamp = Self.packetSeconds(packet, stream: inputStream)
        let duration = Self.packetDurationSeconds(packet, stream: inputStream)
        guard let timestamp, let duration, let owned = av_packet_clone(packet) else {
            markAlternateAudioFailed(
                timestamp == nil || duration == nil ? .discontinuity : .allocation)
            return
        }
        let rejectionCategory: MultiAudioPolicy.AlternateFailureCategory =
            alignment.isBehindClosedFrontier(timestamp) ? .discontinuity : .byteBudget
        let token = nextToken
        nextToken += 1
        let accepted = alignment.enqueue(MultiAudioPolicy.PacketStamp(
            token: token,
            timestamp: timestamp,
            duration: duration,
            byteCount: max(0, Int(packet.pointee.size)),
            ownership: .ownedReference))
        guard accepted else {
            var optional: UnsafeMutablePointer<AVPacket>? = owned
            av_packet_free(&optional)
            markAlternateAudioFailed(rejectionCategory)
            return
        }
        packets[token] = owned
        if let resource = drainAvailableAlternateAudio(
            alignment: &alignment, packets: &packets) {
            publishAlternateAudioResource(resource)
        }
    }

    private func drainAlternateAudio(to watermark: Double,
                                     boundary: MultiAudioPolicy.Boundary?,
                                     alignment: inout MultiAudioPolicy.AlignmentState,
                                     packets: inout [Int: UnsafeMutablePointer<AVPacket>])
        -> MultiAudioPolicy.AudioResource? {
        guard alternateAudioState() != .failed else {
            discardHeldAudio(alignment: &alignment, packets: &packets)
            return nil
        }
        hlsLock.lock(); let muxer = _alternateAudioMuxer; hlsLock.unlock()
        guard let muxer else {
            if boundary != nil { markAlternateAudioFailed(.deadline) }
            return nil
        }

        if boundary != nil, alignment.hasPendingBoundary {
            markAlternateAudioFailed(.discontinuity)
            discardHeldAudio(alignment: &alignment, packets: &packets)
            return nil
        }

        let actions = alignment.advanceVideo(to: watermark, closing: boundary)
        return applyAlternateAudioActions(actions, muxer: muxer, alignment: &alignment, packets: &packets)
    }

    /// A normal Matroska interleave may deliver the AAC frame straddling T after the video packet at T. The
    /// video segment is already closed, but AlignmentState retains that boundary; every accepted audio packet
    /// re-evaluates it and, once the real nearest sample cut is known, returns the matching late resource.
    private func drainAvailableAlternateAudio(
        alignment: inout MultiAudioPolicy.AlignmentState,
        packets: inout [Int: UnsafeMutablePointer<AVPacket>]) -> MultiAudioPolicy.AudioResource? {
        guard alternateAudioState() != .failed else { return nil }
        hlsLock.lock(); let muxer = _alternateAudioMuxer; hlsLock.unlock()
        guard let muxer else { return nil }
        let actions = alignment.drainAvailableAudio()
        return applyAlternateAudioActions(actions, muxer: muxer, alignment: &alignment, packets: &packets)
    }

    private func applyAlternateAudioActions(
        _ actions: MultiAudioPolicy.DrainActions,
        muxer: VortXAlternateAudioMuxer,
        alignment: inout MultiAudioPolicy.AlignmentState,
        packets: inout [Int: UnsafeMutablePointer<AVPacket>]) -> MultiAudioPolicy.AudioResource? {
        guard writeHeldAudio(tokens: actions.writeCurrentSegment, muxer: muxer, packets: &packets) else {
            markAlternateAudioFailed(muxer.failureCategory ?? .muxer)
            discardHeldAudio(alignment: &alignment, packets: &packets)
            return nil
        }
        // If a prior boundary had no next-segment lookahead yet, the first packet written above completed it.
        // Its video segment is already public, so reconcile that delayed audio resource immediately.
        for completed in muxer.takeCompletedSegments() {
            publishAlternateAudioResource(completed)
        }
        guard let boundary = actions.closedBoundary,
              let audioCut = actions.audioCut,
              let selectionFrameDuration = actions.selectionFrameDuration else { return nil }
        guard muxer.closeSegment(
            id: boundary.id,
            start: boundary.start,
            end: boundary.end,
            audioCut: audioCut,
            selectionFrameDuration: selectionFrameDuration) else {
            markAlternateAudioFailed(muxer.failureCategory ?? .incompleteCoverage)
            discardHeldAudio(alignment: &alignment, packets: &packets)
            return nil
        }
        // A next-segment packet is the deterministic frag_every_frame trigger for the closing segment. When
        // alignment does not have one yet, publication stays pending and a later normal-demux packet completes
        // it through writeOwnedPacket. No producedCount-only range is ever exposed.
        guard writeHeldAudio(tokens: actions.writeNextSegment, muxer: muxer, packets: &packets) else {
            markAlternateAudioFailed(muxer.failureCategory ?? .muxer)
            discardHeldAudio(alignment: &alignment, packets: &packets)
            return nil
        }
        let completed = muxer.takeCompletedSegments()
        guard completed.count <= 1,
              completed.first?.segmentID == boundary.id || completed.isEmpty else {
            markAlternateAudioFailed(.discontinuity)
            discardHeldAudio(alignment: &alignment, packets: &packets)
            return nil
        }
        return completed.first
    }

    private func finishAlternateAudio(id: Int,
                                      start: Double,
                                      end: Double,
                                      alignment: inout MultiAudioPolicy.AlignmentState,
                                      packets: inout [Int: UnsafeMutablePointer<AVPacket>])
        -> MultiAudioPolicy.AudioResource? {
        guard alternateAudioState() != .failed else {
            discardHeldAudio(alignment: &alignment, packets: &packets)
            return nil
        }
        hlsLock.lock(); let muxer = _alternateAudioMuxer; hlsLock.unlock()
        guard let muxer else {
            markAlternateAudioFailed(.incompleteCoverage)
            discardHeldAudio(alignment: &alignment, packets: &packets)
            return nil
        }
        guard !alignment.hasPendingBoundary else {
            markAlternateAudioFailed(.incompleteCoverage)
            discardHeldAudio(alignment: &alignment, packets: &packets)
            return nil
        }
        guard writeHeldAudio(tokens: alignment.drainAtEOF(), muxer: muxer, packets: &packets) else {
            markAlternateAudioFailed(muxer.failureCategory ?? .muxer)
            discardHeldAudio(alignment: &alignment, packets: &packets)
            return nil
        }
        for completed in muxer.takeCompletedSegments() {
            publishAlternateAudioResource(completed)
        }
        guard muxer.closeFinalSegment(id: id, start: start, end: end) else {
            markAlternateAudioFailed(muxer.failureCategory ?? .incompleteCoverage)
            discardHeldAudio(alignment: &alignment, packets: &packets)
            return nil
        }
        muxer.finish()
        let completed = muxer.takeCompletedSegments()
        guard muxer.failureCategory == nil,
              completed.count == 1,
              completed[0].segmentID == id else {
            markAlternateAudioFailed(muxer.failureCategory ?? .incompleteCoverage)
            discardHeldAudio(alignment: &alignment, packets: &packets)
            return nil
        }
        return completed[0]
    }

    private func writeHeldAudio(tokens: [Int],
                                muxer: VortXAlternateAudioMuxer,
                                packets: inout [Int: UnsafeMutablePointer<AVPacket>]) -> Bool {
        for token in tokens {
            guard let packet = packets.removeValue(forKey: token) else { return false }
            let written = muxer.writeOwnedPacket(packet)
            var optional: UnsafeMutablePointer<AVPacket>? = packet
            av_packet_free(&optional)
            if !written { return false }
        }
        return true
    }

    private func discardHeldAudio(alignment: inout MultiAudioPolicy.AlignmentState,
                                  packets: inout [Int: UnsafeMutablePointer<AVPacket>]) {
        _ = alignment.drainAtEOF()
        for packet in packets.values {
            var optional: UnsafeMutablePointer<AVPacket>? = packet
            av_packet_free(&optional)
        }
        packets.removeAll(keepingCapacity: false)
    }

    private static func packetSeconds(_ packet: UnsafeMutablePointer<AVPacket>,
                                      stream: UnsafeMutablePointer<AVStream>) -> Double? {
        let timestamp = packet.pointee.dts != AV_NOPTS_VALUE_CONST
            ? packet.pointee.dts : packet.pointee.pts
        let timeBase = stream.pointee.time_base
        guard timestamp != AV_NOPTS_VALUE_CONST, timeBase.den > 0 else { return nil }
        let seconds = Double(timestamp) * Double(timeBase.num) / Double(timeBase.den)
        return seconds.isFinite ? seconds : nil
    }

    private static func packetDurationSeconds(_ packet: UnsafeMutablePointer<AVPacket>,
                                              stream: UnsafeMutablePointer<AVStream>) -> Double? {
        let timeBase = stream.pointee.time_base
        guard packet.pointee.duration > 0, timeBase.den > 0 else { return nil }
        let seconds = Double(packet.pointee.duration) * Double(timeBase.num) / Double(timeBase.den)
        return seconds.isFinite && seconds > 0 ? seconds : nil
    }

    /// Classify a segment boundary before writing the incoming base-video packet, then publish only after that
    /// packet has passed through `av_interleaved_write_frame`. movenc's `frag_keyframe` hook completes the
    /// preceding fragment when the confirmed key packet reaches it; a post-write nil interleave drain ensures
    /// the packet has actually arrived. The resulting byte range still must pass the fMP4 and IDR parser before
    /// it can enter the playlist. Pre-init, the same post-write path flushes AVIO only and never forces movenc.
    private struct HLSVideoStep {
        let seconds: Double
        let boundary: MultiAudioPolicy.Boundary?
        let failure: String?
    }

    /// Classify the boundary before the incoming base-video packet is written. Alternate audio uses this exact
    /// pre-known T to partition its owned hold. The primary packet itself must then pass through
    /// `av_interleaved_write_frame`; only after a nil interleave drain makes that packet reach movenc may the
    /// completed preceding fragment be parsed and published.
    private func hlsVideoStep(pkt: UnsafeMutablePointer<AVPacket>,
                              timeBase: AVRational,
                              codec: VortXVideoIDRClassifier.Codec,
                              packetFormat: VortXVideoIDRClassifier.PacketFormat) -> HLSVideoStep? {
        guard hlsIndexingEnabled else { return nil }
        let dts = pkt.pointee.dts == AV_NOPTS_VALUE_CONST ? nil : pkt.pointee.dts
        let pts = pkt.pointee.pts == AV_NOPTS_VALUE_CONST ? nil : pkt.pointee.pts
        guard let decodeSeconds = VortXHLSBoundaryPolicy.timestampSeconds(
            dts: dts,
            pts: pts,
            timeBaseNumerator: timeBase.num,
            timeBaseDenominator: timeBase.den) else {
            return HLSVideoStep(
                seconds: hlsLastVideoSec,
                boundary: nil,
                failure: "HLS base video packet had no finite decode or presentation timestamp")
        }
        // Decode preroll may legitimately be negative after repairing the startup B-frame prefix. It stays
        // unchanged in the muxed packet; only the public HLS timeline is clipped to playable time zero.
        let sec = max(0, decodeSeconds)
        let den = Double(timeBase.den)
        hlsLastVideoSec = sec
        let packetDuration = pkt.pointee.duration > 0
            ? Double(pkt.pointee.duration) * Double(timeBase.num) / den : nil
        _ = hlsVideoEndState.observe(
            packetStart: sec,
            packetDuration: packetDuration,
            signaledFrameDuration: hlsSignaledVideoFrameDuration)
        let isIDR: Bool = {
            guard pkt.pointee.size > 0, let bytes = pkt.pointee.data else { return false }
            return VortXVideoIDRClassifier.isIDR(
                bytes: bytes,
                count: Int(pkt.pointee.size),
                codec: codec,
                format: packetFormat)
        }()
        let hasKeyFlag = pkt.pointee.flags & AV_PKT_FLAG_KEY_CONST != 0
        guard let publishedStart = hlsSegmentStartSec else {
            guard isIDR, hasKeyFlag else {
                return HLSVideoStep(
                    seconds: sec,
                    boundary: nil,
                    failure: "first HLS video segment lacked matching sync-IRAP NAL and AV_PKT_FLAG_KEY evidence (sec=\(String(format: "%.3f", sec)) irap=\(isIDR) key=\(hasKeyFlag))")
            }
            hlsSegmentStartSec = sec
            hlsSegmentStartPacketProven = true
            return HLSVideoStep(seconds: sec, boundary: nil, failure: nil)
        }
        // #134 root cause: NEVER send a nil packet to movenc before the init segment is published. Such a
        // flush reaches movenc as mov_flush_fragment(force=1), which BYPASSES the "all tracks have data"
        // guard and tries to serialize the delayed moov even when the mapped audio track has no
        // parsed packet yet (a probe window that re-delivered only video so far, or a first (E)AC3 burst
        // the parser has not finished). movenc then HALF-writes the moov into the AVIO buffer (ftyp +
        // video trak, dying at the audio sample entry: "Cannot write moov atom before (E)AC3 packets"),
        // and mov_write_packet(s, NULL) SWALLOWS that error (returns 1, libavformat 62.12.101), so the
        // flushRc check below can never see it and movenc's moov_written stays 0. The avio_flush below
        // then pushed that ORPHANED ftyp+moov with a size-0 placeholder into the produced stream,
        // hlsIndexHead armed hlsMoovStart on it, and the one-shot head scan waited forever for a size
        // backpatch movenc never issues: a LATER successful moov is a FRESH ftyp+moov appended at a
        // higher offset, invisible to the armed scan. Init never published -> media.m3u8 starved ->
        // "TRUE STALL -> libmpv HDR10" on ~half of all DV mounts (issue #134). So pre-init, ONLY the
        // forced flush is skipped. There is nothing to cut yet anyway (hlsCloseSegment no-ops until
        // hlsFinalizeInit sets hlsSegmentStartByte); movenc's keyframe auto-flush (force=0) DEFERS
        // WHOLE until every mapped track really has data (mov_flush_fragment returns before writing a
        // byte), so it can never begin a moov it has to abandon: the first head bytes it ever emits are
        // a COMPLETE ftyp+moov with its size backpatched in-buffer, or the >AVIO-buffer overflow path
        // whose placeholder+backpatch the init-starve guard already polices. Cuts resume here on the
        // first packet after the init publishes. The keyframe-triggered force=0 path is safe because it keeps
        // movenc's all-tracks-have-data guard. hlsHeadDone also flips on hlsAbortInitScan, so a dead
        // scan cannot park this gate forever (that mount is already failing over). Legacy loader
        // delivery is untouched (hlsIndexingEnabled guard).
        // A delayed init can leave one or more confirmed key boundaries waiting for byte proof. Their FIFO tail,
        // not the last published segment start, is the logical start of the packet being classified now. This
        // keeps T=3 alive when T=6 arrives and prevents either key from replacing the other.
        let logicalStart = hlsPendingBoundaries.logicalSegmentStartSeconds ?? publishedStart
        let elapsed = sec - logicalStart
        // HEVC LEADING PICTURES (RASL/RADL): after a segment opens or cuts at an IRAP, the IRAP's leading
        // pictures follow in DECODE order with PRESENTATION times behind the IRAP - and Matroska carries no
        // DTS, so `sec` is their pts and the interval goes NEGATIVE. They belong to the open segment; this is
        // not a stall and must not fail the mount. Build 189 field regression (diag 8): every RESUME seek
        // lands on an IRAP, its first leading picture produced elapsed=-0.083, the strict `elapsed >= 0`
        // boundary guard fail-softed, and the whole DV mount died silently into the instant master-404 ->
        // AVPlayer item .failed -> libmpv HDR10 demote. A regression deeper than one frozen target is still a
        // genuinely broken timeline and keeps the hard failure.
        if elapsed < 0 {
            guard elapsed > -Double(hlsTarget.seconds) else {
                return HLSVideoStep(
                    seconds: sec,
                    boundary: nil,
                    failure: "HLS video timestamp regressed beyond one frozen target (sec=\(String(format: "%.3f", sec)) logicalStart=\(String(format: "%.3f", logicalStart)))")
            }
            return HLSVideoStep(seconds: sec, boundary: nil, failure: nil)
        }
        let decision = VortXHLSBoundaryPolicy.decision(
            hasOpenSegment: true,
            incomingIsIDR: isIDR,
            incomingHasKeyFlag: hasKeyFlag,
            elapsed: elapsed,
            targetSeconds: Self.hlsTargetSegmentSecs,
            frozenTargetSeconds: Double(hlsTarget.seconds))
        switch decision {
        case .open:
            return HLSVideoStep(seconds: sec, boundary: nil, failure: nil)
        case .continueOpen:
            return HLSVideoStep(seconds: sec, boundary: nil, failure: nil)
        case .failSoft:
            return HLSVideoStep(
                seconds: sec,
                boundary: nil,
                failure: "HLS newest segment interval exceeded frozen target duration (sec=\(String(format: "%.3f", sec)) logicalStart=\(String(format: "%.3f", logicalStart)) elapsed=\(String(format: "%.3f", elapsed)) irap=\(isIDR) key=\(hasKeyFlag))")
        case .cut:
            break
        }
        hlsLock.lock()
        let id = _hlsSegments.count + hlsPendingBoundaries.count
        hlsLock.unlock()
        let boundary = MultiAudioPolicy.Boundary(
            id: id, start: logicalStart, duration: sec - logicalStart)
        guard hlsPendingBoundaries.append(
            segmentID: id,
            startSeconds: logicalStart,
            endSeconds: sec,
            payload: nil) else {
            return HLSVideoStep(
                seconds: sec,
                boundary: nil,
                failure: "HLS pending boundary order was not contiguous")
        }
        return HLSVideoStep(
            seconds: sec,
            boundary: boundary,
            failure: nil)
    }

    private func hlsApplyVideoStep(outCtx: UnsafeMutablePointer<AVFormatContext>,
                                   step: HLSVideoStep,
                                   audioResource: MultiAudioPolicy.AudioResource?) -> Bool {
        guard hlsIndexingEnabled else { return true }
        if let boundary = step.boundary, let audioResource,
           !hlsPendingBoundaries.attachPayload(audioResource, toSegmentID: boundary.id) {
            buffer.fail("alternate-audio resource did not match its pending video boundary")
            return false
        }
        // Push only bytes ordinary packet interleaving has already completed. This is safe before init because
        // it never sends movenc a nil packet. A pending boundary remains untouched until init is publishable.
        avio_flush(outCtx.pointee.pb)
        return hlsPublishPendingBoundaries(outCtx: outCtx)
    }

    /// Consume parser-proven pending boundaries in FIFO order. A nil interleave drain is permitted only after
    /// init publication. Parser-incomplete bytes never advance either the queue or the public segment frontier.
    /// Before init they remain pending; after the one permitted drain they fail soft as malformed or terminal.
    private func hlsPublishPendingBoundaries(
        outCtx: UnsafeMutablePointer<AVFormatContext>,
        allowPostInitDrain: Bool = true,
        incompleteIsTerminal: Bool = false) -> Bool {
        var failedDrainRC: Int32?
        let result = hlsPendingBoundaries.advance(
            initMayPublishMedia: { hlsInitState.mayPublishMedia },
            allowPostInitDrain: allowPostInitDrain,
            incompleteIsTerminal: incompleteIsTerminal,
            proveNextFragment: { hlsParserProvenFirstSegmentEndByte() },
            performPostInitDrain: {
                // The state machine invokes this closure only after init publication and only after the parser
                // reports an incomplete candidate. No production or test caller owns a second drain decision.
                let flushRc = av_interleaved_write_frame(outCtx, nil)
                if flushRc < 0 {
                    failedDrainRC = flushRc
                    return false
                }
                avio_flush(outCtx.pointee.pb)
                return true
            },
            publish: { pending, provenEndByte in
                hlsLock.lock()
                let nextPublishedID = _hlsSegments.count
                hlsLock.unlock()
                guard pending.segmentID == nextPublishedID,
                      hlsSegmentStartSec == pending.startSeconds else {
                    releaseHLSParserOpenClaim()
                    buffer.fail("HLS pending boundary did not match the publication frontier")
                    return false
                }
                guard hlsCloseSegment(
                    endSec: pending.endSeconds,
                    audioResource: pending.payload,
                    parserProvenEndByte: provenEndByte) else { return false }
                hlsSegmentStartSec = pending.endSeconds
                hlsSegmentStartPacketProven = true
                if preparationGate.waitAtClosedSegmentBoundary() == .cancelled { return false }
                // Producer-lead backpressure (root-cause report section 6): the SAME closed-segment boundary
                // the prepared-remux handoff parks at, so a lead-driven pause can only ever land between
                // fragments too. `VortXRemuxHLSServer` drives `setPaused` from its own publication cycle,
                // which has the live playhead this stream does not.
                if producerLeadGate.waitAtClosedSegmentBoundaryIfPaused() == .cancelled { return false }
                return true
            })
        switch result {
        case .settled, .waitingForInit, .waitingForFragment:
            return buffer.status().failure == nil
        case .failed(.drainFailed):
            let rc = failedDrainRC ?? -1
            DiagnosticsLog.log("dv", "hls post-init fragment drain FAILED rc=\(rc)")
            buffer.fail("fragment drain failed (\(rc))")
        case .failed(.publishFailed):
            if !isCancelled, buffer.status().failure == nil {
                buffer.fail("HLS pending boundary publication failed")
            }
        case .failed(.incompleteAfterDrain):
            buffer.fail("HLS pending fragment remained incomplete after post-init drain")
        case .failed(.incompleteAtEnd):
            buffer.fail("HLS pending fragment remained incomplete at end of stream")
        }
        return false
    }

    /// Non-mutating completeness probe for the open segment's next fMP4 range. A nil result before init or the
    /// permitted post-init drain means movenc or AVIO has not emitted the complete moof+mdat yet, so publication
    /// must not call the fail-closed commit path speculatively.
    private func hlsParserProvenSegmentEndByte() -> Int? {
        guard hlsIndexingEnabled,
              hlsInitState.mayPublishMedia,
              let segStartByte = hlsSegmentStartByte,
              let hlsOpenStage,
              let videoTrackID = hlsVideoTrackID,
              let outputVideoFormat = hlsOutputVideoFormat else { return nil }
        guard hlsParserOpenClaim == nil,
              let claim = hlsOpenStage.claim(),
              claim.baseOffset == segStartByte else { return nil }
        var provenEnd: Int?
        let read = claim.withBytes { candidate in
            guard let mediaProof = VortXFMP4FragmentParser.proveMediaRange(
                candidate, trackID: videoTrackID, requireFirstSampleSync: true) else { return }
            // The mapped Data dies before withBytes returns. Detach the only payload used after parser return.
            let firstSampleBytes = Data(mediaProof.firstSampleBytes)
            guard VortXVideoIDRClassifier.isIDR(
                bytes: [UInt8](firstSampleBytes),
                codec: outputVideoFormat.codec,
                format: outputVideoFormat.packetFormat) else { return }
            let (end, overflow) = segStartByte.addingReportingOverflow(mediaProof.mediaEnd)
            guard !overflow, end > segStartByte, end <= claim.logicalEndOffset else { return }
            provenEnd = end
        }
        guard read, let provenEnd else { claim.release(); return nil }
        hlsParserOpenClaim = claim
        return provenEnd
    }

    /// Publication-only proof for the FIFO head. Unlike the aggregate parser above, this returns the first
    /// complete parser-proven fragment and ignores any complete or partial successor bytes already produced.
    private func hlsParserProvenFirstSegmentEndByte() -> Int? {
        guard hlsIndexingEnabled,
              hlsInitState.mayPublishMedia,
              let segStartByte = hlsSegmentStartByte,
              let hlsOpenStage,
              let videoTrackID = hlsVideoTrackID,
              let outputVideoFormat = hlsOutputVideoFormat else { return nil }
        guard hlsParserOpenClaim == nil,
              let claim = hlsOpenStage.claim(),
              claim.baseOffset == segStartByte else { return nil }
        var provenEnd: Int?
        let read = claim.withBytes { candidate in
            guard let mediaProof = VortXFMP4FragmentParser.proveFirstMediaFragment(
                candidate, trackID: videoTrackID, requireFirstSampleSync: true) else { return }
            let firstSampleBytes = Data(mediaProof.firstSampleBytes)
            guard VortXVideoIDRClassifier.isIDR(
                bytes: [UInt8](firstSampleBytes),
                codec: outputVideoFormat.codec,
                format: outputVideoFormat.packetFormat) else { return }
            let (end, overflow) = segStartByte.addingReportingOverflow(mediaProof.mediaEnd)
            guard !overflow, end > segStartByte, end <= claim.logicalEndOffset else { return }
            provenEnd = end
        }
        guard read, let provenEnd else { claim.release(); return nil }
        hlsParserOpenClaim = claim
        return provenEnd
    }

    /// Clears the one proof-owned claim on terminal paths that cannot reach hlsCloseSegment's local defer.
    /// Success moves the same claim into a local before clearing this slot, so this helper never releases a
    /// claim that is still legitimately needed by an in-flight durable close.
    private func releaseHLSParserOpenClaim() {
        let claim = hlsParserOpenClaim
        hlsParserOpenClaim = nil
        claim?.release()
    }

    /// Publish the open segment as CLOSED (byte range + exact duration). Only closed segments appear in the
    /// media playlist, so a segment's bytes are always fully produced before AVPlayer can request them.
    private func hlsCloseSegment(endSec: Double,
                                 audioResource: MultiAudioPolicy.AudioResource? = nil,
                                 parserProvenEndByte: Int? = nil) -> Bool {
        guard hlsIndexingEnabled,
              hlsInitState.mayPublishMedia,
              let hlsOpenStage,
              let segStartByte = hlsSegmentStartByte,
              let startSec = hlsSegmentStartSec,
              hlsSegmentStartPacketProven else {
            releaseHLSParserOpenClaim()
            buffer.fail("HLS segment start or output video format was not proven")
            return false
        }
        guard let endByte = parserProvenEndByte ?? hlsParserProvenSegmentEndByte(),
              let openClaim = hlsParserOpenClaim,
              openClaim.baseOffset == segStartByte,
              endByte > segStartByte,
              endByte <= openClaim.logicalEndOffset else {
            releaseHLSParserOpenClaim()
            buffer.fail("HLS segment byte range, sync sample, or first-sample IDR could not be proven")
            return false
        }
        hlsParserOpenClaim = nil
        defer { openClaim.release() }
        let duration = endSec - startSec
        guard VortXHLSTargetPolicy.accepts(
            intervalSeconds: duration,
            frozenTargetSeconds: hlsTarget.seconds) else {
            buffer.fail("HLS video interval exceeded frozen target before publication")
            return false
        }
        hlsLock.lock()
        let idx = _hlsSegments.count
        let audioMuxer = _alternateAudioMuxer
        let renditionID = _alternateAudioPlan?.alternate.id
            ?? _alternateAudioCandidatePlan?.alternate.id ?? 0
        hlsLock.unlock()
        let videoSegment = HLSSegment(
            id: idx,
            byteOffset: segStartByte,
            byteLength: endByte - segStartByte,
            start: startSec,
            duration: duration)
        if idx == 0 {
            VXProbe.log(
                "dv",
                "hls first segment sourceStart=\(String(format: "%.3f", startSec))s "
                    + "duration=\(String(format: "%.3f", duration))s "
                    + "resumeSeek=\(originSeekApplied ? 1 : 0)")
        }
        guard let videoDuration = DVPlaybackPolicy.renderedDurationMilliseconds(
            of: VortXHLSWindow(segments: [videoSegment])) else {
            buffer.fail("video segment duration could not be rendered")
            return false
        }
        var additionalResources: [VortXHLSSessionSpool.SpillResource] = []
        if let audioResource, audioResource.segmentID == idx, let audioMuxer {
            let audioDuration = audioResource.decodeEnd - audioResource.decodeStart
            guard VortXHLSTargetPolicy.accepts(
                intervalSeconds: audioDuration,
                frozenTargetSeconds: hlsTarget.seconds) else {
                buffer.fail("HLS alternate-audio interval exceeded frozen target before publication")
                return false
            }
            let renderedAudio = VortXHLSSegment(
                id: idx,
                byteOffset: audioResource.byteOffset,
                byteLength: audioResource.byteLength,
                start: audioResource.decodeStart,
                duration: audioDuration)
            guard let milliseconds = DVPlaybackPolicy.renderedDurationMilliseconds(
                of: VortXHLSWindow(segments: [renderedAudio])) else {
                buffer.fail("alternate-audio segment duration could not be rendered")
                return false
            }
            additionalResources.append(.init(
                key: .audio(renditionID: renditionID, segmentID: idx),
                buffer: audioMuxer.buffer,
                offset: audioResource.byteOffset,
                length: audioResource.byteLength,
                durationMilliseconds: milliseconds))
        }
        guard hlsOpenStage.closePrefix(
            openClaim,
            endOffset: endByte,
            key: .video(segmentID: idx),
            durationMilliseconds: videoDuration,
            additionalResources: additionalResources) else {
            buffer.fail("HLS spool admission or durable write failed")
            return false
        }
        hlsLock.lock()
        guard _hlsSegments.count == idx else {
            hlsLock.unlock()
            buffer.fail("HLS segment publication frontier changed during durable staging")
            return false
        }
        _hlsSegments.append(videoSegment)
        hlsLock.unlock()
        onHLSSegmentPublished?(videoSegment)
        if let audioResource, audioResource.segmentID == idx {
            registerAlternateAudioResource(audioResource)
        }
        hlsSegmentStartPacketProven = false
        hlsSegmentStartByte = endByte
        if let audioResource, let audioMuxer {
            _ = audioMuxer.buffer.discardDurablyBackedPrefix(
                before: audioResource.byteOffset + audioResource.byteLength)
        }
        // Early-segment timing breadcrumbs for the mount-deadline trail. These first two one-shot lines retain
        // useful production timing evidence without claiming that either segment alone opens the startup gate.
        if idx <= 1 {
            let elapsed = String(format: "%.1f", Date().timeIntervalSince(mountedAt))
            let media = String(format: "%.2f", duration)
            DiagnosticsLog.log("dv", "hls media segment \(idx) published +\(elapsed)s after mount (\(endByte - segStartByte)B, \(media)s media)")
        }
        return true
    }

    /// Reconciles an audio resource with its already-published video segment. This covers both same-demux-turn
    /// closure and the ordinary case where the straddling audio frame arrives after the video boundary. The
    /// master remains fail-closed until every row's own muxed-init observation finalizes the rendition plan.
    private func publishAlternateAudioResource(_ resource: MultiAudioPolicy.AudioResource) {
        hlsLock.lock()
        let videoExists = resource.segmentID >= 0 && resource.segmentID < _hlsSegments.count
        let muxer = _alternateAudioMuxer
        let renditionID = _alternateAudioPlan?.alternate.id
            ?? _alternateAudioCandidatePlan?.alternate.id ?? 0
        hlsLock.unlock()
        guard let muxer, let hlsSpool else { return }
        if !videoExists {
            // A delayed primary init can keep the matching video boundary in the FIFO after alternate movenc
            // has completed its late-straddling resource. Retain that exact resource with its boundary instead
            // of dropping it; the primary publication path stages and registers the pair once video is proven.
            guard hlsPendingBoundaries.attachPayload(
                resource, toSegmentID: resource.segmentID) else {
                markAlternateAudioFailed(.discontinuity)
                return
            }
            return
        }
        let duration = resource.decodeEnd - resource.decodeStart
        guard VortXHLSTargetPolicy.accepts(
            intervalSeconds: duration,
            frozenTargetSeconds: hlsTarget.seconds) else {
            buffer.fail("HLS alternate-audio interval exceeded frozen target before publication")
            return
        }
        let rendered = VortXHLSSegment(
            id: resource.segmentID,
            byteOffset: resource.byteOffset,
            byteLength: resource.byteLength,
            start: resource.decodeStart,
            duration: duration)
        guard let milliseconds = DVPlaybackPolicy.renderedDurationMilliseconds(
            of: VortXHLSWindow(segments: [rendered])),
              hlsSpool.spill([.init(
                  key: .audio(renditionID: renditionID, segmentID: resource.segmentID),
                  buffer: muxer.buffer,
                  offset: resource.byteOffset,
                  length: resource.byteLength,
                  durationMilliseconds: milliseconds)]) else {
            buffer.fail("alternate-audio HLS backing could not be committed")
            return
        }
        _ = muxer.buffer.discardDurablyBackedPrefix(
            before: resource.byteOffset + resource.byteLength)
        registerAlternateAudioResource(resource)
    }

    /// Register metadata only after the audio bytes are durable. The same-boundary path stages video and audio
    /// in one spool cohort, while the ordinary late-interleave path stages above before reaching this edge.
    private func registerAlternateAudioResource(_ resource: MultiAudioPolicy.AudioResource) {
        var muxerToAbort: VortXAlternateAudioMuxer?
        hlsLock.lock()
        guard _alternateAudioState != .failed,
              resource.segmentID >= 0,
              resource.segmentID < _hlsSegments.count,
              !_alternateAudioResources.contains(where: { $0.segmentID == resource.segmentID }) else {
            hlsLock.unlock()
            return
        }
        _alternateAudioResources.append(resource)
        _alternateAudioResources.sort { $0.segmentID < $1.segmentID }
        if let audioMuxer = _alternateAudioMuxer,
           let audioInit = audioMuxer.initSnapshot() {
            if let finalized = MultiAudioPolicy.finalizeForPublication(
                _alternateAudioCandidatePlan,
                primaryDec3: _primaryDec3Observation,
                alternateDec3: audioMuxer.dec3Observation()),
               updateHLSAuxiliaryBytes(alternateAudioInit: audioInit.count) {
                _alternateAudioPlan = finalized
            } else {
                _alternateAudioPlan = nil
                _alternateAudioState = .failed
                _alternateAudioMuxer = nil
                muxerToAbort = audioMuxer
            }
        }
        hlsLock.unlock()
        if let muxerToAbort {
            muxerToAbort.abort()
            _ = updateHLSAuxiliaryBytes(alternateAudioInit: 0)
            DiagnosticsLog.log(
                "dv", "multi-audio omitted: init admission or mux-specific dec3 observation unavailable")
        }
    }

    /// Build the master-playlist signaling from the FINAL output streams (post extradata repair + DOVI
    /// sanitize/relabel), per Apple's HLS authoring spec for Dolby Vision: P5 advertises CODECS="dvh1.05.LL";
    /// P8.1 advertises the plain HEVC CODECS plus SUPPLEMENTAL-CODECS="dvh1.08.LL/db1p" and VIDEO-RANGE=PQ
    /// (the brand and VIDEO-RANGE are mandatory cross-checks; leaving either out is incorrect).
    private func hlsBuildSignaling(outCtx: UnsafeMutablePointer<AVFormatContext>,
                                   inCtx: UnsafeMutablePointer<AVFormatContext>,
                                   info: SourceInfo, baseVideoOut: Int, baseVideoIn: Int) {
        var videoCodec = "hvc1.2.4.L153.B0"   // safe Main10 default when the hvcC parse fails
        var dvLevel = 0
        var blCompat = info.dvBLCompatId
        var profile = info.dvProfile
        if baseVideoOut >= 0, let vpar = outCtx.pointee.streams[baseVideoOut]?.pointee.codecpar {
            let n = Int(vpar.pointee.nb_coded_side_data)
            if n > 0, let arr = vpar.pointee.coded_side_data {
                for i in 0..<n where arr[i].type == AV_PKT_DATA_DOVI_CONF {
                    if let d = arr[i].data {
                        d.withMemoryRebound(to: AVDOVIDecoderConfigurationRecord.self, capacity: 1) { r in
                            dvLevel = Int(r.pointee.dv_level)
                            blCompat = Int(r.pointee.dv_bl_signal_compatibility_id)
                            profile = Int(r.pointee.dv_profile)
                        }
                    }
                }
            }
            // #147 plain lane: an H.264 base track's extradata is an avcC record, which hevcCodecString's
            // loose header check (version byte 1, length >= 23) could MISPARSE as hvcC, so H.264 takes its
            // own RFC-6381 builder. Inert in `.dolbyVision` mode (the profile guard admits only HEVC-based
            // profiles, so the codec there is always HEVC).
            if vpar.pointee.codec_id == AV_CODEC_ID_H264 {
                videoCodec = Self.avcCodecString(vpar) ?? "avc1.640033"   // generous High@5.1 fallback (CODECS gates selection only)
            } else if let parsed = Self.hevcCodecString(vpar) { videoCodec = parsed }
        }
        var supplemental: String?
        // #147 plain lane: declare NO VIDEO-RANGE (and the profile checks below no-op on dvProfile -1, so no
        // SUPPLEMENTAL-CODECS either). Range-unlabeled is the b170 "lifeboat" shape, empirically proven to
        // always survive AVFoundation's variant filter; an explicit range bought nothing and the PQ default
        // would be a lie for the common SDR H.264 MKV. `.dolbyVision` keeps the exact original PQ default.
        var range: String? = mode == .dolbyVision ? "PQ" : nil
        let lvl = String(format: "%02d", min(max(dvLevel, 1), 13))
        if profile == 5 {
            videoCodec = "dvh1.05.\(lvl)"   // Profile 5 is DV-only (no cross-compatible base layer)
        } else if profile == 8 {
            switch blCompat {
            case 1, 6: supplemental = "dvh1.08.\(lvl)/db1p"                  // HDR10/PQ-compatible base
            case 4:    supplemental = "dvh1.08.\(lvl)/db4h"; range = "HLG"   // HLG-compatible base (8.4)
            default:   supplemental = nil                                    // unknown compat: plain HEVC HDR
            }
        }
        var audio: String?
        for i in 0..<Int(outCtx.pointee.nb_streams) {
            guard let par = outCtx.pointee.streams[i]?.pointee.codecpar,
                  par.pointee.codec_type == AVMEDIA_TYPE_AUDIO else { continue }
            audio = Self.audioCodecString(par.pointee.codec_id)
        }
        let br = Int(inCtx.pointee.bit_rate)
        let bandwidth = br > 0 ? br + br / 4 : 25_000_000   // headroom over the container rate; generous 4K default
        // FRAME-RATE comes from the INPUT base-video stream: parameters_copy never sets the OUTPUT stream's
        // avg_frame_rate, and inCtx must be read at baseVideoIn specifically because a Profile 7 source carries
        // an enhancement-layer video track too, so "the first video stream" is the wrong one.
        let input = (0..<Int(inCtx.pointee.nb_streams)).contains(baseVideoIn)
            ? inCtx.pointee.streams?[baseVideoIn] : nil
        let fps = Self.frameRate(input)
        let transfer: String?
        switch input?.pointee.codecpar?.pointee.color_trc {
        case AVCOL_TRC_SMPTE2084: transfer = "PQ"
        case AVCOL_TRC_ARIB_STD_B67: transfer = "HLG"
        case AVCOL_TRC_BT709, AVCOL_TRC_SMPTE170M: transfer = "SDR"
        default: transfer = nil
        }
        let container = inCtx.pointee.iformat?.pointee.name.flatMap { name in
            strnlen(name, 64) < 64 ? String(validatingCString: name) : nil
        }
        hlsSignaledVideoFrameDuration = fps.isFinite && fps > 0 ? 1 / fps : nil
        let sig = HLSSignaling(videoCodec: videoCodec, supplementalCodec: supplemental, videoRange: range,
                               audioCodec: audio, width: info.width, height: info.height, bandwidth: bandwidth, fps: fps,
                               dolbyVision: mode == .dolbyVision, sourceContainer: container,
                               sourceDolbyVisionProfile: (1...10).contains(info.dvProfile) ? info.dvProfile : nil,
                               sourceTransfer: transfer)
        hlsLock.lock(); _hlsSignaling = sig; hlsLock.unlock()
        DiagnosticsLog.log("dv", "hls signaling codecs=\(videoCodec)\(audio.map { ",\($0)" } ?? "") supplemental=\(supplemental ?? "none") range=\(range ?? "none") fps=\(String(format: "%.3f", fps)) bw=\(bandwidth) dv=\(mode == .dolbyVision)")
    }

    /// RFC 6381 HEVC codec string ("hvc1.2.4.L153.B0") from an hvcC record's profile/tier/level bytes.
    /// Returns nil (caller keeps a safe default) when the extradata is not a parseable hvcC record.
    private static func hevcCodecString(_ par: UnsafeMutablePointer<AVCodecParameters>?) -> String? {
        guard let par, let ex = par.pointee.extradata else { return nil }
        let n = Int(par.pointee.extradata_size)
        guard n >= 23, ex[0] == 1 else { return nil }
        let profileSpace = Int((ex[1] >> 6) & 0x3)
        // general_tier_flag (ex[1] bit 5) is deliberately NOT read: the HLS CODECS tier is FORCED to Main ("L")
        // below (kept as a harmless canonical-form choice; it was NOT the -1002 fix - see the note on the `s` line).
        let profileIdc = ex[1] & 0x1F
        // general_profile_compatibility_flags, bit-reversed then hex, per RFC 6381 (e.g. Main10 -> "4").
        var compat: UInt32 = (UInt32(ex[2]) << 24) | (UInt32(ex[3]) << 16) | (UInt32(ex[4]) << 8) | UInt32(ex[5])
        var reversed: UInt32 = 0
        for _ in 0..<32 { reversed = (reversed << 1) | (compat & 1); compat >>= 1 }
        let level = ex[12]
        // Constraint bytes 6..11 as hex, trailing zero bytes omitted (Apple's examples end ".B0").
        var lastNonZero = -1
        for k in 0..<6 where ex[6 + k] != 0 { lastNonZero = k }
        var constraints: [String] = []
        if lastNonZero >= 0 {
            for k in 0...lastNonZero { constraints.append(String(format: "%X", ex[6 + k])) }
        }
        let spacePrefix = ["", "A", "B", "C"][profileSpace]
        // TIER FORCED TO MAIN ("L"), never High ("H"). This is KEPT, but it is NOT what fixed the DV-remux
        // -1002 - an earlier note here claimed AVFoundation rejects a High-tier base for DV Profile 8.1; a
        // byte-exact off-device bisect (13 cases on the same CoreMedia HLS stack) disproved that. The -1002
        // was AVFoundation's VIDEO-RANGE single-variant filter: an explicit non-SDR VIDEO-RANGE (PQ/HLG)
        // variant is dropped when the output pipeline is not provably HDR at master-parse time, and the master
        // carried exactly ONE variant, so that single drop left ZERO playable variants -> NSURLErrorDomain
        // -1002 / CoreMediaErrorDomain -1002. The bisect proved: an HONEST High-tier "hvc1.2.4.H153.B0" with
        // NO VIDEO-RANGE plays fine (so forced-L was never load-bearing), and a genuine codec-level reject
        // surfaces as AVFoundationErrorDomain -11848 / CoreMediaErrorDomain -15517 ("Cannot Open"), a DIFFERENT
        // signature from -1002. The actual -1002 fix is the range-unlabeled "lifeboat" second variant in
        // VortXRemuxHLSServer.serveMaster (b170), which always survives the filter. Forced-L is retained only
        // because it is proven harmless: CODECS governs only variant SELECTION, the init segment's real hvcC
        // (still truthfully High tier) is what VideoToolbox decodes, and the hardware decodes regardless of the
        // advertised tier. Profile/compat/level/constraints are left exact.
        var s = "hvc1.\(spacePrefix)\(profileIdc).\(String(reversed, radix: 16, uppercase: true)).L\(level)"
        if !constraints.isEmpty { s += "." + constraints.joined(separator: ".") }
        return s
    }

    /// RFC 6381 H.264 codec string ("avc1.640028") from an avcC record's profile / constraint / level bytes
    /// (#147, the plain lane's H.264 base track). avcC layout: [0]=version(1), [1]=AVCProfileIndication,
    /// [2]=profile_compatibility, [3]=AVCLevelIndication, hex-concatenated per RFC 6381. Returns nil (the
    /// caller keeps a generous High@5.1 default) when the extradata is not a parseable avcC record.
    private static func avcCodecString(_ par: UnsafeMutablePointer<AVCodecParameters>?) -> String? {
        guard let par, let ex = par.pointee.extradata else { return nil }
        guard Int(par.pointee.extradata_size) >= 4, ex[0] == 1 else { return nil }
        return String(format: "avc1.%02X%02X%02X", ex[1], ex[2], ex[3])
    }

    /// RFC 6381 codec string for the one mapped audio track (nil = leave it out of CODECS).
    private static func audioCodecString(_ id: AVCodecID) -> String? {
        switch id {
        case AV_CODEC_ID_EAC3: return "ec-3"
        case AV_CODEC_ID_AC3:  return "ac-3"
        case AV_CODEC_ID_AAC:  return "mp4a.40.2"
        case AV_CODEC_ID_MP3:  return "mp4a.40.34"
        case AV_CODEC_ID_FLAC: return "fLaC"
        case AV_CODEC_ID_ALAC: return "alac"
        default: return nil
        }
    }

    // MARK: - Source diagnostics (mirrors MKVRemuxSession)

    /// Audio codecs AVPlayer can decode out of an fMP4 (compared by rawValue), always stream-copied when
    /// present. Everything else (chiefly TrueHD, DTS, Opus, Vorbis, raw PCM variants) is dropped from the map,
    /// UNLESS the source has none of these at all, in which case ONE such track is transcoded in-flight by
    /// `VortXAudioTranscoder`; only a source with no decodable and no transcodable audio fails to libmpv.
    private static let avPlayerDecodableAudio: [AVCodecID.RawValue] = [
        AV_CODEC_ID_AAC.rawValue, AV_CODEC_ID_AC3.rawValue, AV_CODEC_ID_EAC3.rawValue,
        AV_CODEC_ID_ALAC.rawValue, AV_CODEC_ID_MP3.rawValue, AV_CODEC_ID_FLAC.rawValue
    ]

    /// FFmpeg's `AV_PROFILE_EAC3_DDP_ATMOS` (libavcodec/defs.h): the E-AC3 probe sets `codecpar.profile` to
    /// this when the bitstream carries the Dolby Atmos JOC extension. Mirrored as a named literal because
    /// simple `#define` macros do not reliably import through the Libavcodec Swift module map.
    private static let eac3AtmosProfile: Int32 = 30

    /// Preference rank for a stream-copyable audio codec when several tie on channel count: lower is better.
    /// EAC3 carries Dolby Atmos (JOC in its syncframes) so it wins any tie; AC3 (Dolby Digital 5.1) is next;
    /// the lossy / stereo-lossless fallbacks share the bottom. Only consulted AFTER channel count in the
    /// classify scan, so a 6ch AC3 main bed still beats a 2ch EAC3 commentary.
    private static func audioCopyRank(_ id: AVCodecID) -> Int {
        switch id {
        case AV_CODEC_ID_EAC3: return 0
        case AV_CODEC_ID_AC3:  return 1
        default:               return 2
        }
    }

    /// The ISO-639 language tag on a stream ("eng", "ger", ...), lowercased. Read from the demuxer's per-stream
    /// metadata (matroska's Language element, MP4's language atom). NOTE: the matroska demuxer substitutes its
    /// spec default "eng" for a track with no Language element, and MP4 often yields "und", so this rarely
    /// returns "" in practice; what matters for the pick is that all untagged tracks in ONE file share the same
    /// substituted value, so the language key stays a no-op among them (it never spuriously splits them).
    /// Read the source's libav chapter list (start seconds + title) and publish it under hlsLock (Gap 3,
    /// AVPlayer DV parity). `AVChapter.start` is in the chapter's own `time_base`, so convert to seconds; the
    /// title comes from the chapter metadata dictionary ("title"). No-op for a source without chapters, and
    /// fail-soft on any malformed entry (a bad time_base / negative start is skipped, never fatal).
    private func readSourceChapters(_ inCtx: UnsafeMutablePointer<AVFormatContext>) {
        let count = Int(inCtx.pointee.nb_chapters)
        guard count > 0, let list = inCtx.pointee.chapters else { return }
        var out: [(start: Double, title: String)] = []
        for i in 0..<count {
            guard let chapter = list[i] else { continue }
            let tb = chapter.pointee.time_base
            guard tb.den != 0 else { continue }
            let start = Double(chapter.pointee.start) * Double(tb.num) / Double(tb.den)
            guard start.isFinite, start >= 0 else { continue }
            var title = ""
            if let entry = av_dict_get(chapter.pointee.metadata, "title", nil, 0),
               let value = entry.pointee.value {
                title = String(cString: value)
            }
            out.append((start: start, title: title))
        }
        out.sort { $0.start < $1.start }
        guard !out.isEmpty else { return }
        hlsLock.lock(); _chapters = out; hlsLock.unlock()
        VXProbe.log("dv", "remux source chapters: \(out.count)")
    }

    private static func textSubtitleFormat(_ codecID: AVCodecID) -> SubtitleRenditionPolicy.TextFormat? {
        switch codecID {
        case AV_CODEC_ID_SUBRIP: return .subRip
        case AV_CODEC_ID_ASS, AV_CODEC_ID_SSA: return .ass
        case AV_CODEC_ID_MOV_TEXT: return .movText
        case AV_CODEC_ID_WEBVTT: return .webVTT
        case AV_CODEC_ID_TEXT: return .plainText
        // BluRay bitmap subtitles. Accepted only when recognition is available, because the cue text is
        // produced by VortXPGSSubtitleOCR rather than handed over by the demuxer. A BluRay remux carries
        // nothing else, so refusing this is what made those discs show zero subtitle tracks.
        case AV_CODEC_ID_HDMV_PGS_SUBTITLE: return Self.pgsRecognitionEnabled ? .pgs : nil
        default: return nil
        }
    }

    /// Positive bitmap classification for user-facing unavailability text. A nil text parser is not enough:
    /// it can also mean an unknown or unsupported text codec, which must not be mislabeled as an image.
    private static func isKnownBitmapSubtitle(_ codecID: AVCodecID) -> Bool {
        switch codecID {
        case AV_CODEC_ID_DVD_SUBTITLE,
             AV_CODEC_ID_DVB_SUBTITLE,
             AV_CODEC_ID_XSUB,
             AV_CODEC_ID_HDMV_PGS_SUBTITLE:
            return true
        default:
            return false
        }
    }

    /// Advance subtitle completeness from every demuxed stream, not from subtitle arrival. With the feature
    /// off `subtitleCollectors` is empty and no packet timestamp is examined.
    private func observeSubtitleWatermark(packet: UnsafeMutablePointer<AVPacket>,
                                          stream: UnsafeMutablePointer<AVStream>) {
        guard !subtitleCollectors.isEmpty,
              let seconds = Self.packetSeconds(packet, stream: stream),
              seconds >= 0 else { return }
        hlsLock.lock()
        let accepted = _subtitleSettlement.observeGlobalTimestamp(seconds)
        let reason = _subtitleSettlement.invalidationReason
        if !accepted {
            pgsAcceptingPackets = false
            pgsAcceptingCompletions = false
            pgsDrainRequestedAtEOF = false
        }
        let subtitleOCR = accepted ? nil : pgsOCR
        if !accepted {
            pgsPendingSources.removeAll(keepingCapacity: false)
            _subtitleRenditions.removeAll(keepingCapacity: false)
            _subtitleCues.removeAll(keepingCapacity: false)
            subtitleBytesStored.removeAll(keepingCapacity: false)
        }
        hlsLock.unlock()
        if !accepted {
            _ = subtitleOCR?.invalidateAndStop()
            subtitleCollectors.removeAll(keepingCapacity: false)
            _ = updateHLSAuxiliaryBytes(subtitles: 0)
            DiagnosticsLog.log("dv", "subtitles omitted category=\((reason ?? .timelineBounds).rawValue)")
        }
    }

    /// Permanently remove the optional subtitle publication state under the same lock used by server snapshots.
    /// The primary A/V map and buffers are deliberately untouched.
    private func invalidateSubtitles(_ reason: SubtitleRenditionPolicy.InvalidationReason) {
        hlsLock.lock()
        let wasValid = _subtitleSettlement.isValid
        _subtitleSettlement.invalidate(reason)
        _subtitleRenditions.removeAll(keepingCapacity: false)
        _subtitleCues.removeAll(keepingCapacity: false)
        subtitleBytesStored.removeAll(keepingCapacity: false)
        pgsAcceptingPackets = false
        pgsAcceptingCompletions = false
        pgsDrainRequestedAtEOF = false
        pgsPendingSources.removeAll(keepingCapacity: false)
        let subtitleOCR = pgsOCR
        hlsLock.unlock()
        _ = subtitleOCR?.invalidateAndStop()
        subtitleCollectors.removeAll(keepingCapacity: false)
        _ = updateHLSAuxiliaryBytes(subtitles: 0)
        if wasValid {
            DiagnosticsLog.log("dv", "subtitles omitted category=\(reason.rawValue)")
        }
    }

    /// Normal EOF is a two-stage terminal edge: media production stops first, then admitted OCR work settles
    /// asynchronously. ENDLIST and permanent subtitle truth become visible only after both pending registries
    /// are empty. Cancel and feature invalidation never enter this path.
    private func finishHLSAtEOFIfPGSSettled() {
        hlsLock.lock()
        guard pgsDrainRequestedAtEOF,
              pgsPendingSources.isEmpty,
              _subtitleSettlement.pendingCount == 0,
              !_hlsEnded else {
            hlsLock.unlock()
            return
        }
        pgsDrainRequestedAtEOF = false
        pgsAcceptingCompletions = false
        _subtitleSettlement.finish()
        _hlsEnded = true
        hlsLock.unlock()

        settleSubtitleCueTruthAtEOF()
        logSubtitleTallyIfNeeded()
    }

    private func logSubtitleTallyIfNeeded() {
        hlsLock.lock()
        guard !pgsTallyLogged else {
            hlsLock.unlock()
            return
        }
        pgsTallyLogged = true
        let stored = _subtitleCues.reduce(0) { $0 + $1.count }
        let settlementValid = _subtitleSettlement.isValid
        let completed = pgsCompleted
        let timedOut = pgsTimedOut
        let failed = pgsFailed
        let subtitleOCR = pgsOCR
        hlsLock.unlock()

        let arrived = subtitleArrivedPackets.values.reduce(0, +)
        let rejected = subtitleRejectedPackets.values.reduce(0, +)
        let benign = subtitleEmptyPackets.values.reduce(0, +)
        if !subtitleCollectors.isEmpty || arrived > 0 || stored > 0 {
            DiagnosticsLog.log(
                "dv",
                "subtitle cue tally: arrived=\(arrived) rejected=\(rejected) empty=\(benign) stored=\(stored) "
                + "collectors=\(subtitleCollectors.count) valid=\(settlementValid) "
                + "pgsComplete=\(completed) pgsTimeout=\(timedOut) pgsFailed=\(failed) "
                + (subtitleOCR?.summary ?? "pgs-ocr inactive"))
        }
    }

    /// EOF is the only permanent negative proof for one source track. A settled interval may contain no
    /// dialogue, and one rejected packet says nothing about later packets, so neither can disable a picker row.
    private func settleSubtitleCueTruthAtEOF() {
        hlsLock.lock()
        let reachedEOF = _subtitleSettlement.hasReachedEOF
        if reachedEOF {
            for sourceIndex in Array(subtitleCueTruthBySource.keys) {
                guard var truth = subtitleCueTruthBySource[sourceIndex] else { continue }
                truth.settleAtEOF()
                subtitleCueTruthBySource[sourceIndex] = truth
            }
        }
        hlsLock.unlock()
        guard reachedEOF else { return }
        publishSubtitleCueTruthRows()
    }

    /// Publish only availability fields on the existing stable source rows. Rendition cardinality and every
    /// primary video/audio structure remain untouched; a later valid cue can clear the reason on the same row.
    private func publishSubtitleCueTruthRows() {
        var changed: [(sourceIndex: Int, status: SubtitleRenditionPolicy.CueTruthStatus)] = []
        hlsLock.lock()
        let truthBySource = subtitleCueTruthBySource
        _sourceSubtitleTracks = _sourceSubtitleTracks.map { track in
            guard let truth = truthBySource[track.sourceIndex] else { return track }
            let unavailableReason = truth.status == .unavailable
                ? SubtitleRenditionPolicy.cueConversionUnavailableReason : nil
            guard track.unavailableReason != unavailableReason else { return track }
            changed.append((track.sourceIndex, truth.status))
            return VortXEngineProtocol.SubtitleTrack(
                sourceIndex: track.sourceIndex,
                codec: track.codec,
                language: track.language,
                title: track.title,
                isForced: track.isForced,
                delivery: track.delivery,
                renditionIndex: track.renditionIndex,
                unavailableReason: unavailableReason,
                unavailableKind: track.unavailableKind)
        }
        hlsLock.unlock()

        for change in changed {
            let truth = truthBySource[change.sourceIndex]
            DiagnosticsLog.log(
                "dv",
                "subtitle cue truth stream=\(change.sourceIndex) status=\(change.status) "
                + "packets=\(truth?.arrivedPacketCount ?? 0) valid=\(truth?.validCueCount ?? 0)")
        }
    }

    private func rejectSubtitlePacket(sourceIndex: Int,
                                      format: SubtitleRenditionPolicy.TextFormat,
                                      startSeconds: Double?,
                                      durationSeconds: Double,
                                      byteCount: Int,
                                      cause: String) {
        hlsLock.lock()
        let priorRejects = recordSubtitleRejectionLocked(sourceIndex: sourceIndex)
        hlsLock.unlock()

        if priorRejects == 0 {
            let start = startSeconds.map { String(format: "%.3f", $0) } ?? "unknown"
            DiagnosticsLog.log(
                "dv",
                "subtitle cue REJECTED stream=\(sourceIndex) format=\(format) cause=\(cause) "
                + "start=\(start) dur=\(String(format: "%.3f", durationSeconds)) "
                + "bytes=\(byteCount) (first rejection on this stream)")
        }
    }

    /// Caller holds hlsLock. Returns the prior rejection count so only the first producer-side failure logs.
    private func recordSubtitleRejectionLocked(sourceIndex: Int) -> Int {
        let priorRejects = subtitleRejectedPackets[sourceIndex] ?? 0
        subtitleRejectedPackets[sourceIndex] = priorRejects + 1
        if var truth = subtitleCueTruthBySource[sourceIndex] {
            truth.observeRejectedPacket()
            subtitleCueTruthBySource[sourceIndex] = truth
        }
        return priorRejects
    }

    private enum SubtitleCueAppendResult {
        case appended(recoveredUnavailableRow: Bool)
        case inactive
        case storedBound
        case cueCountBound
    }

    /// Caller holds hlsLock. Cue publication, byte accounting, and source truth change as one snapshot.
    ///
    /// W2-C companion dedup (FAIL-260804-07): an animated/karaoke ASS run is authored as many short events
    /// carrying IDENTICAL text once the override blocks are stripped, and each of them lands here as its own
    /// cue. `SubtitleRenditionPolicy.normalizedCues` already coalesces them on the way OUT (the one funnel every
    /// served document passes through), but it re-does that work per served segment over the whole array. This
    /// O(1) guard collapses the run at APPEND time instead: packets arrive in demux (start) order per stream, so
    /// comparing only the LAST stored cue is sound, and extending its end is exactly what pass 1 of the
    /// normalizer would do anyway (same predicate: identical text, intervals overlapping OR touching; the end
    /// only ever grows). Storage stays small, the served documents are unchanged, and no bytes are double
    /// counted: a merged cue stores no new text, so `subtitleBytesStored` / `updateHLSAuxiliaryBytes` (which
    /// feed the spool admission ceiling) must NOT be charged for it.
    private func appendSubtitleCueLocked(_ cue: SubtitleRenditionPolicy.Cue,
                                         renditionID: Int,
                                         sourceIndex: Int) -> SubtitleCueAppendResult {
        guard _subtitleSettlement.isValid,
              renditionID >= 0,
              renditionID < _subtitleCues.count else { return .inactive }
        // Merge BEFORE the count/byte bounds: a continuation of the run stores nothing new, so a rendition that
        // has hit its cue cap can still extend its last cue rather than dropping the continuation outright.
        if let last = _subtitleCues[renditionID].last,
           SubtitleRenditionPolicy.canCoalesce(last, cue),
           cue.start >= last.start,
           cue.start <= last.end,
           cue.end > last.end {
            _subtitleCues[renditionID][_subtitleCues[renditionID].count - 1] =
                SubtitleRenditionPolicy.Cue(start: last.start, end: cue.end, text: last.text,
                                            provenance: last.provenance)
            return .appended(recoveredUnavailableRow: observeValidSubtitleCueLocked(sourceIndex: sourceIndex))
        }
        // An exact duplicate (identical text, no later end) adds nothing to show; count it as a valid cue and
        // store nothing. Same fail-soft direction as the merge: never a rejection, never a new charge.
        if let last = _subtitleCues[renditionID].last,
           SubtitleRenditionPolicy.canCoalesce(last, cue),
           cue.start >= last.start,
           cue.start <= last.end {
            return .appended(recoveredUnavailableRow: observeValidSubtitleCueLocked(sourceIndex: sourceIndex))
        }
        guard _subtitleCues[renditionID].count < Self.maxCuesPerRendition else {
            return .cueCountBound
        }
        let cueBytes = cue.text.utf8.count
        let stored = subtitleBytesStored[renditionID] ?? 0
        guard SubtitleRenditionPolicy.canStore(
            existingBytes: stored,
            incomingBytes: cueBytes) else { return .storedBound }
        let totalStored = subtitleBytesStored.values.reduce(0, +)
        let (nextTotal, overflow) = totalStored.addingReportingOverflow(cueBytes)
        guard !overflow,
              updateHLSAuxiliaryBytes(subtitles: nextTotal) else { return .storedBound }

        _subtitleCues[renditionID].append(cue)
        subtitleBytesStored[renditionID] = stored + cueBytes
        return .appended(recoveredUnavailableRow: observeValidSubtitleCueLocked(sourceIndex: sourceIndex))
    }

    /// Caller holds hlsLock. One valid cue is proof the rendition works, whether it was stored as a new cue or
    /// merged into the previous one; both must move the source's truth identically or a merged run could leave a
    /// working rendition published as unavailable. Returns whether this recovered a previously-unavailable row.
    private func observeValidSubtitleCueLocked(sourceIndex: Int) -> Bool {
        guard var truth = subtitleCueTruthBySource[sourceIndex] else { return false }
        let recoveredUnavailableRow = truth.status == .unavailable
        truth.observeValidCue()
        subtitleCueTruthBySource[sourceIndex] = truth
        return recoveredUnavailableRow
    }

    /// Worker completion never reaches the render or remux producer threads. A timeout, queue eviction, OCR
    /// failure, or late generation loses only that optional cue and always releases its settlement token.
    private func completePGSOCR(_ completion: PGSOCRCompletion) {
        var shouldPublishTruthRecovery = false
        hlsLock.lock()
        let tokenIsPending = _subtitleSettlement.containsPending(token: completion.token)
        guard PGSOCRCompletionPolicy.accepts(
            completion,
            activeEpoch: pgsEpoch,
            tokenIsPending: tokenIsPending,
            generationIsActive: pgsAcceptingCompletions),
            pgsPendingSources[completion.token] == completion.sourceIndex else {
            hlsLock.unlock()
            return
        }
        pgsPendingSources.removeValue(forKey: completion.token)

        var appended = false
        switch completion.outcome {
        case .text(let text):
            if let payload = text.data(using: .utf8),
               let cue = SubtitleRenditionPolicy.cue(
                   payload: payload,
                   format: .pgs,
                   startSeconds: completion.startSeconds,
                   durationSeconds: completion.durationSeconds) {
                switch appendSubtitleCueLocked(
                    cue,
                    renditionID: completion.renditionID,
                    sourceIndex: completion.sourceIndex) {
                case .appended(let recovered):
                    appended = true
                    shouldPublishTruthRecovery = recovered
                    pgsCompleted += 1
                case .inactive, .storedBound, .cueCountBound:
                    pgsFailed += 1
                }
            } else {
                pgsFailed += 1
            }
        case .timedOut:
            pgsTimedOut += 1
        case .failed:
            pgsFailed += 1
        case .empty:
            break
        }
        if !appended {
            _ = recordSubtitleRejectionLocked(sourceIndex: completion.sourceIndex)
        }
        _ = _subtitleSettlement.resolvePending(token: completion.token)
        hlsLock.unlock()

        if shouldPublishTruthRecovery {
            publishSubtitleCueTruthRows()
        }
        finishHLSAtEOFIfPGSSettled()
    }

    /// Decode one collected subtitle packet. Text stays on the producer's cheap parser path. PGS is decoded
    /// into immutable bitmap values and submitted to one bounded worker; Vision never blocks media production.
    private func collectSubtitlePacket(packet: UnsafeMutablePointer<AVPacket>,
                                       inputStream: UnsafeMutablePointer<AVStream>,
                                       inIdx: Int) -> Bool {
        guard let collector = subtitleCollectors[inIdx] else { return false }
        subtitleArrivedPackets[inIdx] = (subtitleArrivedPackets[inIdx] ?? 0) + 1
        hlsLock.lock()
        let settlementValid = _subtitleSettlement.isValid
        let pgsAdmissionOpen = pgsAcceptingPackets
        hlsLock.unlock()
        guard settlementValid else { return true }

        let packetBytes = Int(packet.pointee.size)
        guard SubtitleRenditionPolicy.canDecodePayload(byteCount: packetBytes) else {
            if collector.format == .pgs {
                rejectSubtitlePacket(
                    sourceIndex: inIdx,
                    format: collector.format,
                    startSeconds: nil,
                    durationSeconds: 0,
                    byteCount: packetBytes,
                    cause: "payload-bound")
            } else {
                invalidateSubtitles(.payloadBound)
            }
            return true
        }

        let timeBase = inputStream.pointee.time_base
        guard timeBase.den > 0 else {
            rejectSubtitlePacket(
                sourceIndex: inIdx,
                format: collector.format,
                startSeconds: nil,
                durationSeconds: 0,
                byteCount: packetBytes,
                cause: "invalid-time-base")
            return true
        }
        let timestamp = packet.pointee.pts != AV_NOPTS_VALUE_CONST
            ? packet.pointee.pts : packet.pointee.dts
        let start = timestamp == AV_NOPTS_VALUE_CONST
            ? nil : Double(timestamp) * Double(timeBase.num) / Double(timeBase.den)
        let duration = packet.pointee.duration > 0
            ? Double(packet.pointee.duration) * Double(timeBase.num) / Double(timeBase.den) : 0
        guard let cueStart = start else {
            rejectSubtitlePacket(
                sourceIndex: inIdx,
                format: collector.format,
                startSeconds: nil,
                durationSeconds: duration,
                byteCount: packetBytes,
                cause: "missing-timestamp")
            return true
        }
        guard let bytes = packet.pointee.data else {
            rejectSubtitlePacket(
                sourceIndex: inIdx,
                format: collector.format,
                startSeconds: cueStart,
                durationSeconds: duration,
                byteCount: packetBytes,
                cause: "missing-payload")
            return true
        }
        if collector.format == .pgs {
            guard pgsAdmissionOpen,
                  let codecpar = inputStream.pointee.codecpar,
                  let pgsOCR else { return true }
            let token = nextPGSToken
            nextPGSToken &+= 1
            if nextPGSToken == 0 { nextPGSToken = 1 }
            let work: PGSOCRWorkItem
            switch pgsOCR.prepare(
                packet: packet,
                parameters: codecpar,
                streamIndex: inIdx,
                renditionID: collector.renditionID,
                token: token,
                startSeconds: cueStart,
                durationSeconds: duration) {
            case .prepared(let item):
                work = item
            case .empty, .dropped:
                // BENIGN, not a rejection: a clear-screen/erase composition (num_rects==0), a Vision empty-OCR
                // outcome (bitmap fine, no text), or a worker-backpressure drop. Tally these apart so the reject
                // count is not inflated by normal PGS traffic (they were ~50% of it).
                subtitleEmptyPackets[inIdx] = (subtitleEmptyPackets[inIdx] ?? 0) + 1
                return true
            case .rejected:
                rejectSubtitlePacket(
                    sourceIndex: inIdx,
                    format: collector.format,
                    startSeconds: cueStart,
                    durationSeconds: duration,
                    byteCount: packetBytes,
                    cause: "ocr-prepare")
                return true
            }

            hlsLock.lock()
            let registered = pgsAcceptingPackets
                && pgsAcceptingCompletions
                && _subtitleSettlement.registerPending(
                    token: token,
                    timestamp: work.startSeconds)
            if registered { pgsPendingSources[token] = inIdx }
            let registrationFailure = _subtitleSettlement.invalidationReason
            hlsLock.unlock()
            guard registered else {
                if let registrationFailure {
                    invalidateSubtitles(registrationFailure)
                } else {
                    rejectSubtitlePacket(
                        sourceIndex: inIdx,
                        format: collector.format,
                        startSeconds: work.startSeconds,
                        durationSeconds: work.durationSeconds,
                        byteCount: packetBytes,
                        cause: "ocr-retired")
                }
                return true
            }

            let submission = pgsOCR.submit(work)
            hlsLock.lock()
            for droppedToken in submission.droppedTokens {
                if let sourceIndex = pgsPendingSources.removeValue(forKey: droppedToken) {
                    _ = recordSubtitleRejectionLocked(sourceIndex: sourceIndex)
                }
                _ = _subtitleSettlement.resolvePending(token: droppedToken)
            }
            if !submission.accepted {
                pgsPendingSources.removeValue(forKey: token)
                _ = recordSubtitleRejectionLocked(sourceIndex: inIdx)
                _ = _subtitleSettlement.resolvePending(token: token)
            }
            hlsLock.unlock()
            return true
        }

        hlsLock.lock()
        let stored = subtitleBytesStored[collector.renditionID] ?? 0
        hlsLock.unlock()
        guard SubtitleRenditionPolicy.canStore(existingBytes: stored, incomingBytes: packetBytes) else {
            invalidateSubtitles(.storedBound)
            return true
        }
        let payload = Data(bytes: bytes, count: packetBytes)
        guard let cue = SubtitleRenditionPolicy.cue(
            payload: payload,
            format: collector.format,
            startSeconds: cueStart,
            durationSeconds: duration) else {
            rejectSubtitlePacket(
                sourceIndex: inIdx,
                format: collector.format,
                startSeconds: cueStart,
                durationSeconds: duration,
                byteCount: packetBytes,
                cause: "parse")
            return true
        }

        hlsLock.lock()
        let appendResult = appendSubtitleCueLocked(
            cue,
            renditionID: collector.renditionID,
            sourceIndex: inIdx)
        hlsLock.unlock()
        switch appendResult {
        case .appended(let recovered):
            if recovered { publishSubtitleCueTruthRows() }
        case .inactive:
            break
        case .storedBound:
            invalidateSubtitles(.storedBound)
        case .cueCountBound:
            invalidateSubtitles(.cueCountBound)
        }
        return true
    }

    private static func streamLanguage(_ stream: UnsafeMutablePointer<AVStream>) -> String {
        guard let entry = av_dict_get(stream.pointee.metadata, "language", nil, 0),
              let value = entry.pointee.value else { return "" }
        return String(cString: value).lowercased()
    }

    private static func streamMetadata(_ stream: UnsafeMutablePointer<AVStream>, key: String) -> String {
        guard let entry = av_dict_get(stream.pointee.metadata, key, nil, 0),
              let value = entry.pointee.value else { return "" }
        return String(cString: value)
    }

    /// Per-session tally of Profile-7 -> 8.1 RPU conversion outcomes, logged once at mux exit so a DV source
    /// that mounts but still demotes to mpv reveals WHERE it broke: converted>0 with fellBack==0 means libdovi
    /// did its job (the failure is downstream in AVPlayer); fellBack>0 means libdovi rejected the RPU (the real
    /// DV blocker, needs a libdovi/RPU fix); both zero means no RPU NAL was ever walked (an nalLengthSize or
    /// bitstream-shape problem, cross-check the classify line).
    struct RPUConvStats {
        var rpuConverted = 0
        var rpuFellBack = 0
        var elDropped = 0
        var pktBailed = 0
    }

    struct SourceInfo {
        var videoCodec: String = "?"
        var dvProfile: Int = -1
        var dvBLCompatId: Int = -1
        var width: Int = 0
        var height: Int = 0
        var mappedStreams: Int = 0
    }

    /// Apply the HTTP protocol options libmpv uses so the remux open survives debrid CDN quirks (chunked
    /// slow-start, mid-stream redirects, transient resets) that make a plain FFmpeg open time out (rc=-60) on a
    /// URL libmpv plays fine. Set on the same AVDictionary handed to avformat_open_input. Unknown keys on an
    /// older protocol build are simply left in the dict, never fatal.
    private static func applyDebridHTTPResilience(_ opts: inout OpaquePointer?) {
        av_dict_set(&opts, "reconnect", "1", 0)
        av_dict_set(&opts, "reconnect_streamed", "1", 0)
        av_dict_set(&opts, "reconnect_on_network_error", "1", 0)
        // The bundled FFmpeg 9 HTTP protocol exposes both aggregate controls.  Keep recovery inside the one
        // valid AVIO context, but do not let a dead upstream multiply the 10-second rw_timeout through an
        // unbounded reconnect ladder while the local HLS item waits at its published tail.
        av_dict_set(&opts, "reconnect_max_retries", "1", 0)
        av_dict_set(&opts, "reconnect_delay_total_max", "5", 0) // seconds across one reconnect episode
        av_dict_set(&opts, "reconnect_delay_max", "5", 0)          // seconds
        av_dict_set(&opts, "multiple_requests", "1", 0)            // persistent connection across redirect+range
    }

    private static func readDoVi(_ par: UnsafeMutablePointer<AVCodecParameters>?, into info: inout SourceInfo) {
        guard let par else { return }
        let n = Int(par.pointee.nb_coded_side_data)
        guard n > 0, let arr = par.pointee.coded_side_data else { return }
        for i in 0..<n {
            let sd = arr[i]
            if sd.type == AV_PKT_DATA_DOVI_CONF, let data = sd.data {
                data.withMemoryRebound(to: AVDOVIDecoderConfigurationRecord.self, capacity: 1) { rec in
                    info.dvProfile = Int(rec.pointee.dv_profile)
                    info.dvBLCompatId = Int(rec.pointee.dv_bl_signal_compatibility_id)
                }
                return
            }
        }
    }

    private static func codecName(_ id: AVCodecID) -> String {
        if let c = avcodec_get_name(id) { return String(cString: c) }
        return "?"
    }

    // MARK: - Dolby Vision Profile 7 -> 8.1 conversion (libdovi)

    /// HEVC NAL unit types we care about for DV. The RPU (Dolby's mapping metadata) rides in an UNSPEC62 NAL;
    /// the enhancement-layer sublayer (in a SINGLE-TRACK Profile 7 stream) rides in UNSPEC63. Type is bits 6..1
    /// of the first NAL header byte: `(byte0 >> 1) & 0x3F`.
    private static let hevcNalTypeDoViRPU: UInt8 = 62   // UNSPEC62: Dolby Vision RPU
    private static let hevcNalTypeDoViEL: UInt8 = 63    // UNSPEC63: Dolby Vision enhancement-layer sublayer

    /// libdovi conversion mode 2: "Converts the RPU to be profile 8.1 compatible ... handles source profiles
    /// 5, 7 and 8" (both luma and chroma mapping curves set to no-op). This is the mode that makes a Profile 7
    /// RPU decodable by AVPlayer/VideoToolbox as single-layer 8.1.
    private static let dolbyConvertModeProfile81: UInt8 = 2

    /// Read the HEVC NAL length-prefix size (1, 2, or 4 bytes) from the base track's hvcC extradata. In an
    /// hvcC record byte 21 holds `lengthSizeMinusOne` in its low two bits. Falls back to 4 (the near-universal
    /// value FFmpeg's matroska demuxer emits) when extradata is absent, too short, or not an hvcC record.
    private static func hevcNalLengthSize(_ par: UnsafeMutablePointer<AVCodecParameters>?) -> Int {
        guard let par, let ex = par.pointee.extradata else { return 4 }
        let n = Int(par.pointee.extradata_size)
        // hvcC starts with configurationVersion (1) and needs at least 23 bytes to reach the length-size byte.
        guard n >= 23, ex[0] == 1 else { return 4 }
        let size = Int(ex[21] & 0x03) + 1
        return (size == 1 || size == 2 || size == 4) ? size : 4
    }

    private static func videoPacketFormat(
        _ par: UnsafeMutablePointer<AVCodecParameters>,
        codec: VortXVideoIDRClassifier.Codec
    ) -> VortXVideoIDRClassifier.PacketFormat {
        if let bytes = par.pointee.extradata {
            let count = Int(par.pointee.extradata_size)
            if count >= 3, bytes[0] == 0, bytes[1] == 0,
               bytes[2] == 1 || (count >= 4 && bytes[2] == 0 && bytes[3] == 1) {
                return .annexB
            }
            if codec == .h264, count >= 5, bytes[0] == 1 {
                let size = Int(bytes[4] & 0x03) + 1
                if size == 1 || size == 2 || size == 4 { return .lengthPrefixed(size) }
            }
        }
        return .lengthPrefixed(codec == .hevc ? hevcNalLengthSize(par) : 4)
    }

    // MARK: - hvc1 extradata validation + repair (the "Cannot Open" empty-hvcC guard)

    /// What `checkHvc1Extradata` learned about a base-video extradata buffer. `eligible` means the shipped
    /// libavformat 62's ff_isom_write_hvcc (with ps_array_completeness=1, which movenc passes for the 'hvc1'
    /// tag) can build a VALID hvcC box from it; the counts and form feed the diagnostics lines either way.
    struct Hvc1ExtradataCheck {
        var eligible = false
        var form = "absent"      // "absent" | "hvcC" | "annexB" | "unknown"
        var size = 0
        var vps = 0
        var sps = 0
        var pps = 0
    }

    /// Mirror EXACTLY what libavformat 62's hevc.c enforces before it will write a non-empty hvcC for an
    /// 'hvc1' sample entry: extradata present and >= 6 bytes; either Annex-B form (a raw 00 00 01 /
    /// 00 00 00 01 start code, from which hevc.c builds a complete hvcC itself) or hvcC form
    /// (configurationVersion 1, >= 23 bytes) whose parameter-set arrays carry AT LEAST one VPS (NAL type 32),
    /// one SPS (33), and one PPS (34); with array-completeness required, hevc.c rejects a record missing any
    /// of the three, and movenc then swallows that error and writes an 8-byte EMPTY hvcC AVPlayer cannot
    /// open. Every read is bounds-checked; a malformed walk simply reports ineligible (fail-soft, never a
    /// crash).
    private static func checkHvc1Extradata(_ par: UnsafeMutablePointer<AVCodecParameters>?) -> Hvc1ExtradataCheck {
        var c = Hvc1ExtradataCheck()
        guard let par, let ex = par.pointee.extradata else { return c }
        let n = Int(par.pointee.extradata_size)
        c.size = n
        guard n >= 6 else { return c }   // hevc.c: size < 6 is AVERROR_INVALIDDATA outright
        if (ex[0] == 0 && ex[1] == 0 && ex[2] == 1)
            || (ex[0] == 0 && ex[1] == 0 && ex[2] == 0 && ex[3] == 1) {
            c.form = "annexB"
            c.eligible = true   // hevc.c parses the raw NALs and builds the complete hvcC itself
            return c
        }
        guard ex[0] == 1 else { c.form = "unknown"; return c }
        c.form = "hvcC"
        guard n >= 23 else { return c }
        // Walk the parameter-set arrays: byte 22 = numOfArrays; each array = 1 byte (completeness bit + NAL
        // type in the low 6 bits), a 2-byte NALU count, then per-NALU a 2-byte length + payload.
        let numArrays = Int(ex[22])
        var pos = 23
        for _ in 0..<numArrays {
            guard pos + 3 <= n else { return c }
            let nalType = ex[pos] & 0x3F
            let numNalus = (Int(ex[pos + 1]) << 8) | Int(ex[pos + 2])
            pos += 3
            for _ in 0..<numNalus {
                guard pos + 2 <= n else { return c }
                let len = (Int(ex[pos]) << 8) | Int(ex[pos + 1])
                pos += 2
                guard len > 0, pos + len <= n else { return c }
                switch nalType {
                case 32: c.vps += 1
                case 33: c.sps += 1
                case 34: c.pps += 1
                default: break
                }
                pos += len
            }
        }
        c.eligible = c.vps > 0 && c.sps > 0 && c.pps > 0
        return c
    }

    /// Harvest the raw VPS/SPS/PPS NALs out of ONE length-prefixed base-video access unit. A
    /// parameter-sets-in-band stream repeats all three ahead of its IDR slice in the very first access unit,
    /// which the DV pre-scan already prebuffers seek-free. Returns nil unless the walk parses cleanly
    /// end-to-end AND finds at least one of each parameter set, so a misaligned or Annex-B-framed packet can
    /// never smuggle garbage into the output extradata (fail-soft: the caller then demotes to libmpv).
    /// The NALs feed `buildRepairedHvcC`, never Annex-B extradata (see the repair-site comment for why).
    private static func harvestParameterSets(_ pkt: UnsafeMutablePointer<AVPacket>, nalLengthSize: Int)
        -> (nals: [(type: UInt8, bytes: [UInt8])], vps: Int, sps: Int, pps: Int)? {
        guard let src = pkt.pointee.data else { return nil }
        let total = Int(pkt.pointee.size)
        guard total > nalLengthSize, nalLengthSize >= 1, nalLengthSize <= 4 else { return nil }
        var out: [(type: UInt8, bytes: [UInt8])] = []
        var vps = 0, sps = 0, pps = 0
        var pos = 0
        while pos + nalLengthSize <= total {
            var nalLen = 0
            for k in 0..<nalLengthSize { nalLen = (nalLen << 8) | Int(src[pos + k]) }
            let nalStart = pos + nalLengthSize
            guard nalLen > 0, nalStart + nalLen <= total else { return nil }   // malformed walk: no harvest
            let nalType = (src[nalStart] >> 1) & 0x3F
            if nalType == 32 || nalType == 33 || nalType == 34 {
                out.append((type: nalType, bytes: Array(UnsafeBufferPointer(start: src + nalStart, count: nalLen))))
                switch nalType {
                case 32: vps += 1
                case 33: sps += 1
                default: pps += 1
                }
            }
            pos = nalStart + nalLen
        }
        guard pos == total, vps > 0, sps > 0, pps > 0 else { return nil }
        return (out, vps, sps, pps)
    }

    /// Build a complete hvcC record by grafting the harvested in-band parameter sets onto the SOURCE hvcC's
    /// header fields (bytes 0..21: configurationVersion through lengthSizeMinusOne, which the WEB-DL-derived
    /// MKVs this repairs carry correctly even when their parameter-set arrays are empty). Each array is
    /// written with array_completeness=1, matching what movenc requires for the 'hvc1' sample entry. Returns
    /// nil (the caller then fails fast to libmpv) when the source extradata is not an hvcC record to begin
    /// with; building the header fields from scratch would need a full SPS bit parse, and no such source has
    /// been observed on this lane.
    private static func buildRepairedHvcC(source: UnsafeMutablePointer<AVCodecParameters>?,
                                          nals: [(type: UInt8, bytes: [UInt8])]) -> [UInt8]? {
        guard let source, let ex = source.pointee.extradata else { return nil }
        let n = Int(source.pointee.extradata_size)
        guard n >= 23, ex[0] == 1, !nals.isEmpty else { return nil }
        var out = [UInt8](UnsafeBufferPointer(start: ex, count: 22))   // header bytes 0..21 verbatim
        let grouped = Dictionary(grouping: nals, by: { $0.type })
        let arrayTypes: [UInt8] = [32, 33, 34].filter { grouped[$0] != nil }   // VPS, SPS, PPS in spec order
        out.append(UInt8(arrayTypes.count))                            // numOfArrays
        for t in arrayTypes {
            let list = grouped[t] ?? []
            guard list.count <= 0xFFFF else { return nil }
            out.append(0x80 | t)                                       // array_completeness=1 + NAL unit type
            out.append(UInt8((list.count >> 8) & 0xFF)); out.append(UInt8(list.count & 0xFF))
            for nal in list {
                guard nal.bytes.count <= 0xFFFF else { return nil }
                out.append(UInt8((nal.bytes.count >> 8) & 0xFF)); out.append(UInt8(nal.bytes.count & 0xFF))
                out.append(contentsOf: nal.bytes)
            }
        }
        return out
    }

    /// Replace the output codecpar's extradata with `bytes` (an av_malloc'd copy, zero-padded by
    /// AV_INPUT_BUFFER_PADDING_SIZE as libav readers over-read the tail). The old buffer, which
    /// avcodec_parameters_copy av_malloc'd, is freed; the new one is owned by the codecpar and freed with the
    /// output context. Returns false (leaving the codecpar untouched) only on allocation failure.
    private static func installExtradata(_ par: UnsafeMutablePointer<AVCodecParameters>?, _ bytes: [UInt8]) -> Bool {
        guard let par, !bytes.isEmpty else { return false }
        let size = bytes.count
        guard let dst = av_malloc(size + AV_INPUT_BUFFER_PADDING_SIZE_CONST)?
            .assumingMemoryBound(to: UInt8.self) else { return false }
        bytes.withUnsafeBufferPointer { buf in
            if let b = buf.baseAddress { memcpy(dst, b, size) }
        }
        memset(dst + size, 0, AV_INPUT_BUFFER_PADDING_SIZE_CONST)
        if let old = par.pointee.extradata { av_free(old) }
        par.pointee.extradata = dst
        par.pointee.extradata_size = Int32(size)
        return true
    }

    /// Sanitize the OUTPUT stream's DOVI configuration side-data record so FFmpeg's mov muxer writes a `dvvC`
    /// box AVPlayer's strict open-time parser accepts. Forces only the structural fields that every file which
    /// opens today already carries and that can only repair a malformed box, never break a conformant one:
    /// movenc's DoVi validation wants a complete, internally-consistent record (dv_version_major must be 1 and
    /// dv_level non-zero or mov_init can EINVAL), and a single-layer P5/P8 (or converted P7) source has no
    /// enhancement layer (so el_present must be 0; hybrid dovi_tool injects sometimes leave it set on a Profile
    /// 8 source, which this clears). These are proven no-ops on a conformant source and corrective on a
    /// malformed one.
    ///
    /// `dv_md_compression` is deliberately NOT forced on the stream-copy lane. It is only zeroed under
    /// `relabelProfile81` (the Profile 7 -> 8.1 conversion), where the per-packet RPU is actually rewritten to
    /// an uncompressed Profile 8.1 bitstream, so a NONE box is the correct, consistent label. On the P5/P8
    /// stream-copy lane the RPU rides through byte-for-byte, so we keep the source md_compression: the common
    /// rip already reads NONE (byte-identical to before), and a rare metadata-compressed source keeps a box
    /// that agrees with its untouched bitstream instead of a NONE box that would lie about it. `relabelProfile81`
    /// additionally relabels the record Profile 8 / BL-compatible so the box agrees with the converted
    /// bitstream; the P5/P8 stream-copy lanes keep their source profile + compatibility id.
    ///
    /// Mutates the existing `AV_PKT_DATA_DOVI_CONF` record that `avcodec_parameters_copy` already duplicated
    /// onto the output codecpar (the buffer is output-owned, so an in-place edit is safe). No-op if the source
    /// carried no DOVI side data; that in-band-only case is handled by `attachSyntheticDoVi`, which builds and
    /// attaches a conformant record so the muxer has one to write the dvvC box + dby1 brand from.
    private static func sanitizeOutputDoVi(_ par: UnsafeMutablePointer<AVCodecParameters>?, relabelProfile81: Bool) {
        guard let par else { return }
        let n = Int(par.pointee.nb_coded_side_data)
        guard n > 0, let arr = par.pointee.coded_side_data else { return }
        for i in 0..<n where arr[i].type == AV_PKT_DATA_DOVI_CONF {
            guard let data = arr[i].data,
                  Int(arr[i].size) >= MemoryLayout<AVDOVIDecoderConfigurationRecord>.size else { return }
            data.withMemoryRebound(to: AVDOVIDecoderConfigurationRecord.self, capacity: 1) { rec in
                rec.pointee.dv_version_major = 1
                rec.pointee.dv_version_minor = 0
                rec.pointee.dv_level = max(rec.pointee.dv_level, 1)   // keep the source level, never 0
                rec.pointee.el_present_flag = 0                 // no lane maps or keeps an enhancement layer
                rec.pointee.rpu_present_flag = 1
                rec.pointee.bl_present_flag = 1
                if relabelProfile81 {
                    // convertP7 ONLY: the RPU is rewritten to uncompressed Profile 8.1, so the box must read
                    // NONE to match. The stream-copy lane deliberately preserves the source md_compression
                    // (see the doc comment) so a metadata-compressed RPU is never mislabeled NONE.
                    rec.pointee.dv_md_compression = UInt8(AV_DOVI_COMPRESSION_NONE.rawValue)
                    rec.pointee.dv_profile = 8
                    rec.pointee.dv_bl_signal_compatibility_id = 1   // BL-compatible (HDR10 base)
                }
            }
            return
        }
    }

    /// True when the output codecpar already carries an AV_PKT_DATA_DOVI_CONF record (a container dvcC/dvvC that
    /// `avcodec_parameters_copy` duplicated onto it). When this is false the source signalled DV only through
    /// in-band RPUs and `attachSyntheticDoVi` must build the record the mov muxer needs.
    private static func hasDoViSideData(_ par: UnsafeMutablePointer<AVCodecParameters>?) -> Bool {
        guard let par, let arr = par.pointee.coded_side_data else { return false }
        let n = Int(par.pointee.nb_coded_side_data)
        for i in 0..<n where arr[i].type == AV_PKT_DATA_DOVI_CONF { return true }
        return false
    }

    /// Synthesize and attach an AV_PKT_DATA_DOVI_CONF record for a source whose Dolby Vision was carried only as
    /// in-band HEVC RPUs (no container dvcC/dvvC). movenc writes the dvvC box and the dby1 brand from this
    /// record, so attaching it is what makes AVPlayer engage true DV instead of decoding the base layer as
    /// HDR10. Built already-conformant (single-layer, RPU present, uncompressed) so no later sanitize pass is
    /// needed. `av_dovi_alloc` allocates the struct (its size is not part of the public ABI) and
    /// `av_packet_side_data_add` takes ownership of that av_malloc'd block on success, so the record is freed
    /// here only when the add fails.
    static func attachSyntheticDoVi(_ par: UnsafeMutablePointer<AVCodecParameters>?,
                                    profile: Int, width: Int, height: Int, fps: Double) -> Bool {
        guard let par else { return false }
        var recSize = 0
        guard let rec = av_dovi_alloc(&recSize) else {
            DiagnosticsLog.log("dv", "synthetic dvvC record: av_dovi_alloc failed")
            return false
        }
        guard recSize > 0 else { av_free(rec); return false }
        rec.pointee.dv_version_major = 1
        rec.pointee.dv_version_minor = 0
        rec.pointee.dv_profile = UInt8(max(0, min(profile, 255)))
        rec.pointee.dv_level = doViLevel(width: width, height: height, fps: fps)
        rec.pointee.rpu_present_flag = 1
        rec.pointee.el_present_flag = 0     // no lane maps or keeps an enhancement layer
        rec.pointee.bl_present_flag = 1
        // Base-layer compatibility: Profile 5 is DV-only (0); a converted-P7 or native P8 base is HDR10/PQ
        // compatible (1). blCompat cannot be recovered from libdovi (DoviRpuDataHeader exposes only
        // guessed_profile), so the one case the default 1 would mislabel, a hypothetical in-band-only 8.4/HLG
        // source, is disambiguated by the demuxer's transfer characteristic: ARIB STD-B67 (VUI transfer 18)
        // means HLG, which is blCompat 4 and makes hlsBuildSignaling emit db4h + VIDEO-RANGE HLG. When the
        // source leaves the transfer unspecified the PQ default stands, correct for every mainstream rip.
        var blCompat: UInt8 = profile == 5 ? 0 : 1
        if profile != 5, par.pointee.color_trc == AVCOL_TRC_ARIB_STD_B67 { blCompat = 4 }
        rec.pointee.dv_bl_signal_compatibility_id = blCompat
        rec.pointee.dv_md_compression = UInt8(AV_DOVI_COMPRESSION_NONE.rawValue)
        if av_packet_side_data_add(&par.pointee.coded_side_data, &par.pointee.nb_coded_side_data,
                                   AV_PKT_DATA_DOVI_CONF, rec, recSize, 0) == nil {
            av_free(rec)
            DiagnosticsLog.log("dv", "synthetic dvvC record: side-data add failed (record freed)")
            return false
        } else {
            DiagnosticsLog.log("dv", "synthesized dvvC record for in-band-only DV source: profile=\(rec.pointee.dv_profile) level=\(rec.pointee.dv_level) blCompat=\(blCompat)")
            return true
        }
    }

    /// Dolby Vision `dv_level` from the output resolution and frame rate (ISOBMFF spec ladder). The level rises
    /// with pixel rate; the boundaries are the documented (resolution, fps) tiers: 1080p24=3 ... 2160p24=6,
    /// 2160p30=7, 2160p60=9. Used only when synthesizing a record for an in-band-only source (a container
    /// record already carries its own level).
    private static func doViLevel(width: Int, height: Int, fps: Double) -> UInt8 {
        let dim = max(width, height)
        let f = fps > 0 ? fps : 24
        switch dim {
        case ...1280: return f <= 24 ? 1 : 2
        case ...2048: return f <= 24 ? 3 : (f <= 30 ? 4 : 5)
        case ...4096: return f <= 24 ? 6 : (f <= 30 ? 7 : (f <= 48 ? 8 : (f <= 60 ? 9 : 10)))
        default:      return f <= 24 ? 11 : (f <= 30 ? 12 : 13)
        }
    }

    /// The base video track's frame rate in fps, read from the INPUT stream. `avcodec_parameters_copy` copies
    /// codecpar only, never avg_frame_rate, so the OUTPUT stream's rate stays 0/0 and the input stream is the
    /// one authority. Prefers avg_frame_rate, falls back to r_frame_rate, and returns 0 when neither is known.
    private static func frameRate(_ stream: UnsafeMutablePointer<AVStream>?) -> Double {
        guard let stream else { return 0 }
        let avg = stream.pointee.avg_frame_rate
        if avg.num > 0, avg.den > 0 { return Double(avg.num) / Double(avg.den) }
        let r = stream.pointee.r_frame_rate
        if r.num > 0, r.den > 0 { return Double(r.num) / Double(r.den) }
        return 0
    }

    /// Detect the Dolby Vision profile from an IN-BAND HEVC RPU when the container carried no DOVI config. Walks
    /// one base-video access unit's length-prefixed NALs; on the FIRST UNSPEC62 (type 62) RPU it parses the RPU
    /// with libdovi and returns its `guessed_profile` (5/7/8...). Returns -1 when the packet has no parseable RPU.
    /// SEEK-FREE and side-effect-free: reads the packet bytes only, never advances the demuxer or mutates the
    /// packet. Mirrors the NAL walk + memory pattern of `convertPacketRPUToProfile81`; uses only libdovi symbols
    /// already linked (dovi_parse_unspec62_nalu / dovi_rpu_get_header / guessed_profile / free).
    private static func inBandDoViProfile(_ pkt: UnsafeMutablePointer<AVPacket>, nalLengthSize: Int) -> Int {
        guard let src = pkt.pointee.data else { return -1 }
        let total = Int(pkt.pointee.size)
        guard total > nalLengthSize, nalLengthSize >= 1, nalLengthSize <= 4 else { return -1 }
        var pos = 0
        while pos + nalLengthSize <= total {
            var nalLen = 0
            for k in 0..<nalLengthSize { nalLen = (nalLen << 8) | Int(src[pos + k]) }
            let nalStart = pos + nalLengthSize
            guard nalLen > 0, nalStart + nalLen <= total else { return -1 }
            let nalType = (src[nalStart] >> 1) & 0x3F
            if nalType == hevcNalTypeDoViRPU {
                return src.withMemoryRebound(to: UInt8.self, capacity: total) { base -> Int in
                    guard let rpu = dovi_parse_unspec62_nalu(base + nalStart, nalLen) else { return -1 }
                    defer { dovi_rpu_free(rpu) }
                    guard let hdr = dovi_rpu_get_header(rpu) else { return -1 }
                    defer { dovi_rpu_free_header(hdr) }
                    return Int(hdr.pointee.guessed_profile)
                }
            }
            pos = nalStart + nalLen
        }
        return -1
    }

    /// Convert the Dolby Vision RPU inside one base-layer HEVC packet from Profile 7 to Profile 8.1, in place,
    /// and drop any in-band enhancement-layer (UNSPEC63) NAL. Walks the length-prefixed access unit, and for
    /// each NAL either passes it through, converts it (the UNSPEC62 RPU), or drops it (the UNSPEC63 EL). The
    /// packet's data buffer is replaced with the rebuilt access unit via `av_packet_from_data`.
    ///
    /// On failure the original packet remains intact, but false prohibits the caller from muxing it under
    /// the P8.1 output configuration. A valid access unit without DV NALs remains an unchanged success.
    static func convertPacketRPUToProfile81(_ pkt: UnsafeMutablePointer<AVPacket>, nalLengthSize: Int,
                                           stats: inout RPUConvStats) -> Bool {
        guard let src = pkt.pointee.data else { stats.pktBailed += 1; return false }
        let total = Int(pkt.pointee.size)
        guard total > nalLengthSize, nalLengthSize >= 1, nalLengthSize <= 4 else {
            stats.pktBailed += 1
            return false
        }

        var out = [UInt8]()
        out.reserveCapacity(total)
        var changed = false
        var pos = 0
        while pos + nalLengthSize <= total {
            // Read the big-endian NAL length prefix.
            var nalLen = 0
            for k in 0..<nalLengthSize { nalLen = (nalLen << 8) | Int(src[pos + k]) }
            let nalStart = pos + nalLengthSize
            // A corrupt/misaligned length means we no longer understand the bitstream: abandon the edit and
            // leave the ORIGINAL packet untouched rather than emit a truncated access unit.
            guard nalLen >= 2, nalStart + nalLen <= total else { stats.pktBailed += 1; return false }
            let nalType = (src[nalStart] >> 1) & 0x3F

            if nalType == hevcNalTypeDoViEL {
                // Drop the in-band enhancement-layer sublayer NAL (single-track Profile 7); the base layer plus
                // the converted RPU is what AVPlayer decodes.
                changed = true
                stats.elDropped += 1
            } else if nalType == hevcNalTypeDoViRPU {
                // Convert the RPU NAL (its 2-byte header 0x7C 0x01 is exactly the escaped UNSPEC62 prefix
                // libdovi expects) to Profile 8.1 and re-emit it length-prefixed. Original P7 metadata is not
                // compatible with the output's P8.1 declaration, so conversion failure rejects this packet.
                let converted: [UInt8]? = src.withMemoryRebound(to: UInt8.self, capacity: total) { base -> [UInt8]? in
                    guard let rpu = dovi_parse_unspec62_nalu(base + nalStart, nalLen) else { return nil }
                    defer { dovi_rpu_free(rpu) }
                    guard dovi_convert_rpu_with_mode(rpu, dolbyConvertModeProfile81) == 0 else { return nil }
                    guard let written = dovi_write_unspec62_nalu(rpu) else { return nil }
                    defer { dovi_data_free(written) }
                    guard let wdata = written.pointee.data, written.pointee.len > 0 else { return nil }
                    return Array(UnsafeBufferPointer(start: wdata, count: Int(written.pointee.len)))
                }
                if let newNal = converted {
                    guard UInt64(newNal.count) < (UInt64(1) << (8 * nalLengthSize)) else {
                        stats.pktBailed += 1
                        return false
                    }
                    appendLengthPrefixed(&out, newNal, nalLengthSize: nalLengthSize)
                    changed = true
                    stats.rpuConverted += 1
                } else {
                    stats.rpuFellBack += 1
                    return false
                }
            } else {
                // Every other NAL (VPS/SPS/PPS/slices/SEI) passes through unchanged.
                appendLengthPrefixed(&out, src, from: nalStart, count: nalLen, nalLengthSize: nalLengthSize)
            }
            pos = nalStart + nalLen
        }
        // Trailing bytes we could not parse as a complete NAL: bail to the untouched original for safety.
        guard pos == total else { stats.pktBailed += 1; return false }
        guard changed else { return true }   // nothing to rewrite; keep the original buffer
        guard !out.isEmpty, out.count <= Int(Int32.max) else { stats.pktBailed += 1; return false }

        // Replace the packet payload. av_packet_from_data takes ownership of an av_malloc'd buffer padded with
        // AV_INPUT_BUFFER_PADDING_SIZE zeroed bytes (libav readers over-read the tail); allocate + copy into one.
        let newSize = out.count
        guard let dst = av_malloc(newSize + AV_INPUT_BUFFER_PADDING_SIZE_CONST)?
            .assumingMemoryBound(to: UInt8.self) else { stats.pktBailed += 1; return false }
        out.withUnsafeBufferPointer { buf in
            if let b = buf.baseAddress { memcpy(dst, b, newSize) }
        }
        memset(dst + newSize, 0, AV_INPUT_BUFFER_PADDING_SIZE_CONST)

        // Wrap the converted bytes in a SCRATCH packet first, so the original packet stays byte-for-byte intact
        // on every error path. Only once the new ref-counted buffer is fully built do we hand it to `pkt`.
        // av_packet_from_data owns `dst` on success (freeing it on unref) and does NOT take it on failure.
        guard let tmp = av_packet_alloc() else { av_free(dst); stats.pktBailed += 1; return false }
        if av_packet_from_data(tmp, dst, Int32(newSize)) < 0 {
            av_free(dst)                                 // wrap failed: we still own dst, free it
            var t: UnsafeMutablePointer<AVPacket>? = tmp
            av_packet_free(&t)
            stats.pktBailed += 1
            return false                                 // original packet untouched, but must not be muxed
        }

        // The scratch packet now solely owns a valid buffer ref for the converted access unit. Move that single
        // ref into `pkt`: release the demuxer's old buffer ref, then transfer buf/data/size and blank the scratch
        // so freeing it drops only the empty AVPacket struct, never the buffer. pts/dts/flags/stream_index/
        // side_data on `pkt` are never touched, exactly as required.
        var oldBuf: UnsafeMutablePointer<AVBufferRef>? = pkt.pointee.buf
        av_buffer_unref(&oldBuf)                         // no-op if pkt.buf was already nil
        pkt.pointee.buf = tmp.pointee.buf
        pkt.pointee.data = tmp.pointee.data
        pkt.pointee.size = tmp.pointee.size
        tmp.pointee.buf = nil
        tmp.pointee.data = nil
        tmp.pointee.size = 0
        var t: UnsafeMutablePointer<AVPacket>? = tmp
        av_packet_free(&t)                               // frees the scratch struct only; buffer now owned by pkt
        return true
    }

    /// Append a NAL slice from a source pointer to `out`, writing the big-endian length prefix first.
    private static func appendLengthPrefixed(_ out: inout [UInt8],
                                             _ src: UnsafePointer<UInt8>, from: Int, count: Int,
                                             nalLengthSize: Int) {
        writeLengthPrefix(&out, count, nalLengthSize: nalLengthSize)
        out.append(contentsOf: UnsafeBufferPointer(start: src + from, count: count))
    }

    /// Append a NAL held in a Swift array to `out`, writing the big-endian length prefix first.
    private static func appendLengthPrefixed(_ out: inout [UInt8], _ nal: [UInt8], nalLengthSize: Int) {
        writeLengthPrefix(&out, nal.count, nalLengthSize: nalLengthSize)
        out.append(contentsOf: nal)
    }

    private static func writeLengthPrefix(_ out: inout [UInt8], _ len: Int, nalLengthSize: Int) {
        for k in stride(from: nalLengthSize - 1, through: 0, by: -1) {
            out.append(UInt8((len >> (8 * k)) & 0xFF))
        }
    }
}

/// Independent audio-only fragmented-MP4 sink. It owns a separate muxer, AVIO cursor, init segment and bounded
/// buffer, so an alternate can never enter or starve the primary A/V muxer.
private final class VortXAlternateAudioMuxer: @unchecked Sendable {
    let buffer = VortXRemuxBuffer()

    private let stateLock = NSLock()
    private var _initData: Data?
    private var _dec3Observation: MultiAudioPolicy.Dec3Observation?
    private var _failureCategory: MultiAudioPolicy.AlternateFailureCategory?
    private let aborted = ManagedAtomicFlag()
    private var outCtx: UnsafeMutablePointer<AVFormatContext>?
    private var avio: UnsafeMutablePointer<AVIOContext>?
    private var cursor = 0
    private var sourceTimeBase = AVRational(num: 0, den: 1)
    private var head = [UInt8]()
    private var moovStart: Int?
    private var headDone = false
    private var segmentStartByte: Int?
    private var trailerWritten = false
    private var audioTrackID: UInt32?
    private var logicalSegmentPacketCount = 0
    private var pendingSegment: PendingSegment?
    private var completedSegments: [MultiAudioPolicy.AudioResource] = []
    private let residentByteLimit: Int
    private var audioCoverage = MultiAudioPolicy.AudioCoverageState()

    private struct PendingSegment {
        let id: Int
        let expectedSampleCount: Int
        let decodeStart: Double
        let decodeEnd: Double
        let leadingPacketDuration: Double
        let trailingPacketDuration: Double
    }

    private static let avioSize = 256 * 1024
    private static let headCap = 4 << 20

    init?(sourceStream: UnsafeMutablePointer<AVStream>,
          residentByteLimit: Int = MultiAudioPolicy.maxResidentAudioBytes) {
        guard residentByteLimit > 0 else { return nil }
        self.residentByteLimit = residentByteLimit
        sourceTimeBase = sourceStream.pointee.time_base
        guard sourceTimeBase.den > 0, let sourcePar = sourceStream.pointee.codecpar else { return nil }

        var allocated: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_alloc_output_context2(&allocated, nil, "mp4", nil) >= 0,
              let context = allocated else { return nil }
        outCtx = context

        guard let outputStream = avformat_new_stream(context, nil),
              avcodec_parameters_copy(outputStream.pointee.codecpar, sourcePar) >= 0 else {
            cleanup()
            return nil
        }
        outputStream.pointee.codecpar.pointee.codec_tag = 0
        if outputStream.pointee.codecpar.pointee.frame_size == 0 {
            switch outputStream.pointee.codecpar.pointee.codec_id {
            case AV_CODEC_ID_AAC: outputStream.pointee.codecpar.pointee.frame_size = 1024
            case AV_CODEC_ID_MP3: outputStream.pointee.codecpar.pointee.frame_size = 1152
            default: outputStream.pointee.codecpar.pointee.frame_size = 1536
            }
        }

        guard let ioBytes = av_malloc(Self.avioSize)?.assumingMemoryBound(to: UInt8.self) else {
            cleanup()
            return nil
        }
        let opaque = Unmanaged.passUnretained(self).toOpaque()
        guard let io = avio_alloc_context(
            ioBytes, Int32(Self.avioSize), 1, opaque, nil,
            { opaque, bytes, size -> Int32 in
                guard let opaque, let bytes, size > 0 else { return 0 }
                let owner = Unmanaged<VortXAlternateAudioMuxer>.fromOpaque(opaque).takeUnretainedValue()
                if owner.aborted.get() { return AVERROR_EXIT_CONST }
                guard owner.writeBytes(bytes, count: Int(size)) else { return AVERROR_EXIT_CONST }
                return size
            },
            { opaque, offset, whence -> Int64 in
                guard let opaque else { return -1 }
                return Unmanaged<VortXAlternateAudioMuxer>.fromOpaque(opaque)
                    .takeUnretainedValue().seek(offset: offset, whence: whence)
            }) else {
            av_free(ioBytes)
            cleanup()
            return nil
        }
        avio = io
        context.pointee.pb = io
        context.pointee.flags |= AVFMT_FLAG_CUSTOM_IO_CONST

        var options: OpaquePointer?
        defer { av_dict_free(&options) }
        guard av_dict_set(&options, "movflags", VortXAlternateAudioMovencPolicy.movflags, 0) >= 0,
              av_dict_set(&options, "strict", "experimental", 0) >= 0,
              avformat_write_header(context, &options) >= 0 else {
            cleanup()
            return nil
        }
    }

    deinit { cleanup() }

    func initSnapshot() -> Data? {
        stateLock.lock(); defer { stateLock.unlock() }
        return _initData
    }

    func dec3Observation() -> MultiAudioPolicy.Dec3Observation? {
        stateLock.lock(); defer { stateLock.unlock() }
        return _dec3Observation
    }

    var failureCategory: MultiAudioPolicy.AlternateFailureCategory? {
        stateLock.lock(); defer { stateLock.unlock() }
        return _failureCategory
    }

    func markEngineReady() { buffer.markEngineReady() }

    func abort() {
        aborted.set()
        buffer.fail("alternate audio unavailable")
    }

    /// Takes an owned AVPacket reference, rewrites only its output index/timestamps, and writes synchronously.
    func writeOwnedPacket(_ packet: UnsafeMutablePointer<AVPacket>) -> Bool {
        guard !aborted.get(), let context = outCtx,
              let outputStream = context.pointee.streams[0] else { return false }
        guard let timing = packetTiming(packet), audioCoverage.accept(timing) else {
            fail(.discontinuity)
            return false
        }
        packet.pointee.stream_index = 0
        av_packet_rescale_ts(packet, sourceTimeBase, outputStream.pointee.time_base)
        packet.pointee.pos = -1
        guard av_interleaved_write_frame(context, packet) >= 0 else {
            fail(.muxer)
            return false
        }
        guard logicalSegmentPacketCount < Int.max else {
            fail(.muxer)
            return false
        }
        logicalSegmentPacketCount += 1
        // frag_every_frame completes the preceding sample when this packet reaches the one-stream muxer. If a
        // logical boundary was waiting for that trigger, validate and capture its exact moof+mdat range now,
        // before another new-segment packet can make its own fragment visible in the same candidate range.
        if pendingSegment != nil, !completePendingSegment() { return false }
        return true
    }

    /// Flushes one boundary and returns the real byte resource. nil means coverage is incomplete and the
    /// caller must omit/fail the alternate while allowing primary playback to continue.
    func closeSegment(id: Int,
                      start: Double,
                      end: Double,
                      audioCut: Double,
                      selectionFrameDuration: Double) -> Bool {
        let boundary = MultiAudioPolicy.Boundary(id: id, start: start, duration: end - start)
        guard !aborted.get(), pendingSegment == nil, logicalSegmentPacketCount > 0,
              let proof = audioCoverage.close(
                  boundary: boundary,
                  audioCut: audioCut,
                  selectionFrameDuration: selectionFrameDuration) else {
            fail(.incompleteCoverage)
            return false
        }
        pendingSegment = PendingSegment(
            id: id,
            expectedSampleCount: logicalSegmentPacketCount,
            decodeStart: proof.decodeStart,
            decodeEnd: proof.decodeEnd,
            leadingPacketDuration: proof.leadingPacketDuration,
            trailingPacketDuration: proof.trailingPacketDuration)
        logicalSegmentPacketCount = 0
        return true
    }

    /// EOF has no following packet to select a boundary from. Close at the real end of the final accepted audio
    /// packet, and let AudioCoverageState require that its signed difference from the final video end is within
    /// half that observed packet duration.
    func closeFinalSegment(id: Int, start: Double, end: Double) -> Bool {
        guard let audioCut = audioCoverage.currentDecodeEnd,
              let frameDuration = audioCoverage.currentTrailingPacketDuration else { return false }
        return closeSegment(
            id: id,
            start: start,
            end: end,
            audioCut: audioCut,
            selectionFrameDuration: frameDuration)
    }

    /// Derive coverage only from the accepted source packet. A missing duration cannot prove the final sample
    /// tail, so this optional lane fails open instead of substituting the caller's video boundary.
    private func packetTiming(_ packet: UnsafeMutablePointer<AVPacket>)
        -> MultiAudioPolicy.AudioPacketTiming? {
        let timestamp = packet.pointee.dts != AV_NOPTS_VALUE_CONST
            ? packet.pointee.dts : packet.pointee.pts
        let duration = packet.pointee.duration
        guard timestamp != AV_NOPTS_VALUE_CONST,
              duration > 0,
              sourceTimeBase.den > 0 else { return nil }
        let scale = Double(sourceTimeBase.num) / Double(sourceTimeBase.den)
        let decodeStart = Double(timestamp) * scale
        let seconds = Double(duration) * scale
        guard decodeStart.isFinite, seconds.isFinite, seconds > 0 else { return nil }
        return MultiAudioPolicy.AudioPacketTiming(decodeStart: decodeStart, duration: seconds)
    }

    func finish() {
        guard !trailerWritten, !aborted.get(), let context = outCtx else { return }
        trailerWritten = true
        guard av_write_trailer(context) >= 0, !aborted.get() else {
            fail(.muxer)
            return
        }
        avio_flush(context.pointee.pb)
        guard completePendingSegment(finalizedAtEOF: true) else { return }
        buffer.finish()
    }

    func takeCompletedSegments() -> [MultiAudioPolicy.AudioResource] {
        let completed = completedSegments
        completedSegments.removeAll(keepingCapacity: true)
        return completed
    }

    /// Completes a staged logical segment only after movenc has a deterministic trigger: the first packet of
    /// the next logical segment under frag_every_frame, or the trailer at EOF. The fMP4 parser, track ID, and
    /// exact sample count are all required before the byte range leaves this muxer.
    private func completePendingSegment(finalizedAtEOF: Bool = false) -> Bool {
        guard let pending = pendingSegment else { return true }
        guard !aborted.get(), let context = outCtx else { return false }
        if !finalizedAtEOF {
            // The first new-segment packet has already incremented this counter in writeOwnedPacket.
            guard logicalSegmentPacketCount > 0 else { return true }
        }
        avio_flush(context.pointee.pb)
        guard initSnapshot() != nil,
              let trackID = audioTrackID,
              let startByte = segmentStartByte else {
            fail(.incompleteCoverage)
            return false
        }
        let candidateEnd = buffer.producedCount
        guard candidateEnd > startByte,
              let candidate = buffer.snapshotChunk(
                  offset: startByte, length: candidateEnd - startByte),
              let mediaProof = VortXFMP4FragmentParser.proveMediaRange(
                  candidate, trackID: trackID, requireFirstSampleSync: false),
              mediaProof.sampleCount == pending.expectedSampleCount else {
            fail(.incompleteCoverage)
            return false
        }
        let endByte = startByte + mediaProof.mediaEnd
        guard endByte > startByte, endByte <= candidateEnd else {
            fail(.incompleteCoverage)
            return false
        }
        completedSegments.append(MultiAudioPolicy.AudioResource(
            segmentID: pending.id,
            byteOffset: startByte,
            byteLength: endByte - startByte,
            decodeStart: pending.decodeStart,
            decodeEnd: pending.decodeEnd,
            leadingPacketDuration: pending.leadingPacketDuration,
            trailingPacketDuration: pending.trailingPacketDuration))
        segmentStartByte = endByte
        pendingSegment = nil
        return true
    }

    private func writeBytes(_ bytes: UnsafePointer<UInt8>, count: Int) -> Bool {
        let produced = buffer.producedCount
        if cursor >= produced {
            guard buffer.appendIfWithinResidentLimit(
                bytes, count: count, limit: residentByteLimit) else {
                fail(.byteBudget)
                return false
            }
            indexHead(bytes, count: count)
        } else {
            let overlap = min(count, produced - cursor)
            if buffer.overwrite(at: cursor, bytes: bytes, count: overlap) {
                noteBackpatch(at: cursor, bytes: bytes, count: overlap)
            }
            if count > overlap {
                guard buffer.appendIfWithinResidentLimit(
                    bytes + overlap, count: count - overlap, limit: residentByteLimit) else {
                    fail(.byteBudget)
                    return false
                }
                indexHead(bytes + overlap, count: count - overlap)
            }
        }
        cursor += count
        return !aborted.get()
    }

    private func fail(_ category: MultiAudioPolicy.AlternateFailureCategory) {
        stateLock.lock()
        if _failureCategory == nil { _failureCategory = category }
        stateLock.unlock()
        aborted.set()
        buffer.fail("alternate audio unavailable")
    }

    private func seek(offset: Int64, whence: Int32) -> Int64 {
        if (whence & AVSEEK_SIZE_CONST) != 0 { return Int64(buffer.producedCount) }
        let operation = whence & ~AVSEEK_FORCE_CONST
        let target: Int64
        switch operation {
        case SEEK_SET_CONST: target = offset
        case SEEK_CUR_CONST: target = Int64(cursor) + offset
        case SEEK_END_CONST: target = Int64(buffer.producedCount) + offset
        default: return -1
        }
        guard target >= 0, target <= Int64(Int.max) else { return -1 }
        cursor = Int(target)
        return target
    }

    private func indexHead(_ bytes: UnsafePointer<UInt8>, count: Int) {
        guard !headDone, moovStart == nil, count > 0 else { return }
        head.append(contentsOf: UnsafeBufferPointer(start: bytes, count: count))
        var position = 0
        while position + 8 <= head.count {
            var size = Self.be32(head, at: position)
            var headerLength = 8
            if size == 1 {
                guard position + 16 <= head.count else { return }
                var large: UInt64 = 0
                for index in 0..<8 { large = (large << 8) | UInt64(head[position + 8 + index]) }
                guard large >= 16, large <= UInt64(Int.max - position) else { abort(); return }
                size = Int(large)
                headerLength = 16
            }
            let type = String(bytes: head[(position + 4)...(position + 7)], encoding: .ascii) ?? ""
            if type == "moov" {
                if size == 0 {
                    moovStart = position
                    return
                }
                finalizeInit(moovStart: position, moovSize: size)
                return
            }
            guard size >= headerLength, position <= Int.max - size else { abort(); return }
            guard position + size <= head.count else { return }
            position += size
        }
        if head.count > Self.headCap { abort() }
    }

    private func noteBackpatch(at offset: Int, bytes: UnsafePointer<UInt8>, count: Int) {
        guard !headDone, let start = moovStart, offset == start, count >= 4 else { return }
        let size = (Int(bytes[0]) << 24) | (Int(bytes[1]) << 16) | (Int(bytes[2]) << 8) | Int(bytes[3])
        guard size >= 8 else { abort(); return }
        finalizeInit(moovStart: start, moovSize: size)
    }

    private func finalizeInit(moovStart: Int, moovSize: Int) {
        guard !headDone,
              moovStart >= 0,
              moovSize >= 8,
              moovStart <= Int.max - moovSize,
              let data = buffer.snapshotPrefix(length: moovStart + moovSize),
              let resolvedAudioTrackID = VortXFMP4FragmentParser.audioTrackID(inInit: data) else {
            fail(.muxer)
            return
        }
        let dec3 = MultiAudioPolicy.dec3Observation(in: data)
        stateLock.lock()
        _initData = data
        _dec3Observation = dec3
        stateLock.unlock()
        audioTrackID = resolvedAudioTrackID
        segmentStartByte = data.count
        headDone = true
        head.removeAll(keepingCapacity: false)
    }

    private static func be32(_ bytes: [UInt8], at offset: Int) -> Int {
        (Int(bytes[offset]) << 24) | (Int(bytes[offset + 1]) << 16)
            | (Int(bytes[offset + 2]) << 8) | Int(bytes[offset + 3])
    }

    private func cleanup() {
        guard let context = outCtx else { return }
        outCtx = nil
        let io = context.pointee.pb ?? avio
        context.pointee.pb = nil
        avformat_free_context(context)
        avio = nil
        if let io {
            let backing = io.pointee.buffer
            var optional: UnsafeMutablePointer<AVIOContext>? = io
            avio_context_free(&optional)
            if let backing { av_free(backing) }
        }
    }
}

// MARK: - Small helpers not exposed cleanly through the Swift libav shims

/// AVERROR_EXIT = -('E'|'X'|'I'|'T'<<8...) via AVERROR(...) on FFERRTAG; the Swift import doesn't surface the
/// macro, so hardcode the standard value. This aborts the muxer's write loop when we cancel mid-remux.
private let AVERROR_EXIT_CONST: Int32 = -1414092869   // AVERROR_EXIT

/// AVERROR(ETIMEDOUT) = -(ETIMEDOUT) = -60 on Darwin (what rw_timeout expiry returns). The Swift importer does
/// not surface the AVERROR macro, so hardcode the observed value to gate the cold-debrid open retry.
private let AVERROR_ETIMEDOUT_CONST: Int32 = -60

/// F1 interrupt callback for the remux INPUT context. libav polls this while blocked in a network
/// open/read/reconnect-sleep; a non-zero return aborts that operation with AVERROR_EXIT within milliseconds.
/// `opaque` is the stream's stable C11-atomic `interruptProbe`. Top-level and non-capturing so it converts to a
/// plain C function pointer. C atomics are lock-free on supported Apple 64-bit targets; no Swift lock or actor
/// hop occurs in this callback.
///
/// W2-A: it doubles as the ONLY sampling point that can see the input while the open is still blocked inside
/// libav. It runs on the producer thread, so reading the AVFormatContext here keeps every C-struct access
/// single-threaded; the chrome never touches the context, only the scalars this leaves behind. `pb` is NULL
/// until the protocol is opened (a plain read of a zeroed field), and `bytes_read` only ever grows, so the
/// max() keeps the receipt monotonic across the cold open, the warm retry and the read loop.
private func vortxRemuxInterruptCallback(_ opaque: UnsafeMutableRawPointer?) -> Int32 {
    guard let opaque else { return 0 }
    let probe = OpaquePointer(opaque)
    if let raw = VortXRemuxInputProbeInputContext(probe) {
        let context = raw.assumingMemoryBound(to: AVFormatContext.self)
        if let pb = context.pointee.pb {
            let read = pb.pointee.bytes_read
            VortXRemuxInputProbeObserveInputBytes(probe, read)
        }
    }
    return VortXRemuxInputProbeIsCancelled(probe) ? 1 : 0
}

/// AVERROR_HTTP_BAD_REQUEST = -FFERRTAG(0xF8,'4','0','0') = -808465656: a transient HTTP 400 a still-warming
/// debrid CDN can answer the first open with. The Swift importer does not surface the FFERRTAG macro, so
/// hardcode it to widen the single cold-debrid open retry to this class (same fresh-options retry as ETIMEDOUT).
private let AVERROR_HTTP_BAD_REQUEST_CONST: Int32 = -808465656

/// AVFMT_FLAG_CUSTOM_IO is a plain #define (0x0080) not always surfaced as a Swift constant.
private let AVFMT_FLAG_CUSTOM_IO_CONST: Int32 = 0x0080

/// AVIO seek `whence` values. SEEK_SET/CUR/END are the standard libc constants; AVSEEK_SIZE / AVSEEK_FORCE are
/// libavformat #defines the Swift importer does not surface. `avioSeek` uses them to service movenc's box-size
/// backpatch seeks and any avio_size() query.
private let SEEK_SET_CONST: Int32 = 0
private let SEEK_CUR_CONST: Int32 = 1
private let SEEK_END_CONST: Int32 = 2
private let AVSEEK_SIZE_CONST: Int32 = 0x10000
private let AVSEEK_FORCE_CONST: Int32 = 0x20000

/// AV_NOPTS_VALUE = INT64_MIN via a cast macro the Swift importer does not surface.
private let AV_NOPTS_VALUE_CONST: Int64 = Int64.min

/// AV_PKT_FLAG_KEY is a plain #define (0x0001) not always surfaced as a Swift constant.
private let AV_PKT_FLAG_KEY_CONST: Int32 = 0x0001

/// AV_INPUT_BUFFER_PADDING_SIZE is a plain #define (64) the Swift importer does not always surface. libav
/// bitstream readers over-read past the end of a packet buffer by up to this many bytes, so an av_malloc'd
/// packet buffer handed to av_packet_from_data must be over-allocated + zero-padded by this amount.
private let AV_INPUT_BUFFER_PADDING_SIZE_CONST: Int = 64

/// A tiny lock-free-ish boolean flag (an `os_unfair_lock`-free atomic via a serial-safe class). We only need
/// set-once + read-many across threads; a plain `NSLock`-guarded Bool is more than fast enough here and avoids
/// pulling in `Atomics`.
final class ManagedAtomicFlag: @unchecked Sendable {
    private var value = false
    private let lock = NSLock()
    func set() { lock.lock(); value = true; lock.unlock() }
    func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
}
