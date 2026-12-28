package com.vortx.android.player

import android.content.Context
import android.content.Intent
import android.os.Build
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import com.vortx.android.R
import com.vortx.android.player.subtitles.CaptionLanguagePair
import com.vortx.android.player.subtitles.DeviceCaptionTranslator
import com.vortx.android.player.subtitles.LocalCaptionTranslation
import com.vortx.android.player.subtitles.SubtitleFrameRatio
import com.vortx.android.player.subtitles.SubtitleTimingMath
import com.vortx.android.player.subtitles.TimedCue
import com.vortx.android.player.subtitles.ViewerSubtitleFile
import com.vortx.android.player.subtitles.ViewerSubtitleFile.Result.Loaded
import com.vortx.android.ui.requireDocumentPicker
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.runInterruptible
import kotlinx.coroutines.withContext

/** Owned by the exact document, playback load and viewer. Nothing survives a new selection. */
internal class CaptionTranslation(
    val file: Loaded, val owner: CaptionReadingSession, val ratio: SubtitleFrameRatio?,
    private val original: PlayerSubtitleSelection,
) {
    class Draft(val lines: List<TimedCue>, val label: String, val track: ReadingTrack)
    var active by mutableStateOf<Draft?>(null)

    fun current() = owner.admit { owner.captionChoice() === original }
    fun available() = owner.track == null && !owner.enabled

    @Composable
    fun line(offset: Long?): String? {
        val chosen = active ?: return null
        if (!available() || offset == null) return null
        val lifecycle = LocalLifecycleOwner.current.lifecycle
        var line by remember(chosen, offset) { mutableStateOf<String?>(null) }
        LaunchedEffect(chosen, offset, lifecycle) {
            lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
                try {
                    while (isActive && active === chosen) {
                        if (!current()) {
                            active = null
                            break
                        }
                        line = owner.captionClock()?.let { chosen.track.at(it, offset) }
                        delay(80)
                    }
                } finally { line = null }
            }
        }
        return line
    }
}

private object TranslationDocument : ActivityResultContracts.OpenDocument() {
    override fun createIntent(context: Context, input: Array<String>) = super.createIntent(context, input)
        .addCategory(Intent.CATEGORY_OPENABLE).putExtra(Intent.EXTRA_LOCAL_ONLY, true)
        .addFlags(Intent.FLAG_ACTIVITY_NO_USER_ACTION).requireDocumentPicker(context)
}

@Composable
internal fun translationRows(
    session: CaptionTranslation, sheet: PlayerSheetState, secondary: Boolean,
    files: List<Loaded>, off: () -> Unit,
): List<SheetOption> {
    val context = LocalContext.current
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val opening = remember { sheet.page }
    val scope = rememberCoroutineScope()
    var draft by remember { mutableStateOf(session.active) }
    var index by remember { mutableStateOf(0) }
    var notice by remember { mutableStateOf<Int?>(null) }
    var pairs by remember { mutableStateOf(emptyList<CaptionLanguagePair>()) }
    var source by remember { mutableStateOf<String?>(null) }
    var pending by remember { mutableStateOf<Job?>(null) }
    var picking by remember { mutableStateOf(false) }
    val types = arrayOf("*/*")
    var picker by remember(context) { mutableStateOf(runCatching { TranslationDocument.createIntent(context, types) }.isSuccess) }
    fun current() = scope.isActive && sheet.page === opening && opening.sheet == ControlSheet.CAPTION_TRANSLATION &&
        lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED) && session.current()
    fun work(task: suspend () -> Unit) {
        if (!current() || pending != null || picking) return
        notice = null
        val job = scope.launch(start = CoroutineStart.LAZY) {
            try {
                task()
            } catch (_: TimeoutCancellationException) {
                if (current()) notice = R.string.caption_translate_failure
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                if (current()) notice = R.string.caption_translate_failure
            } finally {
                if (pending === coroutineContext[Job]) pending = null
            }
        }
        pending = job
        job.start()
    }
    suspend fun preview(cues: List<TimedCue>, label: String) {
        val result = withContext(Dispatchers.Default) {
            LocalCaptionTranslation.validate(cues)
            val timed = session.ratio?.let { checkNotNull(SubtitleTimingMath.retimed(cues, it)) } ?: cues
            CaptionTranslation.Draft(timed, label, ReadingTrack(timed))
        }
        if (current()) {
            index = 0
            draft = result
        }
    }
    suspend fun translatedFile(file: Loaded) {
        check(file.localInput?.encoding != null && file.subtitleKey != session.file.subtitleKey)
        preview(file.cues, context.getString(R.string.caption_translate_file_name))
    }
    val launcher = rememberLauncherForActivityResult(TranslationDocument) { uri ->
        val expected = picking
        picking = false
        if (uri != null && expected && current()) work {
            val file = runInterruptible(Dispatchers.IO) {
                check(uri.isLocalCueDocument())
                val bytes = checkNotNull(context.contentResolver.openInputStream(uri)?.use { ViewerSubtitleFile.readCapped(it) })
                ViewerSubtitleFile.loadLocal(bytes, "") as? Loaded
            }
            if (current()) translatedFile(checkNotNull(file))
        }
    }
    val allowed = !secondary && session.available()
    return buildList {
        fun info(id: Int) { add(SheetOption(context.getString(id), false, enabled = false, isStatus = true)) }
        fun row(id: Int, detail: String = "", enabled: Boolean = true, action: () -> Unit) {
            add(SheetOption(context.getString(id), false, detail = detail, enabled = enabled && !picking,
                dismissOnPick = false, onPick = { if (enabled && !picking && current()) action() }))
        }
        info(R.string.caption_translate_hint)
        if (pending != null) {
            info(R.string.caption_translate_busy)
            row(R.string.caption_translate_cancel) { pending?.cancel(); pending = null }
            return@buildList
        }
        notice?.let { info(it) }
        val candidate = draft
        if (candidate != null) {
            add(SheetOption(context.getString(R.string.caption_translate_preview, candidate.label, index + 1, candidate.lines.size),
                false, releaseText = candidate.lines[index].text, enabled = false, isStatus = true))
            row(R.string.cue_previous, enabled = index > 0) { index = maxOf(0, index - 1) }
            row(R.string.cue_next, enabled = index < candidate.lines.lastIndex) { index = minOf(candidate.lines.lastIndex, index + 1) }
            if (!allowed) info(R.string.caption_translate_limit)
            if (session.active !== candidate) row(R.string.caption_translate_show, enabled = allowed) {
                if (session.available() && candidate === draft) session.active = candidate
            }
            if (session.active != null) row(R.string.caption_translate_hide) { session.active = null }
            row(R.string.caption_translate_clear) { session.active = null; draft = null; notice = null }
            row(R.string.caption_translate_off, enabled = allowed) {
                if (session.available()) { session.active = null; draft = null; off() }
            }
        }
        if (picker) row(R.string.caption_translate_file, context.getString(R.string.caption_translate_file_hint)) {
            picking = true
            try { launcher.launch(types) }
            catch (_: RuntimeException) { picking = false; picker = false }
        }
        val alternatives = files.filter { it.localInput?.encoding != null && it.subtitleKey != session.file.subtitleKey }
        if (alternatives.isNotEmpty()) {
            info(R.string.caption_translate_existing)
            alternatives.forEach { file ->
                row(R.string.caption_translate_file_name, file.title) { work { translatedFile(file) } }
            }
        } else if (!picker) info(R.string.caption_translate_no_picker)
        if (Build.VERSION.SDK_INT >= 31) {
            row(R.string.caption_translate_check) {
                work {
                    val found = DeviceCaptionTranslator.pairs(context)
                    if (current()) {
                        source = null
                        pairs = found
                        if (found.isEmpty()) notice = R.string.caption_translate_offline
                    }
                }
            }
            if (source == null) {
                for (language in pairs.map { it.source }.distinct()) {
                    row(R.string.caption_translate_from, context.trackLanguageName(language)) { source = language }
                }
            } else row(R.string.caption_translate_change) { source = null }
            for (pair in pairs.filter { it.source == source }) {
                val label = context.getString(R.string.caption_translate_pair, context.trackLanguageName(pair.source),
                    context.trackLanguageName(pair.target))
                row(R.string.caption_translate_local, label) {
                    work {
                        val lines = DeviceCaptionTranslator.translate(context, pair, session.file.cues, ::current)
                        if (current()) preview(lines, label)
                    }
                }
            }
        } else info(R.string.caption_translate_offline)
    }
}
