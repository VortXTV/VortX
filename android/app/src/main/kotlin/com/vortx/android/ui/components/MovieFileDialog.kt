package com.vortx.android.ui.components

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.engine.MovieFileChooser

@Composable
internal fun MovieFileDialog(chooser: MovieFileChooser) {
    val shown by chooser.shown.collectAsStateWithLifecycle()
    val prompt = shown ?: return
    fun cancel() = chooser.answer(prompt, null)
    DisposableEffect(prompt) { onDispose { cancel() } }
    val focus = remember(prompt) { FocusRequester() }
    AlertDialog(
        onDismissRequest = ::cancel,
        title = { Text("Choose the movie file") },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState())) {
                for (file in prompt.files) {
                    TextButton(onClick = { chooser.answer(prompt, file) }, modifier = Modifier.fillMaxWidth()) {
                        val size = (file.bytes / (1024 * 1024)).coerceAtLeast(1)
                        val quality = file.quality.takeIf { it.isNotEmpty() }?.let { " · $it" }.orEmpty()
                        Text("File ${file.index + 1} · ${file.name}\n$size MiB$quality")
                    }
                }
            }
        },
        confirmButton = {
            TextButton(onClick = ::cancel, modifier = Modifier.focusRequester(focus)) { Text("Cancel") }
            LaunchedEffect(prompt) { focus.requestFocus() }
        },
    )
}
