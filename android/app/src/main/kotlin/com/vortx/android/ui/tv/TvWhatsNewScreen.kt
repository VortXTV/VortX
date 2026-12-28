package com.vortx.android.ui.tv

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import com.vortx.android.R
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.update.UpdateNoticeSetting
import com.vortx.android.update.installedUpdateVersion
import com.vortx.android.whatsnew.ChangelogBlock
import com.vortx.android.whatsnew.ChangelogBlockKind
import com.vortx.android.whatsnew.ChangelogParser
import com.vortx.android.whatsnew.WhatsNew

internal data class ChangelogRelease(
    val title: String,
    val blocks: List<ChangelogBlock>,
)

internal fun changelogReleases(blocks: List<ChangelogBlock>): List<ChangelogRelease> {
    val releases = mutableListOf<ChangelogRelease>()
    var title: String? = null
    var body = mutableListOf<ChangelogBlock>()
    fun flush() {
        val current = title ?: return
        releases += ChangelogRelease(current, body)
        body = mutableListOf()
    }
    blocks.forEach { block ->
        if (block.kind == ChangelogBlockKind.VERSION) {
            flush()
            title = block.text
        } else if (title != null) {
            body += block
        }
    }
    flush()
    return releases
}

@Composable
fun TvWhatsNewScreen(onBack: () -> Unit, modifier: Modifier = Modifier) {
    BackHandler(onBack = onBack)
    val context = LocalContext.current
    val releases = remember(context) { changelogReleases(WhatsNew.load(context)) }
    val colors = VortXTheme.colors

    LazyColumn(
        modifier = modifier.fillMaxSize().background(colors.canvas),
        contentPadding = PaddingValues(TvDimens.edge),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
    ) {
        item {
            Column {
                Text(stringResource(R.string.settings_order_news), style = VortXTheme.type.screenTitle)
                Text(
                    installedUpdateVersion(),
                    style = VortXTheme.type.label.copy(color = colors.textSecondary),
                )
            }
        }
        item { UpdateNoticeSetting() }
        // Long releases span several screens. Give the remote a stop for each readable block.
        releases.forEach { release ->
            item {
                TvNoteRow {
                    Text(release.title, style = VortXTheme.type.sectionTitle, modifier = Modifier.semantics { heading() })
                }
            }
            items(release.blocks) { block -> TvNoteRow { TvChangelogBlock(block) } }
        }
    }
}

@Composable
private fun TvNoteRow(content: @Composable () -> Unit) {
    var focused by remember { mutableStateOf(false) }
    val colors = VortXTheme.colors
    Column(
        Modifier.fillMaxWidth()
            .onFocusChanged { focused = it.isFocused }
            .focusable()
            .semantics(mergeDescendants = true) {}
            .then(if (focused) Modifier.background(colors.control, VortXShapes.card)
                .border(TvDimens.focusBorder, colors.accentBright, VortXShapes.card) else Modifier)
            .padding(horizontal = VortXTheme.spacing.md, vertical = VortXTheme.spacing.sm),
    ) { content() }
}

@Composable
private fun TvChangelogBlock(block: ChangelogBlock) {
    val text = ChangelogParser.inlineText(block.text)
    when (block.kind) {
        ChangelogBlockKind.SUBHEAD -> Text(text, style = VortXTheme.type.cardTitle)
        ChangelogBlockKind.BULLET -> Row(modifier = Modifier.fillMaxWidth()) {
            Text("•", style = VortXTheme.type.body.copy(color = VortXTheme.colors.accent))
            Spacer(Modifier.width(VortXTheme.spacing.sm))
            Text(text, style = VortXTheme.type.body, modifier = Modifier.weight(1f))
        }
        ChangelogBlockKind.PARAGRAPH -> Text(
            text,
            style = VortXTheme.type.body.copy(color = VortXTheme.colors.textSecondary),
        )
        ChangelogBlockKind.VERSION -> Unit
    }
}
