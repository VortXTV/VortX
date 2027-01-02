import Foundation

/// Pure decision for the narrow tvOS HDR chroma-scaling mitigation. The cheaper scaler softens colour
/// edges, so a film keeps the default one until this device has shown that it cannot keep up with it.
enum TVOSFramePresentationPolicy {
    struct Input: Equatable {
        let fullPlayer: Bool
        let standardQuality: Bool
        let videoWidth: Int
        let videoHeight: Int
        let gamma: String
        let dolbyVision: Bool
        let signalPeak: Double
        let customOptionKeys: [String]
        /// `SustainedDropWindow` has reported for the current file.
        let sustainedDrops: Bool
    }

    /// The 4K/UHD gate shared by the chroma mitigation and the trickplay-capture skip, so both
    /// answer "is this an Ultra HD frame" from one definition instead of two drifting copies.
    static func isUltraHighDefinition(width: Int, height: Int) -> Bool {
        max(width, height) >= 3_840 && min(width, height) >= 1_600
    }

    static func shouldUseBilinearChroma(_ input: Input) -> Bool {
        let gamma = input.gamma.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hdr = gamma == "pq" || gamma == "hlg" || input.dolbyVision
            || (input.signalPeak.isFinite && input.signalPeak > 1)
        return input.sustainedDrops && input.fullPlayer && input.standardQuality
            && isUltraHighDefinition(width: input.videoWidth, height: input.videoHeight) && hdr
            && !hasCustomRendererOrScaler(input.customOptionKeys)
    }

    static func hasCustomRendererOrScaler(_ keys: [String]) -> Bool {
        keys.contains {
            let key = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased().replacingOccurrences(of: "_", with: "-")
            if ["profile", "vo", "vf", "gpu-api", "gpu-context", "gpu-backend",
                "gpu-hwdec-interop", "libplacebo-opts"].contains(key) {
                return true
            }
            if ["scale", "cscale", "dscale", "tscale"].contains(where: {
                key == $0 || key.hasPrefix("\($0)-")
            }) {
                return true
            }
            return key == "glsl-shaders" || key.hasPrefix("glsl-shader-")
        }
    }

    /// Sentinel recorded as the prior cscale when the live read is empty/unset, i.e. the libplacebo
    /// default chroma scaler is active. It is NOT a real mpv scaler name, so `restoreCscaleValue`
    /// maps it back to mpv's "unset, use default" on teardown. This is the crux of the fix: on
    /// `.standard` the cscale property reads empty, and the old arm guard treated an empty read as a
    /// reason to BAIL, so the mitigation could never arm on exactly the 4K DV case it targets.
    static let defaultCscaleToken = "default"

    enum CscaleAction: Equatable {
        /// Not eligible (or the caller must otherwise return to default): restore/clear.
        case restore
        /// Eligible but the mitigation is already applied: leave the armed state untouched.
        case noChange
        /// Eligible and not yet applied: record `prior`, then set cscale to bilinear.
        case arm(prior: String)
    }

    /// The pure arm decision. An empty/nil prior read is the libplacebo DEFAULT (cscale unset),
    /// which is precisely the `.standard` case the mitigation targets, so it must ARM on the
    /// default sentinel rather than treat an unreadable prior as a reason to bail. A real recorded
    /// scaler name is preserved verbatim so restore returns to it.
    static func armDecision(
        shouldApply: Bool,
        alreadyApplied: Bool,
        priorCscale: String?
    ) -> CscaleAction {
        guard shouldApply else { return .restore }
        guard !alreadyApplied else { return .noChange }
        let prior: String
        if let trimmed = priorCscale?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmed.isEmpty {
            prior = trimmed
        } else {
            prior = defaultCscaleToken
        }
        return .arm(prior: prior)
    }

    /// The value to write back on restore. The default sentinel returns cscale to mpv's unset state
    /// (empty string = libplacebo default chroma scaler); a real recorded scaler restores verbatim.
    /// It never emits a wrong literal scaler for the default case.
    static func restoreCscaleValue(prior: String) -> String {
        prior == defaultCscaleToken ? "" : prior
    }
}

/// mpv counters can drop back to zero on a VO reset. Preserve a reset-safe interval.
struct FramePresentationDropCounter: Equatable {
    private(set) var raw: Int?
    private var interval = 0

    init(initialRaw: Int? = nil) {
        raw = initialRaw.flatMap { $0 >= 0 ? $0 : nil }
    }

    /// `raw` always advances so a later call's delta stays correct, even for a delta this call chooses not
    /// to score. `count` gates only whether the delta is added to `interval` (the reported total): a burst
    /// suppressed while the presentation generation is unsettled (report item 8: display-mode transition,
    /// first seconds of a new renderer generation, unstable drawable, seek/remount) is discarded outright,
    /// never deferred into the next settled sample once the gate opens.
    mutating func observe(_ next: Int, count: Bool = true) -> Int {
        guard next >= 0 else { return 0 }
        let delta = raw.map { next >= $0 ? next - $0 : next } ?? next
        raw = next
        if count { interval += delta }
        return delta
    }

    mutating func takeInterval() -> Int {
        defer { interval = 0 }
        return interval
    }
}

/// Tells a renderer that is too slow for the file from the odd lost frame. It counts the seconds that held
/// an output drop, not the drops, so one stall is one short run however many frames it cost, while a
/// renderer that misses its deadline misses it again every second or two.
///
/// Six such seconds in 30 are twelve a minute. A healthy device lost 57 frames over 51 minutes of film,
/// about one a minute, so the limit sits ten times above that, and a renderer that is really too slow
/// still reaches it in six to twelve seconds.
struct SustainedDropWindow: Equatable {
    static let spanSeconds = 30
    static let droppingSecondsLimit = 6

    private var quietUntil: Double
    private var droppingSeconds: Set<Int> = []
    private(set) var hasReported = false

    init(quietUntil: Double) {
        self.quietUntil = quietUntil
    }

    /// Start over after something that costs frames on any device.
    mutating func restart(quietUntil: Double) {
        self.quietUntil = quietUntil
        droppingSeconds = []
    }

    /// True once, for the drop that reaches the limit.
    mutating func observeDrop(now: Double) -> Bool {
        guard !hasReported, now.isFinite, now >= quietUntil else { return false }
        let second = Int(now)
        droppingSeconds = droppingSeconds.filter { $0 > second - Self.spanSeconds }.union([second])
        hasReported = droppingSeconds.count >= Self.droppingSecondsLimit
        return hasReported
    }
}

struct FramePresentationVOPassesSnapshot: Equatable, Sendable {
    let count: Int
    let averageMilliseconds: Double
    let peakMilliseconds: Double
    let slowest: String?
}

/// Counters only. Subtitle text, file names, paths, and URLs are never accepted.
struct FramePresentationDiagnosticsSnapshot: Equatable, Sendable {
    let generation: UInt64
    let drawableRequests: Int
    let drawableNil: Int
    let drawableWaitAverageMilliseconds: Double
    let drawableWaitMaximumMilliseconds: Double
    let presentedSampleCallbacks: Int
    let presentedSampleTimeValid: Int
    let presentedSampleAverageMilliseconds: Double
    let presentedSampleMaximumMilliseconds: Double
    let frameDropsSinceReceipt: Int
    /// `frameDropsSinceReceipt` expressed as a rate over the interval that produced it. Same derivation as
    /// `subtitleCuesPerMinute`, no extra counter: it exists so the player's Playback info overlay can say
    /// "57 total, 0/min" instead of a bare cumulative 57, which a viewer reasonably read as a live burst when
    /// it was actually 57 drops spread over 51 minutes.
    let frameDropsPerMinute: Double
    let decoderDropsSinceReceipt: Int
    let subtitleCodec: String?
    let subtitleSource: String
    let subtitleCueCount: Int
    let subtitleCuesPerMinute: Double
    let voPasses: FramePresentationVOPassesSnapshot?
    let activeCscale: String?
    let mitigationPriorCscale: String?
    let mitigationApplied: Bool
    let mitigationGate: String
}

/// Shared by mpv's event queue, the Metal drawable boundary, and the 30-second reader.
final class FramePresentationDiagnosticsAccumulator: @unchecked Sendable {
    static let presentedSampleStride = 30

    private struct State {
        let generation: UInt64
        var intervalStartedAt: Double
        /// Set once at `begin()` and never advanced by `takeSnapshot()`, unlike `intervalStartedAt`. This is
        /// the fixed origin `isGenerationPastStartupWindow` measures elapsed time against.
        let generationStartedAt: Double
        var successfulDrawableSequence = 0
        var drawableRequests = 0
        var drawableNil = 0
        var waitTotal = 0.0
        var waitMax = 0.0
        var presented = 0
        var presentedTimeValid = 0
        var presentedTotal = 0.0
        var presentedMax = 0.0
        var frameDrops: FramePresentationDropCounter
        var decoderDrops: FramePresentationDropCounter
        var outputDropContextEmitted = false
        var sustainedDrops: SustainedDropWindow
        var subtitleCues = 0
        var lastSubtitleStart: Double?
        var voPasses: FramePresentationVOPassesSnapshot?
    }

    private let lock = NSLock()
    private var state: State?

    func begin(generation: UInt64, now: Double, frameDropRaw: Int?, decoderDropRaw: Int?) {
        lock.lock()
        state = State(
            generation: generation, intervalStartedAt: now.isFinite ? now : 0,
            generationStartedAt: now.isFinite ? now : 0,
            frameDrops: FramePresentationDropCounter(initialRaw: frameDropRaw),
            decoderDrops: FramePresentationDropCounter(initialRaw: decoderDropRaw),
            sustainedDrops: SustainedDropWindow(
                quietUntil: (now.isFinite ? now : 0) + Self.presentationSettleSeconds)
        )
        lock.unlock()
    }

    /// Minimum elapsed time and successful-drawable count before an output-drop delta is treated as a
    /// scored regression rather than expected renegotiation/startup noise (report item 8). Both must clear:
    /// time alone would let a genuinely stalled drawable start scoring early, and a drawable count alone
    /// would let a pathologically fast opening sequence score before the display has had a chance to settle.
    private static let presentationSettleSeconds: Double = 5
    private static let presentationSettleDrawables = presentedSampleStride

    /// True once the current generation has run long enough, with enough successfully-acquired drawables,
    /// that an output-drop burst is unlikely to be startup/renderer-generation noise. The caller ANDs this
    /// with the seek and HDMI display-mode-switch signals (state this accumulator does not own) to decide
    /// whether to pass `presentationSettled: true` into `recordDrop`.
    func isGenerationPastStartupWindow(now: Double) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let current = state else { return false }
        let elapsed = now.isFinite ? now - current.generationStartedAt : 0
        return elapsed >= Self.presentationSettleSeconds
            && current.successfulDrawableSequence >= Self.presentationSettleDrawables
    }

    func end() {
        lock.lock()
        state = nil
        lock.unlock()
    }

    func currentGeneration() -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        return state?.generation
    }

    /// A non-nil return identifies a future platform-supported presentation sample for this generation.
    func recordDrawable(wait: Double, returned: Bool) -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        guard var current = state else { return nil }
        let wait = wait.isFinite ? max(0, wait) : 0
        current.drawableRequests += 1
        current.waitTotal += wait
        current.waitMax = max(current.waitMax, wait)
        if !returned { current.drawableNil += 1 }
        if returned { current.successfulDrawableSequence += 1 }
        state = current
        return returned
            && current.successfulDrawableSequence % Self.presentedSampleStride == 0
            ? current.generation : nil
    }

    func recordPresented(generation: UInt64, latency: Double?) {
        lock.lock()
        defer { lock.unlock() }
        guard var current = state, current.generation == generation else { return }
        current.presented += 1
        if let latency, latency.isFinite, latency > 0 {
            current.presentedTimeValid += 1
            current.presentedTotal += latency
            current.presentedMax = max(current.presentedMax, latency)
        }
        state = current
    }

    /// `presentationSettled` gates only the OUTPUT branch (`decoder == false`): the report's evidence is
    /// output/presentation drops with `decoderDrop=0` in every diagnosed burst, so a decoder drop stays
    /// scored unconditionally - it is real decode-side signal regardless of what the display is doing.
    /// Defaults to `true` so the decoder call site (which never computes this) is unaffected.
    func recordDrop(
        raw: Int,
        decoder: Bool,
        presentationSettled: Bool = true
    ) -> (generation: UInt64, delta: Int, shouldEmitOutputContext: Bool)? {
        lock.lock()
        defer { lock.unlock() }
        guard var current = state else { return nil }
        let delta = decoder
            ? current.decoderDrops.observe(raw)
            : current.frameDrops.observe(raw, count: presentationSettled)
        let shouldEmitOutputContext = !decoder
            && presentationSettled
            && delta > 0
            && !current.outputDropContextEmitted
        if shouldEmitOutputContext {
            current.outputDropContextEmitted = true
        }
        state = current
        return (current.generation, delta, shouldEmitOutputContext)
    }

    /// A seek, a refill and the first picture cost frames on any device, so the sustained-drop
    /// measurement starts over and waits out the same settle time as a new generation.
    func restartSustainedDrops(now: Double) {
        lock.lock()
        if now.isFinite {
            state?.sustainedDrops.restart(quietUntil: now + Self.presentationSettleSeconds)
        }
        lock.unlock()
    }

    /// True once per generation, when output drops have gone on long enough to blame the renderer. A drop
    /// during a display mode switch belongs to the switch and starts the measurement over.
    func recordSustainedDrop(now: Double, displaySettled: Bool) -> Bool {
        guard displaySettled else {
            restartSustainedDrops(now: now)
            return false
        }
        lock.lock()
        defer { lock.unlock() }
        return state?.sustainedDrops.observeDrop(now: now) ?? false
    }

    /// `nil` or non-finite means the property is unavailable and resets deduplication.
    /// Only numeric cue starts are retained, never subtitle text.
    func recordSubtitleStart(_ start: Double?) {
        lock.lock()
        defer { lock.unlock() }
        guard var current = state else { return }
        guard let start, start.isFinite else {
            current.lastSubtitleStart = nil
            state = current
            return
        }
        if current.lastSubtitleStart != start {
            current.lastSubtitleStart = start
            current.subtitleCues += 1
        }
        state = current
    }

    func hasVOPasses(generation: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return state?.generation == generation && state?.voPasses != nil
    }

    func recordVOPasses(_ snapshot: FramePresentationVOPassesSnapshot, generation: UInt64) {
        lock.lock()
        if var current = state, current.generation == generation, current.voPasses == nil {
            current.voPasses = snapshot
            state = current
        }
        lock.unlock()
    }

    func takeSnapshot(
        now: Double,
        subtitleCodec: String?,
        subtitleSource: String,
        activeCscale: String?,
        mitigationPriorCscale: String?,
        mitigationApplied: Bool,
        mitigationGate: String
    ) -> FramePresentationDiagnosticsSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        guard var current = state else { return nil }
        let intervalEndedAt = now.isFinite
            ? max(now, current.intervalStartedAt)
            : current.intervalStartedAt
        let elapsed = intervalEndedAt - current.intervalStartedAt
        let frameDrops = current.frameDrops.takeInterval()
        let decoderDrops = current.decoderDrops.takeInterval()
        let snapshot = FramePresentationDiagnosticsSnapshot(
            generation: current.generation,
            drawableRequests: current.drawableRequests,
            drawableNil: current.drawableNil,
            drawableWaitAverageMilliseconds: current.drawableRequests > 0
                ? current.waitTotal * 1_000 / Double(current.drawableRequests) : 0,
            drawableWaitMaximumMilliseconds: current.waitMax * 1_000,
            presentedSampleCallbacks: current.presented,
            presentedSampleTimeValid: current.presentedTimeValid,
            presentedSampleAverageMilliseconds: current.presentedTimeValid > 0
                ? current.presentedTotal * 1_000 / Double(current.presentedTimeValid) : 0,
            presentedSampleMaximumMilliseconds: current.presentedMax * 1_000,
            frameDropsSinceReceipt: frameDrops,
            frameDropsPerMinute: elapsed > 0 ? Double(frameDrops) * 60 / elapsed : 0,
            decoderDropsSinceReceipt: decoderDrops,
            subtitleCodec: subtitleCodec,
            subtitleSource: subtitleSource,
            subtitleCueCount: current.subtitleCues,
            subtitleCuesPerMinute: elapsed > 0 ? Double(current.subtitleCues) * 60 / elapsed : 0,
            voPasses: current.voPasses,
            activeCscale: activeCscale,
            mitigationPriorCscale: mitigationPriorCscale,
            mitigationApplied: mitigationApplied,
            mitigationGate: mitigationGate
        )
        current.intervalStartedAt = intervalEndedAt
        current.drawableRequests = 0
        current.drawableNil = 0
        current.waitTotal = 0
        current.waitMax = 0
        current.presented = 0
        current.presentedTimeValid = 0
        current.presentedTotal = 0
        current.presentedMax = 0
        current.outputDropContextEmitted = false
        current.subtitleCues = 0
        state = current
        return snapshot
    }
}
