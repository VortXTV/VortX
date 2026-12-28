package com.vortx.android.party

/** In-memory output compensation for one admitted guest player. Never contains a host position. */
internal class WatchPartyLocalTiming private constructor(val id: Any, val offsetMs: Long, val pending: Boolean) {
    constructor() : this(Any(), 0L, false)
    enum class Edit { BEHIND, AHEAD, ROOM }

    fun edit(edit: Edit): WatchPartyLocalTiming {
        val offset = when (edit) {
            Edit.BEHIND -> maxOf(-2_000L, offsetMs - 250L)
            Edit.AHEAD -> minOf(2_000L, offsetMs + 250L)
            Edit.ROOM -> 0L
        }
        return WatchPartyLocalTiming(id, offset, true)
    }

    fun applied() = if (pending) WatchPartyLocalTiming(id, offsetMs, false) else this
}
