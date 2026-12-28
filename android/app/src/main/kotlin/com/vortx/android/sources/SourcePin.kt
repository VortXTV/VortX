package com.vortx.android.sources

import android.content.Context
import android.content.SharedPreferences
import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import org.json.JSONObject

/// A user-pinned source preference. The Android port of Apple `app/SourcesShared/SourcePin.swift`.
///
/// Pinning captures a stream's *signature* -- the add-on it came from, its resolution, and the add-on's
/// own bingeGroup id when present -- rather than its exact URL (which changes per episode and again every
/// time a debrid service re-resolves it). That lets one pin keep preferring the same provider + quality
/// for every episode of a show, while the player's invisible auto-failover can still hop OFF a pinned
/// source the moment it goes dead: a pin is a *preference* expressed as a large ranking bonus, never a
/// hard lock. See [StreamRanking.pinBonus].
data class SourcePin(
    /// The source group's add-on name (e.g. "Torrentio"). Used for display and for legacy pins without an installation.
    val addon: String,
    /// Resolution label as [StreamRanking.qualityLabel] prints it: "4K" / "1080p" / "720p" / "Other".
    val quality: String,
    /// Coarse release flavor for the human label only ("Remux" / "BluRay" / "WEB" / ""), not part of the
    /// hard cross-episode match -- matching on addon+quality stays robust when a season mixes flavors.
    val flavor: String,
    /// The add-on's own same-release id, when it sets one. The strongest cross-episode key there is.
    val bingeGroup: String? = null,
    /// Opaque, profile-scoped installation digest. Only pins written before installation binding omit it.
    val installation: String? = null,
) {
    override fun toString(): String = "SourcePin(quality=$quality, bound=${installation != null})"

    /// Human label for the menu row + badge, e.g. "Torrentio · 4K · Remux".
    val label: String
        get() {
            val parts = mutableListOf(addon, quality)
            if (flavor.isNotEmpty()) parts.add(flavor)
            return parts.joinToString(" · ")
        }
}

/// Where a pin applies. [ENTRY] = this one movie or this one show (keyed by the meta id, so every episode
/// of a series shares it); [GLOBAL] = every title (a plain provider preference). Storage values match
/// Apple `SourcePinScope` raw values so a synced/backed-up blob round-trips across platforms.
enum class SourcePinScope(val storageValue: String) {
    ENTRY("entry"),
    GLOBAL("global"),
}

/// A resolved pin plus the scope it came from, handed to the ranker. Scope changes match strictness:
/// [SourcePinScope.GLOBAL] matches the installation. [SourcePinScope.ENTRY] also checks release or resolution.
data class ResolvedPin(val pin: SourcePin, val scope: SourcePinScope, val profile: String)

/// The minimal title context a stream list needs to offer pinning: the meta id (the movie or the show)
/// and whether it is a series, which only changes the menu wording ("this show" vs "this movie").
/// Mirrors Apple `SourcePinContext`.
data class SourcePinContext(val metaId: String, val isSeries: Boolean) {
    val entryNoun: String get() = if (isSeries) "show" else "movie"
}

/// Per-profile store of pinned sources, persisted in [SharedPreferences] and namespaced by the active
/// profile id, the Android port of Apple `SourcePinStore`. Like Apple's store the on-disk key is
/// `stremiox.sourcePins.<profile>` so the blob lines up field-for-field with Apple for a future
/// cross-platform pin sync, and the blob lives in the shared `vortx_settings` file so it rides the same
/// settings-backup blob as [com.vortx.android.model.TrackPreferencesStore].
///
/// Reject delayed actions while the profile picker is open and until the new viewer has loaded.
class SourcePinStore internal constructor(
    private val prefs: SharedPreferences,
    private val activeProfileId: () -> String,
) {
    constructor(context: Context, activeProfileId: () -> String = { DEFAULT_PROFILE }) : this(
        context.applicationContext.getSharedPreferences(PREFS_FILE, Context.MODE_PRIVATE), activeProfileId,
    )

    private fun currentProfile(): String? = loadedProfile?.takeIf {
        it.isNotBlank() && it != DEFAULT_PROFILE && it == activeProfileId()
    }

    private var loadedProfile: String? = null
    private var entryPins: MutableMap<String, SourcePin> = mutableMapOf() // metaId -> pin
    private var globalPin: SourcePin? = null

    init { reload() }

    /// Re-read the active profile's pins. Called once at init and on every profile switch. Mirrors Apple
    /// `SourcePinStore.reload`: a missing / corrupt blob resets to empty rather than throwing.
    fun reload() {
        val profile = activeProfileId()
        loadedProfile = profile
        val raw = if (currentProfile() != null) prefs.getString(preferenceKey(profile), null) else null
        if (raw == null) {
            entryPins = mutableMapOf(); globalPin = null; return
        }
        val decoded = runCatching { decodeBlob(JSONObject(raw)) }.getOrNull()
        if (decoded == null) {
            entryPins = mutableMapOf(); globalPin = null
        } else {
            entryPins = decoded.first.toMutableMap(); globalPin = decoded.second
        }
    }

    fun ensureLoaded() {
        if (loadedProfile != activeProfileId()) reload()
    }

    private fun persist() {
        val profile = currentProfile() ?: return
        prefs.edit().putString(preferenceKey(profile), encodeBlob(entryPins, globalPin).toString()).apply()
        StreamRanking.invalidateCaches() // a pin changes rank order; memoized scores must be dropped
    }

    // ---- Mutations ----

    fun pin(stream: StreamSource, group: StreamGroup, scope: SourcePinScope, context: SourcePinContext) {
        val profile = currentProfile() ?: return
        if (group.streams.none { it === stream }) return
        val installation = group.pinOrigin?.token(profile) ?: return
        val p = SourcePin(
            addon = group.addon,
            quality = StreamRanking.qualityLabel(stream),
            flavor = StreamRanking.releaseFlavor(stream),
            bingeGroup = stream.bingeGroup,
            installation = installation,
        )
        when (scope) {
            SourcePinScope.ENTRY -> entryPins[context.metaId] = p
            SourcePinScope.GLOBAL -> globalPin = p
        }
        persist()
    }

    fun unpin(scope: SourcePinScope, context: SourcePinContext) {
        if (currentProfile() == null) return
        when (scope) {
            SourcePinScope.ENTRY -> entryPins.remove(context.metaId)
            SourcePinScope.GLOBAL -> globalPin = null
        }
        persist()
    }

    fun clearAll() {
        if (currentProfile() == null) return
        if (entryPins.isEmpty() && globalPin == null) return
        entryPins = mutableMapOf(); globalPin = null; persist()
    }

    val pinnedCount: Int get() = if (currentProfile() == null) 0 else entryPins.size + (if (globalPin == null) 0 else 1)

    // ---- Resolution + matching ----

    /// The pin that applies to a title, most-specific first: an [SourcePinScope.ENTRY] pin for this meta id
    /// wins over the [SourcePinScope.GLOBAL] one. Null when nothing is pinned for this context. Mirrors
    /// Apple `effectivePin`.
    fun effectivePin(context: SourcePinContext?): ResolvedPin? {
        val profile = currentProfile() ?: return null
        if (context != null) entryPins[context.metaId]?.let { return ResolvedPin(it, SourcePinScope.ENTRY, profile) }
        globalPin?.let { return ResolvedPin(it, SourcePinScope.GLOBAL, profile) }
        return null
    }

    fun entryPin(context: SourcePinContext): SourcePin? = currentProfile()?.let { entryPins[context.metaId] }

    /// The provider-wide pin, when one is set. Mirrors Apple's public `global` property: the pin menu
    /// reads it to decide whether to offer "Unpin everywhere".
    val global: SourcePin? get() = currentProfile()?.let { globalPin }

    companion object {
        const val PREFS_FILE = "vortx_settings"
        const val DEFAULT_PROFILE = "default"
        internal const val PREFS_KEY_PREFIX = "stremiox.sourcePins."

        internal fun preferenceKey(profile: String): String = "$PREFS_KEY_PREFIX$profile"

        // The installed snapshot establishes ambiguity. Visible rows determine whether a fresh pin is possible.
        internal fun repinAction(pin: ResolvedPin?, groups: List<StreamGroup>, entryNoun: String): String? {
            if (pin == null || pin.pin.installation != null) return null
            val offered = groups.any { group ->
                group.pinOrigin?.hasLegacyCollision(pin) == true && group.streams.any { it.archive == null }
            }
            if (!offered) return null
            return if (pin.scope == SourcePinScope.ENTRY) "Pin for this $entryNoun" else "Pin everywhere"
        }

        /// Both ranking and the row badge require the same group provenance.
        fun matches(stream: StreamSource, origin: SourcePinOrigin?, pin: ResolvedPin): Boolean {
            if (stream.archive != null) return false
            if (origin?.matches(pin) != true) return false
            if (pin.scope == SourcePinScope.GLOBAL) return true
            val bingeGroup = pin.pin.bingeGroup
            if (!bingeGroup.isNullOrEmpty()) return stream.bingeGroup == bingeGroup
            return StreamRanking.qualityLabel(stream) == pin.pin.quality
        }

        // ---- JSON blob (hand-rolled with org.json; no kotlinx.serialization) ----
        // Shape mirrors Apple's Codable `Blob { entry: [String: SourcePin], global: SourcePin? }`.

        private fun encodeBlob(entry: Map<String, SourcePin>, global: SourcePin?): JSONObject {
            val obj = JSONObject()
            val entryObj = JSONObject()
            for ((metaId, pin) in entry) entryObj.put(metaId, pinToJson(pin))
            obj.put("entry", entryObj)
            if (global != null) obj.put("global", pinToJson(global))
            return obj
        }

        private fun decodeBlob(obj: JSONObject): Pair<Map<String, SourcePin>, SourcePin?> {
            val entry = mutableMapOf<String, SourcePin>()
            obj.optJSONObject("entry")?.let { entryObj ->
                val keys = entryObj.keys()
                while (keys.hasNext()) {
                    val metaId = keys.next()
                    entryObj.optJSONObject(metaId)?.let { entry[metaId] = pinFromJson(it) }
                }
            }
            val global = obj.optJSONObject("global")?.let { pinFromJson(it) }
            return entry to global
        }

        private fun pinToJson(p: SourcePin): JSONObject = JSONObject().apply {
            put("addon", p.addon)
            put("quality", p.quality)
            put("flavor", p.flavor)
            p.bingeGroup?.let { put("bingeGroup", it) }
            p.installation?.let { put("installation", it) }
        }

        private fun pinFromJson(o: JSONObject): SourcePin = SourcePin(
            addon = o.optString("addon", ""),
            quality = o.optString("quality", ""),
            flavor = o.optString("flavor", ""),
            bingeGroup = o.opt("bingeGroup") as? String,
            // A malformed new pin is never a legacy pin.
            installation = if (o.has("installation")) (o.opt("installation") as? String).orEmpty() else null,
        )
    }
}
