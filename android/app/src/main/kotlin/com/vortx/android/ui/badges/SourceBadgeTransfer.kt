package com.vortx.android.ui.badges

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Intent
import androidx.compose.foundation.border
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.vortx.android.R
import com.vortx.android.ui.theme.VortXTheme
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

@Composable
private fun BadgeMessage(message: Int, modifier: Modifier = Modifier) {
    Text(stringResource(message), modifier = modifier.semantics { liveRegion = LiveRegionMode.Polite },
        style = VortXTheme.type.label)
}

@Composable
internal fun BadgeTransferControls(pack: BadgePack, current: () -> Boolean, open: () -> Unit) {
    val context = LocalContext.current
    val label = stringResource(R.string.badge_edit)
    var notice by remember(pack) { mutableStateOf<Int?>(null) }
    FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        BadgeButton(stringResource(R.string.badge_import), { if (current()) open() }, Modifier.testTag("badge-import"))
        BadgeButton(stringResource(R.string.badge_copy), {
            notice = try {
                check(current())
                val clipboard = checkNotNull(context.getSystemService(ClipboardManager::class.java))
                clipboard.setPrimaryClip(ClipData.newPlainText(label, pack.json()))
                R.string.badge_copied
            } catch (_: Exception) { R.string.badge_clipboard_error }
        })
        BadgeButton(stringResource(R.string.badge_share), {
            notice = try {
                check(current())
                val send = Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, pack.json())
                context.startActivity(Intent.createChooser(send, label).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                null
            } catch (_: Exception) { R.string.badge_share_error }
        })
    }
    notice?.let { BadgeMessage(it) }
}

/** Read plain text only after a tap. Never follow a clipboard URI or place an import in saved instance state. */
@Composable
internal fun BadgeImportPanel(tv: Boolean, base: BadgePack, current: () -> Boolean,
                              close: () -> Unit, use: (BadgePack) -> Unit) {
    val context = LocalContext.current
    var text by remember { mutableStateOf("") }
    var error by remember { mutableStateOf<Int?>(null) }
    var pending by remember { mutableStateOf<String?>(null) }
    var candidate by remember { mutableStateOf<BadgeImport?>(null) }
    fun edit(input: CharSequence?) {
        error = when {
            input == null -> R.string.badge_clipboard_error
            input.length > BadgePack.MAX_BYTES || input.toString().toByteArray().size > BadgePack.MAX_BYTES ->
                R.string.badge_too_large
            else -> null
        }
        text = if (error == null) input.toString() else ""
        candidate = null
    }
    fun back() {
        when {
            pending != null -> pending = null
            candidate != null -> candidate = null
            else -> close()
        }
    }
    val loading = pending
    val review = candidate
    if (loading != null) {
        LaunchedEffect(loading) {
            if (!current()) return@LaunchedEffect close()
            val remote = loading.trim().startsWith("https://", ignoreCase = true)
            val result = try {
                withContext(Dispatchers.IO) {
                    if (remote) BadgePackDownload.fetch(loading.trim(), base) else BadgePack.preview(loading, base)
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) { null }
            if (!current()) return@LaunchedEffect close()
            if (pending == loading) {
                pending = null
                candidate = result
                error = if (result != null) null else if (remote) R.string.badge_load_error else R.string.badge_invalid
            }
        }
    }
    key(loading != null, review != null) {
        BadgePanel(tv, ::back) { first ->
            Text(stringResource(R.string.badge_import), style = VortXTheme.type.sectionTitle)
            when {
                loading != null -> {
                    BadgeMessage(R.string.badge_loading)
                    BadgeButton(stringResource(R.string.badge_cancel), ::back, Modifier.focusRequester(first))
                }
                review != null -> {
                    if (tv) BadgeButton(stringResource(R.string.badge_back), ::back, Modifier.focusRequester(first), quiet = true)
                    val pack = review.pack
                    val art = rememberBadgeArt(pack.preferences(), tv, pack)
                    val style = stringResource(when (pack.style) {
                        "plain" -> R.string.badge_plain
                        "tinted" -> R.string.badge_tinted
                        else -> R.string.badge_classic
                    })
                    Text(stringResource(R.string.badge_review_summary, style, pack.order.size - pack.hidden.size, pack.tints.size),
                        style = VortXTheme.type.body)
                    if (review.projected > 0) Text(stringResource(R.string.badge_projection, review.projected, review.skipped),
                        style = VortXTheme.type.body)
                    BadgeEditorPreview(art)
                    pack.order.forEachIndexed { index, id ->
                        val sample = badgeExamples.getValue(id)
                        val label = stringResource(R.string.badge_position, index + 1, stringResource(sample.title))
                        var focused by remember { mutableStateOf(false) }
                        val row = if (!tv) Modifier else Modifier.fillMaxWidth()
                            .onFocusChanged { focused = it.isFocused }
                            .border(2.dp, if (focused) VortXTheme.colors.textPrimary else Color.Transparent, RoundedCornerShape(8.dp))
                            .focusable().padding(6.dp)
                        FlowRow(modifier = row, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            Text(label, style = VortXTheme.type.label)
                            if (id in pack.hidden) Text(stringResource(R.string.badge_hidden), style = VortXTheme.type.label)
                            else PresentedSourceBadge(art, PresentedBadge(sample.kind, sample.text, label), spokenByRow = false)
                            pack.tints[id]?.let { Text(it, style = VortXTheme.type.label) }
                        }
                    }
                    Text(stringResource(R.string.badge_review_help), style = VortXTheme.type.body)
                    BadgeButton(stringResource(R.string.badge_use), { if (current()) use(pack) else close() },
                        Modifier.testTag("badge-use"))
                    if (!tv) BadgeButton(stringResource(R.string.badge_back), ::back, quiet = true)
                }
                else -> {
                    Text(stringResource(R.string.badge_import_help), style = VortXTheme.type.body)
                    BadgeButton(stringResource(R.string.badge_paste), {
                        if (current()) {
                            val value = try {
                                context.getSystemService(ClipboardManager::class.java)?.primaryClip
                                    ?.takeIf { it.itemCount == 1 }?.getItemAt(0)?.text
                            } catch (_: Exception) { null }
                            edit(value)
                        }
                    }, Modifier.focusRequester(first))
                    OutlinedTextField(text, ::edit, modifier = Modifier.fillMaxWidth().testTag("badge-input"),
                        label = { Text(stringResource(R.string.badge_input)) }, minLines = 2, maxLines = 5)
                    error?.let { BadgeMessage(it, Modifier.testTag("badge-invalid")) }
                    BadgeButton(stringResource(if (text.trim().startsWith("https://", true)) R.string.badge_fetch else R.string.badge_review),
                        { if (current()) pending = text }, Modifier.testTag("badge-review"))
                    BadgeButton(stringResource(R.string.badge_cancel), close, quiet = true)
                }
            }
        }
    }
}
