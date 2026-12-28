package com.vortx.android.ui

import com.vortx.android.pairing.AddonPairingProtocol
import com.vortx.android.ui.displayLabel
import java.net.URI

/** The QR and browser must point to the exact session polled for this viewer. */
internal fun isPairingPage(value: String, token: String? = null): Boolean {
    val prefix = AddonPairingProtocol.RELAY_BASE_URL + "/p#"
    if (!value.startsWith(prefix) || value.length > prefix.length + AddonPairingProtocol.MAX_TOKEN_LENGTH) return false
    val fragment = value.substring(prefix.length)
    return AddonPairingProtocol.isStrictToken(fragment) && (token == null || fragment == token)
}

/** The relay reports epoch milliseconds. Older Android poll snapshots may supply epoch seconds. */
internal fun pairingExpired(expiry: Long?, nowMs: Long = System.currentTimeMillis()): Boolean =
    expiry != null && expiry <= if (expiry < 100_000_000_000L) nowMs / 1000 else nowMs

internal fun safeAddonHost(value: String): String? = runCatching { URI(value).host }.getOrNull()

// A missing manifest name can arrive as the entire (often private) transport URL.
internal fun safeAddonName(name: String, transportUrl: String): String? =
    name.displayLabel(allowed = { it != transportUrl && "://" !in it }).takeIf(String::isNotBlank)
        ?: safeAddonHost(transportUrl)

// The store has the same privacy requirements as the installed list. Never save links in a lazy-list key.
internal fun storeRowKey(transportUrl: String): String = java.security.MessageDigest.getInstance("SHA-256")
    .digest(transportUrl.toByteArray(Charsets.UTF_8)).toHexString()

internal fun isAddonWebPage(value: String): Boolean = runCatching {
    val uri = URI(value)
    uri.scheme.equals("https", ignoreCase = true) && !uri.host.isNullOrBlank() && uri.rawUserInfo == null
}.getOrDefault(false)
