package com.vortx.android.ui.components

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.dp
import com.vortx.android.R
import com.vortx.android.iptv.LiveGuideChannel
import com.vortx.android.iptv.LiveGuideLoader
import com.vortx.android.iptv.LiveGuideProgramme
import com.vortx.android.iptv.LiveRecordMode
import com.vortx.android.iptv.LiveRecordRule
import com.vortx.android.iptv.LiveRecordSources
import com.vortx.android.iptv.LiveRecordStore
import com.vortx.android.iptv.changeRule
import com.vortx.android.iptv.mayRecord
import com.vortx.android.ui.UiState
import com.vortx.android.ui.theme.VortXTheme
import java.time.DayOfWeek
import java.time.Instant
import java.time.ZoneId
import java.time.format.TextStyle
import java.util.Locale
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

internal val LiveRecordMode.label: Int get() = when (this) {
    LiveRecordMode.ONCE -> R.string.record_once
    LiveRecordMode.SERIES -> R.string.record_series
    LiveRecordMode.DAYS -> R.string.record_days
    LiveRecordMode.KEYWORD -> R.string.record_keyword
}

@Composable
internal fun LiveRecordGuideButton(tv: Boolean, channel: LiveGuideChannel, show: LiveGuideProgramme, loader: LiveGuideLoader) {
    val viewer = LocalFixtureViewer.current ?: return
    val current = LocalLiveBoardCurrent.current
    val context = LocalContext.current.applicationContext
    val vm = LocalLiveRecordViewModel.current ?: return
    val board = LocalLiveStationBoard.current ?: return
    val publication = vm.state.value as? UiState.Success ?: return
    fun listed() = viewer.active() && current() && loader.admitsCorrection(channel, show)
    if (!viewer.publisher.usesEngineHistory || !show.mayRecord(channel.stationKey) || !listed()) return
    val sources by produceState<LiveRecordSources?>(null, viewer, board, show) {
        value = withContext(Dispatchers.IO) { vm.recordingSources(board, publication, viewer.publisher, ::listed) }
    }
    val access = sources ?: return
    fun eligible() = channel.stationKey in access.stations && access.current() && listed()
    if (!eligible()) return
    var open by remember(viewer, channel.stationKey, show) { mutableStateOf(false) }
    var saved by remember(viewer, channel.stationKey, show) { mutableStateOf(false) }
    RecordAction(tv, stringResource(if (saved) R.string.record_rule_saved else R.string.record_schedule), selected = saved) {
        if (eligible()) open = true
    }
    if (open) key(viewer, channel.stationKey, show) {
        val close = { open = false }
        GuideDialog(close) {
            val scope = rememberCoroutineScope()
            val zone = remember { ZoneId.systemDefault() }
            var mode by remember { mutableStateOf(LiveRecordMode.ONCE) }
            var days by remember { mutableStateOf(1 shl (Instant.ofEpochMilli(show.startMs).atZone(zone).dayOfWeek.value - 1)) }
            var word by remember { mutableStateOf("") }
            var skip by remember { mutableStateOf(true) }
            var before by remember { mutableStateOf(0) }
            var after by remember { mutableStateOf(0) }
            var busy by remember { mutableStateOf(false) }
            var failed by remember { mutableStateOf(false) }
            val rule = LiveRecordRule.from(show, mode, before, after, skip, word, days, zone)
            Column(Modifier.verticalScroll(rememberScrollState()).padding(20.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                RecordHeading(tv, stringResource(R.string.record_schedule), close)
                Text(guideProgrammeText(channel, show), style = VortXTheme.type.sectionTitle)
                Text(stringResource(R.string.record_rule_scope), style = VortXTheme.type.body)
                FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    for (choice in LiveRecordMode.entries) {
                        RecordAction(tv, stringResource(choice.label), selected = mode == choice) { mode = choice }
                    }
                }
                when (mode) {
                    LiveRecordMode.KEYWORD -> OutlinedTextField(word, { word = it.take(40) },
                        label = { Text(stringResource(R.string.record_word_hint)) },
                        singleLine = true, modifier = Modifier.fillMaxWidth(),
                        keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, imeAction = ImeAction.Done))
                    LiveRecordMode.DAYS -> {
                        Text(stringResource(R.string.record_day_hint, zone.id), style = VortXTheme.type.body)
                        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            for (day in DayOfWeek.entries) {
                                val bit = 1 shl (day.value - 1)
                                RecordAction(tv, day.getDisplayName(TextStyle.SHORT, Locale.getDefault()), (days and bit) != 0) {
                                    days = days xor bit
                                }
                            }
                        }
                    }
                    LiveRecordMode.SERIES -> Text(stringResource(R.string.record_series_hint), style = VortXTheme.type.body)
                    LiveRecordMode.ONCE -> Unit
                }
                FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    RecordAction(tv, stringResource(R.string.record_before, before)) { before = nextPadding(before) }
                    RecordAction(tv, stringResource(R.string.record_after, after)) { after = nextPadding(after) }
                    RecordAction(tv, stringResource(R.string.record_skip), selected = skip) { skip = !skip }
                }
                if (show.recordingRerun && skip) RecordNotice(stringResource(R.string.record_repeat))
                if (failed) RecordNotice(stringResource(R.string.record_rule_error))
                RecordAction(tv, stringResource(R.string.record_rule_save), selected = true,
                    enabled = !busy && rule != null && (!skip || !show.recordingRerun || mode != LiveRecordMode.ONCE)) {
                    if (!busy && rule != null && eligible()) {
                        busy = true
                        scope.launch {
                            val ok = try {
                                withContext(Dispatchers.IO) {
                                    val library = LiveRecordStore(context.noBackupFilesDir, viewer.publisher,
                                        setOf(channel.stationKey)) { scope.isActive && open && eligible() }
                                    library.changeRule(rule, true, System.currentTimeMillis())
                                }
                            } catch (cancel: CancellationException) { throw cancel } catch (_: Exception) { false }
                            if (ok && eligible()) {
                                saved = true
                                close()
                            } else failed = true
                            busy = false
                        }
                    }
                }
            }
        }
    }
}

private fun nextPadding(minutes: Int) = LiveRecordRule.padding.let { it[(it.indexOf(minutes) + 1) % it.size] }
