package com.vortx.android.ui.screens

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.AnnotatedString
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.profile.ProfileStore
import com.vortx.android.sources.SourcePatternList
import com.vortx.android.sources.SourcePatternStore
import com.vortx.android.sources.SourceSettingsRevision
import com.vortx.android.sources.sourceLimitViewer
import com.vortx.android.ui.theme.GlassButton
import com.vortx.android.ui.theme.VortXTheme

@Composable
internal fun SourcePatternSettings(store: SourcePatternStore) {
    val app = LocalContext.current.applicationContext
    val revision by remember(app) { SourceSettingsRevision.observe(app) }.collectAsStateWithLifecycle()
    val account = (app as? VortXApplication)?.syncManager?.pickerAccountRevision?.collectAsStateWithLifecycle()?.value
    val profile = ProfileStore.sharedOrNull()?.activeProfile?.collectAsStateWithLifecycle()?.value
    val viewer = sourceLimitViewer()
    val clipboard = LocalClipboardManager.current
    SettingsSection(
        title = stringResource(R.string.patterns_title),
        footer = stringResource(R.string.patterns_scope),
    ) {
        val saved = remember(viewer, revision) { store.read(viewer) }
        if (viewer == null || saved == null) {
            Text(stringResource(R.string.patterns_unavailable))
            return@SettingsSection
        }
        // Neither pasted text nor a pending confirmation should outlive its original viewer.
        key(viewer, account, profile?.id) {
            var expanded by remember { mutableStateOf(false) }
            ToggleRow(
                label = stringResource(R.string.patterns_open),
                detail = stringResource(R.string.patterns_count, saved.count, saved.terms.size),
                checked = expanded,
                onCheckedChange = { expanded = it },
            )
            if (expanded) PatternListEditor(
                saved = saved,
                onApply = { store.save(viewer, saved, it) },
                onCopy = {
                    val text = store.export(viewer, saved)
                    text != null && runCatching { clipboard.setText(AnnotatedString(text)) }.isSuccess
                },
            )
        }
    }
}

@Composable
internal fun PatternListEditor(
    saved: SourcePatternList,
    onApply: (SourcePatternList) -> Boolean,
    onCopy: () -> Boolean,
) {
    var draft by remember(saved) { mutableStateOf(saved.export) }
    var preview by remember(saved) { mutableStateOf<SourcePatternList?>(null) }
    var message by remember { mutableStateOf<Int?>(null) }
    var oversized by remember(saved) { mutableStateOf(false) }

    Column(
        modifier = Modifier.padding(horizontal = VortXTheme.spacing.sm),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
    ) {
        Text(stringResource(R.string.patterns_guide))
        OutlinedTextField(
            value = draft,
            onValueChange = {
                preview = null
                oversized = it.length > SourcePatternList.MAX_INPUT
                if (!oversized) draft = it
                message = if (oversized) R.string.patterns_too_large else null
            },
            label = { Text(stringResource(R.string.patterns_input)) },
            minLines = 2,
            maxLines = 5,
            modifier = Modifier.fillMaxWidth().testTag("pattern-input"),
        )
        GlassButton(
            modifier = Modifier.testTag("pattern-preview"),
            enabled = !oversized,
            onClick = {
                preview = saved.preview(draft)
                message = if (preview == null) R.string.patterns_invalid else null
            },
        ) { Text(stringResource(R.string.patterns_preview)) }

        val next = preview
        if (next != null) {
            val remove = next == SourcePatternList.EMPTY
            if (remove) {
                Text(stringResource(R.string.patterns_confirm))
            } else {
                val removed = saved.terms - next.terms.toSet()
                Text(stringResource(R.string.patterns_changes, (next.terms - saved.terms.toSet()).size, removed.size))
                if (removed.isNotEmpty()) Text(stringResource(R.string.patterns_removed, removed.joinToString(", ")))
                Text(stringResource(R.string.patterns_explain))
                for (term in next.terms + (next.exceptions - next.terms.toSet())) {
                    val detail = when {
                        term !in next.terms -> stringResource(R.string.patterns_absent)
                        term !in saved.terms -> stringResource(R.string.patterns_new)
                        else -> null
                    }
                    ToggleRow(
                        label = term,
                        detail = detail,
                        checked = term !in next.exceptions,
                        onCheckedChange = { enabled ->
                            val changed = preview?.except(term, !enabled)
                            message = if (changed == null) R.string.patterns_full else null
                            if (changed != null) preview = changed
                        },
                    )
                }
            }
            GlassButton(
                modifier = Modifier.testTag("pattern-apply"),
                onClick = {
                    message = if (preview == next && onApply(next)) R.string.patterns_saved else R.string.patterns_failed
                    preview = null
                },
            ) { Text(stringResource(if (remove) R.string.patterns_confirm_remove else R.string.patterns_apply)) }
            TextButton(onClick = { preview = null; message = null }) { Text(stringResource(android.R.string.cancel)) }
        }
        message?.let { Text(stringResource(it)) }
        if (saved != SourcePatternList.EMPTY && next == null) {
            TextButton(
                modifier = Modifier.testTag("pattern-copy"),
                onClick = { message = if (onCopy()) R.string.patterns_copied else R.string.patterns_failed },
            ) { Text(stringResource(R.string.patterns_copy)) }
            TextButton(
                modifier = Modifier.testTag("pattern-remove"),
                onClick = { preview = SourcePatternList.EMPTY; message = null },
            ) { Text(stringResource(R.string.patterns_remove)) }
        }
    }
}
