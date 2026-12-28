package com.vortx.android.iptv

import com.vortx.android.data.AddonManagementSnapshot
import com.vortx.android.home.GroupPreview
import com.vortx.android.home.HomeLayout
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.model.Catalog
import com.vortx.android.model.Episode
import com.vortx.android.model.InstalledAddon
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.sources.CanonicalContentIdentity
import com.vortx.android.ui.UiState
import java.time.Instant
import java.util.Locale
import org.json.JSONArray
import org.json.JSONObject

/** A report is informational. A missing, contradictory or malformed value never grants a connection. */
internal class LiveProviderReport private constructor(
    val formats: Set<String>, val maximum: Int?, val active: Int?, val reserved: Int?,
    val status: String?, val expiryMillis: Long?,
) {
    companion object {
        private val formats = mapOf("m3u8" to "HLS", "hls" to "HLS", "ts" to "TS", "mpegts" to "TS",
            "mpeg-ts" to "TS", "mpd" to "DASH", "dash" to "DASH", "rtmp" to "RTMP")
        private val status = setOf("active", "expired", "disabled", "banned", "inactive", "suspended", "trial")
        private fun number(value: Any?): Long? = when (value) {
            is Int -> value.toLong()
            is Long -> value
            is String -> value.takeIf { it.length in 1..13 && it.all { c -> c in '0'..'9' } }?.toLongOrNull()
            else -> null
        }

        fun read(root: JSONObject): LiveProviderReport? {
            val fields = mutableMapOf<String, MutableList<Any?>>()
            fun visit(node: JSONObject, depth: Int) {
                if (depth > 4) return
                for (key in node.keys()) {
                    val field = key.lowercase(Locale.ROOT).replace("_", "").replace("-", "")
                    val value = node.opt(key)
                    if (field in setOf("manifest", "behaviorhints", "userinfo", "limits") && value is JSONObject)
                        visit(value, depth + 1)
                    else fields.getOrPut(field) { mutableListOf() }.add(value)
                }
            }
            visit(root, 0)
            fun <T> single(vararg names: String, parse: (Any?) -> T?) =
                names.flatMap { fields[it].orEmpty() }.map(parse).distinct().singleOrNull()
            fun count(vararg names: String) = single(*names) { number(it)?.takeIf { n -> n in 0..Int.MAX_VALUE.toLong() }?.toInt() }
            val maximum = count("maxconnections", "maxstreams", "maxconcurrentstreams", "connectionlimit")
            val active = count("activecons", "activeconnections", "activestreams")
            val reserved = count("reservedconnections", "reservedstreams")
            val state = single("status", "accountstatus") { (it as? String)?.lowercase(Locale.ROOT)?.takeIf(status::contains) }
            val allowed = single("allowedoutputformats", "supportedtransports") { raw ->
                val list = raw as? JSONArray ?: return@single null
                if (list.length() > 32) return@single null
                (0 until list.length()).mapNotNull { i ->
                    (list.opt(i) as? String)?.lowercase(Locale.ROOT)?.let(formats::get)
                }.toSet()
            }.orEmpty()
            val date = single("expdate", "expiresat") { value ->
                number(value)?.takeIf { n -> n in 1..253_402_300_799L }?.times(1000L)
                    ?: (value as? String)?.takeIf { it.length <= 40 }
                        ?.let { runCatching { Instant.parse(it).toEpochMilli() }.getOrNull() }
                        ?.takeIf { it in 1..253_402_300_799_999L }
            }
            if (allowed.isEmpty() && maximum == null && active == null && reserved == null && state == null && date == null) return null
            return LiveProviderReport(allowed, maximum, active, reserved, state, date)
        }
    }
}

internal fun validOnDemandLabel(value: String, title: Boolean = false) = GroupPreview.publicLabel(value) {
    HomeLayout.validDisplayName(it) && if (title) it.length <= 512 else validStationLabel(it)
}

internal class LiveVodProvider(val number: Int, val name: String?, val report: LiveProviderReport?)
internal class LiveVodOffer(val item: MetaItem, val catalog: Catalog, val provider: LiveVodProvider, val base: String) {
    val key = "vod." + guideDigest("$base\u0000${item.type.id}\u0000${item.id}")
}
internal class LiveVodTitle(val offers: List<LiveVodOffer>, val association: String? = null, val separated: Boolean = false) {
    val key = if (separated || association == null) offers.first().key else association
}

private val tmdbId = Regex("tmdb:[1-9][0-9]{0,9}")
private val releaseYear = Regex("""[1-9][0-9]{3}(?:\s*[-–—]\s*(?:[1-9][0-9]{3})?)?""")
internal fun MetaItem.vodYear() = year?.trim()?.takeIf(releaseYear::matches)?.take(4)

internal fun Catalog.vodRow() = type == "movie" || type == "series"

/** Only the installation's own typed catalogue, metadata and stream declarations qualify.
 * Local or ambiguous IDs stay independent. A title or similar year cannot join two items. */
internal class LiveOnDemandIndex(
    rows: List<Catalog>, live: List<Catalog>, installed: List<InstalledAddon>, policy: LiveLockRules,
) {
    private val offers = linkedMapOf<String, LiveVodOffer>()
    private val groups: List<LiveVodTitle>
    private val catalogProviders: Map<String, LiveVodProvider>
    val providers: List<LiveVodProvider>
    val more: List<Catalog>

    init {
        val manifests = LiveBackupIndex.installedGroups(installed)
        val sources = mutableMapOf<String, LiveVodProvider>()
        val eligible = (live + rows).mapNotNullTo(mutableSetOf()) { row ->
            if (row.id in manifests) LiveGuidePolicy.listingBase(row) else null
        }
        for (addon in installed) {
            val base = addon.transportUrl
            if (base !in eligible || !policy.allowsSource(guideDigest(base))) continue
            sources[base] = LiveVodProvider(sources.size + 1, addon.name.takeIf { validOnDemandLabel(it) },
                LiveProviderReport.read(JSONObject(addon.rawDescriptorJson)))
        }
        providers = sources.values.toList()
        // Use the entire live publication. A hidden station cannot re-enter under a film alias.
        val liveIds = mutableMapOf<String, MutableSet<String>>()
        for (row in live) {
            val base = LiveGuidePolicy.listingBase(row) ?: continue
            val ids = liveIds.getOrPut(base) { mutableSetOf() }
            for (item in row.items) {
                ids.add(guideDigest("live-id:" + item.id))
                ids.addAll(item.liveAliases)
            }
        }
        val rejected = mutableSetOf<String>()
        val repeat = rows.groupingBy { it.id }.eachCount()
        val pages = mutableListOf<Catalog>()
        for (row in rows) {
            if (!row.vodRow() || row.readOnly || repeat[row.id] != 1) continue
            val base = LiveGuidePolicy.listingBase(row) ?: continue
            val provider = sources[base] ?: continue
            val manifest = manifests[row.id] ?: continue
            val source = guideDigest(base)
            val occupied = liveIds[base].orEmpty()
            val seen = mutableSetOf<String>()
            for (item in row.items) {
                val offer = LiveVodOffer(item, row, provider, base)
                val evidence = item.groupPreview
                val eligibleItem = item.type.id == row.type && item.liveSource == source && !item.liveEvidence &&
                    !item.serverTitleOnly && !item.inferredEditorialType && item.continueWatchingAdmission == null &&
                    item.preferredEpisode == null && !item.id.equals("null", true) && validOnDemandLabel(item.name, title = true) &&
                    evidence != null && !evidence.sensitive && evidence.visibleIn(null) && policy.allowsGeneral(item, source) &&
                    guideDigest("live-id:" + item.id) !in occupied && item.liveAliases.none(occupied::contains) &&
                    LiveBackupIndex.run { manifest.offers("meta", item) && manifest.offers("stream", item) }
                val previous = offers[offer.key]
                if (!eligibleItem || !seen.add(offer.key) || previous != null &&
                    (previous.item.year != item.year || previous.item.name != item.name)) rejected.add(offer.key)
                else if (previous == null) offers[offer.key] = offer
            }
            if (row.hasNextPage && !row.pageLoading) pages.add(row)
        }
        for (key in rejected) offers.remove(key)
        catalogProviders = offers.values.associate { it.catalog.id to it.provider }
        more = pages.filter { it.id in catalogProviders }
        groups = offers.values.groupBy { offer ->
            val id = offer.item.id
            val exact = tmdbId.matches(id) || id.length >= 9 && CanonicalContentIdentity.imdb(id) != null && id.any { it in '1'..'9' }
            if (exact) offer.item.type.id + ":" + id else offer.key
        }.values.flatMap { options ->
            val consistent = options.size > 1 && options.map { stationLabelKey(it.item.name) }.distinct().size == 1 &&
                options.map { it.item.vodYear() }.distinct().size == 1 &&
                options.all { it.item.year.isNullOrBlank() || it.item.vodYear() != null }
            if (!consistent) options.map { LiveVodTitle(listOf(it)) }
            else listOf(LiveVodTitle(options, guideDigest("vod-group:" + options.map { it.key }.sorted().joinToString())))
        }
    }

    fun offer(key: String) = offers[key]
    fun providerFor(row: Catalog) = catalogProviders[row.id]

    fun titles(splits: Set<String> = emptySet(), query: String = "", type: MediaType? = null): List<LiveVodTitle> {
        val term = query.trim()
        return buildList {
            for (title in groups) {
                if (type != null && title.offers.first().item.type != type) continue
                if (title.association in splits) {
                    title.offers.filter { it.item.name.contains(term, ignoreCase = true) }
                        .forEach { add(LiveVodTitle(listOf(it), title.association, true)) }
                } else if (title.offers.any { it.item.name.contains(term, ignoreCase = true) }) add(title)
            }
        }
    }
}

internal data class LiveVodFeed(val owner: ContinueWatchingOwner, val rows: List<Catalog>)
internal class LiveVodPage(
    val index: LiveOnDemandIndex, val board: UiState.Success<List<Catalog>>, val feed: LiveVodFeed,
    private val snapshot: AddonManagementSnapshot, val retained: () -> Boolean,
) {
    fun current() = retained() && snapshot.publishIfCurrent {} && retained()
}

/** Even the exact installation must supply the originally selected media kind on its fresh reply. */
internal fun LiveStationSelection.acceptsVodMetadata(raw: JSONObject): Boolean =
    raw.opt("type") == channel.type && raw.opt("id") == channel.id &&
        (!raw.has("_id") || raw.opt("_id") == channel.id) &&
        (raw.opt("name") as? String)?.let(::stationLabelKey) == stationLabelKey(channel.name) &&
        LivePublicationAccess.metadata(raw) && GroupPreview.from(raw).let { !it.sensitive && it.visibleIn(null) }

internal fun LiveStationSelection.acceptsVodDetail(detail: MetaDetail, policy: LiveLockRules, episode: Episode? = null): Boolean {
    if (detail.liveEvidence || detail.liveSource != guideDigest(channel.addonBase) ||
        detail.id != channel.id || detail.type.id != channel.type || !policy.allowsGeneral(detail)) return false
    if (episode == null) return true
    return detail.videos.singleOrNull { it.id == episode.id }?.let {
        it.season == episode.season && it.episode == episode.episode
    } == true
}
