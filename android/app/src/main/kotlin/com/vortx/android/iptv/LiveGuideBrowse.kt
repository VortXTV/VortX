package com.vortx.android.iptv

import org.json.JSONArray
import org.json.JSONObject

/** Follow the clock until the viewer pages away. Changing row size never moves the time axis. */
internal data class GuideTimeline(private val hours: Int, private val pinned: LiveGuideWindow? = null) {
    fun window(now: Long) = pinned ?: LiveGuidePolicy.window(now, hours)
    fun shift(now: Long, halfHours: Int) = copy(pinned = LiveGuidePolicy.shifted(window(now), halfHours))
    fun reset() = copy(pinned = null)
}

internal enum class GuideSize(private val touchHeight: Int, private val tvHeight: Int) {
    COMPACT(52, 68), STANDARD(64, 96), LARGE(88, 120);

    fun rowHeight(tv: Boolean) = if (tv) tvHeight else touchHeight

    companion object {
        const val KEY = "vortx.live.guideSize"
        fun stored(raw: String?) = entries.firstOrNull { it.name == raw } ?: STANDARD
    }
}

internal enum class GuideSlot { NOW, UPCOMING, STARTED, ENDED }

internal fun LiveGuideProgramme.slot(now: Long) = when {
    startMs > now -> GuideSlot.UPCOMING
    !knownEnd -> GuideSlot.STARTED
    endMs <= now -> GuideSlot.ENDED
    else -> GuideSlot.NOW
}

internal enum class GuideFilter { ALL, NOW, UPCOMING, STATIONS, PAST }

internal class GuideMatch(val channel: LiveGuideChannel, val programme: LiveGuideProgramme?, private val ordinal: Int = 0) {
    // Reordering another station must not move remote focus. Neither provider IDs nor URLs are saved as keys.
    val key get() = channel.stationKey + "." + (programme?.occurrence?.event ?: "${programme?.startMs}.$ordinal")
}

/** A local projection only. Programme matches come from schedules already loaded for this line-up. */
internal object GuideBrowse {
    fun stationWidth(width: Float, preferred: Float) = minOf(width * 0.4f, preferred)

    fun rulerStride(track: Float, marks: Int, labelWidth: Float): Int =
        (1..marks).firstOrNull { marks % it == 0 && track * it / marks >= labelWidth } ?: marks

    private fun terms(words: String) = Regex("""(?<![\p{L}\p{N}])(?:$words)(?![\p{L}\p{N}])""", RegexOption.IGNORE_CASE)

    private val sports = terms("sports?|deportes?|esportes?|sportifs?|sportarten|спорт|спортивный|football|f[uú]tbol|" +
        "futebol|fu(?:ß|ss)ball|футбол|cricket|rugby|tennis|теннис|basketball|баскетбол|hockey|хоккей|golf|boxing|бокс|" +
        "motorsport|formula 1|f1|premier league|champions league|nba|nfl|olympics|live (?:events?|concerts?)")
    val bulletin = terms("news|bulletin|headlines|weather|noticias|nouvelles|actualit[eé]s|nachrichten|новости|погода")
    private val fixture = Regex("""\S\s+(?:v|vs|versus)\.?\s+\S""", RegexOption.IGNORE_CASE)
    private val event = terms("events?|eventos?|[eé]v[eé]nements?|события")

    fun category(label: String) = sports.containsMatchIn(label) || event.containsMatchIn(label)

    private val fields = listOf("genre", "genres", "category", "categories", "type")

    fun programmeCategory(video: JSONObject): Boolean? {
        var signal: Boolean? = null
        for (field in fields) {
            when (val value = video.opt(field)) {
                is String -> {
                    if (bulletin.containsMatchIn(value)) return false
                    if (category(value)) signal = true
                }
                is JSONArray -> for (i in 0 until value.length()) {
                    val label = value.opt(i) as? String ?: continue
                    if (bulletin.containsMatchIn(label)) return false
                    if (category(label)) signal = true
                }
            }
        }
        return signal
    }

    fun eventTitle(title: String) = sports.containsMatchIn(title) || fixture.containsMatchIn(title)

    fun eventStation(channel: LiveGuideChannel): Boolean {
        val name = channel.providerName ?: channel.name
        return !bulletin.containsMatchIn(name) && (channel.eventChannel ?: sports.containsMatchIn(name))
    }

    fun eventProgramme(station: Boolean, programme: LiveGuideProgramme) =
        !bulletin.containsMatchIn(programme.title) && (programme.eventCategory ?: (station ||
            !programme.guideTeams.isNullOrEmpty() || programme.guideLeague != null ||
            eventTitle(programme.title)))

    fun search(
        visible: List<LiveGuideChannel>, schedules: Map<String, LiveGuideLoader.Schedule>, now: Long,
        query: String, eventsOnly: Boolean, filter: GuideFilter = GuideFilter.ALL,
        numbers: Map<String, Int> = emptyMap(), checkActive: () -> Unit = {},
    ): List<GuideMatch> {
        val text = query.trim()
        val number = text.toIntOrNull()?.takeIf { it in 1..9999 && text == it.toString() }
        val current = mutableListOf<GuideMatch>()
        val upcoming = mutableListOf<GuideMatch>()
        val stations = mutableListOf<GuideMatch>()
        for (channel in visible) {
            checkActive()
            val stationMatch = number != null && numbers[channel.key] == number ||
                channel.name.contains(text, ignoreCase = true) ||
                channel.providerName?.contains(text, ignoreCase = true) == true
            val eventStation = eventsOnly && eventStation(channel)
            if ((filter == GuideFilter.ALL || filter == GuideFilter.STATIONS) && stationMatch && (!eventsOnly || eventStation)) {
                stations += GuideMatch(channel, null)
            }
            if (filter == GuideFilter.STATIONS || channel.scheduleDisabled) continue
            val loaded = schedules[channel.stationKey] as? LiveGuideLoader.Schedule.Loaded ?: continue
            for ((index, programme) in LiveGuidePolicy.displayListings(loaded.programmes).withIndex()) {
                if (index % 128 == 0) checkActive()
                if (programme.stationKey != channel.stationKey || programme.startMs >= programme.endMs ||
                    (filter == GuideFilter.PAST && (!programme.knownEnd || programme.endMs > now)) ||
                    (filter != GuideFilter.PAST && programme.endMs <= now) ||
                    !stationMatch && !programme.title.contains(text, ignoreCase = true)) continue
                if (filter == GuideFilter.NOW && programme.slot(now) != GuideSlot.NOW ||
                    filter == GuideFilter.UPCOMING && programme.startMs <= now) continue
                if (eventsOnly && !eventProgramme(eventStation, programme)) continue
                val target = if (programme.startMs > now) upcoming else current
                target += GuideMatch(channel, programme, index)
            }
        }
        // Stable sort keeps the provider's station order when two fixtures start together.
        checkActive()
        if (filter == GuideFilter.PAST) current.sortByDescending { it.programme?.startMs }
        upcoming.sortBy { it.programme?.startMs }
        current.addAll(upcoming)
        current.addAll(stations)
        return current
    }
}
