package com.vortx.android.player

import java.util.UUID

/** Both presentation modes belong to an already mounted, unrestricted local video. */
internal fun canFloatVideo(
    adult: Boolean, privateSession: Boolean, live: Boolean, trailer: Boolean, video: Boolean,
    solo: Boolean, local: Boolean, current: Boolean,
) = adult && !privateSession && !live && !trailer && video && solo && local && current

/** A logical playback session can outlive a decoder reload or a change of audio output. */
internal class PictureSource(private val engine: Any, private val route: Long, private val load: Long) {
    private var invalid = false

    fun matches(candidate: Any, output: Long, revision: Long): Boolean {
        if (candidate !== engine || output != route || revision != load) invalid = true
        return !invalid
    }
}

private const val MINI_CONTROLS_HEIGHT = 56

/** Safe drawing area in dp. Keep transport targets separate from both the picture and the rails. */
internal data class MiniPlayerLayout(
    val sideBySide: Boolean, val videoWidth: Int, val videoHeight: Int, val top: Int,
    val browserWidth: Int, val browserHeight: Int, val controlsHeight: Int = MINI_CONTROLS_HEIGHT,
)

internal fun miniPlayerLayout(width: Int, height: Int): MiniPlayerLayout? {
    if (width < 240 || height < 200) return null
    val wide = width >= 480 && width > height
    val videoWidth = if (wide) width * 45 / 100 else width
    val heightLimit = if (wide) height - MINI_CONTROLS_HEIGHT else minOf(height * 2 / 5, height - MINI_CONTROLS_HEIGHT - 200)
    val videoHeight = minOf(videoWidth * 9 / 16, heightLimit)
    if (videoHeight < 90) return null
    return MiniPlayerLayout(
        wide, videoWidth, videoHeight,
        top = if (wide) (height - MINI_CONTROLS_HEIGHT - videoHeight) / 2 else 0,
        browserWidth = if (wide) width - videoWidth else width,
        browserHeight = if (wide) height else height - videoHeight - MINI_CONTROLS_HEIGHT,
    )
}

internal enum class MiniAction {
    TOGGLE, RESTORE, CLOSE;

    fun move(x: Int, rtl: Boolean) = entries[(ordinal + if (rtl) -x else x).coerceIn(entries.indices)]
}

/** Never capture an engine here. The sole playback host supplies the same actions as its transport. */
internal class MiniPlayerVisit(
    private val current: () -> Boolean,
    private val toggle: () -> Unit,
    private val restore: () -> Unit,
    private val close: () -> Unit,
) {
    private var retired = false

    fun retire() { retired = true }

    fun perform(action: MiniAction) {
        if (retired) return
        if (!current()) return retire()
        if (action != MiniAction.TOGGLE) retire()
        when (action) {
            MiniAction.TOGGLE -> toggle()
            MiniAction.RESTORE -> restore()
            MiniAction.CLOSE -> close()
        }
    }
}

/** A new system window gets new PendingIntent identities, even for the same source and Activity. */
internal class PictureLease(private val current: () -> Boolean) {
    val id: String = UUID.randomUUID().toString()
    private var retired = false
    fun retire() { retired = true }
    fun active(): Boolean {
        if (!retired && !current()) retire()
        return !retired
    }
    fun accepts(token: String?, inPip: Boolean) = inPip && token == id && active()
}
