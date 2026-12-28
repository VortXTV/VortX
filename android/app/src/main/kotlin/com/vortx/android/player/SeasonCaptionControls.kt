package com.vortx.android.player

import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.OpenableColumns
import android.widget.Toast
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.model.Episode
import com.vortx.android.model.Playable
import com.vortx.android.player.subtitles.CaptionEpisode
import com.vortx.android.player.subtitles.SeasonCaptionBudget
import com.vortx.android.player.subtitles.SeasonCaptionDocument
import com.vortx.android.player.subtitles.SeasonCaptionReview
import com.vortx.android.player.subtitles.SeasonCaptionStore
import com.vortx.android.player.subtitles.ViewerSubtitleFile
import com.vortx.android.profile.ProfileStore
import com.vortx.android.sources.TrackViewer
import com.vortx.android.ui.requireDocumentPicker
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.isActive
import kotlinx.coroutines.job
import kotlinx.coroutines.launch
import kotlinx.coroutines.runInterruptible
import kotlinx.coroutines.withContext

internal class SeasonCaptionActions(
    val season: Int, val episode: Int, val key: String?, val summary: String,
    val open: (() -> Unit)?, val manage: () -> Unit,
)

private object LocalCaptionDocuments : ActivityResultContracts.OpenMultipleDocuments() {
    override fun createIntent(context: Context, input: Array<String>): Intent =
        super.createIntent(context, input).addCategory(Intent.CATEGORY_OPENABLE)
            .putExtra(Intent.EXTRA_LOCAL_ONLY, true)
            .addFlags(Intent.FLAG_ACTIVITY_NO_USER_ACTION)
            .requireDocumentPicker(context)
}

private fun ContentResolver.readCaption(uri: Uri, budget: SeasonCaptionBudget): SeasonCaptionDocument {
    val unreadable = SeasonCaptionDocument.refused(ViewerSubtitleFile.Failure.UNREADABLE)
    if (!SeasonCaptionBudget.local(uri.scheme, uri.authority, uri.pathSegments) ||
        uri.encodedAuthority != uri.authority || uri.query != null || uri.fragment != null) return unreadable
    return try {
        var name = ""
        var size = -1L
        query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { row ->
            if (row.moveToFirst()) {
                row.getColumnIndex(OpenableColumns.DISPLAY_NAME).takeIf { it >= 0 && !row.isNull(it) }
                    ?.let { name = row.getString(it).orEmpty() }
                row.getColumnIndex(OpenableColumns.SIZE).takeIf { it >= 0 && !row.isNull(it) }
                    ?.let { size = row.getLong(it) }
            }
        }
        openInputStream(uri)?.use {
            val bytes = budget.read(size, it) ?: return SeasonCaptionDocument.refused(ViewerSubtitleFile.Failure.TOO_BIG)
            SeasonCaptionDocument.parse(name, bytes)
        } ?: unreadable
    } catch (cancel: CancellationException) { throw cancel }
    catch (_: Exception) { unreadable }
}

private suspend fun readReview(
    resolver: ContentResolver, uris: List<Uri>, catalogue: List<CaptionEpisode>, current: () -> Boolean,
): SeasonCaptionReview? {
    if (!SeasonCaptionBudget.acceptsCount(uris.size)) return null
    val budget = SeasonCaptionBudget()
    var remaining = SeasonCaptionBudget.MAX_BYTES
    val documents = uris.map { uri ->
        currentCoroutineContext().ensureActive()
        if (!current()) return null
        val doc = runInterruptible(Dispatchers.IO) { resolver.readCaption(uri, budget) }
        remaining -= doc.size
        if (remaining < 0) return null
        doc
    }
    return SeasonCaptionReview.start(catalogue, documents)
}

internal fun Playable.captionEpisode(profile: String, episodes: List<Episode> = emptyList()): CaptionEpisode? {
    if (privateSession != null || isTrailer || isLive) return null
    val context = playbackContext
    val ref = mediaRef
    if (context != null && (context.type != "series" || context.owner.profileId != profile ||
            !context.hasExplicitSeason || !context.hasExplicitEpisode)) return null
    if (ref != null && !ref.isSeries) return null
    val video = context?.videoId ?: watchPartyVideoId ?: return null
    if (watchPartyVideoId != null && watchPartyVideoId != video) return null
    val series = seriesSubtitleKey(this) ?: return null
    // Downloaded playback may have unrelated detail rows on screen. Its immutable context stands alone.
    val row = if (context == null) episodes.singleOrNull { it.id == video && it.hasExplicitSeason && it.hasExplicitEpisode } else null
    val season = context?.season ?: ref?.season ?: row?.season ?: return null
    val number = context?.episode ?: ref?.episode ?: row?.episode ?: return null
    if (ref?.season != null && ref.season != season || ref?.episode != null && ref.episode != number ||
        row != null && (row.season != season || row.episode != number)) return null
    if (series.startsWith("tt") && ref?.imdb != null && series != ref.imdb) return null
    if (series.startsWith("tmdb:") && ref?.tmdb != null && series.substringAfterLast(':').toIntOrNull() != ref.tmdb) return null
    return CaptionEpisode.create(series, season, number, video)
}

private typealias PickCaptions = ((List<Uri>) -> Unit) -> Unit

private class CaptionPicker {
    var receive: ((List<Uri>) -> Unit)? = null
}

private class PlayingCopy(val key: String, val valid: AtomicBoolean, val job: Job)

@Composable
internal fun rememberSeasonCaptions(
    session: PlayerPlaybackSessionKey, playable: Playable, episodes: List<Episode>, engine: PlayerEngine,
    viewer: TrackViewer?, tv: Boolean, accent: Color, authority: PlayerAuthority?, admit: () -> Boolean,
    host: PlayerSubtitleTimingHost, mount: (ViewerSubtitleFile.Result.Loaded, () -> Boolean) -> Job?,
    retire: (String) -> Unit,
): SeasonCaptionActions? {
    // Always drain a previous launch, even across activity recreation. Never restore a URI or an old request.
    var outstanding by rememberSaveable { mutableStateOf(false) }
    val picker = remember(session, engine, viewer) { CaptionPicker() }
    val launcher = rememberLauncherForActivityResult(LocalCaptionDocuments) { uris ->
        outstanding = false
        val receive = picker.receive
        picker.receive = null
        receive?.invoke(uris)
    }
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return null
    if (viewer == null || !viewer.epoch.isActive || authority == null || !authority.current()) return null
    val active = remember(session, viewer, episodes) { playable.captionEpisode(viewer.profileId, episodes) } ?: return null
    val catalogue = remember(active, episodes) {
        if (playable.downloadedPlaybackAdmission != null) return@remember emptyList()
        CaptionEpisode.catalogue(active, episodes.mapNotNull {
            if (it.hasExplicitSeason && it.hasExplicitEpisode) CaptionEpisode.create(active.series, it.season, it.episode, it.id)
            else null
        })
    }
    val available = remember(app) { runCatching { LocalCaptionDocuments.createIntent(app, arrayOf("*/*")) }.isSuccess }
    return key(session, engine, viewer, authority, active, picker) {
        rememberCaptionSession(app, active, catalogue, engine, viewer, authority, tv, accent, admit, host, mount, retire,
            choose = if (!available || catalogue.isEmpty()) null else { receive ->
                if (!outstanding) {
                    outstanding = true
                    picker.receive = receive
                    try { launcher.launch(arrayOf("*/*")) }
                    catch (_: RuntimeException) {
                        outstanding = false
                        picker.receive = null
                        Toast.makeText(app, R.string.season_caption_picker_error, Toast.LENGTH_SHORT).show()
                    }
                }
            })
    }
}

internal enum class CaptionPage { CLOSED, MANAGE, READ, REVIEW, EPISODE, TRACK, REMOVE, SAVE }

/** A return to the same page never reactivates a held confirmation or picker result. */
internal class CaptionVisit(val page: CaptionPage, val index: Int = 0) {
    fun permitsCommit(current: CaptionVisit, removing: Boolean) =
        current === this && page == (if (removing) CaptionPage.REMOVE else CaptionPage.REVIEW)
}

@Composable
private fun rememberCaptionSession(
    app: VortXApplication, active: CaptionEpisode, catalogue: List<CaptionEpisode>, engine: PlayerEngine,
    viewer: TrackViewer, authority: PlayerAuthority, tv: Boolean, accent: Color, admit: () -> Boolean,
    host: PlayerSubtitleTimingHost, mount: (ViewerSubtitleFile.Result.Loaded, () -> Boolean) -> Job?,
    retire: (String) -> Unit,
    choose: PickCaptions?,
): SeasonCaptionActions? {
    val scope = rememberCoroutineScope()
    val admits by rememberUpdatedState(admit)
    val latestCatalogue by rememberUpdatedState(catalogue)
    var store by remember { mutableStateOf<SeasonCaptionStore?>(null) }
    var saved by remember { mutableStateOf<SeasonCaptionStore.Snapshot?>(null) }
    var review by remember { mutableStateOf<SeasonCaptionReview?>(null) }
    var currentVisit by remember { mutableStateOf(CaptionVisit(CaptionPage.CLOSED)) }
    val visit = currentVisit
    var work by remember { mutableStateOf<Job?>(null) }
    var playing by remember { mutableStateOf<PlayingCopy?>(null) }
    var message by remember { mutableStateOf<Int?>(null) }

    DisposableEffect(Unit) {
        onDispose {
            playing?.let { old ->
                old.valid.set(false)
                old.job.cancel()
                retire(old.key)
            }
        }
    }
    fun retained() = scope.isActive && viewer.epoch.isActive && authority.current() &&
        ProfileStore.sharedOrNull()?.preparedPlaybackAccess === viewer.access
    fun allowed() = retained() && viewer.retainedBy(TrackViewer.current(app)) && admits()
    fun current(request: PlayerSubtitleSelection) = allowed() && engine.isSubtitleSelectionCurrent(request)
    LaunchedEffect(Unit) {
        val pair = withContext(Dispatchers.IO) {
            if (!retained()) return@withContext null
            runCatching {
                val data = SeasonCaptionStore(app.noBackupFilesDir, authority.account, viewer.profileId, authority.slot, active)
                data.retainBinding(::retained)
                if (retained()) data to data.snapshot() else null
            }.getOrNull()
        } ?: return@LaunchedEffect
        if (retained()) { store = pair.first; saved = pair.second }
    }
    val data = store ?: return null
    val snapshot = saved
    if (choose == null && snapshot?.count == 0) return null

    fun close() {
        work?.cancel()
        work = null
        currentVisit = CaptionVisit(CaptionPage.CLOSED)
        review = null
        message = null
    }
    fun stale() {
        close()
        if (allowed()) Toast.makeText(app, R.string.season_caption_changed, Toast.LENGTH_SHORT).show()
    }
    // A restored local copy is a choice, never an automatic language or forced-track decision.
    val open: (() -> Unit)? = snapshot?.active?.let { file ->
        {
            if (currentVisit === visit && (visit.page == CaptionPage.CLOSED || visit.page == CaptionPage.MANAGE) &&
                allowed() && saved === snapshot && work?.isActive != true) {
                close()
                val valid = AtomicBoolean(true)
                val serial = host.ui.value.noticeSerial
                val job = mount(file) { valid.get() && retained() }
                val request = engine.captureSubtitleSelection()
                if (job != null && request != null) {
                    playing = PlayingCopy(file.subtitleKey, valid, job)
                    scope.launch {
                        job.join()
                        val ui = host.ui.value
                        if (!job.isCancelled && valid.get() && current(request) &&
                            ui.noticeSerial == serial && !ui.isActive(file.subtitleKey)) {
                            Toast.makeText(app, R.string.season_caption_mount_failed, Toast.LENGTH_SHORT).show()
                        }
                    }
                } else Toast.makeText(app, R.string.season_caption_mount_failed, Toast.LENGTH_SHORT).show()
            }
        }
    }
    fun pick() {
        if (currentVisit !== visit || visit.page != CaptionPage.MANAGE || !allowed() ||
            work?.isActive == true || choose == null || saved !== snapshot) return
        val request = engine.captureSubtitleSelection() ?: return
        choose picked@{ uris ->
            if (uris.isEmpty() || currentVisit !== visit) return@picked
            if (!current(request) || latestCatalogue != catalogue) return@picked stale()
            currentVisit = CaptionVisit(CaptionPage.READ)
            work = scope.launch {
                val next = readReview(app.contentResolver, uris, catalogue) {
                    retained() && engine.isSubtitlePreparationCurrent(request)
                }
                if (!current(request) || latestCatalogue != catalogue) return@launch stale()
                work = null
                review = next
                message = if (next == null) R.string.season_caption_limit else null
                currentVisit = CaptionVisit(if (next == null) CaptionPage.MANAGE else CaptionPage.REVIEW)
            }
        }
    }
    fun commit(batch: SeasonCaptionReview?) {
        if (!visit.permitsCommit(currentVisit, removing = batch == null) || work?.isActive == true ||
            !allowed() || snapshot !== saved || batch !== review) return
        if (batch != null && batch.catalogue != latestCatalogue) return stale()
        val request = engine.captureSubtitleSelection() ?: return
        currentVisit = CaptionVisit(CaptionPage.SAVE)
        work = scope.launch {
            val job = currentCoroutineContext().job
            fun live() = job.isActive && retained() && engine.isSubtitlePreparationCurrent(request) &&
                (batch == null || batch.catalogue == latestCatalogue)
            val (success, latest) = withContext(Dispatchers.IO) {
                val done = when {
                    batch != null && snapshot != null -> data.save(batch, snapshot, ::live)
                    batch == null -> data.forget(snapshot, ::live)
                    else -> false
                }
                done to data.snapshot()
            }
            if (!retained()) return@launch
            saved = latest
            work = null
            review = null
            val old = playing
            if (old != null && old.key != latest?.active?.subtitleKey) {
                old.valid.set(false)
                old.job.cancel()
                if (viewer.retainedBy(TrackViewer.current(app))) retire(old.key)
                playing = null
            }
            message = when {
                !success -> R.string.season_caption_failed
                batch == null -> R.string.season_caption_removed
                else -> R.string.season_caption_saved
            }
            currentVisit = CaptionVisit(CaptionPage.MANAGE)
        }
    }
    val title = app.getString(R.string.season_caption_title, active.season)
    val summary = when {
        snapshot == null -> app.getString(R.string.season_caption_damaged)
        snapshot.count == 1 -> app.getString(R.string.season_caption_one)
        snapshot.count > 1 -> app.getString(R.string.season_caption_count, snapshot.count)
        else -> app.getString(R.string.season_caption_add)
    }
    if (visit.page != CaptionPage.CLOSED && retained()) {
        SeasonCaptionDialog(title, tv, accent, active, visit, review, snapshot, message,
            pick = if (choose != null && snapshot != null) ::pick else null, open = open,
            commit = ::commit, navigate = { next, index ->
                if (currentVisit === visit && allowed()) currentVisit = CaptionVisit(next, index)
            }, update = {
                if (currentVisit === visit && allowed()) {
                    review = it
                    currentVisit = CaptionVisit(CaptionPage.REVIEW)
                }
            }, close = { if (currentVisit === visit) close() })
    }
    return SeasonCaptionActions(active.season, active.number, snapshot?.active?.subtitleKey, summary, open) {
        if (currentVisit === visit && visit.page == CaptionPage.CLOSED && allowed() && work?.isActive != true) {
            message = null
            currentVisit = CaptionVisit(CaptionPage.MANAGE)
        }
    }
}

@Composable
private fun SeasonCaptionDialog(
    title: String, tv: Boolean, accent: Color, active: CaptionEpisode, visit: CaptionVisit,
    review: SeasonCaptionReview?, saved: SeasonCaptionStore.Snapshot?, message: Int?,
    pick: (() -> Unit)?, open: (() -> Unit)?, commit: (SeasonCaptionReview?) -> Unit,
    navigate: (CaptionPage, Int) -> Unit, update: (SeasonCaptionReview) -> Unit, close: () -> Unit,
) {
    val context = LocalContext.current
    val page = visit.page
    val index = visit.index
    fun text(id: Int, vararg args: Any) = context.getString(id, *args)
    fun back() = when (page) {
        CaptionPage.TRACK, CaptionPage.EPISODE -> navigate(CaptionPage.REVIEW, 0)
        CaptionPage.REMOVE -> navigate(CaptionPage.MANAGE, 0)
        CaptionPage.SAVE -> Unit
        else -> close()
    }
    val pageSize = 24
    var offset by remember(visit) {
        val selected = review?.rows?.getOrNull(index)?.episode ?: active
        val position = review?.catalogue?.indexOf(selected)?.coerceAtLeast(0) ?: 0
        mutableStateOf(position / pageSize * pageSize)
    }
    val rows = mutableListOf<SheetOption>()
    fun action(label: String, detail: String = "", enabled: Boolean = true, pickRow: () -> Unit) {
        rows.add(SheetOption(label, false, detail, enabled, dismissOnPick = false, onPick = pickRow))
    }
    fun info(label: String) {
        rows.add(SheetOption(label, false, enabled = false, isStatus = true))
    }
    fun episode(number: Int) = text(R.string.season_caption_episode, number)
    val heading = when (page) {
        CaptionPage.MANAGE -> {
            if (message != null) info(text(message))
            if (saved == null) info(text(R.string.season_caption_damaged))
            if (open != null) action(text(R.string.season_caption_use, active.number), pickRow = open)
            if (pick != null) action(text(R.string.season_caption_add), text(R.string.season_caption_formats), pickRow = pick)
            if (saved == null || saved.count > 0) {
                val count = saved?.let { if (it.count == 1) text(R.string.season_caption_one) else text(R.string.season_caption_count, it.count) }
                action(text(R.string.season_caption_remove), count.orEmpty()) {
                    navigate(CaptionPage.REMOVE, 0)
                }
            }
            title
        }
        CaptionPage.REMOVE -> {
            info(text(R.string.season_caption_remove_notice, active.season))
            action(text(android.R.string.cancel), pickRow = ::back)
            action(text(R.string.season_caption_remove)) { commit(null) }
            title
        }
        CaptionPage.READ -> text(R.string.season_caption_reading)
        CaptionPage.SAVE -> {
            info(text(R.string.season_caption_saving))
            title
        }
        CaptionPage.REVIEW -> {
            val draft = review ?: return
            val count = draft.rows.count { it.ready }
            info(text(R.string.season_caption_review_summary, count, draft.rows.size - count))
            draft.rows.forEachIndexed { i, row ->
                val doc = row.document
                val name = text(R.string.season_caption_file, i + 1, doc.name.ifBlank { text(R.string.season_caption_unnamed) })
                if (doc.failure != null) {
                    info(text(R.string.season_caption_refused, name, text(if (doc.failure == ViewerSubtitleFile.Failure.TOO_BIG)
                        R.string.season_caption_too_large else R.string.season_caption_invalid)))
                } else {
                    val detail = row.episode?.let {
                        if (saved?.contains(it) == true) text(R.string.season_caption_replace, it.number) else episode(it.number)
                    } ?: text(R.string.season_caption_skipped)
                    action(name, detail) { navigate(CaptionPage.EPISODE, i) }
                    if (doc.tracks.size > 1) action(text(R.string.season_caption_track, i + 1),
                        row.track?.let { doc.tracks[it].title } ?: text(R.string.subtitle_sami_choose_track)) {
                        navigate(CaptionPage.TRACK, i)
                    }
                }
            }
            action(text(R.string.season_caption_commit, count), text(R.string.season_caption_private),
                enabled = count > 0 && draft.rows.none { it.episode != null && it.track == null }) { commit(draft) }
            text(R.string.season_caption_review, active.season)
        }
        CaptionPage.EPISODE -> {
            val draft = review ?: return
            val row = draft.rows[index]
            action(text(R.string.season_caption_skip)) { update(draft.assign(index, null)) }
            val used = draft.rows.mapNotNull { it.episode }.toSet()
            val end = minOf(offset + pageSize, draft.catalogue.size)
            if (offset > 0) action(text(R.string.season_caption_previous)) { offset -= pageSize }
            draft.catalogue.subList(offset, end).forEach { item ->
                val taken = item in used && item != row.episode
                val detail = when {
                    taken -> text(R.string.season_caption_taken)
                    saved?.contains(item) == true -> text(R.string.season_caption_existing)
                    else -> ""
                }
                rows.add(SheetOption(episode(item.number), item == row.episode, detail, enabled = !taken,
                    isChoice = true, dismissOnPick = false, onPick = { update(draft.assign(index, item)) }))
            }
            if (end < draft.catalogue.size) action(text(R.string.season_caption_next)) { offset += pageSize }
            text(R.string.season_caption_assign, index + 1, offset + 1, end, draft.catalogue.size)
        }
        CaptionPage.TRACK -> {
            val draft = review ?: return
            val row = draft.rows[index]
            row.document.tracks.forEachIndexed { i, track ->
                rows.add(SheetOption(track.title, i == row.track, isChoice = true,
                    dismissOnPick = false, onPick = { update(draft.selectTrack(index, i)) }))
            }
            text(R.string.season_caption_track, index + 1)
        }
        CaptionPage.CLOSED -> return
    }
    if (page != CaptionPage.REMOVE && page != CaptionPage.SAVE) {
        action(text(if (page == CaptionPage.MANAGE) android.R.string.ok else android.R.string.cancel), pickRow = ::back)
    }
    SeasonCaptionSheet(heading, rows, tv, accent, ::back, owner = visit)
}
