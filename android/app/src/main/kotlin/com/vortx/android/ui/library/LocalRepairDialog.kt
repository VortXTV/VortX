package com.vortx.android.ui.library

import android.app.Activity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.systemBarsPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.text.input.InputTransformation
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.maxLengthReject
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.downloads.DownloadStore
import com.vortx.android.downloads.DownloadedSelection
import com.vortx.android.downloads.captureDownloadedSelection
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.ui.components.SingleLineFormField
import com.vortx.android.ui.components.SurfaceCard
import com.vortx.android.ui.isDocumentPicker
import com.vortx.android.ui.requireDocumentPicker
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvAmbientBlocker
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

private fun FocusRequester.restoreRepairFocus() {
    try { requestFocus() } catch (_: IllegalStateException) { /* The parent list changed. */ }
}

@Composable
internal fun LocalRepairButton(tv: Boolean, current: () -> Boolean, enabled: Boolean) {
    val token = PlaybackOwnerEpoch.capture()
    val anchor = remember { FocusRequester() }
    var visit by remember(token) { mutableStateOf<DownloadedSelection?>(null) }
    var returning by remember { mutableStateOf(false) }
    OfflineButton(stringResource(R.string.local_repair_open), tv, Modifier.focusRequester(anchor), enabled) {
        if (current()) visit = captureDownloadedSelection(token)
    }
    LaunchedEffect(returning) {
        if (returning) {
            withFrameNanos { }
            anchor.restoreRepairFocus()
            returning = false
        }
    }
    visit?.let { selection ->
        key(selection) {
            if (tv) TvAmbientBlocker()
            LocalRepairDialog(selection, tv, current) { visit = null; returning = true }
        }
    }
}

private sealed interface RepairPage {
    data object Files : RepairPage
    class Titles(val row: RepairRow, val series: RepairTitle? = null) : RepairPage
    class Confirm(val row: RepairRow, val action: RepairAction, val back: RepairPage,
                  val prior: RepairReview? = null) : RepairPage
}

@Composable
private fun LocalRepairDialog(
    selection: DownloadedSelection, tv: Boolean, current: () -> Boolean,
    close: () -> Unit,
) {
    val context = LocalContext.current
    val app = context.applicationContext as VortXApplication
    val scope = rememberCoroutineScope()
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val active by rememberUpdatedState(current)
    val pickerAvailable = remember {
        runCatching { localRepairPicker().resolveActivity(context.packageManager).isDocumentPicker() }.getOrDefault(false)
    }
    val initial = remember { FocusRequester() }
    var owner by remember { mutableStateOf<LocalRepairSession?>(null) }
    var review by remember { mutableStateOf<RepairReview?>(null) }
    var page by remember { mutableStateOf<RepairPage>(RepairPage.Files) }
    var work by remember { mutableStateOf<Job?>(null) }
    var picking by remember { mutableStateOf(false) }
    var reconnect by remember { mutableStateOf<RepairLink?>(null) }
    var notice by remember { mutableStateOf<Int?>(null) }

    fun dismiss() {
        work?.cancel()
        close()
    }
    fun back() {
        notice = null
        val screen = page
        when {
            work != null || screen == RepairPage.Files -> dismiss()
            screen is RepairPage.Confirm -> {
                screen.prior?.let { review = it }
                page = screen.back
            }
            screen is RepairPage.Titles -> page = if (screen.series == null) RepairPage.Files else RepairPage.Titles(screen.row)
        }
    }
    fun run(error: Int, task: suspend (LocalRepairSession) -> Unit) {
        if (work != null || picking || !active() || !selection.isCurrent()) return
        notice = null
        work = scope.launch {
            try {
                val session = owner ?: withContext(Dispatchers.IO) { LocalRepairSession.open(app, selection) }.also { owner = it }
                check(session.current() && active())
                task(session)
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) {
                if (owner?.current?.invoke() == false || !active()) dismiss()
                else {
                    page = RepairPage.Files
                    review = null
                    notice = error
                }
            } finally { work = null }
        }
    }
    fun refresh() = run(R.string.local_repair_read_failed) { session ->
        review = withContext(Dispatchers.IO) { session.inspect() }
        page = RepairPage.Files
    }
    LaunchedEffect(selection) {
        refresh()
        while (isActive && selection.isCurrent() && active() &&
            withContext(Dispatchers.IO) { owner?.current?.invoke() != false }) delay(600)
        dismiss()
    }
    DisposableEffect(lifecycle) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_PAUSE && !picking) dismiss()
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer); work?.cancel() }
    }
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        if (!picking) return@rememberLauncherForActivityResult
        val old = reconnect
        picking = false
        reconnect = null
        if (result.resultCode != Activity.RESULT_OK) return@rememberLauncherForActivityResult
        val uri = runCatching {
            val clip = result.data?.clipData
            val direct = result.data?.data
            if (clip == null) direct else if (clip.itemCount != 1) null
                else clip.getItemAt(0).uri?.takeIf { direct == null || direct == it }
        }.getOrNull()
        if (uri == null) {
            notice = R.string.local_repair_picker_failed
            return@rememberLauncherForActivityResult
        }
        run(R.string.local_repair_picker_failed) { session ->
            val fresh = withContext(Dispatchers.IO) { session.inspect(session.select(uri)) }
            val selected = fresh.rows.first()
            if (old != null) {
                val copy = checkNotNull(selected.copy)
                if (fresh.book.reconnect(old, copy, fresh.known) == null) {
                    notice = R.string.local_repair_wrong_file
                    return@run
                }
                page = RepairPage.Confirm(selected, RepairAction.Reconnect(old), RepairPage.Files, review)
            }
            review = fresh
        }
    }
    fun pick(old: RepairLink?) {
        if (work != null || picking || owner?.current?.invoke() != true || !active()) return
        try {
            reconnect = old
            picking = true
            notice = null
            picker.launch(localRepairPicker().requireDocumentPicker(context))
        } catch (_: Exception) {
            reconnect = null
            picking = false
            notice = R.string.local_repair_no_picker
        }
    }

    Dialog(onDismissRequest = ::back, properties = DialogProperties(
        usePlatformDefaultWidth = false, securePolicy = SecureFlagPolicy.SecureOn,
    )) {
        val colors = VortXTheme.colors
        val shown = review
        val screen = page
        val busy = work != null || picking
        LaunchedEffect(screen, busy) {
            withFrameNanos { }
            initial.restoreRepairFocus()
        }
        Box(Modifier.fillMaxSize().background(colors.canvas).systemBarsPadding().imePadding(), contentAlignment = Alignment.TopCenter) {
            Column(Modifier.widthIn(max = 840.dp).fillMaxWidth().padding(if (tv) 28.dp else 16.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp)) {
                MixActions {
                    MixAction(tv, stringResource(when {
                        busy -> R.string.offline_cancel
                        screen == RepairPage.Files -> R.string.local_repair_close
                        else -> R.string.local_repair_back
                    }), modifier = Modifier.focusRequester(initial), onClick = ::back)
                    if (!busy && screen == RepairPage.Files) {
                        MixAction(tv, stringResource(R.string.offline_refresh), onClick = ::refresh)
                        if (pickerAvailable && shown != null) MixAction(tv, stringResource(R.string.local_repair_pick)) { pick(null) }
                    }
                }
                Text(stringResource(if (screen is RepairPage.Titles) R.string.local_repair_titles else R.string.local_repair_title),
                    style = VortXTheme.type.sectionTitle, color = colors.textPrimary, modifier = Modifier.semantics { heading() })
                (if (busy) R.string.local_repair_checking else notice)?.let {
                    Text(stringResource(it), style = VortXTheme.type.body, color = colors.textPrimary,
                        modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
                }
                if (!busy && shown != null) key(screen, shown) {
                    when (screen) {
                        RepairPage.Files -> RepairFiles(shown, tv, pickerAvailable, ::pick,
                            choose = { page = RepairPage.Titles(it) },
                            undo = { page = RepairPage.Confirm(it, RepairAction.Undo, screen) },
                            forget = { row, link -> page = RepairPage.Confirm(row, RepairAction.Forget(link), screen) })
                        is RepairPage.Titles -> RepairChoices(shown, tv, screen,
                            series = { series ->
                                run(R.string.local_repair_changed) { session ->
                                    review = withContext(Dispatchers.IO) {
                                        session.inspect(screen.row.selected, series).also { check(it.retains(shown, screen.row)) }
                                    }
                                    page = RepairPage.Titles(screen.row, series)
                                }
                            }, select = { page = RepairPage.Confirm(screen.row, RepairAction.Match(it), screen) })
                        is RepairPage.Confirm -> RepairConfirmation(shown, tv, screen) {
                            run(R.string.local_repair_changed) { session ->
                                check(withContext(Dispatchers.IO) { session.apply(shown, screen.row, screen.action) })
                                page = RepairPage.Files
                                val selected = screen.row.selected.takeUnless { screen.action is RepairAction.Forget }
                                review = try { withContext(Dispatchers.IO) { session.inspect(selected) } }
                                catch (cancelled: CancellationException) { throw cancelled }
                                catch (_: Exception) {
                                    review = null
                                    notice = R.string.local_repair_saved_refresh
                                    return@run
                                }
                                notice = when (screen.action) {
                                    RepairAction.Undo -> R.string.local_repair_undone
                                    is RepairAction.Match -> R.string.local_repair_done
                                    is RepairAction.Forget -> R.string.local_repair_forgotten
                                    is RepairAction.Reconnect -> R.string.local_repair_connected
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun RepairTarget.label(): String {
    val title = if (year == null) name else "$name ($year)"
    return if (movie) stringResource(R.string.local_repair_movie, title) else listOfNotNull(
        stringResource(R.string.local_repair_episode, title, season!!, episode!!), episodeName,
    ).joinToString(" · ")
}

@Composable
private fun RepairFiles(
    review: RepairReview, tv: Boolean, picker: Boolean, pick: (RepairLink?) -> Unit,
    choose: (RepairRow) -> Unit, undo: (RepairRow) -> Unit,
    forget: (RepairRow, RepairLink) -> Unit,
) {
    val colors = VortXTheme.colors
    LazyColumn(verticalArrangement = Arrangement.spacedBy(14.dp)) {
        item {
            MixHint(R.string.local_repair_scope)
            MixHint(R.string.local_repair_history)
            MixHint(if (picker) R.string.local_repair_pick_help else R.string.local_repair_no_picker)
            if (review.rows.isEmpty()) MixHint(R.string.local_repair_no_files)
            if (review.book.links.size == RepairBook.LIMIT) MixHint(R.string.local_repair_full)
        }
        itemsIndexed(review.rows, key = { _, row -> row.slot }) { index, row ->
            val saved = review.book.links.singleOrNull { it.file.slot == row.slot }
            val download = row.download
            val ready = row.state == RepairState.READY
            val size = (row.copy ?: saved?.file)?.bytes
            val tag = if (size == null) stringResource(R.string.local_repair_edition, index + 1)
                else stringResource(R.string.local_repair_file, index + 1, DownloadStore.formatBytes(size))
            val original = when {
                row.selected != null -> stringResource(R.string.local_repair_video)
                download == null -> stringResource(if (saved?.file?.document == true)
                    R.string.local_repair_saved_video else R.string.local_repair_old_download)
                safeRepairName(download.name, download.contentId) -> stringResource(R.string.local_repair_original, download.displayTitle)
                else -> stringResource(R.string.offline_fallback)
            }
            var focused by remember { mutableStateOf(false) }
            val readOnly = saved == null && (!ready || review.book.links.size == RepairBook.LIMIT)
            val focus = if (tv && readOnly) Modifier.onFocusChanged { focused = it.isFocused }.focusable() else Modifier
            val outline = if (focused) Modifier.border(2.dp, colors.accentBright, VortXShapes.card) else Modifier
            SurfaceCard(Modifier.fillMaxWidth().then(outline).then(focus)) {
                Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(tag, style = VortXTheme.type.cardTitle, color = colors.textPrimary)
                    Text(original, style = VortXTheme.type.body, color = colors.textPrimary)
                    if (saved != null) {
                        val target = review.label(saved.target)?.label() ?: stringResource(R.string.local_repair_unknown)
                        Text(stringResource(if (ready) R.string.local_repair_link else R.string.local_repair_last, target),
                            style = VortXTheme.type.body, color = colors.textPrimary)
                    } else if (row.selected != null) MixHint(R.string.local_repair_manual)
                    MixHint(when (row.state) {
                        RepairState.READY -> R.string.local_repair_verified
                        RepairState.RETIRED -> R.string.local_repair_retired
                        RepairState.MISSING -> R.string.local_repair_missing
                        RepairState.REPLACED -> R.string.local_repair_replaced
                        RepairState.UNAVAILABLE -> R.string.local_repair_unavailable
                        RepairState.RESELECT -> R.string.local_repair_reselect
                    })
                    MixActions {
                        if (ready) {
                            if (saved != null || review.book.links.size < RepairBook.LIMIT) {
                                MixAction(tv, stringResource(if (saved == null) R.string.local_repair_match else R.string.local_repair_change),
                                    context = "$tag, $original") { choose(row) }
                            }
                            if (saved != null && (saved.previous == null || review.label(saved.previous) != null))
                                MixAction(tv, stringResource(R.string.local_repair_undo), context = tag) { undo(row) }
                        } else if (picker && saved?.file?.document == true && review.label(saved.target) != null) {
                            MixAction(tv, stringResource(R.string.local_repair_reconnect), context = tag) { pick(saved) }
                        }
                        if (saved != null && (!ready || saved.previous != null)) {
                            MixAction(tv, stringResource(R.string.local_repair_forget), context = tag) { forget(row, saved) }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun RepairChoices(
    review: RepairReview, tv: Boolean, page: RepairPage.Titles,
    series: (RepairTitle) -> Unit, select: (RepairTarget) -> Unit,
) {
    val search = remember { TextFieldState() }
    val query = search.text.toString().trim()
    val show = page.series
    val current = page.row.copy?.let(review.book::link)?.target
    val titles = remember(review, query) { review.titles.filter { it.name.contains(query, true) } }
    val episodes = remember(review, show) {
        review.known.filter { !it.movie && it.id == show?.id }.sortedWith(compareBy({ it.season }, { it.episode }))
    }
    LazyColumn(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        item {
            MixHint(R.string.local_repair_help)
            SingleLineFormField(search, stringResource(R.string.local_repair_find), tv,
                input = InputTransformation.maxLengthReject(100))
        }
        if (show == null) {
            if (titles.isEmpty()) item { MixHint(R.string.local_repair_no_titles) }
            items(titles) { title ->
                val name = title.year?.let { "${title.name} ($it)" } ?: title.name
                val movie = title.movie()
                if (!title.series && !movie.admitted(review.known)) {
                    Text(name, color = VortXTheme.colors.textPrimary)
                    MixHint(R.string.local_repair_ambiguous)
                } else if (title.series) MixAction(tv, stringResource(R.string.local_repair_series, name)) { series(title) }
                else MixAction(tv, movie.label(), selected = current == movie.key, enabled = current != movie.key) { select(movie) }
            }
        } else {
            val filtered = episodes.filter { query.isEmpty() || it.episodeName?.contains(query, true) == true ||
                "S${it.season}E${it.episode}".contains(query, true) }
            if (filtered.isEmpty()) item { MixHint(R.string.local_repair_no_episodes) }
            items(filtered) { ep ->
                if (ep.admitted(review.known)) MixAction(tv, ep.label(), selected = current == ep.key, enabled = current != ep.key) { select(ep) }
                else MixHint(R.string.local_repair_ambiguous)
            }
        }
    }
}

@Composable
private fun RepairConfirmation(review: RepairReview, tv: Boolean, page: RepairPage.Confirm, confirm: () -> Unit) {
    val action = page.action
    val file = page.row.copy
    val previous = file?.let(review.book::link)?.previous
    val target = when (action) {
        is RepairAction.Match -> action.choice
        RepairAction.Undo -> review.label(previous)
        is RepairAction.Reconnect -> review.label(action.before.target)
        is RepairAction.Forget -> review.label(action.before.target)
    }
    val title = when (action) {
        is RepairAction.Match -> R.string.local_repair_confirm
        RepairAction.Undo -> if (previous == null) R.string.local_repair_clear else R.string.local_repair_restore
        is RepairAction.Reconnect -> R.string.local_repair_relink
        is RepairAction.Forget -> R.string.local_repair_clear
    }
    LazyColumn(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        item {
            Text(stringResource(title), style = VortXTheme.type.cardTitle, color = VortXTheme.colors.textPrimary)
            val number = review.rows.indexOfFirst { it.slot == page.row.slot } + 1
            if (number > 0) Text(stringResource(R.string.local_repair_edition, number), color = VortXTheme.colors.textSecondary)
            page.row.download?.let { row ->
                if (safeRepairName(row.name, row.contentId)) Text(stringResource(R.string.local_repair_original, row.displayTitle),
                    color = VortXTheme.colors.textSecondary)
            }
            if (target != null) Text(target.label(), style = VortXTheme.type.body, color = VortXTheme.colors.textPrimary)
            else if (previous != null) MixHint(R.string.local_repair_unknown)
            MixHint(R.string.local_repair_scope)
        }
        item {
            val button = when (action) {
                is RepairAction.Match -> R.string.local_repair_save
                RepairAction.Undo -> R.string.local_repair_undo
                is RepairAction.Reconnect -> R.string.local_repair_reconnect
                is RepairAction.Forget -> R.string.local_repair_forget
            }
            MixAction(tv, stringResource(button), enabled = target != null || previous == null || action is RepairAction.Forget,
                onClick = confirm)
        }
    }
}
