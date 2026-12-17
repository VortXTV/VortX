package com.vortx.android.player

import com.vortx.android.diagnostics.DiagnosticRedaction
import com.vortx.android.diagnostics.DiagnosticsLog
import java.net.URI
import java.util.Locale

/** How the player reaches one load's media (Apple `PlayerLoadTransportKind`). */
internal enum class PlayerLoadTransportKind(val wire: String) {
    /** The add-on's own URL. The player follows any redirect itself, inside its open. */
    ADDON("addon"),
    /** A final media URL resolved ahead of the load: the prepared next episode's captured transport. */
    FINAL("final"),
    /** A server or proxy on this device (streaming server, NNTP, trailer proxy). */
    LOOPBACK("loopback");

    companion object {
        fun classify(url: String, resolvedFinal: Boolean = false): PlayerLoadTransportKind {
            val host = PlayerLoadDiagnostics.hostOf(url)
            if (host != null && isLoopback(host)) return LOOPBACK
            return if (resolvedFinal) FINAL else ADDON
        }

        private fun isLoopback(host: String): Boolean =
            host == "localhost" || host == "::1" || host.startsWith("127.") || host.endsWith(".localhost")
    }
}

/**
 * The release lines that time one load (Apple `PlayerLoadDiagnostics`). A media URL can carry a token in its
 * user info, path or query, so a line names the host and a short per-run hash of the whole URL, never the URL.
 */
internal object PlayerLoadDiagnostics {
    private const val MAX_FORMAT_LENGTH = 32
    private const val FORMAT_CHARACTERS = "abcdefghijklmnopqrstuvwxyz0123456789,_-"
    private val byteSeeksField = Regex("\"debug-byte-level-seeks\"\\s*:\\s*(\\d{1,18})")

    fun hostOf(url: String): String? = runCatching { URI(url).host }.getOrNull()
        ?.trim('[', ']')?.lowercase(Locale.ROOT)?.takeIf { it.isNotEmpty() }

    fun issuedLine(token: Long, entryId: Long?, kind: PlayerLoadTransportKind, url: String, startMs: Long): String {
        val start = if (startMs > 0L) String.format(Locale.ROOT, "%.3f", startMs / 1000.0) else "-"
        return "loadfile issued token=$token entry=${entryId ?: "-"} kind=${kind.wire} host=${hostOf(url) ?: "-"} " +
            "url=${DiagnosticRedaction.token("url", url)} start=$start"
    }

    fun startFileLine(token: Long?, entryId: Long, sinceLoadfileMs: Long?): String =
        "start-file token=${token ?: "-"} entry=$entryId afterLoadfileMs=${sinceLoadfileMs ?: "-"}"

    fun openStatsLine(token: Long, fileFormat: String?, openMs: Long?, byteSeeks: Long?): String {
        val format = fileFormat?.let(::sanitizedFormat)?.takeIf { it.isNotEmpty() } ?: "-"
        return "open stats token=$token format=$format openMs=${openMs ?: "-"} byteSeeks=${byteSeeks ?: "-"}"
    }

    /** A demuxer name is a short plain word list ("matroska,webm"); anything else is dropped and it is capped. */
    fun sanitizedFormat(raw: String): String =
        raw.lowercase(Locale.ROOT).filter { it in FORMAT_CHARACTERS }.take(MAX_FORMAT_LENGTH)

    /** The pinned mpv answers `demuxer-cache-state` as a JSON map string; only this one counter is read. */
    fun byteLevelSeeks(cacheState: String?): Long? =
        cacheState?.let { byteSeeksField.find(it)?.groupValues?.get(1)?.toLongOrNull() }
}

/** An event holds the original mount, even when another load reuses this URL during a native read. */
internal class LoadTimingOwner(val generation: Long, val url: String, val mount: Any?, val elapsedMs: Long) {
    fun openStats(fileFormat: String?, cacheState: String?): String =
        PlayerLoadDiagnostics.openStatsLine(generation, fileFormat, elapsedMs, PlayerLoadDiagnostics.byteLevelSeeks(cacheState))
}

internal data class LoadNarration(val line: String, val owner: LoadTimingOwner?)

/**
 * One engine's load timing. [begin] stamps the time before `loadfile`, because START_FILE (and even
 * FILE_LOADED) can arrive before the command returns its playlist entry id. A START_FILE with no entry id yet
 * is attributed to the newest load: the previous file's START_FILE always came before this load began.
 */
internal class PlayerLoadTimingLedger(private val nowMs: () -> Long = { System.nanoTime() / 1_000_000L }) {
    private data class Issue(val token: Long, val url: String, val startMs: Long, val atMs: Long, val entryId: Long?,
                             val openedUrl: String, val mount: Any?, val returned: Boolean = false)

    private var issue: Issue? = null

    /** [url] owns the load's marks; [openedUrl] is what the engine opened (a prepared final URL, else [url]). */
    @Synchronized
    fun begin(token: Long, url: String, startMs: Long, openedUrl: String = url, mount: Any? = null) {
        issue = Issue(token, url, startMs, nowMs(), entryId = null, openedUrl = openedUrl, mount = mount)
    }

    /** A load this ledger does not narrate (a trailer). Later events are not attributed to an older load. */
    @Synchronized
    fun clear() {
        issue = null
    }

    @Synchronized
    fun issued(entryId: Long?, clockFallback: Long? = null): String? {
        val current = issue ?: return null
        // A missing command result after return is different from a command still in flight.
        // Only the proven replacement used for clock admission can stand in for the missing ID.
        val expected = entryId?.takeIf { it >= 0L } ?: clockFallback?.takeIf { it >= 0L }
        issue = current.copy(entryId = expected, returned = true)
        return PlayerLoadDiagnostics.issuedLine(current.token, entryId,
            PlayerLoadTransportKind.classify(current.openedUrl, resolvedFinal = current.openedUrl != current.url),
            current.openedUrl, current.startMs)
    }

    @Synchronized
    fun startFile(entryId: Long, generation: Long): LoadNarration? {
        val current = issue?.takeIf { it.token == generation } ?: return null
        val owner = if (entryId >= 0L && (!current.returned || current.entryId == entryId)) currentOwner(generation) else null
        return LoadNarration(PlayerLoadDiagnostics.startFileLine(owner?.generation, entryId, owner?.elapsedMs), owner)
    }

    @Synchronized
    fun currentOwner(generation: Long): LoadTimingOwner? = issue?.takeIf { it.token == generation }?.let {
        LoadTimingOwner(it.token, it.url, it.mount, nowMs() - it.atMs)
    }
}

/** One point of a binge handoff, from the end of an episode to the next one's first frame and audio. */
internal enum class BingeHandoffMark(val wire: String, val presentation: Boolean = false) {
    LOADFILE("loadfile"), START_FILE("start"), LOADED("loaded"), FRAME("frame", true), AUDIO("audio"),
    CLOCK("clock", true), AUDIO_ONLY("audioOnly", true),
}

/** Only a renderer callback certifies a video frame. A sidecar remount adds no presentation. */
internal fun PlaybackStartupEvidence.handoffMark(): BingeHandoffMark? = when (this) {
    PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME -> BingeHandoffMark.FRAME
    PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK -> BingeHandoffMark.CLOCK
    PlaybackStartupEvidence.AUDIO_ONLY -> BingeHandoffMark.AUDIO_ONLY
    PlaybackStartupEvidence.SAME_MEDIA_REMOUNT, PlaybackStartupEvidence.AWAITING, PlaybackStartupEvidence.UNAVAILABLE -> null
}

/** Whether a prefetched next file was ready at the handoff ([BingePrefetchLabel]). */
internal enum class BingeHandoffPrefetch(val wire: String) { USED("used"), MISSED("missed"), NOT_ARMED("not-armed") }

/** What the next episode's load opened: the add-on URL, or a final URL resolved ahead of it. */
internal enum class BingeHandoffTransport(val wire: String) { FINAL("final"), ADDON("addon") }

/**
 * The one handoff summary line (Apple `BingeHandoffRecorder`). Marks can arrive before the player binds the
 * next load (the engine marks loadfile and START_FILE while it loads), so the latest load's marks wait in one
 * slot until the bind adopts them. Only a load bound within [MAX_ARM_AGE_MS] of an end of episode is written.
 */
internal class BingeHandoffRecorder<Owner : Any>(
    private val nowMs: () -> Long = { System.nanoTime() / 1_000_000L },
    private val label: (Owner) -> String,
    private val emit: (String) -> Unit,
) {
    companion object {
        const val MAX_ARM_AGE_MS = 120_000L
    }

    private var eofAtMs: Long? = null
    private var initialPrefetch = BingeHandoffPrefetch.NOT_ARMED
    private var prefetch = initialPrefetch
    private var transport = BingeHandoffTransport.ADDON
    private var owner: Owner? = null
    private var mount: Any? = null
    private var marks = mutableMapOf<BingeHandoffMark, Long>()
    /** The loadfile mark is the bind time until the engine marks the real one: Android builds the next
     *  engine after the accepted switch, so its loadfile comes after the bind. */
    private var loadfileProvisional = false
    private var stagedOwner: Owner? = null
    private var stagedMount: Any? = null
    private var stagedPrefetch: BingeHandoffPrefetch? = null
    private var stagedMarks = mutableMapOf<BingeHandoffMark, Long>()
    private var written = false

    fun armAtEof(prefetch: BingeHandoffPrefetch = BingeHandoffPrefetch.NOT_ARMED) {
        val now = nowMs()
        synchronized(this) {
            eofAtMs = now
            initialPrefetch = prefetch
            transport = BingeHandoffTransport.ADDON
            owner = null
            mount = null
            // The outgoing file can have exactly the same URL. Only adopt marks after this EOF.
            clearStage()
            marks = mutableMapOf()
            loadfileProvisional = false
            written = false
        }
    }

    /** A retry of the same advance binds its newer load and drops the older load's marks; EOF stays. */
    fun bind(owner: Owner, transport: BingeHandoffTransport = BingeHandoffTransport.ADDON, mount: Any? = null) {
        val now = nowMs()
        synchronized(this) {
            val eof = eofAtMs ?: return
            if (written || now < eof || now - eof > MAX_ARM_AGE_MS) return
            this.owner = owner
            this.mount = mount
            this.transport = transport
            val staged = stagedOwner == owner && stagedMount === mount
            marks = if (staged) stagedMarks else mutableMapOf()
            prefetch = if (staged) stagedPrefetch ?: initialPrefetch else initialPrefetch
            clearStage()
            loadfileProvisional = BingeHandoffMark.LOADFILE !in marks
            if (loadfileProvisional) marks[BingeHandoffMark.LOADFILE] = now
        }
    }

    private fun clearStage() {
        stagedOwner = null
        stagedMount = null
        stagedPrefetch = null
        stagedMarks = mutableMapOf()
    }

    /** The engine's prefetch verdict belongs only to the bound or staged load that produced it. */
    @Synchronized
    fun notePrefetch(prefetch: BingeHandoffPrefetch, owner: Owner, mount: Any? = null) {
        if (eofAtMs == null || written) return
        if (owner == this.owner && mount === this.mount) this.prefetch = prefetch
        else if (owner == stagedOwner && mount === stagedMount) stagedPrefetch = prefetch
    }

    fun mark(mark: BingeHandoffMark, owner: Owner, mount: Any? = null) {
        val now = nowMs()
        val line = synchronized(this) {
            val eof = eofAtMs ?: return
            if (written || now < eof) return
            if (owner == this.owner && mount === this.mount) {
                if (mark == BingeHandoffMark.LOADFILE && loadfileProvisional) {
                    marks[BingeHandoffMark.LOADFILE] = now
                    loadfileProvisional = false
                } else {
                    marks.putIfAbsent(mark, now)
                }
                if (BingeHandoffMark.AUDIO !in marks || marks.keys.none { it.presentation }) return
                written = true
                summary(label(owner))
            } else {
                if (mark.presentation) return
                if (mark == BingeHandoffMark.LOADFILE) {
                    stagedOwner = owner
                    stagedMount = mount
                    stagedPrefetch = null
                    stagedMarks = mutableMapOf(BingeHandoffMark.LOADFILE to now)
                } else if (owner == stagedOwner && mount === stagedMount) {
                    stagedMarks.putIfAbsent(mark, now)
                }
                return
            }
        }
        emit(line)
    }

    /** The deadline of a lane that never marks audio. Writes what is known, once. */
    fun finish(owner: Owner, mount: Any? = null) {
        val line = synchronized(this) {
            if (owner != this.owner || mount !== this.mount || written) return
            written = true
            summary(label(owner))
        }
        emit(line)
    }

    private fun summary(label: String): String {
        val anchor = eofAtMs ?: 0L
        fun offset(mark: BingeHandoffMark): String {
            val at = marks[mark] ?: return "-"
            return if (at >= anchor) "+${at - anchor}ms" else "-${anchor - at}ms"
        }
        val otherEvidence = marks.keys.firstOrNull { it.presentation && it != BingeHandoffMark.FRAME }
            ?.let { "${it.wire}=${offset(it)} " }.orEmpty()
        return "handoff token=$label eof=+0ms loadfile=${offset(BingeHandoffMark.LOADFILE)} " +
            "start=${offset(BingeHandoffMark.START_FILE)} loaded=${offset(BingeHandoffMark.LOADED)} " +
            "frame=${offset(BingeHandoffMark.FRAME)} audio=${offset(BingeHandoffMark.AUDIO)} " +
            otherEvidence + "prefetch=${prefetch.wire} transport=${transport.wire}"
    }
}

/** The app's one handoff summary, bound to a mount and labelled with a URL hash. */
internal object BingeHandoffTrace {
    val recorder = BingeHandoffRecorder<String>(
        label = { DiagnosticRedaction.token("url", it) },
        emit = { DiagnosticsLog.log("binge", it) },
    )
}
