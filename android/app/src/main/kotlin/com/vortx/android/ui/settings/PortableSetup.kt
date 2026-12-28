package com.vortx.android.ui.settings

internal enum class SetupGroup(val tag: Char, val maximum: Int) {
    GRADIENT('G', 2), FONT('F', 3), SIZING('C', 1), SIMPLE('S', 1), NAVIGATION('N', 3), MARGIN('M', 1);

    fun supports(value: Int, tv: Boolean): Boolean = when (this) {
        FONT -> value != 2 // Rounded has no equivalent in this layout.
        NAVIGATION -> if (tv) value == 1 || value == 3 else value != 3
        MARGIN -> tv
        else -> true
    }
}

/** VX1 is a short plain text file that can also be entered by remote. Only fixed choices travel. */
internal class PortableSetup private constructor(val choices: Map<SetupGroup, Int>) {
    fun code(selected: Set<SetupGroup>): String? {
        val parts = SetupGroup.entries.filter { it in selected && it in choices }
        return if (parts.isEmpty()) null else parts.joinToString("-", "VX1-") { it.tag.toString() + choices.getValue(it) }
    }

    fun skipped(tv: Boolean) = choices.filterNot { (group, value) -> group.supports(value, tv) }.keys

    fun applying(selected: Set<SetupGroup>, original: ViewerLayout, tv: Boolean): ViewerLayout {
        var next = original
        for ((group, value) in choices) {
            if (group !in selected || !group.supports(value, tv)) continue
            next = when (group) {
                SetupGroup.GRADIENT -> next.copy(background = when (value) {
                    1 -> ViewerBackground.DUSK
                    2 -> ViewerBackground.OCEAN
                    else -> ViewerBackground.OFF
                })
                SetupGroup.FONT -> next.copy(typeface = when (value) {
                    1 -> ViewerTypeface.SERIF
                    3 -> ViewerTypeface.SANS
                    else -> ViewerTypeface.DEFAULT
                })
                SetupGroup.SIZING -> next.copy(comfortable = value == 1)
                SetupGroup.SIMPLE -> next.copy(simple = value == 1)
                SetupGroup.NAVIGATION -> if (tv) next.copy(topOnTv = value == 1) else next.copy(navigation = when (value) {
                    0 -> ViewerNavigation.BOTTOM
                    1 -> ViewerNavigation.TOP
                    else -> ViewerNavigation.AUTO
                })
                SetupGroup.MARGIN -> next.copy(extraTvInsets = value == 1)
            }
        }
        return next
    }

    companion object {
        const val LIMIT = 32

        fun parse(raw: String): PortableSetup? {
            if (raw.length > LIMIT || raw.any { it.code > 127 }) return null
            val code = raw.trim(' ', '\t', '\r', '\n').uppercase()
            val parts = code.split('-')
            if (parts.first() != "VX1" || parts.size == 1) return null
            val choices = mutableMapOf<SetupGroup, Int>()
            for (token in parts.drop(1)) {
                if (token.length != 2) return null
                val group = SetupGroup.entries.firstOrNull { it.tag == token[0] } ?: return null
                val value = token[1].digitToIntOrNull() ?: return null
                if (value > group.maximum) return null
                choices[group] = value
            }
            // One canonical spelling also rejects repeated or reordered fields.
            return PortableSetup(choices).takeIf { it.code(choices.keys) == code }
        }

        fun from(layout: ViewerLayout, tv: Boolean) = PortableSetup(buildMap {
            put(SetupGroup.GRADIENT, when (layout.background) {
                ViewerBackground.OFF -> 0
                ViewerBackground.DUSK -> 1
                ViewerBackground.OCEAN -> 2
            })
            put(SetupGroup.FONT, when (layout.typeface) {
                ViewerTypeface.DEFAULT -> 0
                ViewerTypeface.SERIF -> 1
                ViewerTypeface.SANS -> 3
            })
            put(SetupGroup.SIZING, if (layout.comfortable) 1 else 0)
            put(SetupGroup.SIMPLE, if (layout.simple) 1 else 0)
            if (tv) {
                put(SetupGroup.NAVIGATION, if (layout.topOnTv) 1 else 3)
                put(SetupGroup.MARGIN, if (layout.extraTvInsets) 1 else 0)
            } else put(SetupGroup.NAVIGATION, when (layout.navigation) {
                ViewerNavigation.BOTTOM -> 0
                ViewerNavigation.TOP -> 1
                ViewerNavigation.AUTO -> 2
            })
        })
    }
}
