package com.vortx.android.player

import android.graphics.Color
import android.graphics.Typeface
import androidx.media3.common.util.UnstableApi
import androidx.media3.ui.CaptionStyleCompat
import com.vortx.android.model.Playable

/** A saved file is usable only on the load for which the player can still prove admission. */
interface DownloadCaptionRenderer {
    fun downloadLoad(playable: Playable): Any?
    fun retainsDownloadLoad(load: Any): Boolean
    fun selectDownloadCaption(source: PlayerAddonSubtitleSource, request: PlayerSubtitleSelection):
        PlayerExternalSubtitleSelectionResult
    fun setCaptionTransportHeight(height: Int)
}

@androidx.annotation.OptIn(markerClass = [UnstableApi::class])
@OptIn(UnstableApi::class)
internal fun SubtitleStyle.asMedia3Style(): CaptionStyleCompat {
    val edgeType = when (edge) {
        CaptionEdge.OFF -> CaptionStyleCompat.EDGE_TYPE_NONE
        CaptionEdge.STRONG -> CaptionStyleCompat.EDGE_TYPE_OUTLINE
        CaptionEdge.DEFAULT -> if (isModern) CaptionStyleCompat.EDGE_TYPE_DROP_SHADOW else CaptionStyleCompat.EDGE_TYPE_OUTLINE
    }
    return CaptionStyleCompat(foregroundColorArgb, backgroundColorArgb, Color.TRANSPARENT,
        edgeType, Color.BLACK, if (adjustments.bold) Typeface.DEFAULT_BOLD else null)
}
