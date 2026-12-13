package com.vortx.android.player

import com.vortx.android.config.RemoteConfigDefaults
import com.vortx.android.model.Playable
import java.net.URI
import java.util.Locale

/**
 * The prefetch handoff of the next episode (Apple `BingePrefetchHandoff.swift`). Near the end of an episode the
 * engine opens the prepared next episode ahead of the advance, so the advance adopts an open that is already
 * running instead of starting a cold one (6.7 s of the 7.1 s binge on the owner's Mac was that open).
 *
 * libmpv: `prefetch-playlist`, `keep-open=always` and a `loadfile <url> append`; mpv opens the appended entry
 * once the playing demuxer reaches its end, and a same-URL `loadfile replace` adopts it.
 *
 * A started prefetch cannot be cancelled. The global `demuxer-max-bytes`, read live by both demuxers, bounds it,
 * so until the next `loadfile` or the core's destruction no write exceeds its bound: [BingePrefetchConfig.CAP_BYTES]
 * while the playing file is read to its end, and half the request (never under that cap) after a seek out of
 * cache makes the playing file read again while the prefetch keeps reading. With `cache-on-disk` the byte cap
 * counts only metadata, so a core running the disk cache never arms.
 *
 * Media3 does not arm yet ([PlayerEngine.supportsNextEpisodePrefetch] stays false on ExoPlayer): a queued next
 * MediaItem needs its own metadata load and embedded reference capture while the current episode still plays,
 * and [ExoMetadataInputs] tracks one load, so beginning the next one would drop the current episode's facts.
 * Media3 opens the captured final URL instead ([media3TransportTarget]).
 */
internal object BingePrefetchConfig {
    /**
     * Android's own remote switch. Apple's `bingePrefetchHandoff` turns Apple TV on by a remote true, and Apple's
     * controller keeps mpv's own end seek out of a kept-open file's position (`MPVKeptOpenPositionPolicy`). MpvPlayer
     * does not yet: armed, a skip past what a truncated source can still serve reads as the duration at the end
     * check. So Apple's remote true must never turn Android on. Port that rule before this key turns on.
     */
    const val REMOTE_CONFIG_KEY = "bingePrefetchHandoffAndroid"
    /** Off on Android until a device check ([RemoteConfigDefaults.FEATURE_BINGE_PREFETCH_HANDOFF]). */
    const val BAKED_DEFAULT = RemoteConfigDefaults.FEATURE_BINGE_PREFETCH_HANDOFF
    /** A matched open slower than this was not the prefetch (mpv logs its reuse only at verbose level). */
    const val USED_OPEN_CEILING_MS = 1_500L
    /** Arm only in the last 150 s of the file, as on Apple. */
    const val ARM_WINDOW_MS = 150_000L
    /** The prepared value must stay claimable this long past the end: the phone's 6 s Up Next plus slack. */
    const val ADVANCE_MARGIN_MS = 10_000L
    /** `demuxer-max-bytes` while a started prefetch can be reading (Apple's iPhone and Apple TV cap). */
    const val CAP_BYTES = 64L * 1024L * 1024L

    fun isEnabled(feature: (String, Boolean) -> Boolean): Boolean = feature(REMOTE_CONFIG_KEY, BAKED_DEFAULT)

    /** The core was built with `cache-on-disk` armed, where `demuxer-max-bytes` no longer bounds a prefetch. */
    fun diskCacheArmed(preInitOptions: List<Pair<String, String>>): Boolean =
        preInitOptions.any { (name, value) -> name == "cache-on-disk" && value == "yes" }

    fun inArmWindow(positionMs: Long, durationMs: Long): Boolean =
        durationMs > 0L && positionMs >= 0L && durationMs - positionMs in 0L..ARM_WINDOW_MS

    /**
     * How long the host's prepared next value must stay claimable for this tick's arm (the rest of this file plus
     * [ADVANCE_MARGIN_MS]), or null when the switch is off or the file is outside the arm window, so the host
     * does not read the value at all.
     */
    fun holdMs(positionMs: Long, durationMs: Long, feature: (String, Boolean) -> Boolean): Long? =
        if (inArmWindow(positionMs, durationMs) && isEnabled(feature)) durationMs - positionMs + ADVANCE_MARGIN_MS else null
}

/** Everything the arm gate needs, sampled on one progress tick. */
internal data class BingePrefetchArmCandidate(
    val enabled: Boolean,
    /** The engine can prefetch the next episode (libmpv's playlist prefetch, Media3's playlist). */
    val engineSupports: Boolean,
    val live: Boolean,
    val inArmWindow: Boolean,
    /** The end of this file takes the automatic advance (the end-of-episode branch, mirrored). */
    val autoplayAdvances: Boolean,
    val stillWatchingDue: Boolean,
    val advanceInFlight: Boolean,
    /** The prepared next value can no longer change before the advance. */
    val transportSettled: Boolean,
    /** The URL the advance would open for the prepared next episode. */
    val url: String?,
)

internal enum class BingePrefetchHold(val wire: String) {
    SWITCH_OFF("switch-off"), ENGINE("engine"), LIVE("live"), WINDOW("window"), NO_ADVANCE("no-advance"),
    STILL_WATCHING("still-watching"), ADVANCING("advancing"), UNSETTLED("unsettled"), NO_VALUE("no-value"),
    SCHEME("scheme"), LOOPBACK("loopback"),
}

internal object BingePrefetchArmGate {
    /** Why this tick must not arm, or null to arm. */
    fun hold(candidate: BingePrefetchArmCandidate): BingePrefetchHold? {
        if (!candidate.enabled) return BingePrefetchHold.SWITCH_OFF
        if (!candidate.engineSupports) return BingePrefetchHold.ENGINE
        if (candidate.live) return BingePrefetchHold.LIVE
        if (!candidate.inArmWindow) return BingePrefetchHold.WINDOW
        if (!candidate.autoplayAdvances) return BingePrefetchHold.NO_ADVANCE
        if (candidate.stillWatchingDue) return BingePrefetchHold.STILL_WATCHING
        if (candidate.advanceInFlight) return BingePrefetchHold.ADVANCING
        if (!candidate.transportSettled) return BingePrefetchHold.UNSETTLED
        val url = candidate.url ?: return BingePrefetchHold.NO_VALUE
        val scheme = runCatching { URI(url).scheme }.getOrNull()?.lowercase(Locale.ROOT)
        if (scheme != "http" && scheme != "https") return BingePrefetchHold.SCHEME
        val host = PlayerLoadDiagnostics.hostOf(url) ?: return BingePrefetchHold.SCHEME
        if (isLoopback(host)) return BingePrefetchHold.LOOPBACK
        return null
    }

    /** The engine side: a live engine whose playing file showed its first frame, and a different next file. */
    fun engineAdmits(released: Boolean, playbackStarted: Boolean, playingUrl: String?, nextUrl: String): Boolean =
        !released && playbackStarted && playingUrl != null && nextUrl != playingUrl

    /** The end-of-episode branch counts this advance first, then compares (Apple `stillWatchingDue`). */
    fun stillWatchingDue(promptEnabled: Boolean, consecutiveAutoAdvances: Int, after: Int): Boolean =
        promptEnabled && consecutiveAutoAdvances + 1 >= maxOf(1, after)

    private fun isLoopback(host: String): Boolean =
        host == "localhost" || host.endsWith(".localhost") || host == "::1" || host.startsWith("127.")
}

/** One arm check on the player's progress tick (Apple `armBingePrefetchIfEligible`). */
internal object BingePrefetchArmTick {
    /**
     * Whether the end of this file takes the automatic advance: PlayerScreen's end-of-episode effect leaves on
     * an error or a mismatch verdict, stops for the sleep timer, finishes a downloaded file through its own
     * path, and a trailer or a cast session never advances here. The host's value already accounts for the queue.
     */
    fun autoplayAdvances(
        sleepAtEpisodeEnd: Boolean,
        localSession: Boolean,
        trailer: Boolean,
        castOwned: Boolean,
        runtimeMismatch: Boolean,
        knownAudioMismatch: Boolean,
        qualityMismatch: Boolean,
        hasError: Boolean,
    ): Boolean = !sleepAtEpisodeEnd && !localSession && !trailer && !castOwned && !runtimeMismatch &&
        !knownAudioMismatch && !qualityMismatch && !hasError

    /**
     * The prepared next episode to hand the engine on this tick, or null. [prepared] is the host's value, read
     * without claiming it and only once it stays settled for [BingePrefetchConfig.holdMs]; the gate judges the URL
     * the advance opens.
     */
    fun nextToArm(
        enabled: Boolean,
        engineSupports: Boolean,
        live: Boolean,
        positionMs: Long,
        durationMs: Long,
        autoplayAdvances: Boolean,
        advanceInFlight: Boolean,
        prepared: Playable?,
    ): Playable? {
        val hold = BingePrefetchArmGate.hold(BingePrefetchArmCandidate(
            enabled = enabled,
            engineSupports = engineSupports,
            live = live,
            inArmWindow = BingePrefetchConfig.inArmWindow(positionMs, durationMs),
            autoplayAdvances = autoplayAdvances,
            // Android's binge boundary prompt runs when the NEXT episode mounts (StillWatchingPolicy at mount)
            // and pauses that episode after the advance opened it, so it never stops this advance.
            stillWatchingDue = false,
            advanceInFlight = advanceInFlight,
            transportSettled = prepared != null,
            url = prepared?.let { it.transportUrl ?: it.url },
        ))
        return prepared.takeIf { hold == null }
    }
}

/**
 * What was armed for the advance, frozen: the advance of the armed episode and add-on link opens exactly
 * [armedUrl], even when a newer capture would now choose another URL (Apple `BingePrefetchArmRecord`). [armedUrl]
 * is the final URL when one was adopted at arming, else the add-on link. [resolvedAtMs] is when that final URL was
 * captured (the [com.vortx.android.player.warm.PreparedTransportPolicy] clock), null for an add-on link arm.
 */
internal data class BingePrefetchArmRecord(
    val episodeId: String?,
    val sourceUrl: String,
    val armedUrl: String,
    val resolvedAtMs: Long?,
) {
    val opensFinal: Boolean get() = armedUrl != sourceUrl

    /**
     * The frozen URL only while mpv can still adopt its open ([reusableUrl] is the armed or orphaned prefetch
     * URL), for exactly the armed episode and link, and while a frozen final URL is fresh: a stale signed URL
     * would play from the prefetched buffer and then fail its first reconnect mid-episode. An add-on link arm
     * keeps its link at any age.
     */
    fun adopts(episodeId: String?, sourceUrl: String, reusableUrl: String?, nowMs: Long): Boolean {
        if (reusableUrl == null || reusableUrl != armedUrl) return false
        if (episodeId != this.episodeId || sourceUrl != this.sourceUrl) return false
        if (!opensFinal) return true
        val captured = resolvedAtMs ?: return false
        return com.vortx.android.player.warm.PreparedTransportPolicy.isFresh(captured, nowMs)
    }

    /** What the advance opens: [armedUrl] when [adopts], else [open]. */
    fun target(episodeId: String?, sourceUrl: String, reusableUrl: String?, nowMs: Long, open: () -> String): String =
        if (adopts(episodeId, sourceUrl, reusableUrl, nowMs)) armedUrl else open()

    override fun toString(): String = "armed host=${PlayerLoadDiagnostics.hostOf(armedUrl) ?: "-"} final=$opensFinal"
}

/**
 * The engine an accepted advance parks for the next mount (PlayerScreen): Android builds a new engine for every
 * accepted episode, so without the carry the prefetched open would be destroyed with the old engine.
 */
internal object BingePrefetchCarry {
    /** Park only an engine that already opens the accepted episode, and only once [detach] took it from its holder. */
    fun parks(adopts: Boolean, detach: () -> Boolean): Boolean = adopts && detach()

    /**
     * The next mount takes the parked engine only on its own route, never for an engine switch resume (which
     * reopens at the live position), only while its download admission holds, and only if the engine adopts.
     */
    fun takes(routeMatches: Boolean, resumeAtMs: Long, admitted: Boolean, adopts: () -> Boolean): Boolean =
        routeMatches && resumeAtMs < 0L && admitted && adopts()

    /**
     * A carried engine still holds the previous episode's speed, audio delay and decoder choice, while the new
     * mount shows 1.0x, 0 s and Hardware and applies only what differs from those. Back to them first.
     */
    fun resetPlaybackState(engine: PlayerEngine) {
        engine.setPlaybackSpeed(DEFAULT_SPEED)
        if (engine.audioDelayAvailable) engine.setAudioDelay(0.0)
        if (engine.hardwareDecodingAvailable) engine.setHardwareDecoding(true)
    }

    private const val DEFAULT_SPEED = 1.0f
}

/** The libmpv commands the handoff sends. The player runs them against the core; tests record them. */
internal interface MpvPrefetchCommandSink {
    fun setPrefetchOption(name: String, value: String): Boolean
    /** `loadfile <url> append`; the appended playlist entry id. */
    fun appendPrefetchEntry(url: String): Long?
    /** `playlist-remove` of the entry with this id, if it is still in the playlist. */
    fun removePrefetchEntry(id: Long): Boolean
}

/** What an accepted replace did to an armed or started prefetch. */
internal sealed interface MpvPrefetchReplaceOutcome {
    data object NotArmed : MpvPrefetchReplaceOutcome
    data class Matched(val prefetchStarted: Boolean) : MpvPrefetchReplaceOutcome
    data object Mismatched : MpvPrefetchReplaceOutcome
}

/** One core's prefetch handoff (Apple `MPVPrefetchHandoff`). The player owns it behind its own lock. */
internal class MpvPrefetchHandoff<Owner : Any>(val capBytes: Long) {
    data class Armed<Owner>(val owner: Owner, val url: String, val entryId: Long)

    sealed interface ArmOutcome {
        data class Armed(val entryId: Long) : ArmOutcome
        data class Refused(val reason: String) : ArmOutcome
    }

    enum class CapChange {
        /** The playing file is read to its end and the prefetch starts: [capBytes]. */
        LOWER,
        /** A seek out of cache makes the playing file read again while the prefetch keeps reading: shared. */
        SHARE,
    }

    var armed: Armed<Owner>? = null
        private set
    /** `demuxer-max-bytes` is held at [capBytes] because a started prefetch may be reading. */
    var capLowered: Boolean = false
        private set
    /**
     * The URL whose prefetch mpv started, armed or orphaned by a disarm, until the next replace. While set, no cap
     * write exceeds the share ([clamp]).
     */
    var prefetchedUrl: String? = null
        private set
    /** The load that spent its one arm. */
    private var spentOwner: Owner? = null

    fun keepsOpen(owner: Owner): Boolean = armed?.owner == owner

    /** Nothing is armed and [owner] has not spent its one arm. */
    fun canArm(owner: Owner): Boolean = armed == null && spentOwner != owner

    /**
     * [diskCacheArmed]: the core runs `cache-on-disk`, where `demuxer-max-bytes` no longer bounds the prefetch, so
     * it refuses and spends the arm.
     */
    fun arm(owner: Owner, url: String, requestIdentityMatches: Boolean, diskCacheArmed: Boolean,
            sink: MpvPrefetchCommandSink): ArmOutcome {
        if (armed != null) return ArmOutcome.Refused("armed")
        if (spentOwner == owner) return ArmOutcome.Refused("once")
        if (diskCacheArmed) {
            spentOwner = owner
            return ArmOutcome.Refused("disk-cache")
        }
        if (!requestIdentityMatches) return ArmOutcome.Refused("headers")
        spentOwner = owner
        if (!sink.setPrefetchOption("prefetch-playlist", "yes") || !sink.setPrefetchOption("keep-open", "always") ||
            !sink.setPrefetchOption("keep-open-pause", "no")) {
            optionsOff(sink)
            return ArmOutcome.Refused("option")
        }
        val entryId = sink.appendPrefetchEntry(url) ?: run {
            optionsOff(sink)
            return ArmOutcome.Refused("append")
        }
        armed = Armed(owner, url, entryId)
        return ArmOutcome.Armed(entryId)
    }

    /**
     * A `demuxer-cache-state` sample of [owner]'s file. The first sample with the demuxer at its end lowers the
     * cap: mpv starts the prefetch on that same condition (player/playloop.c handle_update_cache).
     */
    fun observeCache(owner: Owner, demuxerEof: Boolean): CapChange? {
        val current = armed ?: return null
        if (current.owner != owner || !demuxerEof || capLowered) return null
        capLowered = true
        prefetchedUrl = current.url
        return CapChange.LOWER
    }

    /**
     * A seek to [targetSeconds] while the cap is held. [cachedStart] is the earliest start of the cached seekable
     * ranges (null when mpv reports none). A seek before it leaves the cache: the playing demuxer must read again,
     * but the started prefetch keeps reading, so the two share the cap instead of the playing file taking all of
     * it back. A later end of its reading lowers the cap again while armed.
     */
    fun observeSeek(targetSeconds: Double, cachedStart: Double?): CapChange? {
        if (!capLowered || !targetSeconds.isFinite() || targetSeconds >= (cachedStart ?: Double.POSITIVE_INFINITY)) {
            return null
        }
        capLowered = false
        return CapChange.SHARE
    }

    /**
     * Every runtime `demuxer-max-bytes` write passes through here. Held: [capBytes]. Shared with a started
     * prefetch: half the request, never under [capBytes], so the two demuxers together stay within the request.
     */
    fun clamp(requestedBytes: Long): Long = when {
        capLowered -> minOf(requestedBytes, capBytes)
        prefetchedUrl != null -> minOf(requestedBytes, maxOf(capBytes, requestedBytes / 2))
        else -> requestedBytes
    }

    /**
     * A non-advance end of the arm. The entry goes FIRST: with it still queued, `keep-open=no` would let mpv
     * advance into it. A started prefetch keeps its bound (it cannot be cancelled). [owner] null disarms any.
     */
    fun disarm(owner: Owner?, sink: MpvPrefetchCommandSink): Boolean {
        val current = armed ?: return false
        if (owner != null && current.owner != owner) return false
        armed = null
        sink.removePrefetchEntry(current.entryId)
        optionsOff(sink)
        return true
    }

    /**
     * After an accepted `loadfile <url> replace`. The replace already cleared mpv's playlist and either adopted
     * the prefetch or abandoned it, so keep-open and the playlist prefetch go off only now.
     */
    fun completeReplace(url: String, sink: MpvPrefetchCommandSink): MpvPrefetchReplaceOutcome {
        val armedUrl = armed?.url
        val started = prefetchedUrl
        if (armed != null) optionsOff(sink)
        armed = null
        capLowered = false
        prefetchedUrl = null
        val candidate = armedUrl ?: started ?: return MpvPrefetchReplaceOutcome.NotArmed
        return if (candidate == url) MpvPrefetchReplaceOutcome.Matched(prefetchStarted = started == url)
        else MpvPrefetchReplaceOutcome.Mismatched
    }

    /**
     * START_FILE of [startedEntryId]. If it is the appended entry, mpv advanced into it by itself (after an error
     * end, which keep-open does not hold), so the caller removes it and the arm is over.
     */
    fun unexpectedAdvance(startedEntryId: Long): Long? {
        val current = armed ?: return null
        if (current.entryId != startedEntryId) return null
        armed = null
        return current.entryId
    }

    /** The core was destroyed. */
    fun reset() {
        armed = null
        capLowered = false
        prefetchedUrl = null
        spentOwner = null
    }

    private fun optionsOff(sink: MpvPrefetchCommandSink) {
        sink.setPrefetchOption("keep-open", "no")
        sink.setPrefetchOption("prefetch-playlist", "no")
    }
}

/**
 * One end of file per load. With keep-open the armed file never sends END_FILE eof, so the player synthesizes it
 * from `eof-reached`; a later real END_FILE of the same load (after a disarm) is then ignored.
 */
internal class MpvEofDedupe<Owner : Any> {
    var claimed: Owner? = null
        private set

    fun claim(owner: Owner): Boolean {
        if (claimed == owner) return false
        claimed = owner
        return true
    }

    /**
     * An `eof-reached` change of [owner]'s file. Only a set flag on the file the arm keeps open is its end, once:
     * mpv sends no END_FILE eof for it.
     */
    fun keptOpenEnd(eofReached: Boolean, keptOpenOwner: Owner?, owner: Owner): Boolean =
        eofReached && keptOpenOwner == owner && claim(owner)

    /** The real END_FILE eof of a load whose kept-open end already ran (after a disarm) is the same end. */
    fun swallowsTerminal(isEof: Boolean, owner: Owner): Boolean = isEof && claimed == owner
}

/**
 * The two fields of mpv's `demuxer-cache-state` node, as mpv prints it, that the handoff reads: `eof`, and the
 * earliest `start` in `seekable-ranges`. mpv sends no top-level seekable start.
 */
internal object MpvDemuxerCacheState {
    private val eofField = Regex("\"eof\"\\s*:\\s*true")
    private val seekableRanges = Regex("\"seekable-ranges\"\\s*:\\s*\\[([^\\]]*)]")
    private val rangeStart = Regex("\"start\"\\s*:\\s*(-?\\d{1,12}(?:\\.\\d{1,12})?(?:[eE][+-]?\\d{1,3})?)")

    fun atEof(cacheState: String?): Boolean = cacheState != null && eofField.containsMatchIn(cacheState)

    fun seekableStart(cacheState: String?): Double? {
        val ranges = cacheState?.let { seekableRanges.find(it)?.groupValues?.get(1) } ?: return null
        return rangeStart.findAll(ranges).mapNotNull { it.groupValues[1].toDoubleOrNull() }.minOrNull()
    }
}

internal object BingePrefetchLabel {
    /** A matched URL with a started prefetch and an open inside the ceiling is the reuse; slower is missed. */
    fun label(outcome: MpvPrefetchReplaceOutcome, openMs: Long?): BingeHandoffPrefetch = when (outcome) {
        MpvPrefetchReplaceOutcome.NotArmed -> BingeHandoffPrefetch.NOT_ARMED
        MpvPrefetchReplaceOutcome.Mismatched -> BingeHandoffPrefetch.MISSED
        is MpvPrefetchReplaceOutcome.Matched ->
            if (outcome.prefetchStarted && openMs != null && openMs <= BingePrefetchConfig.USED_OPEN_CEILING_MS) {
                BingeHandoffPrefetch.USED
            } else {
                BingeHandoffPrefetch.MISSED
            }
    }
}
