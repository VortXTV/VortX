package com.vortx.android.player

import com.vortx.android.engine.VortxJniBindings
import com.vortx.android.engine.VortxNativeRuntime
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
        if (raw.length > 16 || !code.matches(raw)) return null
        val base = TrackSelector.canonical(raw)
        if (base.length != 2 || base == "un") return null
        return base + raw.dropWhile { it != '-' }.lowercase(Locale.ROOT)
    }

    private fun resolve(query: String): String =
        VortxNativeRuntime.create(VortxJniBindings, "caption-choice", "Caption choice").use { it.resolve(query) }

    fun choose(offers: List<AddonSubtitle>, fallback: AddonSubtitle, preferred: String, preferSdh: Boolean,
               rejected: List<String>, resolve: (String) -> String = ::resolve): AddonSubtitle? =
        pick(offers, preferred, preferSdh, rejected, resolve)
            ?: pick(listOf(fallback), preferred, preferSdh, rejected, resolve)

    // Only send bounded language, disposition flags and synthetic indices. The original address,
    // release name and source stay in the installed inventory for the existing selection path.
    fun pick(offers: List<AddonSubtitle>, preferred: String, preferSdh: Boolean, rejected: List<String>,
             resolve: (String) -> String = ::resolve): AddonSubtitle? {
        if (offers.size !in 1..128 || rejected.size > 64) return null
        val language = language(preferred) ?: return null
        var variant = language.takeIf { '-' in it }
        val tracks = JSONArray()
        val candidates = mutableListOf<AddonSubtitle>()
        val excluded = if (preferSdh) rejected.filterNot { it.equals("sdh", true) || it.equals("cc", true) } else rejected
        for ((index, offer) in offers.withIndex()) {
            val candidate = language(offer.lang) ?: continue
            if (candidate.substringBefore('-') != language.substringBefore('-')) continue
            if (variant != null && variant != candidate) continue
            val title = offer.releaseName.orEmpty()
            if (title.length > 512) return null
            if (excluded.any { it.isNotEmpty() && title.contains(it, true) }) continue
            variant = candidate
            val tokens = title.lowercase(Locale.ROOT).split(separators)
            tracks.put(JSONObject().put("id", index.toString().padStart(3, '0')).put("lang", candidate)
                .put("tier", "provider").put("format", "unknown").put("forced", "forced" in tokens)
                .put("hearingImpaired", preferSdh && ("sdh" in tokens || "cc" in tokens)))
            candidates += offer
        }
        if (candidates.indices.none { !tracks.getJSONObject(it).getBoolean("forced") }) return null
        if (offers.size == 1) return candidates.single()
        val preferences = JSONObject().put("languages", JSONArray().put(language))
            .put("wantForced", false).put("wantHearingImpaired", preferSdh)
        val query = JSONObject().put("kind", "subtitles").put("tracks", tracks).put("prefs", preferences)
        return try {
            val raw = resolve(query.toString())
            if (raw.length > 8192 || '\u0000' in raw) return null
            val reader = JSONTokener(raw)
            val reply = reader.nextValue() as? JSONObject ?: return null
            if (reader.nextClean() != '\u0000' || reply.opt("kind") != "subtitles") return null
            val offset = reply.optJSONObject("selected")?.opt("track_index") as? Int ?: return null
            candidates.getOrNull(offset)?.takeUnless { tracks.getJSONObject(offset).getBoolean("forced") }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            null
        } catch (_: LinkageError) {
            null
        }
    }
}
