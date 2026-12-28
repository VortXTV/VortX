package com.vortx.android.ui.components

import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.InputTransformation
import androidx.compose.foundation.text.input.TextFieldLineLimits
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextFieldColors
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusDirection
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController

/** On TV, moving through a form must leave the next choice reachable. Centre starts editing. */
@Composable
internal fun SingleLineFormField(
    state: TextFieldState,
    title: String,
    tv: Boolean,
    modifier: Modifier = Modifier,
    colors: TextFieldColors = OutlinedTextFieldDefaults.colors(),
    input: InputTransformation? = null,
) {
    var editing by remember(state) { mutableStateOf(false) }
    val field = modifier.fillMaxWidth()
    val target = if (!tv) field else {
        val focus = LocalFocusManager.current
        val keyboard = LocalSoftwareKeyboardController.current
        field.onFocusChanged {
            if (!it.isFocused) editing = false
        }.onPreviewKeyEvent { event ->
            if (event.type != KeyEventType.KeyDown) return@onPreviewKeyEvent false
            when (event.key) {
                Key.DirectionDown -> focus.moveFocus(FocusDirection.Down)
                Key.DirectionUp -> focus.moveFocus(FocusDirection.Up)
                Key.DirectionCenter, Key.Enter, Key.NumPadEnter -> {
                    if (editing) keyboard?.show() else editing = true
                    true
                }
                else -> false
            }
        }
    }
    OutlinedTextField(
        state = state, label = { Text(title) }, lineLimits = TextFieldLineLimits.SingleLine,
        colors = colors, inputTransformation = input,
        keyboardOptions = if (tv) KeyboardOptions(showKeyboardOnFocus = editing) else KeyboardOptions.Default,
        modifier = target,
    )
}
