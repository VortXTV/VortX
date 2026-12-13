package com.vortx.android.party

import com.vortx.android.sync.VortXCrypto
import java.text.Normalizer
import java.util.Base64
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec
import org.json.JSONObject

/** An opaque room key is already shared through the invite. No account key participates. */
internal object WatchPartyChatWire {
    private val privateText = Regex("""[A-Za-z0-9_-]{22,}|[0-9]{7,}|[\p{L}\p{N}][.。][\p{L}\p{N}]""")

    // Use the same policy after authenticated decryption. A peer cannot turn the panel into a link
    // or an invitation surface by sending an otherwise valid encrypted frame.
    private fun checkText(text: String) {
        require(text.length in 1..240 && text.isNotBlank())
        val normalized = Normalizer.normalize(text, Normalizer.Form.NFKC)
        require(normalized.none {
            it.isISOControl() || it.category == CharCategory.FORMAT || it in "/\\@:#=%\u2028\u2029"
        } && !privateText.containsMatchIn(normalized))
    }

    // HKDF-SHA256 (RFC 5869), one 32-byte expansion block. The room generation is a public salt.
    private fun derive(key: ByteArray, room: String): ByteArray {
        require(key.size == 32 && WatchPartyWire.opaque(room))
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(room.toByteArray(), "HmacSHA256"))
        val prk = mac.doFinal(key)
        return try {
            mac.init(SecretKeySpec(prk, "HmacSHA256"))
            mac.doFinal("vortx/watch-party/chat/key/v1\u0001".toByteArray())
        } finally { prk.fill(0) }
    }

    private fun aad(room: String, sender: String, seq: Long): ByteArray {
        require(WatchPartyWire.opaque(sender, 24, 24) && seq in 1..MAX_SAFE_INTEGER)
        return "vortx/watch-party/chat/message/v1\n$room\n$sender\n$seq".toByteArray()
    }

    fun seal(text: String, key: ByteArray, room: String, sender: String, seq: Long): String {
        checkText(text)
        val clear = text.encodeToByteArray(throwOnInvalidSequence = true)
        try {
            require(clear.size in 1..240)
            val derived = derive(key, room)
            return try {
                WatchPartyWire.encodeUrl(checkNotNull(VortXCrypto.aesGcmSealCombined(derived, clear, aad(room, sender, seq))))
            } finally { derived.fill(0) }
        } finally { clear.fill(0) }
    }

    fun open(ciphertext: String, key: ByteArray, room: String, sender: String, seq: Long): String {
        require(WatchPartyWire.opaque(ciphertext, 39, 1024))
        val combined = Base64.getUrlDecoder().decode(ciphertext)
        require(combined.size in 29..268 && WatchPartyWire.encodeUrl(combined) == ciphertext)
        val derived = derive(key, room)
        val clear = try {
            checkNotNull(VortXCrypto.aesGcmOpenCombined(derived, combined, aad(room, sender, seq)))
        } finally { derived.fill(0) }
        return try {
            clear.decodeToString(throwOnInvalidSequence = true).also(::checkText)
        } finally { clear.fill(0) }
    }
}

/** One ordered socket. Only a server echo can enable chat or add a line. Neither acknowledgements
 *  nor messages advance the leader's sequence, extend a lease or create a playback permit. */
internal class WatchPartyChat(
    private val sender: String,
    private val room: String,
    private val key: ByteArray,
    private val owner: WatchPartyOwnerStamp,
    private val now: () -> Long,
    private val access: () -> Access?,
    private val send: (JSONObject) -> Unit,
    private val show: (View?) -> Unit,
) {
    enum class Device { PHONE, TV }
    data class Access(val device: Device, val profileLifetime: Any)
    enum class Mode { OFF, ENABLING, ON, MUTING }
    class Line(text: String, val mine: Boolean, val at: Long) {
        var text = text
            private set
        fun erase() { text = "" }
        override fun toString() = "PartyChatLine(redacted)"
    }
    data class View(val ticket: Any, val device: Device, val mode: Mode, val lines: List<Line>) {
        override fun toString() = "PartyChatView(redacted)"
    }

    private var grant: Access? = null
    private val device get() = grant?.device
    private var mode = Mode.OFF
    private var ticket = Any()
    private var changedAt = 0L
    private var retired = false
    private var lines = emptyList<Line>()
    private var sent = 0L
    private var lastSent = 0L
    private val received = mutableMapOf<String, Long>()

    private fun clearLines() {
        lines.forEach { it.erase() }
        lines = emptyList()
    }

    private fun transition(next: Mode) {
        ticket = Any()
        changedAt = now()
        mode = next
        clearLines()
    }

    private fun display() {
        show(device?.takeUnless { retired }?.let { View(ticket, it, mode, lines) })
    }

    fun admitted() = !retired && grant != null && access() == grant
    fun visible(view: View) = view.ticket === ticket && device == view.device && admitted()

    private fun request(enabled: Boolean) {
        transition(if (enabled) Mode.ENABLING else Mode.MUTING)
        display()
        try {
            send(JSONObject().put("kind", "chat.set").put("enabled", enabled))
        } catch (_: Exception) { retire() }
    }

    fun pause() {
        grant = null
        ticket = Any()
        clearLines()
        show(null)
        if (!retired && (mode == Mode.ON || mode == Mode.ENABLING)) request(false)
    }

    fun retire() {
        retired = true
        pause()
        received.clear()
    }

    fun update() {
        if (retired) return
        val current = access()
        if (grant != current) {
            if (grant != null) pause()
            grant = current
            ticket = Any()
        }
        val time = now()
        if ((mode == Mode.ENABLING || mode == Mode.MUTING) && time - changedAt >= 5_000) {
            pause()
            retire()
            return
        }
        while (lines.isNotEmpty() && time - lines.first().at >= 60_000) {
            lines.first().erase()
            lines = lines.drop(1)
        }
        display()
    }

    fun set(expected: Any, enabled: Boolean) {
        update()
        if (retired || device == null || expected !== ticket) return
        if (enabled && mode == Mode.OFF || !enabled && (mode == Mode.ON || mode == Mode.ENABLING)) request(enabled)
    }

    private fun anonymous(text: String): Boolean {
        val normalized = Normalizer.normalize(text, Normalizer.Form.NFKC)
        return !normalized.contains(owner.accountId, ignoreCase = true) &&
            !normalized.contains(owner.profileId, ignoreCase = true)
    }

    fun write(expected: Any, text: String): Boolean {
        update()
        if (retired || expected !== ticket || device != Device.PHONE || mode != Mode.ON || sent == MAX_SAFE_INTEGER ||
            sent > 0 && now() - lastSent < 2_000 || text.length > 240 || !anonymous(text)) return false
        val seq = sent + 1
        val box = try { WatchPartyChatWire.seal(text, key, room, sender, seq) } catch (_: Exception) { return false }
        update()
        if (retired || ticket !== expected || device != Device.PHONE || mode != Mode.ON) return false
        sent = seq
        lastSent = now()
        return try {
            send(JSONObject().put("kind", "chat.send").put("seq", seq).put("ciphertext", box))
            true
        } catch (_: Exception) { retire(); false }
    }

    fun receive(frame: JSONObject) {
        update()
        if (retired) return
        if (frame.opt("kind") == "chat.state") {
            val enabled = frame.opt("enabled") as? Boolean ?: return
            if (frame.length() != 2) return
            if (enabled && mode == Mode.ENABLING && device != null) transition(Mode.ON)
            if (!enabled && mode != Mode.OFF) transition(Mode.OFF)
            display()
            return
        }
        if (mode != Mode.ON || device == null || frame.opt("kind") != "chat.message" || frame.length() != 4) return
        val peer = frame.opt("sender") as? String ?: return
        val seq = runCatching { frame.strictLong("seq") }.getOrNull() ?: return
        if (!WatchPartyWire.opaque(peer, 24, 24) || seq <= (received[peer] ?: 0L) ||
            peer == sender && seq > sent || peer !in received && received.size >= 64) return
        val text = try {
            WatchPartyChatWire.open(frame.strictString("ciphertext"), key, room, peer, seq)
        } catch (_: Exception) { return }
        if (!anonymous(text)) return
        update()
        if (retired || mode != Mode.ON || device == null) return
        received[peer] = seq
        if (lines.size == 8) lines.first().erase()
        lines = (lines + Line(text, peer == sender, now())).takeLast(8)
        display()
    }
}
