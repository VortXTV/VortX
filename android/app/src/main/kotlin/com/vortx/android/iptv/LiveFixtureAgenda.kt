package com.vortx.android.iptv

import com.vortx.android.model.LiveTypes
import java.text.Normalizer
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.util.Locale
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject

// Do not substitute a guessed result or leave an unredacted string in accessibility semantics.
private const val NUMBER = """(?:\p{N}{1,4}|nil|zero|one|two|three|four|five|six|seven|eight|nine|ten)"""
private val score = Regex("""\p{N}[^\p{N}]+\p{N}|\u20e3|\b$NUMBER\s*(?:[-–—:：/]|to)\s*$NUMBER\b""",
    RegexOption.IGNORE_CASE)
private val result = Regex("""(?<![\p{L}\p{N}])(?:scores?|scored|results?|wins?|won|winner|lost|loses?|beats?|beaten|""" +
    """defeats?|defeated|draw|drew|tied|victory|triumphs?|penalties|ft|побед\p{L}*|проигра\p{L}*|""" +
    """выигра\p{L}*|ничья|сч[её]т)(?![\p{L}\p{N}])""", RegexOption.IGNORE_CASE)

private val scoreline = Regex("""(?<![\p{N}\p{L}])$NUMBER\s*(?:[-–—:：/]|to)\s*$NUMBER(?![\p{N}\p{L}])|\u20e3""",
    RegexOption.IGNORE_CASE)

internal fun safeGuideText(raw: String, event: Boolean = true): String? = raw.takeIf {
    !it.contains("://") && if (event) {
        it.length in 1..512 && !it.any(Char::isISOControl) && !score.containsMatchIn(it) && !result.containsMatchIn(it)
    } else !scoreline.containsMatchIn(it)
}

private val spaces = Regex("""[\p{Z}\s]+""")
private fun normal(label: String) = Normalizer.normalize(label, Normalizer.Form.NFC)
    .trim().replace(spaces, " ").lowercase(Locale.ROOT)
private val labelCharacters = Regex("""[\p{L}\p{M}\p{N} .&'’\-]+""")
private val unknown = setOf("null", "tbd", "tbc", "unknown", "n/a", "to be confirmed", "to be decided")
private fun label(value: Any?): String? {
    val raw = (if (value is JSONObject) value.opt("name") else value) as? String ?: return null
    if (raw.length > 80 || safeGuideText(raw) == null) return null
    return raw.trim().replace(spaces, " ").takeIf {
        it.any(Char::isLetter) && normal(it) !in unknown && labelCharacters.matches(it)
    }
}

private fun pair(home: Any?, away: Any?): List<String> {
    val first = label(home) ?: return emptyList()
    val second = label(away) ?: return emptyList()
    return if (normal(first) == normal(second)) emptyList() else listOf(first, second)
}

// Null permits literal title labels. Invalid or contradictory provider fields veto that fallback.
internal fun guideTeamLabels(video: JSONObject): List<String>? {
    val sides = if (video.has("homeTeam") || video.has("awayTeam"))
        pair(video.opt("homeTeam"), video.opt("awayTeam")) else null
    if (!video.has("teams")) return sides
    val teams = video.optJSONArray("teams")
    if (teams?.length() != 2) return emptyList()
    val listed = pair(teams.opt(0), teams.opt(1))
    return if (sides != null && sides.map(::normal) != listed.map(::normal)) emptyList() else listed
}

internal fun guideLeagueLabel(video: JSONObject) = label(video.opt("league")) ?: label(video.opt("competition"))

internal data class FixtureTopic(val name: String, val league: Boolean) {
    val key = guideDigest("topic:$league:" + normal(name))
    override fun toString() = "FixtureTopic"
}

private val versus = Regex("""\s+(?:vs?\.?|versus)\s+""", RegexOption.IGNORE_CASE)
private val competition = Regex("""\b(?:league|cup|championship|liga|лига|кубок|nba|nfl|nhl|mlb|uefa|fifa)\b""",
    RegexOption.IGNORE_CASE)

internal class FixtureBroadcast(val channel: LiveGuideChannel, val programme: LiveGuideProgramme) {
    val topics: List<FixtureTopic>
    val identity: String

    init {
        // Only literal pairs and competition prefixes. No guesses from summaries, channel names or scores.
        val title = safeGuideText(programme.title)?.trim().orEmpty()
        val prefix = label(title.substringBefore(':', ""))?.takeIf { competition.containsMatchIn(it) }
        val parts = versus.split(if (prefix == null) title else title.substringAfter(':'), limit = 3)
        val named = if (parts.size == 2) pair(parts[0], parts[1]) else emptyList()
        val teams = when {
            programme.guideTeams == null -> named
            named.isNotEmpty() && programme.guideTeams.map(::normal) != named.map(::normal) -> emptyList()
            else -> programme.guideTeams
        }
        val league = programme.guideLeague ?: prefix
        topics = buildList {
            teams.forEach { add(FixtureTopic(it, false)) }
            league?.let { add(FixtureTopic(it, true)) }
        }
        // Bare sport names or "Final" cannot join unrelated broadcasts. Keep order and competition.
        val context = when {
            teams.size != 2 -> channel.stationKey + ":" + guideDigest(programme.title) + ":" +
                (programme.occurrence?.event ?: guideDigest(programme.id))
            named.size == 2 && named.map(::normal) == teams.map(::normal) -> ""
            else -> normal(programme.title)
        }
        identity = guideDigest(topics.joinToString(".") { it.key } + "|" + context)
    }
}

internal class FixtureEvent(first: FixtureBroadcast) {
    private val stations = linkedMapOf(first.channel.stationKey to first)
    val broadcasts get() = stations.values
    val topics = first.topics
    private val anchor = first.programme
    val key = guideDigest("${first.identity}|${anchor.startMs}")

    fun add(other: FixtureBroadcast): Boolean {
        val at = other.programme.startMs
        if (other.channel.stationKey in stations || at - anchor.startMs !in 0L..300_000L ||
            at != anchor.startMs && (!anchor.knownEnd || at >= anchor.endMs)) return false
        stations[other.channel.stationKey] = other
        return true
    }

    fun representative(now: Long) = broadcasts.firstOrNull { it.programme.slot(now) == GuideSlot.NOW }
        ?: broadcasts.firstOrNull { it.programme.startMs > now } ?: broadcasts.first()

    fun canCorrect(loader: LiveGuideLoader) = broadcasts.any { loader.admitsCorrection(it.channel, it.programme) }

    fun pinned(settings: FixtureSettings) = topics.any { it.key in settings.following }

    fun choices(channels: Map<String, LiveGuideChannel>, settings: FixtureSettings): List<LiveGuideChannel> =
        (listOfNotNull(settings.corrections[key]) + stations.keys).distinct().mapNotNull(channels::get)

    /** One explicit tap. An override is a manual channel jump, never a claim about its programme. */
    fun watch(
        channel: LiveGuideChannel, channels: Map<String, LiveGuideChannel>, settings: FixtureSettings,
        admitted: (LiveGuideChannel, LiveGuideProgramme) -> Boolean,
    ): LiveGuideChannel? {
        if (channels[channel.stationKey] != channel) return null
        val source = stations[channel.stationKey]
        if (source != null) return channel.takeIf { admitted(source.channel, source.programme) }
        return channel.takeIf {
            settings.corrections[key] == channel.stationKey && broadcasts.any {
                channels[it.channel.stationKey] == it.channel && admitted(it.channel, it.programme)
            }
        }
    }
}

/** A bounded projection of the current visible guide. No loader, network or playback side effects. */
internal class FixtureAgenda private constructor(
    val channels: Map<String, LiveGuideChannel>, val events: List<FixtureEvent>, val limited: Boolean,
) {
    private val labels = events.flatMap { it.topics }.distinctBy { it.key }.sortedBy { normal(it.name) }
    val teams = labels.filterNot { it.league }
    val leagues = labels.filter { it.league }

    fun number(channel: LiveGuideChannel, byKey: Map<String, Int>): Int? =
        channels[channel.stationKey]?.let { byKey[it.key] }

    fun filtered(
        settings: FixtureSettings, team: String? = null, league: String? = null, followedOnly: Boolean = false,
    ): List<FixtureEvent> {
        val (pinned, rest) = events.filter { event ->
            (team == null || event.topics.any { it.key == team }) &&
                (league == null || event.topics.any { it.key == league })
        }.partition { it.pinned(settings) }
        return if (followedOnly) pinned else pinned + rest
    }

    companion object {
        private const val MAX_STATIONS = 20_000
        private const val MAX_ROWS = 8192
        private const val MAX_BROADCASTS = 4096

        fun day(now: Long, zone: ZoneId, selected: LocalDate?): LocalDate =
            selected ?: Instant.ofEpochMilli(now).atZone(zone).toLocalDate()

        fun build(
            shown: List<LiveGuideChannel>, schedules: Map<String, LiveGuideLoader.Schedule>, day: LocalDate,
            zone: ZoneId, excluded: Set<String> = emptySet(), checkActive: () -> Unit = {},
        ): FixtureAgenda {
            val start = day.atStartOfDay(zone).toInstant().toEpochMilli()
            val end = day.plusDays(1).atStartOfDay(zone).toInstant().toEpochMilli()
            val channels = linkedMapOf<String, LiveGuideChannel>()
            val broadcasts = mutableListOf<FixtureBroadcast>()
            var inspected = 0
            var limited = shown.size > MAX_STATIONS
            for (index in 0 until minOf(MAX_STATIONS, shown.size)) {
                if (index % 64 == 0) checkActive()
                val channel = shown[index]
                if (channel.scheduleDisabled || channel.stationKey in excluded ||
                    channel.addonBase.isBlank() || channel.id.isBlank() || channel.id != channel.id.trim() ||
                    channel.id.equals("null", true) || channel.id.any(Char::isISOControl) ||
                    !LiveTypes.contains(channel.type) || channels.putIfAbsent(channel.stationKey, channel) != null) continue
                // A visible channel without a loaded listing can still be chosen manually.
                val rows = (schedules[channel.stationKey] as? LiveGuideLoader.Schedule.Loaded)?.programmes ?: continue
                if (inspected >= MAX_ROWS || broadcasts.size >= MAX_BROADCASTS) {
                    limited = true
                    continue
                }
                val station = GuideBrowse.eventStation(channel)
                // Guide programmes are ordered, ending at the next slot. Check the preceding slot for midnight.
                val boundary = rows.binarySearchBy(start) { it.startMs }
                var i = if (boundary >= 0) boundary else (-boundary - 2).coerceAtLeast(0)
                while (i < rows.size) {
                    if (inspected >= MAX_ROWS || broadcasts.size >= MAX_BROADCASTS) {
                        limited = true
                        break
                    }
                    if (inspected++ % 64 == 0) checkActive()
                    val show = rows[i++]
                    if (show.startMs >= end) break
                    if (show.stationKey != channel.stationKey || show.displayOnly || show.ambiguousSlot ||
                        show.endMs <= show.startMs || show.endMs <= start || show.startMs < start && !show.knownEnd ||
                        show.title.length !in 1..512 || !GuideBrowse.eventProgramme(station, show)) continue
                    broadcasts += FixtureBroadcast(channel, show)
                }
            }
            checkActive()
            val events = mutableListOf<FixtureEvent>()
            val latest = mutableMapOf<String, FixtureEvent>()
            broadcasts.sortBy { it.programme.startMs }
            for ((i, broadcast) in broadcasts.withIndex()) {
                if (i % 64 == 0) checkActive()
                if (latest[broadcast.identity]?.add(broadcast) == true) continue
                val event = FixtureEvent(broadcast)
                latest[broadcast.identity] = event
                events.add(event)
            }
            return FixtureAgenda(channels, events, limited)
        }
    }
}

/** Only one-way topic, occurrence and station identifiers leave the current guide. */
internal data class FixtureSettings(
    val following: Set<String> = emptySet(), val corrections: Map<String, String> = emptyMap(),
) {
    fun toggle(topic: FixtureTopic) =
        copy(following = if (topic.key in following) following - topic.key else following + topic.key)

    fun choose(event: FixtureEvent, channel: LiveGuideChannel?) = copy(corrections =
        if (channel == null) corrections - event.key else corrections + (event.key to channel.stationKey))

    private fun valid() = following.size <= 256 && corrections.size <= 512 &&
        following.all(digest::matches) && corrections.all { digest.matches(it.key) && digest.matches(it.value) }

    fun encode(): String? {
        require(valid())
        if (following.isEmpty() && corrections.isEmpty()) return null
        return JSONObject().put("version", 1).put("pins", JSONArray(following))
            .put("channels", JSONObject(corrections)).toString()
    }

    companion object {
        private val digest = Regex("[a-f0-9]{64}")

        fun decode(raw: String?): FixtureSettings? {
            if (raw == null) return FixtureSettings()
            if (raw.length > 100_000) return null
            return try {
                val data = JSONObject(raw)
                if (data.opt("version") != 1) return null
                val pins = data.getJSONArray("pins")
                val links = data.getJSONObject("channels")
                if (pins.length() > 256 || links.length() > 512) return null
                FixtureSettings(List(pins.length()) { pins.getString(it) }.toSet(),
                    links.keys().asSequence().associateWith { links.getString(it) }).takeIf { it.valid() }
            } catch (_: JSONException) {
                null
            }
        }
    }
}
