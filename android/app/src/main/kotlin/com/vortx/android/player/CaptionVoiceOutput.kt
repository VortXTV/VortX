package com.vortx.android.player

import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.media.AudioAttributes
import android.os.Bundle
import android.provider.Settings
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import android.speech.tts.Voice
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.withTimeoutOrNull

/** A private synthesis client, bound only while choosing or reading. No audio focus or system setting changes. */
internal class CaptionVoiceOutput(private val context: Context) {
    private var client: TextToSpeech? = null
    private var engine: String? = null
    private var next = 0L
    @Volatile private var current: String? = null
    @Volatile private var failed: String? = null
    val hasError get() = current != null && failed == current

    // A requested package can fall back to the default. Decline ambiguous providers and third-party services.
    @Suppress("DEPRECATION")
    private fun systemEngine(): String? {
        val services = context.packageManager.queryIntentServices(Intent(TextToSpeech.Engine.INTENT_ACTION_TTS_SERVICE), 0)
        val trusted = ApplicationInfo.FLAG_SYSTEM or ApplicationInfo.FLAG_UPDATED_SYSTEM_APP
        val packages = services.map {
            val info = it.serviceInfo ?: return null
            if (!info.enabled || !info.applicationInfo.enabled || (info.applicationInfo.flags and trusted) == 0) return null
            info.packageName
        }.distinct()
        val configured = Settings.Secure.getString(context.contentResolver, Settings.Secure.TTS_DEFAULT_SYNTH)
        return if (configured.isNullOrBlank()) packages.singleOrNull() else configured.takeIf { it in packages }
    }

    suspend fun connect(): List<Voice> {
        val id = systemEngine() ?: return emptyList()
        val ready = CompletableDeferred<Boolean>()
        val tts = TextToSpeech(context, { status -> ready.complete(status == TextToSpeech.SUCCESS) }, id)
        client = tts
        engine = id
        if (withTimeoutOrNull(4_000) { ready.await() } != true || tts.defaultEngine != id) return emptyList()
        val speech = AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build()
        if (tts.setAudioAttributes(speech) != TextToSpeech.SUCCESS) return emptyList()
        if (tts.setOnUtteranceProgressListener(object : UtteranceProgressListener() {
                override fun onStart(utteranceId: String?) = Unit
                override fun onDone(utteranceId: String?) = Unit
                @Deprecated("Required by Android")
                override fun onError(utteranceId: String?) { if (utteranceId == current) failed = utteranceId }
                override fun onError(utteranceId: String?, errorCode: Int) { if (utteranceId == current) failed = utteranceId }
            }) != TextToSpeech.SUCCESS) return emptyList()
        val voices = tts.voices ?: return emptyList()
        val names = voices.groupingBy { it.name }.eachCount()
        return voices.filter { names[it.name] == 1 && local(it) }
            .sortedWith(compareBy({ it.locale.displayName }, { it.name }))
    }

    private fun local(voice: Voice) = CaptionVoicePlayback.installed(
        voice.name, voice.locale.language, voice.isNetworkConnectionRequired, voice.features)

    private fun present(tts: TextToSpeech, voice: Voice): Boolean =
        tts.defaultEngine == engine && tts.voices?.singleOrNull { it.name == voice.name }?.let {
            local(it) && it == voice
        } == true

    fun select(voice: Voice): Boolean {
        val tts = client ?: return false
        return systemEngine() == engine && present(tts, voice) && tts.setVoice(voice) == TextToSpeech.SUCCESS &&
            tts.voice == voice
    }

    fun speak(voice: Voice, text: String, rate: Float, volume: Float, admits: () -> Boolean): Boolean {
        val tts = client ?: return false
        if (!present(tts, voice) || tts.voice != voice || tts.setSpeechRate(rate) != TextToSpeech.SUCCESS) return false
        val params = Bundle().apply { putFloat(TextToSpeech.Engine.KEY_PARAM_VOLUME, volume) }
        if (!admits()) return false
        val token = (++next).toString()
        current = token
        return tts.speak(text, TextToSpeech.QUEUE_FLUSH, params, token) == TextToSpeech.SUCCESS
    }

    fun stop() {
        current = null
        try { client?.stop() } catch (_: RuntimeException) { }
    }

    fun close() {
        stop()
        try { client?.shutdown() } catch (_: RuntimeException) { }
        client = null
    }
}
