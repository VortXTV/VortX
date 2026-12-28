package com.vortx.android.ui.episodes

import com.vortx.android.data.AddonManagementSnapshot
import com.vortx.android.model.Episode
import com.vortx.android.model.EpisodeNumbering
import com.vortx.android.model.InstalledAddon
import com.vortx.android.model.MetaDetail
import com.vortx.android.profile.UserProfile
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONObject

internal fun orderViewerAllowed(
    profiles: List<UserProfile>, active: String, privateSession: Boolean, restricted: Boolean, pending: Boolean,
): Boolean {
    if (privateSession || restricted || pending || active.isBlank() || profiles.singleOrNull { it.isOwner } == null) return false
    val viewer = profiles.singleOrNull { it.id == active } ?: return false
    return !viewer.isKids && !viewer.hasPin
}

private fun InstalledAddon.supportsSeries(series: String): Boolean {
    if (isDisabled || !providesMeta) return false
    val descriptor = try { JSONObject(rawDescriptorJson) } catch (_: org.json.JSONException) { return false }
    if (descriptor.opt("transportUrl") != transportUrl) return false
    val manifest = descriptor.optJSONObject("manifest") ?: return false
    val resources = manifest.optJSONArray("resources") ?: return false
    return (0 until resources.length()).any { index ->
        val scope = when (val entry = resources.opt(index)) {
            "meta" -> manifest
            is JSONObject -> entry.takeIf { it.opt("name") == "meta" } ?: return@any false
            else -> return@any false
        }
        val types = scope.optJSONArray("types") ?: return@any false
        if ((0 until types.length()).none { types.opt(it) == "series" }) return@any false
        if (!scope.has("idPrefixes")) return@any true
        val prefixes = scope.optJSONArray("idPrefixes") ?: return@any false
        prefixes.length() == 0 || (0 until prefixes.length()).any {
            val prefix = prefixes.opt(it)
            prefix is String && prefix.isNotBlank() && series.startsWith(prefix)
        }
    }
}

/** The original screen, mounted viewer, installed provider and cached response must still agree.
 * No alternate record leaves this session as a source target. */
internal class EpisodeOrderSession private constructor(
    val proof: EpisodeNumbering,
    val label: String,
    val initial: OrderBook,
    private val shown: MetaDetail,
    private val store: EpisodeOrderStore,
    private val installation: AddonManagementSnapshot,
    private val admitted: () -> Boolean,
    private val cached: suspend () -> MetaDetail?,
) {
    @Volatile private var retired = false

    private fun retain(allowed: Boolean): Boolean {
        if (!allowed) retired = true
        return !retired
    }

    fun current() = !retired && retain(admitted() && installation.publishIfCurrent {})

    private suspend fun verify(review: EpisodeOrderReview): Boolean {
        if (review.proof !== proof || !current()) return false
        val fresh = cached()
        return retain(fresh != null && proof.matches(fresh) && proof.matches(shown)) && current()
    }

    suspend fun save(review: EpisodeOrderReview, next: OrderBook): Boolean = withContext(Dispatchers.IO) {
        if (!review.permits(next) || !verify(review)) return@withContext false
        retain(store.save(review.book, next, installation::publishIfCurrent, { verify(review) }, ::current))
    }

    suspend fun locate(review: EpisodeOrderReview, link: OrderLink, position: Int): Episode? = withContext(Dispatchers.IO) {
        if (review.stale || !current() || !retain(store.read() == review.book) || !verify(review)) return@withContext null
        review.target(link, position, shown)?.takeIf { current() }
    }

    companion object {
        private val displayName = Regex("""[\p{L}\p{N} ._-]{1,48}""")

        suspend fun open(
            shown: MetaDetail, store: EpisodeOrderStore, installation: AddonManagementSnapshot,
            admitted: () -> Boolean, cached: suspend () -> MetaDetail?,
        ): EpisodeOrderSession? {
            val proof = shown.numbering ?: return null
            if (!admitted() || installation.viewerToken == null || installation.visibilityOwner == null ||
                !installation.publishIfCurrent {} || !proof.matches(shown)) return null
            val addon = installation.addons.singleOrNull { it.presentationKey == proof.source } ?: return null
            if (!addon.supportsSeries(proof.series) || !proof.matches(cached() ?: return null)) return null
            val short = proof.source.take(8)
            // The default add-on name can itself be a configured transport URL.
            val label = addon.name.trim().takeIf { displayName.matches(it) }?.let { "$it · $short" } ?: short
            val book = store.read()
            return EpisodeOrderSession(proof, label, book, shown, store, installation, admitted, cached)
                .takeIf { it.current() }
        }
    }
}
