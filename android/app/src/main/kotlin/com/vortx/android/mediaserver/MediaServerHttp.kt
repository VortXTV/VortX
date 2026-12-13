package com.vortx.android.mediaserver

import com.vortx.android.integrations.IntegrationsHttp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import okhttp3.Call
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONObject
import java.io.IOException

/** A login, Quick Connect secret or server token never follows a Location header. */
internal class MediaServerHttp(
    private val calls: Call.Factory = client,
    private val homeCurrent: (() -> Boolean)? = null,
    private val homeRefused: ((Int) -> Unit)? = null,
    private val signInCurrent: (() -> Boolean)? = null,
) {
    companion object {
        const val HOME_NETWORK_FAILURE = -1
        val client by lazy {
            OkHttpClient.Builder().followRedirects(false).followSslRedirects(false)
                .retryOnConnectionFailure(false).build()
        }
    }

    suspend fun request(method: String, urlString: String, headers: Map<String, String>,
                        body: String? = null, libraryCurrent: (() -> Boolean)? = null): IntegrationsHttp.Response = withContext(Dispatchers.IO) {
        try {
            val request = Request.Builder().url(urlString).apply {
                headers.forEach { (name, value) -> header(name, value) }
                method(method, if (method == "POST")
                    body.orEmpty().toRequestBody("application/json".toMediaType()) else null)
            }.build()
            val call = calls.newCall(request)
            if (libraryCurrent != null || homeCurrent != null) {
                currentCoroutineContext().ensureActive()
                check(libraryCurrent?.invoke() != false && homeCurrent?.invoke() != false) { "Library changed" }
            }
            suspend fun checkSignIn() {
                if (signInCurrent == null) return
                currentCoroutineContext().ensureActive()
                if (!signInCurrent()) throw kotlinx.coroutines.CancellationException("Sign-in retired")
            }
            checkSignIn()
            call.execute().use {
                checkSignIn()
                // Report at headers. Cancellation can discard the return from withContext.
                if (it.code == 401 || it.code == 403) homeRefused?.invoke(it.code)
                if (!it.isSuccessful) return@withContext IntegrationsHttp.Response(it.code, "")
                if (libraryCurrent != null) {
                    currentCoroutineContext().ensureActive()
                    check(libraryCurrent()) { "Library changed" }
                    // Limit the decoded body as well as the requested page, even without Content-Length.
                    check(!it.body.source().request(1_048_577L)) { "Library page too large" }
                }
                IntegrationsHttp.Response(it.code, it.body.string())
            }
        } catch (_: IllegalArgumentException) {
            // Invalid request text must never reach error messages with a token attached.
            IntegrationsHttp.Response(0, "")
        } catch (error: IOException) {
            // Home must distinguish transport loss from malformed requests and responses.
            if (homeCurrent != null) currentCoroutineContext().ensureActive()
            val network = homeCurrent != null && error !is java.net.ProtocolException &&
                error !is java.util.zip.ZipException && error !is javax.net.ssl.SSLException && error !is java.io.EOFException
            IntegrationsHttp.Response(if (network) HOME_NETWORK_FAILURE else 0, "")
        }
    }
}

internal fun validServerField(value: String): Boolean =
    value.isNotBlank() && value.all { it in '!'..'~' && it != '"' && it != '\\' && it != ',' }

internal fun MediaServerConfig.accessHeaders(): Map<String, String> {
    require(kind != MediaServerKind.PLEX && validServerField(apiKey)) { "Invalid server credential." }
    val device = deviceId?.takeIf(::validServerField)?.let { ", DeviceId=\"$it\"" }.orEmpty()
    val auth = "MediaBrowser Token=\"$apiKey\", Client=\"VortX\", Device=\"VortX\", Version=\"1\"$device"
    return buildMap {
        put("Authorization", auth)
        if (kind == MediaServerKind.EMBY) put("X-Emby-Token", apiKey)
        put("Accept", "application/json")
    }
}

internal fun requireServerAccess(status: Int) {
    when (status) {
        401 -> throw MediaServerProviderException.AuthFailed
        403 -> throw MediaServerProviderException.Denied
        429 -> throw MediaServerProviderException.ProviderError("Too many requests. Wait before trying again.")
    }
}

/** Only a complete, explicitly restrictive server policy can establish a device-specific refusal. */
internal fun deviceExcluded(user: JSONObject, device: String): Boolean {
    val policy = user.optJSONObject("Policy") ?: return false
    if (policy.has("IsAdministrator") && policy.opt("IsAdministrator") != false) return false
    if (policy.opt("EnableAllDevices") != false) return false
    val devices = policy.optJSONArray("EnabledDevices") ?: return false
    return (0 until devices.length()).all {
        val allowed = devices.opt(it) as? String ?: return false
        allowed.isNotBlank() && !allowed.equals(device, ignoreCase = true)
    }
}
