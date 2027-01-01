package com.vortx.android.profile

import android.content.Context
import android.content.SharedPreferences
import com.vortx.android.VortXApplication
import com.vortx.android.data.AddonTombstones
import com.vortx.android.home.HomeRailPreferences
import com.vortx.android.ui.profilepicker.isPickerRosterCurrent
import com.vortx.android.engine.AccountFileLocalPresence
import com.vortx.android.engine.VortxNativeOwner
import com.vortx.android.engine.VortxNativeSession
import com.vortx.android.sync.LibraryTombstones
import com.vortx.android.sync.NativeSettingsFence
import com.vortx.android.sync.SessionOwnerSnapshot
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import com.vortx.android.engine.StreamRanking
import com.vortx.android.engine.NativeSourceBadges
import com.vortx.android.ui.badges.BadgePatch
import com.vortx.android.ui.badges.NativeBadgeRecord
import com.vortx.android.ui.badges.BadgeMirror
import com.vortx.android.model.MetaItem
import com.vortx.android.model.TrackPreferences
import com.vortx.android.model.TrackPreferencesStore
import com.vortx.android.player.SubtitleStyle
import com.vortx.android.sources.SourcePreferencesStore
import com.vortx.android.sources.SourceType
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import kotlinx.coroutines.delay
import org.json.JSONArray

internal fun preparedProfileChanged(before: UserProfile?, after: UserProfile?, pickerBefore: Boolean, pickerAfter: Boolean): Boolean =
    before?.id != after?.id || before?.isKids != after?.isKids || before?.pin != after?.pin || pickerBefore != pickerAfter

/** Only an admitted content surface can start this launch-local continuity. A cold
 * multi-profile roster, a pending handoff and an unshown single profile cannot. */
internal class SingleProfileUse {
    private var viewer: PickerLaunchSelection? = null
    val active get() = viewer != null

    fun presented(shown: AdmittedPickerRoster, current: AdmittedPickerRoster?) {
        if (shown === current && !shown.selectionPending && !shown.launchConfirmed &&
            shown.profiles.singleOrNull()?.id == shown.activeID)
            viewer = PickerLaunchSelection(shown.account, shown.activeID)
    }

    fun retain(previous: AdmittedPickerRoster?, mount: Any?, account: SessionOwnerSnapshot.Account?,
               profiles: List<UserProfile>, activeID: String?, pending: Boolean): Boolean {
        val admitted = viewer ?: return false
        val keep = previous != null && admitted.matches(previous.account, previous.activeID) &&
            !previous.needsSelection && !pending && previous.sameViewer(mount, account, profiles, activeID)
        if (!keep) viewer = null
        return keep
    }
}

/** One process lane for actual direct profile, overlay and tombstone writes. */
internal object RestoreProfileDirectWriters {
    internal class Reservation {
        @Volatile var revoked = false
    }

    private val lock = Any()
    @Volatile private var held: Reservation? = null
    private var activeWriters = 0

    fun reserve(): Reservation? = synchronized(lock) {
        if (held != null || activeWriters != 0) null else Reservation().also { held = it }
    }

    fun isHeld(): Boolean = held != null

    fun requireCurrent(original: Reservation) {
        check(held === original && !original.revoked) { "Local profile Restore exclusion retired" }
    }

    fun release(original: Reservation) = synchronized(lock) {
        check(held === original) { "Local profile Restore reservation changed" }
        held = null
    }

    fun begin(): Boolean = synchronized(lock) {
        if (held != null) false else {
            activeWriters++
            true
        }
    }

    fun end() = synchronized(lock) {
        check(activeWriters > 0)
        activeWriters--
        Unit
    }

    inline fun <T> write(action: () -> T): T {
        check(begin()) { "Local profile changes are busy during backup Restore" }
        return try { action() } finally { end() }
    }

    /** Account retirement must complete. Revoke before publishing any transition, retaining the
     * original reservation until its operation drains. The callback runs outside the gate monitor. */
    fun <T> retirement(action: () -> T): T {
        synchronized(lock) {
            held?.revoked = true
            activeWriters++
        }
        return try { action() } finally { end() }
    }
}

internal fun activateProfileInOrder(
    transitionHome: () -> Unit,
    applyPlayback: () -> Unit,
    activateOverlay: () -> Unit,
    reloadDependants: () -> Unit,
    publishProfile: () -> Unit,
    rebuildBoard: () -> Unit,
) {
    transitionHome()
    applyPlayback()
    activateOverlay()
    reloadDependants()
    publishProfile()
    rebuildBoard()
}

internal enum class PlaylistScopeTransition { PROJECTION_REFRESH, AUTHORITY_BOUNDARY }

/** Immutable, already-admitted scalar witness for playlist receipt ownership decisions. */
internal data class PlaylistScopeEvidence(
    val selectedID: String?, val profileID: String?, val accountSlot: String, val usesEngineHistory: Boolean,
    val nativeAccountID: String?, val nativeAccountGeneration: Long?, val credentialEpoch: Long?,
)

internal fun playlistScopeTransition(
    before: PlaylistScopeEvidence, after: PlaylistScopeEvidence,
): PlaylistScopeTransition {
    val positivelyKnown = !before.selectedID.isNullOrBlank() && !before.profileID.isNullOrBlank() &&
        !before.accountSlot.isBlank() && !before.nativeAccountID.isNullOrBlank() && before.nativeAccountGeneration != null &&
        !after.selectedID.isNullOrBlank() && !after.profileID.isNullOrBlank() && !after.accountSlot.isBlank() &&
        !after.nativeAccountID.isNullOrBlank() && after.nativeAccountGeneration != null
    return if (positivelyKnown && before == after) PlaylistScopeTransition.PROJECTION_REFRESH
    else PlaylistScopeTransition.AUTHORITY_BOUNDARY
}

/**
 * The profile roster and the active selection, the Android port of Apple `ProfileStore`
 * (`app/SourcesShared/Profiles.swift`). The roster persists as JSON in [SharedPreferences] (the direct
 * analogue of Apple's `UserDefaults`), under Apple's EXACT keys and living in the shared `vortx_settings`
 * file so it rides the same cross-device settings-backup blob as the other stores. Each own-account
 * profile keeps its Stremio token in its own slot; the pre-profiles primary slot serves every shared
 * profile.
 *
 * This is the LINCHPIN foundation the sync engine, realtime, and Trakt mirrors (next waves) build on,
 * and that per-profile watch / prefs / ranking key off. It ports the hard-won roster-merge guards
 * (union-never-shrink, owner-singleton, dup-Main / delete-resurrection) faithfully; see the WHY
 * comments; do NOT simplify them.
 *
 * SINGLETON: Apple has `ProfileStore.shared`; Android needs a `Context` for [SharedPreferences], so
 * [init] is called once from `VortXApplication.onCreate` (the same pattern `MediaServerRepository.init`
 * uses) and the rest of the app reads [shared] / [sharedOrNull].
 *
 * SEAMS (default no-op) the sync/auth/theme waves wire without touching this file: [onRosterPush]
 * (schedule a roster push), [onApplyTheme] (push appearance into the theme layer), [tokenProvider]
 * (resolve a per-profile token slot), plus the [WatchOverlayStore] push seams.
 *
 * RELOAD HOOKS: on every profile switch / sync fold, [notifySwitchListeners] fires the registered
 * listeners; the engine repository registers `{ SourcePreferences.reload(); SourcePin.reload() }`,
 * and `SourcePinStore` reads [activeProfileId] for its per-profile key, so per-profile source-ranking
 * isolation becomes real the moment a switch happens.
 */
class ProfileStore private constructor(context: Context) {
    private val appContext: Context = context.applicationContext
    private val prefs: SharedPreferences =
        appContext.getSharedPreferences(PREFS_FILE, Context.MODE_PRIVATE)

    private val overlay = WatchOverlayStore(prefs)
    private val restoreProfileGeneration = AtomicLong()
    private val restoreSelectionWriters = AtomicInteger()

    private fun noteRestoreProfileWrite() {
        restoreProfileGeneration.updateAndGet { if (it == Long.MAX_VALUE) it else it + 1 }
    }

    private fun <T> withDirectProfileWrite(action: () -> T): T = RestoreProfileDirectWriters.write {
        ContinueWatchingOwnerGate.serialized { action() }
    }

    // ---- Observable-ish state (plain fields; callers on the main thread, mirroring Apple's @Published) ----

    // A picker open and close can coalesce without an activeProfile emission. Publish the
    // existing anonymous lifetime so mounted consumers can recheck their own eligibility.
    // Renames and appearance changes keep it stable. PIN data never enters the flow.
    private val preparedProfileToken = MutableStateFlow(Any())
    internal val preparedPlaybackChanges = preparedProfileToken.asStateFlow()
    internal val preparedPlaybackAccess: Any?
        get() = preparedProfileToken.value.takeIf { active != null && !needsPicker }

    var profiles: List<UserProfile> = emptyList()
        private set(value) {
            noteRestoreProfileWrite()
            // Compare only the selected identity/binding, never the whole preference/roster DTO.
            val changesOwner = captureActiveProfileBinding(field, activeID) != captureActiveProfileBinding(value, activeID)
            val before = active
            val pickerBefore = needsPicker
            if (changesOwner) com.vortx.android.player.PlaybackOwnerEpoch.transition { field = value }
            else field = value
            if (preparedProfileChanged(before, active, pickerBefore, needsPicker)) preparedProfileToken.value = Any()
        }
    var activeID: String? = null
        private set(value) {
            noteRestoreProfileWrite()
            if (field != value) com.vortx.android.player.PlaybackOwnerEpoch.transition { field = value }
            else field = value
        }

    private val _activeProfile = MutableStateFlow<UserProfile?>(null)
    val activeProfile = _activeProfile.asStateFlow()

    private val badgeMirror = BadgeMirror()
    private var acceptedBadges: NativeBadgeRecord? = null

    // Revoke on a roster policy change even when the public profile fields compare equal.
    // The viewer token is a state-only check, safe inside existing account admission.
    @Volatile private var acceptedAdult: Pair<VortxNativeOwner, Any>? = null

    private fun publishAdult(owner: VortxNativeOwner?) {
        val session = nativeProjectionMount as? VortxNativeSession
        val viewer = session?.addonViewer?.value
        val next = if (owner != null && session != null && viewer != null && session.sourceGenerationMatches(owner))
            owner to viewer else null
        val previous = acceptedAdult
        acceptedAdult = next
        if (previous?.first?.profileID != next?.first?.profileID) preparedProfileToken.value = Any()
    }

    internal fun isUnrestrictedAdult(roster: AdmittedPickerRoster): Boolean {
        val (owner, viewer) = acceptedAdult ?: return false
        val session = roster.mount as? VortxNativeSession ?: return false
        val selected = active ?: return false
        return roster === pickerRoster.value && session === nativeProjectionMount && roster.profiles === profiles &&
            roster.account == acknowledgedNativeAccount && !roster.needsSelection && !needsPicker &&
            owner.scope.accountID.equals("account.${roster.account.id}", ignoreCase = true) &&
            owner.profileID == roster.activeID && selected.id == roster.activeID && !selected.isKids && !selected.hasPin &&
            session.addonViewer.value === viewer
    }

    internal val sourceBadges get() = badgeMirror.active

    /** The original picker, owner, profile revision and local choice must all still agree. */
    internal fun saveSourceBadges(roster: AdmittedPickerRoster, expected: NativeBadgeRecord,
                                  change: BadgePatch, live: () -> Boolean) = withDirectProfileWrite {
        fun current() = live() && _pickerRoster.value === roster && roster.mount === nativeProjectionMount &&
            activeID == expected.id && active?.isKids == false && !needsPicker && sourceBadges.value === expected
        check(current())
        val updated = checkNotNull(nativeGateway).saveBadges(roster.mount, expected, change, ::current)
        // Re-selecting an existing native value must also update a locally restored colour.
        if (current() && updated.badges?.acknowledges(change) == true) {
            badgeMirror.projectEdit(prefs, roster, change)
        }
        applyNativeProjection(updated)
    }

    private val _pickerRoster = MutableStateFlow<AdmittedPickerRoster?>(null)
    internal val pickerRoster = _pickerRoster.asStateFlow()
    private var launchSelection: PickerLaunchSelection? = null
    private val singleProfileUse = SingleProfileUse()
    private var pickedThisLaunch: Boolean = false
        set(value) {
            val pickerBefore = needsPicker
            field = value
            if (pickerBefore != needsPicker) preparedProfileToken.value = Any()
        }
    /** An admitted selection is not a completed account handoff, including on a one-profile device. */
    @Volatile internal var selectionPending: Boolean = false
        set(value) {
            // A selection lifecycle transition cannot be stranded by an old Restore.
            RestoreProfileDirectWriters.retirement {
                restoreSelectionWriters.incrementAndGet()
                try {
                    noteRestoreProfileWrite()
                    val changed = field != value
                    field = value
                    if (changed) preparedProfileToken.value = Any()
                } finally {
                    restoreSelectionWriters.decrementAndGet()
                }
            }
        }

    /**
     * Durable cross-device delete tombstones: profile ids the user has DELETED. The app owns this set so
     * a deleted profile can never be resurrected by a peer device's union-merge or a stale pre-delete
     * cloud blob. The owner id is never tombstoned.
     */
    var deletedProfileIDs: Set<String> = emptySet()
        private set(value) { noteRestoreProfileWrite(); field = value }

    internal fun profileContentPresented(roster: AdmittedPickerRoster) {
        if (!selectionPending && roster.mount === nativeProjectionMount && roster.account == acknowledgedNativeAccount &&
            roster.profiles === profiles && roster.activeID == activeID)
            singleProfileUse.presented(roster, _pickerRoster.value)
    }

    // Run before changing profiles. Opening the picker even briefly would retire the
    // running player's prepared access before the new roster could be published.
    private fun retainSingleViewer(account: SessionOwnerSnapshot.Account?, next: List<UserProfile>, id: String?) {
        if (singleProfileUse.active)
            pickedThisLaunch = singleProfileUse.retain(_pickerRoster.value, nativeProjectionMount,
                account, next, id, selectionPending)
    }

    private fun publishPickerRoster(
        account: SessionOwnerSnapshot.Account?, projection: NativeProfileGateway.Projection? = null,
    ) = publishPickerRoster(account, projection, ownPinEdit = false)

    private fun publishPickerRoster(
        account: SessionOwnerSnapshot.Account?, projection: NativeProfileGateway.Projection?, ownPinEdit: Boolean,
    ) {
        val mount = nativeProjectionMount
        val selected = active
        if (!ownPinEdit) retainSingleViewer(account, profiles, activeID)
        if (mount == null || account == null || selected == null) {
            // A replacement session is unavailable until it publishes its own admitted
            // roster. Only an explicit launch choice can be checked again on that mount.
            if (mount != null || selectionPending) launchSelection = null
            _pickerRoster.value = null
            badgeMirror.publish(prefs, null, null)
            return
        }
        val previous = _pickerRoster.value
        val sameViewer = previous?.sameViewer(mount, account, profiles, selected.id) == true
        val access = (mount as? VortxNativeSession)?.pickerAccess
        if (previous != null && !sameViewer) preparedProfileToken.value = Any()
        launchSelection = launchSelection?.renewed(account, selected.id, access, previous, sameViewer, ownPinEdit, selectionPending)
        val confirmed = launchSelection != null
        val continued = singleProfileUse.active && profiles.size > 1
        pickedThisLaunch = confirmed || continued
        val roster = if (previous != null && sameViewer && previous.profiles === profiles &&
            previous.selectionPending == selectionPending &&
            previous.launchConfirmed == confirmed && previous.viewerContinues == continued) previous else AdmittedPickerRoster(
                mount, account, profiles, selected.id, selectionPending, confirmed, continued)
        // Include remote removals. Only a complete, authenticated roster can retire local choices.
        if (previous?.account != account || previous.profiles !== profiles) {
            com.vortx.android.home.HomeRailPreferences.shared(appContext)
                .retainRecommendations(account.id, account.generation, profiles)
        }
        // A native ceiling may change without any public roster changes. A missing or stale
        // playback receipt by itself denies access but is never a reason to discard saved work.
        val restricted = projection != null && projection.activeID == selected.id &&
            projection.adultOwner == null && projection.profiles == profiles
        if (previous?.account != account || previous.profiles !== profiles || restricted) {
            retainPlayerPreferences(account, profiles, if (restricted) setOf(selected.id) else emptySet())
        }
        badgeMirror.publish(prefs, roster, acceptedBadges?.takeIf { NativeSourceBadges.enabled })
        if (previous?.account != account || previous.profiles !== profiles) {
            com.vortx.android.home.HomeRailPreferences.shared(appContext).retainMoviePlays(account.id, account.generation, profiles)
        }
        _pickerRoster.value = roster
    }

    internal fun completePickerSelection() {
        val roster = checkNotNull(_pickerRoster.value)
        check(selectionPending && roster.profiles === profiles &&
            roster.sameViewer(nativeProjectionMount, acknowledgedNativeAccount, profiles, activeID))
        launchSelection = PickerLaunchSelection(roster.account, roster.activeID)
        selectionPending = false
        publishPickerRoster(roster.account)
    }

    // ---- Seams ----

    /** Schedule a cross-device roster push after a genuine edit. Wired by the sync wave. */
    var onRosterPush: (List<UserProfile>) -> Unit = {}

    /** Push a profile's appearance (accent, OLED, text scale) into the theme layer. Wired by the theme wave. */
    var onApplyTheme: (UserProfile) -> Unit = {}

    private fun publishActiveProfile() {
        _activeProfile.value = active
        _activeProfile.value?.let(onApplyTheme)
    }

    /** Resolve the token stored in a per-profile keychain/keystore slot. Wired by the auth wave. */
    var tokenProvider: (slot: String) -> String? = { null }

    /**
     * Rebuild the Home board after a per-profile prefs apply (Home is per-profile: it hides this
     * profile's disabled add-ons). Mirrors Apple `applyPlayback`'s trailing `CoreBridge.rebuildBoardRows`.
     * Default no-op; the engine/UI wave wires it.
     */
    var onRebuildBoard: () -> Unit = {}

    private val switchListeners = mutableListOf<() -> Unit>()
    private val homeTransitionListeners = mutableListOf<() -> Unit>()
    private val playlistScopeListeners = mutableListOf<(PlaylistScopeTransition) -> Unit>()
    private var applyingDiscoveryProjection = false
    private val continueWatchingMigration = ContinueWatchingMigrationCheckpoint<com.vortx.android.sync.SessionOwnerSnapshot.Account>()
    private var acknowledgedNativeAccount: com.vortx.android.sync.SessionOwnerSnapshot.Account? = null
        set(value) { noteRestoreProfileWrite(); field = value }
    private var acknowledgedNativeTraktEpoch: Long? = null

    // ---- Derived reads ----

    val active: UserProfile? get() = profiles.firstOrNull { it.id == activeID }
    val needsPicker: Boolean get() = selectionPending || (profiles.size > 1 && !pickedThisLaunch)

    /**
     * The active profile id string, in Apple's canonical uppercase form. `SourcePinStore` reads this for
     * its per-profile key; falls back to the owner id so a pre-roster read is still deterministic.
     */
    val activeProfileId: String get() = active?.id ?: UserProfile.OWNER_ID

    /** Whether the ACTIVE profile is a Kids profile. Read at ranking-snapshot build time so the ranker's
     *  Kids content guard (hard-hide adult/junk + Avoid words always DROP, never merely demote) engages,
     *  mirroring Apple `ProfileStore.activeIsKids()` feeding `StreamRanking.passesUserFilters`. */
    val activeIsKids: Boolean get() = active?.isKids == true

    /**
     * Whether the active profile reads/writes the engine (account) history (owner or own-account) or its
     * private overlay (every other shared profile). The split every watch path must respect. Mirrors
     * Apple `activeUsesEngineHistory`.
     */
    val activeUsesEngineHistory: Boolean get() = true

    private var nativeGateway: NativeProfileGateway? = null
    private var applyingNativeAccountSettings = false
    internal fun <T> withoutNativePreferenceCapture(action: () -> T): T = RestoreProfileDirectWriters.write {
        val previous = applyingNativeAccountSettings
        applyingNativeAccountSettings = true
        try { action() } finally { applyingNativeAccountSettings = previous }
    }
    private var nativeProjectionRequest = 0L
        set(value) { noteRestoreProfileWrite(); field = value }
    private var nativeProjectionMount: Any? = null
        set(value) { noteRestoreProfileWrite(); field = value }
    private var initialNativeMigrationProfile: UserProfile? = null
        set(value) { noteRestoreProfileWrite(); field = value }
    private data class NativeProjectionBasis(
        val ownerRevision: Long,
        val profiles: List<UserProfile>, val activeID: String?,
        val previous: UserProfile?,
        val checkpoint: ContinueWatchingMigrationCheckpoint.State<com.vortx.android.sync.SessionOwnerSnapshot.Account>,
        val account: com.vortx.android.sync.SessionOwnerSnapshot.Account?, val traktEpoch: Long?,
        val flatSourcePresent: Boolean, val legacyEnabled: Boolean,
    )
    private data class NativeProjectionEffects(
        val account: com.vortx.android.sync.SessionOwnerSnapshot.Account?, val traktEpoch: Long?,
        val checkpoint: ContinueWatchingMigrationCheckpoint.State<com.vortx.android.sync.SessionOwnerSnapshot.Account>,
        val clearLegacy: Boolean,
        val providerRevision: Long,
        val legacyAcknowledgement: NativeLegacyAcknowledgement?,
    )
    private data class NativeLegacyAcknowledgement(
        val account: com.vortx.android.sync.SessionOwnerSnapshot.Account, val profileID: String,
        val traktEpoch: Long, val discovery: ProfileDiscoveryPreferences,
    )

    /** Bootstrap remains suspended until a current projection is installed. Expensive captures and
     * durable legacy migration run on IO; plain host fields and preference listeners stay on Main. */
    internal suspend fun attachNativeGateway(gateway: NativeProfileGateway, mountIdentity: Any, forceSettings: Boolean = false) {
        check(RestoreProfileDirectWriters.begin()) { "Local profile changes are busy during backup Restore" }
        try { attachNativeGatewayAsWriter(gateway, mountIdentity, forceSettings) }
        finally { RestoreProfileDirectWriters.end() }
    }

    private suspend fun attachNativeGatewayAsWriter(gateway: NativeProfileGateway, mountIdentity: Any, forceSettings: Boolean) {
        val request = withContext(Dispatchers.Main) {
            ContinueWatchingOwnerGate.serialized {
                if (nativeProjectionMount !== mountIdentity) {
                    val initial = nativeProjectionMount == null
                    if (initial) initialNativeMigrationProfile = active ?: initialNativeMigrationProfile
                    clearNativeProjectionAsWriter(retireLegacy = !initial, retireMigration = !initial)
                }
                nativeGateway = gateway
                nativeProjectionMount = mountIdentity
                ++nativeProjectionRequest
            }
        }
        var legacyAcknowledgement: NativeLegacyAcknowledgement? = null
        var attempt = 0
        while (true) {
            currentCoroutineContext().ensureActive()
            val basis = withContext(Dispatchers.Main) {
                ContinueWatchingOwnerGate.serialized { revision ->
                    if (nativeProjectionRequest != request) null else NativeProjectionBasis(
                        revision, profiles, activeID, active ?: initialNativeMigrationProfile, continueWatchingMigration.snapshot(),
                        acknowledgedNativeAccount, acknowledgedNativeTraktEpoch,
                        prefs.contains(com.vortx.android.home.CONTINUE_WATCHING_SOURCE_KEY),
                        prefs.getBoolean(com.vortx.android.integrations.ScrobbleService.KEY_TRAKT_CONTINUE_WATCHING, false))
                }
            } ?: return
            var effects: NativeProjectionEffects? = null
            val prepared = withContext(Dispatchers.IO) {
                val operation = currentCoroutineContext()
                gateway.prepareProjection(mountIdentity) { value ->
                    operation.ensureActive()
                    effects = prepareNativeProjection(gateway, value, basis, legacyAcknowledgement)
                }
            }
            effects?.legacyAcknowledgement?.let { legacyAcknowledgement = it }
            var recoveryRequired = false
            val published = withContext(Dispatchers.Main) {
                ContinueWatchingOwnerGate.serialized { revision ->
                    if (nativeProjectionRequest != request) return@serialized true
                    // A host switch/edit during capture must obtain its own worker snapshot. No native
                    // read, secure credential capture or migration write is allowed below this line.
                    if (revision != basis.ownerRevision || profiles != basis.profiles || activeID != basis.activeID ||
                        continueWatchingMigration.snapshot() != basis.checkpoint ||
                        prefs.contains(com.vortx.android.home.CONTINUE_WATCHING_SOURCE_KEY) != basis.flatSourcePresent ||
                        prefs.getBoolean(com.vortx.android.integrations.ScrobbleService.KEY_TRAKT_CONTINUE_WATCHING, false) != basis.legacyEnabled)
                        return@serialized false
                    var installed = false
                    prepared.publishIfCurrent {
                        val currentEffects = checkNotNull(effects)
                        if (com.vortx.android.integrations.NativeProviderAccess.revision.value == currentEffects.providerRevision) {
                            if (prepared.requiresRecovery) {
                                // Keep the exact qualified witness/pending edit even when the native
                                // save made its checkpoint uncertain. Do not publish a success roster.
                                continueWatchingMigration.restore(currentEffects.checkpoint)
                                recoveryRequired = true
                            } else applyPreparedNativeProjection(prepared.projection, currentEffects, forceSettings)
                            installed = true
                        }
                    } && installed
                }
            }
            check(!recoveryRequired) { "Native profile checkpoint requires recovery" }
            if (published) return
            // Native updates may keep arriving. Bound full-state recaptures, retain durable data and
            // qualified witness, and let the existing startup/sync error surface offer a fresh retry.
            check(++attempt < 4) { "Native profile changed while loading. Retry this account." }
            delay(50L * attempt)
        }
    }

    internal suspend fun refreshNativeProjectionInBackground(forceSettings: Boolean = false) {
        val (gateway, mount) = withContext(Dispatchers.Main) {
            checkNotNull(nativeGateway) to checkNotNull(nativeProjectionMount)
        }
        attachNativeGateway(gateway, mount, forceSettings)
    }

    /** Worker-only transaction over a detached witness; no ProfileStore field or preference writes. */
    private fun prepareNativeProjection(gateway: NativeProfileGateway, value: NativeProfileGateway.Projection, basis: NativeProjectionBasis,
        previousAcknowledgement: NativeLegacyAcknowledgement?): NativeProjectionEffects {
        val checkpoint = ContinueWatchingMigrationCheckpoint<com.vortx.android.sync.SessionOwnerSnapshot.Account>().also { it.restore(basis.checkpoint) }
        val previous = basis.previous
        val incoming = value.profiles.firstOrNull { it.id == value.activeID }
        val providerRevision = com.vortx.android.integrations.NativeProviderAccess.revision.value
        val captured = com.vortx.android.integrations.NativeProviderAccess.capture(
            com.vortx.android.integrations.NativeProviderCredentials.GROUPS[0]) { value }
        val guard = checkNotNull(captured?.first?.takeIf { captured.second == value }) {
            "Native provider authority is unavailable. Retry this account."
        }
        val epoch = com.vortx.android.integrations.TraktAuth.profileProjectionEpoch(guard)
        var acknowledgement = previousAcknowledgement?.takeIf {
            it.account == guard.owner && it.traktEpoch == epoch && it.profileID == value.activeID && incoming?.discovery == it.discovery
        }
        var clearLegacy = previous != null && (previous.id != value.activeID || basis.account != guard.owner)
        if (clearLegacy) checkpoint.retire()
        if (checkpoint.witness == null && eligibleLegacyContinueWatchingMigration(previous, incoming, value.activeID,
                basis.flatSourcePresent, basis.legacyEnabled && !clearLegacy,
                sameContinueWatchingMigrationAuthority(basis.account, guard.owner, basis.traktEpoch, epoch))) {
            checkpoint.capture(value.activeID, guard.owner, checkNotNull(epoch))
        }
        checkpoint.attempt(incoming, value.activeID, guard.owner, epoch,
            save = { edited -> com.vortx.android.integrations.NativeProviderAccess.guarded(guard) {
                if (gateway.read() == value) gateway.save(edited, adding = false) else null
            } },
            authorityIsCurrent = { com.vortx.android.integrations.TraktAuth.profileProjectionEpochIsCurrent(guard, epoch) },
            readbackIsCurrent = { saved -> gateway.read() == saved },
        )?.let { saved ->
            acknowledgement = NativeLegacyAcknowledgement(guard.owner, saved.activeID, checkNotNull(epoch),
                checkNotNull(saved.profiles.first { it.id == saved.activeID }.discovery))
        }
        clearLegacy = clearLegacy || acknowledgement != null
        return NativeProjectionEffects(guard.owner, epoch, checkpoint.snapshot(), clearLegacy, providerRevision, acknowledgement)
    }

    private fun retainPlayerPreferences(
        account: SessionOwnerSnapshot.Account, next: List<UserProfile>, retired: Set<String>,
    ) {
        val file = com.vortx.android.player.captionFile(appContext)
        val liveSlots = next.filterNot { it.id in deletedProfileIDs }.associate { it.id to keychainAccount(it) }
        com.vortx.android.player.retainSoundPreferences(file, account.id, liveSlots)
        com.vortx.android.iptv.LiveTVPreferences.retainStationHistory(appContext, account.id, liveSlots.keys)
        val adults = com.vortx.android.player.sceneAdultIds(next, deletedProfileIDs + retired)
        TrackPreferencesStore.retainMediaChoices(appContext, account.id, liveSlots.filterKeys { it in adults })
        com.vortx.android.player.retainReadingGlossaries(file, account.id, account.generation,
            next.filter { it.id in adults }, ::keychainAccount)
        com.vortx.android.player.retainSceneCare(file, account.id, adults)
        com.vortx.android.downloads.retainOfflineOwners(file, account.id, account.generation, adults)
        com.vortx.android.ui.library.retainTripRules(file, account.id, next.filter { it.id in adults }.map {
            com.vortx.android.downloads.DownloadViewer.create(account.id, account.generation, it.id,
                keychainAccount(it), activeUsesEngineHistory)
        })
        com.vortx.android.player.retainCaptionLooks(file, appContext.noBackupFilesDir, account.id,
            next.mapTo(hashSetOf()) { it.id } - deletedProfileIDs,
            next.filter { it.id in adults }.associate { it.id to keychainAccount(it) })
        retired.forEach { id ->
            if (id !in liveSlots) com.vortx.android.player.forgetSavedSoundPreset(file, id, account.id)
            com.vortx.android.player.forgetCaptionLooks(file, id, account.id, appContext.noBackupFilesDir,
                personalOnly = next.any { it.id == id } && id !in deletedProfileIDs)
            com.vortx.android.ui.library.forgetTripRules(file, account.id, id)
            com.vortx.android.ui.episodes.forgetEpisodeOrders(appContext.noBackupFilesDir, account.id, id)
            com.vortx.android.player.subtitles.SeasonCaptionStore.removeViewer(appContext.noBackupFilesDir, account.id, id)
        }
    }

    private fun retireViewerPreferences(account: com.vortx.android.sync.SessionOwnerSnapshot.Account?, next: List<UserProfile>) {
        if (account == null || account != acknowledgedNativeAccount || account.id.isBlank() || profiles == next) return
        val retired = com.vortx.android.player.retiredPlayerProfiles(profiles, next)
        if (retired.isNotEmpty()) retainPlayerPreferences(account, next, retired)
        com.vortx.android.advisories.retiredAdvisoryProfiles(profiles, next).forEach { id ->
            com.vortx.android.advisories.forgetAdvisories(appContext, account.id, id)
            com.vortx.android.ui.library.forgetSeriesMixes(appContext.noBackupFilesDir, account.id, id)
            com.vortx.android.home.HomeRailPreferences.shared(appContext).discoverDraws.forget(account.id, account.generation, id)
            com.vortx.android.iptv.LiveTVPreferences.retireFixtures(appContext, account.id, id)
        }
    }

    /** Only the admitted immutable payload is consumed here. Switch listeners must schedule captures. */
    private fun applyPreparedNativeProjection(value: NativeProfileGateway.Projection, effects: NativeProjectionEffects, forceSettings: Boolean) {
        noteRestoreProfileWrite()
        val beforeBinding = captureActiveProfileBinding(profiles, activeID)
        val transition = playlistScopeTransition(
            playlistScopeEvidence(beforeBinding, acknowledgedNativeAccount, acknowledgedNativeTraktEpoch),
            playlistScopeEvidence(captureActiveProfileBinding(value.profiles, value.activeID), effects.account, effects.traktEpoch),
        )
        continueWatchingMigration.restore(effects.checkpoint)
        withoutNativePreferenceCapture {
            if (effects.clearLegacy) prefs.edit().putBoolean(com.vortx.android.integrations.ScrobbleService.KEY_TRAKT_CONTINUE_WATCHING, false).apply()
            if (forceSettings || profiles != value.profiles || activeID != value.activeID ||
                transition == PlaylistScopeTransition.AUTHORITY_BOUNDARY) {
                ContinueWatchingOwnerGate.transition(::captureActiveProfileBinding) {
                    retireViewerPreferences(effects.account, value.profiles)
                    retainSingleViewer(effects.account, value.profiles, value.activeID)
                    profiles = value.profiles; activeID = value.activeID
                    active?.let { activateProfileState(it, resetUnset = true, playlistTransition = transition) }
                        ?: run { notifyHomeTransitionListeners(); notifyPlaylistScopeListeners(transition) }
                }
            }
        }
        acknowledgedNativeAccount = effects.account; acknowledgedNativeTraktEpoch = effects.traktEpoch
        initialNativeMigrationProfile = null
        acceptedBadges = value.badges
        publishAdult(value.adultOwner)
        publishPickerRoster(effects.account, value)
    }
    internal fun refreshNativeProjection(forceSettings: Boolean = false) = withDirectProfileWrite {
        checkNotNull(nativeGateway).withCurrentProjection { current ->
            applyNativeProjectionLocked(current, forceSettings)
        }
    }
    internal fun clearNativeProjection(retireLegacy: Boolean = true, retireMigration: Boolean = true) =
        RestoreProfileDirectWriters.retirement { clearNativeProjectionAsWriter(retireLegacy, retireMigration) }

    private fun clearNativeProjectionAsWriter(retireLegacy: Boolean, retireMigration: Boolean) = ContinueWatchingOwnerGate.serialized {
        nativeProjectionRequest++
        nativeProjectionMount = null
        acceptedBadges = null
        publishAdult(null)
        ContinueWatchingOwnerGate.transition(::captureActiveProfileBinding) {
            if (retireMigration) {
                continueWatchingMigration.retire()
                acknowledgedNativeAccount = null; acknowledgedNativeTraktEpoch = null
                initialNativeMigrationProfile = null
            }
            if (retireLegacy) NativeSettingsFence.capture {
                val legacyKey = com.vortx.android.integrations.ScrobbleService.KEY_TRAKT_CONTINUE_WATCHING
                // An absent preference already means off. Keep a fresh settings backing untouched.
                if (prefs.contains(legacyKey)) prefs.edit().putBoolean(legacyKey, false).apply()
            }
            profiles = emptyList(); activeID = null; pickedThisLaunch = false
            selectionPending = false
            publishPickerRoster(null)
            notifyHomeTransitionListeners(); notifyPlaylistScopeListeners(PlaylistScopeTransition.AUTHORITY_BOUNDARY)
            publishActiveProfile(); notifySwitchListeners()
        }
    }
    private fun applyNativeProjection(value: NativeProfileGateway.Projection, forceSettings: Boolean = false) = ContinueWatchingOwnerGate.serialized {
        checkNotNull(nativeGateway).withProjection(value) { applyNativeProjectionLocked(value, forceSettings) }
    }
    private fun applyNativeProjectionLocked(value: NativeProfileGateway.Projection, forceSettings: Boolean,
                                            pinEditor: AdmittedPickerRoster? = null) {
        noteRestoreProfileWrite()
        var acknowledged = value
        val beforeBinding = captureActiveProfileBinding(profiles, activeID)
        val beforeAccount = acknowledgedNativeAccount
        val beforeTraktEpoch = acknowledgedNativeTraktEpoch
        val previous = active
        val incoming = value.profiles.firstOrNull { it.id == value.activeID }
        val capturedProvider = com.vortx.android.integrations.NativeProviderAccess.capture(
            // withProjection already validated this value and still holds Session/auth/mount admission.
            com.vortx.android.integrations.NativeProviderCredentials.GROUPS[0]) { value }
        val providerGuard = capturedProvider?.first?.takeIf { capturedProvider?.second == value }
        val traktEpoch = providerGuard?.let(com.vortx.android.integrations.TraktAuth::profileProjectionEpoch)
        if (previous != null && (previous.id != value.activeID || acknowledgedNativeAccount != providerGuard?.owner)) {
            continueWatchingMigration.retire()
            prefs.edit().putBoolean(com.vortx.android.integrations.ScrobbleService.KEY_TRAKT_CONTINUE_WATCHING, false).apply()
        }
        if (continueWatchingMigration.witness == null && eligibleLegacyContinueWatchingMigration(
            previous, incoming, value.activeID,
            prefs.contains(com.vortx.android.home.CONTINUE_WATCHING_SOURCE_KEY),
            prefs.getBoolean(com.vortx.android.integrations.ScrobbleService.KEY_TRAKT_CONTINUE_WATCHING, false),
            sameContinueWatchingMigrationAuthority(acknowledgedNativeAccount, providerGuard?.owner,
                acknowledgedNativeTraktEpoch, traktEpoch),
        )) {
            continueWatchingMigration.capture(value.activeID, checkNotNull(providerGuard).owner, checkNotNull(traktEpoch))
        }
        continueWatchingMigration.attempt(incoming, value.activeID, providerGuard?.owner, traktEpoch,
            save = { edited -> com.vortx.android.integrations.NativeProviderAccess.guarded(checkNotNull(providerGuard)) {
                if (nativeGateway?.read() == value) checkNotNull(nativeGateway).save(edited, adding = false) else null
            } },
            authorityIsCurrent = { providerGuard != null &&
                com.vortx.android.integrations.TraktAuth.profileProjectionEpochIsCurrent(providerGuard, traktEpoch) },
            readbackIsCurrent = { saved -> nativeGateway?.read() == saved },
        )?.let { saved ->
            acknowledged = saved
            prefs.edit().putBoolean(com.vortx.android.integrations.ScrobbleService.KEY_TRAKT_CONTINUE_WATCHING, false).apply()
        }
        val transition = playlistScopeTransition(
            playlistScopeEvidence(beforeBinding, beforeAccount, beforeTraktEpoch),
            playlistScopeEvidence(captureActiveProfileBinding(acknowledged.profiles, acknowledged.activeID), providerGuard?.owner, traktEpoch),
        )
        acceptedBadges = acknowledged.badges
        publishAdult(acknowledged.adultOwner)
        if (!forceSettings && profiles == acknowledged.profiles && activeID == acknowledged.activeID) {
            if (transition == PlaylistScopeTransition.AUTHORITY_BOUNDARY) notifyPlaylistScopeListeners(transition)
            acknowledgedNativeAccount = providerGuard?.owner; acknowledgedNativeTraktEpoch = traktEpoch
            publishPickerRoster(providerGuard?.owner, acknowledged)
            return
        }
        val ownPinEdit = pinEditor != null && pinEditor === _pickerRoster.value && pinEditor.mount === nativeProjectionMount &&
            pinEditor.account == providerGuard?.owner && pinEditor.activeID == acknowledged.activeID && !needsPicker
        ContinueWatchingOwnerGate.transition(::captureActiveProfileBinding) {
            retireViewerPreferences(providerGuard?.owner, acknowledged.profiles)
            if (!ownPinEdit) retainSingleViewer(providerGuard?.owner, acknowledged.profiles, acknowledged.activeID)
            profiles = acknowledged.profiles; activeID = acknowledged.activeID
            active?.let { activateProfileState(it, resetUnset = true, playlistTransition = transition) }
                ?: run { notifyHomeTransitionListeners(); notifyPlaylistScopeListeners(transition) }
            acknowledgedNativeAccount = providerGuard?.owner; acknowledgedNativeTraktEpoch = traktEpoch
        }
        publishPickerRoster(providerGuard?.owner, acknowledged, ownPinEdit)
    }

    /** State-only capture in the established CW -> native Session -> account admission order. */
    internal fun capturePlaybackOwner(
        original: com.vortx.android.player.PlaybackOwnerToken,
        expectedRevision: Long,
        allowLocalOnly: Boolean,
        accountRequired: Boolean,
        accountAdmission: ((() -> Boolean) -> Boolean)?,
    ): com.vortx.android.player.PlaybackOwnerToken? = ContinueWatchingOwnerGate.serialized { revision ->
        if (revision != expectedRevision || !original.isActive) return@serialized null
        var captured: com.vortx.android.player.PlaybackOwnerToken? = null
        val captureOnly: () -> Boolean = {
            captured = original.takeIf { com.vortx.android.player.PlaybackOwnerEpoch.isCurrent(it) }
            captured != null
        }
        val captureAccount: () -> Unit = {
            if (accountRequired) {
                if (accountAdmission?.invoke(captureOnly) != true) captured = null
            } else captureOnly()
            Unit
        }
        if (allowLocalOnly && activeID == null) {
            captureAccount()
        } else {
            val gateway = nativeGateway ?: return@serialized null
            try {
                val projection = gateway.read()
                // A native profile publication may precede the host projection. Never authorize
                // a new player against that stale host profile, even if its epoch is fresh.
                if (profiles != projection.profiles || activeID != projection.activeID) return@serialized null
                gateway.withProjection(projection) { captureAccount() }
            } catch (failure: Exception) {
                if (failure is kotlinx.coroutines.CancellationException) throw failure
                return@serialized null
            }
        }
        captured?.takeIf { it.isActive }
    }

    /** The token slot the rest of the app reads the session from right now. Mirrors Apple `activeKeychainAccount`. */
    val activeKeychainAccount: String get() = active?.let { keychainAccount(it) } ?: PRIMARY_TOKEN_ACCOUNT

    /**
     * The resolved profile binding before an ownership mutation starts. [selectedID] deliberately keeps
     * the raw selection as well as the resolved profile: after a roster removes the selected profile, the
     * public getters fall back to the owner defaults and can otherwise make a real transition look equal.
     */
    private data class ActiveProfileBinding(
        val selectedID: String?,
        val profileID: String?,
        val accountSlot: String,
        val usesEngineHistory: Boolean,
    )

    private fun captureActiveProfileBinding(): ActiveProfileBinding = captureActiveProfileBinding(profiles, activeID)
    private fun captureActiveProfileBinding(sourceProfiles: List<UserProfile>, selectedID: String?): ActiveProfileBinding {
        val profile = sourceProfiles.firstOrNull { it.id == selectedID }
        return ActiveProfileBinding(
            selectedID = selectedID,
            profileID = profile?.id,
            accountSlot = profile?.let(::keychainAccount) ?: PRIMARY_TOKEN_ACCOUNT,
            usesEngineHistory = profile?.usesEngineHistory ?: true,
        )
    }

    /**
     * The token slot for [profile]. The owner IS the primary account (always the primary slot, whatever
     * `usesOwnAccount` says; a synced roster once flipped that flag on the owner and "signed out" every
     * device). Mirrors Apple `keychainAccount(for:)`.
     */
    fun keychainAccount(profile: UserProfile): String = keychainAccount(profile.isOwner, profile.usesOwnAccount, profile.id)

    private fun keychainAccount(isOwner: Boolean, usesOwnAccount: Boolean, id: String): String = when {
        isOwner -> PRIMARY_TOKEN_ACCOUNT
        usesOwnAccount -> "$PRIMARY_TOKEN_ACCOUNT.$id"
        else -> PRIMARY_TOKEN_ACCOUNT
    }

    // ---- Watch overlay passthrough (owner path is engine-backed and routed elsewhere) ----

    /** The active overlay profile's live watch map (empty for the owner). */
    val watch: Map<String, WatchEntry> get() = overlay.watch
    fun continueWatching(): List<MetaItem> = overlay.continueWatching()
    fun libraryItems(): List<MetaItem> = overlay.libraryItems()
    fun resumeOffset(metaId: String, videoId: String, type: String) = overlay.resumeOffset(metaId, videoId, type)
    fun watchedVideoIds(metaId: String) = overlay.watchedVideoIds(metaId)
    fun recordProgress(metaId: String, videoId: String, positionSeconds: Double, durationSeconds: Double, name: String, type: String, poster: String?) =
        overlay.recordProgress(metaId, videoId, positionSeconds, durationSeconds, name, type, poster)
    fun setWatched(isWatched: Boolean, metaId: String, videoIds: List<String>, name: String, type: String, poster: String?) =
        overlay.setWatched(isWatched, metaId, videoIds, name, type, poster)
    fun markWatched(metaId: String, videoId: String, name: String, type: String, poster: String?) =
        overlay.markWatched(metaId, videoId, name, type, poster)
    fun addLibraryEntry(metaId: String, name: String, type: String, poster: String?) =
        overlay.addLibraryEntry(metaId, name, type, poster)
    fun finishedWatching(metaId: String) = overlay.finishedWatching(metaId)
    fun removeWatchEntry(metaId: String) = overlay.removeWatchEntry(metaId)

    /**
     * Execute one overlay operation for the explicitly captured profile. The shared owner monitor
     * prevents activation from changing between identity validation and the operation itself.
     */
    internal fun <T> withActiveOverlayProfile(
        expectedProfileId: String,
        block: (WatchOverlayStore) -> T,
    ): T = ContinueWatchingOwnerGate.serialized {
        val normalized = UserProfile.normalizeId(expectedProfileId)
        check(active?.id == normalized && !activeUsesEngineHistory) { "History overlay owner changed." }
        block(overlay)
    }

    /** The stored overlay for ANY profile (for the sync wave to emit each profile's CW/library). */
    fun watchEntries(profileId: String) = overlay.entries(profileId)
    fun applyRemoteOverlay(profileId: String, incoming: Map<String, WatchEntry>) {
        val engineBacked = profiles.firstOrNull { it.id == UserProfile.normalizeId(profileId) }?.usesEngineHistory ?: false
        overlay.applyRemoteOverlay(profileId, incoming, engineBacked)
    }
    /** Expose the overlay's sync seams so the sync wave can wire cloud push. */
    val watchOverlay: WatchOverlayStore get() = overlay

    // ---- Reload-hook registration (the switch listeners the earlier waves left seams for) ----

    /** Register a listener fired on every profile switch / sync fold. Idempotent per distinct listener. */
    fun addSwitchListener(listener: () -> Unit) {
        if (!switchListeners.contains(listener)) switchListeners.add(listener)
    }

    /**
     * Register a fail-closed Home boundary listener. It fires synchronously as soon as [activeID] or
     * the active profile's history identity changes, before playback preferences or a board rebuild.
     */
    fun addHomeTransitionListener(listener: () -> Unit) {
        if (!homeTransitionListeners.contains(listener)) homeTransitionListeners.add(listener)
    }

    /** Playlist-specific lifecycle: projection refresh preserves receipt authority; owner changes retire it. */
    internal fun addPlaylistScopeTransitionListener(listener: (PlaylistScopeTransition) -> Unit) {
        if (!playlistScopeListeners.contains(listener)) playlistScopeListeners.add(listener)
    }

    private fun notifyPlaylistScopeListeners(transition: PlaylistScopeTransition) =
        playlistScopeListeners.forEach { it(transition) }

    private fun playlistScopeEvidence(
        binding: ActiveProfileBinding,
        account: com.vortx.android.sync.SessionOwnerSnapshot.Account?,
        credentialEpoch: Long?,
    ): PlaylistScopeEvidence {
        return PlaylistScopeEvidence(binding.selectedID, binding.profileID, binding.accountSlot, binding.usesEngineHistory,
            account?.id, account?.generation, credentialEpoch)
    }

    internal var selectionRevision = 0L
        private set

    private fun notifyHomeTransitionListeners() {
        selectionRevision++
        homeTransitionListeners.forEach { it() }
    }
    private fun notifySwitchListeners() = switchListeners.forEach { it() }

    /**
     * Apply every active-profile mutation in privacy-safe order: first invalidate old Home permits,
     * then install the new preferences and watch overlay, then reload dependants and rebuild once.
     */
    private fun activateProfileState(
        profile: UserProfile, resetUnset: Boolean = false,
        playlistTransition: PlaylistScopeTransition = PlaylistScopeTransition.AUTHORITY_BOUNDARY,
    ) {
        activateProfileInOrder(
            transitionHome = { notifyHomeTransitionListeners(); notifyPlaylistScopeListeners(playlistTransition) },
            applyPlayback = {
                applyPlayback(profile, resetUnset = resetUnset, rebuildBoard = false)
                applyingDiscoveryProjection = true
                try {
                    ProfileDiscoveryPreferencesStore.apply(profile.discovery, resetUnset, prefs)
                } finally {
                    applyingDiscoveryProjection = false
                }
            },
            activateOverlay = { overlay.activate(profile.id, profile.usesEngineHistory) },
            reloadDependants = ::notifySwitchListeners,
            publishProfile = ::publishActiveProfile,
            rebuildBoard = onRebuildBoard,
        )
    }

    // ---- Lifecycle ----

    private fun bootstrap() {
        // The unscoped device-local roster is not authenticated account ownership evidence.
        profiles = emptyList(); activeID = null; publishActiveProfile()
    }

    // ---- Selection / CRUD ----

    /** Make [candidate] active: applies its prefs immediately and reports the account work left. Apple `select`. */
    fun select(candidate: UserProfile): SwitchOutcome = withDirectProfileWrite {
        check(profiles.firstOrNull { it.id == candidate.id } == candidate) { "Profile changed; unlock the current profile again" }
        capturePlaybackLocked()
        captureDiscoveryLocked()
        // Keep the route closed if the native change succeeds but the follow-up handoff cannot be captured.
        selectionPending = true
        publishPickerRoster(_pickerRoster.value?.account)
        applyNativeProjection(checkNotNull(nativeGateway).select(candidate.id))
        SwitchOutcome.SameAccount
    }

    private fun selectLocked(
        profile: UserProfile,
        before: ActiveProfileBinding,
        captureOutgoingPlayback: Boolean,
    ): SwitchOutcome {
        // FIRST, before activeID moves: fold the live flat-key state into the OUTGOING profile, so a
        // viewer's Settings filter edits (which bind straight to the flat keys) are not overwritten by the
        // resetUnset apply below. The equality guard keeps this a no-op when the roster already matches.
        if (captureOutgoingPlayback) {
            capturePlaybackLocked()
            captureDiscoveryLocked()
        }
        val selected = profiles.firstOrNull { it.id == profile.id } ?: profile
        activeID = selected.id
        continueWatchingMigration.retire()
        prefs.edit().putBoolean(com.vortx.android.integrations.ScrobbleService.KEY_TRAKT_CONTINUE_WATCHING, false).apply()
        pickedThisLaunch = true
        persist(touch = false)   // selection is per-device, not a roster edit
        activateProfileState(selected, resetUnset = true)
        val nowAccount = keychainAccount(selected)
        if (nowAccount == before.accountSlot) return SwitchOutcome.SameAccount
        val token = tokenProvider(nowAccount)
        return if (!token.isNullOrEmpty()) SwitchOutcome.SwitchAccount(token) else SwitchOutcome.NeedsSignIn
    }

    /** Freeze the selected, signed-in viewer when the creation editor opens. No picker fallback. */
    internal fun previewPreferenceCopy(
        draft: UserProfile, mount: Any, account: SessionOwnerSnapshot.Account, sourceID: String,
    ): ProfilePreferenceCopy? {
        val app = appContext as? VortXApplication ?: return null
        val manager = app.syncManager ?: return null
        val roster = pickerRoster.value ?: return null
        val access = preparedPlaybackAccess ?: return null
        val source = active ?: return null
        if (roster.mount !== mount || roster.account != account || source.id != sourceID ||
            !isUnrestrictedAdult(roster) || !app.isPickerRosterCurrent(manager, roster)) return null
        // The UI projection can lag a new PIN or Kids policy. Check the authenticated source before preview.
        val native = nativeGateway?.read() ?: return null
        if (!native.permitsAdult(roster, source)) return null
        val home = HomeRailPreferences.shared(app).homeLayout
        val owner = home.owner() ?: return null
        if (owner.access !== access || owner.account != account.id || owner.profile != source.id) return null
        val revision = home.revision.value
        return ProfilePreferenceCopy.capture(roster, source, draft, home.read(owner), native) {
            isUnrestrictedAdult(roster) && preparedPlaybackAccess === access &&
                activeID == sourceID && !needsPicker && app.isPickerRosterCurrent(manager, roster) &&
                home.revision.value == revision && home.isCurrent(owner)
        }
    }

    internal fun addWithPreferences(
        draft: UserProfile, preview: ProfilePreferenceCopy, groups: Set<ProfileCopyGroup>,
    ) = withDirectProfileWrite {
        val roster = checkNotNull(pickerRoster.value)
        val gateway = checkNotNull(nativeGateway)
        check(preview.current() && draft.id !in deletedProfileIDs && profiles.none { it.id == draft.id })
        gateway.withCurrentProjection { before ->
            check(preview.permitsSave(before, roster, checkNotNull(active)))
            HomeRailPreferences.shared(appContext).createWithLayout(roster.account.id, draft, preview, groups) { requested ->
                val saved = gateway.save(requested, adding = true)
                check(saved.activeID == before.activeID)
                applyNativeProjection(saved)
                profiles.single { it.id == requested.id }
            }
        }
    }

    fun add(profile: UserProfile) = withDirectProfileWrite {
        applyNativeProjection(checkNotNull(nativeGateway).save(profile, adding = true))
    }

    fun update(profile: UserProfile) = withDirectProfileWrite {
        val gateway = checkNotNull(nativeGateway)
        val roster = _pickerRoster.value
        val selected = active
        val session = roster?.mount as? VortxNativeSession
        if (roster == null || session == null || roster.needsSelection || needsPicker || selected == null ||
            selected.id != profile.id || selected.pin == profile.pin) {
            return@withDirectProfileWrite applyNativeProjection(gateway.save(profile, adding = false))
        }
        // Only this synchronous editor transaction may keep the chooser closed.
        // The session still retires the old player and prepared media on a PIN change.
        gateway.withCurrentProjection { before ->
            check(roster === _pickerRoster.value && before.activeID == profile.id &&
                roster.sameViewer(nativeProjectionMount, acknowledgedNativeAccount, before.profiles, before.activeID))
            val access = session.pickerAccess
            val saved = gateway.save(profile, adding = false)
            gateway.withProjection(saved) {
                val editor = roster.takeIf {
                    saved.activeID == profile.id && saved.profiles.singleOrNull { it.id == profile.id }?.let {
                        it.pin == profile.pin && it.isKids == selected.isKids
                    } == true && access?.onlyPinChanged(session.pickerAccess) == true
                }
                applyNativeProjectionLocked(saved, false, editor)
            }
        }
    }

    private fun updateLocked(profile: UserProfile, idx: Int, reactivateOverlay: Boolean) {
        val beforeBinding = captureActiveProfileBinding(profiles, activeID)
        profiles = profiles.toMutableList().also { it[idx] = profile }
        persist()
        if (profile.id == activeID) {
            if (reactivateOverlay) {
                val transition = playlistScopeTransition(
                    playlistScopeEvidence(beforeBinding, acknowledgedNativeAccount, acknowledgedNativeTraktEpoch),
                    playlistScopeEvidence(captureActiveProfileBinding(profiles, activeID), acknowledgedNativeAccount, acknowledgedNativeTraktEpoch),
                )
                activateProfileState(profile, playlistTransition = transition)
            } else {
                applyPlayback(profile)
                publishActiveProfile()
            }
        }
    }

    /**
     * Flip an add-on on/off for the ACTIVE profile. A local per-profile overlay, NOT an account change.
     * Mirrors Apple `toggleAddon`.
     */
    fun toggleAddon(base: String) {
        val profile = active ?: return
        val set = (profile.disabledAddons ?: emptyList()).toMutableSet()
        if (set.contains(base)) set.remove(base) else set.add(base)
        update(profile.copy(disabledAddons = if (set.isEmpty()) null else set.sorted()))
    }

    fun isAddonDisabledForActive(base: String): Boolean = (active?.disabledAddons ?: emptyList()).contains(base)

    /** Remove a profile (never the last one). Mirrors Apple `remove`. */
    fun remove(profile: UserProfile): SwitchOutcome? = withDirectProfileWrite {
        val priorityOwner = LastStreamStore.confirmedOwner()
        applyNativeProjection(checkNotNull(nativeGateway).remove(profile.id))
        com.vortx.android.model.TrackPreferencesStore.forgetPriorities(appContext, priorityOwner, profile.id)
        com.vortx.android.player.forgetCaptionLooks(com.vortx.android.player.captionFile(appContext), profile.id, priorityOwner,
            appContext.noBackupFilesDir)
        acknowledgedNativeAccount?.id?.takeIf { account ->
            account.isNotBlank() && profiles.none { it.id == profile.id }
        }?.let {
            com.vortx.android.home.HomeRailPreferences.shared(appContext).homeLayout.forget(it, profile.id)
            com.vortx.android.home.HomeRailPreferences.shared(appContext).continueShelf.forget(it, profile.id)
            com.vortx.android.ui.library.forgetSeriesMixes(appContext.noBackupFilesDir, it, profile.id)
            com.vortx.android.ui.episodes.forgetEpisodeBook(appContext.noBackupFilesDir, it, profile.id)
            com.vortx.android.downloads.DownloadCaptions.removeViewer(appContext.noBackupFilesDir,
                com.vortx.android.downloads.ServerDownloads.owner(it, profile.id))
        }
        com.vortx.android.player.forgetSavedSoundPreset(com.vortx.android.player.captionFile(appContext), profile.id, priorityOwner)
        com.vortx.android.player.forgetPlayerControls(com.vortx.android.player.captionFile(appContext), profile.id, priorityOwner)
        com.vortx.android.sources.forgetSourceShortlist(com.vortx.android.player.captionFile(appContext), profile.id, priorityOwner)
        com.vortx.android.player.forgetPlaybackAdvice(com.vortx.android.player.captionFile(appContext), profile.id, priorityOwner)
        com.vortx.android.ui.settings.forgetSettingsOrder(com.vortx.android.player.captionFile(appContext), profile.id, priorityOwner)
        // The removed profile's saved source, per-series subtitle choices and remembered source list chips must not
        // outlive it. The settings file refuses edits while an account Restore holds it; they then stay unreadable
        // to every other owner.
        try {
            LastStreamStore.forget(prefs, profile.id)
        } catch (_: NativeSettingsFence.RestoreFlatSettingsBusy) {
        }
        try {
            com.vortx.android.sources.SeriesSubtitleMemory.forget(prefs, profile.id)
        } catch (_: NativeSettingsFence.RestoreFlatSettingsBusy) {
        }
        try {
            com.vortx.android.sources.SourceQuickFilterMemory.forget(prefs, profile.id)
            com.vortx.android.sources.forgetSourcePatterns(prefs, priorityOwner, profile.id)
            com.vortx.android.ui.badges.forgetSourceBadges(prefs, profile.id)
        } catch (_: NativeSettingsFence.RestoreFlatSettingsBusy) {
        }
        com.vortx.android.player.subtitles.SubtitleTimingMemory.purgeProfile(prefs, profile.id)
        // Its Live TV favourites, recent channels and reminders go too: the next profile could take its id.
        com.vortx.android.iptv.LiveTVPreferences.forgetProfile(appContext, profile.id)
        SwitchOutcome.SameAccount
    }

    // ---- Per-profile playback preferences ----

    /**
     * The live flat-key filter values as a [PlaybackPrefs] snapshot. Filter, track-language and
     * subtitle-style fields are all read LIVE from the flat keys (so a capture folds a Settings edit);
     * a missing key falls back to [base] (or the device default) so a capture never wipes a value a
     * synced roster set. Mirrors the intent of Apple `currentPlaybackPrefs`, which reads every field
     * live off `UserDefaults`.
     */
    private fun currentPlaybackPrefs(base: PlaybackPrefs?): PlaybackPrefs {
        val lang = TrackPreferences.deviceLanguages.firstOrNull() ?: "en"
        return PlaybackPrefs(
            audioLang = prefs.getString(TrackPreferencesStore.KEY_AUDIO, null)
                ?.split(",")?.firstOrNull { it.isNotBlank() } ?: base?.audioLang ?: lang,
            subtitleLang = prefs.getString(TrackPreferencesStore.KEY_SUBTITLE, null)
                ?.split(",")?.firstOrNull { it.isNotBlank() } ?: base?.subtitleLang ?: lang,
            forcedPolicy = prefs.getString(TrackPreferencesStore.KEY_FORCED, null) ?: base?.forcedPolicy ?: "forced",
            // Subtitle style: read live (same Apple keys Android's SubtitleStyle reader consumes).
            subFont = prefs.getString(SubtitleStyle.KEY_FONT, null) ?: base?.subFont ?: DEFAULT_SUB_FONT,
            subSize = prefs.getString(SubtitleStyle.KEY_SIZE, null) ?: base?.subSize ?: DEFAULT_SUB_SIZE,
            subColor = prefs.getString(SubtitleStyle.KEY_COLOR, null) ?: base?.subColor ?: DEFAULT_SUB_COLOR,
            subBackground = prefs.getString(SubtitleStyle.KEY_BACKGROUND, null) ?: base?.subBackground ?: DEFAULT_SUB_BACKGROUND,
            subSizeScale = if (prefs.contains(SubtitleStyle.KEY_SIZE_SCALE))
                prefs.getFloat(SubtitleStyle.KEY_SIZE_SCALE, 1f).toDouble() else base?.subSizeScale,
            // Carried losslessly so a profile round-trip cannot erase an Apple-side preference.
            subBrightness = prefs.getString(SubtitleStyle.KEY_BRIGHTNESS, null) ?: base?.subBrightness,
            // The FULL resolved order (never null), like Apple's SourcePreferences.typeOrder. A null here
            // would diff against the default order applyPlayback writes, spuriously re-pushing the roster.
            sourceTypeOrder = readFullOrder(),
            useAddonOrder = prefs.getBoolean(SourcePreferencesStore.ADDON_ORDER_KEY, false),
            safetyMode = prefs.getString(SourcePreferencesStore.SAFETY_KEY, "off"),
            instantOnly = prefs.getBoolean(SourcePreferencesStore.INSTANT_ONLY_KEY, false),
            hideDeadTorrents = prefs.getBoolean(SourcePreferencesStore.HIDE_DEAD_KEY, false),
            hdrOnly = prefs.getBoolean(SourcePreferencesStore.HDR_ONLY_KEY, false),
            excludeAV1 = prefs.getBoolean(SourcePreferencesStore.EXCLUDE_AV1_KEY, false),
            excludeKeywords = prefs.getString(SourcePreferencesStore.EXCLUDE_KEY, ""),
            includeKeywords = prefs.getString(SourcePreferencesStore.INCLUDE_KEY, ""),
            keywordsAreRegex = prefs.getBoolean(SourcePreferencesStore.REGEX_KEY, false),
            maxResolution = prefs.getInt(SourcePreferencesStore.MAX_RESOLUTION_KEY, 0),
            titleMatchThreshold = prefs.getInt(SourcePreferencesStore.TITLE_MATCH_THRESHOLD_KEY, 0),
            maxFileSizeGB = prefs.getFloat(SourcePreferencesStore.MAX_FILE_SIZE_KEY, 0f).toDouble(),
            minResolution = prefs.getInt(SourcePreferencesStore.MIN_RESOLUTION_KEY, 0),
            hideUnknownResolution = prefs.getBoolean(SourcePreferencesStore.HIDE_UNKNOWN_RES_KEY, false),
            preferredAudioOnly = prefs.getBoolean(SourcePreferencesStore.PREFERRED_AUDIO_KEY, false),
            preferKeywords = prefs.getString(SourcePreferencesStore.PREFER_KEY, ""),
            avoidBehavior = prefs.getString(SourcePreferencesStore.AVOID_BEHAVIOR_KEY, "hide"),
            autoPickBest = prefs.getBoolean(SourcePreferencesStore.AUTO_PICK_BEST_KEY, false),
        )
    }

    /** The full resolved source-type order (all 5 types, media servers fronted), mirroring
     *  `SourcePreferencesStore.readOrder` exactly so a capture never diverges from an apply. Never empty. */
    private fun readFullOrder(): List<String> {
        val saved = prefs.getString(SourcePreferencesStore.ORDER_KEY, "").orEmpty()
            .split(",").mapNotNull { SourceType.fromStorage(it.trim()) }.toMutableList()
        if (saved.isNotEmpty() && !saved.contains(SourceType.MEDIA_SERVER)) saved.add(0, SourceType.MEDIA_SERVER)
        for (t in SourceType.allCases) if (!saved.contains(t)) saved.add(t)
        return saved.map { it.storageValue }
    }

    /**
     * Write [profile]'s per-profile filter preferences into the flat `SourcePreferences` keys the ranker
     * reads, plus the disabled-add-on + Kids mirrors. Mirrors Apple `applyPlayback`: `resetUnset`
     * distinguishes a real SWITCH (an unset field is written back to its documented default, so the new
     * profile never INHERITS the last one's filters) from a background sync fold (an unset field is left
     * as-is, so a peer's null can never wipe live keys at pull time). Every value type MATCHES the
     * `SourcePreferencesStore` getter (Int/Float/Bool/String) so a later read never throws a class-cast.
     */
    private fun applyPlayback(
        profile: UserProfile,
        resetUnset: Boolean = false,
        rebuildBoard: Boolean = true,
    ) {
        writeAddonKidsMirror(profile)
        val p = profile.playback
        val e = prefs.edit()
        val defaultOrder = SourceType.allCases.joinToString(",") { it.storageValue }

        if (p?.sourceTypeOrder != null) e.putString(SourcePreferencesStore.ORDER_KEY, p.sourceTypeOrder.joinToString(","))
        else if (resetUnset) e.putString(SourcePreferencesStore.ORDER_KEY, defaultOrder)
        applyBool(e, SourcePreferencesStore.ADDON_ORDER_KEY, p?.useAddonOrder, false, resetUnset)
        applyString(e, SourcePreferencesStore.SAFETY_KEY, p?.safetyMode, "off", resetUnset)
        applyBool(e, SourcePreferencesStore.INSTANT_ONLY_KEY, p?.instantOnly, false, resetUnset)
        applyBool(e, SourcePreferencesStore.HIDE_DEAD_KEY, p?.hideDeadTorrents, false, resetUnset)
        applyBool(e, SourcePreferencesStore.HDR_ONLY_KEY, p?.hdrOnly, false, resetUnset)
        applyBool(e, SourcePreferencesStore.EXCLUDE_AV1_KEY, p?.excludeAV1, false, resetUnset)
        applyString(e, SourcePreferencesStore.EXCLUDE_KEY, p?.excludeKeywords, "", resetUnset)
        applyString(e, SourcePreferencesStore.INCLUDE_KEY, p?.includeKeywords, "", resetUnset)
        applyBool(e, SourcePreferencesStore.REGEX_KEY, p?.keywordsAreRegex, false, resetUnset)
        applyInt(e, SourcePreferencesStore.MAX_RESOLUTION_KEY, p?.maxResolution, 0, resetUnset)
        applyInt(e, SourcePreferencesStore.TITLE_MATCH_THRESHOLD_KEY, p?.titleMatchThreshold, 0, resetUnset)
        applyFloat(e, SourcePreferencesStore.MAX_FILE_SIZE_KEY, p?.maxFileSizeGB, 0.0, resetUnset)
        applyInt(e, SourcePreferencesStore.MIN_RESOLUTION_KEY, p?.minResolution, 0, resetUnset)
        applyBool(e, SourcePreferencesStore.HIDE_UNKNOWN_RES_KEY, p?.hideUnknownResolution, false, resetUnset)
        applyBool(e, SourcePreferencesStore.PREFERRED_AUDIO_KEY, p?.preferredAudioOnly, false, resetUnset)
        applyString(e, SourcePreferencesStore.PREFER_KEY, p?.preferKeywords, "", resetUnset)
        applyString(e, SourcePreferencesStore.AVOID_BEHAVIOR_KEY, p?.avoidBehavior, "hide", resetUnset)
        applyBool(e, SourcePreferencesStore.AUTO_PICK_BEST_KEY, p?.autoPickBest, false, resetUnset)
        // ---- Track languages + forced policy (audit 09 A-19): the flat keys the player's track
        // auto-selection reads. Apple's roster stores ONE code per field; Android's flat keys store
        // comma-joined lists, so a profile code writes as a one-element list. Same reset contract as the
        // filters above: on a real SWITCH an unset field falls back to the documented device default so
        // the incoming profile never inherits the outgoing one's languages; on a sync fold a null leaves
        // the live keys untouched.
        val deviceLang = TrackPreferences.deviceLanguages.firstOrNull() ?: "en"
        applyString(e, TrackPreferencesStore.KEY_AUDIO, p?.audioLang, deviceLang, resetUnset)
        applyString(e, TrackPreferencesStore.KEY_SUBTITLE, p?.subtitleLang, deviceLang, resetUnset)
        applyString(e, TrackPreferencesStore.KEY_FORCED, p?.forcedPolicy, "forced", resetUnset)
        // ---- Subtitle style (audit 09 A-20): the SAME Apple keys + vocabulary Android's SubtitleStyle
        // reader consumes, so a synced Apple profile applies verbatim. sizeScale stores as a Float because
        // that is exactly what SubtitleStyle.current reads (clamped there too); subBrightness carries
        // through (the read side dims colorHex with it).
        applyString(e, SubtitleStyle.KEY_FONT, p?.subFont, DEFAULT_SUB_FONT, resetUnset)
        applyString(e, SubtitleStyle.KEY_SIZE, p?.subSize, DEFAULT_SUB_SIZE, resetUnset)
        applyString(e, SubtitleStyle.KEY_COLOR, p?.subColor, DEFAULT_SUB_COLOR, resetUnset)
        applyString(e, SubtitleStyle.KEY_BRIGHTNESS, p?.subBrightness, "100", resetUnset)
        applyString(e, SubtitleStyle.KEY_BACKGROUND, p?.subBackground, DEFAULT_SUB_BACKGROUND, resetUnset)
        applyFloat(e, SubtitleStyle.KEY_SIZE_SCALE, p?.subSizeScale, 1.0, resetUnset)
        e.apply()
        // Every apply changes stream FILTERING / RANKING order, so drop the memoized scores and rebuild the
        // per-profile Home board. Mirrors the tail of Apple `applyPlayback`. This makes a per-profile
        // add-on toggle (via update -> applyPlayback) take effect immediately, not only on the next switch.
        // A profile activation suppresses this early rebuild and performs one after its overlay is live.
        StreamRanking.invalidateCaches()
        if (rebuildBoard) onRebuildBoard()
    }

    private fun applyBool(e: SharedPreferences.Editor, key: String, v: Boolean?, def: Boolean, reset: Boolean) {
        if (v != null) e.putBoolean(key, v) else if (reset) e.putBoolean(key, def)
    }
    private fun applyString(e: SharedPreferences.Editor, key: String, v: String?, def: String, reset: Boolean) {
        if (v != null) e.putString(key, v) else if (reset) e.putString(key, def)
    }
    private fun applyInt(e: SharedPreferences.Editor, key: String, v: Int?, def: Int, reset: Boolean) {
        if (v != null) e.putInt(key, v) else if (reset) e.putInt(key, def)
    }
    private fun applyFloat(e: SharedPreferences.Editor, key: String, v: Double?, def: Double, reset: Boolean) {
        if (v != null) e.putFloat(key, v.toFloat()) else if (reset) e.putFloat(key, def.toFloat())
    }

    /** Flat mirrors of the active profile's disabled add-ons + Kids flag (Apple's off-main read keys). */
    private fun writeAddonKidsMirror(profile: UserProfile) {
        prefs.edit()
            .putString(ACTIVE_DISABLED_ADDONS_KEY, JSONArray(profile.disabledAddons ?: emptyList<String>()).toString())
            .putBoolean(ACTIVE_KIDS_KEY, profile.isKids)
            .apply()
    }

    /**
     * Fold the live flat filter keys back into the active profile so a Settings edit survives a switch and
     * follows the profile across devices. The equality guard stops [select]'s own flat-key writes from
     * echoing back as roster edits. Mirrors Apple `capturePlayback`.
     */
    fun capturePlayback() = ContinueWatchingOwnerGate.serialized {
        if (active == null) return@serialized
        RestoreProfileDirectWriters.write { capturePlaybackLocked() }
    }

    /** Called by active Discover/catalog setting writers after their flat-key mutation commits. */
    fun captureDiscovery(continueWatchingEdit: Boolean = false) = ContinueWatchingOwnerGate.serialized {
        if (RestoreProfileDirectWriters.isHeld() && active == null &&
            continueWatchingMigration.snapshot().let { it.witness == null && it.pendingDiscovery == null }) return@serialized
        RestoreProfileDirectWriters.write {
            if (shouldCaptureDiscovery(applyingDiscoveryProjection)) {
                if (continueWatchingEdit) continueWatchingMigration.retire()
                captureDiscoveryLocked()
            }
        }
    }

    private fun capturePendingNativeContinueWatchingDiscovery(profile: UserProfile): Boolean {
        if (continueWatchingMigration.witness != null) {
            val gateway = checkNotNull(nativeGateway)
            val current = gateway.read()
            return gateway.withProjection(current) {
                val captured = com.vortx.android.integrations.NativeProviderAccess.capture(
                    // This capture precedes any migration mutation and remains inside the same fenced projection.
                    com.vortx.android.integrations.NativeProviderCredentials.GROUPS[0]) { current }
                val guard = captured?.first
                val projection = captured?.second
                val epoch = guard?.let(com.vortx.android.integrations.TraktAuth::profileProjectionEpoch)
                // Unrelated discovery edits join the pending legacy choice in one checkpoint. The temporary
                // Local projection is not an explicit source edit and must never overwrite the qualified choice.
                continueWatchingMigration.retainDiscoveryCapture(profile, ProfileDiscoveryPreferencesStore.capture(prefs))
                continueWatchingMigration.attempt(projection?.profiles?.firstOrNull { it.id == profile.id },
                    projection?.activeID.orEmpty(), guard?.owner, epoch,
                    save = { edited -> com.vortx.android.integrations.NativeProviderAccess.guarded(checkNotNull(guard)) {
                        if (nativeGateway?.read() == projection) checkNotNull(nativeGateway).save(edited, adding = false) else null
                    } }, authorityIsCurrent = { guard != null && acknowledgedNativeAccount == guard.owner &&
                        com.vortx.android.integrations.TraktAuth.profileProjectionEpochIsCurrent(guard, epoch) },
                    readbackIsCurrent = { saved -> nativeGateway?.read() == saved },
                )?.let { saved ->
                    applyNativeProjection(saved, forceSettings = true)
                    prefs.edit().putBoolean(com.vortx.android.integrations.ScrobbleService.KEY_TRAKT_CONTINUE_WATCHING, false).apply()
                }
                true
            }
        }
        return false
    }

    private fun capturePlaybackLocked() {
        if (applyingNativeAccountSettings) return
        val profile = active ?: return
        val now = currentPlaybackPrefs(profile.playback)
        if (samePlayback(profile.playback, now)) return
        val idx = profiles.indexOfFirst { it.id == profile.id }
        if (idx >= 0) updateLocked(profile.copy(playback = now), idx, reactivateOverlay = false)
    }

    /** Capture live catalog/discovery keys before a profile switch advances [activeID]. */
    private fun captureDiscoveryLocked() {
        if (applyingNativeAccountSettings) return
        val profile = active ?: return
        if (capturePendingNativeContinueWatchingDiscovery(profile)) return
        // Only a device-local legacy roster could prove an unmigrated session; the native roster never does.
        val legacyKnown = false
        val migrate = eligibleLegacyContinueWatchingMigration(profile, profile, profile.id,
            prefs.contains(com.vortx.android.home.CONTINUE_WATCHING_SOURCE_KEY),
            prefs.getBoolean(com.vortx.android.integrations.ScrobbleService.KEY_TRAKT_CONTINUE_WATCHING, false), legacyKnown)
        val now = ProfileDiscoveryPreferencesStore.capture(prefs).let { snapshot ->
            if (migrate) snapshot.copy(continueWatchingSource = "trakt") else snapshot
        }
        val idx = profiles.indexOfFirst { it.id == profile.id }
        if (idx < 0) return
        // Do not call updateLocked here. Its active-profile path reapplies playback and can overwrite
        // live playback keys while a user only changed a Discover preference.
        applyDiscoveryCaptureTransition(
            profile = profile,
            snapshot = now,
            replace = { updated -> profiles = profiles.toMutableList().also { it[idx] = updated } },
            persistAndPush = { persist() },
        )
        if (migrate) prefs.edit().putString(com.vortx.android.home.CONTINUE_WATCHING_SOURCE_KEY, "trakt")
            .putBoolean(com.vortx.android.integrations.ScrobbleService.KEY_TRAKT_CONTINUE_WATCHING, false).apply()
    }

    /**
     * Playback equality that compares `maxFileSizeGB` at Float precision. That field persists as a Float
     * (`SourcePreferencesStore` uses `putFloat`), so an Apple-authored Double like 1.1 re-reads as
     * 1.100000023841858; a raw Double compare would treat that as a change and spuriously re-push the
     * roster (and drift the value). Every other field compares exactly via data-class equality.
     */
    private fun samePlayback(a: PlaybackPrefs?, b: PlaybackPrefs?): Boolean {
        if (a == null || b == null) return a == b
        return a.copy(maxFileSizeGB = null) == b.copy(maxFileSizeGB = null) &&
            sameStoredFileLimit(a.maxFileSizeGB, b.maxFileSizeGB)
    }

    // ---- Persistence ----

    private fun migrateFromSingleAccount() {
        val email = prefs.getString(EMAIL_KEY, null)
        // Mirror Apple's `.capitalized` on the local part for the common single-token case.
        val name = email?.substringBefore("@")?.lowercase()?.replaceFirstChar { it.uppercase() } ?: "Main"
        val first = UserProfile(
            id = UserProfile.OWNER_ID,
            name = name,
            avatar = "🍿",
            accentID = "vortx",
            email = email,
            isOwner = true,
        )
        profiles = listOf(first)
        activeID = first.id
        persist(touch = false)   // migration isn't an edit; don't race a remote roster pull
    }

    private fun load() {
        prefs.getString(LIST_KEY, null)?.let { UserProfile.decodeRoster(it) }?.let { profiles = it }
        activeID = prefs.getString(ACTIVE_PROFILE_KEY, null)?.let { UserProfile.normalizeId(it) }
    }

    /** One-time: rosters from before PIN hashing carry raw digits; replace them with salted hashes. Apple `hashLegacyPins`. */
    private fun hashLegacyPins() {
        var changed = false
        profiles = profiles.map { p ->
            val raw = p.pin
            if (!raw.isNullOrEmpty() && !raw.startsWith("sha256:")) {
                changed = true
                p.copy(pin = UserProfile.pinHash(raw, p.id))
            } else p
        }
        if (changed) persist(touch = false)
    }

    /**
     * [touch] marks a real roster edit (add/update/remove): it bumps the local modification time and
     * schedules a push. `touch = false` is routine housekeeping (migration, per-device selection, merges,
     * tombstone prune): write only, never push. Android has no global UserDefaults observer arming an
     * auto-push, so a plain write with no [onRosterPush] IS the suppression Apple routes through
     * `suppressHousekeeping`.
     */
    private fun persist(touch: Boolean = true) {
        // Flat preference listeners may capture native profile settings. Persist them through the
        // account-bound encrypted transaction, never the unscoped device-local roster file.
        if (touch) active?.let { profile ->
            val gateway = checkNotNull(nativeGateway)
            try {
                val durable = gateway.save(profile, adding = false)
                acceptedBadges = durable.badges
                publishAdult(durable.adultOwner)
                _pickerRoster.value?.let { publishPickerRoster(it.account, durable) }
            } catch (error: Throwable) {
                val durable = gateway.read(); profiles = durable.profiles; activeID = durable.activeID
                acceptedBadges = durable.badges
                publishAdult(durable.adultOwner)
                _pickerRoster.value?.let { publishPickerRoster(it.account, durable) }
                throw error
            }
        }
    }

    /**
     * Local fractional epoch-SECONDS stamp of the last real roster edit. SharedPreferences has no Double
     * primitive, so the exact IEEE-754 bits live in a private sync-bookkeeping Long. The canonical Apple
     * key remains a whole-second Long for safe rollback to older Android builds; a missing exact key is
     * migrated from that legacy value on first read.
     */
    val rosterModified: Double
        get() {
            val exactBits = if (prefs.contains(MODIFIED_BITS_KEY)) {
                runCatching { prefs.getLong(MODIFIED_BITS_KEY, 0L) }.getOrNull()
            } else {
                null
            }
            val legacySeconds = legacyRosterClock()
            val resolved = decodeStoredRosterClock(exactBits, legacySeconds) ?: return 0.0
            // An older app updates only the canonical Long and leaves our exact-bits key behind. Heal both
            // representations from the newest valid value so returning to this build cannot revive that stale key.
            if (exactBits != resolved.toRawBits() || legacySeconds != resolved.toLong()) {
                // A read remains available. Defer optional housekeeping during Restore.
                if (RestoreProfileDirectWriters.begin()) {
                    try { writeRosterClock(resolved) } finally { RestoreProfileDirectWriters.end() }
                }
            }
            return resolved
        }

    private fun legacyRosterClock(): Long? =
        if (prefs.contains(MODIFIED_KEY)) runCatching { prefs.getLong(MODIFIED_KEY, 0L) }.getOrNull() else null

    private fun writeRosterClock(seconds: Double) {
        if (!seconds.isFinite() || seconds < 0.0) return
        prefs.edit()
            .putLong(MODIFIED_BITS_KEY, seconds.toRawBits())
            .putLong(MODIFIED_KEY, seconds.toLong())
            .apply()
    }

    /**
     * Adopt a pulled roster's monotone high-water mark even when its fields already equal local state.
     * Without this write, a later unrelated push republishes an older clock through both carriers and a
     * stale peer can win the next same-id fold. This is housekeeping, so it never schedules a push.
     */
    private fun adoptRosterWatermark(next: Double) {
        if (next > rosterModified) writeRosterClock(next)
    }

    internal sealed interface RestoreDirectState {
        data object Present : RestoreDirectState
        data object Unavailable : RestoreDirectState

        /** Issued by the actual ProfileStore. This is a scalar check, never a fresh disk read. */
        interface Absent : RestoreDirectState {
            fun requireCurrent(owner: SessionOwnerSnapshot.Account)
        }
    }

    private class AbsentRestoreDirectState(
        private val original: SessionOwnerSnapshot.Account,
        private val current: () -> Unit,
    ) : RestoreDirectState.Absent {
        override fun requireCurrent(owner: SessionOwnerSnapshot.Account) {
            check(owner == original) { "Original profile Restore owner retired" }
            current()
        }
    }

    internal interface HeldRestoreDirectExclusion {
        /** Scalar check. The manager separately checks the original auth permit. */
        fun requireCurrent(owner: SessionOwnerSnapshot.Account)
        fun inspectStateOnWorker(owner: SessionOwnerSnapshot.Account): RestoreDirectState
    }

    /** Reserve the actual direct writer lane without retaining a monitor over the operation. */
    internal suspend fun <T : Any> withRestoreDirectExclusion(
        originalOwner: SessionOwnerSnapshot.Account,
        requireOriginal: () -> Unit,
        operation: suspend (HeldRestoreDirectExclusion) -> T,
    ): T? {
        val job = currentCoroutineContext()[Job]
        job?.ensureActive()
        requireOriginal()
        val reservation = RestoreProfileDirectWriters.reserve() ?: return null
        try {
            // A delayed overlay push or existing process state belongs to ordinary sync.
            val idle = ContinueWatchingOwnerGate.serialized {
                restoreProfileProcessIdle() && overlay.captureRestoreIdle() != null
            }
            if (!idle) return null
            val held = object : HeldRestoreDirectExclusion {
                override fun requireCurrent(owner: SessionOwnerSnapshot.Account) {
                    check(owner == originalOwner) { "Original profile Restore owner retired" }
                    job?.ensureActive()
                    RestoreProfileDirectWriters.requireCurrent(reservation)
                }

                override fun inspectStateOnWorker(owner: SessionOwnerSnapshot.Account): RestoreDirectState {
                    requireCurrent(owner)
                    requireOriginal()
                    val state = inspectRestoreDirectState(owner)
                    requireOriginal()
                    requireCurrent(owner)
                    if (state !is RestoreDirectState.Absent) return state
                    return AbsentRestoreDirectState(owner) {
                        requireCurrent(owner)
                        state.requireCurrent(owner)
                    }
                }
            }
            requireOriginal()
            held.requireCurrent(originalOwner)
            return operation(held)
        } finally {
            RestoreProfileDirectWriters.release(reservation)
        }
    }

    /** Existing-only evidence for this instance. Call from an owned IO worker. */
    internal fun inspectRestoreDirectState(owner: SessionOwnerSnapshot.Account): RestoreDirectState = try {
        inspectRestoreDirectStateOnWorker(owner)
    } catch (cancelled: kotlinx.coroutines.CancellationException) {
        throw cancelled
    } catch (_: Exception) {
        RestoreDirectState.Unavailable
    }

    private fun inspectRestoreDirectStateOnWorker(owner: SessionOwnerSnapshot.Account): RestoreDirectState {
        val addOwner = AddonTombstones.captureRestoreOwner(owner.id) ?: return RestoreDirectState.Unavailable
        val libraryOwner = LibraryTombstones.captureRestoreOwner(owner.id) ?: return RestoreDirectState.Unavailable
        val (_, raw) = NativeSettingsFence.capture { prefs.all }
        val (profilePresence, profileCurrent) = ContinueWatchingOwnerGate.serialized {
            val overlayCurrent = overlay.captureRestoreIdle()
            val generation = restoreProfileGeneration.get()
            if (!restoreProfileProcessIdle() || overlayCurrent == null) {
                val present = if (acknowledgedNativeAccount == owner) AccountFileLocalPresence.PRESENT
                else AccountFileLocalPresence.UNAVAILABLE
                present to null
            } else AccountFileLocalPresence.ABSENT to {
                restoreProfileGeneration.get() == generation && restoreSelectionWriters.get() == 0 && overlayCurrent()
            }
        }
        if (profilePresence == AccountFileLocalPresence.PRESENT) return RestoreDirectState.Present
        val addonRows = AddonTombstones.inspectRestoreRows(owner.id, raw)
        val libraryRows = LibraryTombstones.inspectRestoreRows(owner.id, raw)
        if (addonRows == AccountFileLocalPresence.PRESENT || libraryRows == AccountFileLocalPresence.PRESENT)
            return if (addOwner() && libraryOwner()) RestoreDirectState.Present else RestoreDirectState.Unavailable
        if (addonRows != AccountFileLocalPresence.ABSENT || libraryRows != AccountFileLocalPresence.ABSENT ||
            raw.keys.any(::isUnattributedProfileKey)) return RestoreDirectState.Unavailable
        if (profileCurrent == null) return RestoreDirectState.Unavailable
        val backingCurrent = NativeSettingsFence.capturePristineRestoreBacking(prefs) ?: return RestoreDirectState.Unavailable
        return AbsentRestoreDirectState(owner) {
            check(addOwner() && libraryOwner() && profileCurrent() && backingCurrent()) { "Local profile Restore evidence retired" }
        }.also { it.requireCurrent(owner) }
    }

    private fun restoreProfileProcessIdle(): Boolean =
        restoreProfileGeneration.get() < Long.MAX_VALUE && restoreSelectionWriters.get() == 0 &&
            profiles.isEmpty() && activeID == null && deletedProfileIDs.isEmpty() && nativeProjectionMount == null &&
            acknowledgedNativeAccount == null && initialNativeMigrationProfile == null &&
            continueWatchingMigration.witness == null && !selectionPending

    private fun isUnattributedProfileKey(key: String): Boolean =
        key == LIST_KEY || key.startsWith("$LIST_KEY.") || key == MODIFIED_BITS_KEY || key == EMAIL_KEY

    // ---- Delete tombstones ----

    private fun loadDeletedTombstones() {
        deletedProfileIDs = prefs.getString(DELETED_KEY, null)?.let { raw ->
            runCatching {
                val a = JSONArray(raw)
                (0 until a.length()).map { a.getString(it) }.toSet()
            }.getOrNull()
        } ?: emptySet()
    }

    private fun saveDeletedTombstones() {
        prefs.edit().putString(DELETED_KEY, JSONArray(deletedProfileIDs.toList()).toString()).apply()
    }

    /** Record a profile deletion so it sticks across devices. NEVER the owner. Idempotent. Apple `tombstone`. */
    private fun tombstone(id: String) {
        val key = UserProfile.normalizeId(id)
        if (key == UserProfile.OWNER_ID || deletedProfileIDs.contains(key)) return
        deletedProfileIDs = deletedProfileIDs + key
        saveDeletedTombstones()
    }

    /** Fold incoming tombstones into the local set (dropping the owner defensively). Apple `mergeDeletedTombstones`. */
    fun mergeDeletedTombstones(incoming: List<String>): Boolean = withDirectProfileWrite {
        val add = incoming.map { UserProfile.normalizeId(it) }
            .filter { it != UserProfile.OWNER_ID && !deletedProfileIDs.contains(it) }
        if (add.isEmpty()) return@withDirectProfileWrite false
        deletedProfileIDs = deletedProfileIDs + add
        saveDeletedTombstones()
        pruneTombstonedProfiles()
        true
    }

    /** Remove any live profile whose id is tombstoned (never the owner). Apple `pruneTombstonedProfiles`. */
    private fun pruneTombstonedProfiles() = withDirectProfileWrite {
        val beforeProfiles = profiles
        val beforeBinding = captureActiveProfileBinding(profiles, activeID)
        val beforeAccount = acknowledgedNativeAccount
        val beforeTraktEpoch = acknowledgedNativeTraktEpoch
        val pruned = profiles.filterNot { deletedProfileIDs.contains(it.id) && !it.isOwner }
        if (pruned == beforeProfiles) return@withDirectProfileWrite
        ContinueWatchingOwnerGate.transition(::captureActiveProfileBinding) {
            retireViewerPreferences(beforeAccount, pruned)
            profiles = pruned
            if (activeID == null || profiles.none { it.id == activeID }) activeID = profiles.firstOrNull()?.id
            persist(touch = false)
            if (beforeAccount != null && beforeAccount == acknowledgedNativeAccount && beforeAccount.id.isNotBlank()) {
                (beforeProfiles - pruned.toSet()).forEach { deleted ->
                    com.vortx.android.ui.library.forgetSeriesMixes(appContext.noBackupFilesDir, beforeAccount.id, deleted.id)
                    com.vortx.android.ui.episodes.forgetEpisodeBook(appContext.noBackupFilesDir, beforeAccount.id, deleted.id)
                    val local = com.vortx.android.player.captionFile(appContext)
                    com.vortx.android.ui.settings.forgetSettingsOrder(local, deleted.id, beforeAccount.id)
                    com.vortx.android.sources.forgetSourceShortlist(local, deleted.id, beforeAccount.id)
                    com.vortx.android.player.forgetPlaybackAdvice(local, deleted.id, beforeAccount.id)
                    com.vortx.android.player.forgetPlayerControls(local, deleted.id, beforeAccount.id)
                }
            }
            val transition = playlistScopeTransition(
                playlistScopeEvidence(beforeBinding, beforeAccount, beforeTraktEpoch),
                playlistScopeEvidence(captureActiveProfileBinding(profiles, activeID), acknowledgedNativeAccount, acknowledgedNativeTraktEpoch),
            )
            active?.let { activateProfileState(it, playlistTransition = transition) }
                ?: run { notifyHomeTransitionListeners(); notifyPlaylistScopeListeners(transition) }
        }
    }

    /** Apply the LOCAL delete tombstones to the live roster (called after EVERY sync pull). Apple `applyLocalTombstones`. */
    fun applyLocalTombstones() = pruneTombstonedProfiles()

    // ---- Roster sync folds ----

    /** Adopt a remote roster wholesale (newest side wins). Mirrors Apple `adoptRemoteRoster`. */
    fun adoptRemoteRoster(remote: List<UserProfile>) = RestoreProfileDirectWriters.write {
        ContinueWatchingOwnerGate.transition(::captureActiveProfileBinding) {
            val beforeBinding = captureActiveProfileBinding(profiles, activeID)
            val beforeAccount = acknowledgedNativeAccount
            val beforeTraktEpoch = acknowledgedNativeTraktEpoch
            retireViewerPreferences(beforeAccount, remote)
            profiles = remote
            afterRosterFold(beforeBinding, beforeAccount, beforeTraktEpoch)
        }
    }

    /**
     * Re-read the roster from the restored defaults (after a settings-backup restore), KEEPING this
     * device's active selection (selection is per-device). Mirrors Apple `reloadFromDefaults`.
     */
    fun reloadFromDefaults() = withDirectProfileWrite {
        refreshNativeProjection()
    }

    /**
     * UNION the live roster with [incoming] by profile id, the core cross-device safety guarantee: a
     * profile present on only ONE side is ALWAYS kept, so a cloud blob carrying fewer profiles can never
     * delete a richer local roster, and vice versa. For an id on BOTH sides, the newer roster (by
     * [incomingModified] vs [rosterModified], both epoch-SECONDS) wins the fields; either way the id is retained. Delete
     * tombstones are subtracted from the union. Mirrors Apple `mergeInRoster`.
     */
    fun mergeInRoster(
        incoming: List<UserProfile>,
        incomingModified: Double? = null,
    ) = withDirectProfileWrite {
        if (incoming.isEmpty()) return@withDirectProfileWrite
        val beforeBinding = captureActiveProfileBinding(profiles, activeID)
        val beforeAccount = acknowledgedNativeAccount
        val beforeTraktEpoch = acknowledgedNativeTraktEpoch
        val transition = rosterPullMergeTransition(
            local = profiles,
            incoming = incoming,
            deletedProfileIDs = deletedProfileIDs,
            localModified = rosterModified,
            incomingModified = incomingModified,
        )
        applyRosterPullMergeTransition(
            transition = transition,
            replaceProfiles = { merged ->
                ContinueWatchingOwnerGate.transition(::captureActiveProfileBinding) {
                    retireViewerPreferences(beforeAccount, merged)
                    profiles = merged
                    afterRosterFold(beforeBinding, beforeAccount, beforeTraktEpoch)
                }
            },
            // The carrier watermark is state too. Persist it even when the roster payload is identical.
            adoptWatermark = ::adoptRosterWatermark,
            schedulePush = { onRosterPush(profiles) },
        )
    }

    /** Whether [incoming] is a genuinely different roster (by the SET of ids). Mirrors Apple `rosterDiffers`. */
    fun rosterDiffers(incoming: List<UserProfile>): Boolean =
        profiles.map { it.id }.toSet() != incoming.map { it.id }.toSet()

    /** Shared tail for a wholesale/union fold: heal the owner, keep the active selection if it survived
     *  (else fall to the first), re-apply the active profile's prefs + fire the reload hooks, persist
     *  without pushing, and re-point the watch overlay. */
    private fun afterRosterFold(
        beforeBinding: ActiveProfileBinding,
        beforeAccount: com.vortx.android.sync.SessionOwnerSnapshot.Account?,
        beforeTraktEpoch: Long?,
    ) {
        normalizeOwner()
        if (profiles.none { it.id == activeID }) activeID = profiles.firstOrNull()?.id
        persist(touch = false)
        val transition = playlistScopeTransition(
            playlistScopeEvidence(beforeBinding, beforeAccount, beforeTraktEpoch),
            playlistScopeEvidence(captureActiveProfileBinding(profiles, activeID), acknowledgedNativeAccount, acknowledgedNativeTraktEpoch),
        )
        active?.let { activateProfileState(it, playlistTransition = transition) }
            ?: run { notifyHomeTransitionListeners(); notifyPlaylistScopeListeners(transition) }
    }

    // ---- Owner normalization + duplicate collapse (the hard-won guards) ----

    /**
     * The owner profile can never be an own-account profile; scrub the flag. Then enforce the owner
     * SINGLETON: one account, one owner, with a STABLE id. A restore/merge can leave more than one (the
     * account owner adopted alongside a leftover local placeholder minted with a random id, the
     * duplicate-"Main" bug). Collapse to ONE direction-independently: keep the genuine account owner
     * (identified by its account email), DROP the duplicates (an owner reads the account history and
     * carries no private overlay, so a clone has nothing unique to lose). Then re-key the survivor onto
     * the stable owner id so every device converges. Mirrors Apple `normalizeOwner`.
     */
    private fun normalizeOwner() {
        val list = profiles.map { if (it.isOwner) it.copy(usesOwnAccount = false) else it }.toMutableList()
        val ownerIdx = list.indices.filter { list[it].isOwner }
        val firstOwner = ownerIdx.firstOrNull()
        if (firstOwner == null) { profiles = list; return }

        val signedInEmail = prefs.getString(EMAIL_KEY, null)
        val keepIdx = ownerIdx.firstOrNull { !signedInEmail.isNullOrEmpty() && list[it].email == signedInEmail }
            ?: ownerIdx.firstOrNull { !(list[it].email ?: "").isEmpty() }
            ?: ownerIdx.firstOrNull { list[it].id == activeID }
            ?: firstOwner
        val keepID = list[keepIdx].id

        if (ownerIdx.size > 1) {
            val dropIDs = ownerIdx.filter { list[it].id != keepID }.map { list[it].id }.toSet()
            list.removeAll { it.isOwner && dropIDs.contains(it.id) }
            if (activeID != null && dropIDs.contains(activeID)) activeID = keepID
        }

        // Re-key the surviving owner onto the stable id (skip if it carries a PIN because its hash is salted with
        // the current id, so re-keying would silently break the PIN, or if some other profile already
        // holds the stable id).
        val survivor = list.indexOfFirst { it.isOwner }
        if (survivor >= 0) {
            val o = list[survivor]
            if (o.id != UserProfile.OWNER_ID && !o.hasPin &&
                list.none { it.id == UserProfile.OWNER_ID && !it.isOwner }
            ) {
                val old = o.id
                list[survivor] = o.copy(id = UserProfile.OWNER_ID)
                if (activeID == old) activeID = UserProfile.OWNER_ID
            }
        }
        profiles = list
        collapseEmptyDuplicateSecondaries()
    }

    /**
     * Collapse ACCIDENTAL duplicate secondaries: when two or more non-owner profiles share the same name
     * (trimmed, case-insensitive), an EMPTY one (no watch overlay) is almost always a cross-device sync
     * artifact, the same person's profile re-created with a fresh id on another device, so the union
     * keeps both and the user sees a second "Alex" a delete cannot clear. Drop AND tombstone the empty
     * duplicate. A profile that carries its OWN watch history is NEVER auto-removed. Mirrors Apple
     * `collapseEmptyDuplicateSecondaries`.
     */
    private fun collapseEmptyDuplicateSecondaries() {
        val secondaries = profiles.filter { !it.isOwner }
        if (secondaries.size <= 1) return
        fun nameKey(p: UserProfile) = p.name.trim().lowercase()
        fun hasHistory(id: String) = overlay.entries(id).isNotEmpty()

        val ordered = secondaries.sortedWith(
            compareByDescending<UserProfile> { hasHistory(it.id) }.thenBy { it.id },
        )
        val keptNames = HashSet<String>()
        val dropIDs = HashSet<String>()
        for (p in ordered) {
            val k = nameKey(p)
            if (k.isEmpty()) continue
            if (keptNames.contains(k)) {
                if (!hasHistory(p.id)) dropIDs.add(p.id)   // empty same-name dup: safe to remove
            } else {
                keptNames.add(k)
            }
        }
        if (dropIDs.isEmpty()) return
        dropIDs.forEach { tombstone(it) }   // durable: never resurrects via the union-merge
        val retained = profiles.filterNot { dropIDs.contains(it.id) }
        retireViewerPreferences(acknowledgedNativeAccount, retained)
        profiles = retained
        if (activeID != null && dropIDs.contains(activeID)) activeID = profiles.firstOrNull()?.id
    }

    /** What the account layer must do after a switch. Mirrors Apple `SwitchOutcome`. */
    sealed interface SwitchOutcome {
        data object SameAccount : SwitchOutcome
        data class SwitchAccount(val token: String) : SwitchOutcome
        data object NeedsSignIn : SwitchOutcome
    }

    companion object {
        const val PREFS_FILE = "vortx_settings"

        // Apple's EXACT keys.
        private const val LIST_KEY = "stremiox.profiles"
        internal const val ACTIVE_PROFILE_KEY = "stremiox.profiles.active"
        private const val MODIFIED_KEY = "stremiox.profiles.modified"
        private const val MODIFIED_BITS_KEY = "vortx.sync.profiles.modified.doubleBits"
        private const val DELETED_KEY = "stremiox.profiles.deleted"
        private const val EMAIL_KEY = "stremiox.email"
        const val ACTIVE_DISABLED_ADDONS_KEY = "stremiox.profile.disabledAddons"
        const val ACTIVE_KIDS_KEY = "stremiox.profile.isKids"

        /** The pre-profiles single-account token slot; shared profiles keep using it. Apple `primaryTokenAccount`. */
        const val PRIMARY_TOKEN_ACCOUNT = "stremiox.authKey"

        // Apple `SubtitleStyle.default*` (app/Sources/Player/SubtitleStyle.swift), so a fresh profile seeds
        // real style values instead of "" (which would blank Apple's subtitles when synced across).
        private const val DEFAULT_SUB_FONT = "modern"
        private const val DEFAULT_SUB_SIZE = "m"
        private const val DEFAULT_SUB_COLOR = "white"
        private const val DEFAULT_SUB_BACKGROUND = "outline"

        @Volatile
        private var instance: ProfileStore? = null

        /** Initialize once (from `VortXApplication.onCreate`); idempotent. Returns the shared instance. */
        fun init(context: Context): ProfileStore =
            instance ?: synchronized(this) {
                instance ?: ProfileStore(context).also { it.bootstrap(); instance = it }
            }

        /** The shared instance; throws if [init] was never called. */
        val shared: ProfileStore get() = instance ?: error("ProfileStore.init(context) not called")

        /** The shared instance, or null before [init] (safe for early-boot wiring lambdas). */
        fun sharedOrNull(): ProfileStore? = instance
    }
}

/** Compare the values at the precision used by SharedPreferences, preserving an absent limit. */
internal fun sameStoredFileLimit(left: Double?, right: Double?): Boolean = when {
    left == null -> right == null
    right == null -> false
    else -> left.toFloat() == right.toFloat()
}

/** Pure clock fold shared by field selection and the persisted high-water mark. */
internal data class RosterClockDecision(
    val preferIncoming: Boolean,
    val effectiveModified: Double,
)

internal fun rosterClockDecision(localModified: Double, incomingModified: Double?): RosterClockDecision {
    val local = localModified.takeIf { it.isFinite() && it >= 0.0 } ?: 0.0
    val incoming = incomingModified?.takeIf { it.isFinite() && it >= 0.0 }
    return RosterClockDecision(
        preferIncoming = incoming != null && incoming > local,
        effectiveModified = incoming?.let { maxOf(local, it) } ?: local,
    )
}

/** Exact SharedPreferences representation with a legacy whole-second migration path. */
internal fun decodeStoredRosterClock(exactBits: Long?, legacySeconds: Long?): Double? {
    val exact = exactBits?.let(Double::fromBits)?.takeIf { it.isFinite() && it >= 0.0 }
    val legacy = legacySeconds?.toDouble()?.takeIf { it >= 0.0 }
    return when {
        exact == null -> legacy
        legacy == null -> exact
        else -> maxOf(exact, legacy)
    }
}

/**
 * A local edit is a Lamport-style advance over both wall time and the persisted roster watermark. This
 * keeps it newer than a future peer clock, survives a wall-clock rollback, and prevents same-millisecond ties.
 */
internal fun nextLocalRosterClock(nowSeconds: Double, priorModified: Double): Double {
    val prior = priorModified.takeIf { it.isFinite() && it >= 0.0 } ?: 0.0
    val now = nowSeconds.takeIf { it.isFinite() && it >= 0.0 } ?: 0.0
    val successor = Math.nextUp(prior)
    return if (successor.isFinite()) maxOf(now, successor) else prior
}

/**
 * Pure production seam for a pulled roster fold. A pull can persist content and/or adopt a newer
 * watermark, but never requests a push; this prevents an equal payload clock adoption from echoing.
 */
internal data class RosterPullMergeTransition(
    val profiles: List<UserProfile>,
    val effectiveModified: Double,
    val contentChanged: Boolean,
    val pushRequired: Boolean,
)

internal fun rosterPullMergeTransition(
    local: List<UserProfile>,
    incoming: List<UserProfile>,
    deletedProfileIDs: Set<String>,
    localModified: Double,
    incomingModified: Double?,
): RosterPullMergeTransition {
    val clock = rosterClockDecision(localModified, incomingModified)
    val incomingByID = incoming.associateBy { it.id }
    val localByID = local.associateBy { it.id }
    val merged = local.map { existing ->
        val remote = incomingByID[existing.id] ?: return@map existing
        // A freshly reinstalled placeholder owner may adopt the hydrated cloud owner even if its local
        // clock is newer. The exact signature keeps this from overriding a real rename.
        if (existing.id == UserProfile.OWNER_ID && existing.name == "Main" &&
            (existing.email ?: "").isEmpty() &&
            (remote.name != "Main" || !(remote.email ?: "").isEmpty())
        ) {
            remote
        } else if (clock.preferIncoming) {
            remote
        } else {
            existing
        }
    }.toMutableList()
    for (remote in incoming) if (!localByID.containsKey(remote.id)) merged.add(remote)
    merged.removeAll { deletedProfileIDs.contains(it.id) && !it.isOwner }
    return RosterPullMergeTransition(
        profiles = merged,
        effectiveModified = clock.effectiveModified,
        contentChanged = merged != local,
        pushRequired = false,
    )
}

/** Execute the pure transition through the same callbacks production uses, allowing behavioral JVM tests. */
internal fun applyRosterPullMergeTransition(
    transition: RosterPullMergeTransition,
    replaceProfiles: (List<UserProfile>) -> Unit,
    adoptWatermark: (Double) -> Unit,
    schedulePush: () -> Unit,
) {
    if (transition.contentChanged) replaceProfiles(transition.profiles)
    adoptWatermark(transition.effectiveModified)
    if (transition.pushRequired) schedulePush()
}

/** Pure discovery-only roster mutation used by capture and executable JVM tests. */
internal fun UserProfile.withDiscoverySnapshot(snapshot: ProfileDiscoveryPreferences): UserProfile? =
    if (discovery == snapshot) null else copy(discovery = snapshot)

/** Persist a changed discovery capture exactly once, without invoking any playback projection path. */
internal fun applyDiscoveryCaptureTransition(
    profile: UserProfile,
    snapshot: ProfileDiscoveryPreferences,
    replace: (UserProfile) -> Unit,
    persistAndPush: () -> Unit,
): Boolean {
    val updated = profile.withDiscoverySnapshot(snapshot) ?: return false
    replace(updated)
    persistAndPush()
    return true
}

/** Incoming projection writes are not user edits and therefore must not create a roster echo. */
internal fun shouldCaptureDiscovery(applyingProjection: Boolean): Boolean = !applyingProjection
