package com.vortx.android.home

import com.vortx.android.model.MetaItem
import com.vortx.android.ui.library.FinishWithin
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONObject

internal enum class ContinueArt { WIDE, POSTER, TITLE }
internal enum class ContinueAction { PLAY, DETAILS, SOURCES }

internal data class ContinuePlan(val items: List<MetaItem>, val unknown: List<MetaItem>)

internal data class ContinueShelfOptions(
    val finish: FinishWithin = FinishWithin.OFF,
    val idle: Boolean = false,
    val lastAir: Boolean = false,
    val art: ContinueArt = ContinueArt.WIDE,
    val badge: Boolean = true,
    val labels: Boolean = true,
    val touch: ContinueAction = ContinueAction.PLAY,
    val tv: ContinueAction = ContinueAction.PLAY,
) {
    val filtering get() = idle || finish != FinishWithin.OFF

    /** Work only on the already admitted slice. Missing evidence cannot pass a filter. */
    fun plan(rows: List<MetaItem>, now: Long, readOnly: Boolean = false): ContinuePlan {
        if (readOnly || !filtering && !lastAir) return ContinuePlan(rows, emptyList())
        val matches = mutableListOf<MetaItem>()
        val unknown = mutableListOf<MetaItem>()
        val dates = if (lastAir) java.util.IdentityHashMap<MetaItem, Long?>() else null
        for (item in rows) {
            val timing = item.continueTiming
            val remaining = if (finish == FinishWithin.OFF) null else timing?.remaining(item, now)
            val activity = item.continueWatchingActivityAtMillis?.takeIf { it in 1..now }
            if (remaining != null && remaining > finish.minutes * 60_000L ||
                idle && activity != null && now - activity < IDLE_MS) continue
            if (finish != FinishWithin.OFF && remaining == null || idle && activity == null) unknown.add(item)
            else matches.add(item)
            if (dates != null) dates[item] = timing?.air(item, now)?.lastAt
        }
        if (dates != null) {
            // Stable sort. Neither a missing date nor equal dates justify a title/episode tie breaker.
            matches.sortByDescending { dates[it] }
            unknown.sortByDescending { dates[it] }
        }
        return ContinuePlan(matches, unknown)
    }

    fun action(remote: Boolean) = if (remote) tv else touch

    /** The host has already re-admitted the exact local card. A source choice has no direct-start ticket. */
    fun activate(item: MetaItem, remote: Boolean, play: (MetaItem) -> Unit, details: (MetaItem) -> Unit) {
        val grant = item.continueWatchingAdmission?.takeIf { it.canStart() } ?: return
        if (item.continueWatchingUnavailableMessage != null) return details(item)
        when (action(remote)) {
            ContinueAction.PLAY -> play(item)
            ContinueAction.DETAILS -> details(item)
            ContinueAction.SOURCES -> details(item.copy(continueWatchingAdmission =
                ContinueWatchingAdmission(sourceChoice = item, acceptsPosition = grant::canStart, acceptsCapture = grant::isCurrent)))
        }
    }

    fun encode(): String = JSONObject().put("version", 1).put("finish", finish.minutes).put("idle", idle)
        .put("lastAir", lastAir).put("art", art.name).put("badge", badge).put("labels", labels)
        .put("touch", touch.name).put("tv", tv.name).toString()

    companion object {
        const val IDLE_MS = 30L * 86_400_000L
        fun decode(raw: String?): ContinueShelfOptions {
            if (raw == null || raw.length > 512) return ContinueShelfOptions()
            return try {
                val data = JSONObject(raw)
                require(data.opt("version") == 1)
                ContinueShelfOptions(FinishWithin.entries.single { it.minutes == data.opt("finish") },
                    data.get("idle") as Boolean, data.get("lastAir") as Boolean, ContinueArt.valueOf(data.getString("art")),
                    data.get("badge") as Boolean, data.get("labels") as Boolean,
                    ContinueAction.valueOf(data.getString("touch")), ContinueAction.valueOf(data.getString("tv")))
            } catch (_: Exception) { ContinueShelfOptions() }
        }
    }
}

/** Persist selections only, separate from the portable Home layout and its catalogue reload revision. */
internal class ContinueShelfStore(
    private val current: () -> HomeLayoutStore.Owner?,
    private val readText: (String) -> String?,
    private val write: (String, String?) -> Unit,
) {
    private val changes = MutableStateFlow(0L)
    val revision = changes.asStateFlow()

    @Synchronized fun read(owner: HomeLayoutStore.Owner): ContinueShelfOptions {
        if (owner != current()) return ContinueShelfOptions()
        return ContinueShelfOptions.decode(readText("continue.${owner.key}"))
    }

    @Synchronized fun save(owner: HomeLayoutStore.Owner, expected: ContinueShelfOptions, next: ContinueShelfOptions): Boolean {
        if (read(owner) != expected || current() != owner) return false
        if (next != expected) {
            write("continue.${owner.key}", next.encode())
            changes.value++
        }
        return true
    }

    @Synchronized fun forget(account: String, profile: String) {
        write("continue.${HomeLayout.ownerKey(account, profile)}", null)
        changes.value++
    }
}


/** Focus belongs to the exact admitted card. A filter change or a late blur cannot grant focus. */
internal class ContinueShelfFocus {
    private val card = MutableStateFlow<MetaItem?>(null)
    val focused = card.asStateFlow()
    fun focus(item: MetaItem) { card.value = item }
    fun blur(item: MetaItem) { if (card.value === item) card.value = null }
    fun retained(item: MetaItem, visible: List<MetaItem>) = card.value === item && visible.any { it === item }
}
