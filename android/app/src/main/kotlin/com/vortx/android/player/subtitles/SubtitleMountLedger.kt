package com.vortx.android.player.subtitles

/**
 * What a mounted subtitle file holds (design 5.7): the file as delivered, the engine's corrected cues, or the
 * file retimed by one frame rate ratio. One subtitle has at most MOUNT_BASES_PER_SUBTITLE of them.
 */
sealed interface SubtitleMountBase {
    val id: String

    data object Original : SubtitleMountBase {
        override val id: String = "original"
    }

    data object EngineCorrected : SubtitleMountBase {
        override val id: String = "engineCorrected"
    }

    data class Ratio(val ratio: SubtitleFrameRatio) : SubtitleMountBase {
        override val id: String get() = "$RATIO_PREFIX${ratio.id}"
    }

    companion object {
        private const val RATIO_PREFIX = "ratio:"

        fun fromId(id: String): SubtitleMountBase? = when {
            id == Original.id -> Original
            id == EngineCorrected.id -> EngineCorrected
            id.startsWith(RATIO_PREFIX) -> SubtitleFrameRatio.fromId(id.removePrefix(RATIO_PREFIX))?.let(::Ratio)
            else -> null
        }
    }
}

/**
 * The mount ledger for one load (design 5.7). Players release subtitle files only at teardown and nothing
 * removes a track, so every timing variant is mounted at most once per (subtitle, base) and then reselected.
 * The player asks [request] before every mount and calls [record] after a mount succeeded; a refusal leaves
 * the active subtitle exactly as it is. [isVariant] lets the track list hide every app-mounted file.
 *
 * The defaults are the Android libmpv bounds: ANDROID_MPV_RETAINED_FILES files and the unchanged 32 MiB
 * byte bound of MpvPlayer. A new ledger belongs to each load.
 */
class SubtitleMountLedger(
    val maxFiles: Int = SubtitleTimingContract.ANDROID_MPV_RETAINED_FILES,
    val maxBytes: Long = ANDROID_MPV_RETAINED_BYTES,
) {
    data class MountKey(val subtitleKey: String, val base: SubtitleMountBase)

    sealed interface Decision {
        /** Already mounted in this load: select [trackId] again. Never counts toward a bound. */
        data class Reselect(val trackId: Int) : Decision

        /** Mount the file, then [record] its track id. */
        data object Add : Decision

        /** No room: mount nothing, change nothing, and tell the viewer once (N_SUB_LIMIT). */
        data object Full : Decision
    }

    private data class Mounted(val trackId: Int, val bytes: Long)

    private val mounted = LinkedHashMap<MountKey, Mounted>()
    private var recordedBytes = 0L

    /** The pair on screen after the last reselect or recorded mount; a refusal never moves it. */
    var active: MountKey? = null
        @Synchronized get
        private set

    val count: Int @Synchronized get() = mounted.size

    val bytes: Long @Synchronized get() = recordedBytes

    @Synchronized
    fun request(subtitleKey: String, base: SubtitleMountBase, bytes: Long): Decision {
        val key = MountKey(subtitleKey, base)
        mounted[key]?.let { existing ->
            active = key
            return Decision.Reselect(existing.trackId)
        }
        if (bytes < 0 || mounted.size >= maxFiles || bytes > maxBytes - recordedBytes) return Decision.Full
        return Decision.Add
    }

    /** Called after a mount reported [trackId]. The ledger follows what the player holds, even past a bound. */
    @Synchronized
    fun record(subtitleKey: String, base: SubtitleMountBase, trackId: Int, bytes: Long) {
        val key = MountKey(subtitleKey, base)
        if (key !in mounted) {
            mounted[key] = Mounted(trackId, bytes.coerceAtLeast(0))
            recordedBytes += bytes.coerceAtLeast(0)
        }
        active = key
    }

    /** Every track the app mounted in this load and the (subtitle, base) it holds. */
    @Synchronized
    fun trackKeys(): Map<Int, MountKey> = mounted.entries.associate { (key, value) -> value.trackId to key }

    /** True for every track the app mounted, original base included, so none of them adds a list row. */
    @Synchronized
    fun isVariant(trackId: Int): Boolean = mounted.values.any { it.trackId == trackId }

    companion object {
        /** MpvPlayer's byte bound for retained subtitle files (32 MiB); this wave does not move it. */
        const val ANDROID_MPV_RETAINED_BYTES: Long = 32L * 1024 * 1024
    }
}
