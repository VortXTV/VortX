package com.vortx.android.player

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.annotation.RequiresApi
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import androidx.media3.common.text.Cue
import androidx.media3.common.util.UnstableApi
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.player.subtitles.ViewerSubtitleFile
import com.vortx.android.sources.TrackViewer
import com.vortx.android.ui.requireDocumentPicker
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** Opt-in, read-only view of the rendered primary. No track, timing or playback commands. */
internal interface CaptionReadingSource {
    suspend fun readingText(selection: PlayerSubtitleSelection): String?
}

@androidx.annotation.OptIn(markerClass = [UnstableApi::class])
internal fun List<Cue>.readingText(): String? {
    if (isEmpty() || size > 8) return null
    val parts = mapNotNull { if (it.bitmap == null) it.text else null }
    if (parts.sumOf { it.length.toLong() } > CaptionPronunciation.MAX_TEXT) return null
    return parts.joinToString(" ").takeIf { it.isNotBlank() }
}

@RequiresApi(29)
internal fun platformPinyin(): ((String) -> String?)? {
    val icu = try { android.icu.text.Transliterator.getInstance("Han-Latin") }
        catch (_: RuntimeException) { return null }
    return { glyph -> try { icu.transliterate(glyph) } catch (_: RuntimeException) { null } }
}

internal class CaptionReadingSession(
    val glossaryKey: String?,
    val captionChoice: () -> PlayerSubtitleSelection? = { null },
    val captionClock: () -> Long? = { null },
    private val policy: (() -> Boolean) -> Boolean,
) {
    private var retired = false
    var temporaryGlossary: String? = null
    fun admit(action: () -> Boolean) = !retired && policy(action)
    fun retire() { retired = true }

    var enabled by mutableStateOf(false)
    var imports by mutableStateOf(emptyMap<String, String>())
    var track by mutableStateOf<ReadingTrack?>(null)
    var offsetMs by mutableStateOf(0L)
    var secondary by mutableStateOf<String?>(null)
    var live by mutableStateOf<CaptionReading?>(null)
    var recent by mutableStateOf<Map<String, String?>>(emptyMap())
    var fallback by mutableStateOf(Build.VERSION.SDK_INT < 29)

    fun clearReading() {
        recent = emptyMap()
        live = null
    }
}

@Composable
internal fun rememberCaptionReading(
    engine: PlayerEngine, session: PlayerPlaybackSessionKey, load: Long, viewer: CaptionViewer?, trackViewer: TrackViewer?,
    authority: PlayerAuthority?, masking: Boolean = false, admit: (() -> Boolean) -> Boolean,
): CaptionReadingSession? {
    if (viewer == null || engine !is CaptionReadingSource) return null
    val original = remember { viewer }
    if (original != viewer || viewer.mount != null && (trackViewer == null || authority == null ||
            authority.generation != viewer.generation || !authority.current())) return null
    val context = LocalContext.current.applicationContext
    val latestAdmission by rememberUpdatedState(admit)
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val scope = rememberCoroutineScope()
    val reading = remember(engine, session, load, viewer, trackViewer, authority) {
        val key = if (viewer.mount == null || trackViewer == null || authority == null) null
            else readingGlossaryKey(authority.account, trackViewer.scope, viewer.generation, authority.slot)
        CaptionReadingSession(key, captionChoice = engine::captureSubtitleSelection, captionClock = {
            val state = engine.state.value
            if (state.seekLoad == load && !state.seekPending && !state.hasError && !state.hasEnded)
                engine.currentPositionMs else null
        }) { action ->
            scope.isActive && engine.state.value.seekLoad == load && latestAdmission {
                viewer == CaptionViewer.current(context) && (key == null || authority?.current() == true) &&
                    (trackViewer == null || trackViewer.retainedBy(TrackViewer.current(context as? VortXApplication))) && action()
            }
        }
    }
    DisposableEffect(reading) { onDispose { reading.retire() } }
    // Keep the imported file and dictionary for this load. Stop both samplers
    // and discard any review text while caption masking owns the output.
    if (masking) {
        LaunchedEffect(reading) { reading.clearReading(); reading.secondary = null }
        return null
    }
    if (reading.enabled) {
        LaunchedEffect(reading, reading.imports, lifecycle) {
            val imported = reading.imports
            val platform = withContext(Dispatchers.Default) {
                if (Build.VERSION.SDK_INT >= 29) platformPinyin() else null
            }
            reading.fallback = platform == null
            val reader = CaptionPronunciation(imported, platform ?: { null })
            lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
                var selected: PlayerSubtitleSelection? = null
                var sampler = ReadingSampler()
                try {
                    while (isActive && reading.enabled && engine.state.value.seekLoad == load) {
                        val choice = engine.captureSubtitleSelection()
                        if (choice !== selected) {
                            selected = choice
                            reading.clearReading()
                            sampler = ReadingSampler()
                        }
                        val revision = engine.state.value.seekRevision
                        fun current() = isActive && reading.enabled && choice != null &&
                            engine.isSubtitleSelectionCurrent(choice) && engine.state.value.let {
                                !it.seekPending && it.seekRevision == revision && it.seekLoad == load && !it.hasError && !it.hasEnded
                            }
                        sampler.sample(
                            rendered = { choice?.let { engine.readingText(it) } },
                            current = ::current,
                            convert = { withContext(Dispatchers.Default) { reader.read(it) } },
                        ) { row ->
                            reading.live = row
                            if (row != null) {
                                // Keep a short review list through gaps, but only in this choice's memory.
                                reading.recent = (row.words + reading.recent).entries.take(24).associate { it.toPair() }
                            }
                        }
                        delay(100)
                    }
                } finally { reading.live = null }
            }
        }
    }
    val second = reading.track
    if (second != null) {
        LaunchedEffect(reading, second, reading.offsetMs, lifecycle) {
            lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
                try {
                    while (isActive && engine.state.value.seekLoad == load) {
                        val state = engine.state.value
                        reading.secondary = if (state.seekPending || engine.captureSubtitleSelection() == null) null
                            else second.at(engine.currentPositionMs, reading.offsetMs)
                        delay(80)
                    }
                } finally { reading.secondary = null }
            }
        }
    }
    return reading
}

@Composable
internal fun CaptionReadingOverlay(
    reading: CaptionReadingSession, style: SubtitleStyle, television: Boolean, controlsVisible: Boolean,
    translation: CaptionTranslation? = null, translationOffsetMs: Long? = null,
) {
    val pinyin = reading.live?.pinyin
    val second = reading.secondary ?: translation?.line(translationOffsetMs)
    if (pinyin == null && second == null) return
    val top = style.adjustments.position != CaptionPosition.TOP
    val size = ((if (television) 23f else 18f) * style.exoTextSizeFraction / 0.0533f).coerceIn(14f, 40f).sp
    Box(Modifier.fillMaxSize().windowInsetsPadding(WindowInsets.safeDrawing)
        .padding(horizontal = 20.dp, vertical = if (controlsVisible) 76.dp else 16.dp),
        contentAlignment = if (top) Alignment.TopCenter else Alignment.BottomCenter) {
        Column(Modifier.background(Color.Black.copy(alpha = .88f), RoundedCornerShape(8.dp))
            .padding(horizontal = 12.dp, vertical = 6.dp), horizontalAlignment = Alignment.CenterHorizontally) {
            if (pinyin != null) Text(pinyin, color = Color(0xFFFFE7A0), fontWeight = FontWeight.Medium,
                fontSize = size, lineHeight = size * 1.24f, textAlign = TextAlign.Center,
                maxLines = 3, overflow = TextOverflow.Ellipsis)
            if (second != null) Text(second, color = Color.White, fontSize = size, lineHeight = size * 1.24f,
                textAlign = TextAlign.Center, maxLines = 3, overflow = TextOverflow.Ellipsis)
        }
    }
}

private object ReadingDocument : ActivityResultContracts.OpenDocument() {
    override fun createIntent(context: Context, input: Array<String>): Intent =
        super.createIntent(context, input).addCategory(Intent.CATEGORY_OPENABLE)
            .putExtra(Intent.EXTRA_LOCAL_ONLY, true)
            .addFlags(Intent.FLAG_ACTIVITY_NO_USER_ACTION)
            .requireDocumentPicker(context)
}

private enum class ReadingFile { DICTIONARY, CAPTIONS }

private suspend fun readDocument(context: Context, uri: Uri, kind: ReadingFile): ByteArray? =
    withContext(Dispatchers.IO) {
        if (uri.scheme != "content" || uri.authority.isNullOrBlank()) return@withContext null
        try {
            context.contentResolver.openInputStream(uri)?.use {
                if (kind == ReadingFile.DICTIONARY) ViewerSubtitleFile.readCapped(it, CaptionPronunciation.MAX_BYTES)
                else ViewerSubtitleFile.readCapped(it)
            }
        } catch (cancel: CancellationException) { throw cancel }
        catch (_: Exception) { null }
    }

internal enum class ReadingPage { MAIN, REVIEW, GLOSSARY, PICK_TRACK }
internal class ReadingVisit(val page: ReadingPage) {
    fun current(active: ReadingVisit) = this === active
}

internal class ReadingMenu(val visit: ReadingVisit, val title: String, val rows: List<SheetOption>, val close: () -> Unit)

/** One sheet instance owns its picker result. Leaving cancels work and freezes the review list for D-pad use. */
@Composable
internal fun readingMenu(
    reading: CaptionReadingSession, sheet: PlayerSheetState, dual: Boolean,
    files: List<ViewerSubtitleFile.Result.Loaded>,
): ReadingMenu {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    var currentVisit by remember { mutableStateOf(ReadingVisit(ReadingPage.MAIN)) }
    val visit = currentVisit
    val page = visit.page
    var review by remember { mutableStateOf(emptyMap<String, String?>()) }
    var notice by remember { mutableStateOf<Int?>(null) }
    var waiting by remember { mutableStateOf<Pair<ReadingVisit, ReadingFile>?>(null) }
    var choices by remember { mutableStateOf(emptyList<ViewerSubtitleFile.Result.Loaded>()) }
    var busy by remember { mutableStateOf(false) }
    var picker by remember { mutableStateOf(runCatching { ReadingDocument.createIntent(context, arrayOf("*/*")) }.isSuccess) }
    val opening = sheet.page
    fun admits(action: () -> Boolean) = scope.isActive && sheet.page === opening && sheet.value == ControlSheet.READING &&
        lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED) && reading.admit(action)
    fun current() = visit.current(currentVisit) && admits { true }
    val glossary = remember(reading) {
        val prefs = captionFile(context)
        val key = reading.glossaryKey
        ReadingGlossary(
            read = {
                if (key == null) reading.temporaryGlossary else {
                    retainReadingBinding(prefs, key)
                    prefs.getString(key, null)
                }
            },
            write = {
                if (key == null) reading.temporaryGlossary = it
                else if (it == null) prefs.edit().remove(key).apply() else prefs.edit().putString(key, it).apply()
            },
            admit = ::admits,
        )
    }
    var saved by remember(reading) { mutableStateOf(glossary.words) }

    suspend fun use(file: ViewerSubtitleFile.Result.Loaded) {
        val prepared = withContext(Dispatchers.Default) { ReadingTrack(file.cues) }
        if (!current()) return
        reading.secondary = null
        reading.track = prepared
        reading.offsetMs = 0
        choices = emptyList()
        currentVisit = ReadingVisit(ReadingPage.MAIN)
        notice = R.string.reading_added
    }

    val launcher = rememberLauncherForActivityResult(ReadingDocument) { uri ->
        val pending = waiting
        waiting = null
        if (pending != null && pending.first === visit && uri != null && current()) {
            val kind = pending.second
            busy = true
            scope.launch {
                try {
                    val bytes = readDocument(context, uri, kind)
                    if (!current()) return@launch
                    when (kind) {
                        ReadingFile.DICTIONARY -> {
                            val map = withContext(Dispatchers.Default) { bytes?.let(CaptionPronunciation::dictionary) }
                            if (!current()) return@launch
                            if (map == null) notice = R.string.reading_bad_dictionary else {
                                reading.clearReading()
                                reading.imports = map
                                reading.enabled = true
                                notice = R.string.reading_dictionary_loaded
                            }
                        }
                        ReadingFile.CAPTIONS -> {
                            val result = withContext(Dispatchers.Default) {
                                bytes?.let { ViewerSubtitleFile.load(it, "") }
                            }
                            if (!current()) return@launch
                            when (result) {
                                is ViewerSubtitleFile.Result.Loaded -> use(result)
                                is ViewerSubtitleFile.Result.Choices -> {
                                    choices = result.tracks
                                    currentVisit = ReadingVisit(ReadingPage.PICK_TRACK)
                                }
                                else -> notice = R.string.reading_bad_file
                            }
                        }
                    }
                } catch (cancel: CancellationException) { throw cancel }
                catch (_: Exception) {
                    if (current()) notice = if (kind == ReadingFile.DICTIONARY) R.string.reading_bad_dictionary else R.string.reading_bad_file
                } finally { busy = false }
            }
        }
    }

    fun pick(kind: ReadingFile) {
        if (busy || waiting != null || !current()) return
        notice = null
        waiting = visit to kind
        try { launcher.launch(arrayOf("*/*")) }
        catch (_: RuntimeException) {
            waiting = null
            picker = false
        }
    }
    fun close() {
        if (!visit.current(currentVisit) || sheet.page !== opening || sheet.value != ControlSheet.READING) return
        if (page == ReadingPage.MAIN) sheet.back(opening) else {
            currentVisit = ReadingVisit(ReadingPage.MAIN)
            choices = emptyList()
            notice = null
        }
    }
    val rows = buildList {
        fun info(id: Int, failure: Boolean = false) {
            add(SheetOption(context.getString(id), false, enabled = false, isStatus = true, isFailure = failure))
        }
        fun action(label: String, detail: String = "", selected: Boolean = false, enabled: Boolean = true,
                   invoke: () -> Unit) {
            add(SheetOption(label, selected, detail, enabled = enabled && !busy && waiting == null,
                dismissOnPick = false, onPick = { if (enabled && !busy && waiting == null && current()) invoke() }))
        }
        if (busy) info(R.string.reading_loading)
        notice?.let { info(it, it == R.string.reading_bad_file || it == R.string.reading_bad_dictionary ||
            it == R.string.reading_save_failed) }
        when (page) {
            ReadingPage.MAIN -> {
                action(context.getString(R.string.reading_pinyin),
                    context.getString(if (reading.enabled) R.string.reading_on else R.string.reading_off),
                    selected = reading.enabled) {
                    reading.enabled = !reading.enabled
                    reading.clearReading()
                    notice = null
                }
                action(context.getString(R.string.reading_review), context.getString(R.string.reading_recent)) {
                    review = reading.recent
                    currentVisit = ReadingVisit(ReadingPage.REVIEW)
                    notice = null
                }
                action(context.getString(R.string.reading_glossary), context.getString(
                    if (reading.glossaryKey == null) R.string.reading_session_count else R.string.reading_count, saved.size)) {
                    currentVisit = ReadingVisit(ReadingPage.GLOSSARY)
                    notice = null
                }
                info(R.string.reading_limits)
                if (reading.fallback) info(R.string.reading_basic)
                if (dual) info(R.string.reading_dual)
                if (picker) action(context.getString(R.string.reading_pick_file), context.getString(R.string.reading_file_types)) {
                    pick(ReadingFile.CAPTIONS)
                }
                if (files.isNotEmpty()) action(context.getString(R.string.reading_existing)) {
                    choices = files
                    currentVisit = ReadingVisit(ReadingPage.PICK_TRACK)
                }
                if (reading.track != null) {
                    action(context.getString(R.string.reading_earlier), enabled = reading.offsetMs > -120_000L) {
                        reading.offsetMs -= 250
                    }
                    action(context.getString(R.string.reading_later), enabled = reading.offsetMs < 120_000L) {
                        reading.offsetMs += 250
                    }
                    action(context.getString(R.string.reading_reset), context.getString(R.string.reading_time, reading.offsetMs)) {
                        reading.offsetMs = 0
                    }
                    action(context.getString(R.string.reading_remove_file)) {
                        reading.track = null
                        reading.secondary = null
                        reading.offsetMs = 0
                        notice = null
                    }
                }
                if (picker) {
                    action(context.getString(R.string.reading_dictionary)) { pick(ReadingFile.DICTIONARY) }
                    info(R.string.reading_format)
                } else info(R.string.reading_no_picker)
                if (reading.imports.isNotEmpty()) action(context.getString(R.string.reading_remove_dictionary)) {
                    reading.clearReading()
                    reading.imports = emptyMap()
                    notice = null
                }
            }
            ReadingPage.PICK_TRACK -> choices.forEach { file ->
                action(file.title) {
                    busy = true
                    scope.launch { try { use(file) } finally { busy = false } }
                }
            }
            ReadingPage.GLOSSARY, ReadingPage.REVIEW -> {
                val reviewing = page == ReadingPage.REVIEW
                val words = if (reviewing) review else saved
                if (!glossary.available) info(R.string.reading_save_failed, failure = true)
                else if (words.isEmpty()) info(if (reviewing) R.string.reading_no_words else R.string.reading_empty)
                if (saved.size >= ReadingGlossary.LIMIT) info(R.string.reading_full)
                for ((word, value) in words) {
                    val known = word in saved
                    val label = "$word   ${value ?: context.getString(R.string.reading_unknown)}"
                    val hint = when {
                        known -> context.getString(R.string.reading_remove)
                        value == null -> ""
                        else -> context.getString(R.string.reading_save)
                    }
                    action(label, hint, selected = known,
                        enabled = glossary.available && (known || value != null && saved.size < ReadingGlossary.LIMIT)) {
                        val changed = if (known) glossary.remove(word) else value != null && glossary.put(word, value)
                        if (changed) {
                            saved = glossary.words
                            notice = null
                        } else notice = R.string.reading_save_failed
                    }
                }
            }
        }
        add(SheetOption(context.getString(R.string.reading_back), false, dismissOnPick = false, onPick = ::close))
    }
    val title = when (page) {
        ReadingPage.MAIN -> R.string.reading_title
        ReadingPage.REVIEW -> R.string.reading_review
        ReadingPage.GLOSSARY -> R.string.reading_glossary
        ReadingPage.PICK_TRACK -> R.string.reading_pick_file
    }
    return ReadingMenu(visit, context.getString(title), rows, ::close)
}
