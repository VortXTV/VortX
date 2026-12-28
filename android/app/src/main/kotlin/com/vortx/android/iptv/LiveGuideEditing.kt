package com.vortx.android.iptv

import com.vortx.android.model.LiveTypes
import java.text.DateFormat
import java.time.Instant
import java.util.Date
import org.json.JSONObject

/** Include the UTC offset when a wall clock occurs twice in the local time zone. */
internal fun LiveGuideProgramme.guideTime(format: DateFormat): String {
    fun stamp(ms: Long): String {
        val time = Instant.ofEpochMilli(ms).atZone(format.timeZone.toZoneId())
        val folded = time.zone.rules.getValidOffsets(time.toLocalDateTime()).size > 1
        return format.format(Date(ms)) + if (folded) " ${time.offset}" else ""
    }
    return if (knownEnd) "${stamp(startMs)} – ${stamp(endMs)}" else stamp(startMs)
}

internal val LiveGuideChannel.guideSource get() = guideDigest(addonBase)

internal data class GuideAdjustment(val listing: String? = null, val artwork: String? = null, val minutes: Int = 0)

/** Mappings are one hop between exact stations. Never store a manifest, provider ID or image URL. */
internal data class GuideEdits(
    val language: String = "",
    val populated: Boolean = false,
    val openingGroup: String? = null,
    val sources: Map<String, Int> = emptyMap(),
    val stations: Map<String, GuideAdjustment> = emptyMap(),
    val local: LocalXmlGuide? = null,
) {
    fun sourceShift(key: String, minutes: Int) = copy(
        sources = if (minutes == 0) sources - key else sources + (key to minutes),
    )

    fun adjust(station: LiveGuideChannel, edit: GuideAdjustment) = copy(
        stations = if (edit == GuideAdjustment()) stations - station.stationKey else stations + (station.stationKey to edit),
    )

    /** An ID in a replacement file is not proof that this is the same listing. */
    fun replaceLocal(value: LocalXmlGuide?): GuideEdits {
        val old = local?.channels?.mapTo(hashSetOf()) { it.key }.orEmpty()
        return copy(local = value, sources = sources - LocalXmlGuide.SOURCE, stations = stations.mapValues { (_, edit) ->
            if (edit.listing in old) edit.copy(listing = null) else edit
        }.filterValues { it != GuideAdjustment() })
    }

    fun shown(
        candidates: List<LiveGuideChannel>, groups: List<LiveStationBoard.Rail>, schedules: Map<String, LiveGuideLoader.Schedule>,
    ): List<LiveGuideChannel> {
        val group = openingGroup?.let { id -> groups.singleOrNull { guideDigest(it.id) == id } }
        val members = group?.items?.mapTo(hashSetOf()) { it.channel.stationKey }
        if (members == null && !populated) return candidates
        return candidates.filter { channel ->
            (members == null || channel.stationKey in members) && (!populated ||
                (schedules[channel.stationKey] as? LiveGuideLoader.Schedule.Loaded)?.programmes?.any {
                    it.stationKey == channel.stationKey && it.endMs > it.startMs
                } == true)
        }
    }

    private fun validate() {
        require(LocalXmlGuide.validLanguage(language) && (openingGroup == null || digest.matches(openingGroup)))
        require(stations.size <= 500 && sources.size <= 256)
        for ((source, minutes) in sources) require(digest.matches(source) && minutes in -720..720 && minutes != 0)
        for ((station, edit) in stations) {
            require(digest.matches(station) && edit.minutes in -720..720 && edit != GuideAdjustment())
            for (other in listOfNotNull(edit.listing, edit.artwork)) require(digest.matches(other) && other != station)
        }
    }

    fun encode(): String? {
        if (this == GuideEdits()) return null
        validate()
        val values = JSONObject()
        for ((id, change) in stations) {
            values.put(id, JSONObject().put("minutes", change.minutes).put("listing", change.listing).put("art", change.artwork))
        }
        return JSONObject().put("version", 1).put("language", language).put("populated", populated)
            .put("group", openingGroup).put("sources", JSONObject(sources)).put("stations", values)
            .put("local", local?.encode()).toString().also { require(it.length <= MAX_LENGTH) }
    }

    companion object {
        private const val MAX_LENGTH = 1_200_000
        private val digest = Regex("[a-f0-9]{64}")

        fun decode(raw: String?): GuideEdits? {
            if (raw == null) return GuideEdits()
            if (raw.length > MAX_LENGTH) return null
            return try {
                val json = JSONObject(raw)
                require(json.get("version") == 1)
                val sources = json.getJSONObject("sources")
                val stations = json.getJSONObject("stations")
                require(stations.length() <= 500 && sources.length() <= 256)
                GuideEdits(json.get("language") as String, json.get("populated") as Boolean, json.opt("group") as String?,
                    sources.keys().asSequence().associateWith { sources.get(it) as Int },
                    stations.keys().asSequence().associateWith { id ->
                        val change = stations.getJSONObject(id)
                        GuideAdjustment(change.opt("listing") as String?, change.opt("art") as String?, change.get("minutes") as Int)
                    },
                    if (json.has("local")) LocalXmlGuide.decode(json.getJSONArray("local")) else null,
                ).also { it.validate() }
            } catch (_: Exception) { null }
        }
    }
}

/** Raw loader schedules remain authoritative for replay, reminders and agenda corrections.
 * Adjusted times and borrowed listings are display-only, including when they happen to be on now. */
internal class GuideProjection private constructor(
    val stations: Map<String, LiveGuideChannel>, private val edits: GuideEdits, private val withdrawn: Set<String>,
) {
    constructor(visible: List<LiveGuideChannel>, edits: GuideEdits, withdrawn: Set<String>) : this(visible.filter { channel ->
        !channel.guideIdentityDisputed && channel.addonBase.isNotBlank() && channel.id.isNotBlank() && channel.id == channel.id.trim() &&
            !channel.id.equals("null", true) && !channel.id.any(Char::isISOControl) && LiveTypes.contains(channel.type)
    }.associateBy { it.stationKey }, edits, withdrawn)

    fun withEdits(updated: GuideEdits) = GuideProjection(stations, updated, withdrawn)

    private val local = edits.local?.channels?.associateBy { it.key }.orEmpty()

    fun allowed(channel: LiveGuideChannel) = stations[channel.stationKey] == channel && !channel.scheduleDisabled &&
        channel.stationKey !in withdrawn

    fun source(channel: LiveGuideChannel): LiveGuideChannel? {
        if (!allowed(channel)) return null
        val key = edits.stations[channel.stationKey]?.listing ?: channel.stationKey
        return stations[key]?.takeIf(::allowed)
    }

    fun imported(channel: LiveGuideChannel) =
        if (allowed(channel)) local[edits.stations[channel.stationKey]?.listing] else null

    fun sourceKey(channel: LiveGuideChannel) =
        if (imported(channel) != null) LocalXmlGuide.SOURCE else source(channel)?.guideSource

    fun offersLogo(channel: LiveGuideChannel) = stations[channel.stationKey] == channel && !channel.logo.isNullOrBlank() &&
        safeGuideText(channel.name, GuideBrowse.eventStation(channel) || GuideBrowse.eventTitle(channel.name)) != null

    fun logo(channel: LiveGuideChannel): String? {
        val donor = edits.stations[channel.stationKey]?.artwork
        if (stations[channel.stationKey] != channel || donor == null ||
            safeGuideText(channel.name, GuideBrowse.eventStation(channel) || GuideBrowse.eventTitle(channel.name)) == null) return channel.logo
        return stations[donor]?.takeIf(::offersLogo)?.logo ?: channel.logo
    }

    // While a guide is open, loading a neighbouring station must not recopy thousands of unchanged
    // programme objects. This cache belongs to one immutable mapping and one visible board.
    private class Projection(val input: LiveGuideLoader.Schedule?, val result: LiveGuideLoader.Schedule.Loaded)
    private var prior = emptyMap<String, Projection>()

    fun schedules(
        raw: Map<String, LiveGuideLoader.Schedule>, limitReached: () -> Unit = {},
    ): Map<String, LiveGuideLoader.Schedule> {
        if (edits.stations.isEmpty() && edits.sources.isEmpty()) return raw
        val result = raw.toMutableMap()
        val next = mutableMapOf<String, Projection>()
        var available = 32_768
        val keys = if (edits.sources.isEmpty()) edits.stations.keys else raw.keys + edits.stations.keys
        val offsets = mutableMapOf<String, Int>()
        for (key in keys) {
            val target = stations[key] ?: continue
            val edit = edits.stations[key]
            val sourceMinutes = when {
                edits.sources.isEmpty() -> 0
                edit?.listing != null -> edits.sources[sourceKey(target)] ?: 0
                else -> offsets.getOrPut(target.addonBase) { edits.sources[target.guideSource] ?: 0 }
            }
            val offset = (edit?.minutes ?: 0) + sourceMinutes
            if (edit?.listing == null && offset == 0) continue
            val file = imported(target)
            val donor = source(target)
            val slot = raw[donor?.stationKey]
            val retained = prior[key]
            if (retained != null && retained.input === slot && retained.result.programmes.size <= available) {
                next[key] = retained
                result[key] = retained.result
                available -= retained.result.programmes.size
                continue
            }
            val rows = when {
                file != null && file.listings.size <= available -> file.programmes(key, edits.language)
                donor != null && slot is LiveGuideLoader.Schedule.Loaded -> slot.programmes
                else -> null
            }
            if ((file?.listings?.size ?: 0) > available || (rows?.size ?: 0) > available) limitReached()
            if (rows.isNullOrEmpty() || rows.size > available || rows.any { it.stationKey != (donor?.stationKey ?: key) }) {
                result[key] = if (slot == LiveGuideLoader.Schedule.Loading) slot else LiveGuideLoader.Schedule.Unavailable
                continue
            }
            available -= rows.size
            val delta = offset * 60_000L
            val borrowedEvent = donor != null && donor.stationKey != key && GuideBrowse.eventStation(donor)
            val projected = LiveGuideLoader.Schedule.Loaded(rows.map {
                it.copy(startMs = it.startMs + delta, endMs = it.endMs + delta, stationKey = key, displayOnly = true,
                    eventCategory = it.eventCategory ?: true.takeIf { borrowedEvent },
                    occurrence = it.occurrence?.takeIf { donor?.stationKey == key })
            })
            result[key] = projected
            next[key] = Projection(slot, projected)
        }
        prior = next
        return result
    }
}
