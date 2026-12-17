package com.vortx.android.usenet

import com.vortx.android.debrid.DebridCredentialSnapshot
import com.vortx.android.debrid.DebridOwnerScope
import com.vortx.android.debrid.DebridOwnerToken
import java.security.MessageDigest

/**
 * Why an NZB could not be played through the viewer's own providers, read only from the engine's fixed
 * failure codes (never provider text). Mirrors the Apple `UsenetLocalFailure`.
 */
internal enum class UsenetLocalFailure {
    /** The indexer would not hand over a usable NZB (a limit, an API key problem, a removed release). */
    INDEXER_REFUSED,
    PROVIDER_TIMEOUT,
    EPISODE_NOT_FOUND,
    UNSUPPORTED_ARCHIVE,
    /** Missing or duplicate parts, a wrong part count, a corrupt article. */
    INCOMPLETE,
    PROVIDERS_COULD_NOT_FETCH,
    /** Every article was missing on every provider the engine tried: the release is gone from them. */
    MISSING_ON_EVERY_PROVIDER,
    TOO_LARGE,
    OTHER;

    companion object {
        private val incompleteCodes = listOf("article_integrity", "nzb_segment_gap", "nzb_duplicate_segment",
            "nzb_claim_mismatch", "yenc_crc", "archive_volume_gap", "article_missing")

        fun of(reason: String?): UsenetLocalFailure = when {
            reason == null -> OTHER
            reason.contains(NativeNzbTransport.MISSING_ON_EVERY_PROVIDER) -> MISSING_ON_EVERY_PROVIDER
            reason.contains("nzb_indexer_error") || reason.contains("nzb_indexer_http_") ||
                reason.contains("nzb_unreadable") -> INDEXER_REFUSED
            reason.contains("provider_timeout") || reason.startsWith("timeout_") -> PROVIDER_TIMEOUT
            reason.contains("selection_") -> EPISODE_NOT_FOUND
            reason.contains("unsupported_archive") -> UNSUPPORTED_ARCHIVE
            incompleteCodes.any { reason.contains(it) } -> INCOMPLETE
            reason.contains("provider_unavailable") -> PROVIDERS_COULD_NOT_FETCH
            reason.contains("resource_limit") -> TOO_LARGE
            else -> OTHER
        }

        fun isIndexerRefusal(reason: String?): Boolean = of(reason) == INDEXER_REFUSED

        /**
         * Failures TorBox can get past (its own servers may still hold a release missing on the viewer's). Never
         * an indexer refusal: TorBox would fetch the same refused link.
         */
        fun cloudCanRecover(reason: String?): Boolean =
            of(reason) in setOf(PROVIDER_TIMEOUT, INCOMPLETE, UNSUPPORTED_ARCHIVE, MISSING_ON_EVERY_PROVIDER)
    }
}

/** A configured login that could not be tried. Reasons and copy never carry data from the provider. */
internal enum class UsenetLoginBlock(val reason: String, val message: String) {
    RESTRICTED("saved_usage_restricted",
        "Check Usenet servers in Settings. Enable an unmetered primary. If your player cannot enforce these limits, disable backup, metered and excluded servers or choose another source."),
    TLS_REQUIRED("secure_login_required",
        "A Usenet login needs TLS. Check the secure port in Settings under Usenet servers, or choose another source."),
    STORE_UNAVAILABLE("provider_store_unavailable",
        "Your saved Usenet accounts could not be read. Please try again."),
}

/** What to tell the viewer, chosen only from the engine's fixed codes. Mirrors the Apple `UsenetFailureMessage`. */
internal object UsenetFailureMessages {
    const val TORBOX_NOT_TRIED = "TorBox wasn't tried because you use your own usenet providers."
    private const val GENERIC = "This NZB source could not be started. Check that the provider is available and try another source."

    fun forLocalReason(reason: String?): String? = when (UsenetLocalFailure.of(reason)) {
        UsenetLocalFailure.INDEXER_REFUSED -> indexerRefusal(
            reason?.substringAfter("nzb_indexer_error_code_", "")?.toIntOrNull(),
            reason?.substringAfter("nzb_indexer_http_", "")?.toIntOrNull())
        UsenetLocalFailure.PROVIDER_TIMEOUT ->
            "Your usenet providers didn't finish opening this release in time. Try again, or pick a release split into fewer parts."
        UsenetLocalFailure.EPISODE_NOT_FOUND ->
            "This NZB doesn't contain this episode in a way VortX can identify. Try a single-episode release."
        UsenetLocalFailure.UNSUPPORTED_ARCHIVE ->
            "This release is packed in a way on-device playback can't read (compressed or encrypted). Try another release."
        UsenetLocalFailure.INCOMPLETE ->
            "This NZB is incomplete or damaged, so it can't be played from your usenet providers. Try another release."
        UsenetLocalFailure.PROVIDERS_COULD_NOT_FETCH ->
            "Your usenet providers couldn't fetch this release. It may have been removed or be incomplete. Try another release."
        UsenetLocalFailure.MISSING_ON_EVERY_PROVIDER ->
            "This release is no longer available on any of your usenet providers. Try another release."
        UsenetLocalFailure.TOO_LARGE -> "This release is too large to open on this device right now. Try another release."
        UsenetLocalFailure.OTHER -> UsenetLoginBlock.entries.firstOrNull { it.reason == reason }?.message
    }

    /** The viewer-facing text for an own-provider failure, or null to keep the transport's own error. */
    fun forFailure(error: NativeNzbTransport.Unavailable): String? {
        val message = forLocalReason(error.reason) ?: (if (error.torBoxNotTried) GENERIC else return null)
        return if (error.torBoxNotTried && !UsenetLocalFailure.isIndexerRefusal(error.reason)) "$message $TORBOX_NOT_TRIED"
        else message
    }

    /** Newznab codes: 100-102 and 910 are key or account problems, 300 a removed item, 500 and 501 limits. */
    private fun indexerRefusal(code: Int?, status: Int?): String = when {
        code in setOf(500, 501) || status == 429 ->
            "Your indexer refused this download because its download limit has been reached. Try a release from another indexer, or try again later."
        code in setOf(100, 101, 102, 910) || status in setOf(401, 403) ->
            "Your indexer refused this download because of an API key or account problem. Check the indexer in Settings, or try a release from another indexer."
        code == 300 || status in setOf(404, 410) ->
            "Your indexer no longer has this release (it was removed). Try a release from another indexer."
        else ->
            "Your indexer refused to hand over this NZB (a download limit, an API key problem, or a removed release). Try a release from another indexer."
    }
}

/**
 * The one TorBox download each TorBox account may start for an NZB after the viewer's own providers failed in a
 * way TorBox can fix. Keep only digests of the key and release in process memory. A link can contain credentials.
 */
internal object UsenetFallbackCreates {
    private val claims = mutableMapOf<Triple<DebridOwnerScope, String, String>, Claim>()

    // The same account keeps its issued limit across logins. Only the original attempt can settle a pending claim.
    class Claim internal constructor(
        private val slot: Triple<DebridOwnerScope, String, String>,
        private val owner: DebridOwnerToken,
        private val revision: Long,
    ) {
        private var issued = false

        fun matches(credential: DebridCredentialSnapshot, nzb: String): Boolean =
            credential.owner == owner && credential.revision == revision &&
                slot.second == digest(credential.key) && slot.third == digest(nzb) &&
                synchronized(claims) { claims[slot] === this && !issued }

        // Spend before submission. A lost reply does not prove the provider rejected it.
        fun spend(): Boolean = synchronized(claims) {
            if (claims[slot] !== this || issued) return@synchronized false
            issued = true
            true
        }

        fun release() {
            synchronized(claims) { if (!issued && claims[slot] === this) claims.remove(slot) }
        }
    }

    fun claim(credential: DebridCredentialSnapshot, nzb: String): Claim? {
        val owner = credential.owner ?: return null
        if (credential.key.isBlank() || credential.revision < 0 || nzb.isBlank()) return null
        val slot = Triple(owner.scope, digest(credential.key), digest(nzb))
        return synchronized(claims) {
            if (slot in claims) null else Claim(slot, owner, credential.revision).also { claims[slot] = it }
        }
    }

    private fun digest(value: String): String =
        MessageDigest.getInstance("SHA-256").digest(value.toByteArray()).joinToString("") { "%02x".format(it) }
}
