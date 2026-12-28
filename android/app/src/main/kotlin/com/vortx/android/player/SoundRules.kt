package com.vortx.android.player

import java.time.LocalTime
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow

/** DTS and DTS-HD share the core stream. Disabling either transport must also disable its fallback. */
enum class ReceiverCodec(vararg val tokens: String) {
    AC3("ac3"), EAC3("eac3"), TRUEHD("truehd"), DTS("dts", "dts-hd")
}

/** Device-local viewer choices. Times are wall-clock minutes, never an elapsed timer or a media timestamp. */
internal data class SoundRules(
    val nightEnabled: Boolean = false,
    val start: Int = 22 * 60,
    val end: Int = 7 * 60,
    val ceiling: Int = 100,
    val decode: Set<ReceiverCodec> = emptySet(),
) {
    val scheduled get() = nightEnabled && start != end

    fun nightAt(time: LocalTime): Boolean {
        val minute = time.hour * 60 + time.minute
        return scheduled && if (start < end) minute in start until end else minute >= start || minute < end
    }

    fun limit(requested: Double): Double = if (requested.isFinite()) requested.coerceIn(0.0, ceiling.toDouble()) else 0.0

    // Native volume is a float. Allow representation error within the chosen limit only.
    fun confirmsVolume(requested: Double, observed: Double?): Boolean =
        observed != null && observed in 0.0..ceiling.toDouble() && kotlin.math.abs(limit(requested) - observed) < 0.001

    fun volumeSteps(steps: List<Int>): List<Int> = (steps.filter { it in 0 until ceiling } + ceiling).sorted()

    fun encode() = listOf(if (nightEnabled) "1" else "0", start, end, ceiling,
        ReceiverCodec.entries.filter { it in decode }.joinToString(",") { it.name }).joinToString("|")

    companion object {
        fun decode(raw: String?): SoundRules {
            val fields = raw?.takeIf { it.length <= 64 }?.split('|') ?: return SoundRules()
            if (fields.size != 5 || fields[0] !in listOf("0", "1")) return SoundRules()
            val start = fields[1].toIntOrNull()?.takeIf { it in 0..1439 } ?: return SoundRules()
            val end = fields[2].toIntOrNull()?.takeIf { it in 0..1439 } ?: return SoundRules()
            val limit = fields[3].toIntOrNull()?.takeIf { it in 5..100 && it % 5 == 0 } ?: return SoundRules()
            val codecs = if (fields[4].isEmpty()) emptySet() else fields[4].split(',').map { name ->
                ReceiverCodec.entries.firstOrNull { it.name == name } ?: return SoundRules()
            }.toSet()
            return SoundRules(fields[0] == "1", start, end, limit, codecs)
        }
    }
}

/** Held for one title. Only accepted manual picks reach this object. A new route needs its own PCM proof. */
internal class NightSoundSession {
    private val choice = MutableStateFlow<SessionAudioPreset?>(null)
    val manual = choice.asStateFlow()

    fun choose(preset: SessionAudioPreset) { choice.value = preset }
    fun followSchedule() { choice.value = null }

    fun next(rules: SoundRules, time: LocalTime, state: SessionAudioPresetState): SessionAudioPreset? {
        if (!rules.scheduled || state.availability != SessionAudioPresetAvailability.READY || state.selected == null) return null
        val preset = manual.value ?: if (rules.nightAt(time)) SessionAudioPreset.NIGHT else SessionAudioPreset.NORMAL
        return preset.takeIf { it != state.selected && state.canSelect(it) }
    }
}
