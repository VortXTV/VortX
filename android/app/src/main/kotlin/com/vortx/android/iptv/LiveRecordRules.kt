package com.vortx.android.iptv

import com.vortx.android.data.AddonManagementSnapshot
import com.vortx.android.model.InstalledAddon
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.time.Instant
import java.time.ZoneId
import java.util.Locale
import org.json.JSONObject

/** Viewing and recording honor the same availability and protection signals. */
internal object LiveAccessFlags {
    val grants = setOf("canplay", "allowplayback", "playbackallowed", "canstream", "playable", "available",
        "isavailable", "visible", "isvisible", "availableinregion", "isavailableinregion", "regionavailable", "regionallowed")
    val restrictions = setOf("protected", "isprotected", "encrypted", "isencrypted", "drmprotected", "isdrmprotected",
        "copyprotected", "isdrm", "requiresdrm", "blocked", "isblocked", "private", "isprivate",
        "restricted", "isrestricted", "hidden", "ishidden", "geoblocked", "isgeoblocked", "regionblocked", "isregionblocked",
        "georestricted", "isgeorestricted", "regionrestricted", "isregionrestricted", "unavailable", "isunavailable")
}

internal object LiveRecordRights {
    private val grants = LiveAccessFlags.grants + setOf("recordable", "isrecordable", "allowrecording", "canrecord",
        "recordingallowed", "allowtimeshift", "recording", "cantimeshift", "timeshiftallowed")
    private val restrictions = LiveAccessFlags.restrictions + setOf("norecording", "norecord")
    private val licenses = setOf("drm", "drminfo", "drmlicense", "widevine", "license", "licenseurl", "keysystem",
        "contentprotection", "copyprotection", "clearkey", "keyid")
    private val limits = setOf("maxconnections", "maxstreams", "maxconcurrentstreams", "maxconcurrentconnections",
        "maxsimultaneousstreams", "connectionlimit", "streamlimit", "concurrentstreamlimit", "concurrentstreams")
    private val containers = setOf("behaviorhints", "permissions", "rights", "limits", "userinfo")
    private val streamFields = setOf("url", "name", "title", "description")
    private val hints = setOf("notwebready", "filename", "bingegroup", "videohash", "videosize")
    private val liveTypes = setOf("tv", "channel", "channels", "live", "linear", "iptv")

    private fun String.normalized() = lowercase(Locale.ROOT).replace("_", "").replace("-", "")

    private fun permits(row: JSONObject, depth: Int, allowed: Set<String>?, viewing: Boolean = false): Boolean {
        val required = if (viewing) LiveAccessFlags.grants else grants
        val forbidden = if (viewing) LiveAccessFlags.restrictions else restrictions
        for (key in row.keys()) {
            val name = key.normalized()
            when (name) {
                in required -> if (row.opt(key) != true) return false
                in forbidden -> if (row.opt(key) != false) return false
                in licenses -> return false
                in limits -> if ((row.opt(key).toString().toIntOrNull() ?: 0) <= 0) return false
                in containers -> {
                    val nested = row.optJSONObject(key) ?: return false
                    val fields = if (allowed == null) null else if (name == "behaviorhints") hints else emptySet()
                    if (depth >= 3 || !permits(nested, depth + 1, fields, viewing)) return false
                }
                else -> if (allowed != null && name !in allowed) return false
            }
        }
        return true
    }

    fun permits(raw: JSONObject) = permits(raw, 0, null)

    /** Item projection intentionally drops siblings. Read any provider veto first. */
    fun permitsEnvelope(raw: String?): Boolean {
        if (raw == null) return false
        return try {
            com.vortx.android.engine.OHJson.Obj(raw.toByteArray())
            permits(JSONObject(raw))
        } catch (_: Exception) { false }
    }

    /** An explicit prohibition at any relevant installation level supersedes the stream reply. */
    fun installation(addon: InstalledAddon) = installation(addon, viewing = false)

    /** Single-channel playback observes viewing denials independently of recording rights. */
    fun viewingInstallation(addon: InstalledAddon) = installation(addon, viewing = true)

    private fun installation(addon: InstalledAddon, viewing: Boolean): Boolean {
        fun allowed(row: JSONObject) = permits(row, 0, null, viewing)
        if (addon.isDisabled || !addon.providesStreams || !addon.providesMeta || !addon.hasCatalogs) return false
        val raw = try { JSONObject(addon.rawDescriptorJson) } catch (_: org.json.JSONException) { return false }
        val manifest = raw.optJSONObject("manifest") ?: return false
        if (raw.opt("transportUrl") != addon.transportUrl || !allowed(raw) || !allowed(manifest)) return false
        for (field in listOf("catalogs", "resources")) {
            val entries = manifest.optJSONArray(field) ?: return false
            for (i in 0 until entries.length()) {
                val row = entries.optJSONObject(i) ?: continue
                if (field == "catalogs" && row.optString("type") !in liveTypes) continue
                if (field == "resources" && row.optString("name") !in setOf("stream", "meta")) continue
                if (!allowed(row)) return false
            }
        }
        return true
    }

    fun response(name: String, values: List<String>): Boolean {
        val key = name.normalized().removePrefix("x")
        if (key in licenses || key in containers) return false
        return values.isNotEmpty() && values.all { raw ->
            val value = raw.trim().lowercase(Locale.ROOT)
            when (key) {
                in grants -> value == "true" || value == "yes" || value == "1"
                in restrictions -> value == "false" || value == "no" || value == "0"
                in limits -> (value.toIntOrNull() ?: 0) > 0
                else -> true
            }
        }
    }

    /** A competing route or a second row for the URL makes its record permission ambiguous. */
    fun urls(meta: JSONObject, rows: List<JSONObject>): Set<String> {
        if (!permits(meta) || meta.has("streams") || LiveGuidePolicy.scheduleDisabled(meta)) return emptySet()
        return rows.groupBy { it.opt("url") as? String }.mapNotNullTo(mutableSetOf()) { (url, matches) ->
            if (url == null || !LiveRecordPlaylist.acceptsRoot(url)) return@mapNotNullTo null
            val row = matches.singleOrNull() ?: return@mapNotNullTo null
            url.takeIf { permits(row, 0, streamFields) }
        }
    }

    fun identity(video: JSONObject, key: String) = (video.opt(key) as? String)?.takeIf {
        it.isNotBlank() && it.length <= 512 && !it.equals("null", true)
    }?.let { guideDigest("$key:$it") }

    fun rerun(video: JSONObject) = listOf("isRepeat", "rerun", "isRerun", "previouslyShown").any {
        video.has(it) && video.opt(it) != false
    } || (video.has("isNew") && video.opt("isNew") != true)
}

/** A fresh installation receipt remains a condition of access, including local replay and export. */
internal class LiveRecordSources(private val snapshot: AddonManagementSnapshot, index: LiveBackupIndex) {
    val stations: Set<String>

    init {
        val available = snapshot.addons.filter(LiveRecordRights::installation).mapTo(mutableSetOf()) { it.transportUrl }
        stations = index.choices.filter {
            !it.listing.channel.scheduleDisabled && it.listing.channel.addonBase in available
        }.mapTo(mutableSetOf()) { it.key }
    }

    fun current() = snapshot.publishIfCurrent {}
}

internal fun LiveGuideProgramme.mayRecord(station: String): Boolean = occurrence?.station == station &&
    stationKey == station && !recordingDenied && !displayOnly && !ambiguousSlot && knownEnd &&
    startMs > 0 && endMs > startMs && endMs - startMs <= 86_400_000 && LiveRecordStore.digest.matches(occurrence.event)

internal enum class LiveRecordMode { ONCE, SERIES, DAYS, KEYWORD }

private val titleWord = Regex("""[\p{L}\p{M}\p{N}]{2,40}""")
private fun String.wordKey() = guideDigest("word:" + lowercase(Locale.ROOT))
private fun LiveGuideProgramme.seriesKey() = recordingSeries ?: title.trim().lowercase(Locale.ROOT)
    .takeUnless { it.isEmpty() || it == "programme" }?.let { guideDigest("title:$it") }

/** Bind every rule to the original station and a real event. Store only digests and clock settings. */
internal data class LiveRecordRule(
    val station: String, val event: String, val start: Long, val end: Long,
    val mode: LiveRecordMode, val before: Int, val after: Int, val skipReruns: Boolean, val match: String,
    val days: Int, val zone: ZoneId,
) {
    init {
        require(listOf(station, event, match).all(LiveRecordStore.digest::matches))
        require(start > 0 && end > start && end - start <= 86_400_000 && end < Long.MAX_VALUE - 86_400_000)
        require(before in padding && after in padding && days in 1..127)
    }

    fun matches(row: LiveGuideProgramme): Boolean {
        if (!row.mayRecord(station) || row.startMs < start || skipReruns && row.recordingRerun) return false
        return when (mode) {
            LiveRecordMode.ONCE -> row.occurrence?.event == event && start == row.startMs && end == row.endMs
            LiveRecordMode.SERIES -> row.seriesKey() == match
            LiveRecordMode.KEYWORD -> titleWord.findAll(row.title.take(512)).any { it.value.wordKey() == match }
            LiveRecordMode.DAYS -> {
                val scheduled = Instant.ofEpochMilli(row.startMs).atZone(zone)
                val initial = Instant.ofEpochMilli(start).atZone(zone)
                days and (1 shl (scheduled.dayOfWeek.value - 1)) != 0 && initial.toLocalTime() == scheduled.toLocalTime()
            }
        }
    }

    fun encode() = listOf(station, event, start, end, mode.name, before, after, skipReruns, match, days, zone.id).joinToString("|")

    companion object {
        val padding = listOf(0, 2, 5, 10)
        fun from(
            row: LiveGuideProgramme, mode: LiveRecordMode, before: Int = 0, after: Int = 0,
            skip: Boolean = true, word: String = "", days: Int = 127, zone: ZoneId = ZoneId.systemDefault(),
        ): LiveRecordRule? {
            val event = row.occurrence ?: return null
            if (!row.mayRecord(event.station) || days !in 1..127 || before !in padding || after !in padding) return null
            val key = when (mode) {
                LiveRecordMode.KEYWORD -> word.trim().takeIf(titleWord::matches)?.wordKey() ?: return null
                LiveRecordMode.SERIES -> row.seriesKey() ?: return null
                else -> event.event
            }
            return LiveRecordRule(event.station, event.event, row.startMs, row.endMs, mode, before, after, skip, key, days, zone)
        }

        fun decode(value: String): LiveRecordRule {
            val f = value.split('|')
            require(f.size == 11)
            return LiveRecordRule(f[0], f[1], f[2].toLong(), f[3].toLong(), LiveRecordMode.valueOf(f[4]),
                f[5].toInt(), f[6].toInt(), f[7].toBooleanStrict(), f[8], f[9].toInt(), ZoneId.of(f[10]))
        }
    }
}

internal data class LiveRecordPlan(val selected: LiveGuideProgramme?, val conflict: Boolean)

/** Multiple rules for a single event share one recording. Earlier events retain overlapping padding. */
internal fun liveRecordPlan(
    rules: List<LiveRecordRule>, schedule: List<LiveGuideProgramme>, station: String, now: Long,
    finished: Set<String> = emptySet(), knownEpisodes: Set<String> = emptySet(),
): LiveRecordPlan {
    val due = schedule.filter { row ->
        row.mayRecord(station) && row.occurrence?.event !in finished && now in (row.startMs - 600_000) until (row.endMs + 600_000) &&
            rules.any { rule ->
                now in (row.startMs - rule.before * 60_000L) until (row.endMs + rule.after * 60_000L) &&
                    (!rule.skipReruns || row.recordingEpisode !in knownEpisodes) && rule.matches(row)
            }
    }.sortedBy { it.startMs }
    return LiveRecordPlan(due.firstOrNull(), due.size > 1)
}

private val ruleLock = Any()

private fun LiveRecordStore.allRules(now: Long): List<LiveRecordRule> {
    check(valid())
    val file = File(directory, "rules")
    if (!file.exists()) return emptyList()
    require(file.length() <= 64 * 1024)
    val saved = file.readLines()
    require(saved.size <= 100)
    return saved.map(LiveRecordRule::decode).filter { it.mode != LiveRecordMode.ONCE || it.end + it.after * 60_000L > now }
}

internal fun LiveRecordStore.rules(now: Long) = synchronized(ruleLock) {
    allRules(now).filter { admits(it.station) }
}

internal fun LiveRecordStore.changeRule(rule: LiveRecordRule, add: Boolean, now: Long): Boolean = synchronized(ruleLock) {
    if (!admits(rule.station)) return false
    val original = allRules(now)
    if (add && rule.end <= now || !add && rule !in original) return false
    val updated = if (add) (original + rule).distinct() else original - rule
    if (updated.size > 100) return false
    val file = File(directory, "rules")
    val draft = File(directory, "rules.new")
    try {
        draft.writeText(updated.joinToString("\n") { it.encode() })
        if (!admits(rule.station)) return false
        Files.move(draft.toPath(), file.toPath(), StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE)
        return admits(rule.station)
    } finally {
        if (draft.exists()) draft.delete()
    }
}
