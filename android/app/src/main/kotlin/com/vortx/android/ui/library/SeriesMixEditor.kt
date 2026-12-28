package com.vortx.android.ui.library

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.text.input.InputTransformation
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.maxLengthReject
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import com.vortx.android.R
import com.vortx.android.ui.components.SingleLineFormField
import com.vortx.android.ui.theme.VortXTheme

@Composable
internal fun SeriesMixEditor(
    original: SeriesMix?,
    mixes: List<SeriesMix>,
    saved: Map<String, MixSeries>,
    tv: Boolean,
    busy: Boolean,
    save: (SeriesMix) -> Unit,
) {
    val name = remember { TextFieldState(original?.name.orEmpty()) }
    val search = remember { TextFieldState() }
    var members by remember { mutableStateOf(original?.shows.orEmpty()) }
    val title = name.text.toString().trim()
    val validName = SeriesMix.validName(title) && mixes.none { it != original && it.name.equals(title, ignoreCase = true) }
    val query = search.text.toString().trim()
    val available = remember(saved, members, query) {
        saved.values.filter { row -> members.none { it.key == row.key } && row.title.contains(query, ignoreCase = true) }
            .sortedBy { it.title.lowercase() }
    }
    val canSave = validName && !busy && members.size >= 2 && members.all { it.key in saved }
    fun move(index: Int, delta: Int) {
        if (index + delta in members.indices) members = members.toMutableList().apply { add(index + delta, removeAt(index)) }
    }
    Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        MixActions {
            MixAction(tv, stringResource(R.string.series_mix_save, members.size), enabled = canSave) {
                save(original?.edited(title, members) ?: SeriesMix(title, members))
            }
        }
        LazyColumn(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(16.dp)) {
            item {
                SingleLineFormField(name, stringResource(R.string.series_mix_name), tv,
                    input = InputTransformation.maxLengthReject(SeriesMix.NAME_LIMIT))
                MixHint(if (title.isNotEmpty() && !validName) R.string.series_mix_invalid_name else R.string.series_mix_edit_help)
            }
            itemsIndexed(members, key = { _, show -> "member-${show.key}" }) { index, show ->
                val label = saved[show.key]?.title ?: stringResource(R.string.series_mix_unavailable)
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(stringResource(R.string.series_mix_member, index + 1, label), style = VortXTheme.type.body)
                    MixActions {
                        MixMode.entries.forEach { mode ->
                            val modeName = stringResource(when (mode) {
                                MixMode.ORDERED -> R.string.series_mix_ordered
                                MixMode.SHUFFLE -> R.string.series_mix_shuffle
                                MixMode.UNWATCHED -> R.string.series_mix_unwatched
                            })
                            MixAction(tv, modeName, selected = mode == show.mode, enabled = !busy, context = label) {
                                members = members.map { if (it.key == show.key) it.copy(mode = mode) else it }
                            }
                        }
                    }
                    MixActions {
                        MixAction(tv, stringResource(R.string.series_mix_up), enabled = !busy && index > 0, context = label) { move(index, -1) }
                        MixAction(tv, stringResource(R.string.series_mix_down), enabled = !busy && index < members.lastIndex,
                            context = label) { move(index, 1) }
                        MixAction(tv, stringResource(R.string.series_mix_remove), enabled = !busy, context = label) {
                            members = members - show
                        }
                    }
                }
            }
            item {
                Text(stringResource(R.string.series_mix_saved), style = VortXTheme.type.sectionTitle)
                if (saved.size > 10) SingleLineFormField(search, stringResource(R.string.series_mix_find), tv,
                    input = InputTransformation.maxLengthReject(100))
                if (members.size == SeriesMix.LIMIT) MixHint(R.string.series_mix_full)
                else if (available.isEmpty()) MixHint(R.string.series_mix_no_matches)
            }
            if (members.size < SeriesMix.LIMIT) items(available, key = { it.key }) { series ->
                MixAction(tv, stringResource(R.string.series_mix_add, series.title), enabled = !busy) {
                    if (members.none { it.key == series.key } && members.size < SeriesMix.LIMIT) members = members + MixShow(series.key)
                }
            }
        }
    }
}
