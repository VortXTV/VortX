package com.vortx.android.ui.tv

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Icon
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.text.input.ImeAction
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.components.LocalCardTrailerAdmission
import com.vortx.android.ui.UiState
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.viewmodel.SearchViewModel

/// TV Search: the 10-foot analogue of the phone [com.vortx.android.ui.screens.SearchScreen], driven by the
/// SAME [SearchViewModel]. The query field is D-pad focusable; activating it (center) raises the platform
/// on-screen keyboard, and each keystroke feeds [SearchViewModel.onQueryChange] -- the same debounced,
/// every-add-on search the phone runs. Recent searches surface as focusable chips when the box is empty; a
/// result records history (mirroring the phone's open-to-record rule) and opens the shared [TvDetailScreen].
///
/// Because it is the same ViewModel/engine, the active profile's Kids source guard applies to a played result
/// for free. Scope note: this uses the platform IME rather than a bespoke on-screen keypad; on-device focus /
/// IME tuning is a later 10-foot polish item (see the session report).
@Composable
fun TvSearchScreen(
    viewModel: SearchViewModel,
    onItem: (MetaItem) -> Unit,
    onPlayLinkClick: () -> Unit,
    onDebridLibraryClick: () -> Unit,
    modifier: Modifier = Modifier,
    signedIn: Boolean = true,
    restoreQuickActionsFocusSignal: Int = 0,
    onLiveItem: ((com.vortx.android.iptv.LiveViewModel, MetaItem, String) -> Unit)? = null,
) {
    val searchState = viewModel.screenState.collectAsStateWithLifecycle().value
    val controls = viewModel.controls(searchState)
    val history by viewModel.history.collectAsStateWithLifecycle()
    val suggestions by viewModel.suggestions.collectAsStateWithLifecycle()
    val query = searchState.query
    val state = searchState.content
    val colors = VortXTheme.colors

    // SD-8: a signed-out set sees a sign-in prompt, not empty add-on results.
    if (!signedIn) {
        Column(modifier = modifier.fillMaxSize().padding(top = TvDimens.edge)) {
            TvSearchQuickActions(onPlayLinkClick, onDebridLibraryClick, restoreQuickActionsFocusSignal)
            TvSignedOut(modifier = Modifier.fillMaxSize())
        }
        return
    }

    // Open-to-record, like the phone: history is written when a result is actually opened, not on keystrokes.
    val openItem: (MetaItem) -> Unit = {
        if (controls.open()) onItem(it)
    }

    Column(modifier = modifier.fillMaxSize().padding(top = TvDimens.edge)) {
        TvSearchQuickActions(onPlayLinkClick, onDebridLibraryClick, restoreQuickActionsFocusSignal)
        OutlinedTextField(
            value = query,
            onValueChange = controls::type,
            keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
            keyboardActions = KeyboardActions(onSearch = { controls.submit() }),
            leadingIcon = { Icon(VortXIcons.search, contentDescription = null, tint = colors.textSecondary) },
            placeholder = { Text("Search movies, series, channels", style = VortXTheme.type.body) },
            singleLine = true,
            textStyle = VortXTheme.type.body,
            colors = OutlinedTextFieldDefaults.colors(
                focusedBorderColor = colors.accent,
                unfocusedBorderColor = colors.hairline,
                cursorColor = colors.accent,
            ),
            modifier = Modifier.fillMaxWidth().padding(horizontal = TvDimens.edge),
        )

        if (query.isBlank() && history.isNotEmpty()) {
            // A trailing "Clear" chip (empty value) alongside the recents, matching the phone's recents row.
            val chips = history.map { TvChipModel(it, false, it) } + TvChipModel("Clear", false, "")
            TvChipRow(
                chips = chips,
                onChipClick = { chip -> if (chip.value.isEmpty()) controls.clear() else controls.pick(chip.value) },
                modifier = Modifier.padding(top = VortXTheme.spacing.md),
            )
        }

        // Existing Home matches can appear before the two-character saved-title lookup.
        if (suggestions.isNotEmpty()) {
            TvChipRow(
                chips = suggestions.map { TvChipModel(it, false, it) },
                onChipClick = { chip -> controls.pick(chip.value) },
                modifier = Modifier.padding(top = VortXTheme.spacing.sm),
            )
        }

        CompositionLocalProvider(LocalCardTrailerAdmission provides { _, _ -> controls.acceptsResult() }) {
            TvSearchResultRails(
                controls = controls,
                query = query,
                items = (state as? UiState.Success)?.data.orEmpty(),
                isLoading = searchState.isLoading,
                pageActions = searchState.pageActions,
                onPage = viewModel::loadSearchPage,
                liveRow = com.vortx.android.ui.components.rememberLiveSearchRow(viewModel, searchState, true, onLiveItem),
                onItem = openItem,
                modifier = Modifier.weight(1f),
                errorMessage = (state as? UiState.Error)?.message,
            )
        }
    }
}

/// Adjacent and ordered remote targets: Play a link -> Your cloud -> Search field. They stay available even
/// while catalog search is gated behind sign-in because both routes are independent of add-on discovery.
@Composable
private fun TvSearchQuickActions(
    onPlayLinkClick: () -> Unit,
    onDebridLibraryClick: () -> Unit,
    restoreFocusSignal: Int,
) {
    val playLinkFocus = androidx.compose.runtime.remember { FocusRequester() }
    LaunchedEffect(restoreFocusSignal) {
        if (restoreFocusSignal > 0) runCatching { playLinkFocus.requestFocus() }
    }
    Row(
        modifier = Modifier.fillMaxWidth().padding(horizontal = TvDimens.edge),
        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
    ) {
        TvFilterChip(
            label = "Play a link",
            selected = false,
            onClick = onPlayLinkClick,
            modifier = Modifier.focusRequester(playLinkFocus),
        )
        TvFilterChip(label = "Your cloud", selected = false, onClick = onDebridLibraryClick)
    }
}
