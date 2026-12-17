package com.vortx.android.player

import java.util.concurrent.atomic.AtomicReference
import org.json.JSONObject

// Public, single-period CENC test vector and non-persistent ClearKey service. No account headers.
// https://github.com/Axinom/public-test-vectors/blob/master/TestVectors-v7-v8.md#v7-multidrm-singlekey
// https://github.com/Axinom/public-test-vectors#usage-of-axinom-drm
private const val DIRECTORY = "https://media.axprod.net/TestVectors/v7-MultiDRM-SingleKey/"
internal const val REFERENCE_MPD = DIRECTORY + "Manifest_1080p_ClearKey.mpd"
internal const val REFERENCE_LICENCE = "https://clearkey.axprod.net/AcquireLicense"
private val childPart = Regex("[a-zA-Z0-9_-][a-zA-Z0-9_.-]{0,127}")

/** Restrict manifest children to this asset's HTTPS directory. Never follow a redirect. */
internal fun referenceMedia(url: String): Boolean {
    if (url == REFERENCE_MPD) return true
    if (url.length > 1024 || !url.startsWith(DIRECTORY) || url.endsWith(".mpd", ignoreCase = true)) return false
    return url.substring(DIRECTORY.length).split('/').all(childPart::matches)
}

internal data class ReferenceDevice(val localSecureDisplay: Boolean, val supported: Boolean, val decoder: Boolean)

/** One tap, one native verdict. Presentation and all I/O share this same revocable lifetime. */
internal class ReferenceTrial(
    private val generation: Long,
    private val ageMs: () -> Long,
    private val current: () -> Boolean,
    private val retainedRoute: () -> Boolean,
) {
    private enum class State { NEW, CHECKING, ATTEMPT, REQUESTING, LICENSED, CLOSED }
    private val state = AtomicReference(State.NEW)
    private fun valid(limit: Long) = runCatching { current() && ageMs() in 0L until limit }.getOrDefault(false)

    fun authorise(profile: String, device: ReferenceDevice, resolve: (JSONObject) -> JSONObject): Boolean {
        if (!state.compareAndSet(State.NEW, State.CHECKING)) return false
        val approved = runCatching {
            if (profile.isBlank() || generation <= 0 || !device.localSecureDisplay || !device.supported ||
                !device.decoder || !valid(30_000)) return@runCatching false
            val age = ageMs()
            if (age !in 0L until 30_000) return@runCatching false
            val request = JSONObject().put("kind", "protected_reference_v1").put("profileId", profile)
                .put("asset", "axinom_v7_singlekey_1080p").put("generation", generation)
                .put("explicitPlay", true).put("localSecureDisplay", device.localSecureDisplay)
                .put("supported", device.supported).put("decoderAllowed", device.decoder)
                .put("outputAllowed", device.localSecureDisplay).put("ageMs", age)
            if (state.get() != State.CHECKING) return@runCatching false
            val reply = resolve(request)
            reply.length() == 6 && reply.opt("kind") == "protected_reference_v1" &&
                reply.integer("version") == 1L && reply.integer("generation") == generation &&
                reply.integer("remainingMs") == 30_000L - age && reply.opt("attemptOnly") == true &&
                reply.opt("backend") == "media3" && valid(30_000)
        }.getOrDefault(false)
        if (!approved) close()
        return approved && state.compareAndSet(State.CHECKING, State.ATTEMPT)
    }

    fun live(): Boolean {
        val cap = when (state.get()) {
            State.ATTEMPT, State.REQUESTING -> 30_000L
            State.LICENSED -> 120_000L
            else -> return false
        }
        // A route can change during a read, before the display listener is delivered. Check
        // the admitted owner and output again on every handoff, including the platform callback.
        if (!valid(cap) || !runCatching(retainedRoute).getOrDefault(false) || !valid(cap)) close()
        return state.get() != State.CLOSED
    }

    // The engine permits one attempt. Only the platform's keys-loaded event permits presentation.
    fun beginLicence() = live() && state.compareAndSet(State.ATTEMPT, State.REQUESTING)
    fun keysLoaded() = live() && state.compareAndSet(State.REQUESTING, State.LICENSED)
    fun presentable() = state.get() == State.LICENSED && live()

    fun close() { state.set(State.CLOSED) }

    private fun JSONObject.integer(key: String): Long? = when (val value = opt(key)) {
        is Int -> value.toLong()
        is Long -> value
        else -> null
    }
}
