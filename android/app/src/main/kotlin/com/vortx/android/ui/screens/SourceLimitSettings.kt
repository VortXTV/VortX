package com.vortx.android.ui.screens

import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.sources.SourceLimits
import com.vortx.android.sources.SourceMeasure
import com.vortx.android.sources.SourcePreferencesStore
import com.vortx.android.sources.SourceRule
import com.vortx.android.sources.SourceSettingsRevision
import com.vortx.android.sources.sourceLimitViewer

/** Both phone and TV use these same wrapping choice controls. Expanding the editor never sets a limit. */
@Composable
internal fun SourceLimitSettings(store: SourcePreferencesStore) {
    val app = LocalContext.current.applicationContext
    val revision by remember(app) { SourceSettingsRevision.observe(app) }.collectAsStateWithLifecycle()
    val viewer = sourceLimitViewer()
    var limits by remember(viewer, revision) { mutableStateOf(store.limits(viewer)) }
    var failed by remember(viewer) { mutableStateOf(false) }
    var expanded by remember(viewer) { mutableStateOf(false) }
    var target by remember(viewer) { mutableStateOf("movie") }
    var height by remember(viewer) { mutableStateOf(1080) }
    val swarm = target == "swarm"

    SettingsSection(
        title = stringResource(R.string.source_limits_title),
        footer = stringResource(if (!expanded) R.string.source_limits_device else if (swarm)
            R.string.source_limits_swarm_note else R.string.source_limits_file_note),
    ) {
        if (viewer == null) {
            Text(stringResource(R.string.source_limits_unavailable))
            return@SettingsSection
        }
        val displayed = limits
        fun save(next: SourceLimits) {
            failed = !store.saveLimits(viewer, displayed, next)
            limits = store.limits(viewer)
        }
        ToggleRow(
            label = stringResource(R.string.source_limits_editor),
            detail = if (limits.active) pluralStringResource(R.plurals.source_limits_active, limits.count, limits.count)
                else stringResource(R.string.source_limits_none),
            checked = expanded,
            onCheckedChange = { expanded = it },
        )
        if (failed) Text(stringResource(R.string.source_limits_failed))
        if (!expanded) return@SettingsSection
        val marker = stringResource(R.string.source_limits_active_marker)
        fun marked(label: String, type: String, pixels: Int? = null): String =
            if (limits.hasRules(type, pixels)) "$label · $marker" else label

        PickerRow(
            label = stringResource(R.string.source_limits_target),
            options = listOf(
                "movie" to marked(stringResource(R.string.source_limits_movies), "movie"),
                "episode" to marked(stringResource(R.string.source_limits_episodes), "episode"),
                "swarm" to marked(stringResource(R.string.source_limits_waiting), ""),
            ),
            selectedId = target,
            onSelect = { target = it },
        )
        if (swarm) {
            LimitRange(limits, SourceRule(SourceMeasure.SEEDS), ::save)
            LimitRange(limits, SourceRule(SourceMeasure.AGE), ::save)
        } else {
            PickerRow(
                label = stringResource(R.string.source_limits_height),
                options = SourceRule.heights.map { it.toString() to marked("${it}p", target, it) },
                selectedId = height.toString(),
                onSelect = { height = it.toInt() },
            )
            LimitRange(limits, SourceRule(SourceMeasure.SIZE, target, height), ::save)
            LimitRange(limits, SourceRule(SourceMeasure.RATE, target, height), ::save)
        }
        if (limits.active) OptionRow(
            label = stringResource(R.string.source_limits_reset),
            detail = stringResource(R.string.source_limits_reset_detail),
            selected = false,
            onClick = { save(SourceLimits.EMPTY) },
        )
    }
}

@Composable
private fun LimitRange(limits: SourceLimits, rule: SourceRule, save: (SourceLimits) -> Unit) {
    val labels = when (rule.measure) {
        SourceMeasure.SIZE -> R.string.source_limits_size_min to R.string.source_limits_size_max
        SourceMeasure.RATE -> R.string.source_limits_rate_min to R.string.source_limits_rate_max
        SourceMeasure.SEEDS -> R.string.source_limits_seeds_min to R.string.source_limits_seeds_max
        SourceMeasure.AGE -> R.string.source_limits_age_min to R.string.source_limits_age_max
    }
    for (minimum in listOf(true, false)) {
        val other = limits.value(rule, !minimum)
        val choices = rule.measure.steps.filter { other == null || if (minimum) it <= other else it >= other }
        PickerRow(
            label = stringResource(if (minimum) labels.first else labels.second),
            options = listOf("" to stringResource(R.string.source_limits_any)) + choices.map { n ->
                val label = if (rule.measure == SourceMeasure.AGE)
                    pluralStringResource(R.plurals.source_limits_days, n, n)
                else "$n ${rule.measure.unit}".trimEnd()
                n.toString() to label
            },
            selectedId = limits.value(rule, minimum)?.toString().orEmpty(),
            onSelect = { save(limits.change(rule, minimum, it.toIntOrNull())) },
        )
    }
}
