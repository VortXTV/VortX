package com.vortx.android.home

import org.json.JSONObject

internal enum class HomeRank { PROVIDER, LATEST, EARLIEST }

/** A null orientation follows the live profile preset, including later changes to that preset. */
internal data class HomeRowStyle(val rank: HomeRank = HomeRank.PROVIDER, val landscape: Boolean? = null) {
    fun encode() = JSONObject().put("rank", rank.name).apply { landscape?.let { put("landscape", it) } }

    companion object {
        fun decode(value: JSONObject) = HomeRowStyle(
            HomeRank.entries.firstOrNull { it.name == value.opt("rank") } ?: HomeRank.PROVIDER,
            value.opt("landscape") as? Boolean,
        )
    }
}
