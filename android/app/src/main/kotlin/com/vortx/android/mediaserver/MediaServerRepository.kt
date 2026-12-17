package com.vortx.android.mediaserver

import android.content.Context
import com.vortx.android.engine.ServerEditionHistory
import android.content.SharedPreferences
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.profile.ProfileStore
import com.vortx.android.profile.UserProfile
import com.vortx.android.sync.SessionOwnerSnapshot
import com.vortx.android.integrations.CredentialStoreAccess
import com.vortx.android.integrations.SecureTokenStore
import com.vortx.android.model.SourceMeasurement
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONArray
import org.json.JSONObject
import java.lang.ref.WeakReference
import java.util.UUID

/** Same-profile changes to PIN, Kids or picker access can revoke settings without retiring playback. */
internal class ServerSettingsViewer(val owner: PlaybackOwnerToken, private val profile: Any) {
    fun current() = matches(MediaServerRepository.viewer(), ProfileStore.sharedOrNull()?.preparedPlaybackAccess)
    fun matches(liveOwner: PlaybackOwnerToken?, liveProfile: Any?) =
        owner.isActive && liveOwner === owner && liveProfile === profile
}

/// The single facade the app talks to for personal media servers (Plex / Jellyfin / Emby). It is the Android
/// fusion of the Apple `MediaServerStore` (the connected-servers record + Keychain tokens) and
/// `MediaServerCoordinator` (build providers, fan a lookup out across servers), plus the `MediaServerSource`
/// hit -> source-group mapping, kept in ONE process-wide singleton so the settings screen (which mutates the
/// list) and [com.vortx.android.ui.viewmodel.DetailViewModel] (which reads direct-play sources) share exactly
/// one live truth. Mirrors the Apple singletons `MediaServerStore.shared` / `MediaServerCoordinator.shared`.
///
/// STORAGE (the Apple UserDefaults / Keychain split): the non-secret record metadata (display name, kind,
/// ordered connection URLs, user id, machine id) lives in a plain [SharedPreferences]; the per-server access
/// TOKEN and the Plex account token are credentials and live ONLY in the encrypted [SecureTokenStore]. Tokens
/// therefore never enter a settings backup and never leave the device except straight to the user's own
/// server / plex.tv.
///
/// DORMANT BY DEFAULT: with no server recorded, [hasServers] is false, [lookup] returns `null` synchronously
/// before any provider work, and nothing here touches the network. The store is the single gate the detail
/// source contributor checks (`hasServers == false` -> zero media-server network anywhere in the app).
object MediaServerRepository {

    internal const val META_PREFS = "vortx_mediaserver_meta"
    internal const val ACCOUNTS_PREFS = "vortx_mediaserver_accounts"
    internal const val TOKEN_PREFS = "vortx_mediaserver_tokens"
    private const val DEVICE_ID_KEY = "deviceId"
    private const val PLEX_CLIENT_KEY = "plexClientId"
    private val plexTokenKey get() = checkNotNull(accountKeys).plexToken

    @Volatile private var application: com.vortx.android.VortXApplication? = null
    @Volatile private var mountedAccount: SessionOwnerSnapshot.Account? = null
    private var accountKeys: MediaServerAccountKeys? = null
    // A rejected SharedPreferences commit must stay poisoned across A -> B -> A in this process.
    private val confirmedStores = mutableMapOf<String, ConfirmedMediaServerMetadata>()
    private val accountFileWrites = MediaServerMetadataWrites()
    @Volatile private var metaPrefs: SharedPreferences? = null
    @Volatile private var metadataState: ConfirmedMediaServerMetadata? = null
    @Volatile private var tokenStore: CredentialStoreAccess? = null
    @Volatile private var records: List<MediaServerRecord> = emptyList()

    private data class ServerProvider(val id: UUID, val provider: MediaServerProvider)
    private data class ProviderState(
        val generation: Long,
        val providers: List<ServerProvider>,
        val activeIds: Set<UUID>,
    )

    internal data class CatalogSnapshot(
        val generation: Long,
        val configs: List<MediaServerConfig>,
    )

    @Volatile
    private var providerState = ProviderState(
        generation = 0L,
        providers = emptyList(),
        activeIds = emptySet(),
    )

    @Volatile
    private var catalogState = CatalogSnapshot(generation = 0L, configs = emptyList())
    private val _configurationBoundary = MutableStateFlow(0L)
    internal val configurationBoundary: StateFlow<Long> = _configurationBoundary.asStateFlow()

    internal data class HomePosters(val enabled: Boolean, val revision: Long)
    private val _homePosters = MutableStateFlow(HomePosters(false, 0))
    internal val homePosters: StateFlow<HomePosters> = _homePosters.asStateFlow()

    // A Home-only preference must not invalidate a playback grant or alter server credentials.
    internal fun setHomePosters(viewer: ServerSettingsViewer, boundary: Long, enabled: Boolean) = synchronized(this) {
        val keys = accountKeys ?: return@synchronized
        val prefs = metaPrefs ?: return@synchronized
        val previous = _homePosters.value
        if (boundary != configurationBoundary.value || !viewer.current() || previous.enabled == enabled) return@synchronized
        prefs.edit().putBoolean(keys.metadata + "homePosters", enabled).apply()
        _homePosters.value = HomePosters(enabled, previous.revision + 1)
    }

    internal fun catalogSnapshot(): CatalogSnapshot {
        val captured = catalogState
        if (viewer() == null || captured !== catalogState) return CatalogSnapshot(captured.generation, emptyList())
        return captured.copy(configs = captured.configs.filterNot { it.id in refused.value })
    }
    private val _refused = MutableStateFlow<Map<UUID, Int>>(emptyMap())
    internal val refused = _refused.asStateFlow()

    @Volatile internal var editionHistory: ServerEditionHistory? = null
        private set

    // Installation identity is independent of the server grants. Never adopt a legacy grant
    // merely because the next person opening this device has a valid VortX session.
    fun init(context: Context) = synchronized(this) {
        if (editionHistory == null) {
            editionHistory = ServerEditionHistory(java.io.File(context.applicationContext.noBackupFilesDir, "server-editions"))
        }
        application = context.applicationContext as? com.vortx.android.VortXApplication
        if (metaPrefs == null) metaPrefs = context.applicationContext.getSharedPreferences(META_PREFS, Context.MODE_PRIVATE)
        if (tokenStore == null) {
            val store = SecureTokenStore(context.applicationContext, TOKEN_PREFS)
            tokenStore = store
            val prefs = checkNotNull(metaPrefs)
            // Only finish already-journalled operations. Never mount or rewrite legacy records.
            val legacy = MetadataFile(prefs, "")
            val unbound = ConfirmedMediaServerMetadata(
                readPersisted = legacy::readMetadataSnapshot,
                writePersisted = legacy::writeMetadataSnapshot,
            )
            recoverUnboundJournals(unbound, store)
        }
    }

    internal val hasUnboundServers: Boolean get() = runCatching {
        val raw = metaPrefs?.getString("records", null)
        raw != null && JSONArray(raw).length() > 0
    }.getOrDefault(true)

    /** The account observer retires memory on sign-out. Tokens, metadata and crash recovery
     * are partitioned by durable account, independently of this session's rotating generation. */
    internal fun activateAccount(owner: SessionOwnerSnapshot?) = synchronized(this) {
        val next = owner as? SessionOwnerSnapshot.Account
        if (mountedAccount == next) return@synchronized
        if (mountedAccount != null) forgetWatchedPermissions()
        mountedAccount = null
        records = emptyList()
        metadataState = null
        accountKeys = MediaServerAccountKeys.forOwner(next)
        val allow = accountKeys?.let { keys ->
            try {
                metaPrefs?.getBoolean(keys.metadata + "homePosters", true)
            } catch (_: ClassCastException) {
                false
            }
        } == true
        _homePosters.value = HomePosters(allow, _homePosters.value.revision + 1)
        _refused.value = emptyMap()
        // Storage corruption cannot tear down the shared account/Watch Next observer
        // or publish the previous account's providers under a replacement account.
        try {
            mountAccount(next, accountKeys)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            records = emptyList()
            metadataState = null
            accountKeys = null
            rebuildProviders(publishOwner = null)
        }
    }

    private fun mountAccount(next: SessionOwnerSnapshot.Account?, keys: MediaServerAccountKeys?) {
        if (keys != null) {
            val prefs = application?.getSharedPreferences(ACCOUNTS_PREFS, Context.MODE_PRIVATE)
            if (prefs != null) {
                metadataState = confirmedStores.getOrPut(keys.metadata) {
                    val file = MetadataFile(prefs, keys.metadata)
                    ConfirmedMediaServerMetadata(
                        readPersisted = file::readMetadataSnapshot,
                        writePersisted = { snapshot -> accountFileWrites.commit { file.writeMetadataSnapshot(snapshot) } },
                    )
                }
                confirmedMetadata()?.let { snapshot ->
                    records = snapshot.records
                    val state = checkNotNull(metadataState)
                    tokenStore?.let { recoverJournals(state, it, keys::token, keys::backup, keys.plexToken) }
                }
            }
        }
        rebuildProviders(publishOwner = next.takeIf { keys != null })
    }

    // MARK: - Public state

    /** Only a settled primary-account viewer can activate server grants on this device. */
    internal fun viewer(): PlaybackOwnerToken? {
        val owner = PlaybackOwnerEpoch.capture() ?: return null
        val store = ProfileStore.sharedOrNull() ?: return null
        val roster = store.pickerRoster.value ?: return null
        val active = store.active ?: return null
        if (!serverProfileEligible(active, store.needsPicker || roster.needsSelection) ||
            store.profiles !== roster.profiles || active.id != roster.activeID ||
            roster.account != mountedAccount || application?.ownsMediaServerRoster(roster) != true) return null
        return owner.takeIf { it.isActive && store.pickerRoster.value === roster }
    }

    val hasServers: Boolean get() = records.isNotEmpty() && viewer() != null

    /// A snapshot of the connected servers, newest first, for the settings screen.
    internal fun servers(expected: PlaybackOwnerToken?): List<MediaServerRecord> = synchronized(this) {
        if (expected == null || viewer() !== expected) return@synchronized emptyList()
        records.map { if (it.id in providerState.activeIds) it else it.copy(needsReauth = true) }
    }

    internal fun watchPreference(id: UUID, expectedViewer: ServerSettingsViewer, boundary: Long,
                                 profileId: String? = null): JellyfinWatchPreference? = synchronized(this) {
        val viewer = ProfileStore.sharedOrNull()?.active ?: return@synchronized null
        if (!watchProfileEligible(viewer, pending = false)) return@synchronized null
        val profile = viewer.id
        if (profileId != null && profileId != profile) return@synchronized null
        val record = records.singleOrNull { it.id == id && it.kind == MediaServerKind.JELLYFIN && !it.needsReauth }
            ?: return@synchronized null
        val base = MediaServerResolve.normalizedBase(record.urls.firstOrNull()) ?: return@synchronized null
        if (!base.startsWith("https://", ignoreCase = true)) return@synchronized null
        val prefs = metaPrefs ?: return@synchronized null
        val key = accountKeys?.watchKey(record, profile) ?: return@synchronized null
        val app = application ?: return@synchronized null
        val mount = WeakReference(ProfileStore.sharedOrNull()?.pickerRoster?.value?.mount ?: return@synchronized null)
        val generation = providerState.generation
        if (boundary != configurationBoundary.value || id !in providerState.activeIds) return@synchronized null
        // This gate also runs under the native history monitor. Never take the account manager
        // lock there or retain a session or a credential-bearing provider in the playback task.
        JellyfinWatchPreference(prefs, key) proof@{
            val store = ProfileStore.sharedOrNull() ?: return@proof false
            val roster = store.pickerRoster.value ?: return@proof false
            val active = store.active ?: return@proof false
            generation == providerState.generation && boundary == configurationBoundary.value &&
                id !in refused.value && profile == active.id && roster.account == mountedAccount &&
                watchProfileEligible(active, store.needsPicker || roster.needsSelection) &&
                store.profiles === roster.profiles && active.id == roster.activeID && roster.mount === mount.get() &&
                app.nativeStreamingAccounts().isPickerMountCurrent(roster.mount, roster.account) &&
                app.syncManager?.sessionOwnerPresentation?.value == roster.account &&
                expectedViewer.matches(PlaybackOwnerEpoch.capture(), store.preparedPlaybackAccess) &&
                store.pickerRoster.value === roster
        }
    }

    private fun forgetWatchedPermissions(id: UUID? = null) {
        val prefs = metaPrefs ?: return
        val prefix = (accountKeys?.watchPrefix ?: return) + if (id == null) "" else "$id."
        val edit = prefs.edit()
        prefs.all.keys.filter { it.startsWith(prefix) }.forEach { edit.remove(it) }
        edit.apply()
    }

    /// A stable per-install id used as the Jellyfin/Emby `DeviceId` and (separately) the Plex client id.
    /// Persisted so a Plex token (anchored to the client id) survives relaunches.
    val deviceId: String get() = stableId(DEVICE_ID_KEY)
    val plexClientId: String get() = stableId(PLEX_CLIENT_KEY)

    private fun stableId(key: String): String {
        val prefs = metaPrefs
        val existing = prefs?.getString(key, null)
        if (!existing.isNullOrEmpty()) return existing
        val generated = UUID.randomUUID().toString()
        prefs?.edit()?.putString(key, generated)?.apply()
        return generated
    }

    // MARK: - Mutations (connect / disconnect)

    /// Record a freshly-connected server: stash its token (+ the Plex account token) in the encrypted store,
    /// prepend the metadata, persist, and rebuild the providers. Idempotent by id.
    internal fun add(
        expectedViewer: ServerSettingsViewer,
        record: MediaServerRecord,
        token: String,
        plexAccountToken: String? = null,
    ): MediaServerAddResult =
        synchronized(this) {
            if (!expectedViewer.current()) return@synchronized MediaServerAddResult.NOT_CONNECTED
            if (token.isBlank()) return@synchronized MediaServerAddResult.NOT_CONNECTED
            val store = tokenStore ?: return@synchronized MediaServerAddResult.NOT_CONNECTED
            val current = confirmedMetadata()
                ?: return@synchronized MediaServerAddResult.NOT_CONNECTED
            if (current.pendingAdds.any { it.serverId == record.id }) {
                return@synchronized MediaServerAddResult.RECOVERY_PENDING
            }

            val tokenKey = tokenKey(record.id)
            val backupKey = addBackupKey(record.id)
            val preparation = prepareMediaServerAddCredentials(
                store = store,
                tokenKey = tokenKey,
                backupKey = backupKey,
                token = checkNotNull(accountKeys).boundCredential(record, token),
                plexAccountTokenKey = plexTokenKey,
                plexAccountToken = plexAccountToken,
            )
            val values = when (preparation) {
                is MediaServerAddCredentialPreparation.Ready -> preparation.values
                MediaServerAddCredentialPreparation.Unavailable ->
                    return@synchronized MediaServerAddResult.NOT_CONNECTED
                MediaServerAddCredentialPreparation.RecoveryPending ->
                    return@synchronized MediaServerAddResult.RECOVERY_PENDING
            }

            val rollback = MediaServerAddJournal(
                serverId = record.id,
                disposition = MediaServerAddDisposition.ROLLBACK,
            )
            val rollbackSnapshot = current.copy(
                pendingAdds = listOf(rollback) + current.pendingAdds,
            )
            if (!persistRepositoryState(rollbackSnapshot)) {
                return@synchronized MediaServerAddResult.NOT_CONNECTED
            }

            if (!store.set(values)) {
                return@synchronized if (finishAddJournal(rollback)) {
                    MediaServerAddResult.NOT_CONNECTED
                } else {
                    MediaServerAddResult.RECOVERY_PENDING
                }
            }

            val committed = rollback.copy(disposition = MediaServerAddDisposition.COMMITTED)
            val nextRecords = listOf(record) + records.filter { it.id != record.id }
            val committedSnapshot = rollbackSnapshot.copy(
                records = nextRecords,
                pendingRemovals = rollbackSnapshot.pendingRemovals - record.id,
                pendingAdds = rollbackSnapshot.pendingAdds.map {
                    if (it.serverId == record.id) committed else it
                },
            )
            if (!persistRepositoryState(committedSnapshot)) {
                resolveMediaServerAddCredentials(
                    store = store,
                    tokenKey = tokenKey,
                    backupKey = backupKey,
                    plexAccountTokenKey = plexTokenKey,
                    disposition = MediaServerAddDisposition.ROLLBACK,
                )
                return@synchronized MediaServerAddResult.RECOVERY_PENDING
            }

            forgetWatchedPermissions(record.id)
            records = nextRecords
            _refused.value -= record.id
            rebuildProviders()
            finishAddJournal(committed)
            MediaServerAddResult.CONNECTED
        }

    /// Forget a server: drop its token and metadata, persist, rebuild the providers.
    internal fun remove(id: UUID, expectedViewer: ServerSettingsViewer): MediaServerRemovalResult = synchronized(this) {
        if (!expectedViewer.current() || records.none { it.id == id }) return@synchronized MediaServerRemovalResult.UNCHANGED
        val store = tokenStore ?: return@synchronized MediaServerRemovalResult.UNCHANGED
        val current = confirmedMetadata()
            ?: return@synchronized MediaServerRemovalResult.UNCHANGED
        val nextRecords = records.filter { it.id != id }
        val pending = current.pendingRemovals + id
        completeMediaServerRemoval(
            publishRemoval = {
                if (!persistRepositoryState(
                        current.copy(
                            records = nextRecords,
                            pendingRemovals = pending,
                        ),
                    )
                ) {
                    false
                } else {
                    forgetWatchedPermissions(id)
                    records = nextRecords
                    _refused.value -= id
                    rebuildProviders()
                    true
                }
            },
            clearCredential = { store.clear(tokenKey(id)) },
            finishCleanup = {
                val latest = confirmedMetadata() ?: return@completeMediaServerRemoval false
                persistRepositoryState(latest.copy(pendingRemovals = pending - id))
            },
        )
    }

    internal fun recoverUnboundJournals(metadata: ConfirmedMediaServerMetadata, store: CredentialStoreAccess) {
        recoverJournals(
            metadata, store,
            tokenKey = { "vortx.mediaserver.$it.token" },
            backupKey = { "vortx.mediaserver.$it.addRollback.previous" },
            plexKey = "vortx.mediaserver.plexAccount.token",
        )
    }

    private fun recoverJournals(
        metadata: ConfirmedMediaServerMetadata,
        store: CredentialStoreAccess,
        tokenKey: (UUID) -> String,
        backupKey: (UUID) -> String,
        plexKey: String,
    ) {
        fun confirmed() = (metadata.read() as? MediaServerMetadataRead.Available)?.snapshot
        fun resumePendingAdds() {
            val pending = confirmed()?.pendingAdds ?: return
            resumeMediaServerAddJournals(
                journals = pending,
                resolveCredentials = { journal ->
                    resolveMediaServerAddCredentials(
                        store, tokenKey(journal.serverId), backupKey(journal.serverId), plexKey, journal.disposition,
                    )
                },
                publishRemaining = { remaining ->
                    val latest = confirmed() ?: return@resumeMediaServerAddJournals false
                    metadata.publish(latest.copy(pendingAdds = remaining))
                },
            )
        }

        fun resumePendingRemovals() {
            val latest = confirmed() ?: return
            val protectedIds = latest.records.mapTo(mutableSetOf()) { it.id }
            // A still-pending rollback can restore this token on restart. Retain the
            // removal until the corresponding add journal is durably resolved.
            latest.pendingAdds.mapTo(protectedIds) { it.serverId }
            resumeMediaServerRemovals(
                pendingIds = latest.pendingRemovals,
                activeIds = protectedIds,
                clearCredential = { store.clear(tokenKey(it)) },
                publishPending = { ids -> metadata.publish(latest.copy(pendingRemovals = ids)) },
            )
        }

        resumePendingAdds()
        resumePendingRemovals()
    }

    private fun finishAddJournal(journal: MediaServerAddJournal): Boolean {
        val store = tokenStore ?: return false
        if (!resolveMediaServerAddCredentials(
                store = store,
                tokenKey = tokenKey(journal.serverId),
                backupKey = addBackupKey(journal.serverId),
                plexAccountTokenKey = plexTokenKey,
                disposition = journal.disposition,
            )
        ) {
            return false
        }
        val latest = confirmedMetadata() ?: return false
        return persistRepositoryState(
            latest.copy(
                pendingAdds = latest.pendingAdds.filter { it.serverId != journal.serverId },
            ),
        )
    }

    /// A late denial must not revoke a replacement login. Discard only this server's rows.
    /// A 403 is an access decision, never sufficient proof of device exclusion or login expiry.
    internal fun refused(id: UUID, generation: Long, viewer: PlaybackOwnerToken, status: Int,
                         settings: ServerSettingsViewer? = null) = synchronized(this) {
        if (settings?.current() == false || this.viewer() !== viewer || generation != catalogState.generation ||
            id !in providerState.activeIds || status != 401 && status != 403) return@synchronized
        _refused.value += id to status
        if (status == 401) markNeedsReauth(id)
        _configurationBoundary.value += 1
    }

    private fun markNeedsReauth(id: UUID) {
        // Called from concurrent provider fan-out coroutines (off the main thread), so serialize the
        // copy-on-write against a second server failing at the same instant.
        val idx = records.indexOfFirst { it.id == id }
        if (idx < 0 || records[idx].needsReauth) return
        if (records[idx].kind == MediaServerKind.JELLYFIN) forgetWatchedPermissions(id)
        val next = records.toMutableList().also { it[idx] = it[idx].copy(needsReauth = true) }
        val current = confirmedMetadata() ?: return
        if (persistRepositoryState(current.copy(records = next))) {
            records = next
        }
    }

    // MARK: - Lookup (coordinator)

    /** Capture viewer, profile permission and exact provider objects once for this title and its retries. */
    internal fun lookup(detailId: String, season: Int?, episode: Int?, title: String, year: Int?): MediaServerLookup? {
        val viewer = viewer() ?: return null
        val profile = ProfileStore.sharedOrNull()?.preparedPlaybackAccess ?: return null
        val snapshot = providerState
        val configs = catalogState
        val servers = servers(viewer)
        // Used under the native session monitor as well as in the player. Keep the recheck scalar.
        fun current() = viewer.isActive && ProfileStore.sharedOrNull()?.preparedPlaybackAccess === profile &&
            configs.generation == snapshot.generation && providerState === snapshot
        if (!current() || servers.isEmpty()) return null
        val targets = servers.mapIndexed { index, record ->
            val provider = snapshot.providers.singleOrNull { it.id == record.id }?.provider
            val config = configs.configs.singleOrNull { it.id == record.id && it.kind == record.kind }
            val label = if (servers.count { it.kind == record.kind } == 1) record.kind.label
                else "${record.kind.label} · ${index + 1}"
            fun blocked() = when {
                refused.value[record.id] == 403 -> MediaServerLookup.Stage.DENIED
                record.needsReauth || record.id in refused.value || provider == null || config == null ->
                    MediaServerLookup.Stage.RECONNECT
                else -> null
            }
            fun refuse(status: Int) {
                if (current()) refused(record.id, snapshot.generation, viewer, status)
            }
            MediaServerLookup.Target(label, ::blocked, ::refuse) {
                checkNotNull(provider)
                checkNotNull(config)
                var missed = false
                val hits = provider.editionsByImdb(detailId, season, episode) {
                    currentCoroutineContext().ensureActive()
                    missed = true
                    if (title.isNotEmpty() && current() && blocked() == null)
                        provider.editionsByTitle(title, year, season, episode, detailId)
                    else emptyList()
                }
                currentCoroutineContext().ensureActive()
                if (hits.isEmpty() && !missed) throw MediaServerProviderException.Unsupported
                val latest = providerState
                fenceMediaServerHits(snapshot.generation, latest.generation, latest.activeIds, hits)
                    .filter { it.serverId == record.id && it.kind == config.kind && current() && blocked() == null }
                    .map { hit ->
                        MediaServerSelection(config, hit, current = { current() && blocked() == null },
                            refusal = ::refuse, conversionOwner = {
                                val store = ProfileStore.sharedOrNull()
                                store != null && store.preparedPlaybackAccess === profile &&
                                    watchProfileEligible(store.active, store.needsPicker || store.pickerRoster.value?.needsSelection != false)
                            })
                    }
            }
        }
        return MediaServerLookup(targets, ::current)
    }

    /// Public source rows carry opaque identities only. The resolver retains each transport privately.
    fun buildGroups(hits: List<MediaServerHit>): List<StreamGroup> {
        if (hits.isEmpty()) return emptyList()
        val order = mutableListOf<UUID>()
        val byServer = linkedMapOf<UUID, Pair<String, MutableList<StreamSource>>>()
        for (hit in hits) {
            val source = synthetic(hit)
            val entry = byServer.getOrPut(hit.serverId) {
                order.add(hit.serverId)
                (hit.serverName.ifEmpty { "My Server" }) to mutableListOf()
            }
            entry.second.add(source)
        }
        return order.mapNotNull { id ->
            val (name, streams) = byServer[id] ?: return@mapNotNull null
            if (streams.isEmpty()) null else StreamGroup(addon = name, streams = streams,
                pinOrigin = com.vortx.android.sources.SourcePinOrigin.local("mediaserver:" + id))
        }
    }

    internal fun synthetic(hit: MediaServerHit): StreamSource {
        val descParts = buildList {
            add("Direct Play")
            hit.plexStack?.let { add(it.count.toString() + " parts") }
            add("Media3 only · private server login")
            hit.container?.takeIf { it.isNotEmpty() }?.let { add(it) }
            hit.sizeBytes?.takeIf { it > 0 }?.let { add(byteSize(it)) }
            hit.videoRange?.let { add(it) }
            hit.videoProfile?.let { add(it) }
            if (hit.hasAlternateCuts) add("Resume needs a matching version")
        }
        // The file name carries remux/HDR/codec tags the ranker parses; the resolution feeds its quality
        // label. Stable identity deliberately excludes the locator, credential and human labels.
        val file = serverFileLabel(hit.fileName) ?: serverFileLabel(hit.name) ?: "Server file"
        val title = listOfNotNull(hit.editionLabel?.takeUnless { it == file }, file).joinToString(" · ")
        val legacyId = "${hit.serverId}\u0000${hit.itemId}\u0000${hit.mediaSourceId.orEmpty()}"
        // Jellyfin and Emby already included the media-source id. Plex needs both Media and Part.
        val identity = if (hit.kind == MediaServerKind.PLEX && hit.editionId != null)
            "$legacyId\u0000${hit.editionId}\u0000${hit.plexStack?.rowKey ?: hit.partId}" else legacyId
        val quality = hit.resolution?.let { "${it}p" }
        val rowId = "server-${hit.kind.wire}-" + UUID.nameUUIDFromBytes(identity.toByteArray())
        val source = StreamSource(
            id = rowId,
            serverDecoderRow = rowId.takeIf { hit.kind == MediaServerKind.JELLYFIN && hit.decoderMatch },
            addon = hit.serverName.ifEmpty { "My Server" },
            title = title,
            description = descParts.joinToString(" · "),
            quality = quality,
            isTorrent = false,
            isMediaServer = true,
            vortxProvider = hit.serverId.toString(),
        )
        // Only one identified server file has a meaningful full-file rate. Never use a quality tier,
        // catalogue runtime, advertised bitrate or total bytes across multiple parts.
        val height = hit.height?.takeIf { it > 0 } ?: return source
        val bytes = hit.sizeBytes?.takeIf { it > 0L } ?: return source
        if (hit.partCount != 1 || hit.editionId.isNullOrBlank() || hit.partId.isNullOrBlank()) return source
        return source.copy(measurement = SourceMeasurement.File(
            source.id, hit.serverId.toString(), hit.type, height, bytes, hit.durationMs?.takeIf { it > 0L },
            hit.durationTicks,
        ))
    }

    private fun byteSize(bytes: Long): String {
        if (bytes <= 0) return ""
        // Locale.US so the decimal separator is always '.', matching StreamRanking's size regex (a comma
        // decimal in some locales would make the ranker + the size label miss the value).
        val gb = bytes / 1_073_741_824.0
        if (gb >= 1.0) return String.format(java.util.Locale.US, "%.1f GB", gb)
        val mb = bytes / 1_048_576.0
        return String.format(java.util.Locale.US, "%.0f MB", mb)
    }

    // MARK: - Providers (coordinator build)

    private fun rebuildProviders(publishOwner: SessionOwnerSnapshot.Account? = mountedAccount) {
        val store = tokenStore
        val next = records.mapNotNull { r ->
            if (r.needsReauth || r.id in _refused.value) return@mapNotNull null
            val token = accountKeys?.credentialFor(r, store?.confirmedString(tokenKey(r.id))).orEmpty()
            if (token.isEmpty()) return@mapNotNull null
            val base = r.urls.firstOrNull() ?: return@mapNotNull null
            val config = MediaServerConfig(
                kind = r.kind,
                baseUrl = base,
                apiKey = token,
                userId = r.userId,
                id = r.id,
                displayName = r.name,
                urls = r.urls,
                deviceId = deviceId,
            )
            val provider: MediaServerProvider = when (r.kind) {
                MediaServerKind.JELLYFIN, MediaServerKind.EMBY -> JellyfinProvider(config)
                MediaServerKind.PLEX -> PlexProvider(config, plexClientId)
            }
            config to ServerProvider(r.id, provider)
        }
        val generation = providerState.generation + 1L
        providerState = ProviderState(
            generation = generation,
            providers = next.map { it.second },
            activeIds = next.mapTo(linkedSetOf()) { it.second.id },
        )
        // Catalog callers need the same exact credential/config generation as playback lookup. Publish the
        // immutable snapshot before the boundary tick so collectors can never observe a new generation with
        // the old account's configs. Tokens remain process-memory only and never enter logs or plain prefs.
        catalogState = CatalogSnapshot(generation, next.map { it.first })
        mountedAccount = publishOwner
        _configurationBoundary.value += 1
    }

    private fun tokenKey(id: UUID): String = checkNotNull(accountKeys).token(id)
    private fun addBackupKey(id: UUID): String = checkNotNull(accountKeys).backup(id)

    // MARK: - Persistence

    private fun encodeRecords(source: List<MediaServerRecord>): String {
        val arr = JSONArray()
        for (r in source) {
            val o = JSONObject()
                .put("id", r.id.toString())
                .put("name", r.name)
                .put("kind", r.kind.wire)
                .put("urls", JSONArray(r.urls))
                .put("userId", r.userId)
                .put("addedAt", r.addedAtMillis)
                .put("needsReauth", r.needsReauth)
            r.machineId?.let { o.put("machineId", it) }
            arr.put(o)
        }
        return arr.toString()
    }

    private fun confirmedMetadata(): MediaServerMetadataSnapshot? =
        (metadataState?.read() as? MediaServerMetadataRead.Available)?.snapshot

    private fun persistRepositoryState(next: MediaServerMetadataSnapshot): Boolean =
        metadataState?.publish(next) ?: false

    // Only the two fixed metadata files are opened, so backup policy can name both.
    // The empty prefix is reserved for journal-only recovery of unbound legacy links.
    internal class MetadataFile(private val prefs: SharedPreferences, private val prefix: String) {
        private val RECORDS_KEY = prefix + "records"
        private val PENDING_REMOVALS_KEY = prefix + "pendingRemovals"
        private val PENDING_ADDS_KEY = prefix + "pendingAdds"

        fun writeMetadataSnapshot(snapshot: MediaServerMetadataSnapshot): Boolean =
            runCatching {
                prefs.edit()
                    .apply { if (prefix.isNotEmpty()) putString(RECORDS_KEY, encodeRecords(snapshot.records)) }
                    .putStringSet(
                        PENDING_REMOVALS_KEY,
                        snapshot.pendingRemovals.mapTo(linkedSetOf()) { it.toString() },
                    )
                    .putString(PENDING_ADDS_KEY, encodePendingAdds(snapshot.pendingAdds))
                    .commit()
            }.getOrDefault(false)

        fun readMetadataSnapshot(): MediaServerMetadataRead =
            try {
                val records = prefs.getString(RECORDS_KEY, null)
                    ?.let(::decodeRecords)
                    ?: if (prefs.contains(RECORDS_KEY)) {
                        return MediaServerMetadataRead.Unavailable
                    } else {
                        emptyList()
                    }
                val pendingRemovals = linkedSetOf<UUID>()
                for (value in prefs.getStringSet(PENDING_REMOVALS_KEY, emptySet()).orEmpty()) {
                    val id = runCatching { UUID.fromString(value) }.getOrNull()
                        ?: return MediaServerMetadataRead.Unavailable
                    pendingRemovals += id
                }
                val pendingAdds = prefs.getString(PENDING_ADDS_KEY, null)
                    ?.let(::decodePendingAdds)
                    ?: if (prefs.contains(PENDING_ADDS_KEY)) {
                        return MediaServerMetadataRead.Unavailable
                    } else {
                        emptyList()
                    }
                MediaServerMetadataRead.Available(
                    MediaServerMetadataSnapshot(
                        records = records,
                        pendingRemovals = pendingRemovals,
                        pendingAdds = pendingAdds,
                    ),
                )
            } catch (_: Exception) {
                MediaServerMetadataRead.Unavailable
            }
    }

    private fun decodeRecords(raw: String): List<MediaServerRecord>? {
        val array = runCatching { JSONArray(raw) }.getOrNull() ?: return null
        val decoded = ArrayList<MediaServerRecord>(array.length())
        for (index in 0 until array.length()) {
            decoded += array.optJSONObject(index)?.let(::parseRecord) ?: return null
        }
        return decoded.sortedByDescending { it.addedAtMillis }
    }

    private fun encodePendingAdds(pending: List<MediaServerAddJournal>): String {
        val array = JSONArray()
        pending.forEach { journal ->
            array.put(
                JSONObject()
                    .put("serverId", journal.serverId.toString())
                    .put("disposition", journal.disposition.wire),
            )
        }
        return array.toString()
    }

    private fun decodePendingAdds(raw: String): List<MediaServerAddJournal>? {
        val array = runCatching { JSONArray(raw) }.getOrNull() ?: return null
        val decoded = ArrayList<MediaServerAddJournal>(array.length())
        val ids = hashSetOf<UUID>()
        for (index in 0 until array.length()) {
            val obj = array.optJSONObject(index) ?: return null
            val id = runCatching { UUID.fromString(obj.optString("serverId")) }.getOrNull()
                ?: return null
            val disposition = MediaServerAddDisposition.fromWire(obj.optString("disposition"))
                ?: return null
            if (!ids.add(id)) return null
            decoded += MediaServerAddJournal(id, disposition)
        }
        return decoded
    }

    private fun parseRecord(o: JSONObject): MediaServerRecord? {
        val id = runCatching { UUID.fromString(o.optString("id")) }.getOrNull() ?: return null
        val kind = MediaServerKind.fromWire(o.optString("kind")) ?: return null
        val urlsArr = o.optJSONArray("urls") ?: JSONArray()
        val urls = (0 until urlsArr.length()).mapNotNull { urlsArr.optString(it).takeIf { s -> s.isNotEmpty() } }
        if (urls.isEmpty()) return null
        return MediaServerRecord(
            id = id,
            name = o.optString("name").takeIf { it.isNotEmpty() } ?: kind.label,
            kind = kind,
            urls = urls,
            userId = o.optString("userId"),
            machineId = o.optString("machineId").takeIf { it.isNotEmpty() },
            addedAtMillis = o.optLong("addedAt", System.currentTimeMillis()),
            needsReauth = o.optBoolean("needsReauth", false),
        )
    }
}

/** Existing logins belong to the primary account. An independent profile cannot inherit them. */
internal fun serverProfileEligible(active: UserProfile?, pending: Boolean): Boolean =
    !pending && active != null && !active.isKids && (active.isOwner || !active.usesOwnAccount)

/** Shared profiles can play a server file, but must never export their own history to its owner. */
internal fun watchProfileEligible(active: UserProfile?, pending: Boolean): Boolean =
    active?.isOwner == true && serverProfileEligible(active, pending)

internal fun fenceMediaServerHits(
    startGeneration: Long,
    currentGeneration: Long,
    activeIds: Set<UUID>,
    hits: List<MediaServerHit>,
): List<MediaServerHit> {
    if (startGeneration != currentGeneration) return emptyList()
    return hits.filter { it.serverId in activeIds }
}

internal fun resumeMediaServerRemovals(
    pendingIds: Set<UUID>,
    activeIds: Set<UUID>,
    clearCredential: (UUID) -> Boolean,
    publishPending: (Set<UUID>) -> Boolean,
): Set<UUID> {
    var remaining = pendingIds
    for (id in pendingIds) {
        if (id in activeIds || !clearCredential(id)) continue
        val next = remaining - id
        if (publishPending(next)) remaining = next
    }
    return remaining
}

enum class MediaServerRemovalResult {
    REMOVED,
    UNCHANGED,
    CLEANUP_PENDING,
}

internal fun completeMediaServerRemoval(
    publishRemoval: () -> Boolean,
    clearCredential: () -> Boolean,
    finishCleanup: () -> Boolean,
): MediaServerRemovalResult {
    if (!publishRemoval()) return MediaServerRemovalResult.UNCHANGED
    if (!clearCredential()) return MediaServerRemovalResult.CLEANUP_PENDING
    if (!finishCleanup()) return MediaServerRemovalResult.CLEANUP_PENDING
    return MediaServerRemovalResult.REMOVED
}
