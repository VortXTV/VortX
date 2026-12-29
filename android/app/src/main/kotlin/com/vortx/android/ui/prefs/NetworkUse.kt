package com.vortx.android.ui.prefs

/** Network reachability is independent of the device-only automatic trailer preference. */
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

    val online: Boolean get() = cost != Cost.UNKNOWN && cost != Cost.OFFLINE
    val allowsAutomaticTrailers: Boolean get() = online && !saving
    val saving: Boolean get() = mode == Mode.ALWAYS || (mode == Mode.METERED && cost != Cost.UNMETERED)
}
