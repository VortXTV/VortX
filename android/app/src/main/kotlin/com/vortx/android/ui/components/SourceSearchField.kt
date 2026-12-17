package com.vortx.android.ui.components

import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.style.TextOverflow
import com.vortx.android.R
import com.vortx.android.sources.SourceSearchQuery
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXTheme

/**
 * The source list's search field, phone and TV. Each change is a new [SourceSearchQuery] for the list filters;
 * nothing here plays, fetches, re-ranks or stores. On a TV the field opens the platform keyboard (its microphone
 * takes voice) and the list shows its own focusable Clear search chip, so [clearIcon] is off there.
 *
 * TalkBack reads an editable field's content description in place of the typed text, so the field has none: a
 * visible label names it ("Search sources", the name the Apple field gives VoiceOver) and the example words are a
 * placeholder, shown only while the field is empty.
 */
@Composable
internal fun SourceSearchField(
    query: SourceSearchQuery,
    onChange: (SourceSearchQuery) -> Unit,
    modifier: Modifier = Modifier,
    clearIcon: Boolean = true,
) {
    val colors = VortXTheme.colors
    val focusManager = LocalFocusManager.current
    OutlinedTextField(
        value = query.text,
        onValueChange = { onChange(SourceSearchQuery(it)) },
        leadingIcon = { Icon(VortXIcons.search, contentDescription = null, tint = colors.textSecondary) },
        trailingIcon = if (clearIcon && query.text.isNotEmpty()) {
            {
                IconButton(onClick = { onChange(SourceSearchQuery.EMPTY) }) {
                    Icon(VortXIcons.close, contentDescription = stringResource(R.string.source_search_clear), tint = colors.textSecondary)
                }
            }
        } else null,
        label = { Text(stringResource(R.string.source_search_placeholder), maxLines = 1, overflow = TextOverflow.Ellipsis) },
        placeholder = { Text(stringResource(R.string.source_search_hint), style = VortXTheme.type.body, maxLines = 1, overflow = TextOverflow.Ellipsis) },
        supportingText = if (query.isActive) {
            { Text(query.explanation, color = colors.textSecondary) }
        } else null,
        singleLine = true,
        textStyle = VortXTheme.type.body,
        keyboardOptions = KeyboardOptions(
            capitalization = KeyboardCapitalization.None,
            autoCorrectEnabled = false,
            imeAction = ImeAction.Search,
        ),
        keyboardActions = KeyboardActions(onSearch = { focusManager.clearFocus() }),
        colors = OutlinedTextFieldDefaults.colors(
            focusedBorderColor = colors.accent,
            unfocusedBorderColor = colors.hairline,
            cursorColor = colors.accent,
        ),
        modifier = modifier,
    )
}
