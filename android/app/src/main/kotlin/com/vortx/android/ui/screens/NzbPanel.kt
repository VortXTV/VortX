package com.vortx.android.ui.screens

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import com.vortx.android.R
import com.vortx.android.nzb.NzbPreview
import com.vortx.android.nzb.NzbQuota
import com.vortx.android.ui.components.SurfaceCard
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.glassButtonColors
import java.text.DateFormat
import java.util.Date

@Composable
internal fun NzbQuotaText(quota: NzbQuota?) {
    val color = VortXTheme.colors.textPrimary
    if (quota == null) {
        Text(stringResource(R.string.nzb_quota_unknown), color = VortXTheme.colors.textSecondary)
        return
    }
    when {
        quota.remaining != null && quota.limit != null ->
            Text(stringResource(R.string.nzb_quota_full, quota.remaining, quota.limit), color = color)
        quota.remaining != null -> Text(stringResource(R.string.nzb_quota_remaining, quota.remaining), color = color)
        quota.limit != null -> Text(stringResource(R.string.nzb_quota_limit, quota.limit), color = color)
    }
    fun date(seconds: Long) = DateFormat.getDateTimeInstance(DateFormat.MEDIUM, DateFormat.SHORT).format(Date(seconds * 1_000))
    quota.resetAt?.let { Text(stringResource(R.string.nzb_quota_reset, date(it)), color = color) }
    quota.retryAt?.let { Text(stringResource(R.string.nzb_quota_retry, date(it)), color = color) }
}

@Composable
internal fun NzbPreviewCard() {
    var open by remember { mutableStateOf(false) }
    OutlinedButton(onClick = { open = !open }, modifier = Modifier.fillMaxWidth().testTag("nzb-preview-toggle"),
        colors = glassButtonColors()) {
        Text(stringResource(R.string.nzb_preview_toggle))
    }
    if (!open) return
    var format by remember { mutableStateOf(NzbPreview.DEFAULT) }
    val sample = NzbPreview(stringResource(R.string.nzb_preview_provider), stringResource(R.string.nzb_preview_title),
        stringResource(R.string.nzb_preview_description))
    SurfaceCard(Modifier.fillMaxWidth()) {
        Column(Modifier.fillMaxWidth().padding(VortXTheme.spacing.md),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
            Text(stringResource(R.string.nzb_preview_explain), color = VortXTheme.colors.textSecondary)
            val result = sample.render(format)
            OutlinedTextField(format, { format = it.take(NzbPreview.MAX_LENGTH) },
                modifier = Modifier.fillMaxWidth().testTag("nzb-preview-input"), maxLines = 3,
                label = { Text(stringResource(R.string.nzb_preview_format)) }, isError = result == null)
            Text(result ?: stringResource(R.string.nzb_preview_invalid),
                style = VortXTheme.type.cardTitle, color = VortXTheme.colors.textPrimary,
                modifier = Modifier.testTag(if (result == null) "nzb-preview-invalid" else "nzb-preview-result")
                    .semantics { liveRegion = LiveRegionMode.Polite })
            TextButton(onClick = { format = NzbPreview.DEFAULT }) { Text(stringResource(R.string.nzb_preview_reset)) }
        }
    }
}
