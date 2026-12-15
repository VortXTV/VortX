package com.vortx.android.party

import org.json.JSONObject
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/** One TV pairing attempt. Only the phone sees the fragment. Only the TV receives the read token. */
internal class WatchPartyHandoff {
    private val key = WatchPartyWire.roomKey()
    private var box: String? = null
    private var read: String? = null
    private var closed = false

    fun begin(response: JSONObject): String {
        check(!closed && box == null)
        require(response.length() == 3 && response.strictLong("expiresIn") == 120L)
        val id = response.strictString("box")
        val token = response.strictString("read")
        require(WatchPartyWire.opaque(id, 32, 32) && WatchPartyWire.opaque(token, 32, 32) && id != token)
        box = id
        read = token
        return "https://party.vortx.tv/join#v=1&box=$id&key=" + WatchPartyWire.encodeUrl(key)
    }

    fun readBody(): JSONObject = JSONObject().put("box", checkNotNull(box)).put("read", checkNotNull(read))

    fun open(response: JSONObject): WatchPartyInvite {
        val id = checkNotNull(box)
        require(response.length() == 2)
        val nonce = requireNotNull(WatchPartyWire.decodeUrl(response.strictString("nonce")))
        require(nonce.size == 12)
        val encoded = response.strictString("data")
        require(WatchPartyWire.opaque(encoded, 23, 1387))
        val sealed = Base64.getUrlDecoder().decode(encoded)
        require(sealed.size in 17..1040 && WatchPartyWire.encodeUrl(sealed) == encoded)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(128, nonce))
        cipher.updateAAD("vortx/watch-party/handoff/v1\n$id".toByteArray(Charsets.UTF_8))
        val clear = cipher.doFinal(sealed)
        return try {
            requireNotNull(WatchPartyInvite.parse(clear.decodeToString(throwOnInvalidSequence = true)))
        } finally { clear.fill(0) }
    }

    fun close() {
        closed = true
        key.fill(0)
        box = null
        read = null
    }

    override fun toString() = "WatchPartyHandoff(redacted)"
}
