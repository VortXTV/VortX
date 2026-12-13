package com.vortx.android.remote

import com.google.crypto.tink.subtle.Ed25519Sign
import com.google.crypto.tink.subtle.Ed25519Verify
import com.vortx.android.remote.DeviceCodecSupport.MAX_SAFE_INTEGER
import com.vortx.android.remote.DeviceCodecSupport.inRange
import com.vortx.android.remote.DeviceCodecSupport.isBoundedText
import com.vortx.android.remote.DeviceCodecSupport.isPrintableAscii
import com.vortx.android.remote.DeviceCodecSupport.utf8
import java.security.GeneralSecurityException

/** Why a device link command was refused. Only the code travels or gets recorded, never message bytes. */
enum class DeviceLinkReason(val wire: String) {
    MALFORMED("malformed"),
    UNSUPPORTED_VERSION("unsupportedVersion"),
    TOO_LARGE("tooLarge"),
    NOT_FOR_THIS_DEVICE("notForThisDevice"),
    UNKNOWN_SENDER("unknownSender"),
    BAD_SIGNATURE("badSignature"),
    UNREADABLE("unreadable"),
    INVALID_COMMAND("invalidCommand"),
    STALE("stale"),
    REPLAYED("replayed"),
    ;

    companion object {
        fun fromWire(wire: String): DeviceLinkReason? = entries.firstOrNull { it.wire == wire }
    }
}

/** One remote control command. Commands that carry private text never print it. */
sealed interface DeviceLinkCommand {
    val type: String

    data object Play : DeviceLinkCommand { override val type: String get() = "play" }
    data object Pause : DeviceLinkCommand { override val type: String get() = "pause" }
    data object Stop : DeviceLinkCommand { override val type: String get() = "stop" }
    data object NextEpisode : DeviceLinkCommand { override val type: String get() = "nextEpisode" }
    data object PreviousEpisode : DeviceLinkCommand { override val type: String get() = "previousEpisode" }
    data object SkipIntro : DeviceLinkCommand { override val type: String get() = "skipIntro" }

    /** Asks the receiver to send back an `open` for what it is playing, so playback moves to the sender. */
    data object MovePlaybackHere : DeviceLinkCommand { override val type: String get() = "movePlaybackHere" }

    data class Seek(val positionMs: Long) : DeviceLinkCommand { override val type: String get() = "seek" }

    data class SeekBy(val deltaMs: Long) : DeviceLinkCommand { override val type: String get() = "seekBy" }

    /** [sourceKey] picks the exact source the sender was watching; it can hold a private link, so it never prints. */
    data class Open(
        val mediaId: String,
        val videoId: String? = null,
        val sourceKey: String? = null,
        val positionMs: Long? = null,
    ) : DeviceLinkCommand {
        override val type: String get() = "open"

        override fun toString(): String =
            "Open(mediaId=$mediaId, videoId=$videoId, sourceKey=${if (sourceKey == null) "null" else "redacted"}, positionMs=$positionMs)"
    }

    data class AudioTrack(val trackId: String) : DeviceLinkCommand { override val type: String get() = "audioTrack" }

    /** A null [trackId] turns subtitles off. */
    data class SubtitleTrack(val trackId: String?) : DeviceLinkCommand { override val type: String get() = "subtitleTrack" }

    data class SubtitleDelay(val delayMs: Long) : DeviceLinkCommand { override val type: String get() = "subtitleDelay" }

    /** At least one field is set. [textColor] is six upper case hex digits, such as FFD60A. */
    data class SubtitleStyle(
        val sizePercent: Long? = null,
        val textColor: String? = null,
        val backgroundOpacityPercent: Long? = null,
    ) : DeviceLinkCommand {
        override val type: String get() = "subtitleStyle"
    }

    data class AudioPreset(val preset: Preset) : DeviceLinkCommand {
        override val type: String get() = "audioPreset"

        enum class Preset(val wire: String) { NORMAL("normal"), DIALOGUE("dialogue"), NIGHT("night") }
    }

    /** Zero minutes cancels the timer. */
    data class SleepTimer(val minutes: Long) : DeviceLinkCommand { override val type: String get() = "sleepTimer" }

    /** Text typed on a phone for a field on the TV. It can be a password, so it never prints. */
    data class KeyboardText(val text: String, val submit: Boolean) : DeviceLinkCommand {
        override val type: String get() = "keyboardText"

        override fun toString(): String = "KeyboardText(text=redacted, submit=$submit)"
    }
}

/** One device's signing identity. The seed never prints; save it with [exportSeed] in the device's secure store. */
class DeviceLinkIdentity private constructor(val deviceId: String, publicKey: ByteArray, seed: ByteArray) {
    private val publicKeyBytes = publicKey.copyOf()
    private val seed = seed.copyOf()

    val publicKey: ByteArray get() = publicKeyBytes.copyOf()

    fun exportSeed(): ByteArray = seed.copyOf()

    internal fun sign(message: ByteArray): ByteArray = Ed25519Sign(seed).sign(message)

    override fun toString(): String = "DeviceLinkIdentity(deviceId=$deviceId)"

    companion object {
        fun generate(): DeviceLinkIdentity =
            requireNotNull(fromSeed(DeviceCodecSupport.randomBytes(32))) { "A fresh device link key could not be made." }

        /** Restores an identity from its 32 byte Ed25519 seed, or null for any other size. */
        fun fromSeed(seed: ByteArray): DeviceLinkIdentity? {
            if (seed.size != 32) return null
            val pair = try {
                Ed25519Sign.KeyPair.newKeyPairFromSeed(seed)
            } catch (_: GeneralSecurityException) {
                return null
            }
            val deviceId = DeviceLinkWire.deviceIdFor(pair.publicKey) ?: return null
            return DeviceLinkIdentity(deviceId, pair.publicKey, seed)
        }
    }
}

/** A command that opened: who sent it, where in their sequence, and what it asks for. */
data class DeviceLinkOpened(
    val from: String,
    val to: String,
    val sequence: Long,
    val sentAtMs: Long,
    val nonce: String,
    val command: DeviceLinkCommand,
)

/**
 * Device link: one versioned, sealed command codec so a phone, a browser or a Mac can drive another VortX device on
 * the same account. The Android twin of DeviceLinkWire.swift and deviceLink.ts, held to the same bytes by
 * scripts/tests/fixtures/device-link-vectors.json.
 *
 * A command is canonical JSON sealed with AES-256-GCM under a key derived from the account vault key (HKDF-SHA256
 * with its own salt and info), so the relay only sees routing data. The clear header (sender, receiver, sequence,
 * send time, nonce) is the AES-GCM additional data and is signed with the sending device's Ed25519 key, so the relay
 * can neither read, forge, redirect nor reorder a command. The receiver checks the signature against the key whose
 * hash is the sender's device id, and [DeviceLinkReplayGuard] refuses anything stale, out of order or seen before.
 *
 * Dark: nothing in the app calls this yet. The account relay, device registry and remote control screens come later.
 */
object DeviceLinkWire {
    const val VERSION = 1
    const val KEY_SALT = "vortx-device-link-salt-v1"
    const val KEY_INFO = "vortx-device-link-v1"
    const val DOMAIN = "vortx/device-link/v1"
    const val DEVICE_ID_DOMAIN = "vortx/device-link/device/v1\n"
    const val DEVICE_ID_BYTES = 16
    const val NONCE_BYTES = 12
    const val TAG_BYTES = 16
    const val SIGNATURE_BYTES = 64
    const val PUBLIC_KEY_BYTES = 32
    const val MAX_COMMAND_BYTES = 8192
    const val MAX_WIRE_BYTES = 16_384
    const val FRESHNESS_WINDOW_MS = 120_000L
    const val NONCE_MEMORY = 1024
    const val SENDER_MEMORY = 64
    const val MAX_POSITION_MS = 86_400_000L
    const val MAX_SUBTITLE_DELAY_MS = 600_000L
    const val MAX_SLEEP_MINUTES = 720L
    const val MAX_ID_BYTES = 256
    const val MAX_SOURCE_KEY_BYTES = 4096
    const val MAX_TRACK_ID_BYTES = 128
    const val MAX_KEYBOARD_BYTES = 512
    val SUBTITLE_SIZE_PERCENT = 50L..300L
    val BACKGROUND_OPACITY_PERCENT = 0L..100L

    private val NONE = CodecFields(emptyList())

    /** Every command type with its required and optional fields (besides `type`). */
    val COMMAND_FIELDS: Map<String, CodecFields> = linkedMapOf(
        "play" to NONE, "pause" to NONE, "stop" to NONE,
        "seek" to CodecFields(listOf("positionMs")), "seekBy" to CodecFields(listOf("deltaMs")),
        "open" to CodecFields(listOf("mediaId"), listOf("positionMs", "sourceKey", "videoId")),
        "nextEpisode" to NONE, "previousEpisode" to NONE, "skipIntro" to NONE,
        "audioTrack" to CodecFields(listOf("trackId")), "subtitleTrack" to CodecFields(listOf("trackId")),
        "subtitleDelay" to CodecFields(listOf("delayMs")),
        "subtitleStyle" to CodecFields(emptyList(), listOf("backgroundOpacityPercent", "sizePercent", "textColor")),
        "audioPreset" to CodecFields(listOf("preset")), "sleepTimer" to CodecFields(listOf("minutes")),
        "keyboardText" to CodecFields(listOf("submit", "text")), "movePlaybackHere" to NONE,
    )

    private val ENVELOPE_KEYS = listOf("box", "from", "nonce", "sentAt", "seq", "sig", "to", "v")
    private val TEXT_COLOR = Regex("^[0-9A-F]{6}$")

    // ---- keys and identities ----

    /** The command key for this account, or null unless the vault key is exactly 32 bytes. */
    fun commandKeyFromVault(vaultKey: ByteArray): ByteArray? =
        if (vaultKey.size == 32) DeviceCodecSupport.hkdfSha256(vaultKey, utf8(KEY_SALT), utf8(KEY_INFO), 32) else null

    /** A device id is the first 16 bytes of a hash of its public key, so an id cannot be claimed by another key. */
    fun deviceIdFor(publicKey: ByteArray): String? {
        if (publicKey.size != PUBLIC_KEY_BYTES) return null
        val digest = DeviceCodecSupport.sha256(utf8(DEVICE_ID_DOMAIN) + publicKey)
        return DeviceCodecSupport.b64url(digest.copyOf(DEVICE_ID_BYTES))
    }

    fun isDeviceId(value: Any?): Boolean = value is String && DeviceCodecSupport.unb64url(value)?.size == DEVICE_ID_BYTES

    /** The next sequence after [previous]: never below the clock, so a sender that lost its counter still rises. */
    fun nextSequence(previous: Long, nowMs: Long): Long? {
        if (previous !in 0 until MAX_SAFE_INTEGER || nowMs !in 0..MAX_SAFE_INTEGER) return null
        return maxOf(previous + 1, nowMs)
    }

    // ---- commands ----

    private fun isToken(value: Any?, maximum: Int): Boolean =
        isBoundedText(value, 1, maximum) && isPrintableAscii(value as String) && '"' !in value && '\\' !in value

    private fun isValidCommand(command: Map<String, Any?>): Boolean {
        val type = command["type"] as? String ?: return false
        val shape = COMMAND_FIELDS[type] ?: return false
        val present = command.keys - "type"
        if (!present.containsAll(shape.required) || !(shape.required + shape.optional).containsAll(present)) return false
        fun has(key: String) = key in present
        return when (type) {
            "seek" -> inRange(command["positionMs"], 0, MAX_POSITION_MS)
            "seekBy" -> inRange(command["deltaMs"], -MAX_POSITION_MS, MAX_POSITION_MS) && command["deltaMs"] != 0L
            "open" -> isToken(command["mediaId"], MAX_ID_BYTES) &&
                (!has("videoId") || isToken(command["videoId"], MAX_ID_BYTES)) &&
                (!has("sourceKey") || isBoundedText(command["sourceKey"], 1, MAX_SOURCE_KEY_BYTES)) &&
                (!has("positionMs") || inRange(command["positionMs"], 0, MAX_POSITION_MS))
            "audioTrack" -> isToken(command["trackId"], MAX_TRACK_ID_BYTES)
            "subtitleTrack" -> command["trackId"] == null || isToken(command["trackId"], MAX_TRACK_ID_BYTES)
            "subtitleDelay" -> inRange(command["delayMs"], -MAX_SUBTITLE_DELAY_MS, MAX_SUBTITLE_DELAY_MS)
            "subtitleStyle" -> present.isNotEmpty() &&
                (!has("sizePercent") || inRange(command["sizePercent"], SUBTITLE_SIZE_PERCENT.first, SUBTITLE_SIZE_PERCENT.last)) &&
                (!has("backgroundOpacityPercent") || inRange(
                    command["backgroundOpacityPercent"], BACKGROUND_OPACITY_PERCENT.first, BACKGROUND_OPACITY_PERCENT.last,
                )) &&
                (!has("textColor") || (command["textColor"] as? String)?.matches(TEXT_COLOR) == true)
            "audioPreset" -> DeviceLinkCommand.AudioPreset.Preset.entries.any { it.wire == command["preset"] }
            "sleepTimer" -> inRange(command["minutes"], 0, MAX_SLEEP_MINUTES)
            "keyboardText" -> command["submit"] is Boolean && isBoundedText(command["text"], 0, MAX_KEYBOARD_BYTES)
            else -> true
        }
    }

    private fun DeviceLinkCommand.wireFields(): Map<String, Any?> {
        val fields = linkedMapOf<String, Any?>("type" to type)
        when (this) {
            DeviceLinkCommand.Play, DeviceLinkCommand.Pause, DeviceLinkCommand.Stop, DeviceLinkCommand.NextEpisode,
            DeviceLinkCommand.PreviousEpisode, DeviceLinkCommand.SkipIntro, DeviceLinkCommand.MovePlaybackHere -> Unit
            is DeviceLinkCommand.Seek -> fields["positionMs"] = positionMs
            is DeviceLinkCommand.SeekBy -> fields["deltaMs"] = deltaMs
            is DeviceLinkCommand.Open -> {
                fields["mediaId"] = mediaId
                videoId?.let { fields["videoId"] = it }
                sourceKey?.let { fields["sourceKey"] = it }
                positionMs?.let { fields["positionMs"] = it }
            }
            is DeviceLinkCommand.AudioTrack -> fields["trackId"] = trackId
            is DeviceLinkCommand.SubtitleTrack -> fields["trackId"] = trackId
            is DeviceLinkCommand.SubtitleDelay -> fields["delayMs"] = delayMs
            is DeviceLinkCommand.SubtitleStyle -> {
                sizePercent?.let { fields["sizePercent"] = it }
                textColor?.let { fields["textColor"] = it }
                backgroundOpacityPercent?.let { fields["backgroundOpacityPercent"] = it }
            }
            is DeviceLinkCommand.AudioPreset -> fields["preset"] = preset.wire
            is DeviceLinkCommand.SleepTimer -> fields["minutes"] = minutes
            is DeviceLinkCommand.KeyboardText -> {
                fields["text"] = text
                fields["submit"] = submit
            }
        }
        return fields
    }

    private fun commandFrom(fields: Map<String, Any?>): DeviceLinkCommand? = when (fields["type"]) {
        "play" -> DeviceLinkCommand.Play
        "pause" -> DeviceLinkCommand.Pause
        "stop" -> DeviceLinkCommand.Stop
        "nextEpisode" -> DeviceLinkCommand.NextEpisode
        "previousEpisode" -> DeviceLinkCommand.PreviousEpisode
        "skipIntro" -> DeviceLinkCommand.SkipIntro
        "movePlaybackHere" -> DeviceLinkCommand.MovePlaybackHere
        "seek" -> DeviceLinkCommand.Seek(fields["positionMs"] as Long)
        "seekBy" -> DeviceLinkCommand.SeekBy(fields["deltaMs"] as Long)
        "open" -> DeviceLinkCommand.Open(
            fields["mediaId"] as String, fields["videoId"] as String?, fields["sourceKey"] as String?, fields["positionMs"] as Long?,
        )
        "audioTrack" -> DeviceLinkCommand.AudioTrack(fields["trackId"] as String)
        "subtitleTrack" -> DeviceLinkCommand.SubtitleTrack(fields["trackId"] as String?)
        "subtitleDelay" -> DeviceLinkCommand.SubtitleDelay(fields["delayMs"] as Long)
        "subtitleStyle" -> DeviceLinkCommand.SubtitleStyle(
            fields["sizePercent"] as Long?, fields["textColor"] as String?, fields["backgroundOpacityPercent"] as Long?,
        )
        "audioPreset" -> DeviceLinkCommand.AudioPreset.Preset.entries.firstOrNull { it.wire == fields["preset"] }
            ?.let(DeviceLinkCommand::AudioPreset)
        "sleepTimer" -> DeviceLinkCommand.SleepTimer(fields["minutes"] as Long)
        "keyboardText" -> DeviceLinkCommand.KeyboardText(fields["text"] as String, fields["submit"] as Boolean)
        else -> null
    }

    /** The canonical bytes of a valid command, or null. */
    fun encodeCommand(command: DeviceLinkCommand): ByteArray? {
        val fields = command.wireFields()
        if (!isValidCommand(fields)) return null
        return DeviceCodecSupport.canonicalEncode(fields)?.takeIf { it.size <= MAX_COMMAND_BYTES }
    }

    /** The command in [bytes] when they are its exact canonical form and every field is in bounds, else null. */
    fun parseCommand(bytes: ByteArray): DeviceLinkCommand? {
        if (bytes.size > MAX_COMMAND_BYTES) return null
        val fields = DeviceCodecSupport.canonicalParseObject(bytes) ?: return null
        return if (isValidCommand(fields)) commandFrom(fields) else null
    }

    // ---- sealing ----

    private fun headerText(from: String, to: String, sequence: Long, sentAtMs: Long, nonce: String): String =
        listOf(DOMAIN, from, to, sequence.toString(), sentAtMs.toString(), nonce).joinToString("\n")

    /** Seals one command for one device with a fresh random nonce. */
    fun seal(
        command: DeviceLinkCommand,
        key: ByteArray,
        identity: DeviceLinkIdentity,
        to: String,
        sequence: Long,
        sentAtMs: Long,
    ): CodecResult<String, DeviceLinkReason> =
        sealWith(command, key, identity, to, sequence, sentAtMs, DeviceCodecSupport.randomBytes(NONCE_BYTES))

    /** Shared vectors only. Reusing a nonce under one key breaks AES-GCM, so the app always calls [seal]. */
    fun sealUsingFixedNonce(
        command: DeviceLinkCommand,
        key: ByteArray,
        identity: DeviceLinkIdentity,
        to: String,
        sequence: Long,
        sentAtMs: Long,
        nonce: ByteArray,
    ): CodecResult<String, DeviceLinkReason> = sealWith(command, key, identity, to, sequence, sentAtMs, nonce)

    private fun sealWith(
        command: DeviceLinkCommand,
        key: ByteArray,
        identity: DeviceLinkIdentity,
        to: String,
        sequence: Long,
        sentAtMs: Long,
        nonce: ByteArray,
    ): CodecResult<String, DeviceLinkReason> {
        if (key.size != 32 || nonce.size != NONCE_BYTES || !isDeviceId(to) || !isDeviceId(identity.deviceId) ||
            sequence !in 1..MAX_SAFE_INTEGER || sentAtMs !in 1..MAX_SAFE_INTEGER
        ) {
            return CodecResult.Refused(DeviceLinkReason.MALFORMED)
        }
        val plain = encodeCommand(command) ?: return CodecResult.Refused(DeviceLinkReason.INVALID_COMMAND)
        val nonceText = DeviceCodecSupport.b64url(nonce)
        val header = headerText(identity.deviceId, to, sequence, sentAtMs, nonceText)
        val box = DeviceCodecSupport.b64url(DeviceCodecSupport.aesGcmSeal(key, nonce, plain, utf8(header)))
        val signature = DeviceCodecSupport.b64url(identity.sign(utf8(header + "\n" + box)))
        val wire = DeviceCodecSupport.canonicalEncode(
            mapOf(
                "box" to box, "from" to identity.deviceId, "nonce" to nonceText, "sentAt" to sentAtMs, "seq" to sequence,
                "sig" to signature, "to" to to, "v" to VERSION,
            ),
        ) ?: return CodecResult.Refused(DeviceLinkReason.MALFORMED)
        return CodecResult.Ok(wire.toString(Charsets.UTF_8))
    }

    // ---- opening ----

    private fun verified(publicKey: ByteArray, signature: ByteArray, message: ByteArray): Boolean = try {
        Ed25519Verify(publicKey).verify(signature, message)
        true
    } catch (_: GeneralSecurityException) {
        false
    } catch (_: IllegalArgumentException) {
        false
    }

    /**
     * Opens one wire addressed to [receiverId]. Checks run cheapest first and every refusal is a reason code only:
     * size, canonical form, version, shape, receiver, sender id binding, signature, decryption, command.
     */
    fun open(
        wire: String,
        key: ByteArray,
        receiverId: String,
        senderPublicKey: (String) -> ByteArray?,
    ): CodecResult<DeviceLinkOpened, DeviceLinkReason> {
        if (wire.length > MAX_WIRE_BYTES) return CodecResult.Refused(DeviceLinkReason.TOO_LARGE)
        val data = utf8(wire)
        if (data.size > MAX_WIRE_BYTES) return CodecResult.Refused(DeviceLinkReason.TOO_LARGE)
        val envelope = DeviceCodecSupport.canonicalParseObject(data)
        val version = envelope?.get("v")
        if (envelope == null || version !is Long || version < 1) return CodecResult.Refused(DeviceLinkReason.MALFORMED)
        if (version != VERSION.toLong()) return CodecResult.Refused(DeviceLinkReason.UNSUPPORTED_VERSION)
        if (envelope.keys.sorted() != ENVELOPE_KEYS) return CodecResult.Refused(DeviceLinkReason.MALFORMED)
        val from = envelope["from"] as? String
        val to = envelope["to"] as? String
        val sequence = envelope["seq"] as? Long
        val sentAt = envelope["sentAt"] as? Long
        val nonceText = envelope["nonce"] as? String
        val boxText = envelope["box"] as? String
        val nonce = nonceText?.let(DeviceCodecSupport::unb64url)
        val box = boxText?.let(DeviceCodecSupport::unb64url)
        val signature = (envelope["sig"] as? String)?.let(DeviceCodecSupport::unb64url)
        if (from == null || to == null || sequence == null || sentAt == null || nonceText == null || boxText == null ||
            nonce == null || box == null || signature == null || !isDeviceId(from) || !isDeviceId(to) ||
            sequence !in 1..MAX_SAFE_INTEGER || sentAt !in 1..MAX_SAFE_INTEGER || nonce.size != NONCE_BYTES ||
            signature.size != SIGNATURE_BYTES || box.size !in TAG_BYTES + 1..MAX_COMMAND_BYTES + TAG_BYTES
        ) {
            return CodecResult.Refused(DeviceLinkReason.MALFORMED)
        }
        if (!DeviceCodecSupport.constantTimeEquals(to, receiverId)) return CodecResult.Refused(DeviceLinkReason.NOT_FOR_THIS_DEVICE)
        val publicKey = senderPublicKey(from)
        val boundId = publicKey?.let(::deviceIdFor)
        if (publicKey == null || boundId == null || !DeviceCodecSupport.constantTimeEquals(boundId, from)) {
            return CodecResult.Refused(DeviceLinkReason.UNKNOWN_SENDER)
        }
        val header = headerText(from, to, sequence, sentAt, nonceText)
        if (!verified(publicKey, signature, utf8(header + "\n" + boxText))) return CodecResult.Refused(DeviceLinkReason.BAD_SIGNATURE)
        if (key.size != 32) return CodecResult.Refused(DeviceLinkReason.UNREADABLE)
        val plain = DeviceCodecSupport.aesGcmOpen(key, nonce, box, utf8(header))
            ?: return CodecResult.Refused(DeviceLinkReason.UNREADABLE)
        val command = parseCommand(plain) ?: return CodecResult.Refused(DeviceLinkReason.INVALID_COMMAND)
        return CodecResult.Ok(DeviceLinkOpened(from, to, sequence, sentAt, nonceText, command))
    }

    /** Opens and admits in one step: a command reaches the player only if both pass. */
    fun receive(
        wire: String,
        key: ByteArray,
        receiverId: String,
        guard: DeviceLinkReplayGuard,
        nowMs: Long,
        senderPublicKey: (String) -> ByteArray?,
    ): CodecResult<DeviceLinkOpened, DeviceLinkReason> {
        val opened = open(wire, key, receiverId, senderPublicKey)
        if (opened !is CodecResult.Ok) return opened
        val reason = guard.admit(opened.value.from, opened.value.sequence, opened.value.nonce, opened.value.sentAtMs, nowMs)
        return if (reason == null) opened else CodecResult.Refused(reason)
    }
}

/**
 * Refuses a command that is outside the freshness window, not above its sender's last sequence, or carries a nonce
 * seen recently. Remembers at most [DeviceLinkWire.SENDER_MEMORY] senders (least recently heard forgotten first) and
 * [DeviceLinkWire.NONCE_MEMORY] nonces; save [highWater] and pass it back after a restart so old commands stay
 * refused. Safe to call from any thread.
 */
class DeviceLinkReplayGuard(highWater: Map<String, Long> = emptyMap()) {
    private val senders = LinkedHashMap<String, Long>()
    private val nonces = ArrayDeque<Pair<String, Long>>()

    init {
        for ((sender, sequence) in highWater) {
            if (DeviceLinkWire.isDeviceId(sender) && sequence in 0..MAX_SAFE_INTEGER && senders.size < DeviceLinkWire.SENDER_MEMORY) {
                senders[sender] = sequence
            }
        }
    }

    /** The highest accepted sequence per sender, to save between launches. */
    val highWater: Map<String, Long>
        @Synchronized get() = LinkedHashMap(senders)

    /** Null when the command is fresh and records it; otherwise [DeviceLinkReason.STALE] or [DeviceLinkReason.REPLAYED]. */
    @Synchronized
    fun admit(from: String, sequence: Long, nonce: String, sentAtMs: Long, nowMs: Long): DeviceLinkReason? {
        val window = DeviceLinkWire.FRESHNESS_WINDOW_MS
        if (sentAtMs < nowMs - window || sentAtMs > nowMs + window) return DeviceLinkReason.STALE
        val last = senders[from]
        if (last != null && sequence <= last) return DeviceLinkReason.REPLAYED
        if (nonces.any { it.first == nonce }) return DeviceLinkReason.REPLAYED
        if (last != null) {
            senders.remove(from)
        } else if (senders.size >= DeviceLinkWire.SENDER_MEMORY) {
            senders.keys.firstOrNull()?.let(senders::remove)
        }
        senders[from] = sequence
        nonces.removeAll { it.second < nowMs - window }
        if (nonces.size >= DeviceLinkWire.NONCE_MEMORY) nonces.removeFirstOrNull()
        nonces.addLast(nonce to sentAtMs)
        return null
    }
}
