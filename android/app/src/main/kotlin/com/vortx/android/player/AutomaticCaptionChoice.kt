package com.vortx.android.player

import com.vortx.android.engine.VortxJniBindings
import com.vortx.android.engine.VortxNativeRuntime
import com.vortx.android.singularity.LanguageIndexClient
import java.security.MessageDigest
import java.util.Locale
import kotlinx.coroutines.CancellationException
import org.json.JSONArray
import org.json.JSONObject
import org.json.JSONTokener

/** Full dialogue only, after the player has admitted an automatic external language. */
internal object AutomaticCaptionChoice {
    const val FEATURE = "subtitleChoice"
    private val code = Regex("[a-zA-Z]{2,3}(?:-[a-zA-Z]{4})?(?:-(?:[a-zA-Z]{2}|[0-9]{3}))?")
    private val separators = Regex("[^\\p{L}\\p{N}]+")

    private fun language(raw: String): String? {
        if (raw.length > 16) return null
        val tag = raw.replace('_', '-').lowercase(Locale.ROOT)
        if (!code.matches(tag)) return null
        val primary = tag.substringBefore('-')
        val base = LanguageIndexClient.foldLanguage(primary)?.takeIf { it.length == 2 && it != "un" } ?: return null
        return base + tag.removePrefix(primary)
    }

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
        if (offers.size !in 1..128 || rejected.size > 64) return null
        return offers.singleOrNull { offer ->
            val title = offer.releaseName.orEmpty()
            title.length <= 512 && rejected.none { it.isNotEmpty() && title.contains(it, true) } &&
                forcedInstallation(offer, series) == installation
        }
    }

    /** Use the same language identities at the player boundary as inside the chooser. */
    fun firstLanguageMatch(offers: List<AddonSubtitle>, languages: List<String>): AddonSubtitle? {
        val ordered = languages.take(32).mapNotNull { language(it)?.substringBefore('-') }
        return offers.minByOrNull { offer ->
            val code = language(offer.lang)?.substringBefore('-')
            ordered.indexOf(code).takeIf { it >= 0 } ?: Int.MAX_VALUE
        }?.takeIf { language(it.lang)?.substringBefore('-') in ordered }
    }

    private fun resolve(query: String): String =
        VortxNativeRuntime.create(VortxJniBindings, "caption-choice", "Caption choice").use { it.resolve(query) }

    fun choose(offers: List<AddonSubtitle>, fallback: AddonSubtitle, preferred: String, preferSdh: Boolean,
               rejected: List<String>, resolve: (String) -> String = ::resolve): AddonSubtitle? =
        choose(offers, fallback, listOf(preferred), preferSdh, rejected, resolve)

    fun choose(offers: List<AddonSubtitle>, fallback: AddonSubtitle, languages: List<String>, preferSdh: Boolean,
               rejected: List<String>, resolve: (String) -> String = ::resolve): AddonSubtitle? {
        if (fallback !in offers) return null
        return pick(offers, languages, preferSdh, rejected, resolve)
            ?: pick(listOf(fallback), languages, preferSdh, rejected, resolve)
    }

    fun pick(offers: List<AddonSubtitle>, preferred: String, preferSdh: Boolean, rejected: List<String>,
             resolve: (String) -> String = ::resolve): AddonSubtitle? =
        pick(offers, listOf(preferred), preferSdh, rejected, resolve)

    private data class Candidate(val index: Int, val tag: String, val forced: Boolean, val accessible: Boolean)

    // Only send bounded language, disposition flags and synthetic indices. The original address,
    // release name and source stay in the installed inventory for the existing selection path.
    private fun pick(offers: List<AddonSubtitle>, languages: List<String>, preferSdh: Boolean, rejected: List<String>,
                     resolve: (String) -> String): AddonSubtitle? {
        if (offers.size !in 1..128 || rejected.size > 64 || languages.size !in 1..32) return null
        val available = offers.mapIndexedNotNull { index, offer ->
            val tag = language(offer.lang) ?: return@mapIndexedNotNull null
            val title = offer.releaseName.orEmpty()
            if (title.length > 512) return@mapIndexedNotNull null
            val tokens = title.lowercase(Locale.ROOT).split(separators)
            val sdh = preferSdh && ("sdh" in tokens || "cc" in tokens)
            if (rejected.any { it.isNotEmpty() && !(sdh && it.equals("sdh", true)) && title.contains(it, true) }) {
                return@mapIndexedNotNull null
            }
            Candidate(index, tag, offer.forced || "forced" in tokens, sdh)
        }
        // Only full dialogue can select a variant. Move to the next preferred language if
        // the first has only forced or excluded titles.
        val first = languages.asSequence().mapNotNull(::language).mapNotNull { wanted ->
            available.firstOrNull { !it.forced && (it.tag == wanted || '-' !in wanted && it.tag.startsWith("$wanted-")) }
        }.firstOrNull() ?: return null
        val candidates = available.filter { it.tag == first.tag }
        if (offers.size == 1) return offers.single()
        val tracks = JSONArray()
        for (candidate in candidates) {
            tracks.put(JSONObject().put("id", candidate.index.toString().padStart(3, '0')).put("lang", candidate.tag)
                .put("tier", "provider").put("format", "unknown").put("forced", candidate.forced)
                .put("hearingImpaired", candidate.accessible))
        }
        val preferences = JSONObject().put("languages", JSONArray().put(first.tag))
            .put("wantForced", false).put("wantHearingImpaired", preferSdh)
        val query = JSONObject().put("kind", "subtitles").put("tracks", tracks).put("prefs", preferences)
        return try {
            val raw = resolve(query.toString())
            if (raw.length > 8192 || '\u0000' in raw) return null
            val reader = JSONTokener(raw)
            val reply = reader.nextValue() as? JSONObject ?: return null
            if (reader.nextClean() != '\u0000' || reply.opt("kind") != "subtitles") return null
            val offset = reply.optJSONObject("selected")?.opt("track_index") as? Int ?: return null
            // Reject advice that changes the role or installed release order within an exact tie.
            val expected = candidates.firstOrNull { !it.forced && it.accessible } ?: first
            if (candidates.getOrNull(offset) == expected) offers[expected.index] else null
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            null
        } catch (_: LinkageError) {
            null
        }
    }
}
