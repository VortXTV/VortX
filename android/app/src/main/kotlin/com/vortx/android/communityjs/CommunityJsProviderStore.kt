package com.vortx.android.communityjs

import android.content.Context
import android.content.SharedPreferences
import androidx.security.crypto.EncryptedSharedPreferences
import androidx.security.crypto.MasterKey
import com.vortx.android.config.RemoteConfig
import com.vortx.android.config.RemoteConfigDefaults
import com.vortx.android.engine.OHJson
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.profile.LastStreamStore
import com.vortx.android.profile.ProfileStore
import java.io.IOException
import java.security.MessageDigest
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.job
import kotlinx.coroutines.withContext
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import org.json.JSONArray
import org.json.JSONObject

/**
 * The installed state for user-supplied community JavaScript providers.
 *
 * This store intentionally persists no app credential and ships no provider list. Provider source is
 * encrypted at rest because it is executable input, while manifest URLs and enablement state are held in
 * the same encrypted record. A failure to open the keystore fails closed: no provider is considered enabled.
 */
class CommunityJsProviderStore internal constructor(
    openPreferences: () -> SharedPreferences,
    private val fetchText: (String) -> String?,
    private val rolloutEnabled: () -> Boolean,
    private val currentOwner: () -> Owner?,
    openRecovery: () -> SharedPreferences = openPreferences,
) {
    internal data class Owner(val account: String, val profile: String, val lifetime: Any, val access: Any) {
        // The encrypted preference key is stable across launches. A stale job also needs both live tokens.
        fun key(field: String) = "$field:${account.length}:$account:$profile"
    }

    internal data class Admission(val owner: Owner, val revision: Long)
    private class Install(val owner: Owner, val manifest: String, val rollout: Boolean)
    private class Edit(val owner: Owner, val revision: Long, val approval: Job?)

    constructor(context: Context) : this(
        openPreferences = { securePreferences(context.applicationContext) },
        fetchText = ::download,
        rolloutEnabled = { RemoteConfig.isFeatureOn(FEATURE_KEY, RemoteConfigDefaults.FEATURE_COMMUNITY_JS_PLUGINS) },
        currentOwner = ::activeOwner,
        openRecovery = { context.applicationContext.getSharedPreferences(RECOVERY_FILE, Context.MODE_PRIVATE) },
    )

    data class Provider(
        val id: String,
        val name: String,
        val supportedTypes: Set<String>,
        val code: String,
        val enabled: Boolean,
        // Older encrypted records do not establish which script endpoint was reviewed.
        internal val endpointDigest: String? = null,
    ) {
        fun supports(mediaType: String): Boolean = mediaType.lowercase() in supportedTypes
    }

    data class InstallResult(val installed: Int, val message: String, val failed: Boolean, internal val revision: Long? = null)

    private val prefs by lazy(openPreferences)
    // Independent of the encrypted provider file. Only an opaque viewer digest and a denial live here.
    private val recovery by lazy(openRecovery)

    // A click already queued by a settings screen belongs to the viewer who opened that screen.
    internal fun forSettings(): CommunityJsProviderStore {
        val expected = currentOwner()
        return CommunityJsProviderStore({ prefs }, fetchText, rolloutEnabled,
            { expected?.takeIf { currentOwner() == it } }, { recovery })
    }

    internal val canManage: Boolean get() = currentOwner() != null

    /** Discovery is manual. Running code additionally needs both the rollout and this viewer's opt-in. */
    val featureEnabled: Boolean get() = userEnabled && rolloutEnabled()

    var userEnabled: Boolean
        get() = currentOwner()?.let { !editing(it) && optedIn(it) } == true
        set(value) = synchronized(lock) { setAllowed(currentOwner() ?: return, value, null) }

    private fun setAllowed(owner: Owner, value: Boolean, edit: Edit?) {
        if (value && needsRemoval(owner)) return
        save(owner, edit = edit) { prefs.edit().putBoolean(owner.key(KEY_ENABLED), value).commit() }
    }

    private fun disabledIds(owner: Owner) = runCatching {
        prefs.getStringSet(owner.key(KEY_DISABLED), emptySet())?.toSet()
    }.getOrNull()

    private fun optedIn(owner: Owner) = !needsRemoval(owner) &&
        runCatching { prefs.getBoolean(owner.key(KEY_ENABLED), false) }.getOrDefault(false)

    // Empty means a new installation. An unreadable origin, or saved scripts without their origin,
    // cannot be treated as a fresh installation under the previous profile preference.
    private fun manifest(owner: Owner): String? = runCatching {
        val key = owner.key(KEY_MANIFEST)
        val raw = prefs.getString(key, null)
        when {
            raw != null -> raw.takeIf { it.isNotBlank() }
            prefs.contains(key) || prefs.contains(owner.key(KEY_PROVIDERS)) -> null
            else -> ""
        }
    }.getOrNull()

    private fun marker(owner: Owner) = sha256(owner.key(KEY_ENABLED).toByteArray())
    private fun pendingWithdrawal(owner: Owner) = runCatching { recovery.contains(marker(owner)) }.getOrNull()
    private fun isInterrupted(owner: Owner) =
        owner.key(KEY_ENABLED) in interrupted || pendingWithdrawal(owner) != false

    private fun needsRemoval(owner: Owner) = isInterrupted(owner) || manifest(owner) == null
    internal val needsRemoval: Boolean get() = currentOwner()?.let(::needsRemoval) == true
    val manifestUrl: String get() = currentOwner()?.let(::manifest).orEmpty()

    internal val changes: StateFlow<Long> get() = revisions

    internal fun admission(): Admission? {
        val revision = revisions.value
        val owner = currentOwner() ?: return null
        return Admission(owner, grantRevision).takeIf {
            rolloutEnabled() && !editing(owner) && !isInterrupted(owner) && settingsRevision == revision
        }
    }

    internal fun current(admission: Admission): Boolean =
        currentOwner() == admission.owner && rolloutEnabled() && grantRevision == admission.revision

    internal fun providers(admission: Admission): List<Provider> {
        if (!current(admission) || !optedIn(admission.owner)) return emptyList()
        val enabled = decodeProviders(admission.owner).filter { it.enabled }
        return if (current(admission)) enabled else emptyList()
    }

    fun providers(): List<Provider> = admission()?.let { providers(it) }.orEmpty()

    fun installedProviders(): List<Provider> {
        val owner = currentOwner() ?: return emptyList()
        return decodeProviders(owner).takeIf { currentOwner() == owner }.orEmpty()
    }

    internal fun managementStatus(installed: List<Provider>): String = when {
        !canManage -> "Select an adult profile to manage providers."
        currentOwner()?.let { it.key(KEY_ENABLED) in interrupted } == true ->
            "Storage could not confirm the change. Providers are off for this session. Retry removal before closing the app."
        needsRemoval -> "Providers are blocked until the manifest is removed. Retry removal to reset storage."
        manifestUrl.isEmpty() -> "No manifest installed. Installing only downloads files."
        installed.isEmpty() -> "No scripts are available. Refresh the manifest or remove it."
        !userEnabled -> "Off for this profile. Installed providers cannot run."
        !rolloutEnabled() -> "Your choice is saved. Provider execution is currently unavailable."
        installed.none { it.enabled } -> "No providers are selected. Choose one below."
        else -> "Only selected providers can run on this profile."
    }

    internal fun installLabel(rawUrl: String, saved: String = manifestUrl): String {
        return when {
            saved.isEmpty() -> "Install"
            CommunityJsUrlPolicy.manifestUrl(rawUrl) == saved -> "Refresh"
            else -> "Replace"
        }
    }

    internal fun hasMissingExclusions(installed: List<Provider>): Boolean {
        val owner = currentOwner() ?: return false
        return disabledIds(owner)?.any { id -> installed.none { it.id == id } } == true
    }

    private fun editing(owner: Owner) = queued?.owner?.key(KEY_ENABLED) == owner.key(KEY_ENABLED)

    internal fun canEdit(revision: Long) = currentOwner() != null && queued == null &&
        revision == revisions.value && revision == settingsRevision

    // The settings caller enters undispatched. Retire grants before waiting for IO or a writer.
    // Withdrawals belong to the confirmed owner at the tap. Approvals also need the same live page
    // and access at commit. No preference read or storage lock belongs inside the publication gate.
    internal suspend fun edit(revision: Long, enabled: Boolean?, provider: String? = null) {
        val job = currentCoroutineContext().job
        job.ensureActive()
        val edit = synchronized(publication) {
            if (!canEdit(revision)) return
            val owner = currentOwner() ?: return
            Edit(owner, revision + 1, job.takeIf { enabled == true }).also {
                queued = it
                revoke()
            }
        }
        try {
            withContext(NonCancellable + Dispatchers.IO) {
                synchronized(lock) {
                    if (!valid(edit)) return@synchronized
                    when {
                        enabled == null -> clear(edit.owner, edit)
                        provider == null -> setAllowed(edit.owner, enabled, edit)
                        else -> setProviderEnabled(edit.owner, provider, enabled, edit)
                    }
                }
            }
        } finally {
            synchronized(publication) {
                settingsRevision++
                queued = null
                revisions.value = settingsRevision
            }
        }
    }

    private fun valid(edit: Edit) = edit.approval == null || (edit.approval.isActive &&
        edit.revision == settingsRevision && currentOwner() == edit.owner)

    suspend fun install(rawUrl: String): InstallResult = update(rawUrl)
    internal suspend fun install(rawUrl: String, revision: Long): InstallResult = update(rawUrl, revision)
    suspend fun refresh(): InstallResult = update(null)

    // Settings and the detail screen have different store objects sharing one encrypted file. Reserve
    // before dispatch, then recheck immediately before every fetch and each atomic preference swap.
    private suspend fun update(rawUrl: String?, revision: Long? = null): InstallResult {
        currentCoroutineContext().ensureActive()
        val request = synchronized(lock) {
            if (revision != null && revision != settingsRevision) return superseded
            val owner = currentOwner() ?: return superseded
            if (needsRemoval(owner)) return storageUnavailable.copy(revision = revision)
            val url = CommunityJsUrlPolicy.manifestUrl(rawUrl ?: manifest(owner).orEmpty())
                ?: return InstallResult(0, "Enter an HTTPS manifest URL.", failed = true, revision = revision)
            synchronized(publication) {
                if (queued != null || (revision != null && !canEdit(revision))) return superseded
                Install(owner, url, rolloutEnabled()).also { pending = it }
            }
        }
        try {
            val result = withContext(Dispatchers.IO) { downloadProviders(request) }
            return synchronized(publication) {
                if (pending !== request || currentOwner() != request.owner || rolloutEnabled() != request.rollout) superseded
                else result.copy(revision = settingsRevision)
            }
        } finally {
            synchronized(lock) { if (pending === request) pending = null }
        }
    }

    private suspend fun downloadProviders(request: Install): InstallResult {
        val context = currentCoroutineContext()
        fun current(): Boolean {
            context.ensureActive()
            return pending === request && currentOwner() == request.owner && rolloutEnabled() == request.rollout
        }
        fun read(url: String) = try { fetchText(url) } catch (_: IOException) { null }
        if (!current()) return superseded
        val text = read(request.manifest) ?: return InstallResult(0, "Could not fetch the manifest.", true)
        if (!current()) return superseded
        val entries = runCatching {
            OHJson.Obj(text.toByteArray()) // Reject repeated permission fields before org.json projects them.
            JSONObject(text).getJSONArray("scrapers")
        }.getOrNull()
            ?: return InstallResult(0, "The manifest is not valid JSON.", true)
        val invalid = InstallResult(0, "No usable providers were found.", true)
        val rows = uniqueEntries(entries) ?: return invalid
        val previousManifest = manifest(request.owner) ?: return storageUnavailable
        val sameManifest = previousManifest == request.manifest
        val prior = if (sameManifest) decodeProviders(request.owner).associateBy { it.id } else emptyMap()
        // Keep explicit denials even if a refresh temporarily omits a script or changes its digest.
        val denied = if (sameManifest) disabledIds(request.owner) ?: return invalid else emptySet()
        data class Grant(val id: String, val name: String, val types: Set<String>, val url: String, val digest: String) {
            val endpointDigest = sha256(url.toByteArray())
        }
        val grants = rows.mapNotNull { (id, entry) ->
            if (entry.has("enabled") && entry.opt("enabled") != true) return@mapNotNull null
            val types = mediaTypes(entry, "supportedTypes") ?: return@mapNotNull null
            val file = entry.opt("filename") as? String ?: return@mapNotNull null
            val url = CommunityJsUrlPolicy.providerUrl(request.manifest, file) ?: return@mapNotNull null
            val digest = (entry.opt("sha256") as? String)?.takeIf(VALID_DIGEST::matches) ?: return@mapNotNull null
            val name = (entry.opt("name") as? String)?.trim().orEmpty().ifEmpty { id }
            Grant(id, name, types, url, digest)
        }
        // A validated registry can withdraw code independently of the replacement downloads. The
        // revision changes after the swap, but this same install retains its reservation to fetch peers.
        val retained = prior.values.filter { old ->
            val grant = grants.firstOrNull { it.id == old.id } ?: return@filter false
            grant.endpointDigest == old.endpointDigest && grant.types.containsAll(old.supportedTypes) &&
                sha256(old.code.toByteArray()).equals(grant.digest, ignoreCase = true)
        }
        if (retained.size < prior.size) {
            val reduced = encodeProviders(retained)
            synchronized(lock) {
                if (!current()) return superseded
                val saved = save(request.owner, keepInstall = true) {
                    prefs.edit().putString(request.owner.key(KEY_PROVIDERS), reduced).commit()
                }
                if (!saved) return storageUnavailable
            }
        }
        val installed = ArrayList<Provider>()
        var totalSourceBytes = 0
        for (grant in grants) {
            val (id, name, types, url, digest) = grant
            if (!current()) return superseded
            val disabled = id in denied || prior[id]?.enabled == false
            val code = (if (disabled) prior[id]?.code else read(url)) ?: continue
            val bytes = code.toByteArray()
            if (!validCode(code, bytes, digest)) continue
            totalSourceBytes += bytes.size
            if (totalSourceBytes > MAX_TOTAL_SOURCE_BYTES) break
            installed += Provider(id, name, types, code, enabled = !disabled, endpointDigest = grant.endpointDigest)
        }
        if (installed.isEmpty() && (!sameManifest || rows.values.any { it.opt("enabled") != false })) return invalid
        // Compare the verified, selected scripts with what this viewer could actually run before
        // refreshing. A manifest URL is not permission for future code or additional media types.
        val requiresReview = previousManifest.isNotEmpty() && (!sameManifest || installed.any { next ->
            val old = prior[next.id]
            next.enabled && (old == null || !old.enabled || old.endpointDigest != next.endpointDigest ||
                old.code != next.code || !old.supportedTypes.containsAll(next.supportedTypes))
        })
        // Names are for display only. Keep admitted playback alive across a rename and avoid
        // writing preferences at all for equivalent grants in a different order.
        val savedById = retained.associateBy { it.id }
        val sameGrants = sameManifest && installed.isNotEmpty() && installed.size == savedById.size &&
            installed.all { savedById[it.id]?.copy(name = it.name) == it }
        if (sameGrants && installed.all { savedById[it.id]?.name == it.name }) return synchronized(lock) {
            if (!current()) superseded else InstallResult(installed.size, "Providers are up to date.", false)
        }
        val encoded = encodeProviders(installed)
        return synchronized(lock) {
            if (!current()) return superseded
            val saved = save(request.owner, keepInstall = true, labelsOnly = sameGrants) {
                // Withdraw the previous choice in the very same preference swap as the new code.
                val editor = prefs.edit()
                if (requiresReview) editor.remove(request.owner.key(KEY_ENABLED))
                editor.putString(request.owner.key(KEY_MANIFEST), request.manifest)
                    .putStringSet(request.owner.key(KEY_DISABLED), denied)
                    .putString(request.owner.key(KEY_PROVIDERS), encoded).commit()
            }
            if (!saved) return storageUnavailable
            val message = when {
                installed.isEmpty() -> "No enabled providers remain in the manifest."
                previousManifest.isNotEmpty() && !sameManifest -> "Replaced the manifest and reset the previous permission."
                requiresReview -> "Providers are off. Review the changed scripts, sources or media access before allowing them again."
                installed.size == 1 -> "Installed one community provider."
                else -> "Installed ${installed.size} community providers."
            }
            InstallResult(installed.size, message, false)
        }
    }

    fun setProviderEnabled(id: String, enabled: Boolean): Unit = synchronized(lock) {
        setProviderEnabled(currentOwner() ?: return, id, enabled, null)
    }

    private fun setProviderEnabled(owner: Owner, id: String, enabled: Boolean, edit: Edit?) {
        if (!VALID_ID.matches(id) || (enabled && isInterrupted(owner))) return
        val origin = manifest(owner)
        val denied = disabledIds(owner)
        if (origin == "" || ((edit == null || enabled) && currentOwner() != owner)) return
        if (origin == null || denied == null) {
            // No reliable exclusion list to update. Retain the withdrawal marker until removal.
            if (!enabled) save(owner, edit = edit) { false }
            return
        }
        // A denial is independent of the JSON cache. If a script vanished during a refresh, retain
        // the denial without rewriting other scripts from an incomplete read.
        if (!enabled) {
            save(owner, edit = edit) { prefs.edit().putStringSet(owner.key(KEY_DISABLED), denied + id).commit() }
            return
        }
        val providers = decodeProviders(owner)
        if (providers.none { it.id == id } || currentOwner() != owner) return
        val updated = providers.map { if (it.id == id) it.copy(enabled = true) else it }
        val encoded = runCatching { encodeProviders(updated) }.getOrNull() ?: return
        save(owner, edit = edit) {
            prefs.edit().putString(owner.key(KEY_PROVIDERS), encoded)
                .putStringSet(owner.key(KEY_DISABLED), denied - id).commit()
        }
    }

    fun clear(): Unit = synchronized(lock) {
        clear(currentOwner() ?: return, null)
    }

    private fun clear(owner: Owner, edit: Edit?) {
        save(owner, removing = true, edit = edit) {
            prefs.edit().remove(owner.key(KEY_MANIFEST)).remove(owner.key(KEY_PROVIDERS))
                .remove(owner.key(KEY_DISABLED)).remove(owner.key(KEY_ENABLED)).commit()
        }
    }

    // Writers hold lock. Publish a durable denial first, then commit the encrypted edit. A process
    // exit between either commit and the final acknowledgement leaves this viewer blocked on restart.
    // Only an explicit removal can resolve a previous failure.
    private inline fun save(
        owner: Owner,
        keepInstall: Boolean = false,
        labelsOnly: Boolean = false,
        removing: Boolean = false,
        edit: Edit? = null,
        write: () -> Boolean,
    ): Boolean {
        // An unreadable journal denies all use, but must not suppress an attempted withdrawal.
        // A known pending denial can only be cleared by removing the manifest.
        if (!removing && owner.key(KEY_ENABLED) in interrupted) return false
        val pendingBeforeEdit = if (removing) null else pendingWithdrawal(owner)
        if (pendingBeforeEdit == true) return false
        synchronized(publication) {
            if (queued !== edit || (edit != null && !valid(edit))) return false
            if (!keepInstall) pending = null
            if (edit == null) {
                settingsRevision += 1
                if (!labelsOnly) grantRevision = settingsRevision
            }
        }
        val key = owner.key(KEY_ENABLED)
        val marker = marker(owner)
        var marked = false
        var markerCleared = false
        try {
            marked = runCatching { recovery.edit().putBoolean(marker, true).commit() }.getOrDefault(false)
            if (!marked) {
                // If the independent file is unavailable, still attempt to withdraw the encrypted grant.
                // Never claim durable success or continue installing against unconfirmed storage.
                runCatching { prefs.edit().remove(key).commit() }
                return false
            }
            if (edit != null && !valid(edit)) {
                // The encrypted record is untouched. Only remove a marker known to be ours.
                if (pendingBeforeEdit == false) markerCleared = recovery.edit().remove(marker).commit()
                return false
            }
            if (!write() || (edit != null && !valid(edit))) return false
            if (!recovery.edit().remove(marker).commit()) return false
            interrupted -= key
            markerCleared = true
            return true
        } catch (_: Exception) {
            return false
        } finally {
            if (!markerCleared) {
                // A failed commit can still change the SharedPreferences in-memory map.
                if (!marked || !runCatching { recovery.contains(marker) }.getOrDefault(false)) interrupted += key
                grantRevision = settingsRevision
            }
            if (edit == null) revisions.value = settingsRevision
        }
    }

    private fun decodeProviders(owner: Owner): List<Provider> = runCatching {
        val raw = prefs.getString(owner.key(KEY_PROVIDERS), null) ?: return emptyList()
        OHJson.array(raw.toByteArray())
        val rows = uniqueEntries(JSONArray(raw)) ?: return emptyList()
        val denied = disabledIds(owner) ?: return emptyList()
        var total = 0
        buildList {
            for ((id, item) in rows) {
                val types = mediaTypes(item, "types") ?: continue
                val enabled = item.opt("enabled") as? Boolean ?: continue
                val code = item.opt("code") as? String ?: continue
                val digest = item.opt("sha256") as? String ?: continue
                val bytes = code.toByteArray()
                total += bytes.size
                if (total > MAX_TOTAL_SOURCE_BYTES) return emptyList()
                if (!validCode(code, bytes, digest)) continue
                val endpointDigest = (item.opt("endpointDigest") as? String)?.takeIf(VALID_DIGEST::matches)
                add(Provider(id, item.optString("name").ifBlank { id }, types, code, enabled && id !in denied, endpointDigest))
            }
        }
    }.getOrDefault(emptyList())

    private fun encodeProviders(providers: List<Provider>): String = JSONArray().apply {
        providers.forEach { provider ->
            put(JSONObject().apply {
                put("id", provider.id)
                put("name", provider.name)
                put("types", JSONArray(provider.supportedTypes.toList()))
                put("code", provider.code)
                put("sha256", sha256(provider.code.toByteArray()))
                put("endpointDigest", provider.endpointDigest)
                put("enabled", provider.enabled)
            })
        }
    }.toString()

    companion object {
        private val lock = Any()
        private val publication = Any()
        @Volatile private var queued: Edit? = null
        private val revisions = MutableStateFlow(0L)
        @Volatile private var settingsRevision = 0L
        @Volatile private var grantRevision = 0L
        @Volatile private var interrupted = emptySet<String>()
        @Volatile private var pending: Install? = null
        private val storageUnavailable = InstallResult(0, "Could not update provider storage. Remove the manifest and try again.", true)
        private val superseded = InstallResult(0, "This provider update is no longer active.", true)

        internal fun rolloutChanged() = synchronized(lock) { synchronized(publication) { revoke() } }

        private fun revoke() {
            pending = null
            grantRevision = ++settingsRevision
            revisions.value = settingsRevision
        }

        private fun uniqueEntries(array: JSONArray): Map<String, JSONObject>? {
            if (array.length() > MAX_PROVIDER_COUNT) return null
            val rows = linkedMapOf<String, JSONObject>()
            for (index in 0 until array.length()) {
                val item = array.optJSONObject(index) ?: return null
                val id = item.opt("id") as? String ?: return null
                if (!VALID_ID.matches(id) || rows.put(id, item) != null) return null
            }
            return rows
        }

        private fun mediaTypes(item: JSONObject, field: String): Set<String>? {
            if (!item.has(field)) return SUPPORTED_MEDIA_TYPES
            val values = item.optJSONArray(field) ?: return null
            if (values.length() == 0) return null
            return buildSet {
                for (index in 0 until values.length()) {
                    val type = (values.opt(index) as? String)?.lowercase() ?: return null
                    if (type !in SUPPORTED_MEDIA_TYPES) return null
                    add(type)
                }
            }
        }

        private fun sha256(bytes: ByteArray) = MessageDigest.getInstance("SHA-256").digest(bytes).toHexString()
        private fun validCode(code: String, bytes: ByteArray, digest: String) = code.isNotBlank() &&
            bytes.size <= MAX_SOURCE_BYTES && code.length <= CommunityJsBinderPayloads.MAX_EXECUTE_CODE_CHARS &&
            sha256(bytes).equals(digest, ignoreCase = true)

        private fun activeOwner(): Owner? {
            val lifetime = PlaybackOwnerEpoch.capture() ?: return null
            val profiles = ProfileStore.sharedOrNull() ?: return null
            val access = profiles.preparedPlaybackAccess ?: return null
            if (profiles.activeIsKids) return null
            val account = LastStreamStore.confirmedOwner() ?: return null
            return Owner(account, profiles.activeProfileId, lifetime, access).takeIf {
                profiles.preparedPlaybackAccess === access && PlaybackOwnerEpoch.isCurrent(lifetime)
            }
        }

        private fun securePreferences(context: Context): SharedPreferences {
            val key = MasterKey.Builder(context).setKeyScheme(MasterKey.KeyScheme.AES256_GCM).build()
            return EncryptedSharedPreferences.create(
                context, PREFS_FILE, key,
                EncryptedSharedPreferences.PrefKeyEncryptionScheme.AES256_SIV,
                EncryptedSharedPreferences.PrefValueEncryptionScheme.AES256_GCM,
            )
        }

        private fun download(url: String): String? = CommunityJsPublicHttp.fetch(
            rawUrl = url,
            requireHttps = true,
            headers = mapOf("User-Agent" to USER_AGENT),
            timeoutMs = REQUEST_TIMEOUT_MS,
            maxBytes = MAX_SOURCE_BYTES,
        )?.takeIf { it.status in 200..299 }?.body

        const val FEATURE_KEY = "communityJSPlugins"
        private const val PREFS_FILE = "community_js_providers"
        private const val RECOVERY_FILE = "community_js_provider_withdrawals"
        private const val KEY_ENABLED = "enabled"
        private const val KEY_DISABLED = "disabledIds"
        private const val KEY_MANIFEST = "manifest"
        private const val KEY_PROVIDERS = "providers"
        private const val MAX_SOURCE_BYTES = 1_000_000
        private const val MAX_TOTAL_SOURCE_BYTES = 4_000_000
        private const val MAX_PROVIDER_COUNT = 12
        private const val REQUEST_TIMEOUT_MS = 25_000L
        private const val USER_AGENT = "Mozilla/5.0 (Android) AppleWebKit/537.36 Chrome/125 Safari/537.36"
        private val VALID_ID = Regex("[A-Za-z0-9][A-Za-z0-9._-]{0,63}")
        private val VALID_DIGEST = Regex("[a-fA-F0-9]{64}")
        private val SUPPORTED_MEDIA_TYPES = setOf("movie", "tv")
    }
}

/** Native URL policy. It is enforced before every manifest/provider and provider-originated request. */
object CommunityJsUrlPolicy {
    fun manifestUrl(raw: String): String? {
        val url = CommunityJsHttpPolicy.admit(raw.trim())?.takeIf { it.isHttps && it.fragment == null } ?: return null
        val manifest = if (url.pathSegments.last().equals("manifest.json", ignoreCase = true)) url
            else url.newBuilder().addPathSegment("manifest.json").build()
        return manifest.toString().takeIf(::isPublicHttpsUrl)
    }

    fun providerUrl(manifestUrl: String, filename: String): String? = runCatching {
        val base = manifestUrl.toHttpUrlOrNull() ?: return null
        val path = java.net.URI(filename)
        if (path.isAbsolute || path.rawAuthority != null || path.rawQuery != null || path.rawFragment != null ||
            filename.length > 256 || !filename.endsWith(".js") || '\\' in path.path ||
            path.path.split('/').any { it.isEmpty() || it == "." || it == ".." }
        ) return null
        val url = base.resolve(filename) ?: return null
        if (CommunityJsHttpPolicy.origin(base) != CommunityJsHttpPolicy.origin(url)) return null
        url.toString().takeIf(::isPublicHttpsUrl)
    }.getOrNull()

    fun isPublicHttpsUrl(raw: String): Boolean = runCatching {
        val url = raw.toHttpUrlOrNull() ?: return false
        url.isHttps && isPublicHost(url.host)
    }.getOrDefault(false)

    fun isPublicHttpUrl(raw: String): Boolean = runCatching {
        val url = raw.toHttpUrlOrNull() ?: return false
        (url.isHttps || url.scheme == "http") && isPublicHost(url.host)
    }.getOrDefault(false)

    private fun isPublicHost(host: String): Boolean {
        val normalized = host.lowercase()
        if (normalized == "localhost" || normalized.endsWith(".localhost") || normalized.endsWith(".local")) return false
        return runCatching {
            com.vortx.android.engine.PublicAddressPolicy.requireLiteralPublicOrHostname(normalized)
            true
        }.getOrDefault(false)
    }
}
