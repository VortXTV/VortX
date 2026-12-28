package com.vortx.android.advisories

import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import com.vortx.android.ui.keyedContent
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.vortx.android.R
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.vortxGlassPanel
import com.vortx.android.ui.tv.TvFilterChip
import com.vortx.android.ui.viewmodel.DetailViewModel

internal val AdvisoryCategory.word get() = when (this) {
    AdvisoryCategory.VIOLENCE -> R.string.advisory_violence
    AdvisoryCategory.SEX -> R.string.advisory_sex
    AdvisoryCategory.LANGUAGE -> R.string.advisory_language
    AdvisoryCategory.SUBSTANCES -> R.string.advisory_substances
    AdvisoryCategory.FRIGHTENING -> R.string.advisory_frightening
}

internal val Severity.word get() = when (this) {
    Severity.MILD -> R.string.advisory_mild
    Severity.MODERATE -> R.string.advisory_moderate
    Severity.SEVERE -> R.string.advisory_severe
}

@Composable
internal fun AdvisoryControl(
    viewModel: DetailViewModel, detail: MetaDetail, selectedEpisodeId: String?, tv: Boolean,
    manual: () -> Boolean, viewer: AdvisoryViewer?, modifier: Modifier = Modifier,
) {
    val lifecycle by LocalLifecycleOwner.current.lifecycle.currentStateFlow.collectAsState()
    if (lifecycle != Lifecycle.State.RESUMED || !viewModel.canReviewAdvisories(detail)) return
    if (viewer == null) return
    val title = remember(detail.id, detail.type) { AdvisorySubject.title(detail.type.id, detail.id) } ?: return
    val series = detail.type == MediaType.SERIES
    val episode = remember(detail, selectedEpisodeId) {
        if (!series) return@remember null
        val id = selectedEpisodeId ?: viewModel.primaryEpisode()?.first?.id ?: return@remember null
        detail.videos.singleOrNull { it.id == id }?.takeIf { it.hasExplicitSeason && it.hasExplicitEpisode }
    }
    val target = remember(title, episode) {
        episode?.let { AdvisorySubject.episode(detail.id, it.id, it.season, it.episode) }
    }
    keyedContent(viewModel, viewer, title, target, selectedEpisodeId) {
        var open by remember { mutableStateOf(false) }
        var triggerRestore by remember { mutableStateOf(false) }
        val trigger = remember { FocusRequester() }
        fun current() = viewer.current() && viewModel.canReviewAdvisories(detail) &&
            viewModel.selectedEpisodeId.value == selectedEpisodeId
        AdvisoryChip(tv, stringResource(R.string.advisory_title), modifier = modifier.focusRequester(trigger), dialog = false) {
            if (current() && manual() && current()) open = true
        }
        if (open && current()) {
            val original = remember { viewer.read(setOfNotNull(title, target)) }
            val close = { triggerRestore = true; open = false }
            Dialog(onDismissRequest = close, properties = DialogProperties(
                usePlatformDefaultWidth = false, securePolicy = SecureFlagPolicy.SecureOn,
            )) {
                val labels = buildMap {
                    put(title, stringResource(if (series) R.string.advisory_series else R.string.advisory_movie))
                    if (target != null && episode != null)
                        put(target, stringResource(R.string.advisory_episode, episode.season, episode.episode))
                }
                AdvisoryDialog(tv, original, labels, detail.contentAdvisories, series && target == null, close) { next ->
                    original != null && current() && viewer.save(original, next, ::current)
                }
            }
            return@keyedContent
        }
        LaunchedEffect(open) {
            if (triggerRestore && current()) {
                withFrameNanos { }
                try { trigger.requestFocus() } catch (_: IllegalStateException) { /* Trigger scrolled out. */ }
                triggerRestore = false
            }
        }
    }
}

private enum class AdvisoryPage { OVERVIEW, OPTIONS, PERSONAL }

@Composable
private fun AdvisoryDialog(
    tv: Boolean, original: AdvisorySnapshot?, labels: Map<AdvisorySubject, String>, metadata: ContentAdvisories?,
    episodeMissing: Boolean, close: () -> Unit, save: (AdvisorySnapshot) -> Boolean,
) {
    var draft by remember { mutableStateOf(original ?: AdvisorySnapshot(AdvisorySettings(), emptyMap())) }
    var failed by remember { mutableStateOf(original == null) }
    var page by remember { mutableStateOf(AdvisoryPage.OVERVIEW) }
    var subject by remember { mutableStateOf(labels.keys.last()) }
    var reveal by remember(subject, page) { mutableStateOf(false) }
    val settings = draft.settings
    val dirty = draft != original
    val valid = !settings.enabled || settings.categories.isNotEmpty()
    val entry = remember { FocusRequester() }
    val gap = Arrangement.spacedBy(8.dp)
    Column(Modifier.padding(12.dp).widthIn(max = 620.dp).fillMaxWidth().vortxGlassPanel(VortXShapes.card)
        .padding(20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Text(stringResource(R.string.advisory_title), style = VortXTheme.type.sectionTitle,
            color = VortXTheme.colors.textPrimary, modifier = Modifier.semantics { heading() })
        Column(Modifier.weight(1f, fill = false).verticalScroll(rememberScrollState()), verticalArrangement = gap) {
            if (failed) {
                AdvisoryNote(stringResource(R.string.advisory_failed))
            } else {
                AdvisoryNote(stringResource(R.string.advisory_description))
                AdvisoryChip(tv, stringResource(if (settings.enabled) R.string.advisory_disable else R.string.advisory_enable),
                    modifier = Modifier.focusRequester(entry)) {
                    draft = draft.copy(settings = settings.copy(enabled = !settings.enabled))
                    page = AdvisoryPage.OVERVIEW
                    reveal = false
                }
                if (settings.enabled) {
                    FlowRow(horizontalArrangement = gap, verticalArrangement = gap) {
                        AdvisoryChip(tv, stringResource(R.string.advisory_overview), page == AdvisoryPage.OVERVIEW) {
                            page = AdvisoryPage.OVERVIEW
                        }
                        AdvisoryChip(tv, stringResource(R.string.advisory_options), page == AdvisoryPage.OPTIONS) {
                            page = AdvisoryPage.OPTIONS
                        }
                        AdvisoryChip(tv, stringResource(R.string.advisory_edit), page == AdvisoryPage.PERSONAL) {
                            page = AdvisoryPage.PERSONAL
                        }
                    }
                    if (page == AdvisoryPage.OPTIONS) {
                        AdvisoryOptions(tv, settings) { draft = draft.copy(settings = it) }
                    } else {
                        if (labels.size > 1) FlowRow(horizontalArrangement = gap, verticalArrangement = gap) {
                            labels.forEach { (item, label) ->
                                AdvisoryChip(tv, label, item == subject) { subject = item }
                            }
                        } else if (episodeMissing) {
                            AdvisoryNote(stringResource(R.string.advisory_episode_unavailable))
                            AdvisoryNote(stringResource(R.string.advisory_series))
                        }
                        val guide = draft.guides[subject].orEmpty()
                        if (page == AdvisoryPage.PERSONAL) {
                            if (!reveal && original?.guides?.get(subject)?.values?.any { it.spoiler } == true) {
                                AdvisoryNote(stringResource(R.string.advisory_spoilers_hidden))
                                AdvisoryChip(tv, stringResource(R.string.advisory_spoilers_show)) { reveal = true }
                            } else PersonalGuide(tv, guide) {
                                draft = draft.copy(guides = draft.guides + (subject to it))
                            }
                        } else {
                            val values = metadata?.get(subject).orEmpty()
                            val rows = settings.copy(spoilers = reveal).present(values, guide)
                            val covered = rows.filterNot { it.hidden }
                            for (row in covered) {
                                val value = row.severity?.let { severity ->
                                    stringResource(R.string.advisory_pair, stringResource(severity.word),
                                        stringResource(if (row.personal) R.string.advisory_personal else R.string.advisory_metadata))
                                } ?: stringResource(R.string.advisory_unavailable)
                                AdvisoryNote(stringResource(R.string.advisory_pair, stringResource(row.category.word), value))
                            }
                            if (reveal || rows.any { it.hidden }) {
                                AdvisoryChip(tv, stringResource(if (reveal) R.string.advisory_spoilers_hide
                                    else R.string.advisory_spoilers_show), reveal) { reveal = !reveal }
                            }
                        }
                    }
                    if (!valid) AdvisoryNote(stringResource(R.string.advisory_select_one))
                }
            }
        }
        FlowRow(horizontalArrangement = gap, verticalArrangement = gap) {
            AdvisoryChip(tv, stringResource(if (dirty && !failed) R.string.advisory_cancel else R.string.advisory_close),
                modifier = if (failed) Modifier.focusRequester(entry) else Modifier) { close() }
            if (dirty && !failed) AdvisoryChip(tv, stringResource(R.string.advisory_save), enabled = valid) {
                if (save(draft)) close() else failed = true
            }
        }
    }
    LaunchedEffect(failed) {
        withFrameNanos { }
        try { entry.requestFocus() } catch (_: IllegalStateException) { /* Dialog already closed. */ }
    }
}

@Composable
private fun AdvisoryOptions(tv: Boolean, settings: AdvisorySettings, change: (AdvisorySettings) -> Unit) {
    val gap = Arrangement.spacedBy(8.dp)
    AdvisoryNote(stringResource(R.string.advisory_categories))
    FlowRow(verticalArrangement = gap, horizontalArrangement = gap) {
        AdvisoryCategory.entries.forEach { item ->
            val selected = item in settings.categories
            AdvisoryChip(tv, stringResource(item.word), selected) {
                change(settings.copy(categories = if (selected) settings.categories - item else settings.categories + item))
            }
        }
    }
    AdvisoryNote(stringResource(R.string.advisory_duration))
    FlowRow(verticalArrangement = gap, horizontalArrangement = gap) {
        AdvisorySettings.durations.forEach { seconds ->
            AdvisoryChip(tv, if (seconds == 0) stringResource(R.string.advisory_detail_only)
                else stringResource(R.string.advisory_seconds, seconds), seconds == settings.seconds) {
                change(settings.copy(seconds = seconds))
            }
        }
    }
    AdvisoryChip(tv, stringResource(R.string.advisory_spoilers_playback), settings.spoilers) {
        change(settings.copy(spoilers = !settings.spoilers))
    }
}

@Composable
private fun PersonalGuide(tv: Boolean, guide: AdvisoryGuide, change: (AdvisoryGuide) -> Unit) {
    AdvisoryNote(stringResource(R.string.advisory_personal_help))
    AdvisoryCategory.entries.forEach { category ->
        val value = guide[category]
        val label = stringResource(category.word)
        Text(label, style = VortXTheme.type.cardTitle, color = VortXTheme.colors.textPrimary,
            modifier = Modifier.semantics { heading() })
        FlowRow(verticalArrangement = Arrangement.spacedBy(8.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            AdvisoryChip(tv, stringResource(R.string.advisory_clear), state = label, enabled = value != null) {
                change(guide - category)
            }
            Severity.entries.forEach { severity ->
                AdvisoryChip(tv, stringResource(severity.word), value?.severity == severity, state = label) {
                    change(guide + (category to AdvisoryValue(severity, value?.spoiler == true)))
                }
            }
            if (value != null) AdvisoryChip(tv, stringResource(R.string.advisory_spoiler_mark), value.spoiler, state = label) {
                change(guide + (category to value.copy(spoiler = !value.spoiler)))
            }
        }
    }
}

@Composable
private fun AdvisoryNote(text: String) {
    Text(text, style = VortXTheme.type.body, color = VortXTheme.colors.textPrimary)
}

@Composable
private fun AdvisoryChip(
    tv: Boolean, label: String, selected: Boolean = false, modifier: Modifier = Modifier, enabled: Boolean = true,
    state: String? = null, dialog: Boolean = true, click: () -> Unit,
) {
    if (tv) TvFilterChip(label, selected, click, modifier, state, enabled, dialog = dialog)
    else {
        var focused by remember { mutableStateOf(false) }
        Chip(label, selected, click, modifier.heightIn(min = 48.dp).onFocusChanged { focused = it.isFocused }
            .then(if (focused) Modifier.border(2.dp, VortXTheme.colors.textPrimary, VortXShapes.pill) else Modifier),
            enabled = enabled, stateDescription = state, dialog = dialog)
    }
}
