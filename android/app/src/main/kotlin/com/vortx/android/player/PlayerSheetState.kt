package com.vortx.android.player

import androidx.compose.runtime.MutableState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue

internal enum class ControlSheet {
    NONE,
    SOURCES,
    SOURCE_AUDIO,
    QUALITY,
    EPISODES,
    VIDEO,
    BROWSE,
    LIVE,
    AUDIO,
    VOLUME,
    SUBTITLE,
    SECOND_SUBTITLE,
    CAPTION_VOICE,
    READING,
    SCENE_CARE,
    SUBTITLE_SETTINGS,
    /** The Timing page's frame rate list (design S2). */
    SUBTITLE_RATIO,
    /** The line picker of "Match a line I heard" (design S3). */
    SUBTITLE_LINE,
    CUE_PREVIEW,
    CAPTION_TRANSLATION,
    SUBTITLE_EAR,
    AUDIO_SETTINGS,
    SPEED,
    CHAPTERS,
    MORE,
    REPLAY,
    EDIT_CONTROLS,
    JELLYFIN_PROGRESS,
    JELLYFIN_TEXT,
    JELLYFIN_VIDEO,
    PLAYER_SETTINGS,
    SKIP_EDITOR,
    TITLE_SKIPS,
    TITLE_INTRO,
    TITLE_RECAP,
    TITLE_CREDITS,
    SLEEP,
    SEEK_BAR_STYLE,
    PICTURE_PREVIEWS,
    HDR_TONE_MAP,
    SHARE,
    INFO,
    KEYBOARD_SHORTCUTS,
    GAMEPAD_SHORTCUTS,
    ENGINE,
    // TV-only sheets (reached only when the host opts in via shareLink / isTvPlayer).
    AUDIO_LANGUAGE,
    SUBTITLE_LANGUAGE,
    SHARE_QR,
}

/**
 * The playback host writes a fresh root through [value] when a shortcut opens a sheet or an
 * action finishes. Only an explicit drill-in retains a parent. Pages hold no offers, tracks,
 * callbacks or labels. Returning redraws the parent against the current playback state.
 */
internal class PlayerSheetState : MutableState<ControlSheet> {
    class Page(
        val sheet: ControlSheet,
        val parent: Page? = null,
        val restore: ControlSheet? = null,
    )

    var page by mutableStateOf(Page(ControlSheet.NONE))
        private set

    override var value: ControlSheet
        get() = page.sheet
        set(sheet) { page = Page(sheet) }

    override fun component1() = value
    override fun component2(): (ControlSheet) -> Unit = { value = it }

    fun openChild(from: Page, child: ControlSheet) {
        if (page !== from || from.sheet == ControlSheet.NONE || child == ControlSheet.NONE || child == from.sheet) return
        page = Page(child, from)
    }

    fun back(from: Page, cancel: (ControlSheet) -> Unit = {}) {
        if (page !== from || from.sheet == ControlSheet.NONE) return
        // Some jobs outlive the sheet composition. Revoke them before publishing the parent.
        cancel(from.sheet)
        if (page !== from) return
        val parent = from.parent
        page = if (parent == null) Page(ControlSheet.NONE) else Page(parent.sheet, parent.parent, from.sheet)
    }
}
