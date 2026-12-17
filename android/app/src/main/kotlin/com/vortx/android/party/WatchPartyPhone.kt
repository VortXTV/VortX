package com.vortx.android.party

import com.vortx.android.sync.VortXCrypto
import java.security.SecureRandom
import org.json.JSONArray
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
    private val tv: (() -> TV?)? = null,
) {
    enum class Phase { AVAILABLE, OPENING, SCAN, APPROVE, APPROVING, LINKED }
    data class View(val ticket: Any, val phase: Phase, val host: Boolean, val remote: Boolean,
                    val secondsLeft: Int, val qr: String?, val code: String?, val television: Boolean = false) {
        override fun toString() = "PartyPhoneView($phase)"
    }

    sealed interface Choice {
        data class Audio(val id: Int) : Choice
        data class Subtitle(val id: Int) : Choice
        data object Off : Choice
    }

    data class Track(val id: Int, val language: String?, val title: String, val selected: Boolean,
                     val forced: Boolean = false, val commentary: Boolean = false, val described: Boolean = false,
                     val sdh: Boolean = false) {
        override fun toString() = "PhoneTrack(redacted)"

        // Never forward a raw label. A title can be a local file name or signed address.
        fun row(): JSONArray {
            val prefix = language.orEmpty().lowercase().takeWhile { it != '-' && it != '_' }
            val code = prefix.takeIf { it.length in 2..3 && it.all { c -> c in 'a'..'z' } } ?: "und"
            val name = title.lowercase()
            var flags = if (selected) 1 else 0
            if (commentary || "commentary" in name) flags = flags or 2
            if (forced || "forced" in name) flags = flags or 4
            if (described || "audio description" in name) flags = flags or 8
            if (sdh || "sdh" in name || "hearing impaired" in name) flags = flags or 16
            return JSONArray().put(code).put(flags)
        }
    }

    class TV(val load: String, val state: State, val position: Long, val duration: Long,
             val audio: List<Track>, val subtitles: List<Track>, val off: Boolean,
             val select: (Choice, () -> Boolean) -> Boolean) {
        enum class State { PLAYING, PAUSED, BUFFERING }
        fun available() = duration in 1L..86_400_000L && position in 0 until duration &&
            audio.count { it.selected } <= 1 && subtitles.count { it.selected } <= (if (off) 0 else 1)
    }

    private class Menu(val token: String, tv: TV, val started: Long) {
        val load = tv.load
        val audio = tv.audio.toList()
        val subtitles = tv.subtitles.toList()
        val off = tv.off

        fun current(fresh: TV?, now: Long) = fresh != null && fresh.available() && now - started in 0 until 15_000L &&
            load == fresh.load && audio == fresh.audio && subtitles == fresh.subtitles && off == fresh.off

        fun choices(tracks: List<Track>): List<Track> {
            val counts = tracks.groupingBy { it.id }.eachCount()
            val allowed = tracks.filter { it.id >= 0 && counts[it.id] == 1 }
            val result = allowed.take(20).toMutableList()
            allowed.drop(20).firstOrNull { it.selected }?.let { result[19] = it }
            return result
        }

        fun choice(command: String): Choice? {
            if (!command.startsWith("pick:$token:")) return null
            val row = command.takeLast(3)
            if (row == "off") return Choice.Off
            if (!row.drop(1).all { it in '0'..'9' }) return null
            val index = row.drop(1).toInt()
            return when (row[0]) {
                'a' -> choices(audio).getOrNull(index)?.let { Choice.Audio(it.id) }
                's' -> choices(subtitles).getOrNull(index)?.let { Choice.Subtitle(it.id) }
                else -> null
            }
        }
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
        var menu: Menu? = null
        var tvEpoch = Any()
        fun frame(name: String) = JSONObject().put("kind", "chat.phone.$name").put("pair", pair)
        fun clear() {
            key.fill(0)
            phone = null; code = null; qr = null
            sequence = 0; remote = false; menu = null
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
        show(grant?.let { View(ticket, phase, host, active?.remote == true, remaining, active?.qr, active?.code, tv != null) })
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

    fun forgetTV() {
        attempt?.let { it.menu = null; it.tvEpoch = Any() }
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
                    if (active.remote && host && tv != null) {
                        transmit(active, active.frame("tv").put("phone", active.phone))
                    }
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
        require(box.length in 43..79)
        val body = requireNotNull(WatchPartyWire.decodeUrl(box))
        val aad = "vortx/watch-party/phone/control/v1\n$generation\n${active.phone}\n$seq".toByteArray()
        val clear = requireNotNull(VortXCrypto.aesGcmOpenCombined(active.key, body, aad))
        val command = try { clear.decodeToString(throwOnInvalidSequence = true) } finally { clear.fill(0) }
        if (!current(active) || phase != Phase.LINKED || !active.remote || !host) return
        val time = now()
        val spaced = active.sequence == 0L || time - active.lastCommand >= 750L
        active.sequence = seq
        if (spaced) active.lastCommand = time
        val previous = active.menu
        forgetTV()
        val result = active.frame("result").put("phone", active.phone).put("seq", seq)
        val ok = when {
            command in setOf("play", "pause", "back10", "forward10") -> spaced && control(command)
            command == "tvStatus" -> {
                val sealed = if (spaced) status(active, seq) else null
                if (sealed != null) result.put("box", sealed)
                sealed != null
            }
            command.length == 31 && command.startsWith("pick:") -> {
                val choice = previous?.choice(command)
                val fresh = if (spaced && choice != null) tv?.invoke() else null
                val epoch = active.tvEpoch
                fun admitted(): Boolean = active.tvEpoch === epoch && current(active) && phase == Phase.LINKED && active.remote &&
                    active.sequence == seq && previous?.current(tv?.invoke(), now()) == true
                fresh != null && choice != null && admitted() && fresh.select(choice, ::admitted)
            }
            else -> error("Invalid phone command")
        }
        transmit(active, result.put("ok", ok))
    }

    private fun status(active: Attempt, seq: Long): String? {
        val fresh = tv?.invoke() ?: return null
        if (!fresh.available() || !current(active)) return null
        val offer = Menu(WatchPartyWire.encodeUrl(ByteArray(16).also(random::nextBytes)), fresh, now())
        val audio = offer.choices(fresh.audio)
        val subtitles = offer.choices(fresh.subtitles)
        val payload = JSONObject().put("menu", offer.token).put("state", fresh.state.name.lowercase())
            .put("position", fresh.position).put("duration", fresh.duration).put("off", fresh.off)
            .put("audio", JSONArray(audio.map { it.row() })).put("subtitles", JSONArray(subtitles.map { it.row() }))
            .put("more", audio.size < fresh.audio.size || subtitles.size < fresh.subtitles.size)
        val aad = "vortx/watch-party/phone/status/v1\n$generation\n${active.phone}\n$seq".toByteArray()
        val clear = payload.toString().toByteArray()
        val sealed = try {
            if (clear.size > 740) return null
            VortXCrypto.aesGcmSealCombined(active.key, clear, aad)
        } finally { clear.fill(0) }
        if (sealed == null || !current(active) || !offer.current(tv.invoke(), now())) return null
        active.menu = offer
        return WatchPartyWire.encodeUrl(sealed)
    }
}

/** Never deliberately jump beyond the last playable instant or exceed the room's media limit. */
internal fun phoneSeekTarget(command: String, position: Long, duration: Long): Long? {
    val delta = when (command) { "back10" -> -10_000L; "forward10" -> 10_000L; else -> return null }
    if (duration <= 0 || position !in 0 until duration || position > 86_400_000L) return null
    return (position + delta).coerceIn(0, minOf(duration - 1, 86_400_000L))
}
