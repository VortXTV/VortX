package com.vortx.android.ui.components

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.focusable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusDirection
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.iptv.LiveTVPreferences
import com.vortx.android.iptv.LiveViewModel
import com.vortx.android.iptv.LiveVodPage
import com.vortx.android.iptv.LiveVodProvider
import com.vortx.android.iptv.LiveVodTitle
import com.vortx.android.iptv.validOnDemandLabel
import com.vortx.android.ui.displayLabel
import com.vortx.android.iptv.vodYear
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.UiState
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvDimens
import java.text.DateFormat
import java.util.Date
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

@Composable
internal fun LiveShelf(
    title: Int, tv: Boolean, modifier: Modifier, position: Any?, status: Int?, back: () -> Unit,
    content: @Composable ColumnScope.() -> Unit,
) {
    val first = remember { FocusRequester() }
    LaunchedEffect(position) { if (tv) first.requestFocus() }
    BackHandler(onBack = back)
    Column(modifier.fillMaxSize().background(VortXTheme.colors.canvas).imePadding()
        .padding(horizontal = if (tv) TvDimens.edge else VortXTheme.spacing.edge, vertical = 10.dp),
        verticalArrangement = Arrangement.spacedBy(10.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            EditAction(tv, stringResource(R.string.live_vod_back), Modifier.focusRequester(first), click = back)
            Text(stringResource(title), style = VortXTheme.type.sectionTitle, modifier = Modifier.semantics { heading() })
        }
        if (status != null) Text(stringResource(status), style = VortXTheme.type.body,
            modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
        content()
    }
}

@Composable
internal fun LiveShelfCard(title: String, detail: String, open: (() -> Unit)? = null) {
    var focused by remember { mutableStateOf(false) }
    val colors = VortXTheme.colors
    val shape = VortXShapes.card
    Column(Modifier.fillMaxWidth().clip(shape).background(colors.surface1)
        .border(if (focused) 3.dp else 1.dp, if (focused) colors.textPrimary else colors.surface3, shape)
        .semantics(mergeDescendants = true) {}.onFocusChanged { focused = it.isFocused }
        .then(if (open == null) Modifier.focusable() else Modifier.clickable(role = Role.Button, onClick = open))
        .heightIn(min = 64.dp).padding(14.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Text(title, style = VortXTheme.type.cardTitle)
        Text(detail, style = VortXTheme.type.label.copy(color = colors.textSecondary))
    }
}

@Composable
private fun playlistName(provider: LiveVodProvider): String {
    val label = stringResource(R.string.live_vod_provider, provider.number)
    return provider.name?.let { "$label · ${it.displayLabel()}" } ?: label
}

@Composable
private fun PlaylistReport(provider: LiveVodProvider) {
    val report = provider.report ?: return
    val lines = mutableListOf<String>()
    report.status?.let { status ->
        lines.add(stringResource(when (status) {
            "active" -> R.string.live_vod_active_status
            "trial" -> R.string.live_vod_trial_status
            "expired" -> R.string.live_vod_expired_status
            "disabled" -> R.string.live_vod_disabled_status
            "inactive" -> R.string.live_vod_inactive_status
            "suspended" -> R.string.live_vod_suspended_status
            else -> R.string.live_vod_banned_status
        }))
    }
    if (report.formats.isNotEmpty()) lines.add(stringResource(R.string.live_vod_formats, report.formats.joinToString()))
    report.active?.let { lines.add(stringResource(R.string.live_vod_active, it)) }
    report.maximum?.let { lines.add(stringResource(R.string.live_vod_maximum, it)) }
    report.reserved?.let { lines.add(stringResource(R.string.live_vod_reserved, it)) }
    report.expiryMillis?.let {
        val date = DateFormat.getDateTimeInstance(DateFormat.MEDIUM, DateFormat.SHORT).format(Date(it))
        lines.add(stringResource(R.string.live_vod_expiry, date))
    }
    LiveShelfCard(playlistName(provider), lines.joinToString("\n"))
}

@Composable
private fun titleCaption(title: LiveVodTitle): String {
    val first = title.offers.first()
    val type = stringResource(if (first.item.type == MediaType.MOVIE) R.string.live_vod_film else R.string.live_vod_show)
    val sources = if (title.offers.size == 1) playlistName(first.provider)
        else stringResource(R.string.live_vod_choices, title.offers.size)
    return listOfNotNull(type, first.item.vodYear(), sources).joinToString(" · ")
}

/** Neither scrolling nor focusing a title contacts a provider. The exact source chosen here opens
 * the existing owner-bound detail screen, including for series with an episode picker. */
@Composable
internal fun LiveOnDemandBrowser(
    vm: LiveViewModel, rows: UiState.Success<List<Catalog>>, live: LiveTVPreferences, expected: LiveTVPreferences.State,
    owner: ContinueWatchingOwner, access: () -> Boolean, allowed: () -> Boolean, tv: Boolean, modifier: Modifier,
    open: (MetaItem, String) -> Unit, close: () -> Unit,
) {
    val feed by vm.onDemandFeed.collectAsStateWithLifecycle()
    val scope = rememberCoroutineScope()
    var retry by remember { mutableStateOf(0) }
    var page by remember(feed, retry) { mutableStateOf<LiveVodPage?>(null) }
    var splits by remember(feed, retry) { mutableStateOf(emptySet<String>()) }
    var selected by remember(feed, retry) { mutableStateOf<LiveVodTitle?>(null) }
    var reports by remember(feed, retry) { mutableStateOf(false) }
    var preview by remember(feed, retry) { mutableStateOf(false) }
    var busy by remember(feed, retry) { mutableStateOf(true) }
    var error by remember(feed, retry) { mutableStateOf(false) }
    var query by remember { mutableStateOf("") }
    var type by remember { mutableStateOf<MediaType?>(null) }
    val scroll = rememberLazyListState()
    val boardCurrent = LocalLiveBoardCurrent.current
    fun current() = boardCurrent() && access() && allowed() && live.layoutCurrent(expected, owner)
    LaunchedEffect(query, type) { scroll.scrollToItem(0) }
    LaunchedEffect(feed, retry) {
        val result = try {
            withContext(Dispatchers.Default) {
                if (!current()) return@withContext null
                val snapshot = vm.onDemandPage(rows, owner, access) ?: return@withContext null
                val old = live.vodSplits(expected, owner) { isActive && current() } ?: return@withContext null
                (snapshot to old).takeIf { snapshot.current() && current() }
            }
        } catch (cancel: CancellationException) { throw cancel } catch (_: Exception) { null }
        if (result != null && current()) {
            page = result.first
            splits = result.second
        } else error = true
        busy = false
    }
    val source = page
    val choice = selected
    val valid = current() && (source == null || source.current())
    val status = when {
        !valid || error -> R.string.live_vod_error
        busy -> R.string.live_vod_loading
        else -> null
    }
    fun back() {
        when {
            preview -> preview = false
            choice != null -> selected = null
            reports -> reports = false
            else -> close()
        }
    }
    LiveShelf(if (reports) R.string.live_vod_reports else R.string.live_vod_title,
        tv, modifier, Triple(choice, preview, reports), status, ::back) {
        if (error || !valid) {
            EditAction(tv, stringResource(R.string.live_vod_retry)) { if (current()) retry++ else close() }
            return@LiveShelf
        }
        if (source == null) return@LiveShelf
        fun usable() = !busy && current() && source.current()
        val index = source.index
        val listedReports = remember(index) { index.providers.filter { it.report != null } }
        if (reports) {
            LazyColumn(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                item { Text(stringResource(R.string.live_vod_report_hint), style = VortXTheme.type.body) }
                items(listedReports, key = { it.number }) { PlaylistReport(it) }
            }
        } else if (choice != null) {
            val association = choice.association
            val alternatives = remember(index, choice, preview) {
                if (preview && association != null) index.titles().single { it.association == association }.offers
                else choice.offers
            }
            key(preview) {
                LazyColumn(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    item {
                        Text(stringResource(when {
                            !preview -> R.string.live_vod_choose
                            choice.separated -> R.string.live_vod_join_review
                            else -> R.string.live_vod_split_review
                        }), style = VortXTheme.type.body)
                    }
                    items(alternatives, key = { it.key }) { offer ->
                        val action: (() -> Unit)? = if (preview) null else {
                            { if (usable()) open(offer.item, offer.key) else error = true }
                        }
                        LiveShelfCard(offer.item.name.displayLabel(), playlistName(offer.provider), action)
                    }
                    if (association != null) item {
                        val label = when {
                            preview && choice.separated -> R.string.live_vod_join_confirm
                            preview -> R.string.live_vod_split_confirm
                            choice.separated -> R.string.live_vod_join
                            else -> R.string.live_vod_split
                        }
                        EditAction(tv, stringResource(label), enabled = !busy) {
                            if (!usable()) return@EditAction
                            if (!preview) { preview = true; return@EditAction }
                            val next = if (choice.separated) splits - association else splits + association
                            busy = true
                            scope.launch {
                                val ok = withContext(Dispatchers.IO) {
                                    live.saveVodSplits(expected, owner, splits, next) {
                                        isActive && current() && source.current()
                                    }
                                }
                                if (ok && current()) {
                                    splits = next
                                    preview = false
                                    selected = null
                                } else error = true
                                busy = false
                            }
                        }
                    }
                }
            }
        } else {
            val keyboard = LocalSoftwareKeyboardController.current
            val focus = LocalFocusManager.current
            val titles = remember(index, query, type, splits) { index.titles(splits, query, type) }
            LazyColumn(state = scroll, contentPadding = PaddingValues(bottom = 24.dp),
                verticalArrangement = Arrangement.spacedBy(10.dp)) {
                item {
                    Text(stringResource(R.string.live_vod_hint), style = VortXTheme.type.body)
                    Row(Modifier.horizontalScroll(rememberScrollState()).padding(vertical = 6.dp),
                        horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        EditAction(tv, stringResource(R.string.live_vod_all), selected = type == null) { type = null }
                        EditAction(tv, stringResource(R.string.live_vod_movies), selected = type == MediaType.MOVIE) { type = MediaType.MOVIE }
                        EditAction(tv, stringResource(R.string.live_vod_series), selected = type == MediaType.SERIES) { type = MediaType.SERIES }
                        if (listedReports.isNotEmpty()) EditAction(tv, stringResource(R.string.live_vod_reports)) {
                            if (usable()) reports = true
                        }
                    }
                    OutlinedTextField(query, { query = it.take(120) }, singleLine = true, modifier = Modifier.fillMaxWidth(),
                        label = { Text(stringResource(R.string.live_vod_find)) },
                        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
                        keyboardActions = KeyboardActions(onSearch = { keyboard?.hide(); focus.moveFocus(FocusDirection.Down) }))
                }
                if (titles.isEmpty()) item {
                    Text(stringResource(if (query.isBlank() && type == null) R.string.live_vod_empty else R.string.live_layout_empty),
                        style = VortXTheme.type.body)
                }
                items(titles, key = { it.key }) { title ->
                    LiveShelfCard(title.offers.first().item.name.displayLabel(), titleCaption(title)) {
                        if (!usable()) return@LiveShelfCard
                        keyboard?.hide()
                        if (title.association == null) {
                            val offer = title.offers.single()
                            open(offer.item, offer.key)
                        } else selected = title
                    }
                }
                items(index.more.filter { type == null || it.type == type?.id }) { row ->
                    val label = row.title.takeIf { validOnDemandLabel(it) }?.displayLabel()
                        ?: stringResource(if (row.type == "movie") R.string.live_vod_movies else R.string.live_vod_series)
                    val origin = index.providerFor(row) ?: return@items
                    EditAction(tv, stringResource(R.string.live_vod_more, playlistName(origin), label), enabled = !busy) {
                        if (!usable()) return@EditAction
                        busy = true
                        scope.launch {
                            val ok = try { vm.moreOnDemand(source, row) }
                            catch (cancel: CancellationException) { throw cancel } catch (_: Exception) { false }
                            if (!ok && current()) error = true
                            busy = false
                        }
                    }
                }
            }
        }
    }
}
