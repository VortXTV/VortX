package com.vortx.android.player

import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.ParcelFileDescriptor
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.vortx.android.R
import com.vortx.android.player.subtitles.CueDraft
import com.vortx.android.player.subtitles.CueWave
import com.vortx.android.player.subtitles.CueWindow
import com.vortx.android.player.subtitles.LocalCueInput
import com.vortx.android.player.subtitles.SeasonCaptionBudget
import com.vortx.android.player.subtitles.SubtitleTimingMath
import com.vortx.android.player.subtitles.ViewerSubtitleFile.Result.Loaded
import com.vortx.android.ui.requireDocumentPicker
import com.vortx.android.ui.theme.vortxPlayerPanel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.runInterruptible

internal fun Context.subtitleInspectionOption(track: PlayerTrack, timing: SubtitleTimingUi): SheetOption {
    val info = track.inspection
    val facts = buildList {
        add(getString(when (info?.embedded) {
            true -> R.string.cue_embedded
            false -> R.string.cue_external
            null -> R.string.cue_selected
        }))
        add(RegionalTrackLanguage.parse(track.lang)?.let { trackLanguageName(it.tag) }
            ?: getString(R.string.cue_language_unknown))
        info?.codec?.let { add(it) }
        add(getString(when (info?.bitmap) {
            true -> R.string.cue_bitmap
            false -> R.string.cue_text
            null -> R.string.cue_type_unknown
        }))
        if (track.forced) add(getString(R.string.track_tag_forced))
        if (track.disposition.sdh) add(getString(R.string.track_tag_sdh))
        if (track.disposition.containerDefault) add(getString(R.string.track_tag_default))
        if (info?.protected == true) add(getString(R.string.cue_protected))
    }
    return SheetOption(facts.joinToString(" · "), false, enabled = false, isStatus = true,
        detail = getString(if (timing.rows.any { it.isStep }) R.string.cue_delay_available else R.string.cue_read_only))
}

internal fun Context.cuePreviewOption(file: Loaded) = SheetOption(getString(R.string.cue_preview), false,
    detail = getString(R.string.cue_local_count, file.format.label, file.cues.size), showChevron = true,
    dismissOnPick = false, opens = ControlSheet.CUE_PREVIEW)

internal fun Uri.isLocalCueDocument() = SeasonCaptionBudget.local(scheme, authority, pathSegments) &&
    encodedAuthority == authority && query == null && fragment == null

private fun Intent.localDocument(context: Context) = addCategory(Intent.CATEGORY_OPENABLE)
    .putExtra(Intent.EXTRA_LOCAL_ONLY, true).addFlags(Intent.FLAG_ACTIVITY_NO_USER_ACTION).requireDocumentPicker(context)

private object ChooseWave : ActivityResultContracts.OpenDocument() {
    override fun createIntent(context: Context, input: Array<String>) = super.createIntent(context, input).localDocument(context)
}

private object SaveSidecar : ActivityResultContracts.CreateDocument("application/x-subrip") {
    override fun createIntent(context: Context, input: String) = super.createIntent(context, input).localDocument(context)
}

private fun ContentResolver.peaks(uri: Uri, window: CueWindow, active: () -> Boolean): FloatArray? {
    if (!uri.isLocalCueDocument() || !active()) return null
    val source = openFileDescriptor(uri, "r") ?: return null
    return ParcelFileDescriptor.AutoCloseInputStream(source).use { stream ->
        CueWave.read(window, stream.channel.size(), active) { offset, buffer -> stream.channel.read(buffer, offset) }
    }
}

private fun ContentResolver.writeSidecar(uri: Uri, bytes: ByteArray, current: () -> Boolean): Boolean {
    if (!uri.isLocalCueDocument() || !current()) return false
    val target = openFileDescriptor(uri, "rw") ?: return false
    return ParcelFileDescriptor.AutoCloseOutputStream(target).use { stream ->
        // A create result must be a new, empty local file. Do not truncate an existing document.
        if (stream.channel.size() != 0L || !current()) return false
        var complete = false
        try {
            var offset = 0
            while (offset < bytes.size) {
                if (!current()) return false
                val count = minOf(64 * 1024, bytes.size - offset)
                stream.write(bytes, offset, count)
                offset += count
            }
            stream.flush()
            complete = stream.channel.size() == bytes.size.toLong() && current()
            complete
        } finally {
            if (!complete) stream.channel.truncate(0)
        }
    }
}

private suspend fun <T> cueWork(action: () -> T): T? = try {
    runInterruptible(Dispatchers.IO, block = action)
} catch (cancel: CancellationException) { throw cancel }
catch (_: Exception) { null }

private val waveTypes = arrayOf("audio/wav", "audio/x-wav", "audio/wave")
private const val SRT_NAME = "captions.srt"

/** The whole visit is keyed by the sheet, owner and direct import. No URI, text or pending export is restored. */
@Composable
internal fun CuePreviewSheet(
    file: Loaded, owner: CaptionReadingSession, sheet: PlayerSheetState, positionMs: Long,
    television: Boolean, back: () -> Unit,
) {
    val context = LocalContext.current
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val opening = remember { sheet.page }
    val scope = rememberCoroutineScope()
    fun visible() = scope.isActive && sheet.page === opening && lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)
    fun current() = visible() && owner.admit { true }
    val input = file.localInput ?: return
    var draft by remember { mutableStateOf(CueDraft.open(file.cues, positionMs)) }
    var wave by remember { mutableStateOf<Uri?>(null) }
    var notice by remember { mutableStateOf<Int?>(null) }
    var pending by remember { mutableStateOf<ByteArray?>(null) }
    var pickingWave by remember { mutableStateOf(false) }
    var writing by remember { mutableStateOf(false) }
    var canSave by remember(context) { mutableStateOf(runCatching { SaveSidecar.createIntent(context, SRT_NAME) }.isSuccess) }
    var canPick by remember(context) { mutableStateOf(runCatching { ChooseWave.createIntent(context, waveTypes) }.isSuccess) }
    val busy = writing || pending != null || pickingWave
    val save = rememberLauncherForActivityResult(SaveSidecar) { uri ->
        val prepared = pending
        pending = null
        if (uri != null && prepared != null && current()) {
            writing = true
            scope.launch {
                try {
                    val ok = cueWork { context.contentResolver.writeSidecar(uri, prepared) { isActive && current() } }
                    if (current()) notice = if (ok == true) R.string.cue_saved else R.string.cue_save_error
                } finally { writing = false }
            }
        }
    }
    val choose = rememberLauncherForActivityResult(ChooseWave) { uri ->
        val expected = pickingWave
        pickingWave = false
        if (uri != null && expected && current()) {
            if (uri.isLocalCueDocument()) wave = uri else notice = R.string.cue_wave_error
        }
    }
    fun export() {
        if (busy || !current() || !canSave || input.encoding == null) return
        notice = null
        writing = true
        val original = draft
        scope.launch {
            try {
                val bytes = cueWork { file.exportLocalSrt(original.offsetMs) { isActive && visible() } }
                if (!current() || draft !== original) return@launch
                if (bytes == null) notice = R.string.cue_invalid
                else {
                    pending = bytes
                    try { save.launch(SRT_NAME) }
                    catch (_: RuntimeException) {
                        pending = null
                        canSave = false
                    }
                }
            } finally { writing = false }
        }
    }
    val window = draft.window
    val audio = wave
    var peaks by remember(audio, window) { mutableStateOf<FloatArray?>(null) }
    var failed by remember(audio, window) { mutableStateOf(false) }
    LaunchedEffect(audio, window) {
        if (audio == null || !current()) return@LaunchedEffect
        val result = cueWork { context.contentResolver.peaks(audio, window) { isActive && visible() } }
        if (current() && audio === wave && window == draft.window) {
            peaks = result
            failed = result == null
        }
    }
    fun edit(next: CueDraft) {
        if (!busy && current()) {
            draft = next
            notice = null
        }
    }
    fun nudge(step: Int) {
        if (busy || !current()) return
        val next = draft.nudge(step)
        notice = if (next === draft) R.string.cue_limit else null
        draft = next
    }
    val focus = remember { FocusRequester() }
    LaunchedEffect(busy) {
        if (busy) return@LaunchedEffect
        withFrameNanos { }
        if (current()) focus.requestFocus()
    }
    val gap = Arrangement.spacedBy(8.dp)
    val shape = RoundedCornerShape(topStart = 16.dp, topEnd = 16.dp)
    Box(Modifier.fillMaxSize()) {
        Spacer(Modifier.matchParentSize().background(Color.Black.copy(alpha = .34f))
            .pointerInput(opening) { detectTapGestures { back() } })
        Column(Modifier.align(Alignment.BottomCenter).widthIn(max = 760.dp).fillMaxWidth().heightIn(max = 600.dp)
            .vortxPlayerPanel(shape).windowInsetsPadding(WindowInsets.safeDrawing)
            .verticalScroll(rememberScrollState()).padding(16.dp).then(tvOverlayFocusTrapModifier(television)),
            verticalArrangement = gap) {
            Text(stringResource(R.string.cue_preview), color = Color.White, fontSize = 18.sp, fontWeight = FontWeight.Bold,
                modifier = Modifier.semantics { heading() })
            CueLabel(stringResource(R.string.cue_draft, file.format.label, input.encoding ?: stringResource(R.string.cue_unverified)))
            val signal = peaks?.takeIf { it.any { peak -> peak > 0f } }
            CueRuler(draft, signal, positionMs)
            Column(Modifier.fillMaxWidth().semantics(mergeDescendants = true) { liveRegion = LiveRegionMode.Polite }) {
                CueLabel(stringResource(R.string.cue_line, draft.index + 1, file.cues.size, exactTime(draft.startMs),
                    exactTime(draft.endMs)))
                Text(file.cues[draft.index].text, color = Color.White, fontSize = 17.sp, lineHeight = 22.sp)
                CueLabel(stringResource(R.string.cue_offset, SubtitleTimingMath.formatTenths(draft.offsetMs / CueDraft.STEP)))
            }
            Row(Modifier.fillMaxWidth().onPreviewKeyEvent { event ->
                if (!event.nativeKeyEvent.hasNoModifiers()) return@onPreviewKeyEvent false
                val step = when (event.key) {
                    Key.DirectionLeft -> -1
                    Key.DirectionRight -> 1
                    else -> return@onPreviewKeyEvent false
                }
                if (event.type == KeyEventType.KeyDown) nudge(step)
                true
            }, horizontalArrangement = gap) {
                CueButton(R.string.subtitle_timing_r_step_earlier_fine, Modifier.weight(1f).focusRequester(focus), !busy) {
                    nudge(-1)
                }
                CueButton(R.string.subtitle_timing_r_step_later_fine, Modifier.weight(1f), !busy) {
                    nudge(1)
                }
            }
            Row(Modifier.fillMaxWidth(), horizontalArrangement = gap) {
                CueButton(R.string.cue_previous, Modifier.weight(1f), !busy && draft.index > 0) { edit(draft.move(-1)) }
                CueButton(R.string.cue_now, Modifier.weight(1f), !busy) { edit(draft.near(positionMs)) }
                CueButton(R.string.cue_next, Modifier.weight(1f), !busy && draft.index < file.cues.lastIndex) { edit(draft.move(1)) }
            }
            Row(Modifier.fillMaxWidth(), horizontalArrangement = gap) {
                CueButton(R.string.cue_undo, Modifier.weight(1f), !busy && draft.canUndo) { edit(draft.undo()) }
                CueButton(R.string.cue_reset, Modifier.weight(1f), !busy && draft.offsetMs != 0L) { edit(draft.reset()) }
            }
            if (canPick) {
                CueLabel(stringResource(when {
                    failed -> R.string.cue_wave_error
                    audio == null -> R.string.cue_wave_hint
                    peaks == null -> R.string.cue_reading
                    signal == null -> R.string.cue_wave_silent
                    else -> R.string.cue_wave_loaded
                }))
                CueButton(if (audio == null) R.string.cue_choose_wave else R.string.cue_clear_wave,
                    Modifier.fillMaxWidth(), !busy) {
                    if (!current()) return@CueButton
                    notice = null
                    if (wave != null) wave = null else {
                        pickingWave = true
                        try { choose.launch(waveTypes) }
                        catch (_: RuntimeException) {
                            pickingWave = false
                            canPick = false
                            notice = R.string.cue_wave_error
                        }
                    }
                }
            }
            val message = when {
                writing -> R.string.cue_writing
                notice != null -> notice
                input == LocalCueInput.INCOMPLETE -> R.string.cue_invalid
                input == LocalCueInput.UNCERTAIN -> R.string.cue_encoding
                !canSave -> R.string.cue_save_unavailable
                else -> null
            }
            if (message != null) CueLabel(stringResource(message), Modifier.semantics { liveRegion = LiveRegionMode.Polite })
            Row(Modifier.fillMaxWidth(), horizontalArrangement = gap) {
                CueButton(R.string.player_close_back, Modifier.weight(1f), true, back)
                if (canSave && input.encoding != null) CueButton(R.string.cue_export, Modifier.weight(2f), !busy, ::export)
            }
        }
    }
}

private fun exactTime(ms: Long) = formatTime(ms) + "." + (ms % 1000).toString().padStart(3, '0')

@Composable
private fun CueLabel(text: String, modifier: Modifier = Modifier) {
    Text(text, modifier, color = Color.White.copy(alpha = .94f), fontSize = 14.sp, lineHeight = 19.sp)
}

@Composable
private fun CueButton(label: Int, modifier: Modifier, enabled: Boolean, action: () -> Unit) {
    var focused by remember { mutableStateOf(false) }
    val shape = RoundedCornerShape(10.dp)
    Box(modifier.onFocusChanged { focused = it.isFocused }
        .background(if (focused) Color.White else Color.Black.copy(alpha = .55f), shape)
        .border(1.dp, Color.White.copy(alpha = if (enabled) .67f else .28f), shape)
        .clickable(enabled = enabled, role = Role.Button, onClick = action)
        .heightIn(min = 48.dp).padding(horizontal = 6.dp, vertical = 10.dp),
        contentAlignment = Alignment.Center) {
        Text(stringResource(label), color = when {
            focused -> Color.Black
            enabled -> Color.White
            else -> Color.LightGray
        },
            textAlign = TextAlign.Center, fontSize = 14.sp, fontWeight = FontWeight.SemiBold)
    }
}

@Composable
private fun CueRuler(draft: CueDraft, peaks: FloatArray?, positionMs: Long) {
    val window = draft.window
    val signal = if (peaks == null) "" else stringResource(R.string.cue_signal)
    val description = stringResource(R.string.cue_ruler, formatTime(window.startMs), formatTime(window.endMs), signal)
    val marker = Color(0xFF8FE5E0)
    Canvas(Modifier.fillMaxWidth().height(if (peaks == null) 44.dp else 88.dp)
        .background(Color.Black.copy(alpha = .72f), RoundedCornerShape(6.dp))
        .semantics { contentDescription = description }) {
        fun x(ms: Long) = window.x(ms, size.width)
        val start = x(draft.startMs)
        val end = x(draft.endMs)
        drawRect(marker.copy(alpha = .25f), Offset(start, 0f), Size(end - start, size.height))
        drawRect(marker, Offset(start, 0f), Size((end - start).coerceAtLeast(1f), 5.dp.toPx()))
        for (tick in 0..10) {
            val at = x(window.startMs + tick * 1_000L)
            val length = if (tick % 5 == 0) 13.dp.toPx() else 7.dp.toPx()
            drawLine(Color.White, Offset(at, size.height - length), Offset(at, size.height), 1.dp.toPx())
        }
        peaks?.forEachIndexed { i, value ->
            if (value <= 0f) return@forEachIndexed
            val at = size.width * (i + .5f) / peaks.size
            val height = size.height * .36f * value
            drawLine(Color.White, Offset(at, center.y - height), Offset(at, center.y + height),
                (size.width / peaks.size * .8f).coerceAtLeast(1f))
        }
        if (positionMs in window.startMs..window.endMs) {
            drawLine(Color(0xFFFFC471), Offset(x(positionMs), 0f), Offset(x(positionMs), size.height), 2.dp.toPx())
        }
    }
    CompositionLocalProvider(LocalLayoutDirection provides LayoutDirection.Ltr) {
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
            for (delta in listOf(0, 5_000, 10_000)) CueLabel(formatTime(window.startMs + delta))
        }
    }
}
