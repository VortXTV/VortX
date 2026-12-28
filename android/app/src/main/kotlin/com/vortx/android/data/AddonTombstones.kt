package com.vortx.android.data

import android.content.Context
import android.content.SharedPreferences
import android.util.Log
import com.vortx.android.engine.AccountFileLocalPresence
import com.vortx.android.profile.RestoreProfileDirectWriters
import com.vortx.android.sync.RestoreTombstoneRows
import java.security.MessageDigest
import java.util.Base64
import java.util.UUID
import kotlin.math.abs
import org.json.JSONArray
import org.json.JSONObject

/**
 * Durable cross-device REMOVE tombstones for add-ons, the Android port of Apple `AddonTombstones`. The app
 * OWNS this set (it maps to `doc.vortx.deletedAddons`, the app's namespace) so an add-on the user removed on
 * one device is never resurrected by a peer device's UNION hydrate or a stale pre-removal cloud blob, nor by
 * the engine re-seeding OFFICIAL_ADDONS on a reset (#137).
 *
 * ANDROID SYNC: [VortXSyncManager] folds the app and web account fields into this store on every successful
 * pull, then publishes [all] plus [timestampsForSync] on its read-merge push without replacing foreign account
 * fields. The repository enforces the effective set at its installed-add-on read boundary: a Remove tombstones
 * the transport URL (protected stubs excepted), an explicit re-install forgets it, and engine-seeded add-ons are
 * re-uninstalled when they remain effectively removed.
 *
 * LAST-WRITER-WINS model. Each transportUrl carries two per-entry timestamps: `removedAt` (stamped by
 * [tombstone]) and `addedAt` (stamped by [forget]). A URL is EFFECTIVELY removed iff `removedAt > addedAt`.
 * Entries are never deleted and each stamp only ever moves forward (local writes and the merge fold both take
 * the per-id MAX), so the set stays a monotone, union-style structure; the only extra bit over a plain set is
 * the recency of the last install versus the last removal, which is what lets a genuine reinstall out-race a
 * stale removal.
 *
 * WIRE COMPATIBILITY. The anonymous device-local namespace keeps the legacy `stremiox.addons.deleted` array
 * shape (an array of URLs), computed as the EFFECTIVE removed set, so older signed-out builds keep reading it.
 * Account namespaces use account-suffixed keys and never overwrite that local fallback. The companion stamp maps
 * (`stremiox.addons.removedAt` / `stremiox.addons.addedAt`, url -> ms) carry the timestamps; clients that do
 * not know them ignore them. An incoming URL that appears only in the legacy array with NO stamp entry folds
 * at the migration epoch, so any real later reinstall out-races it.
 *
 * SAFETY: PROTECTED stubs (Cinemeta, Local Files: protected=true) must NEVER be tombstoned by a caller (a
 * logout resets the engine to exactly those, so tombstoning one would wrongly suppress an essential default
 * forever, and the UI has no Remove for them). A REMOVABLE official add-on (YouTube, WatchHub, ...:
 * official=true, protected=false) CAN be tombstoned: the engine re-seeds OFFICIAL_ADDONS on every reset, so
 * without a tombstone a user's deletion of one is resurrected on the next launch (#137). The state only ever
 * changes from EXPLICIT install/remove intent, never from an inferred diff.
 *
 * Uses Apple's EXACT UserDefaults keys so the same values ride the cross-device settings-backup blob.
 */
internal interface AddonTombstonePersistence {
    fun read(key: String): String?
    fun write(key: String, value: String?)
}

private class SharedPrefsTombstonePersistence(
    private val prefs: SharedPreferences,
) : AddonTombstonePersistence {
    override fun read(key: String): String? = prefs.getString(key, null)
    override fun write(key: String, value: String?) {
        prefs.edit().apply { if (value == null) remove(key) else putString(key, value) }.apply()
    }
}

class AddonTombstones internal constructor(
    private val persistence: AddonTombstonePersistence,
    private val nowMs: () -> Double,
    private val accountScope: () -> String?,
) {
    internal constructor(
        persistence: AddonTombstonePersistence,
        nowMs: () -> Double = { System.currentTimeMillis().toDouble() },
    ) : this(persistence, nowMs, { activeAccountScope })

    constructor(context: Context) : this(
        SharedPrefsTombstonePersistence(
            context.applicationContext.getSharedPreferences(PREFS_FILE, Context.MODE_PRIVATE),
        ),
    )

    private data class State(
        val removedAt: MutableMap<String, Double>,
        val addedAt: MutableMap<String, Double>,
        val scope: Scope,
        // Positive winner = removal, negative = install. Never store transport URLs in overflow.
        val boundary: MutableMap<String, Double>,
    ) {
        fun fingerprint(url: String): String {
            val bytes = (scope.accountId.orEmpty() + "\u0000" + url).toByteArray(Charsets.UTF_8)
            return Base64.getEncoder().encodeToString(MessageDigest.getInstance("SHA-256").digest(bytes))
        }

        fun admitsInstall(url: String, stamp: Double): Boolean {
            val old = evicted(url)
            return old == 0.0 || stamp > abs(old) ||
                (old > 0.0 && stamp == old && evicted(url, includeAmbiguous = false) == old)
        }

        fun evicted(url: String, includeAmbiguous: Boolean = true): Double {
            if (boundary.isEmpty() || url in removedAt || url in addedAt) return 0.0
            val key = fingerprint(url)
            boundary[key]?.let { return it }
            return if (includeAmbiguous) boundary[key.take(2)] ?: 0.0 else 0.0
        }
    }

    /**
     * Anonymous use remains durable on this device, but has no wire identity. Account storage is explicitly
     * separate so an anonymous removal can neither leak into an account nor be published by an authenticated
     * sync. The unscoped keys deliberately remain the legacy keys for downgrade compatibility.
     */
    private data class Scope(val accountId: String?) {
        val isSyncable: Boolean get() = accountId != null
    }

    private fun currentScope(): Scope = Scope(
        accountScope()?.takeIf { it.isNotBlank() },
    )

    /** The current durable removal set (normalized transportUrls that are EFFECTIVELY removed). */
    fun all(): Set<String> = synchronized(PROCESS_LOCK) {
        effectiveRemoved(load(currentScope()))
    }

    /** Compact history controls imports only. Never treat it as authority to uninstall a local add-on. */
    internal fun defersImport(includeAmbiguous: Boolean = true): (String) -> Boolean {
        val snapshot = synchronized(PROCESS_LOCK) { load(currentScope()) }
        if (snapshot.boundary.isEmpty()) return { false }
        return { snapshot.evicted(normalize(it), includeAmbiguous) > 0.0 }
    }

    /**
     * The per-url timestamp map for the wire (`doc.vortx.deletedAddonsTs`). Carries BOTH stamps for every
     * tracked url, not just the effectively-removed ones, so a peer folding this learns a genuine reinstall's
     * `addedAt` and stops re-emitting a stale removal.
     */
    fun timestampsForSync(): Map<String, Map<String, Double>> = synchronized(PROCESS_LOCK) {
        val scope = currentScope()
        if (!scope.isSyncable) return@synchronized emptyMap()
        val state = load(scope)
        val urls = state.removedAt.keys + state.addedAt.keys
        val out = LinkedHashMap<String, Map<String, Double>>(urls.size)
        for (url in urls) {
            val entry = LinkedHashMap<String, Double>(2)
            state.removedAt[url]?.let { entry["removedAt"] = it }
            state.addedAt[url]?.let { entry["addedAt"] = it }
            if (entry.isNotEmpty()) out[url] = entry
        }
        out
    }

    /**
     * Record an add-on removal so it sticks across devices. Callers MUST guard PROTECTED before calling.
     * Returns true when the url becomes NEWLY effectively-removed.
     */
    fun tombstone(transportUrl: String): Boolean = withDirectRestoreWrite {
        noteRestoreWrite()
        val scope = currentScope()
        val key = normalize(transportUrl)
        if (key.isEmpty() || key.length > MAX_ID_LENGTH) return@withDirectRestoreWrite false
        val state = load(scope)
        val wasRemoved = isRemoved(key, state)
        val stamp = nowMs()
        if (stamp <= abs(state.evicted(key))) return@withDirectRestoreWrite false
        state.removedAt[key] = maxOf(state.removedAt[key] ?: 0.0, stamp)
        save(scope, state)
        !wasRemoved && isRemoved(key, state)
    }

    /**
     * Forget a removal tombstone so an EXPLICIT fresh install of the same add-on is honored instead of being
     * suppressed forever by an old removal. Returns true when the url flips from removed to present.
     */
    fun forget(transportUrl: String): Boolean = withDirectRestoreWrite {
        noteRestoreWrite()
        val scope = currentScope()
        val key = normalize(transportUrl)
        if (key.isEmpty() || key.length > MAX_ID_LENGTH) return@withDirectRestoreWrite false
        val state = load(scope)
        val wasRemoved = isRemoved(key, state)
        val stamp = nowMs()
        if (!state.admitsInstall(key, stamp)) return@withDirectRestoreWrite false
        state.addedAt[key] = maxOf(state.addedAt[key] ?: 0.0, stamp)
        save(scope, state)
        wasRemoved && !isRemoved(key, state)
    }

    /**
     * Fold an incoming peer's add-on tombstones. [legacyIds] is the back-compat `doc.vortx.deletedAddons`
     * array (stamp-less effective removed set); [stamps] is the `doc.vortx.deletedAddonsTs` map. Both fold by
     * per-id MAX so the merge stays a monotone union-style fold. A legacy url with NO stamp entry folds at the
     * migration epoch, so any real later install out-races it. [webIds] is the stamp-less web-authored
     * `doc.webAddonRemovals`: a url is minted removedAt=now ONLY IF this device has never tracked it (no local
     * removedAt AND no local addedAt AND no published stamp), matching Apple's single-mint chokepoint. Returns
     * true when the EFFECTIVE removed set changed.
     */
    fun merge(
        legacyIds: List<String>,
        stamps: Map<String, Map<String, Double>>,
        webIds: List<String> = emptyList(),
    ): Boolean = withDirectRestoreWrite {
        noteRestoreWrite()
        val scope = currentScope()
        // Cloud entries are account data. Never mint or fold them into the anonymous local-only namespace.
        if (!scope.isSyncable) return@withDirectRestoreWrite false
        val state = load(scope)
        val before = effectiveRemoved(state)
        val futureThresholdMs = nowMs() + 48.0 * 60.0 * 60.0 * 1000.0
        var maxFutureSeen = 0.0

        val stamped = HashSet<String>()
        for ((rawUrl, entry) in stamps) {
            val url = normalize(rawUrl)
            if (url.isEmpty() || url.length > MAX_ID_LENGTH) continue
            // Only an exact identity match permits the normal install-wins tie rule.
            val boundary = abs(state.evicted(url))
            var applied = false
            entry["removedAt"]?.let { r ->
                if (r.isFinite() && (boundary == 0.0 || r > boundary)) {
                    if (r > futureThresholdMs) maxFutureSeen = maxOf(maxFutureSeen, r)
                    state.removedAt[url] = maxOf(state.removedAt[url] ?: 0.0, r)
                    applied = true
                }
            }
            entry["addedAt"]?.let { a ->
                if (a.isFinite() && state.admitsInstall(url, a)) {
                    if (a > futureThresholdMs) maxFutureSeen = maxOf(maxFutureSeen, a)
                    state.addedAt[url] = maxOf(state.addedAt[url] ?: 0.0, a)
                    applied = true
                }
            }
            if (applied) stamped.add(url)
        }
        for (rawUrl in legacyIds) {
            val url = normalize(rawUrl)
            if (url.isEmpty() || url.length > MAX_ID_LENGTH || url in stamped) continue
            if (state.evicted(url) != 0.0) continue
            state.removedAt[url] = maxOf(state.removedAt[url] ?: 0.0, MIGRATION_EPOCH_MS)
        }
        for (rawUrl in webIds) {
            val url = normalize(rawUrl)
            if (url.isEmpty() || url.length > MAX_ID_LENGTH || url in stamped) continue
            if (state.removedAt[url] != null || state.addedAt[url] != null || state.evicted(url) != 0.0) continue
            state.removedAt[url] = nowMs()
        }

        save(scope, state)
        if (maxFutureSeen > 0.0) {
            Log.d(TAG, "add-on tombstone fold saw a stamp ${maxFutureSeen.toLong()} beyond now+48h (peer clock skew)")
        }
        effectiveRemoved(load(scope)) != before
    }

    /**
     * One-shot baseline used on the first run of this build: stamp `addedAt = now` for a set of
     * currently-installed add-ons, so a stale pre-tombstone peer array cannot re-uninstall an add-on the user
     * demonstrably has. Skips any url whose folded removedAt is a real, post-epoch removal.
     */
    fun baselineInstalled(transportUrls: List<String>) = withDirectRestoreWrite {
        noteRestoreWrite()
        val scope = currentScope()
        if (transportUrls.isEmpty()) return@withDirectRestoreWrite
        val state = load(scope)
        val now = nowMs()
        for (raw in transportUrls) {
            val url = normalize(raw)
            if (url.isEmpty() || url.length > MAX_ID_LENGTH) continue
            val removed = state.removedAt[url]
            if (removed != null && removed > MIGRATION_EPOCH_MS) continue
            if (state.evicted(url) > 0.0) continue
            state.addedAt[url] = maxOf(state.addedAt[url] ?: 0.0, now)
        }
        save(scope, state)
    }

    // ---- State ----

    private inline fun <T> withDirectRestoreWrite(action: () -> T): T = RestoreProfileDirectWriters.write {
        synchronized(PROCESS_LOCK) { action() }
    }

    private fun isRemoved(url: String, state: State): Boolean =
        (state.removedAt[url] ?: 0.0) > (state.addedAt[url] ?: 0.0)

    private fun effectiveRemoved(state: State): Set<String> {
        val out = HashSet<String>(state.removedAt.size)
        for ((url, removed) in state.removedAt) {
            if (removed > (state.addedAt[url] ?: 0.0)) out.add(url)
        }
        return out
    }

    private fun load(scope: Scope): State {
        val removedAt = loadMap(scopedKey(REMOVED_AT_KEY, scope))
        val addedAt = loadMap(scopedKey(ADDED_AT_KEY, scope))
        // Fold the legacy plain removal array at the migration epoch on EVERY load. The max-fold is monotone
        // and idempotent, so no once-flag is needed (a flag has three holes: a kill between setting it and
        // doing the work loses the set, a downgrade reads a frozen array, and a downgrade-then-upgrade skips
        // re-migration). Mirrors Apple `load`.
        // Pre-scope values have no trustworthy account owner. They remain a local anonymous fallback only:
        // fold the literal old-reader array there, but never assign it to whichever account signs in next.
        if (!scope.isSyncable) {
            readArray(LEGACY_DELETED_KEY)?.take(MAX_ENTRIES)?.forEach { raw ->
                val url = normalize(raw)
                if (url.isNotEmpty() && url.length <= MAX_ID_LENGTH) {
                    removedAt[url] = maxOf(removedAt[url] ?: 0.0, MIGRATION_EPOCH_MS)
                }
            }
        }
        return State(removedAt, addedAt, scope, loadMap(scopedKey(BOUNDARY_KEY, scope)))
    }

    private fun save(scope: Scope, state: State) {
        val bounded = capped(state)
        // Record the compact winner before discarding either timestamp.
        if (bounded !== state) persistence.write(scopedKey(BOUNDARY_KEY, scope), encodeMap(bounded.boundary))
        persistence.write(scopedKey(REMOVED_AT_KEY, scope), encodeMap(bounded.removedAt))
        persistence.write(scopedKey(ADDED_AT_KEY, scope), encodeMap(bounded.addedAt))
        // The anonymous scope writes the literal legacy key so older signed-out builds retain the same local
        // removal protection. Account scope writes its own suffixed legacy array to avoid leaking one account's
        // removals into another account or into later signed-out use.
        persistence.write(scopedKey(LEGACY_DELETED_KEY, scope), JSONArray(effectiveRemoved(bounded).toList()).toString())
    }

    /**
     * Keep the most-recently-touched URLs (by the later of their two stamps) and drop the oldest. URLs are
     * evicted WHOLE (both stamps together), so a half-drop can never flip an installed add-on back to removed.
     */
    private fun capped(state: State): State {
        val urls = state.removedAt.keys + state.addedAt.keys
        if (urls.size <= MAX_ENTRIES) return state
        val sorted = urls.sortedWith(compareByDescending<String> { url ->
            maxOf(state.removedAt[url] ?: 0.0, state.addedAt[url] ?: 0.0)
        }.thenBy { it })
        val bounded = state.copy(removedAt = HashMap(state.removedAt), addedAt = HashMap(state.addedAt))
        val boundary = bounded.boundary
        for (url in sorted.drop(MAX_ENTRIES)) {
            val removed = bounded.removedAt.remove(url) ?: 0.0
            val added = bounded.addedAt.remove(url) ?: 0.0
            val key = state.fingerprint(url)
            val winner = if (removed > added) removed else -added
            val prior = boundary[key] ?: 0.0
            if (abs(winner) > abs(prior) || (prior > 0.0 && winner == -prior)) boundary[key] = winner
        }
        // Past the exact window a 12-bit prefix carries just an ambiguity clock. Never use
        // this lossy match as an instruction to uninstall, or to mint a new web removal.
        if (boundary.size > MAX_FINGERPRINTS) {
            // Keep exact exemptions for reinstalls that settled an ambiguous removal. Install-only
            // prefixes block stale removal minting but never defer new imports.
            val reinstalls = boundary.filter { (key, value) -> value < 0.0 && (boundary[key.take(2)] ?: 0.0) > 0.0 }.keys
            val keys = boundary.keys.filter { it.length > 2 }.sortedWith(
                compareByDescending<String> { it in reinstalls }
                    .thenByDescending { abs(boundary.getValue(it)) }.thenBy { it },
            )
            for (key in keys.drop(MAX_FINGERPRINTS)) {
                val prefix = key.take(2)
                val winner = boundary.getValue(key)
                boundary.remove(key)
                val old = boundary[prefix] ?: 0.0
                // Prefix sign records any removal. Magnitude covers every writer, including installs.
                val ceiling = maxOf(abs(old), abs(winner))
                boundary[prefix] = if (old > 0.0 || winner > 0.0) ceiling else -ceiling
            }
        }
        return bounded
    }

    private fun loadMap(key: String): MutableMap<String, Double> {
        val raw = persistence.read(key) ?: return HashMap()
        val obj = runCatching { JSONObject(raw) }.getOrNull() ?: return HashMap()
        val out = HashMap<String, Double>(obj.length())
        val keys = obj.keys()
        while (keys.hasNext()) {
            val k = keys.next()
            val v = obj.optDouble(k, Double.NaN)
            if (v.isFinite()) out[k] = v
        }
        return out
    }

    private fun readArray(key: String): List<String>? {
        val raw = persistence.read(key) ?: return null
        val arr = runCatching { JSONArray(raw) }.getOrNull() ?: return null
        return (0 until arr.length()).mapNotNull { arr.optString(it).takeIf { s -> s.isNotEmpty() } }
    }

    private fun encodeMap(map: Map<String, Double>): String = JSONObject().apply {
        for ((url, value) in map) put(url, value)
    }.toString()

    companion object {
        /** Apple's EXACT UserDefaults keys, so the values ride the same cross-device settings-backup blob. */
        private const val REMOVED_AT_KEY = "stremiox.addons.removedAt"
        private const val ADDED_AT_KEY = "stremiox.addons.addedAt"
        private const val LEGACY_DELETED_KEY = "stremiox.addons.deleted"

        /** Shared with [com.vortx.android.sources.SeriesSourceSticky] / [SourcePreferencesStore]. */
        private const val PREFS_FILE = "vortx_settings"
        private const val TAG = "AddonTombstones"

        /** A migrated legacy removal folds in at this fixed low epoch, so any real later reinstall out-races it. */
        const val MIGRATION_EPOCH_MS: Double = 1.0

        private const val MAX_ENTRIES = 10_000
        private const val BOUNDARY_KEY = "vortx.sync.addonImportBoundary.v1"
        private const val MAX_FINGERPRINTS = 4096
        private const val MAX_ID_LENGTH = 2048
        private val PROCESS_LOCK = Any()

        private class ActiveAccount(val id: String?)
        @Volatile private var activeAccount = ActiveAccount(null)
        private val activeAccountScope: String? get() = activeAccount.id

        /** Session ownership comes only from VortXSyncManager. Signed-out state is device-local only. */
        fun activateAccount(accountId: String?) = RestoreProfileDirectWriters.retirement {
            activeAccount = ActiveAccount(accountId?.takeIf { it.isNotBlank() })
        }

        @Volatile private var restoreWrites = 0L

        private fun noteRestoreWrite() {
            if (restoreWrites < Long.MAX_VALUE) restoreWrites++
        }

        internal fun captureRestoreOwner(accountId: String): (() -> Boolean)? = synchronized(PROCESS_LOCK) {
            val owner = activeAccount.takeIf { it.id == accountId } ?: return@synchronized null
            val original = restoreWrites.takeIf { it < Long.MAX_VALUE } ?: return@synchronized null
            return@synchronized { activeAccount === owner && restoreWrites == original }
        }

        internal fun inspectRestoreRows(accountId: String, raw: Map<String, *>): AccountFileLocalPresence {
            val scope = Scope(accountId)
            var present = false
            for (base in listOf(REMOVED_AT_KEY, ADDED_AT_KEY, LEGACY_DELETED_KEY)) {
                val prefix = "$base.account.v2."
                val target = scopedKey(base, scope)
                val kind = if (base == LEGACY_DELETED_KEY) RestoreTombstoneRows.Kind.JSON_IDS else RestoreTombstoneRows.Kind.STAMPS
                for ((key, value) in raw) {
                    if (key != base && !key.startsWith("$base.")) continue
                    if (key != base && key != target) {
                        val foreign = key.removePrefix(prefix)
                        if (!key.startsWith(prefix) || !isAccountUUID(foreign))
                            return AccountFileLocalPresence.UNAVAILABLE
                        continue // Older lowercased scopes cannot prove who owned the data.
                    }
                    val row = RestoreTombstoneRows.inspect(value, MAX_ENTRIES,
                        { id -> id.isNotEmpty() && id.length <= MAX_ID_LENGTH && normalize(id) == id }, kind)
                    if (row == AccountFileLocalPresence.UNAVAILABLE || key == base && row == AccountFileLocalPresence.PRESENT)
                        return AccountFileLocalPresence.UNAVAILABLE
                    present = present || row == AccountFileLocalPresence.PRESENT
                }
            }
            return if (present) AccountFileLocalPresence.PRESENT else AccountFileLocalPresence.ABSENT
        }

        private fun isAccountUUID(id: String): Boolean =
            runCatching { UUID.fromString(id).toString().equals(id, ignoreCase = true) }.getOrDefault(false)

        private fun scopedKey(key: String, scope: Scope): String =
            // The old namespace lowercased account IDs and cannot prove an exact owner. Keep it
            // quarantined rather than guessing which case-sensitive account may claim its stamps.
            scope.accountId?.let { "$key.account.v2.$it" } ?: key

        /** Preserve configured path/query case. Legacy lowercase stamps remain literal; their lost case is unknowable. */
        fun normalize(url: String): String = com.vortx.android.model.AddonOrder.normalize(url)
    }
}
