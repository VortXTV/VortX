package com.vortx.android.ui.settings

import com.vortx.android.profile.ContinueWatchingOwnerGate

internal enum class ViewerBackground { OFF, DUSK, OCEAN }
internal enum class ViewerTypeface { DEFAULT, SANS, SERIF }
internal enum class ViewerNavigation { AUTO, TOP, BOTTOM }

/** Device-local presentation only. Simple view filters the menu without rewriting any other choices. */
internal data class ViewerLayout(
    val simple: Boolean = false,
    val background: ViewerBackground = ViewerBackground.OFF,
    val typeface: ViewerTypeface = ViewerTypeface.DEFAULT,
    val comfortable: Boolean = false,
    val navigation: ViewerNavigation = ViewerNavigation.AUTO,
    val topOnTv: Boolean = false,
    val extraTvInsets: Boolean = false,
) {
    val textMultiplier get() = if (comfortable) 1.12f else 1f

    fun effectiveBackground(oled: Boolean, opaque: Boolean, customPalette: Boolean = false) =
        if (oled || opaque || customPalette) ViewerBackground.OFF else background

    /** Reserve room for a scrollable tab, profile switcher and party button even in split windows. */
    fun useTopBar(widthDp: Float, fontScale: Float): Boolean {
        if (!widthDp.isFinite() || !fontScale.isFinite()) return false
        val minimum = 260f + 100f * fontScale.coerceAtLeast(1f)
        return when (navigation) {
            ViewerNavigation.AUTO -> widthDp >= maxOf(760f, minimum)
            ViewerNavigation.TOP -> widthDp >= minimum
            ViewerNavigation.BOTTOM -> false
        }
    }

    fun encode(): String = listOf("v1", simple.bit(), background.name, typeface.name, comfortable.bit(),
        navigation.name, topOnTv.bit(), extraTvInsets.bit()).joinToString("|")

    private fun Boolean.bit() = if (this) "1" else "0"

    companion object {
        fun decode(raw: String?): ViewerLayout {
            if (raw == null || raw.length > 96) return ViewerLayout()
            val fields = raw.split('|', limit = 9)
            if (fields.size != 8 || fields[0] != "v1" ||
                listOf(1, 4, 6, 7).any { fields[it] != "0" && fields[it] != "1" }) return ViewerLayout()
            return ViewerLayout(
                simple = fields[1] == "1",
                background = ViewerBackground.entries.firstOrNull { it.name == fields[2] } ?: return ViewerLayout(),
                typeface = ViewerTypeface.entries.firstOrNull { it.name == fields[3] } ?: return ViewerLayout(),
                comfortable = fields[4] == "1",
                navigation = ViewerNavigation.entries.firstOrNull { it.name == fields[5] } ?: return ViewerLayout(),
                topOnTv = fields[6] == "1",
                extraTvInsets = fields[7] == "1",
            )
        }
    }
}

/** A preview belongs to its original visit. Never apply it to a replaced viewer or a newer edit. */
internal class ViewerLayoutSession(
    private val current: () -> Boolean,
    private val load: () -> String?,
    private val write: (String?) -> Unit,
) {
    private var retired = false

    fun read() = ContinueWatchingOwnerGate.serialized {
        if (!retired && current()) ViewerLayout.decode(load()) else null
    }

    fun save(before: ViewerLayout, next: ViewerLayout) = ContinueWatchingOwnerGate.serialized {
        if (retired || !current() || ViewerLayout.decode(load()) != before) return@serialized false
        write(next.takeUnless { it == ViewerLayout() }?.encode())
        true
    }

    fun retire() = ContinueWatchingOwnerGate.serialized { retired = true }
}
