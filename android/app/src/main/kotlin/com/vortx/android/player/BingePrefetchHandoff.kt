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
 * Media3 does not arm yet ([PlayerEngine.supportsNextEpisodePrefetch] stays false on ExoPlayer): a queued next
 * MediaItem needs its own metadata load and embedded reference capture while the current episode still plays,
 * and [ExoMetadataInputs] tracks one load, so beginning the next one would drop the current episode's facts.
 * Media3 opens the captured final URL instead ([media3TransportTarget]).
 */
internal object BingePrefetchConfig {
    /** The remote switch, the same key on every platform. */
    const val REMOTE_CONFIG_KEY = "bingePrefetchHandoff"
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

    /** The end-of-episode branch counts this advance first, then compares (Apple `stillWatchingDue`). */
    fun stillWatchingDue(promptEnabled: Boolean, consecutiveAutoAdvances: Int, after: Int): Boolean =
        promptEnabled && consecutiveAutoAdvances + 1 >= maxOf(1, after)

    private fun isLoopback(host: String): Boolean =
        host == "localhost" || host.endsWith(".localhost") || host == "::1" || host.startsWith("127.")
}

/** One arm check on the player's progress tick (Apple `armBingePrefetchIfEligible`). */
internal object BingePrefetchArmTick {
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
 * [armedUrl], even when a newer capture or an expired one would now choose another URL (Apple
 * `BingePrefetchArmRecord`). [armedUrl] is the final URL when one was adopted at arming, else the add-on link.
 */
internal data class BingePrefetchArmRecord(val episodeId: String?, val sourceUrl: String, val armedUrl: String) {
    val opensFinal: Boolean get() = armedUrl != sourceUrl

    fun target(episodeId: String?, sourceUrl: String, open: () -> String): String =
        if (episodeId == this.episodeId && sourceUrl == this.sourceUrl) armedUrl else open()

    override fun toString(): String = "armed host=${PlayerLoadDiagnostics.hostOf(armedUrl) ?: "-"} final=$opensFinal"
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

    enum class CapChange { LOWER, RESTORE }

    var armed: Armed<Owner>? = null
        private set
    /** `demuxer-max-bytes` is held at [capBytes] because a started prefetch may be reading. */
    var capLowered: Boolean = false
        private set
    /** The URL whose prefetch mpv started, armed or orphaned by a disarm, until the next replace. */
    var prefetchedUrl: String? = null
        private set
    /** The load that spent its one arm. */
    private var spentOwner: Owner? = null

    fun keepsOpen(owner: Owner): Boolean = armed?.owner == owner

    /** Nothing is armed and [owner] has not spent its one arm. */
    fun canArm(owner: Owner): Boolean = armed == null && spentOwner != owner

    fun arm(owner: Owner, url: String, requestIdentityMatches: Boolean, sink: MpvPrefetchCommandSink): ArmOutcome {
        if (armed != null) return ArmOutcome.Refused("armed")
        if (spentOwner == owner) return ArmOutcome.Refused("once")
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

    /** A seek before the cached range: the playing demuxer must read again, so its own cap comes back. */
    fun observeSeekOutOfCache(): CapChange? {
        if (!capLowered) return null
        capLowered = false
        return CapChange.RESTORE
    }

    /** Every runtime `demuxer-max-bytes` write passes through here. */
    fun clamp(requestedBytes: Long): Long = if (capLowered) minOf(requestedBytes, capBytes) else requestedBytes

    /**
     * A non-advance end of the arm. The entry goes FIRST: with it still queued, `keep-open=no` would let mpv
     * advance into it. A started prefetch keeps its clamp (it cannot be cancelled). [owner] null disarms any.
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

    companion object {
        fun <Owner : Any> synthesizes(eofReached: Boolean, keptOpenOwner: Owner?, owner: Owner): Boolean =
            eofReached && keptOpenOwner == owner
    }
}

/** The two fields of mpv's `demuxer-cache-state` JSON map the handoff reads. */
internal object MpvDemuxerCacheState {
    private val eofField = Regex("\"eof\"\\s*:\\s*true")
    private val seekableStartField = Regex("\"seekable-start\"\\s*:\\s*(-?\\d{1,12}(?:\\.\\d{1,12})?)")

    fun atEof(cacheState: String?): Boolean = cacheState != null && eofField.containsMatchIn(cacheState)

    fun seekableStart(cacheState: String?): Double? =
        cacheState?.let { seekableStartField.find(it)?.groupValues?.get(1)?.toDoubleOrNull() }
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
