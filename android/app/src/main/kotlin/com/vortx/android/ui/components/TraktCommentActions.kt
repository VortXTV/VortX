package com.vortx.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.key.*
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.BuildConfig
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.engine.VortxNativeSession
import com.vortx.android.integrations.TraktComment
import com.vortx.android.integrations.TraktCommentFailure
import com.vortx.android.integrations.TraktCommentPage
import com.vortx.android.integrations.TraktCommentReader
import com.vortx.android.integrations.TraktCommentResult
import com.vortx.android.integrations.TraktCommentSort
import com.vortx.android.integrations.TraktCommentTarget
import com.vortx.android.integrations.TraktCommentThrottle
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.profilepicker.isPickerRosterCurrent
import com.vortx.android.ui.profilepicker.rememberAdmittedPickerRoster
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvFilterChip
import com.vortx.android.ui.viewmodel.DetailViewModel
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import kotlinx.coroutines.delay

private val publicReader by lazy { TraktCommentReader(BuildConfig.TRAKT_CLIENT_ID.trim()) }

/** A title and an explicit episode have separate openers. No requests run while browsing Detail. */
@Composable
internal fun TraktCommentActions(viewModel: DetailViewModel, detail: MetaDetail, selectedEpisodeId: String?, tv: Boolean) {
    if (!TraktCommentReader.configured(BuildConfig.TRAKT_CLIENT_ID.trim())) return
    val title = remember(detail.type, detail.id) { TraktCommentTarget.title(detail.type, detail.id) } ?: return
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return
    val profiles = ProfileStore.sharedOrNull() ?: return
    val manager = app.syncManager ?: return
    val ui by manager.sessionUiState.collectAsStateWithLifecycle()
    manager.pickerAccountRevision.collectAsStateWithLifecycle().value
    val roster = rememberAdmittedPickerRoster(app, profiles, manager, ui) ?: return
    val session = roster.mount as? VortxNativeSession ?: return
    val viewer = session.addonViewer.collectAsStateWithLifecycle().value
    val access = profiles.preparedPlaybackChanges.collectAsStateWithLifecycle().value
    fun current() = profiles.preparedPlaybackAccess === access && session.addonViewer.value === viewer &&
        profiles.isUnrestrictedAdult(roster) && app.isPickerRosterCurrent(manager, roster) &&
        viewModel.canReadTraktComments(detail, selectedEpisodeId)
    if (!current()) return
    val episode = remember(title, detail.videos, detail.hasEpisodeChoices, selectedEpisodeId) {
        if (detail.hasEpisodeChoices) null else title.episode(detail.videos, selectedEpisodeId)
    }
    key(viewModel, roster, access, viewer, title, selectedEpisodeId, episode) {
        val label = stringResource(if (detail.type == MediaType.SERIES) R.string.trakt_comments_show else R.string.trakt_comments_open)
        CommentOpener(title, label, tv, ::current)
        if (episode != null) {
            CommentOpener(episode, stringResource(R.string.trakt_comments_episode, episode.season!!, episode.number!!), tv, ::current)
        }
    }
}

@Composable
private fun CommentOpener(target: TraktCommentTarget, label: String, tv: Boolean, current: () -> Boolean) {
    val trigger = remember { FocusRequester() }
    val input = LocalInputModeManager.current
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    var open by remember { mutableStateOf(false) }
    var restore by remember { mutableStateOf(false) }
    fun admitted() = lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED) && current()
    CommentChip(label, tv, Modifier.focusRequester(trigger), dialog = false) {
        if (!open && admitted()) open = true
    }
    LaunchedEffect(restore) {
        if (!restore) return@LaunchedEffect
        withFrameNanos { }
        if (!open && admitted()) runCatching { trigger.requestFocus() }
        restore = false
    }
    if (open) {
        LifecycleEventEffect(Lifecycle.Event.ON_STOP) { open = false }
        CommentDialog(target, label, tv, current = { open && admitted() }) {
            open = false
            restore = tv || input.inputMode == InputMode.Keyboard
        }
    }
}

private class PageRequest(val sort: TraktCommentSort = TraktCommentSort.LIKES, val page: Int = 1)

@Composable
private fun CommentDialog(target: TraktCommentTarget, label: String, tv: Boolean, current: () -> Boolean, close: () -> Unit) {
    var selected by remember { mutableStateOf(PageRequest()) }
    Dialog(
        onDismissRequest = close,
        properties = DialogProperties(usePlatformDefaultWidth = false, securePolicy = SecureFlagPolicy.SecureOn),
    ) {
        val colors = VortXTheme.colors
        val back = remember { FocusRequester() }
        Column(
            Modifier.windowInsetsPadding(WindowInsets.safeDrawing).padding(12.dp)
                .widthIn(max = 760.dp).fillMaxWidth().heightIn(max = 680.dp)
                .background(colors.surface1, VortXShapes.card).padding(16.dp)
                .onPreviewKeyEvent {
                    if (it.type != KeyEventType.KeyDown || it.key != Key.Escape) false
                    else { close(); true }
                },
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(label, Modifier.weight(1f).semantics { heading() }, style = VortXTheme.type.sectionTitle, color = colors.textPrimary)
                CommentChip(stringResource(R.string.trakt_comments_close), tv, Modifier.focusRequester(back), click = close)
            }
            // Replacing this subtree cancels the previous Call and drops all revealed bodies and scroll positions.
            val request = selected
            key(request) {
                val input = LocalInputModeManager.current
                LaunchedEffect(Unit) {
                    if (tv || input.inputMode == InputMode.Keyboard) {
                        withFrameNanos { }
                        back.requestFocus()
                    }
                }
                CommentPage(
                    target, request, tv, Modifier.weight(1f, fill = false),
                    current = { selected === request && current() },
                    retire = { if (selected === request) close() },
                    change = { if (selected === request && current()) selected = it },
                )
            }
        }
    }
}

@Composable
private fun CommentPage(
    target: TraktCommentTarget, request: PageRequest, tv: Boolean, modifier: Modifier,
    current: () -> Boolean, retire: () -> Unit, change: (PageRequest) -> Unit,
) {
    val colors = VortXTheme.colors
    var result by remember { mutableStateOf<TraktCommentResult?>(null) }
    LaunchedEffect(Unit) {
        if (!current()) return@LaunchedEffect retire()
        val reply = publicReader.read(target, request.sort, request.page, current)
        if (reply == null || !current()) return@LaunchedEffect retire()
        result = reply
        if (reply is TraktCommentThrottle) {
            delay(reply.seconds * 1000L)
            if (current()) result = TraktCommentFailure
        }
    }
    Column(
        modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(6.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Text(stringResource(R.string.trakt_comments_scope), style = VortXTheme.type.body, color = colors.textSecondary)
        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            for (sort in TraktCommentSort.entries) {
                val label = stringResource(when (sort) {
                    TraktCommentSort.LIKES -> R.string.trakt_comments_popular
                    TraktCommentSort.NEWEST -> R.string.trakt_comments_newest
                    TraktCommentSort.OLDEST -> R.string.trakt_comments_oldest
                })
                CommentChip(label, tv, selected = request.sort == sort) {
                    if (sort != request.sort) change(PageRequest(sort))
                }
            }
        }
        val answer = result
        val message = when (answer) {
            null -> stringResource(R.string.trakt_comments_loading)
            TraktCommentFailure -> stringResource(R.string.trakt_comments_failed)
            is TraktCommentThrottle -> stringResource(R.string.trakt_comments_throttled, answer.seconds)
            is TraktCommentPage -> if (answer.comments.isEmpty()) stringResource(R.string.trakt_comments_empty)
                else stringResource(R.string.trakt_comments_page, request.page)
        }
        Text(message, Modifier.semantics { liveRegion = LiveRegionMode.Polite }, style = VortXTheme.type.cardTitle, color = colors.textPrimary)
        if (answer == TraktCommentFailure) {
            CommentChip(stringResource(R.string.trakt_comments_retry), tv) { change(PageRequest(request.sort, request.page)) }
        }
        if (answer is TraktCommentPage) {
            for (comment in answer.comments) key(comment.id) { CommentCard(comment, tv, current) }
        }
        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            if (request.page > 1) CommentChip(stringResource(R.string.trakt_comments_previous), tv) {
                change(PageRequest(request.sort, request.page - 1))
            }
            if (answer is TraktCommentPage && answer.more) CommentChip(stringResource(R.string.trakt_comments_next), tv) {
                change(PageRequest(request.sort, request.page + 1))
            }
        }
    }
}

@Composable
private fun CommentCard(comment: TraktComment, tv: Boolean, current: () -> Boolean) {
    val colors = VortXTheme.colors
    val author = comment.author ?: stringResource(R.string.trakt_comments_author)
    val type = stringResource(if (comment.review) R.string.trakt_comments_review else R.string.trakt_comments_comment)
    val date = comment.created?.format(DateTimeFormatter.ofLocalizedDate(FormatStyle.MEDIUM))
    val likes = comment.likes?.takeIf { it <= Int.MAX_VALUE }?.toInt()?.let {
        pluralStringResource(R.plurals.trakt_comments_likes, it, it)
    }
    var revealed by remember { mutableStateOf(false) }
    Column(
        Modifier.fillMaxWidth().background(colors.surface2, VortXShapes.card).padding(14.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Text(author, Modifier.semantics { heading() }, style = VortXTheme.type.cardTitle, color = colors.textPrimary)
        Text(listOfNotNull(type, date, likes).joinToString(" · "), style = VortXTheme.type.label, color = colors.textSecondary)
        val label = stringResource(when {
            revealed -> R.string.trakt_comments_hide
            comment.spoiler -> R.string.trakt_comments_spoiler
            comment.review -> R.string.trakt_comments_read_review
            else -> R.string.trakt_comments_reveal
        })
        val spoken = stringResource(R.string.trakt_comments_action_by, label, author)
        CommentChip(label, tv, Modifier.semantics { contentDescription = spoken }, selected = revealed) {
            if (current()) revealed = !revealed
        }
        // Plain Text only. Markdown, remote images, HTML and links never create active content.
        comment.body(revealed)?.let { text ->
            val scroll = rememberScrollState()
            Text(
                text, Modifier.fillMaxWidth().heightIn(max = 240.dp).chartFocus().onPreviewKeyEvent { event ->
                    if (event.type != KeyEventType.KeyDown) return@onPreviewKeyEvent false
                    val direction = when (event.key) {
                        Key.DirectionUp, Key.PageUp -> -1
                        Key.DirectionDown, Key.PageDown -> 1
                        else -> return@onPreviewKeyEvent false
                    }
                    // Let focus leave the body at either boundary, even on a remote with only a D-pad.
                    scroll.dispatchRawDelta(direction * scroll.viewportSize * 0.65f) != 0f
                }.focusable().verticalScroll(scroll).padding(6.dp),
                style = VortXTheme.type.body, color = colors.textPrimary,
            )
        }
    }
}

@Composable
private fun CommentChip(
    label: String, tv: Boolean, modifier: Modifier = Modifier, selected: Boolean = false,
    dialog: Boolean = true, click: () -> Unit,
) {
    if (tv) TvFilterChip(label, selected, click, modifier, dialog = dialog)
    else Chip(label, selected, click, modifier.heightIn(min = 48.dp).chartFocus(), dialog = dialog)
}
