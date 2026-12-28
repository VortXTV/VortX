package com.vortx.android.player.subtitles

import android.content.Context
import android.os.CancellationSignal
import android.view.translation.TranslationCapability
import android.view.translation.TranslationContext
import android.view.translation.TranslationManager
import android.view.translation.TranslationRequest
import android.view.translation.TranslationRequestValue
import android.view.translation.TranslationResponse
import android.view.translation.TranslationResponseValue
import android.view.translation.TranslationSpec
import android.view.translation.Translator
import androidx.annotation.RequiresApi
import java.util.concurrent.Executor
import kotlin.coroutines.resume
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.asExecutor
import kotlinx.coroutines.isActive
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout

internal data class CaptionLanguagePair(val source: String, val target: String)

/** Only Android's on-device text service. Never open a settings intent or request language data. */
@RequiresApi(31)
internal object DeviceCaptionTranslator {
    private val executor: Executor = Dispatchers.Default.asExecutor()

    private fun installed(manager: TranslationManager): Map<CaptionLanguagePair, TranslationCapability> {
        val text = TranslationSpec.DATA_FORMAT_TEXT
        return manager.getOnDeviceTranslationCapabilities(text, text).asSequence()
            .filter { it.state == TranslationCapability.STATE_ON_DEVICE &&
                it.sourceSpec.dataFormat == text && it.targetSpec.dataFormat == text }
            .map { CaptionLanguagePair(it.sourceSpec.locale.toLanguageTag(), it.targetSpec.locale.toLanguageTag()) to it }
            .filter { (pair, _) -> pair.source != pair.target && listOf(pair.source, pair.target).all {
                it.length in 2..40 && it != "und" && it.all { ch -> ch.isLetterOrDigit() || ch == '-' }
            } }
            .take(4096).toMap()
    }

    suspend fun pairs(context: Context) = withContext(Dispatchers.IO) {
        val manager = context.getSystemService(TranslationManager::class.java) ?: return@withContext emptyList()
        installed(manager).keys.sortedWith(compareBy({ it.source }, { it.target }))
    }

    private suspend fun open(manager: TranslationManager, capability: TranslationCapability): Translator {
        val context = TranslationContext.Builder(capability.sourceSpec, capability.targetSpec).build()
        return checkNotNull(suspendCancellableCoroutine<Translator?> { continuation ->
            manager.createOnDeviceTranslator(context, executor) { translator ->
                continuation.resume(translator) { _, held, _ -> held?.destroy() }
            }
        })
    }

    private suspend fun request(translator: Translator, lines: List<String>): Map<Int, String> {
        val signal = CancellationSignal()
        val request = TranslationRequest.Builder().setFlags(TranslationRequest.FLAG_TRANSLATION_RESULT)
            .setTranslationRequestValues(lines.map { TranslationRequestValue.forText(it) }).build()
        val response = withTimeout(30_000L) {
            suspendCancellableCoroutine<TranslationResponse> { continuation ->
                continuation.invokeOnCancellation { signal.cancel() }
                translator.translate(request, signal, executor) { result -> continuation.resume(result) }
            }
        }
        check(response.isFinalResponse && response.translationStatus == TranslationResponse.TRANSLATION_STATUS_SUCCESS)
        val values = response.translationResponseValues
        check(values.size() <= lines.size)
        return buildMap {
            for (i in 0 until values.size()) {
                val index = values.keyAt(i)
                check(index in lines.indices)
                val result = values.valueAt(i)
                if (result.statusCode == TranslationResponseValue.STATUS_SUCCESS)
                    result.text?.let { put(index, it.toString()) }
            }
        }
    }

    suspend fun translate(context: Context, pair: CaptionLanguagePair, lines: List<TimedCue>,
                          current: () -> Boolean): List<TimedCue> = withContext(Dispatchers.IO) {
        val manager = checkNotNull(context.getSystemService(TranslationManager::class.java))
        // Recheck at use. A pair advertised in a previously opened menu may have been removed.
        val capability = checkNotNull(installed(manager)[pair])
        if (!withContext(Dispatchers.Main.immediate) { current() }) throw CancellationException()
        var held: Translator? = null
        try {
            withTimeout(15_000L) { held = open(manager, capability) }
            val translator = checkNotNull(held)
            LocalCaptionTranslation.translate(lines, { isActive }) { group ->
                if (!withContext(Dispatchers.Main.immediate) { current() }) throw CancellationException()
                request(translator, group)
            }
        } finally {
            held?.destroy()
        }
    }
}
