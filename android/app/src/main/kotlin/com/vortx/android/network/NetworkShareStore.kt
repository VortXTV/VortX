package com.vortx.android.network

import android.content.Context
import com.vortx.android.model.Playable
import com.vortx.android.security.FailClosedCredentialStore
import java.util.UUID
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONArray
import org.json.JSONObject

/**
 * The network shares saved on this device (Apple `NetworkShareStore`): WebDAV, web folders and SMB. The non-secret list lives in the shared
 * `vortx_settings` file under `vortx.networkShares.list` (excluded from settings sync, see SettingsBackup); each
 * password lives only in the encrypted credential store under `vortx.networkshare.<id>.password`. Device-local
 * by design: a share is an address on this network.
 */
class NetworkShareStore private constructor(context: Context) {
    private val client by lazy { NetworkShareClient() }
    private val smb by lazy { NetworkShareSmbClient() }
    private val prefs = context.applicationContext.getSharedPreferences(SETTINGS_FILE, Context.MODE_PRIVATE)
    private val secrets by lazy { FailClosedCredentialStore(context, ENCRYPTED_FILE, tag = TAG) }
    private val relay by lazy { NetworkShareSmbRelay(smb::open) }
    private val _shares = MutableStateFlow(load())
    val shares: StateFlow<List<NetworkShare>> = _shares.asStateFlow()
    internal val pins = NetworkFolderPins({ shares.value }, { secrets.confirmedSnapshot(*it) },
        { before, after -> secrets.replaceConfirmed(before, after) })

    /** Checks the address, works out SMB, WebDAV or web folder, and saves the share once its root actually lists. */
    suspend fun add(name: String, address: String, username: String, password: String): NetworkShare {
        val user = username.trim()
        val login = NetworkShareClient.Login(user, if (user.isEmpty()) "" else password)
        val smbRoot = NetworkSharePolicy.smbRootUrl(address)
        val root: String
        val kind: NetworkShareKind
        if (smbRoot != null) {
            smb.list(smbRoot, smbRoot, login)   // saved only once it lists
            root = smbRoot; kind = NetworkShareKind.SMB
        } else {
            root = NetworkSharePolicy.rootUrl(address) ?: throw NetworkShareException(NetworkShareException.Reason.INVALID_ADDRESS)
            kind = client.detect(root, login)
        }
        val share = NetworkShare(
            id = UUID.randomUUID().toString(),
            name = name.trim().ifEmpty { runCatching { java.net.URI(root).host }.getOrNull() ?: root },
            kind = kind, url = root, username = user, addedAtMs = System.currentTimeMillis(),
        )
        if (user.isNotEmpty() && !secrets.set(passwordKey(share.id), password)) {
            throw NetworkShareException(NetworkShareException.Reason.CREDENTIAL_STORAGE)
        }
        _shares.value = listOf(share) + _shares.value
        save()
        return share
    }

    internal fun remove(share: NetworkShare, viewer: NetworkFolderViewer): Boolean {
        if (!pins.clearForRemoval(viewer, share, passwordKey(share.id))) return false
        val remaining = _shares.value.filterNot { it.id == share.id }
        if (!save(remaining, confirm = true)) return false
        _shares.value = remaining
        return true
    }

    internal fun contains(share: NetworkShare): Boolean = shares.value.singleOrNull { it.id == share.id } === share

    /** The visible contents of [folder] (the share root when null). */
    suspend fun list(share: NetworkShare, folder: String? = null, current: () -> Boolean = { true }): List<NetworkShareEntry> {
        val target = folder ?: share.url
        if (!contains(share) || !current() || !NetworkSharePolicy.isInside(target, share.url))
            throw NetworkShareException(NetworkShareException.Reason.REDIRECTED_AWAY)
        val admitted = { contains(share) && current() }
        return if (share.kind == NetworkShareKind.SMB) smb.list(target, share.url, login(share), admitted)
        else client.list(target, share.kind, share.url, login(share), admitted)
    }

    /**
     * What the player opens for a file from this share: the final address after the server's own redirects
     * (followed only within the share), and the login only when that address is inside it.
     */
    suspend fun playbackTarget(share: NetworkShare, url: String, title: String, current: () -> Boolean,
                               retained: () -> Boolean, openFile: () -> Boolean): Playable {
        if (!contains(share) || !current()) throw NetworkShareException(NetworkShareException.Reason.UNAUTHORIZED)
        val login = login(share)
        if (share.kind == NetworkShareKind.SMB) {
            // The player cannot speak SMB; it opens a loopback address that streams this one file, with no login in it.
            if (!NetworkSharePolicy.isInside(url, share.url)) throw NetworkShareException(NetworkShareException.Reason.REDIRECTED_AWAY)
            val location = NetworkSharePolicy.smbLocation(url)?.takeIf { it.share != null && it.path.isNotEmpty() }
                ?: throw NetworkShareException(NetworkShareException.Reason.INVALID_ADDRESS)
            if (!current()) throw NetworkShareException(NetworkShareException.Reason.UNAUTHORIZED)
            val lease = relay.prepare(SmbTarget(location, login, location.path.substringAfterLast('\\'), retained, openFile))
                ?: throw NetworkShareException(NetworkShareException.Reason.UNREACHABLE)
            return Playable(url = lease.address, title = title, playbackLease = lease, providerAdmission = lease::isCurrent)
        }
        val final = client.resolveForPlayback(url, share.url, login) { contains(share) && current() }
        return Playable(url = final, title = title, providerAdmission = retained,
            headers = NetworkSharePolicy.headers(final, share.url, login.username, login.password))
    }

    private fun login(share: NetworkShare): NetworkShareClient.Login =
        if (share.username.isEmpty()) NetworkShareClient.Login("", "")
        else NetworkShareClient.Login(share.username, secrets.string(passwordKey(share.id))
            ?: throw NetworkShareException(NetworkShareException.Reason.UNAUTHORIZED))

    private fun load(): List<NetworkShare> {
        val raw = runCatching { prefs.getString(LIST_KEY, null) }.getOrNull() ?: return emptyList()
        val array = runCatching { JSONArray(raw) }.getOrNull() ?: return emptyList()
        return (0 until array.length()).mapNotNull { index ->
            val o = array.optJSONObject(index) ?: return@mapNotNull null
            val kind = NetworkShareKind.fromStorage(o.optString("kind")) ?: return@mapNotNull null
            val raw = o.optString("url")
            val url = (if (kind == NetworkShareKind.SMB) NetworkSharePolicy.smbRootUrl(raw) else NetworkSharePolicy.rootUrl(raw))
                ?: return@mapNotNull null
            NetworkShare(o.optString("id").ifEmpty { return@mapNotNull null }, o.optString("name"), kind, url,
                o.optString("username"), o.optLong("addedAtMs"))
        }
    }

    private fun save(shares: List<NetworkShare> = _shares.value, confirm: Boolean = false): Boolean {
        val array = JSONArray()
        shares.forEach { share ->
            array.put(JSONObject().put("id", share.id).put("name", share.name).put("kind", share.kind.storageValue)
                .put("url", share.url).put("username", share.username).put("addedAtMs", share.addedAtMs))
        }
        val edit = prefs.edit().putString(LIST_KEY, array.toString())
        if (confirm) return edit.commit()
        edit.apply()
        return true
    }

    companion object {
        const val LIST_KEY = "vortx.networkShares.list"
        private const val SETTINGS_FILE = "vortx_settings"
        internal const val ENCRYPTED_FILE = "vortx_network_shares"
        private const val TAG = "NetworkShareStore"
        private fun passwordKey(id: String) = "vortx.networkshare.${id.lowercase()}.password"

        @Volatile private var instance: NetworkShareStore? = null

        fun shared(context: Context): NetworkShareStore =
            instance ?: synchronized(this) { instance ?: NetworkShareStore(context.applicationContext).also { instance = it } }
    }
}
