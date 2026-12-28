package com.vortx.android.player

import android.view.View
import android.view.ViewGroup
import android.widget.FrameLayout

/** The player keeps the screen controls, subtitle views and HDR surface on their original paths. */
internal interface PictureRenderer {
    val nativePictureColour: Boolean
    fun setPictureValues(load: Long, first: Int, second: Int, third: Int): Boolean
}

/** One non-interactive tint immediately above the video surface, below native and owned captions. */
internal class PictureShade {
    private var shade: View? = null

    fun clear() {
        shade?.let { (it.parent as? ViewGroup)?.removeView(it) }
        shade = null
    }

    fun show(surface: View?, values: PictureValues): Boolean {
        val color = values.shade()
        if (color == 0) {
            clear()
            return true
        }
        val group = surface?.parent as? FrameLayout ?: return false
        val index = group.indexOfChild(surface)
        if (index < 0) return false
        if (shade?.parent !== group) {
            clear()
            val layer = View(group.context).apply {
                importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
                isFocusable = false
                isClickable = false
            }
            group.addView(layer, index + 1, FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT,
            ))
            shade = layer
        }
        shade?.setBackgroundColor(color)
        return true
    }
}
