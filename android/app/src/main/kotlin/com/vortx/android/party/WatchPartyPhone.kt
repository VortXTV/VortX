package com.vortx.android.party

import com.vortx.android.sync.VortXCrypto
import java.security.SecureRandom
import org.json.JSONObject

/** One optional browser companion. All decisions run on the owning session's main dispatcher. */
internal class WatchPartyPhone(
    private val room: String,
    private val generation: String,
    private val roomKey: ByteArray,
    private val host: Boolean,
    private val now: () -> Long,
    /** Identity of the current opted-in chat grant, or null on any loss of authority. */
    private val access: () -> Any?,
    private val send: (JSONObject) -> Unit,
    private val control: (String) -> Boolean,
    private val show: (View?) -> Unit,
) {
    enum class Phase { AVAILABLE, OPENING, SCAN, APPROVE, APPROVING, LINKED }
    data class View(val ticket: Any, val phase: Phase, val host: Boolean, val remote: Boolean,
                    val secondsLeft: Int, val qr: String?, val code: String?) {
        override fun toString() = "PartyPhoneView($phase)"
    }

    private class Attempt(random: SecureRandom, started: Long) {
        val pair = WatchPartyWire.encodeUrl(ByteArray(18).also(random::nextBytes))
        val key = ByteArray(32).also(random::nextBytes)
        var deadline = Math.addExact(started, 120_000L)
        var phone: String? = null
        var code: String? = null
        var qr: String? = null
        var remote = false
        var sequence = 0L
        var lastCommand = 0L
        fun frame(name: String) = JSONObject().put("kind", "chat.phone.$name").put("pair", pair)
        fun clear() {
            key.fill(0)
            phone = null; code = null; qr = null
            sequence = 0; remote = false
        }
    }

    private val random = SecureRandom()
    private var grant: Any? = null
    private var attempt: Attempt? = null
    private var phase = Phase.AVAILABLE
    private var ticket = Any()

    private fun transition(next: Phase) {
        phase = next
        ticket = Any()
        display()
    }

    private fun display() {
        val active = attempt
        val remaining = if (active == null || phase == Phase.LINKED) 0
            else ((active.deadline - now() + 999L) / 1000L).coerceIn(0, 120).toInt()
        show(grant?.let { View(ticket, phase, host, active?.remote == true, remaining, active?.qr, active?.code) })
    }

    /** Clear local permission and pairing material before even attempting a best-effort remote cancel. */
    private fun drop(notify: Boolean = true) {
        val old = attempt
        attempt = null
        old?.clear()
        transition(Phase.AVAILABLE)
        if (old != null && notify) {
            try { send(old.frame("cancel")) } catch (_: Exception) { /* the socket may already be closed */ }
        }
    }

    fun retire() {
        grant = null
        drop(notify = false)
    }

    fun update() {
        val current = access()
        if (grant !== current) {
            grant = current
            drop()
        } else if (attempt?.let { phase != Phase.LINKED && now() >= it.deadline } == true) drop()
        else display()
    }

    private fun current(active: Attempt): Boolean {
        update()
        return grant != null && attempt === active
    }

    private fun transmit(active: Attempt, frame: JSONObject): Boolean {
        if (!current(active)) return false
        return try { send(frame); true } catch (_: Exception) { drop(); false }
    }

    fun open(expected: Any): Boolean {
        update()
        if (grant == null || ticket !== expected || attempt != null) return false
        val fresh = Attempt(random, now())
        attempt = fresh
        transition(Phase.OPENING)
        return transmit(fresh, fresh.frame("open"))
    }

    fun approve(expected: Any, controls: Boolean): Boolean {
        update()
        val active = attempt ?: return false
        if (phase != Phase.APPROVE || ticket !== expected || controls && !host) return false
        val peer = active.phone ?: return false
        val code = active.code ?: return false
        val box = try {
            val derived = WatchPartyChatWire.derive(roomKey, generation)
            try {
                val aad = "vortx/watch-party/phone/open/v1\n$generation\n$peer\n${if (controls) "1" else "0"}".toByteArray()
                WatchPartyWire.encodeUrl(checkNotNull(VortXCrypto.aesGcmSealCombined(active.key, derived, aad)))
            } finally { derived.fill(0) }
        } catch (_: Exception) { drop(); return false }
        if (!current(active) || ticket !== expected) return false
        active.code = null
        active.remote = controls
        if (!controls) active.key.fill(0)
        transition(Phase.APPROVING)
        return transmit(active, active.frame("approve").put("phone", peer).put("code", code)
            .put("remote", controls).put("box", box))
    }

    /** A phone approved for one source cannot control the next. Keep established chat-only links. */
    fun retirePlayback() {
        if (attempt != null && (phase != Phase.LINKED || attempt?.remote == true)) drop()
    }

    fun dismissSetup() {
        if (phase != Phase.LINKED && attempt != null) drop()
    }

    fun disconnect(expected: Any): Boolean {
        update()
        if (attempt == null || ticket !== expected) return false
        drop()
        return true
    }

    fun receive(frame: JSONObject) {
        val active = attempt ?: return
        if (frame.opt("pair") != active.pair || !current(active)) return
        try {
            when (frame.opt("kind")) {
                "chat.phone.ticket" -> {
                    if (phase != Phase.OPENING || frame.length() != 4 || frame.strictLong("expiresIn") != 120L) return
                    val token = frame.strictString("ticket")
                    if (!WatchPartyWire.opaque(token, 32, 32)) return
                    active.qr = "https://party.vortx.tv/chat#v=1&room=$room&ticket=$token&key=${WatchPartyWire.encodeUrl(active.key)}"
                    transition(Phase.SCAN)
                }
                "chat.phone.pending" -> {
                    if (phase != Phase.SCAN || frame.length() != 5) return
                    val peer = frame.strictString("phone")
                    val code = frame.strictString("code")
                    val seconds = frame.strictLong("expiresIn")
                    if (!WatchPartyWire.opaque(peer, 24, 24) || code.length != 6 || code.any { it !in '0'..'9' } ||
                        seconds !in 1L..120L) return
                    active.deadline = minOf(active.deadline, Math.addExact(now(), seconds * 1000L))
                    active.qr = null
                    active.phone = peer
                    active.code = code
                    transition(Phase.APPROVE)
                }
                "chat.phone.on" -> {
                    if (phase != Phase.APPROVING || frame.length() != 4) return
                    if (frame.opt("phone") != active.phone || frame.opt("remote") != active.remote) {
                        drop()
                        return
                    }
                    transition(Phase.LINKED)
                }
                "chat.phone.off" -> if (frame.length() == 2) drop(notify = false)
                "chat.phone.control" -> {
                    if (phase != Phase.LINKED || frame.length() != 5 || frame.opt("phone") != active.phone) return
                    if (!host || !active.remote) return
                    apply(active, frame)
                }
            }
        } catch (_: Exception) {
            // Bad optional traffic cannot take playback down. A corrupt command retires this grant.
            if (attempt === active && frame.opt("kind") == "chat.phone.control") drop()
        }
    }

    private fun apply(active: Attempt, frame: JSONObject) {
        val seq = frame.strictLong("seq")
        require(seq == active.sequence + 1)
        val box = frame.strictString("box")
        require(box.length in 43..50)
        val body = requireNotNull(WatchPartyWire.decodeUrl(box))
        val aad = "vortx/watch-party/phone/control/v1\n$generation\n${active.phone}\n$seq".toByteArray()
        val clear = requireNotNull(VortXCrypto.aesGcmOpenCombined(active.key, body, aad))
        val command = try { clear.decodeToString(throwOnInvalidSequence = true) } finally { clear.fill(0) }
        require(command in setOf("play", "pause", "back10", "forward10"))
        if (!current(active) || phase != Phase.LINKED || !active.remote || !host) return
        val time = now()
        val spaced = active.sequence == 0L || time - active.lastCommand >= 750L
        active.sequence = seq
        if (spaced) active.lastCommand = time
        val ok = spaced && control(command)
        transmit(active, active.frame("result").put("phone", active.phone).put("seq", seq).put("ok", ok))
    }
}

/** Never deliberately jump beyond the last playable instant or exceed the room's media limit. */
internal fun phoneSeekTarget(command: String, position: Long, duration: Long): Long? {
    val delta = when (command) { "back10" -> -10_000L; "forward10" -> 10_000L; else -> return null }
    if (duration <= 0 || position !in 0 until duration || position > 86_400_000L) return null
    return (position + delta).coerceIn(0, minOf(duration - 1, 86_400_000L))
}
