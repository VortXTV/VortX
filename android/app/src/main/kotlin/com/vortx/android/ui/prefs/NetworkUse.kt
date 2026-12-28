package com.vortx.android.ui.prefs

/** Device-only preview and prefetch policy. Never part of a source or playback decision. */
internal data class NetworkUse(val mode: Mode, val cost: Cost) {
    enum class Mode {
        USUAL, METERED, ALWAYS;

        companion object {
            fun from(stored: String?): Mode = entries.firstOrNull { it.name == stored } ?: USUAL
        }
    }

    enum class Cost {
        UNKNOWN, OFFLINE, LIMITED, METERED, UNMETERED;

        companion object {
            fun from(validated: Boolean, metered: Boolean, cellular: Boolean, limited: Boolean) = when {
                !validated -> OFFLINE
                limited -> LIMITED
                cellular || metered -> METERED
                else -> UNMETERED
            }
        }
    }

    val saving: Boolean get() = mode == Mode.ALWAYS || (mode == Mode.METERED && cost != Cost.UNMETERED)
}
