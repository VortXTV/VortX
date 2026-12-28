package com.vortx.android.ui.screens

import androidx.annotation.StringRes
import androidx.compose.foundation.border
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.vortx.android.R
import com.vortx.android.nzb.NzbIndexerCapabilities
import com.vortx.android.nzb.NzbIndexerRefusal
import com.vortx.android.nzb.NzbIndexerTestOutcome
import com.vortx.android.nzb.NzbIndexerTestReport
import com.vortx.android.nzb.nzbTestSeconds
import com.vortx.android.ui.theme.VortXTheme

/** The indexer test's words, in res/values/strings_usenet_test.xml; the same lines Apple shows. */
internal object NzbIndexerTestCopy {
    @StringRes fun headline(outcome: NzbIndexerTestOutcome): Int = when (outcome) {
        is NzbIndexerTestOutcome.Working -> R.string.usenet_test_working
        is NzbIndexerTestOutcome.SearchRefused -> R.string.usenet_test_search_refused
        is NzbIndexerTestOutcome.Refused -> when (outcome.refusal) {
            NzbIndexerRefusal.Key -> R.string.usenet_test_refused_key
            NzbIndexerRefusal.Suspended -> R.string.usenet_test_refused_suspended
            NzbIndexerRefusal.NotAllowed -> R.string.usenet_test_refused_not_allowed
            NzbIndexerRefusal.ApiDisabled -> R.string.usenet_test_refused_api_disabled
            NzbIndexerRefusal.RequestLimit -> R.string.usenet_test_refused_request_limit
            NzbIndexerRefusal.DownloadLimit -> R.string.usenet_test_refused_download_limit
            is NzbIndexerRefusal.Other -> R.string.usenet_test_refused_other
        }
        NzbIndexerTestOutcome.NotNewznab -> R.string.usenet_test_not_newznab
        is NzbIndexerTestOutcome.ServerTrouble -> R.string.usenet_test_server_trouble
        is NzbIndexerTestOutcome.UnexpectedAnswer -> R.string.usenet_test_unexpected_answer
        is NzbIndexerTestOutcome.Blocked -> R.string.usenet_test_blocked
        NzbIndexerTestOutcome.Unreachable -> R.string.usenet_test_unreachable
        NzbIndexerTestOutcome.TimedOut -> R.string.usenet_test_timed_out
        NzbIndexerTestOutcome.Insecure -> R.string.usenet_test_insecure
        NzbIndexerTestOutcome.Redirected -> R.string.usenet_test_redirected
        NzbIndexerTestOutcome.InvalidAddress -> R.string.usenet_test_invalid_address
        NzbIndexerTestOutcome.MissingKey -> R.string.usenet_test_missing_key
        NzbIndexerTestOutcome.SavedKeyOtherSite -> R.string.usenet_test_saved_key_other_site
        NzbIndexerTestOutcome.ProfileChanged -> R.string.usenet_test_profile_changed
    }

    /** The refusal code or HTTP status the line names, if any. */
    fun headlineArgs(outcome: NzbIndexerTestOutcome): Array<Any> = listOfNotNull<Any>(outcome.code, outcome.status).toTypedArray()

    @StringRes fun capabilities(capabilities: NzbIndexerCapabilities): Int = when {
        capabilities.movieSearch && capabilities.tvSearch -> R.string.usenet_test_capabilities_both
        capabilities.movieSearch -> R.string.usenet_test_capabilities_movie_only
        capabilities.tvSearch -> R.string.usenet_test_capabilities_tv_only
        else -> R.string.usenet_test_capabilities_neither
    }
}

/**
 * What happened in plain words, which searches the indexer lists, and how long the test took. TalkBack reads it
 * as soon as it arrives (a polite live region over one merged node), and Android TV focus can land on it to read
 * it again, with the same accent ring other settings actions show when focused.
 */
@Composable
internal fun NzbIndexerTestResult(report: NzbIndexerTestReport, modifier: Modifier = Modifier) {
    val outcome = report.outcome
    val headline = stringResource(NzbIndexerTestCopy.headline(outcome), *NzbIndexerTestCopy.headlineArgs(outcome))
    val capabilities = outcome.capabilities?.let { stringResource(NzbIndexerTestCopy.capabilities(it)) }
    val timeTaken = report.elapsedMs?.let { stringResource(R.string.usenet_test_time_taken, nzbTestSeconds(it)) }
    val tint = if (outcome.isSuccess) VortXTheme.colors.accentBright else VortXTheme.colors.danger
    var focused by remember { mutableStateOf(false) }
    val focusColor = VortXTheme.colors.accentBright
    Row(
        modifier = modifier
            .fillMaxWidth()
            .semantics(mergeDescendants = true) { liveRegion = LiveRegionMode.Polite }
            .onFocusChanged { focused = it.isFocused }
            .then(if (focused) Modifier.border(3.dp, focusColor, VortXTheme.shapes.control) else Modifier)
            .focusable()
            .padding(VortXTheme.spacing.xs),
        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
        verticalAlignment = Alignment.Top,
    ) {
        Icon(if (outcome.isSuccess) Icons.Filled.CheckCircle else Icons.Filled.Warning, contentDescription = null, tint = tint)
        Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
            Text(headline, color = if (outcome.isSuccess) VortXTheme.colors.textPrimary else VortXTheme.colors.danger)
            capabilities?.let { Text(it, color = VortXTheme.colors.textSecondary) }
            timeTaken?.let { Text(it, color = VortXTheme.colors.textSecondary) }
            report.quota?.let { NzbQuotaText(it) }
        }
    }
}
