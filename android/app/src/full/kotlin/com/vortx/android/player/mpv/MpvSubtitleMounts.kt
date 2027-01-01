package com.vortx.android.player.mpv

import com.vortx.android.player.subtitles.SubtitleMountBase
import com.vortx.android.player.subtitles.SubtitleMountLedger

/** The few native subtitle calls a mount needs. MpvPlayer backs it with libmpv under its subtitle gate. */
internal interface MpvSubtitlePort {
    fun command(args: Array<String>)
    fun setProperty(name: String, value: String)
    fun trackList(): String?
    fun sid(): Int?
}

/**
 * Every subtitle file this player mounts goes through here, so the mount ledger of the load is asked before
 * each `sub-add` (design 5.7). A (subtitle, base) already mounted in this load is selected again and never
 * adds a file; a full ledger, or a file the player's own retention bound refuses, mounts nothing and leaves
 * the active subtitle exactly as it is. Call only under MpvPlayer's subtitle gate; no I/O happens here.
 */
internal class MpvSubtitleMounts(val ledger: SubtitleMountLedger) {
    sealed interface Result {
        data class Mounted(val trackId: Int) : Result
        data class Reselected(val trackId: Int) : Result
        data object Full : Result

        /** The file was handed to the native player, which did not confirm it; it stays retained until teardown. */
        data object Failed : Result
    }

    /** [retain] admits the file to the player's own retention bound; it runs only when a new file is needed. */
    fun mount(port: MpvSubtitlePort, subtitleKey: String, base: SubtitleMountBase, path: String, bytes: Long,
              visible: Boolean = true, retain: () -> Boolean): Result =
        when (val decision = ledger.request(subtitleKey, base, bytes)) {
            is SubtitleMountLedger.Decision.Reselect -> {
                select(port, decision.trackId, visible)
                if (port.sid() == decision.trackId) Result.Reselected(decision.trackId) else Result.Failed
            }
            SubtitleMountLedger.Decision.Full -> Result.Full
            SubtitleMountLedger.Decision.Add -> {
                if (!retain()) {
                    Result.Full
                } else {
                    port.command(arrayOf("sub-add", path, "select"))
                    // Restore the held choice on a recheck. A fresh selection still turns the track on.
                    port.setProperty("sub-visibility", if (visible) "yes" else "no")
                    val trackId = uniqueMpvExternalSubtitleId(port.trackList(), path, port.sid())
                    if (trackId == null) {
                        Result.Failed
                    } else {
                        ledger.record(subtitleKey, base, trackId, bytes)
                        Result.Mounted(trackId)
                    }
                }
            }
        }

    /** Select a variant this load already mounted; a pair the ledger does not hold writes nothing. */
    fun reselect(port: MpvSubtitlePort, subtitleKey: String, base: SubtitleMountBase): Int? {
        val known = ledger.trackKeys().any { it.value == SubtitleMountLedger.MountKey(subtitleKey, base) }
        if (!known) return null
        val decision = ledger.request(subtitleKey, base, 0) as? SubtitleMountLedger.Decision.Reselect ?: return null
        select(port, decision.trackId)
        return decision.trackId.takeIf { port.sid() == it }
    }

    private fun select(port: MpvSubtitlePort, trackId: Int, visible: Boolean = true) {
        for ((name, value) in mpvPrimarySubtitleWrites(port.sid(), trackId, visible)) port.setProperty(name, value)
    }
}
