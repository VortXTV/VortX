package com.vortx.android.ui.components

import android.content.res.Resources
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.debrid.DebridKeys
import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.profile.ProfileStore
import com.vortx.android.sources.SourceAudio
import com.vortx.android.sources.SourceFit
import com.vortx.android.sources.SourceGuideIndex
import com.vortx.android.sources.SourceObservation
import com.vortx.android.sources.SourceObservations
import com.vortx.android.sources.SourcePreferencesStore
import com.vortx.android.sources.SourcePrefsSnapshot
import com.vortx.android.sources.SourceRoute
import com.vortx.android.sources.SourceWeight
import com.vortx.android.sources.permitsShortlist
import com.vortx.android.sources.sourceProviderCount
import java.util.IdentityHashMap
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext

internal class SourceGuidePresentation(
    private val resources: Resources,
    private val index: SourceGuideIndex?,
    private val history: SourceObservations.View?,
    val compatibleOnly: Boolean,
    val showExplanations: Boolean,
    val toggle: () -> Unit,
) {
    val button: String get() = resources.getString(if (compatibleOnly) R.string.source_guide_show_all else R.string.source_guide_filter)
    val checking: Boolean get() = index == null
    fun permitsShortlist(row: StreamSource) = index?.permitsShortlist(row) == true
    fun accepts(row: StreamSource) = !compatibleOnly || index?.get(row)?.fit == SourceFit.MATCH

    @Composable
    fun matching(groups: List<StreamGroup>?): List<StreamGroup>? =
        if (groups == null || !compatibleOnly) groups else remember(index, groups) { index?.filter(groups, true) }

    fun providers(groups: List<StreamGroup>): String {
        val count = sourceProviderCount(groups)
        return resources.getQuantityString(R.plurals.source_guide_providers, count, count)
    }

    // A running player can recompose many times a second. Format once per row and receipt revision.
    private val labels = IdentityHashMap<StreamSource, String>()

    fun explain(row: StreamSource, watch: Boolean = false): String {
        if (!showExplanations) return ""
        val detail = labels.getOrPut(row) { describe(row) }
        if (!watch) return detail
        return listOf(resources.getString(R.string.source_guide_watch), StreamRanking.watchLabel(row), detail)
            .filter { it.isNotBlank() && it != "Other" }.joinToString(" · ")
    }

    private fun describe(row: StreamSource): String = buildList {
        fun reason(id: Int) { add(resources.getString(id)) }
        when (history?.get(row)) {
            SourceObservation.LAST_PLAYED -> reason(R.string.source_guide_started)
            SourceObservation.PLAYED -> reason(R.string.source_guide_played)
            SourceObservation.STALLED -> reason(R.string.source_guide_stalled)
            SourceObservation.WRONG_LENGTH -> reason(R.string.source_guide_short)
            SourceObservation.FAILED -> reason(R.string.source_guide_failed)
            SourceObservation.OPEN_FAILED -> reason(R.string.source_guide_open_failed)
            null -> Unit
        }
        val result = index?.get(row) ?: return@buildList
        reason(when (result.fit) {
            SourceFit.MATCH -> R.string.source_guide_match
            SourceFit.UNKNOWN -> R.string.source_guide_unknown
            SourceFit.NO_DECODER -> R.string.source_guide_decoder
            SourceFit.SIZE_LIMIT -> R.string.source_guide_size
            SourceFit.DISPLAY_LIMIT -> R.string.source_guide_display
        })
        if (result.confirmedCache) reason(R.string.source_guide_cache) else when (result.route) {
            SourceRoute.DIRECT -> reason(R.string.source_guide_direct)
            SourceRoute.SERVER -> reason(R.string.source_guide_server)
            SourceRoute.USENET -> reason(R.string.source_guide_usenet)
            SourceRoute.TORRENT -> reason(R.string.source_guide_torrent)
            SourceRoute.REPORTED_CACHE -> reason(R.string.source_guide_reported)
            SourceRoute.OTHER -> Unit
        }
        when (result.weight) {
            SourceWeight.ADDON_ORDER -> reason(R.string.source_guide_addon)
            SourceWeight.PREFERRED -> reason(R.string.source_guide_preferred)
            SourceWeight.AVOID -> reason(R.string.source_guide_avoid)
            SourceWeight.NORMAL -> Unit
        }
        when (result.audio) {
            SourceAudio.LANGUAGE_HINT -> reason(R.string.source_guide_audio)
            SourceAudio.OTHER_LANGUAGE -> reason(R.string.source_guide_other_audio)
            SourceAudio.UNKNOWN -> reason(R.string.source_guide_no_audio)
            SourceAudio.NONE -> Unit
        }
        if (result.subtitlesListed) reason(R.string.source_guide_captions)
    }.joinToString(" · ")
}

@Composable
internal fun showSourceExplanations(): Boolean {
    val context = LocalContext.current.applicationContext
    return remember(context) { SourcePreferencesStore(context) }.showSourceExplanations
}

@Composable
internal fun rememberSourceGuide(
    scope: Any, groups: List<StreamGroup>, prefs: SourcePrefsSnapshot, revision: Long, observations: SourceObservations?,
): SourceGuidePresentation {
    val resources = LocalContext.current.resources
    val display = LocalView.current.display
    val configuration = LocalConfiguration.current
    val profiles = ProfileStore.sharedOrNull()
    val access = profiles?.preparedPlaybackAccess
    val roster = profiles?.pickerRoster?.collectAsStateWithLifecycle()?.value
    val lifetime = rememberSourceCountRevision(revision)
    var compatibleOnly by remember(scope, access, revision) { mutableStateOf(false) }
    val slot = remember(lifetime, scope, access, roster, SourceFilterRows(groups), prefs.cacheTag, display, configuration) {
        mutableStateOf<SourceGuideIndex?>(null)
    }
    LaunchedEffect(slot) {
        val next = withContext(Dispatchers.Default) {
            val device = sourceDeviceVideo(display)
            SourceGuideIndex(groups.flatMap { it.streams }, prefs, device, revision) { ensureActive() }
        }
        ensureActive()
        if (profiles?.preparedPlaybackAccess === access && profiles?.pickerRoster?.value === roster &&
            DebridKeys.credentialRevision.value == revision) slot.value = next
    }
    val event = observations?.changes?.collectAsStateWithLifecycle()?.value
    var expiry by remember(observations, lifetime, event) { mutableStateOf(0) }
    val history = remember(slot, roster, event, expiry) { observations?.view() }
    LaunchedEffect(history) {
        val remaining = history?.nextExpiryMs ?: return@LaunchedEffect
        delay(remaining)
        expiry++
    }
    val showExplanations = showSourceExplanations()
    return remember(slot, slot.value, history, compatibleOnly, showExplanations) {
        SourceGuidePresentation(resources, slot.value, history, compatibleOnly, showExplanations) { compatibleOnly = !compatibleOnly }
    }
}
