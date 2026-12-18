package com.vortx.android.engine

import com.vortx.android.sources.SHARED_PATTERN_FIELD
import com.vortx.android.backup.SettingsBackup
import com.vortx.android.library.NativeWatchlistCodec
import com.vortx.android.library.WatchlistEntry
import java.math.BigDecimal
import java.util.UUID
import java.util.Locale
import org.json.JSONArray
import org.json.JSONObject

/** Shared Apple/Android schema 1. Kernel authority and credential storage are deliberately separate. */
internal object NativeHostPreferences {
    const val MAX_CLOCK = 9_007_199_254_740_991L
    private val profileUUID = Regex("[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")
    /** UUID case is spelling, not authority. Shortened UUID/legacy identities stay byte-exact. */
    internal fun canonicalProfileID(id: String): String = if (profileUUID.matches(id)) id.uppercase(Locale.ROOT) else id

    /** Immutable event maps use this unique index without changing source/fingerprint material. */
    internal fun profileKeyIndex(groups: JSONObject): Map<String, String> = linkedMapOf<String, String>().also { index ->
        for (raw in groups.keys()) {
            require(raw.isNotBlank() && '\u0000' !in raw)
            require(index.put(canonicalProfileID(raw), raw) == null) { "Duplicate canonical host profile identity" }
        }
    }

    private fun canonicalGroups(groups: JSONObject): JSONObject {
        val index = profileKeyIndex(groups)
        val copied = JSONObject(groups.toString())
        return JSONObject().also { normalized -> index.forEach { (id, raw) -> normalized.put(id, copied.get(raw)) } }
    }
    private val nativeFields = setOf("id", "name", "isOwner", "pin", "isKids", "familyEdit", "accentID", "oled", "textScale",
        "disabledAddons", "usesOwnAccount", "account", "addons", "settings", "parental", "rev", "updatedAt", "deleted")
    // Dedicated raw import records never become profile DTO attributes or generic DTO edits.
    private const val rawImportPrefix = "xperience.import."
    private const val playbackDecimals = "subSizeScale maxFileSizeGB"
    private const val playbackIntegers = "maxResolution minResolution titleMatchThreshold"
    private const val discoveryIntegerArrays = "selectedProviders providerOrder"
    internal enum class NumericValueKind { SCALAR, INTEGER_ARRAY }

    /** The raw carrier reuses this schema ownership, never infers semantics for future values. */
    internal fun numericValueKind(profile: Boolean, field: String, path: List<String>): NumericValueKind? {
        if (profile && com.vortx.android.foryou.ForYouEditFields.numeric(field, path)) return NumericValueKind.SCALAR
        if (!profile && path.isEmpty()) return when (SettingsBackup.SYNCABLE_SETTING_TYPES[field]) {
            SettingsBackup.SettingType.INT, SettingsBackup.SettingType.FLOAT -> NumericValueKind.SCALAR
            else -> null
        }
        if (profile && path.size == 1) {
            // validateFields delegates this exact, closed entry shape to NativeWatchlistCodec;
            // addedAt is its existing sole numeric value member, not a future-field inference.
            if (field.startsWith(NativeWatchlistCodec.PREFIX) && path.single() == "addedAt")
                return NumericValueKind.SCALAR
            if (field == "playback" && path.single() in (playbackDecimals + " " + playbackIntegers).split(' '))
                return NumericValueKind.SCALAR
            if (field == "discovery" && path.single() in discoveryIntegerArrays.split(' '))
                return NumericValueKind.INTEGER_ARRAY
        }
        return null
    }
    /** Deliberate per-record removal only; absence and unsupported playlist/future records do
     * not acquire deletion meaning. Callers still hold their original observed-field authority. */
    internal fun explicitRecordTombstone(field: String, before: JSONObject): Boolean = when {
        com.vortx.android.foryou.ForYouSync.isCollectionField(field) ->
            com.vortx.android.foryou.SmartCollection.fromJson(before)?.field == field
        field.startsWith(NativeWatchlistCodec.PREFIX) -> runCatching { NativeWatchlistCodec.validate(field, before) }.isSuccess
        else -> false
    }
    private val forbiddenGlobals = setOf("activeprofileid", "activeid", "profiles", "roster", "nativesync", "nativehostpreferences",
        "account", "scope", "ownerprofileid", "stremiox.profiles", "stremiox.profiles.modified", "stremiox.activeprofileid", "stremiox.profiles.active",
        "stremiox.theme.accent", "stremiox.theme.oled", "stremiox.theme.textscale")
    private val forbiddenFields = nativeFields.map(String::lowercase).toSet() + forbiddenGlobals
    private fun authority(field: String): Boolean = field.lowercase().let { it in forbiddenFields ||
        it.startsWith("stremiox.profiles") || it.startsWith("vortx.sync.") || it.startsWith("vortx.native.") }

    fun empty(scope: VortxAccountScope) = JSONObject().put("schemaVersion", 1).put("scope", scope.accountID)
        .put("ownerProfileId", scope.ownerProfileID).put("profiles", JSONObject()).put("globals", JSONObject().put("fields", JSONObject()))

    fun local(scope: VortxAccountScope, stored: JSONObject? = null): JSONObject {
        val value = stored?.let { JSONObject(it.toString()) } ?: JSONObject().put("actor", UUID.randomUUID().toString())
            .put("counter", 0).put("document", empty(scope)).put("pending", false)
        actor(value.getString("actor")); clock(value.get("counter")); require(value.get("pending") is Boolean)
        validate(scope, value.getJSONObject("document"))
        val document = value.getJSONObject("document")
        document.put("profiles", canonicalGroups(document.getJSONObject("profiles")))
        require(value.getLong("counter") >= maximum(value.getJSONObject("document"))) { "Host preference clock regressed" }
        return value
    }

    fun validate(scope: VortxAccountScope, document: JSONObject) {
        require(document.keys().asSequence().toSet() == setOf("schemaVersion", "scope", "ownerProfileId", "profiles", "globals"))
        require(document.get("schemaVersion") is Number && clock(document.get("schemaVersion")) == 1L)
        require(document.getString("scope") == scope.accountID && document.getString("ownerProfileId") == scope.ownerProfileID)
        NativeHostDocument.requireCredentialFree(document)
        val profiles = document.getJSONObject("profiles")
        profileKeyIndex(profiles) // Equal-valued aliases are still ambiguous and must fail closed.
        for (id in profiles.keys()) {
            require(id.isNotBlank() && '\u0000' !in id)
            val bucket = profiles.getJSONObject(id)
            require(bucket.keys().asSequence().toSet() == setOf("fields"))
            validateFields(bucket.getJSONObject("fields"), true)
        }
        val globals = document.getJSONObject("globals")
        require(globals.keys().asSequence().toSet() == setOf("fields"))
        validateFields(globals.getJSONObject("fields"), false)
    }
    private fun validateFields(fields: JSONObject, profile: Boolean) {
        for (field in fields.keys()) {
            val watchlist = field.startsWith(NativeWatchlistCodec.PREFIX)
            val playlist = field.startsWith(NativePlaylist.PREFIX)
            require(field.isNotBlank() && field.length <= (if (watchlist) NativeWatchlistCodec.MAX_FIELD_LENGTH else 512))
            require(!watchlist || profile) { "Watchlist is profile-scoped" }
            require(!authority(field)) { "Host field conflicts with native authority" }
            val entry = fields.getJSONObject(field)
            require(entry.keys().asSequence().toSet() == setOf("clock", "actor", "value"))
            clock(entry.get("clock")); actor(entry.getString("actor"))
            val value = entry.get("value")
            if (playlist) NativePlaylist.validateEnvelope(field, value, global = !profile)
            if (watchlist) NativeWatchlistCodec.validate(field, value)
            if (field.startsWith(com.vortx.android.foryou.ForYouSync.PREFIX)) {
                require(profile) { "For You is profile-scoped" }
                com.vortx.android.foryou.ForYouSync.validate(field, value)
            }
            if (value == JSONObject.NULL) continue
            if (profile) when (field) {
                "avatar", "email" -> require(value is String) { "Invalid host string preference" }
                "playback", "discovery", "addonPreferences" -> {
                    require(value is JSONObject) { "Invalid host object preference" }
                    validateProfileObject(field, value)
                }
            } else validateGlobal(field, value)
        }
    }
    private fun stringArray(value: Any) {
        require(value is JSONArray && (0 until value.length()).all { value.get(it) is String })
    }
    private fun integer(value: Any) { require(value is Number); BigDecimal(value.toString()).intValueExact() }
    private fun decimal(value: Any) { require(value is Number && value.toDouble().isFinite()) }
    private fun validateGlobal(field: String, value: Any) {
        if (field == "vortx.quickViewEnabled") require(value is Boolean)
        when (SettingsBackup.SYNCABLE_SETTING_TYPES[field]) {
            SettingsBackup.SettingType.BOOL -> require(value is Boolean)
            SettingsBackup.SettingType.STRING -> require(value is String)
            SettingsBackup.SettingType.INT -> integer(value)
            SettingsBackup.SettingType.FLOAT -> { decimal(value); require((value as Number).toFloat().isFinite()) }
            SettingsBackup.SettingType.STRING_SET, SettingsBackup.SettingType.JSON_STRING_ARRAY -> stringArray(value)
            null -> Unit // Unknown noncredential values are retained, not applied by this client.
        }
    }
    private fun validateProfileObject(field: String, value: JSONObject) {
        fun fields(names: String, check: (Any) -> Unit) = names.split(' ').forEach { key ->
            if (value.has(key) && !value.isNull(key)) check(value.get(key))
        }
        fun strings(names: String) = fields(names) { require(it is String) }
        fun bools(names: String) = fields(names) { require(it is Boolean) }
        when (field) {
            "playback" -> {
                strings("audioLang subtitleLang forcedPolicy subFont subSize subColor subBackground subBrightness safetyMode excludeKeywords includeKeywords preferKeywords avoidBehavior")
                bools("useAddonOrder instantOnly hideDeadTorrents hdrOnly excludeAV1 keywordsAreRegex hideUnknownResolution preferredAudioOnly autoPickBest")
                fields(playbackDecimals, ::decimal)
                fields(playbackIntegers, ::integer)
                fields("sourceTypeOrder", ::stringArray)
            }
            "discovery" -> {
                strings("regionOverride filtersData continueWatchingSource continueWatchingWindow")
                bools("regionOverrideCaptured filtersCaptured tabVisibilityCaptured hideLiveTab hideDiscoverTab hideLibraryTab hideSearchTab showCollectionsHome showCollectionsDiscover")
                fields("hiddenCatalogs catalogOrder hiddenHubCategories", ::stringArray)
                fields(discoveryIntegerArrays) { array ->
                    require(array is JSONArray); (0 until array.length()).forEach { integer(array.get(it)) }
                }
            }
            "addonPreferences" -> {
                fields("disabledAddonURLsOverride", ::stringArray)
                fields("rankingOverride") { rank ->
                    require(rank is JSONObject)
                    if (rank.has("addonOrder") && !rank.isNull("addonOrder")) stringArray(rank.get("addonOrder"))
                    if (rank.has("sourceTypeOrder") && !rank.isNull("sourceTypeOrder")) stringArray(rank.get("sourceTypeOrder"))
                    if (rank.has("useAddonOrder") && !rank.isNull("useAddonOrder")) require(rank.get("useAddonOrder") is Boolean)
                }
            }
        }
    }
    fun validateProjectedProfiles(profiles: JSONObject) {
        profileKeyIndex(profiles)
        for (id in profiles.keys()) {
            if (id == "modifiedSeconds") continue
            val profile = profiles.getJSONObject(id)
            for (field in listOf("avatar", "email")) if (profile.has(field) && !profile.isNull(field)) require(profile.get(field) is String)
            for (field in listOf("playback", "discovery", "addonPreferences")) {
                if (profile.has(field) && !profile.isNull(field)) validateProfileObject(field, profile.getJSONObject(field))
            }
        }
    }
    private fun clock(value: Any): Long {
        require(value is Number)
        return BigDecimal(value.toString()).longValueExact().also { require(it in 0..MAX_CLOCK) }
    }
    private fun actor(value: String) { require(UUID.fromString(value).toString() == value) { "Invalid host actor" } }
    private fun allFields(document: JSONObject): List<JSONObject> = listOf(document.getJSONObject("globals").getJSONObject("fields")) +
        document.getJSONObject("profiles").let { profiles -> profiles.keys().asSequence().map { profiles.getJSONObject(it).getJSONObject("fields") }.toList() }
    private fun maximum(document: JSONObject) = allFields(document).flatMap { fields -> fields.keys().asSequence().map { fields.getJSONObject(it).getLong("clock") }.toList() }.maxOrNull() ?: 0L

    fun merge(scope: VortxAccountScope, local: JSONObject, incoming: JSONObject?): JSONObject {
        val result = local(scope, local)
        if (incoming == null) return result
        validate(scope, incoming)
        val destination = result.getJSONObject("document")
        fun mergeFields(target: JSONObject, source: JSONObject, profile: Boolean) {
            for (field in source.keys()) {
                val next = source.getJSONObject(field); val old = target.optJSONObject(field)
                val comparison = if (old == null) 1 else compareValuesBy(next, old, { it.getLong("clock") }, { it.getString("actor") })
                if (comparison == 0) {
                    val previous = old!!.get("value"); val candidate = next.get("value")
                    val same = if (profile && field.startsWith(NativeWatchlistCodec.PREFIX) &&
                        previous is JSONObject && candidate is JSONObject) {
                        equalWatchlistEventValue(previous, candidate) { key -> equal(previous.get(key), candidate.get(key)) }
                    } else equal(previous, candidate)
                    require(same) { "Conflicting host preference event" }
                }
                if (comparison > 0) target.put(field, JSONObject(next.toString()))
            }
        }
        mergeFields(destination.getJSONObject("globals").getJSONObject("fields"), incoming.getJSONObject("globals").getJSONObject("fields"), profile = false)
        val profiles = destination.getJSONObject("profiles")
        val remoteProfiles = canonicalGroups(incoming.getJSONObject("profiles"))
        for (id in remoteProfiles.keys()) {
            val target = profiles.optJSONObject(id) ?: JSONObject().put("fields", JSONObject()).also { profiles.put(id, it) }
            mergeFields(target.getJSONObject("fields"), remoteProfiles.getJSONObject(id).getJSONObject("fields"), profile = true)
        }
        result.put("counter", maxOf(result.getLong("counter"), maximum(destination)))
        return result
    }

    fun recordProfiles(scope: VortxAccountScope, local: JSONObject, before: JSONObject, after: JSONObject): JSONObject {
        val result = local(scope, local)
        val profiles = result.getJSONObject("document").getJSONObject("profiles")
        val oldProfiles = canonicalGroups(before)
        val nextProfiles = canonicalGroups(after)
        for (id in nextProfiles.keys().asSequence().filter { it != "modifiedSeconds" }.sorted()) {
            val old = oldProfiles.optJSONObject(id) ?: JSONObject(); val next = nextProfiles.getJSONObject(id)
            for (field in (old.keys().asSequence().toSet() + next.keys().asSequence().toSet()).sorted()) {
                if (field in nativeFields || field == SHARED_PATTERN_FIELD || field.startsWith(NativeWatchlistCodec.PREFIX) ||
                    field.startsWith(NativePlaylist.PREFIX) || field.startsWith(rawImportPrefix) || equal(old.opt(field), next.opt(field))) continue
                val bucket = profiles.optJSONObject(id) ?: JSONObject().put("fields", JSONObject()).also { profiles.put(id, it) }
                record(result, bucket.getJSONObject("fields"), field, next.opt(field))
            }
        }
        validate(scope, result.getJSONObject("document"))
        return result
    }
    fun recordGlobals(scope: VortxAccountScope, local: JSONObject, changes: JSONObject): JSONObject {
        val result = local(scope, local)
        val fields = result.getJSONObject("document").getJSONObject("globals").getJSONObject("fields")
        for (field in changes.keys().asSequence().sorted()) {
            if (fields.has(field) && equal(fields.getJSONObject(field).get("value"), changes.get(field))) continue
            record(result, fields, field, changes.get(field))
        }
        validate(scope, result.getJSONObject("document"))
        return result
    }
    fun recordProfileFields(scope: VortxAccountScope, local: JSONObject, profileID: String, changes: JSONObject): JSONObject {
        require(changes.keys().asSequence().none { it.startsWith(rawImportPrefix) }) {
            "Xperience imports require a captured raw domain operation"
        }
        val result = local(scope, local)
        val profiles = result.getJSONObject("document").getJSONObject("profiles")
        val id = canonicalProfileID(profileID)
        val bucket = profiles.optJSONObject(id) ?: JSONObject().put("fields", JSONObject()).also { profiles.put(id, it) }
        val fields = bucket.getJSONObject("fields")
        for (field in changes.keys().asSequence().sorted()) {
            if (fields.has(field) && equal(fields.getJSONObject(field).get("value"), changes.get(field))) continue
            record(result, fields, field, changes.get(field))
        }
        validate(scope, result.getJSONObject("document"))
        return result
    }
    fun seedWatchlists(scope: VortxAccountScope, local: JSONObject, baseline: Map<String, List<WatchlistEntry>>): JSONObject {
        val result = local(scope, local)
        val profiles = result.getJSONObject("document").getJSONObject("profiles")
        val ids = mutableSetOf<String>()
        baseline.keys.forEach { require(ids.add(canonicalProfileID(it))) { "Duplicate canonical Watchlist profile identity" } }
        for ((raw, items) in baseline) {
            val id = canonicalProfileID(raw)
            val fields = (profiles.optJSONObject(id) ?: JSONObject().put("fields", JSONObject()).also { profiles.put(id, it) }).getJSONObject("fields")
            for (item in items) {
                val field = NativeWatchlistCodec.field(item.id, item.type)
                if (fields.has(field)) continue // A remote tombstone or a native edit always wins admission.
                fields.put(field, JSONObject().put("clock", 0).put("actor", NativeWatchlistCodec.baselineActor(id, item))
                    .put("value", NativeWatchlistCodec.value(item)))
                result.put("pending", true)
            }
        }
        validate(scope, result.getJSONObject("document"))
        return result
    }
    private fun record(local: JSONObject, fields: JSONObject, field: String, value: Any?) {
        val clock = local.getLong("counter")
        require(clock < MAX_CLOCK) { "Host preference clock exhausted" }
        local.put("counter", clock + 1).put("pending", true)
        fields.put(field, JSONObject().put("clock", clock + 1).put("actor", local.getString("actor")).put("value", value ?: JSONObject.NULL))
    }
    fun projectProfiles(local: JSONObject, base: JSONObject, roster: JSONObject): JSONObject {
        val result = canonicalGroups(base)
        // Remove obsolete DTO copies from older sessions as well as suppressing new projection.
        result.keys().asSequence().filter { it != "modifiedSeconds" }.toList().forEach { id ->
            result.optJSONObject(id)?.let { profile -> profile.keys().asSequence()
                .filter { it == SHARED_PATTERN_FIELD || it.startsWith(rawImportPrefix) }.toList().forEach(profile::remove) }
        }
        val profiles = canonicalGroups(local.getJSONObject("document").getJSONObject("profiles"))
        val nativeRoster = canonicalGroups(roster)
        for (id in profiles.keys()) {
            require(nativeRoster.has(id)) { "Host preference profile is not in native roster" }
            if (nativeRoster.getJSONObject(id).getBoolean("deleted")) continue
            val fields = profiles.getJSONObject(id).getJSONObject("fields")
            // Dedicated per-item ledgers never become generic profile DTO attributes, and a
            // ledger-only bucket never materializes a DTO stub: its first register is not a
            // profile preference change and must not invalidate the native owner.
            val projectable = fields.keys().asSequence().filterNot { field ->
                field == SHARED_PATTERN_FIELD || field.startsWith(NativeWatchlistCodec.PREFIX) || field.startsWith(NativePlaylist.PREFIX) ||
                    field.startsWith(rawImportPrefix)
            }.toList()
            if (projectable.isEmpty()) continue
            val target = result.optJSONObject(id) ?: JSONObject().put("id", id).put("name", nativeRoster.getJSONObject(id).getString("name"))
            for (field in projectable) {
                val value = fields.getJSONObject(field).get("value")
                if (value == JSONObject.NULL) target.remove(field) else target.put(field, value)
            }
            result.put(id, target)
        }
        return result
    }
    /** Only Watchlist epoch seconds use the codec's binary64 representation for an admitted
     * same-clock, same-actor event. The caller's policy still compares every sibling. */
    internal fun equalWatchlistEventValue(first: JSONObject, second: JSONObject, equalSibling: (String) -> Boolean): Boolean {
        val keys = first.keys().asSequence().toSet()
        if (keys != second.keys().asSequence().toSet()) return false
        val a = first.opt("addedAt") as? Number ?: return false
        val b = second.opt("addedAt") as? Number ?: return false
        return a.toDouble() == b.toDouble() && keys.all { it == "addedAt" || equalSibling(it) }
    }

    fun equal(a: Any?, b: Any?): Boolean = when {
        (a == null || a == JSONObject.NULL) && (b == null || b == JSONObject.NULL) -> true
        a is JSONObject && b is JSONObject -> a.keys().asSequence().toSet().let { keys -> keys == b.keys().asSequence().toSet() && keys.all { equal(a.get(it), b.get(it)) } }
        a is JSONArray && b is JSONArray -> a.length() == b.length() && (0 until a.length()).all { equal(a.get(it), b.get(it)) }
        a is Number && b is Number -> BigDecimal(a.toString()).compareTo(BigDecimal(b.toString())) == 0
        else -> a == b
    }
}
