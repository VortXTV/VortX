// Executable harness for the tvOS memory-warning cache-shed decision.
//
//   xcrun swiftc -strict-concurrency=complete -warnings-as-errors \
//     -o /tmp/cache-shed-policy-test \
//     app/Sources/Player/CacheShedPolicy.swift \
//     app/Sources/Player/TVOSProactiveMemoryPressurePolicy.swift \
//     app/Tests/CacheShedPolicyTests.swift && /tmp/cache-shed-policy-test
//
// This suite CALLS the production decision (the DVPlaybackContractTests pattern). The property under test is
// the "buffers constantly after Beta 8" field campaign: twelve device logs proved the rebuffering was a
// SPURIOUS reactive shed. Across 743 os_proc_available_memory samples during playback the MINIMUM free was
// 712 MiB and NONE dipped below the ~384 MiB pressure threshold, yet the cap was slammed toward the floor
// 65+ times. So the ROOT FIX is asserted here: a warning with provably ample real headroom must leave the cap
// UNCHANGED (no shed at all), while genuine low headroom must STILL step the cap down toward the raised,
// device-scaled floor - jetsam relief preserved. The floor rose from 48 MiB to 192 MiB (normal) / 128 MiB
// (reduced), with a 150 MiB hard-never-below on the normal tier, so even a genuine shed keeps a playable 4K
// buffer instead of a razor-thin 48 MiB. The recovery section (FAIL-260804-04) keeps its hysteresis gate.

import Foundation

@MainActor var failures = 0
@MainActor func check(_ name: String, _ condition: Bool) {
    if condition { print("PASS  \(name)") } else { failures += 1; print("FAIL  \(name)") }
}

@MainActor @main
enum CacheShedPolicyTests {
    static func main() { run() }
}

@MainActor func run() {

typealias P = VortXCacheShedPolicy
typealias Proactive = TVOSProactiveMemoryPressurePolicy
let mib = 1 << 20
let twoGiB = UInt64(2) << 30
let threshold = Proactive.pressureThresholdBytes(physicalMemoryBytes: twoGiB)          // 256 MiB
let restoreThreshold = Proactive.restoreThresholdBytes(physicalMemoryBytes: twoGiB)    // 512 MiB

// An ordinary foreground pause is how viewers accumulate an NNTP buffer. Elapsed pause time is
// not memory pressure: diag19 discarded 24.384s after 60s paused, leaving 0.448s on resume.
check("foreground pause with ample headroom preserves downloaded video",
      !P.shouldClampPausedCache(isBackgrounded: false, availableBytes: restoreThreshold, physicalBytes: twoGiB))
check("foreground pause at the pressure boundary preserves downloaded video",
      !P.shouldClampPausedCache(isBackgrounded: false, availableBytes: threshold, physicalBytes: twoGiB))
check("foreground pause still relieves genuine memory pressure",
      P.shouldClampPausedCache(isBackgrounded: false, availableBytes: threshold - 1, physicalBytes: twoGiB))
check("zero available headroom still permits paused jetsam relief",
      P.shouldClampPausedCache(isBackgrounded: false, availableBytes: 0, physicalBytes: twoGiB))
check("background pause retains the parked-player memory guard",
      P.shouldClampPausedCache(isBackgrounded: true, availableBytes: restoreThreshold * 4, physicalBytes: twoGiB))

// MARK: - The raised, device-scaled floor and the shed rung

for host in ["127.0.0.1", "localhost", "[::1]"] {
    let localNNTP = URL(string: "http://\(host):11470/nzb/stream?key=synthetic")!
    check("NNTP automatic startup cushion for \(host)",
          LocalNNTPBufferPolicy.waitSeconds(url: localNNTP, live: false, preview: false) == 6)
    check("NNTP live/ambient starts remain unchanged for \(host)",
          LocalNNTPBufferPolicy.waitSeconds(url: localNNTP, live: true, preview: false) == 1
          && LocalNNTPBufferPolicy.waitSeconds(url: localNNTP, live: false, preview: true) == 1)
}
for spelling in ["http://127.0.0.1:11470/torrent", "http://127.0.0.1:11470/nzb/stream-other",
                 "http://127.0.0.1:11470/proxy", "http://127.0.0.1:11470/trailer",
                 "https://cdn.example/video.mkv", "http://192.168.1.10/nzb/stream",
                 "http://localhost.example/nzb/stream"] {
    check("non-NNTP source resets to fast standard buffering: \(spelling)",
          LocalNNTPBufferPolicy.waitSeconds(url: URL(string: spelling)!, live: false, preview: false) == 1)
}

check("normal shed floor is 192 MiB (up from the old 48 MiB)", P.floorBytes == 192 * mib)
check("hard-never-below is 150 MiB", P.hardMinFloorBytes == 150 * mib)
check("the normal floor is never below the hard-min", P.floorBytes >= P.hardMinFloorBytes)
check("the reduced (2 GB Apple TV HD) floor scales down to 128 MiB", P.reducedFloorBytes == 128 * mib)
check("one shed rung is 64 MiB", P.stepBytes == 64 * mib)

// A warning helper at the fixed 2 GiB physical so restoreThreshold == 512 MiB throughout.
func warnCap(current: Int, available: UInt64, floor: Int = P.floorBytes, step: Int = P.stepBytes) -> Int {
    P.forwardCapAfterWarning(
        currentBytes: current, availableBytes: available, physicalBytes: twoGiB,
        floorBytes: floor, stepBytes: step)
}

// MARK: - (a) ROOT FIX: an advisory warning with ample real headroom leaves the cap UNCHANGED

// The cap-lowering bar is now the PRESSURE threshold (the same bar the proactive clamp uses), NOT the restore
// bar. In this 2 GiB test harness pressure = 256 MiB, restore = 512 MiB.
check("(a) headroom exactly at the pressure bar holds the cap (only strictly below sheds)",
      warnCap(current: 384 * mib, available: threshold) == 384 * mib)
check("(a) headroom one byte above the pressure bar holds the cap",
      warnCap(current: 384 * mib, available: threshold + 1) == 384 * mib)
check("(a) the field-min case (712 MiB free) HOLDS - the whole point: on the real 3 GB box the restore bar (768) would have shed it, the pressure bar (384) does not",
      warnCap(current: 384 * mib, available: UInt64(712 * mib)) == 384 * mib)
check("(a) the entire [pressure, restore) band holds the cap (restore bar no longer sheds)",
      warnCap(current: 384 * mib, available: restoreThreshold - 1) == 384 * mib)
check("(a) headroom at and past the restore bar still holds",
      warnCap(current: 384 * mib, available: restoreThreshold) == 384 * mib
        && warnCap(current: 384 * mib, available: restoreThreshold * 8) == 384 * mib)
check("(a) a cap already at the floor is held under ample headroom",
      warnCap(current: P.floorBytes, available: threshold) == P.floorBytes)

// MARK: - (d) genuine low headroom (strictly below the PRESSURE bar) STILL sheds, one rung toward the floor

check("(d) one byte below the pressure bar sheds 256 MiB down one rung to the 192 MiB floor",
      warnCap(current: 256 * mib, available: threshold - 1) == 192 * mib)
check("(d) zero available memory (strongest pressure signal) sheds",
      warnCap(current: 256 * mib, available: 0) == 192 * mib)
check("(d) the 384 MiB baseline steps down exactly one 64 MiB rung to 320 MiB",
      warnCap(current: 384 * mib, available: 0) == 320 * mib)
check("(d) a 320 MiB cap steps down exactly one 64 MiB rung to 256 MiB",
      warnCap(current: 320 * mib, available: 0) == 256 * mib)
check("(d) a rung that would undershoot lands exactly on the floor",
      warnCap(current: 200 * mib, available: 0) == 192 * mib)

// MARK: - (b)/(c) the floor and the hard-min: no genuine-low shed on the normal tier drops below either

check("(b) a cap at the floor cannot shed lower even at zero headroom",
      warnCap(current: P.floorBytes, available: 0) == P.floorBytes)
for current in [P.floorBytes, 200 * mib, 224 * mib, 256 * mib, 320 * mib, 384 * mib] {
    let shed = warnCap(current: current, available: 0)
    check("(c) normal shed of \(current >> 20)MiB stays in [floor, current] and never below the hard-min",
          shed >= P.floorBytes && shed <= current && shed >= P.hardMinFloorBytes)
}

// MARK: - The reduced (2 GB Apple TV HD) tier: a warning NEVER inflates the tight 96 MiB buffer

// The reduced load cap is a tight 96 MiB, below the 128 MiB reduced floor. The shed is non-increasing, so
// neither an ample nor a low-headroom warning may raise it - HD stays crash-safe with its shipped buffer.
check("reduced: ample headroom holds the 96 MiB buffer",
      warnCap(current: 96 * mib, available: restoreThreshold, floor: P.reducedFloorBytes) == 96 * mib)
check("reduced: low headroom cannot inflate the 96 MiB buffer toward the 128 MiB floor (non-increasing)",
      warnCap(current: 96 * mib, available: 0, floor: P.reducedFloorBytes) == 96 * mib)
check("reduced: a cap at the reduced floor holds",
      warnCap(current: P.reducedFloorBytes, available: 0, floor: P.reducedFloorBytes) == P.reducedFloorBytes)

// MARK: - Non-increasing in every branch, at any headroom and any floor

for floor in [P.floorBytes, P.reducedFloorBytes, P.hardMinFloorBytes] {
    for current in [64 * mib, 96 * mib, 128 * mib, 192 * mib, 256 * mib, 384 * mib] {
        for available in [UInt64(0), threshold, restoreThreshold, restoreThreshold * 4] {
            let cap = warnCap(current: current, available: available, floor: floor)
            check("non-increasing: floor \(floor >> 20) current \(current >> 20) avail \(available >> 20) -> \(cap >> 20) <= current",
                  cap <= current && cap >= min(current, floor))
        }
    }
}

// MARK: - Cap-string parsing (the two spellings loadFile actually writes)

check("parses the MiB-suffixed static tier spelling", P.capBytes("256MiB") == 256 * mib)
check("parses the plain-bytes streaming-cache spelling", P.capBytes("268435456") == 256 * mib)
check("rejects zero", P.capBytes("0") == nil && P.capBytes("0MiB") == nil)
check("rejects negatives", P.capBytes("-1") == nil && P.capBytes("-4MiB") == nil)
check("rejects other suffixes rather than misreading them",
      P.capBytes("48KiB") == nil && P.capBytes("1GiB") == nil && P.capBytes("") == nil)

// MARK: - Internal cache-reanchor ownership

for reason in [CacheFlushReason.pausedCacheClamp, .memoryWarning, .proactiveMemoryPressure] {
    var flight = CacheFlushSingleFlight<Int>()
    _ = flight.install(
        owner: 7, reason: reason, target: 42, targetArgument: "42.000",
        startUptime: 1, timeoutWorkItem: DispatchWorkItem {}
    )
    check("\(reason.rawValue): exact owner binds the transaction before command acceptance",
          flight.current?.owner == 7 && flight.current?.phase == .seeking)
    check("\(reason.rawValue): a seek command error finishes the exact flight immediately",
          flight.seekCommandError(id: 1, owner: 7)?.reason == reason && flight.current == nil)
}

// MARK: - Proactive tvOS dirty-memory headroom policy (thresholds unchanged; floor now the raised floor)

check("proactive threshold has a 192 MiB minimum",
      Proactive.pressureThresholdBytes(physicalMemoryBytes: UInt64(1) << 30) == UInt64(192 * mib))
check("proactive threshold scales at one eighth of physical memory",
      threshold == UInt64(256 * mib))
check("proactive threshold has a 384 MiB maximum",
      Proactive.pressureThresholdBytes(physicalMemoryBytes: UInt64(4) << 30) == UInt64(384 * mib))

func proactiveTarget(
    available: UInt64,
    current: Int,
    floor: Int = P.floorBytes,
    alreadyClamped: Bool = false
) -> Int? {
    Proactive.clampTargetBytes(
        availableMemoryBytes: available,
        physicalMemoryBytes: twoGiB,
        currentCapBytes: current,
        floorBytes: floor,
        alreadyClamped: alreadyClamped
    )
}

check("exact proactive threshold does not clamp",
      proactiveTarget(available: threshold, current: 256 * mib) == nil)
check("one byte below proactive threshold clamps 256 MiB to the 192 MiB floor",
      proactiveTarget(available: threshold - 1, current: 256 * mib) == 192 * mib)
check("zero available memory clamps because the dirty-memory allowance is exhausted",
      proactiveTarget(available: 0, current: 256 * mib) == 192 * mib)
check("recovered high headroom does not request a cache mutation",
      proactiveTarget(available: threshold + 1, current: 256 * mib) == nil)
check("proactive clamp halves 384 MiB toward the floor (max(floor, 192) == 192)",
      proactiveTarget(available: threshold - 1, current: 384 * mib) == 192 * mib)
check("proactive clamp at the floor is a no-op",
      proactiveTarget(available: threshold - 1, current: P.floorBytes) == nil)
check("a cap below the floor never proactively clamps (guard current > floor)",
      proactiveTarget(available: 0, current: 96 * mib) == nil)
check("already-clamped proactive state is idempotent",
      proactiveTarget(available: 0, current: 256 * mib, alreadyClamped: true) == nil)

// MARK: - Hysteresis-gated recovery to the RAISED 256 MiB baseline (FAIL-260804-04)

func proactiveRestore(
    available: UInt64,
    current: Int,
    baseline: Int,
    samples: Int = Proactive.restoreSustainedSamples,
    cycles: Int = 0
) -> Int? {
    Proactive.restoreTargetBytes(
        availableMemoryBytes: available,
        physicalMemoryBytes: twoGiB,
        currentCapBytes: current,
        baselineCapBytes: baseline,
        consecutiveRecoveredSamples: samples,
        completedRestoreCycles: cycles
    )
}

check("restore threshold sits at twice the clamp threshold so the two can never share a boundary",
      restoreThreshold == threshold * 2)
check("the sustained window is two minutes of samples",
      Double(Proactive.restoreSustainedSamples) * Proactive.sampleInterval == 120)

// A shed file (cap at the 192 MiB floor) restores to the raised 256 MiB baseline once headroom is sustained.
check("headroom one byte below the restore threshold does not restore",
      proactiveRestore(available: restoreThreshold - 1, current: P.floorBytes, baseline: 256 * mib) == nil)
check("zero available memory never restores (strongest pressure signal)",
      proactiveRestore(available: 0, current: P.floorBytes, baseline: 256 * mib) == nil)
check("headroom exactly at the restore threshold restores the floor toward the 256 MiB baseline",
      proactiveRestore(available: restoreThreshold, current: P.floorBytes, baseline: 256 * mib) == 256 * mib)
check("no restore before the sustained run completes",
      proactiveRestore(available: restoreThreshold, current: P.floorBytes, baseline: 256 * mib,
                       samples: Proactive.restoreSustainedSamples - 1) == nil)
check("a rung that would overshoot lands exactly on the baseline",
      proactiveRestore(available: restoreThreshold, current: 192 * mib, baseline: 256 * mib) == 256 * mib)
check("a cap already at the baseline never restores",
      proactiveRestore(available: restoreThreshold, current: 256 * mib, baseline: 256 * mib) == nil)

// The ladder terminates on the raised baselines.
for baseline in [192 * mib, 256 * mib, 320 * mib, 384 * mib] {
    var walked = P.reducedFloorBytes   // start below any of these baselines
    var rungs = 0
    while let next = proactiveRestore(available: restoreThreshold, current: walked, baseline: baseline),
          rungs < 16 {
        check("baseline \(baseline >> 20)MiB: rung \(rungs) stays within (current, baseline]",
              next > walked && next <= baseline)
        walked = next
        rungs += 1
    }
    check("baseline \(baseline >> 20)MiB: the restore ladder converges on the baseline and stops",
          walked == baseline && rungs < 16)
}

check("the per-file restore budget is two", Proactive.maxRestoreCyclesPerFile == 2)
check("the restore past the cap is refused: the clamp is one-way again for this file",
      proactiveRestore(available: restoreThreshold, current: P.floorBytes, baseline: 256 * mib,
                       cycles: Proactive.maxRestoreCyclesPerFile) == nil)
// Even a cap-spent file lands no LOWER than the raised 192 MiB floor, so the FAIL-260804-04 pathology now
// strands (if ever) at a playable 4K buffer, not the old razor-thin 48 MiB.
check("a cap-spent file can still be clamped, but never below the raised floor",
      proactiveTarget(available: 0, current: 256 * mib) == 192 * mib)

// MARK: - tvOS remote VOD cap: the NORMAL tier now admits 256 MiB; reduced stays a tight 96 MiB

func remoteVODCap(
    diskCacheEnabled: Bool,
    baselineMiB: Int,
    configuredDiskCacheMiB: Int,
    reduced: Bool,
    enforceTVOSLimit: Bool = true
) -> Int64 {
    Proactive.remoteVODCapBytes(
        diskCacheEnabled: diskCacheEnabled,
        baselineBytes: Int64(baselineMiB * mib),
        configuredDiskCacheBytes: Int64(configuredDiskCacheMiB * mib),
        performanceReduced: reduced,
        enforceTVOSLimit: enforceTVOSLimit
    )
}

// The 384 MiB baseline (RemoteConfigDefaults.tvosReadAheadBaselineMiB) flows through: the normal-tier wall
// rose 256 -> 384 in lockstep so the baseline is applied, not clamped down.
check("tvOS normal remote VOD applies the raised 384 MiB baseline with disk cache off",
      remoteVODCap(diskCacheEnabled: false, baselineMiB: 384, configuredDiskCacheMiB: 512, reduced: false)
        == Int64(384 * mib))
check("tvOS normal remote VOD is capped at the 384 MiB RAM wall with disk cache on",
      remoteVODCap(diskCacheEnabled: true, baselineMiB: 384, configuredDiskCacheMiB: 512, reduced: false)
        == Int64(384 * mib))
check("tvOS reduced remote VOD stays at 96 MiB with disk cache off (unchanged)",
      remoteVODCap(diskCacheEnabled: false, baselineMiB: 96, configuredDiskCacheMiB: 192, reduced: true)
        == Int64(96 * mib))
check("tvOS reduced remote VOD cannot exceed 96 MiB with disk cache on (unchanged)",
      remoteVODCap(diskCacheEnabled: true, baselineMiB: 96, configuredDiskCacheMiB: 192, reduced: true)
        == Int64(96 * mib))
check("tvOS preserves a configured disk-cache ceiling below its 384 MiB wall",
      remoteVODCap(diskCacheEnabled: true, baselineMiB: 384, configuredDiskCacheMiB: 128, reduced: false)
        == Int64(128 * mib))
check("iOS and macOS disk-cache selection is unchanged when tvOS limit is not applied",
      remoteVODCap(diskCacheEnabled: true, baselineMiB: 256, configuredDiskCacheMiB: 512, reduced: false,
                   enforceTVOSLimit: false) == Int64(512 * mib))
check("iOS and macOS baseline selection is unchanged when disk cache is off",
      remoteVODCap(diskCacheEnabled: false, baselineMiB: 512, configuredDiskCacheMiB: 256, reduced: false,
                   enforceTVOSLimit: false) == Int64(512 * mib))

// MARK: - Pinned MPVKit disk-cache capability: preference cannot masquerade as payload offload

check("disk cache: pinned MPVKit payload offload remains explicitly unconfirmed",
      P.diskCachePayloadOffloadConfirmed == false)
check("disk cache settings: unconfirmed offload exposes an honest automatic RAM-bounded state",
      !P.diskCacheSizeSelectionAvailable
        && P.unavailableDiskCacheState == "Automatic RAM-bounded buffer"
        && P.unavailableDiskCacheAccessibilityHint.contains("unavailable")
        && P.unavailableDiskCacheAccessibilityHint.contains("RAM-bounded"))
check("disk cache settings: the unavailable footer names VortX Player, not an engine",
      P.unavailableDiskCacheAccessibilityHint.contains("VortX Player")
        && !["libmpv", "mpv", "AVPlayer", "KSPlayer", "AetherEngine"].contains {
            P.unavailableDiskCacheAccessibilityHint.localizedCaseInsensitiveContains($0)
        })
check("disk cache settings: dormant nonzero and unlimited preferences cannot appear selected",
      P.presentedDiskCacheSizeSelection(storedBytes: 2 << 30) == nil
        && P.presentedDiskCacheSizeSelection(storedBytes: -1) == nil)
check("disk cache: a nonzero user preference cannot arm unsupported payload offload",
      P.shouldArmDiskCache(payloadOffloadRequested: true, muted: false) == false)
check("disk cache: the muted preview remains unarmed",
      P.shouldArmDiskCache(payloadOffloadRequested: true, muted: true) == false)
check("disk cache: a stale armed bit cannot select the metadata cap or ramp for remote VOD",
      P.shouldUseDiskCacheForLoad(
        payloadOffloadRequested: true,
        diskCacheOnDiskArmed: true,
        live: false,
        local: false
      ) == false)
check("disk cache: ordinary and reduced RAM baselines survive a nonzero preference",
      remoteVODCap(
        diskCacheEnabled: P.shouldUseDiskCacheForLoad(
            payloadOffloadRequested: true,
            diskCacheOnDiskArmed: true,
            live: false,
            local: false
        ),
        baselineMiB: 384,
        configuredDiskCacheMiB: 128,
        reduced: false
      ) == Int64(384 * mib)
        && remoteVODCap(
            diskCacheEnabled: P.shouldUseDiskCacheForLoad(
                payloadOffloadRequested: true,
                diskCacheOnDiskArmed: true,
                live: false,
                local: false
            ),
            baselineMiB: 96,
            configuredDiskCacheMiB: 128,
            reduced: true
        ) == Int64(96 * mib))
check("disk cache: live and local loads never use the offload-only path",
      P.shouldUseDiskCacheForLoad(
        payloadOffloadRequested: true,
        diskCacheOnDiskArmed: true,
        live: true,
        local: false
      ) == false
        && P.shouldUseDiskCacheForLoad(
            payloadOffloadRequested: true,
            diskCacheOnDiskArmed: true,
            live: false,
            local: true
        ) == false)

let controllerURL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .appendingPathComponent("Sources/Player/MPVMetalViewController.swift")
let controllerSource = (try? String(contentsOf: controllerURL, encoding: .utf8)) ?? ""
check("disk cache wiring: setup uses the authoritative capability gate",
      controllerSource.contains("VortXCacheShedPolicy.shouldArmDiskCache("))
check("disk cache wiring: per-load cap and ramp share the confirmed-offload decision",
      controllerSource.contains("let usesConfirmedDiskOffload = VortXCacheShedPolicy.shouldUseDiskCacheForLoad(")
        && controllerSource.components(separatedBy: "if usesConfirmedDiskOffload {").count == 3)
check("disk cache wiring: the saved preference is diagnostic input, not a direct per-load branch",
      !controllerSource.contains("if DiskCacheSetting.diskCacheEnabled, !live, !isLocalStream"))
check("disk cache diagnostics: requested and confirmed capability are recorded without a cache path",
      controllerSource.contains("streaming cache requestedMode=")
        && controllerSource.contains("enabledAfterFleetGate=")
        && controllerSource.contains("payloadOffloadConfirmed=")
        && !controllerSource.contains("disk cache armed at "))

// MARK: - Guarded flush-defer on a warning (diag-23 FIX-C), now floor/step-parameterised

func deferFlush(
    available: UInt64,
    currentCap: Int,
    fill: Int,
    floor: Int = P.floorBytes,
    step: Int = P.stepBytes
) -> Bool {
    P.shouldDeferFlushOnWarning(
        availableBytes: available,
        physicalBytes: twoGiB,
        currentCapBytes: currentCap,
        cacheFillBytes: fill,
        floorBytes: floor,
        stepBytes: step
    )
}

// Under ample headroom the cap is held UNCHANGED, so the reduced cap the flush gate compares against is the
// current cap itself: defer iff the live cache already fits it (the drop would free nothing).
check("(a) ample headroom + fill below the (held) cap defers the flush",
      deferFlush(available: restoreThreshold, currentCap: 256 * mib, fill: 100 * mib) == true)
check("(a) fill exactly at the held cap still defers (nothing to free)",
      deferFlush(available: restoreThreshold, currentCap: 256 * mib, fill: 256 * mib) == true)
check("(a) headroom well past the restore bar still defers",
      deferFlush(available: restoreThreshold * 4, currentCap: 256 * mib, fill: 100 * mib) == true)

// Low headroom -> the drastic shed+flush fires, jetsam protection unchanged.
check("(b) one byte below the restore bar does NOT defer (drastic flush fires)",
      deferFlush(available: restoreThreshold - 1, currentCap: 256 * mib, fill: 100 * mib) == false)
check("(b) merely clearing the CLAMP threshold is not enough to defer",
      deferFlush(available: threshold, currentCap: 256 * mib, fill: 100 * mib) == false)
check("(b) zero available memory (strongest pressure signal) never defers",
      deferFlush(available: 0, currentCap: 256 * mib, fill: 100 * mib) == false)

// Ample headroom but the cache overflows the held cap -> the flush WOULD free real bytes, so do NOT defer.
check("(c) ample headroom + fill above the held cap does NOT defer (flush is doing real work)",
      deferFlush(available: restoreThreshold, currentCap: 256 * mib, fill: 300 * mib) == false)
check("(c) an unreadable fill (Int.max sentinel) never defers, however ample the headroom",
      deferFlush(available: restoreThreshold * 8, currentCap: 256 * mib, fill: Int.max) == false)

// The flush-defer query is orthogonal to the applied (non-increasing) cap: skipping the flush never grows it.
for current in [96 * mib, 128 * mib, 192 * mib, 256 * mib, 384 * mib] {
    let deferredBranch = deferFlush(available: restoreThreshold, currentCap: current, fill: 0)   // ample+empty
    let drasticBranch = deferFlush(available: 0, currentCap: current, fill: 0)                    // no headroom
    let capAmple = warnCap(current: current, available: restoreThreshold)
    let capLow = warnCap(current: current, available: 0)
    check("(d) current \(current >> 20)MiB: ample defers, low does not, and neither branch grows the cap",
          deferredBranch == true && drasticBranch == false && capAmple <= current && capLow <= current)
}

// MARK: - Single-flight cache-reanchor lifecycle (deterministic; no timers or sleeps)

// The controller supplies the real PlayerLoadToken. This harness uses Int so the narrow value type stays
// dependency-free and its ownership rules can be exercised without UIKit/libmpv.
let firstTimeout = DispatchWorkItem { }
var flightGate = CacheFlushSingleFlight<Int>()
check("single-flight: an idle gate admits the first owner", flightGate.admit(owner: 1) == .started)
let firstFlight = flightGate.install(
    owner: 1, reason: .memoryWarning, target: 1604, targetArgument: "1604.000",
    startUptime: 10, timeoutWorkItem: firstTimeout
)
check("single-flight: immutable target is recorded before command acceptance",
      firstFlight.id == 1 && firstFlight.owner == 1 && firstFlight.target == 1604
        && firstFlight.targetArgument == "1604.000"
        && firstFlight.phase == .seeking && firstFlight.result == .pending)
check("single-flight: duplicate warnings coalesce without replacing the target",
      flightGate.admit(owner: 1) == .coalesced && flightGate.admit(owner: 1) == .coalesced
        && flightGate.current?.coalescedCount == 2 && flightGate.current?.id == firstFlight.id)
check("single-flight: accepted exact seek waits for a libmpv seek event",
      flightGate.markSeekCommandAccepted(id: firstFlight.id + 1, owner: 1) == false
        && flightGate.markSeekCommandAccepted(id: firstFlight.id, owner: 2) == false
        && flightGate.markSeekCommandAccepted(id: firstFlight.id, owner: 1)
        && flightGate.current?.phase == .awaitingSeekEvent)
check("single-flight: queued old progress and restart cannot restore cache seeking before seek evidence",
      flightGate.completeOnProgress(owner: 1, observedPosition: 1605, progressEpsilon: 0.25) == nil
        && flightGate.completeOnPlaybackRestart(owner: 1) == nil
        && flightGate.current?.phase == .awaitingSeekEvent)
check("single-flight: only the exact owner observes the seek boundary",
      !flightGate.markSeekEventObserved(owner: 2)
        && flightGate.markSeekEventObserved(owner: 1)
        && flightGate.current?.phase == .settling)
check("single-flight: restart settles after the seek boundary and cancels timeout once",
      flightGate.completeOnPlaybackRestart(owner: 1, position: 1604, lowLevelSeeks: 1)?.result == .commandAccepted
        && flightGate.current == nil && firstTimeout.isCancelled)

var progressGate = CacheFlushSingleFlight<Int>()
let progressFlight = progressGate.install(
    owner: 32, reason: .proactiveMemoryPressure, target: 320, targetArgument: "320.000",
    startUptime: 32, timeoutWorkItem: DispatchWorkItem { }
)
_ = progressGate.markSeekCommandAccepted(id: progressFlight.id, owner: 32)
_ = progressGate.markSeekEventObserved(owner: 32)
check("single-flight: post-seek progress settles only for the exact owner and target",
      progressGate.completeOnProgress(owner: 33, observedPosition: 321, progressEpsilon: 0.25) == nil
        && progressGate.completeOnProgress(owner: 32, observedPosition: 320, progressEpsilon: 0.25) == nil
        && progressGate.completeOnProgress(owner: 32, observedPosition: 320.25, progressEpsilon: 0.25, lowLevelSeeks: 1)?.result == .commandAccepted
        && progressGate.current == nil)

var errorGate = CacheFlushSingleFlight<Int>()
let errorFlight = errorGate.install(
    owner: 11, reason: .memoryWarning, target: 11, targetArgument: "11.000",
    startUptime: 60, timeoutWorkItem: DispatchWorkItem { }
)
check("single-flight: exact seek command error finishes immediately without a terminal EOF exception",
      errorGate.seekCommandError(id: errorFlight.id, owner: 12) == nil
        && errorGate.seekCommandError(id: errorFlight.id, owner: 11)?.result == .seekCommandError
        && errorGate.current == nil)

var timeoutGate = CacheFlushSingleFlight<Int>()
let timeoutFlight = timeoutGate.install(
    owner: 13, reason: .memoryWarning, target: 14, targetArgument: "14.000",
    startUptime: 63, timeoutWorkItem: DispatchWorkItem { }
)
_ = timeoutGate.markSeekCommandAccepted(id: timeoutFlight.id, owner: 13)
check("single-flight: bounded timeout restores after command acceptance even if the seek event never arrives",
      timeoutGate.settle(id: timeoutFlight.id, owner: 13)?.result == .timedOut && timeoutGate.current == nil)

var replacementGate = CacheFlushSingleFlight<Int>()
let replacementFlight = replacementGate.install(
    owner: 7, reason: .memoryWarning, target: 7, targetArgument: "7.000",
    startUptime: 30, timeoutWorkItem: DispatchWorkItem { }
)
check("single-flight: a replacement cancels the old owner-bound transaction",
      replacementGate.reset()?.id == replacementFlight.id && replacementGate.current == nil)
let retainedFlight = replacementGate.install(
    owner: 8, reason: .pausedCacheClamp, target: 8, targetArgument: "8.000",
    startUptime: 31, timeoutWorkItem: DispatchWorkItem { }
)
check("single-flight: a stale owner cannot cancel another source's cache option restore",
      replacementGate.reset(owner: 7) == nil && replacementGate.current?.id == retainedFlight.id)

var independentA = CacheFlushSingleFlight<Int>()
var independentB = CacheFlushSingleFlight<Int>()
_ = independentA.install(
    owner: 10, reason: .memoryWarning, target: 10, targetArgument: "10.000",
    startUptime: 50, timeoutWorkItem: DispatchWorkItem { }
)
check("single-flight: two helper instances have independent gates",
      independentA.current != nil && independentB.current == nil && independentB.admit(owner: 10) == .started)

// Build 252's three exact maintenance shapes: preserve the playhead and transport intent,
// require an actual low-level seek, and never confuse an early zero with target restoration.
for (target, buffered, paused, reason) in [
    (3685.974, 50.688, false, CacheFlushReason.memoryWarning),
    (3693.815, 42.720, false, CacheFlushReason.memoryWarning),
    (3516.999, 221.248, true, CacheFlushReason.pausedCacheClamp)
] {
    var gate = CacheFlushSingleFlight<Int>()
    let snapshot = gate.install(owner: 252, reason: reason, target: target,
        targetArgument: String(target), startUptime: 0, timeoutWorkItem: DispatchWorkItem {},
        originalSeekableCache: "yes", lowLevelSeeksAtIssue: 7, wasPaused: paused)
    _ = gate.markSeekCommandAccepted(id: snapshot.id, owner: 252)
    check("252 target \(target) buffer \(buffered): acceptance alone cannot restore",
          gate.completeOnPlaybackRestart(owner: 252, position: target, lowLevelSeeks: 8) == nil)
    _ = gate.markSeekEventObserved(owner: 252)
    check("252: cached restart is not memory relief",
          gate.completeOnPlaybackRestart(owner: 252, position: target, lowLevelSeeks: 7) == nil)
    check("252: exactly one reissue preserves original deadline and option",
          gate.reissueAfterCachedRestart(owner: 252, lowLevelSeeks: 7)?.originalSeekableCache == "yes"
          && gate.current?.wasPaused == paused && gate.current?.target == target)
    check("252: queued pre-reissue callback cannot adopt new counter or restart position",
          !gate.acceptsEvent(id: snapshot.id, owner: 252, attempt: 0)
          && !gate.acceptsEvent(id: snapshot.id - 1, owner: 252, attempt: 1)
          && gate.acceptsEvent(id: snapshot.id, owner: 252, attempt: 1))
    _ = gate.markSeekCommandAccepted(id: snapshot.id, owner: 252)
    _ = gate.markSeekEventObserved(owner: 252)
    check("252: second cached restart never loops",
          gate.reissueAfterCachedRestart(owner: 252, lowLevelSeeks: 7) == nil)
    check("252: stale owner or zero never completes even after low-level work",
          gate.completeOnPlaybackRestart(owner: 251, position: target, lowLevelSeeks: 8) == nil
          && gate.completeOnPlaybackRestart(owner: 252, position: 0, lowLevelSeeks: 8) == nil)
    let done = gate.completeOnPlaybackRestart(owner: 252, position: target, lowLevelSeeks: 8)
    check("252: owned target landing restores original option and captured pause",
          done?.originalSeekableCache == "yes" && done?.wasPaused == paused && gate.current == nil)
    check("252: stale timeout cannot restore again", gate.settle(id: snapshot.id, owner: 252) == nil)

    var eof = SeekEOFRecoveryPolicy<Int>()
    eof.begin(owner: 252, target: target, wasPaused: paused, duration: 3740.529,
              origin: .cacheReanchor, now: 0)
    _ = eof.observeSeek(owner: 252)
    eof.observePosition(owner: 252, position: target)
    _ = eof.consumeEOFForReload(owner: 252)
    _ = eof.adoptReload(owner: 253)
    _ = eof.beginReloadSeek(owner: 253)
    _ = eof.observeSeek(owner: 253)
    check("252: reopened first frame at zero cannot restore high target",
          eof.completeReloadAtPosition(owner: 253, position: 0) == nil)
    _ = eof.updateTransportIntent(owner: 253, paused: !paused)
    check("252: latest viewer transport wins at exact landing",
          eof.completeReloadAtPosition(owner: 253, position: target)?.wasPaused == !paused)
}

// MARK: - Seek-adjacent EOF recovery (diag-13)

// This is intentionally a distinct state machine from cache flushing. Its most important negative is that
// accepted commands and a wall-clock alone are never evidence of a recoverable EOF.
var seekEOF = SeekEOFRecoveryPolicy<Int>()
seekEOF.begin(owner: 1, target: 631.53, wasPaused: true, duration: 1398.08, origin: .viewer, now: 100)
check("seek EOF: an accepted manual backseek alone cannot suppress EOF",
      !seekEOF.shouldRecoverEOF(owner: 1, now: 100.05))
check("seek EOF: accepted current mid-file target without SEEK is recoverable error, never completion",
      seekEOF.shouldRejectUnprovenEOF(owner: 1, now: 100.05)
        && !seekEOF.shouldRejectUnprovenEOF(owner: 1, now: 106))
check("seek EOF: only the same source can observe the seek boundary",
      seekEOF.observeSeek(owner: 2) == nil && seekEOF.current?.phase == .awaitingSeekEvent)
check("seek EOF: observed manual backseek EOF is recoverable mid-file",
      seekEOF.observeSeek(owner: 1) == .seekObserved
        && !seekEOF.shouldRecoverEOF(owner: 1, now: 100.05)
        && seekEOF.shouldRejectUnsettledEOF(owner: 1, now: 100.05))
seekEOF.observePosition(owner: 1, position: 620) // valid absolute-seek keyframe landing, not an arbitrary +/- target gate
check("seek EOF: owned post-SEEK position permits recovery without keyframe-distance heuristic",
      seekEOF.shouldRecoverEOF(owner: 1, now: 100.05))
let manualIntent = seekEOF.consumeEOFForReload(owner: 1)
check("seek EOF: one recovery consumes the original terminal candidate",
      manualIntent?.target == 631.53 && seekEOF.current?.phase == .awaitingReloadFile
        && !seekEOF.shouldRecoverEOF(owner: 1, now: 100.06))
check("seek EOF: reload owner is a fresh token and must restore target position before success",
      seekEOF.adoptReload(owner: 3)?.owner == 3
        && seekEOF.beginReloadSeek(owner: 3)?.phase == .awaitingReloadSeekEvent
        && seekEOF.observeSeek(owner: 3) == .awaitingReloadPosition
        && seekEOF.completeReloadAtPosition(owner: 3, position: 620) == nil
        && seekEOF.completeReloadAtPosition(owner: 3, position: 631.53)?.wasPaused == true
        && seekEOF.current == nil)

// A and B deliberately share an owner: this models consecutive scrubs in one loaded mpv item, where
// MPV_EVENT_SEEK offers no command id and an already-queued A callback must not certify B.
var rapidSameSource = SeekEOFRecoveryPolicy<Int>()
rapidSameSource.begin(owner: 40, target: 300, wasPaused: true, duration: 1398.08, origin: .viewer, now: 400)
let supersededA = rapidSameSource.supersedeForNewExplicitSeek()
rapidSameSource.cancel() // mirrors controller cancellation bookkeeping; ambiguity must survive through B begin
rapidSameSource.begin(owner: 40, target: 631.53, wasPaused: true, duration: 1398.08, origin: .viewer, now: 400.01)
_ = rapidSameSource.observeSeek(owner: 40)       // queued A SEEK
rapidSameSource.observePosition(owner: 40, position: 300) // queued A time-pos
check("seek EOF: rapid same-source A callbacks cannot certify superseding B",
      supersededA?.target == 300
        && rapidSameSource.current?.inheritedUnsettledSeekAmbiguity == true
        && rapidSameSource.current?.phase == .awaitingSeekEvent
        && !rapidSameSource.shouldRecoverEOF(owner: 40, now: 400.02)
        && rapidSameSource.shouldRejectUnprovenEOF(owner: 40, now: 400.02))
rapidSameSource.reset()
rapidSameSource.begin(owner: 41, target: 631.53, wasPaused: true, duration: 1398.08, origin: .viewer, now: 401)
check("seek EOF: a real source reset clears same-source ambiguity",
      rapidSameSource.current?.inheritedUnsettledSeekAmbiguity == false)

var directReplacement = SeekEOFRecoveryPolicy<Int>()
directReplacement.begin(owner: 40, target: 300, wasPaused: true, duration: 1398.08, origin: .viewer, now: 402)
directReplacement.begin(owner: 40, target: 631.53, wasPaused: true, duration: 1398.08, origin: .cacheReanchor, now: 402.01)
_ = directReplacement.observeSeek(owner: 40)
directReplacement.observePosition(owner: 40, position: 300)
check("seek EOF: direct cache begin cannot inherit an older viewer seek's callbacks",
      directReplacement.current?.phase == .awaitingSeekEvent
        && !directReplacement.shouldRecoverEOF(owner: 40, now: 402.02)
        && directReplacement.shouldRejectUnprovenEOF(owner: 40, now: 402.02))

var transportEOF = SeekEOFRecoveryPolicy<Int>()
transportEOF.begin(owner: 90, target: 3516.999, wasPaused: false, duration: 3740.529, origin: .cacheReanchor, now: 0)
check("252: viewer pause before EOF is retained without blocking ordinary transport",
      transportEOF.updateTransportIntent(owner: 90, paused: true) == nil && transportEOF.current?.wasPaused == true)
check("252: later Play supersedes parked maintenance intent before any reload",
      transportEOF.updateTransportIntent(owner: 90, paused: false) == nil && transportEOF.current?.wasPaused == false)
transportEOF.reset()
transportEOF.begin(owner: 10, target: 631.53, wasPaused: true, duration: 1398.08, origin: .viewer, now: 300)
_ = transportEOF.observeSeek(owner: 10)
_ = transportEOF.consumeEOFForReload(owner: 10)
_ = transportEOF.adoptReload(owner: 11)
check("seek EOF transport: Play during a paused recovery becomes the completion intent",
      transportEOF.updateTransportIntent(owner: 11, paused: false) != nil
        && transportEOF.beginReloadSeek(owner: 11) != nil
        && transportEOF.observeSeek(owner: 11) == .awaitingReloadPosition
        && transportEOF.completeReloadAtPosition(owner: 11, position: 631.53)?.wasPaused == false)

transportEOF.begin(owner: 12, target: 631.53, wasPaused: false, duration: 1398.08, origin: .viewer, now: 310)
_ = transportEOF.observeSeek(owner: 12)
_ = transportEOF.consumeEOFForReload(owner: 12)
_ = transportEOF.adoptReload(owner: 13)
check("seek EOF transport: Pause during a playing recovery becomes the completion intent",
      transportEOF.updateTransportIntent(owner: 13, paused: true) != nil
        && transportEOF.beginReloadSeek(owner: 13) != nil
        && transportEOF.observeSeek(owner: 13) == .awaitingReloadPosition
        && transportEOF.completeReloadAtPosition(owner: 13, position: 631.53)?.wasPaused == true)

transportEOF.begin(owner: 14, target: 631.53, wasPaused: false, duration: 1398.08, origin: .viewer, now: 320)
_ = transportEOF.observeSeek(owner: 14)
_ = transportEOF.consumeEOFForReload(owner: 14)
_ = transportEOF.adoptReload(owner: 15)
_ = transportEOF.updateTransportIntent(owner: 15, paused: false)
check("seek EOF transport: a manual seek can supersede forced pause and stale completion is fenced",
      transportEOF.supersedeReload()?.wasPaused == false
        && transportEOF.current == nil
        && transportEOF.completeReloadAtPosition(owner: 15, position: 631.53) == nil)

var clampEOF = SeekEOFRecoveryPolicy<Int>()
clampEOF.begin(owner: 7, target: 909.992, wasPaused: true, duration: 1398.08, origin: .cacheReanchor, now: 200)
_ = clampEOF.observeSeek(owner: 7)
clampEOF.observePosition(owner: 7, position: 905)
check("seek EOF: paused maintenance reanchor has the same source-fenced mid-file recovery",
      clampEOF.shouldRecoverEOF(owner: 7, now: 200.1))
var nearEndEOF = SeekEOFRecoveryPolicy<Int>()
nearEndEOF.begin(owner: 7, target: 909.992, wasPaused: true, duration: 915, origin: .cacheReanchor, now: 200)
_ = nearEndEOF.observeSeek(owner: 7)
nearEndEOF.observePosition(owner: 7, position: 905)
check("seek EOF: true EOF near duration remains terminal",
      !nearEndEOF.shouldRecoverEOF(owner: 7, now: 200.1)
        && !nearEndEOF.shouldRejectUnsettledEOF(owner: 7, now: 200.1))
var unknownDurationEOF = SeekEOFRecoveryPolicy<Int>()
unknownDurationEOF.begin(owner: 7, target: 909.992, wasPaused: true, duration: 0, origin: .cacheReanchor, now: 200)
_ = unknownDurationEOF.observeSeek(owner: 7)
check("seek EOF: unknown duration remains terminal",
      !unknownDurationEOF.shouldRecoverEOF(owner: 7, now: 200.1)
        && !unknownDurationEOF.shouldRejectUnsettledEOF(owner: 7, now: 200.1))
check("seek EOF: stale source event cannot consume recovery",
      clampEOF.consumeEOFForReload(owner: 8) == nil && clampEOF.current?.owner == 7)
check("seek EOF: an old observed seek expires rather than reclassifying a later genuine EOF",
      !clampEOF.shouldRecoverEOF(owner: 7, now: 206))
var slowSeek = SeekEOFRecoveryPolicy<Int>()
slowSeek.begin(owner: 30, target: 600, wasPaused: true, duration: 1800, origin: .viewer, now: 100)
_ = slowSeek.observeSeek(owner: 30)
check("seek EOF: a cold seek without landing cannot become episode completion after five seconds",
      slowSeek.shouldRejectUnsettledEOF(owner: 30, now: 140)
        && !slowSeek.shouldRejectUnsettledEOF(owner: 31, now: 140))
slowSeek.observePosition(owner: 30, position: 598, now: 140)
check("seek EOF: bounded recovery is adjacent to first actual landing, not time spent buffering",
      slowSeek.shouldRecoverEOF(owner: 30, now: 142)
        && !slowSeek.shouldRecoverEOF(owner: 30, now: 146))
slowSeek.observePosition(owner: 30, position: 900, now: 440)
check("seek EOF: ordinary position ticks cannot indefinitely renew recovery eligibility",
      !slowSeek.shouldRecoverEOF(owner: 30, now: 442))
_ = slowSeek.supersedeForNewExplicitSeek()
slowSeek.begin(owner: 30, target: 300, wasPaused: false, duration: 1800, origin: .viewer, now: 450)
check("seek EOF: a completed first seek does not poison the next ordinary seek as ambiguous",
      slowSeek.observeSeek(owner: 30) == .seekObserved)
_ = clampEOF.consumeEOFForReload(owner: 7)
_ = clampEOF.adoptReload(owner: 9)
check("seek EOF: second EOF during recovery is failure-only, never another completion candidate",
      clampEOF.reloadIsInFlight(owner: 9)
        && !clampEOF.shouldRecoverEOF(owner: 9, now: 200.2))

// Source contracts here are intentionally small and semantic: they keep this executable harness useful even
// when the controller cannot be compiled outside the Apple target. The full command/lifecycle mutants live in
// MPVCacheFlushReceiptContractTests.swift.
let policyURL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .appendingPathComponent("Sources/Player/CacheShedPolicy.swift")
if let policySource = try? String(contentsOf: policyURL, encoding: .utf8) {
    check("single-flight: policy source declares a finite reason and narrow value gate",
          policySource.contains("enum CacheFlushReason: String, Equatable")
            && policySource.contains("struct CacheFlushSingleFlight<Owner: Equatable>"))
    check("single-flight: reanchor waits for an observed seek before accepting progress or restart",
          policySource.contains("case awaitingSeekEvent")
            && policySource.contains("case settling")
            && policySource.contains("case commandAccepted = \"command-accepted\"")
            && policySource.contains("markSeekCommandAccepted")
            && policySource.contains("markSeekEventObserved")
            && policySource.contains("mutating func settle(id: UInt64, owner: Owner)")
            && !policySource.contains("awaitingSeekReply")
            && !policySource.contains("awaitingRestart")
            && !policySource.contains("playbackRestart")
            && !policySource.contains("markSeek(id:"))
    check("single-flight: flight source stores owner, immutable target argument, phase, result, and timeout",
          policySource.contains("let owner: Owner")
            && policySource.contains("let targetArgument: String")
            && policySource.contains("var phase: Phase")
            && policySource.contains("var result: Result")
            && policySource.contains("var timeoutWorkItem: DispatchWorkItem?"))
    check("single-flight: phase model has no generic completion latch or paused cache park",
          policySource.contains("case awaitingSeekEvent")
            && policySource.contains("case settling")
            && !policySource.contains("case awaitingSeekReply")
            && !policySource.contains("case awaitingRestart")
            && !policySource.contains("sawSeek")
            && !policySource.contains("mutating func markSeek(id:")
            && !policySource.contains("PausedCachePark"))
}

// MARK: - Beta 26 stutter fix: the in-band flush is edge-triggered (one per headroom episode)

// The 3 GB Apple TV 4K field regime: pressure = 384 MiB, restore = 768 MiB, and os_proc_available_memory
// PARKED at ~410 MiB with advisory warnings every minute or two. Each warning used to re-run the destructive
// drop-buffers + re-anchor seek (~15 s of disruption) - the metronome-steady mid-play stutter. The gate must
// fire once per episode, hold while headroom stays parked in-band, never gate below the pressure bar, and
// leave the ample-headroom regime exactly as shipped.
let bandPressure = UInt64(384 * mib)
let bandRestore = UInt64(768 * mib)

check("(g) first in-band warning still flushes (latch unset)",
      !P.shouldDeferInBandFlush(
        availableBytes: UInt64(410 * mib), pressureThresholdBytes: bandPressure,
        restoreThresholdBytes: bandRestore, policyDefer: false,
        hasFlushedSinceHeadroomRecovered: false))
check("(g) second in-band warning at the same parked headroom defers",
      P.shouldDeferInBandFlush(
        availableBytes: UInt64(410 * mib), pressureThresholdBytes: bandPressure,
        restoreThresholdBytes: bandRestore, policyDefer: false,
        hasFlushedSinceHeadroomRecovered: true))
check("(g) below the pressure bar the latch NEVER defers (jetsam relief unconditional)",
      !P.shouldDeferInBandFlush(
        availableBytes: UInt64(300 * mib), pressureThresholdBytes: bandPressure,
        restoreThresholdBytes: bandRestore, policyDefer: false,
        hasFlushedSinceHeadroomRecovered: true)
      && !P.shouldDeferInBandFlush(
        availableBytes: 0, pressureThresholdBytes: bandPressure,
        restoreThresholdBytes: bandRestore, policyDefer: true,
        hasFlushedSinceHeadroomRecovered: true))
check("(g) at or above the restore bar the strict level-triggered gate alone decides (unchanged)",
      P.shouldDeferInBandFlush(
        availableBytes: bandRestore, pressureThresholdBytes: bandPressure,
        restoreThresholdBytes: bandRestore, policyDefer: true,
        hasFlushedSinceHeadroomRecovered: false)
      && !P.shouldDeferInBandFlush(
        availableBytes: bandRestore + UInt64(mib), pressureThresholdBytes: bandPressure,
        restoreThresholdBytes: bandRestore, policyDefer: false,
        hasFlushedSinceHeadroomRecovered: true))
check("(g) a level-triggered defer inside the band still holds even before any latch",
      P.shouldDeferInBandFlush(
        availableBytes: UInt64(420 * mib), pressureThresholdBytes: bandPressure,
        restoreThresholdBytes: bandRestore, policyDefer: true,
        hasFlushedSinceHeadroomRecovered: false))

// MARK: - Memory keeps falling after the one clamp of this file

// Free memory the bedroom TV reported on 2026-12-29 before the system ended the app mid-episode. The cache
// was already clamped to its floor, so nothing answered the fall. Samples are 15 seconds apart.
let threeGiB = UInt64(3) << 30
func relieved(_ samples: [Int], cached: Int = 192, inFlight: Bool = false) -> [Int] {
    var last: Double?
    var acted: [Int] = []
    for (index, free) in samples.enumerated() {
        let now = Double(index) * Proactive.sampleInterval
        guard Proactive.shouldRelieveInPlace(availableMemoryBytes: UInt64(free * mib), physicalMemoryBytes: threeGiB,
                                             cachedBytes: cached * mib, secondsSinceLastFlush: last.map { now - $0 },
                                             flushInFlight: inFlight) else { continue }
        last = now
        acted.append(free)
    }
    return acted
}
check("the logged fall is answered before memory is gone", relieved([420, 310, 208, 150, 56, 17]) == [56])
check("steady playback at 400 to 420 MiB free is never interrupted", relieved(Array(repeating: 405, count: 40)).isEmpty)
check("nothing changes at or above 128 MiB free", relieved(Array(repeating: 128, count: 8)).isEmpty)
check("a low but stable reading interrupts at most once a minute",
      relieved(Array(repeating: 100, count: 9)).count == 3)
check("an almost empty cache is left alone, a flush would free nothing", relieved([100, 40], cached: 24).isEmpty)
check("a running flush is never doubled", relieved([100, 40], inFlight: true).isEmpty)
check("no memory left at all is still answered", relieved([0]) == [0])
var reads = 0
for free in [900, 405, 128, 100] {
    _ = Proactive.shouldRelieveInPlace(availableMemoryBytes: UInt64(free * mib), physicalMemoryBytes: threeGiB,
                                       cachedBytes: { reads += 1; return 192 * mib }(), secondsSinceLastFlush: nil,
                                       flushInFlight: false)
}
check("the player is only asked for its cache size when memory is low", reads == 1)

// On 2026-12-30 a flush at 408 MiB free was skipped because the resume seek had not settled. It still counted
// as this episode's one flush, so the next warning was deferred and free memory fell to 74 MiB.
var usedFlush = false
let warnings: [CacheFlushDisposition] = [.skipped, .started, .started]
let acted = warnings.map { outcome -> Bool in
    let deferred = P.shouldDeferInBandFlush(availableBytes: UInt64(409 * mib), pressureThresholdBytes: UInt64(384 * mib),
        restoreThresholdBytes: UInt64(768 * mib), policyDefer: false, hasFlushedSinceHeadroomRecovered: usedFlush)
    if !deferred, outcome.freesMemory { usedFlush = true }
    return !deferred
}
check("a skipped flush does not use up the one flush of a pressure episode", acted == [true, true, false])
check("joining a running flush does count", CacheFlushDisposition.coalesced.freesMemory)

// MARK: - Result

print("")
if failures == 0 { print("ALL PASS"); exit(0) } else { print("\(failures) FAILED"); exit(1) }
}
