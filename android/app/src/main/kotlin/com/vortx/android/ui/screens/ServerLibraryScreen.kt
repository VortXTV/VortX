package com.vortx.android.ui.screens

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.focusable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.vortx.android.mediaserver.LibraryRequestLimited
import com.vortx.android.mediaserver.ServerLibrary
import com.vortx.android.mediaserver.ServerPage
import com.vortx.android.mediaserver.ServerRow
import com.vortx.android.mediaserver.ServerShelf
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.components.SurfaceCard
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import java.time.Duration
import java.time.Instant
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay

private data class LibraryLocation(
    val title: String,
    val shelves: List<ServerShelf>,
    val parent: LibraryLocation? = null,
    val selected: Int = 0,
    val offsets: List<Int> = listOf(0),
)

/** Keep only one page visible. Going back re-reads the original page with the current grant. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ServerLibraryScreen(name: String, library: ServerLibrary, onBack: () -> Unit, modifier: Modifier) {
    var location by remember(library) { mutableStateOf(LibraryLocation(name, library.shelves)) }
    val here = location
    var refresh by remember(here) { mutableStateOf(0) }
    var page by remember(here, refresh) { mutableStateOf<ServerPage?>(null) }
    var failure by remember(here, refresh) { mutableStateOf<String?>(null) }
    val shelf = here.shelves[here.selected]
    fun back() {
        val parent = here.parent
        if (parent == null || !library.current()) onBack() else location = parent
    }
    BackHandler { back() }
    LaunchedEffect(here, refresh) {
        try {
            val result = shelf.page(here.offsets.last())
            if (location === here && library.current()) page = result
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: LibraryRequestLimited) {
            failure = "The server received too many requests. Wait before refreshing this page."
        } catch (_: Exception) {
            failure = "Couldn’t read this page. Check the server and refresh."
        }
    }
    // Expire finished programmes locally. Only a viewer action may request another TV page.
    val result = page
    var visibleRows by remember(result) { mutableStateOf(result?.rows.orEmpty()) }
    LaunchedEffect(result) {
        for (end in result?.rows.orEmpty().mapNotNull { it.endsAt }.distinct().sorted()) {
            delay(Duration.between(Instant.now(), end).toMillis() + 1)
            val now = Instant.now()
            visibleRows = visibleRows.filter { it.endsAt == null || it.endsAt > now }
        }
    }
    val colors = VortXTheme.colors
    val gap = VortXTheme.spacing.sm
    Scaffold(
        modifier = modifier,
        topBar = {
            TopAppBar(
                title = { Text(here.title, style = VortXTheme.type.cardTitle, maxLines = 1, overflow = TextOverflow.Ellipsis) },
                navigationIcon = {
                    IconButton(onClick = ::back) { Icon(VortXIcons.back, contentDescription = "Back") }
                },
                actions = {
                    IconButton(onClick = { refresh++ }, enabled = failure != null || page != null) {
                        Icon(VortXIcons.refresh, contentDescription = "Refresh this page")
                    }
                },
            )
        },
    ) { padding ->
        Column(
            modifier = Modifier.fillMaxSize().padding(padding).padding(horizontal = VortXTheme.spacing.edge),
            verticalArrangement = Arrangement.spacedBy(gap),
        ) {
            if (here.parent != null) {
                Text(name, style = VortXTheme.type.label.copy(color = colors.textSecondary))
            }
            if (here.shelves.size > 1) {
                Row(modifier = Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(gap)) {
                    here.shelves.forEachIndexed { index, destination ->
                        Chip(label = destination.label, selected = here.selected == index, onClick = {
                            if (here === location && library.current()) location = here.copy(selected = index, offsets = listOf(0))
                        })
                    }
                }
            }
            if (shelf.television) {
                Text("Listings only. Use your server to watch or manage recordings.",
                    style = VortXTheme.type.label.copy(color = colors.textSecondary))
            }
            if (here.offsets.size > 1 || result?.next != null) {
                Row(horizontalArrangement = Arrangement.spacedBy(gap), verticalAlignment = Alignment.CenterVertically) {
                    Chip("Previous", selected = false, enabled = here.offsets.size > 1, onClick = {
                        if (here === location && library.current()) location = here.copy(offsets = here.offsets.dropLast(1))
                    })
                    Text("Page ${here.offsets.size}", style = VortXTheme.type.label)
                    Chip("Next", selected = false, enabled = result?.next != null, onClick = {
                        val next = result?.next
                        if (next != null && here === location && result === page && library.current()) {
                            location = here.copy(offsets = here.offsets + next)
                        }
                    })
                }
            }
            when {
                failure != null -> Text(failure.orEmpty(), style = VortXTheme.type.body)
                result == null -> CircularProgressIndicator(color = colors.accent)
                visibleRows.isEmpty() -> Text(result.emptyMessage, style = VortXTheme.type.body)
                else -> key(here, refresh) {
                    LazyColumn(verticalArrangement = Arrangement.spacedBy(gap)) {
                        items(visibleRows) { row ->
                            LibraryCard(row) {
                                if (library.current() && here === location && result === page) {
                                    location = LibraryLocation(row.title, row.shelves, parent = here)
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
private fun LibraryCard(row: ServerRow, open: () -> Unit) {
    var focused by remember(row) { mutableStateOf(false) }
    var expanded by remember(row) { mutableStateOf(false) }
    val colors = VortXTheme.colors
    val folder = row.shelves.isNotEmpty()
    val interaction = when {
        folder -> Modifier.clickable(onClickLabel = "Open", onClick = open)
        row.summary != null -> Modifier.clickable(onClickLabel = if (expanded) "Show less" else "Show more") { expanded = !expanded }
        else -> Modifier.focusable()
    }
    SurfaceCard(modifier = Modifier.fillMaxWidth().onFocusChanged { focused = it.isFocused }
        .then(if (focused) Modifier.border(2.dp, colors.accent, VortXShapes.card) else Modifier).then(interaction)) {
        Column(modifier = Modifier.padding(VortXTheme.spacing.md), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(row.title, style = VortXTheme.type.cardTitle)
            Text(if (folder) "${row.detail} · Open" else row.detail,
                style = VortXTheme.type.label.copy(color = if (folder) colors.accentBright else colors.textSecondary))
            row.summary?.let {
                Text(it, style = VortXTheme.type.body, maxLines = if (expanded) Int.MAX_VALUE else 2,
                    overflow = TextOverflow.Ellipsis)
            }
        }
    }
}
