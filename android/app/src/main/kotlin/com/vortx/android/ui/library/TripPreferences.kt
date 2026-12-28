package com.vortx.android.ui.library

import android.content.SharedPreferences
import com.vortx.android.downloads.DownloadViewer
import com.vortx.android.downloads.ServerDownloads
import com.vortx.android.profile.ContinueWatchingOwnerGate

/** Local review preferences only. No source, episode, progress, account ID or automatic grant. */
internal data class TripRule(val keep: Int = 0, val quality: Int = 0, val gigabytes: Int = 5) {
    init {
        require(keep in counts && quality in qualities && gigabytes in budgets)
    }

    fun encode() = "v1|$keep|$quality|$gigabytes"

    companion object {
        val counts = listOf(0, 1, 2, 3, 4, 5)
        val qualities = listOf(0, 720, 1080, 2160)
        val budgets = listOf(1, 2, 5, 10, 20, 50)

        fun decode(raw: String?): TripRule {
            val fields = raw?.takeIf { it.length <= 24 }?.split('|') ?: return TripRule()
            if (fields.size != 4 || fields[0] != "v1") return TripRule()
            return runCatching { TripRule(fields[1].toInt(), fields[2].toInt(), fields[3].toInt()) }.getOrNull()
                ?.takeIf { it.encode() == raw } ?: TripRule()
        }
    }
}

internal fun tripRuleKey(viewer: DownloadViewer, series: String?) =
    viewer.preferencePrefix + ServerDownloads.digest(if (series == null) "movies" else "series", series.orEmpty())

// The previous roster may not be in memory after a cold start. Prune only this account and
// require a live generation, adult profile and account binding even for a local deletion grant.
internal fun retainTripRules(file: SharedPreferences, account: String, live: List<DownloadViewer>) {
    if (account.isBlank()) return
    val scope = DownloadViewer.accountPrefix(account)
    val allowed = live.map { it.preferencePrefix }
    val retired = file.all.keys.filter { key -> key.startsWith(scope) && allowed.none { key.startsWith(it) } }
    if (retired.isNotEmpty()) file.edit().also { editor -> retired.forEach(editor::remove) }.apply()
}

internal fun forgetTripRules(file: SharedPreferences, account: String, profile: String) {
    val prefix = DownloadViewer.accountPrefix(account) + ServerDownloads.owner(account, profile) + "."
    val keys = file.all.keys.filter { it.startsWith(prefix) }
    if (keys.isNotEmpty()) file.edit().also { editor -> keys.forEach(editor::remove) }.apply()
}

internal class TripRuleEditor(
    private val current: () -> Boolean, private val read: () -> String?, private val write: (String) -> Unit,
) {
    fun load() = ContinueWatchingOwnerGate.serialized { if (current()) TripRule.decode(read()) else TripRule() }

    fun save(before: TripRule, after: TripRule) = ContinueWatchingOwnerGate.serialized {
        if (!current() || TripRule.decode(read()) != before) return@serialized false
        write(after.encode())
        true
    }
}
