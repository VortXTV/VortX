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
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import com.vortx.android.R
import com.vortx.android.sources.SourceSearchQuery
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXTheme

/**
 * The source list's search field, phone and TV. Each change is a new [SourceSearchQuery] for the list filters;
 * nothing here plays, fetches, re-ranks or stores. On a TV the field opens the platform keyboard (its microphone
 * takes voice) and the list shows its own focusable Clear search chip, so [clearIcon] is off there.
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
    val description = stringResource(R.string.source_search_description)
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
        placeholder = { Text(stringResource(R.string.source_search_placeholder), style = VortXTheme.type.body) },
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
        modifier = modifier.semantics { contentDescription = description },
    )
}
