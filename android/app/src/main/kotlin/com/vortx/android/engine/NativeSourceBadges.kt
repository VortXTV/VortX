package com.vortx.android.engine

import com.vortx.android.config.RemoteConfig
import java.util.concurrent.CancellationException

/** Older native runtimes must never be given profile edits they cannot retain. */
internal object NativeSourceBadges {
    private val supported by lazy {
        try {
            VortxNativeRuntime.create(VortxJniBindings, "profile", "Profile").use {
                accepts(it.resolve("""{"kind":"profile_features"}"""))
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            false
        } catch (_: LinkageError) {
            false
        }
    }

    val enabled get() = RemoteConfig.isFeatureOn("profileBadgeSync", false) && supported

    fun accepts(reply: String): Boolean = try {
        require(reply.length <= 256)
        val result = OHJson.Obj(reply.toByteArray())
        result.keys == setOf("kind", "badgeSettingsVersion") && result.text("kind") == "profile_features" &&
            result.raw("badgeSettingsVersion").contentEquals(OHJson.literal("1"))
    } catch (_: Exception) {
        false
    }
}
