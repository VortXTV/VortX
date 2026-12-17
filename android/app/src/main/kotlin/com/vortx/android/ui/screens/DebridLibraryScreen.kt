package com.vortx.android.ui.screens

import android.text.format.DateUtils
import android.text.format.Formatter
import androidx.compose.foundation.clickable
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.foundation.focusGroup
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.focusProperties
import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.draw.scale
import androidx.compose.runtime.remember
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import com.vortx.android.R
import com.vortx.android.debrid.DebridCoordinator
import com.vortx.android.debrid.DebridKeys
import com.vortx.android.debrid.DebridResolver
import com.vortx.android.debrid.DebridResolver.CloudIssue
import com.vortx.android.debrid.DebridResolver.CloudPage
import com.vortx.android.debrid.DebridResolver.CloudStep
import com.vortx.android.debrid.DebridService
import com.vortx.android.model.Playable
import com.vortx.android.ui.components.SurfaceCard
import com.vortx.android.ui.theme.NavigationBackIcon
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch

/// Debrid Cloud opens from Search on phones and TV. Navigation never resolves a playable link.
@OptIn(ExperimentalMaterial3Api::class, ExperimentalComposeUiApi::class)
@Composable
fun DebridLibraryScreen(
    keys: DebridKeys,
    onPlay: (Playable) -> Unit,
    onBack: () -> Unit,
    modifier: Modifier = Modifier,
    initialFocusRequester: FocusRequester? = null,
    tvMode: Boolean = false,
) {
    val revision by DebridKeys.credentialRevision.collectAsState()
    // Replacing this scope cancels every outstanding listing and play when the account changes.
    key(keys, revision) {
        LibraryContent(keys, onPlay, onBack, modifier, initialFocusRequester, tvMode)
    }
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalComposeUiApi::class)
@Composable
private fun LibraryContent(
    keys: DebridKeys,
    onPlay: (Playable) -> Unit,
    onBack: () -> Unit,
    modifier: Modifier,
    initialFocusRequester: FocusRequester?,
    tvMode: Boolean,
) {
    val context = LocalContext.current
    val coordinator = remember(keys) { DebridCoordinator(DebridResolver(keys), keys) }
    val scope = rememberCoroutineScope()
    val owner = remember(keys) { keys.ownerToken() }
    val hasAnyKey = remember(keys) { keys.hasAnyKey() }
    var phase by remember { mutableStateOf(LibraryPhase.IDLE) }
    val sections = remember { mutableStateMapOf<DebridService, CloudPage>() }
    val browsing = remember { mutableStateMapOf<DebridService, CloudStep>() }
    val listState = rememberLazyListState()
    val target = remember { FocusRequester() }
    var pending by remember { mutableStateOf<String?>(null) }

    @Composable
    fun focusFor(row: String): Modifier {
        if (!tvMode || row != pending) return Modifier
        LaunchedEffect(row) {
            target.requestFocus()
            pending = null
        }
        return Modifier.focusRequester(target)
    }
    var resolvingId by remember { mutableStateOf<String?>(null) }
    var resolveError by remember { mutableStateOf<String?>(null) }

    suspend fun reload() {
        if (!hasAnyKey || phase == LibraryPhase.LOADING || resolvingId != null || browsing.isNotEmpty()) return
        phase = LibraryPhase.LOADING
        sections.clear()
        resolveError = null
        val library = coordinator.cloudLibrary(owner)
        currentCoroutineContext().ensureActive()
        sections.putAll(library)
        phase = LibraryPhase.LOADED
    }

    LaunchedEffect(owner) { reload() }

    fun visible(page: CloudPage) = sections[page.service] === page && keys.isCurrent(page.owner) &&
        keys.currentCredentialRevision() == page.revision

    fun browse(page: CloudPage, step: CloudStep, stillFocused: () -> Boolean) {
        if (resolvingId != null || browsing[page.service] != null || !visible(page)) return
        browsing[page.service] = step
        resolveError = null
        scope.launch {
            try {
                val result = coordinator.browseCloud(page, step)
                currentCoroutineContext().ensureActive()
                if (result == null || !visible(page)) return@launch
                sections[page.service] = result
                if (tvMode && stillFocused()) {
                    val landing = result.landingAfter(page, step)
                    if (landing != null) {
                        val before = DebridService.entries.takeWhile { it != page.service }.sumOf { sections[it]?.rowCount ?: 0 }
                        val header = before + if (resolveError == null) 1 else 2
                        pending = landing.first
                        // Compose the destination before asking the remote to focus it.
                        listState.requestScrollToItem(header + landing.second - 1)
                    } else {
                        initialFocusRequester?.requestFocus()
                    }
                }
            } finally {
                browsing.remove(page.service)
            }
        }
    }

    fun play(page: CloudPage, item: DebridResolver.DebridLibraryItem) {
        if (resolvingId != null || browsing[page.service] != null || !visible(page)) return
        resolvingId = item.id
        resolveError = null
        scope.launch {
            try {
                val url = coordinator.resolveLibraryItem(item, page.owner)
                currentCoroutineContext().ensureActive()
                if (visible(page)) onPlay(Playable(url = url, title = item.name, viaStreamingServer = false, isTorrent = false))
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                if (visible(page)) resolveError = context.getString(R.string.debrid_cloud_play_error, item.name)
            } finally {
                resolvingId = null
            }
        }
    }

    Scaffold(
        modifier = if (tvMode) {
            modifier.focusGroup().focusProperties { exit = { FocusRequester.Cancel } }
        } else {
            modifier
        },
        topBar = {
            TopAppBar(
                title = { Text(stringResource(R.string.debrid_cloud_title), style = VortXTheme.type.cardTitle) },
                navigationIcon = {
                    IconButton(
                        onClick = onBack,
                        modifier = if (initialFocusRequester != null) {
                            Modifier.focusRequester(initialFocusRequester)
                        } else {
                            Modifier
                        },
                    ) {
                        NavigationBackIcon(contentDescription = stringResource(R.string.debrid_cloud_back))
                    }
                },
                actions = {
                    IconButton(
                        onClick = { scope.launch { reload() } },
                        enabled = phase != LibraryPhase.LOADING && hasAnyKey && resolvingId == null && browsing.isEmpty(),
                    ) {
                        Icon(Icons.Filled.Refresh, contentDescription = stringResource(R.string.debrid_cloud_refresh))
                    }
                },
            )
        },
    ) { padding ->
        LazyColumn(
            state = listState,
            modifier = Modifier
                .fillMaxSize()
                .padding(padding)
                .padding(horizontal = VortXTheme.spacing.edge),
            contentPadding = PaddingValues(vertical = VortXTheme.spacing.edge),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
        ) {
            item {
                Text(
                    stringResource(R.string.debrid_cloud_help),
                    style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary),
                )
            }
            when {
                !hasAnyKey -> item {
                    Placeholder(
                        title = stringResource(R.string.debrid_cloud_no_service),
                        message = stringResource(R.string.debrid_cloud_connect),
                    )
                }
                phase != LibraryPhase.LOADED -> item { LoadingState() }
                sections.isEmpty() -> item {
                    Placeholder(
                        title = stringResource(R.string.debrid_cloud_empty),
                        message = stringResource(R.string.debrid_cloud_empty_help),
                    )
                }
                else -> {
                    resolveError?.let { item { InlineNotice(it) } }
                    DebridService.entries.forEach { service ->
                        val page = sections[service] ?: return@forEach
                        val loading = browsing[service]
                        val busy = resolvingId != null || loading != null
                        item(key = "header:${service.id}") { ProviderHeader(page) }
                        page.path.lastOrNull()?.let { current ->
                            item(key = "parent:${service.id}") {
                                BrowseRow(
                                    stringResource(R.string.debrid_cloud_parent, current.name), VortXIcons.chevronLeft,
                                    busy, tvMode, focusFor("parent:${service.id}"), loading == CloudStep.Parent,
                                ) {
                                    browse(page, CloudStep.Parent, it)
                                }
                            }
                        }
                        items(page.folders, key = { "folder:${service.id}:${it.id}" }) { folder ->
                            val enter = CloudStep.Enter(folder)
                            BrowseRow(
                                folder.name, VortXIcons.chevronRight, busy, tvMode,
                                focusFor("folder:${service.id}:${folder.id}"), loading == enter,
                            ) {
                                browse(page, enter, it)
                            }
                        }
                        items(page.items, key = { it.id }) { file ->
                            LibraryRow(file, resolvingId, busy, { play(page, it) }, tvMode, focusFor(file.id))
                        }
                        item(key = "footer:${service.id}") {
                            when {
                                page.issue != null -> {
                                    InlineNotice(when (page.issue) {
                                        CloudIssue.INTERRUPTED -> stringResource(R.string.debrid_cloud_interrupted)
                                        CloudIssue.SIGN_IN -> stringResource(R.string.debrid_cloud_sign_in)
                                        CloudIssue.INCOMPLETE -> stringResource(R.string.debrid_cloud_incomplete)
                                    })
                                    page.retry?.let { step ->
                                        BrowseRow(
                                            stringResource(R.string.debrid_cloud_retry), VortXIcons.refresh,
                                            busy, tvMode, focusFor("footer:${service.id}"), loading == step,
                                        ) { browse(page, step, it) }
                                    }
                                }
                                page.more -> BrowseRow(
                                    stringResource(R.string.debrid_cloud_more), VortXIcons.chevronDown,
                                    busy, tvMode, focusFor("footer:${service.id}"), loading == CloudStep.More,
                                ) { browse(page, CloudStep.More, it) }
                                page.items.isEmpty() && page.folders.isEmpty() ->
                                    Text(stringResource(R.string.debrid_cloud_no_files), color = VortXTheme.colors.textSecondary)
                            }
                        }
                    }
                }
            }
        }
    }
}

/** Relative to this provider's heading. The footer is one lazy item even when it has no action. */
private val CloudPage.fileStart: Int get() = 1 + (if (path.isEmpty()) 0 else 1) + folders.size
private val CloudPage.rowCount: Int get() = fileStart + items.size + 1

internal fun CloudPage.landingAfter(old: CloudPage, step: CloudStep): Pair<String, Int>? {
    val footer = "footer:${service.id}" to (rowCount - 1)
    if (retry != null) return footer
    if (step == CloudStep.More) {
        items.getOrNull(old.items.size)?.let { return it.id to (fileStart + old.items.size) }
        if (more) return footer
        return items.lastOrNull()?.let { it.id to (fileStart + items.lastIndex) }
    }
    if (folders.isNotEmpty()) {
        val previous = if (step == CloudStep.Parent) old.path.lastOrNull()?.id else null
        val index = folders.indexOfFirst { it.id == previous }.coerceAtLeast(0)
        return "folder:${service.id}:${folders[index].id}" to (fileStart - folders.size + index)
    }
    items.firstOrNull()?.let { return it.id to fileStart }
    if (path.isNotEmpty()) return "parent:${service.id}" to 1
    return footer.takeIf { more }
}

private enum class LibraryPhase { IDLE, LOADING, LOADED }

@Composable
private fun ProviderHeader(section: CloudPage) {
    val colors = VortXTheme.colors
    Row(
        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
        verticalAlignment = Alignment.CenterVertically,
        modifier = Modifier.padding(start = VortXTheme.spacing.xs),
    ) {
        Text(section.service.displayName.uppercase(), style = VortXTheme.type.eyebrow.copy(color = colors.textTertiary))
        Text("${section.items.size}", style = VortXTheme.type.eyebrow.copy(color = colors.textTertiary))
    }
}

@Composable
private fun BrowseRow(
    title: String, icon: ImageVector, busy: Boolean, tvMode: Boolean,
    modifier: Modifier, loading: Boolean, onClick: (() -> Boolean) -> Unit,
) {
    val colors = VortXTheme.colors
    SurfaceCard(modifier = modifier.cloudAction(busy, tvMode, onClick)) {
        Row(
            modifier = Modifier.fillMaxWidth().padding(VortXTheme.spacing.md),
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            if (loading) {
                CircularProgressIndicator(modifier = Modifier.size(24.dp), color = colors.accent)
            } else {
                Icon(icon, contentDescription = null, tint = colors.accent)
            }
            Text(title, color = colors.textPrimary, maxLines = 2)
        }
    }
}

@Composable
private fun Modifier.cloudAction(busy: Boolean, tvMode: Boolean, onClick: (() -> Boolean) -> Unit): Modifier {
    val colors = VortXTheme.colors
    var focused by remember { mutableStateOf(false) }
    return fillMaxWidth()
        .onFocusChanged { focused = it.isFocused }
        .scale(if (tvMode && focused) 1.03f else 1f)
        .then(if (tvMode && focused) Modifier.border(BorderStroke(2.dp, colors.accentBright), VortXShapes.control) else Modifier)
        // Keep the focus node mounted while a request runs. Repeated presses cannot start a second read.
        .clickable(enabled = tvMode || !busy) { if (!busy) onClick { focused } }
}

@Composable
private fun LibraryRow(
    item: DebridResolver.DebridLibraryItem,
    resolvingId: String?,
    busy: Boolean,
    onPlay: (DebridResolver.DebridLibraryItem) -> Unit,
    tvMode: Boolean,
    modifier: Modifier,
) {
    val colors = VortXTheme.colors
    val context = LocalContext.current
    val meta = metaLine(context, item)
    SurfaceCard(modifier = modifier.cloudAction(busy, tvMode) { onPlay(item) }) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(VortXTheme.spacing.md),
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Box(modifier = Modifier.size(28.dp), contentAlignment = Alignment.Center) {
                if (resolvingId == item.id) {
                    CircularProgressIndicator(modifier = Modifier.size(20.dp), color = colors.accent)
                } else {
                    Icon(VortXIcons.playFill, contentDescription = null, tint = colors.accent)
                }
            }
            Column(modifier = Modifier.fillMaxWidth()) {
                Text(
                    item.name,
                    style = VortXTheme.type.body.copy(color = colors.textPrimary),
                    maxLines = 2,
                )
                if (meta != null) {
                    Text(meta, style = VortXTheme.type.label.copy(color = colors.textTertiary))
                }
            }
        }
    }
}

@Composable
private fun LoadingState() {
    val colors = VortXTheme.colors
    Row(
        modifier = Modifier.padding(vertical = VortXTheme.spacing.lg),
        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        CircularProgressIndicator(modifier = Modifier.size(20.dp), color = colors.accent)
        Text(
            stringResource(R.string.debrid_cloud_loading),
            style = VortXTheme.type.body.copy(color = colors.textSecondary),
        )
    }
}

@Composable
private fun Placeholder(title: String, message: String) {
    val colors = VortXTheme.colors
    SurfaceCard(modifier = Modifier.fillMaxWidth()) {
        Column(
            modifier = Modifier.padding(VortXTheme.spacing.lg),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
        ) {
            Text(title, style = VortXTheme.type.cardTitle.copy(color = colors.textPrimary))
            Text(message, style = VortXTheme.type.body.copy(color = colors.textSecondary))
        }
    }
}

@Composable
private fun InlineNotice(text: String) {
    val colors = VortXTheme.colors
    SurfaceCard(modifier = Modifier.fillMaxWidth()) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(VortXTheme.spacing.md),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(text, style = VortXTheme.type.label.copy(color = colors.textSecondary))
            Spacer(modifier = Modifier.width(VortXTheme.spacing.sm))
        }
    }
}

/// The row's secondary line: file size then relative added-time, both omitted when the provider gave neither.
/// Mirrors Apple's `metaLine`.
private fun metaLine(context: android.content.Context, item: DebridResolver.DebridLibraryItem): String? {
    val parts = mutableListOf<String>()
    if (item.size > 0) parts.add(Formatter.formatShortFileSize(context, item.size))
    item.addedEpochMillis?.let { millis ->
        parts.add(
            DateUtils.getRelativeTimeSpanString(
                millis,
                System.currentTimeMillis(),
                DateUtils.MINUTE_IN_MILLIS,
            ).toString(),
        )
    }
    return if (parts.isEmpty()) null else parts.joinToString("  ·  ")
}
