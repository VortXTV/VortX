package com.vortx.android.player

import android.content.Context
import kotlin.math.roundToLong
import com.vortx.android.model.TrackPreferencesStore

/** Local overrides follow the existing skip step until the viewer changes a direction. */
internal data class PlayerSeekSteps(
    val back: String = DEFAULT,
    val forward: String = DEFAULT,
    val chapterEdges: Boolean = false,
) {
    fun stepMs(ahead: Boolean, legacy: String): Long {
        val override = if (ahead) forward else back
        val seconds = override.takeIf(::valid)?.toLong() ?: legacy.toLongOrNull()?.takeIf { it in 1L..86400L } ?: 10L
        return seconds * 1000L
    }

    /** Chapter mode applies to picture edges and remote jumps, never to the timed +/- controls. */
    fun edgeTarget(
        ahead: Boolean, legacy: String, positionMs: Long, durationMs: Long, chapters: List<PlayerChapter>, live: Boolean,
    ): Long? {
        if (live || durationMs <= 0L) return null
        val position = positionMs.coerceIn(0L, durationMs)
        if (chapterEdges) {
            val chapter = shoulderTarget(ahead, position, durationMs, chapters, false, false, live)
            if (chapter is ControllerShoulderTarget.Chapter) return (chapter.seconds * 1000).roundToLong()
        }
        val step = stepMs(ahead, legacy)
        return if (ahead) position + minOf(step, durationMs - position) else (position - step).coerceAtLeast(0)
    }

    companion object {
        const val DEFAULT = "default"
        fun valid(value: String) = SeekStepSetting.choices.any { it.first == value }
    }
}

internal object PlayerInputSettings {
    private const val FILE = "vortx_player_input"
    private fun local(context: Context) = context.applicationContext.getSharedPreferences(FILE, Context.MODE_PRIVATE)

    fun steps(context: Context): PlayerSeekSteps {
        val prefs = local(context)
        fun step(key: String) = prefs.getString(key, null)?.takeIf(PlayerSeekSteps::valid) ?: PlayerSeekSteps.DEFAULT
        return PlayerSeekSteps(step("back"), step("forward"), prefs.getBoolean("chapters", false))
    }

    fun setSteps(context: Context, steps: PlayerSeekSteps) {
        local(context).edit().putString("back", steps.back).putString("forward", steps.forward)
            .putBoolean("chapters", steps.chapterEdges).apply()
    }

    private fun device(context: Context) =
        context.applicationContext.getSharedPreferences(TrackPreferencesStore.PREFS_FILE, Context.MODE_PRIVATE)

    fun controllerEnabled(context: Context) = device(context)
        .getBoolean(ControllerActionTable.SETTING_KEY, ControllerActionTable.SETTING_DEFAULT)

    fun setControllerEnabled(context: Context, enabled: Boolean) {
        device(context).edit().putBoolean(ControllerActionTable.SETTING_KEY, enabled).apply()
    }
}
