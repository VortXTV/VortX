package com.vortx.android.integrations

/** A check-in belongs to an explicit detail action. Playback must never create, replace or
 * delete one. A lost reply could hide a successful change, so only the user can retry. */
internal object TraktCheckIn {
    suspend fun submit(route: TrackerRoute, body: String, replaceActive: Boolean): Int? {
        if (replaceActive) {
            // DELETE is account-wide. Never repeat it or post through a new credential.
            val cleared = route.send(TrackerCall.DELETE, "") ?: return null
            if (cleared !in 200..299 && cleared != 404) return null
        }
        return route.send(TrackerCall.CHECK_IN, body)
    }
}
