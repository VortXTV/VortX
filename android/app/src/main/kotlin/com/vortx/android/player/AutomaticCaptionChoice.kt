package com.vortx.android.player

import com.vortx.android.engine.VortxJniBindings
import com.vortx.android.engine.VortxNativeRuntime
import com.vortx.android.model.TrackPreferences
import com.vortx.android.player.subtitles.SubtitlePoolClient.PooledSubtitle
import java.security.MessageDigest
import java.util.Locale
import kotlinx.coroutines.CancellationException
import org.json.JSONArray
import org.json.JSONObject
import org.json.JSONTokener

/** Full dialogue only, after the player has admitted an automatic external language. */
internal object AutomaticCaptionChoice {
    const val FEATURE = "subtitleChoice"
    private const val LIMIT = 128
    private val separators = Regex("[^\\p{L}\\p{N}]+")

    private fun language(raw: String): String? = RegionalTrackLanguage.parse(raw)?.takeIf { it.base.length == 2 }?.tag

    private fun AddonSubtitle.languageTag() =
        RegionalTrackLanguage.read(lang, releaseName)?.takeIf { it.base.length == 2 }

    fun isForced(offer: AddonSubtitle): Boolean =
        offer.forced || "forced" in offer.releaseName.orEmpty().lowercase(Locale.ROOT).split(separators)

    /** Bind the original installation and exact language variant to the series. No download address is kept. */
    fun forcedInstallation(offer: AddonSubtitle, series: String?): String? {
        if (series.isNullOrBlank() || '\u0000' in series || !isForced(offer)) return null
        val base = offer.originalInstalledBase?.takeIf { it.isNotBlank() && it.length <= 8192 } ?: return null
        val normalized = language(offer.lang) ?: return null
        // The legacy subtitle tag already specifies Brazil. Reject a conflicting region.
        val brazilian = offer.lang.startsWith("pob", ignoreCase = true)
        if (brazilian && normalized != "pt" && normalized != "pt-br") return null
        val tag = if (brazilian) "pt-br" else normalized
        val identity = "series-forced-v1\u0000$series\u0000$tag\u0000$base"
        return MessageDigest.getInstance("SHA-256").digest(identity.toByteArray()).joinToString("") { "%02x".format(it) }
    }

    fun rememberedForced(offers: List<AddonSubtitle>, installation: String, series: String?,
                         rejected: List<String>): AddonSubtitle? {
        if (offers.isEmpty() || rejected.size > 64) return null
        return offers.singleOrNull { offer ->
            val title = offer.releaseName.orEmpty()
            title.length <= 512 && rejected.none { it.isNotEmpty() && title.contains(it, true) } &&
                forcedInstallation(offer, series) == installation
        }
    }

    /** Use the same language identities at the player boundary as inside the chooser. */
    fun firstLanguageMatch(offers: List<AddonSubtitle>, languages: List<String>): AddonSubtitle? {
        val desired = languages.take(32).mapNotNull(RegionalTrackLanguage::parse)
        return offers.minByOrNull { desired.priority(it.languageTag()) }
            ?.takeIf { desired.priority(it.languageTag()) != RegionalTrackLanguage.NO_MATCH }
    }

    /** Reorder only the already admitted inventory. Keep its exact object for owner and mount checks. */
    fun localDialogue(offers: List<AddonSubtitle>, languages: List<String>, preferences: TrackPreferences): AddonSubtitle? {
        if (languages.size !in 1..32 || preferences.rejectTerms.size > 64) return null
        val desired = languages.mapNotNull(RegionalTrackLanguage::parse)
        val prefer = preferences.preferSdh
        val avoid = preferences.regional.avoidSdh
        var best: AddonSubtitle? = null
        var bestTag: RegionalTrackLanguage? = null
        var priority = RegionalTrackLanguage.NO_MATCH
        var bestAccessible = false
        for (offer in offers) {
            val title = offer.releaseName.orEmpty()
            if (title.length > 512 || isForced(offer)) continue
            val tag = offer.languageTag() ?: continue
            val rank = desired.priority(tag)
            if (rank == RegionalTrackLanguage.NO_MATCH || rank > priority) continue
            val accessible = isSdhLabel(title)
            if (preferences.rejectTerms.any {
                it.isNotEmpty() && title.contains(it, true) && !((prefer || avoid) && accessible && it.equals("sdh", true))
            }) continue
            if (rank == priority && (bestTag != tag || !prefer && !avoid || bestAccessible == prefer || accessible != prefer)) continue
            best = offer
            bestTag = tag
            priority = rank
            bestAccessible = accessible
        }
        return best
    }

    fun installedDialogue(offers: List<AddonSubtitle>, languages: List<String>, preferences: TrackPreferences): AddonSubtitle? {
        val first = localDialogue(offers, languages, preferences) ?: return null
        val tag = first.languageTag()?.tag ?: return null
        val rejected = if (preferences.regional.avoidSdh && isSdhLabel(first.releaseName))
            preferences.rejectTerms.filterNot { it.equals("sdh", true) } else preferences.rejectTerms
        // A bare fallback such as "en" must not reopen "en-US". Keep the selected SDH
        // role too, since choosing among installed releases must preserve an explicit Avoid.
        val accessible = isSdhLabel(first.releaseName)
        val matching = offers.filter { it.languageTag()?.tag == tag && isSdhLabel(it.releaseName) == accessible }
        return choose(matching, first, tag, preferences.preferSdh, rejected)
    }

    fun pooledDialogue(offers: List<PooledSubtitle>, languages: List<String>, contentKey: String): PooledSubtitle? {
        val desired = languages.mapNotNull(RegionalTrackLanguage::parse)
        return offers.asSequence().filter { it.contentKey == contentKey }
            .minByOrNull { desired.priority(RegionalTrackLanguage.parse(it.lang)) }
            ?.takeIf { desired.priority(RegionalTrackLanguage.parse(it.lang)) != RegionalTrackLanguage.NO_MATCH }
    }

    private fun resolve(query: String): String =
        VortxNativeRuntime.create(VortxJniBindings, "caption-choice", "Caption choice").use { it.resolve(query) }

    fun choose(offers: List<AddonSubtitle>, fallback: AddonSubtitle, preferred: String, preferSdh: Boolean,
               rejected: List<String>, resolve: (String) -> String = ::resolve): AddonSubtitle? =
        choose(offers, fallback, listOf(preferred), preferSdh, rejected, resolve)

    fun choose(offers: List<AddonSubtitle>, fallback: AddonSubtitle, languages: List<String>, preferSdh: Boolean,
               rejected: List<String>, resolve: (String) -> String = ::resolve): AddonSubtitle? {
        val index = offers.indexOf(fallback)
        if (index < 0) return null
        return pick(offers, languages, preferSdh, rejected, resolve, fallbackIndex = index)
    }

    fun pick(offers: List<AddonSubtitle>, preferred: String, preferSdh: Boolean, rejected: List<String>,
             resolve: (String) -> String = ::resolve): AddonSubtitle? =
        pick(offers, listOf(preferred), preferSdh, rejected, resolve)

    private data class Candidate(val index: Int, val tag: String, val forced: Boolean, val accessible: Boolean)

    // Only send bounded language, disposition flags and synthetic indices. The original address,
    // release name and source stay in the installed inventory for the existing selection path.
    private fun pick(offers: List<AddonSubtitle>, languages: List<String>, preferSdh: Boolean, rejected: List<String>,
                     resolve: (String) -> String, fallbackIndex: Int = -1): AddonSubtitle? {
        if (offers.isEmpty() || rejected.size > 64 || languages.size !in 1..32) return null
        val wanted = languages.mapNotNull(::language)
        if (wanted.isEmpty()) return null
        fun candidate(index: Int): Candidate? {
            val offer = offers[index]
            val tag = offer.languageTag()?.tag ?: return null
            val title = offer.releaseName.orEmpty()
            if (title.length > 512) return null
            val tokens = title.lowercase(Locale.ROOT).split(separators)
            val sdh = isSdhLabel(title)
            if (rejected.any { it.isNotEmpty() && !(preferSdh && sdh && it.equals("sdh", true)) && title.contains(it, true) }) {
                return null
            }
            return Candidate(index, tag, offer.forced || "forced" in tokens, sdh)
        }

        // The first full dialogue fixes the variant. Only an explicit preference may move a
        // different tagged release with that same variant ahead of it.
        var rank = wanted.size
        var best: Candidate? = null
        for (index in offers.indices) {
            val row = candidate(index)?.takeUnless { it.forced } ?: continue
            val priority = wanted.indexOfFirst { row.tag == it || '-' !in it && row.tag.startsWith("$it-") }
            if (priority < 0 || priority > rank) continue
            if (priority == rank && !(preferSdh && row.accessible && best?.tag == row.tag && !best.accessible)) continue
            rank = priority
            best = row
            if (rank == 0 && (!preferSdh || row.accessible)) break
        }
        val expected = best ?: return null
        if (offers.size == 1) return offers.single()

        // Keep one bounded request, reserving its last slot for a late winner. Equally wide
        // original indices preserve lexical release order across decimal boundaries.
        val candidates = mutableListOf<Candidate>()
        val width = maxOf(3, offers.lastIndex.toString().length)
        for (index in offers.indices) {
            if (candidates.size == LIMIT) break
            if (candidates.size == LIMIT - 1 && index < expected.index) continue
            val row = candidate(index) ?: continue
            if (row.tag == expected.tag && (preferSdh || row.forced || row.accessible == expected.accessible)) {
                candidates += row
            }
        }
        val tracks = JSONArray()
        for (candidate in candidates) {
            tracks.put(JSONObject().put("id", candidate.index.toString().padStart(width, '0')).put("lang", candidate.tag)
                .put("tier", "provider").put("format", "unknown").put("forced", candidate.forced)
                .put("hearingImpaired", candidate.accessible))
        }
        val preferences = JSONObject().put("languages", JSONArray().put(expected.tag))
            .put("wantForced", false).put("wantHearingImpaired", preferSdh)
        val query = JSONObject().put("kind", "subtitles").put("tracks", tracks).put("prefs", preferences)
        val offset = selectedOffset(query, resolve)
        if (offset != null && candidates.getOrNull(offset) == expected) return offers[expected.index]
        // Keep the original file only if it passed the same variant and role checks.
        return candidates.firstOrNull { it.index == fallbackIndex && !it.forced }?.let { offers[it.index] }
    }

    private fun selectedOffset(query: JSONObject, resolve: (String) -> String): Int? {
        return try {
            val raw = resolve(query.toString())
            if (raw.length > 8192 || '\u0000' in raw) return null
            val reader = JSONTokener(raw)
            val reply = reader.nextValue() as? JSONObject ?: return null
            if (reader.nextClean() != '\u0000' || reply.opt("kind") != "subtitles") return null
            reply.optJSONObject("selected")?.opt("track_index") as? Int
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            null
        } catch (_: LinkageError) {
            null
        }
    }
}
