package com.vortx.android.ui.screens

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.compose.foundation.layout.Column
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import com.vortx.android.R
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.isAddonWebPage
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvAddonActionButton

/** Never put the link in a title, clipboard, saved state or error string. */
internal fun openAddonPage(context: Context, value: String): Boolean {
    if (!isAddonWebPage(value)) return false
    val intent = Intent(Intent.ACTION_VIEW, Uri.parse(value))
        .addCategory(Intent.CATEGORY_BROWSABLE)
        .addFlags(Intent.FLAG_ACTIVITY_NO_HISTORY or Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS)
    return try {
        context.startActivity(intent)
        true
    } catch (_: ActivityNotFoundException) {
        false
    } catch (_: SecurityException) {
        false
    }
}

@Composable
internal fun AddonBrowserButton(label: String, tv: Boolean, open: () -> Boolean) {
    var failed by remember { mutableStateOf(false) }
    val click = { failed = !open() }
    Column(horizontalAlignment = Alignment.CenterHorizontally) {
        if (tv) TvAddonActionButton(label, click)
        else Chip(label, selected = true, onClick = click)
        if (failed) Text(
            stringResource(R.string.addon_browser_failed),
            modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
            style = VortXTheme.type.body.copy(color = VortXTheme.colors.textPrimary),
        )
    }
}
