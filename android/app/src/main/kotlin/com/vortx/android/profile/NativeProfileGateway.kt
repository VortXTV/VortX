package com.vortx.android.profile

import com.vortx.android.engine.VortxNativeOwner
import com.vortx.android.ui.badges.BadgePatch
import com.vortx.android.ui.badges.NativeBadgeRecord

/** Synchronous durable command boundary used by the existing profile UI only in native mode. */
internal interface NativeProfileGateway {
    data class Projection(
        val profiles: List<UserProfile>, val activeID: String, val badges: NativeBadgeRecord? = null,
        /** Only the native reader can attest to an unrestricted active record. Never serialized. */
        val adultOwner: VortxNativeOwner? = null,
    ) {
        fun permitsAdult(roster: AdmittedPickerRoster, source: UserProfile): Boolean {
            val owner = adultOwner ?: return false
            return owner.profileID == activeID && activeID == roster.activeID && source.id == activeID &&
                owner.scope.accountID.equals("account.${roster.account.id}", ignoreCase = true) &&
                !roster.needsSelection && !source.isKids && !source.hasPin && profiles == roster.profiles &&
                profiles.singleOrNull { it.id == activeID } == source
        }
    }
    fun saveBadges(mount: Any, expected: NativeBadgeRecord, change: BadgePatch, current: () -> Boolean): Projection =
        error("Native badge settings are unavailable")
    /** Worker-captured metadata only. Publication must not read Session or secure storage. */
    class PreparedProjection(val projection: Projection, val requiresRecovery: Boolean = false, private val admission: (() -> Unit) -> Boolean) {
        fun publishIfCurrent(action: () -> Unit): Boolean = admission(action)
    }
    /** Explicit mount identity prevents an asynchronous bootstrap from adopting a replacement account. */
    fun prepareProjection(mountIdentity: Any, prepare: (Projection) -> Unit): PreparedProjection =
        error("Background native profile publication is unavailable")
    fun read(): Projection
    /** Consume one current snapshot while this gateway's existing publication fence remains held. */
    fun <T> withCurrentProjection(action: (Projection) -> T): T {
        val current = read()
        return withProjection(current) { action(current) }
    }
    /** Publish only while the same native projection and account still own this mutation. */
    fun <T> withProjection(expected: Projection, action: () -> T): T = synchronized(this) {
        check(read() == expected) { "Native profile projection changed" }
        action()
    }
    fun select(id: String): Projection
    fun save(profile: UserProfile, adding: Boolean): Projection
    fun remove(id: String): Projection
}
