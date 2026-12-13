package com.vortx.android.ui.components

import android.content.Context
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.vortx.android.R
import com.vortx.android.catalog.SpokenLanguagesClient
import com.vortx.android.config.RemoteConfig
import com.vortx.android.model.StreamGroup
import com.vortx.android.singularity.LanguageIndexClient
import com.vortx.android.singularity.TitleLanguageObservations
import com.vortx.android.sources.VerifiedTrackFactsStore
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.vortxGlassChip
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext

/** Phone detail page: one scrolling row, as many languages as a title has (Apple's iPhone limit). */
const val TITLE_LANGUAGE_CHIPS_PHONE_LIMIT = 24

/** TV detail page: two short rows at most, read from the sofa (Apple TV's limit). */
const val TITLE_LANGUAGE_CHIPS_TV_LIMIT = 8

/** Apple TV wraps the chips four to a row. */
private const val TV_CHIPS_PER_ROW = 4

/** Sources arrive add-on by add-on; settle before working the row out again (Apple's 400 ms). */
private const val SOURCE_SETTLE_MS = 400L

/** What TMDB and the community said about one title, asked once per title. */
private data class TitleLanguageWitnesses(
    val availability: LanguageIndexClient.LanguageAvailability?,
    val spoken: Set<String>?,
)

/**
 * The "Also available in" languages for a title page, on phone and TV alike.
 *
 * Once per title, and only while the language index feature is on, it asks the community index
 * ([LanguageIndexClient.fetch]) and TMDB's spoken languages ([SpokenLanguagesClient]) together, and waits for both
 * so the row never shows a language and then takes it away. Then, each time more sources arrive (settled for
 * [SOURCE_SETTLE_MS]) and each time the page comes back into view (a file may have just been played), it reads the
 * sources: a file this device played speaks through its verified tracks, every other source through its name
 * ([TitleLanguageObservations]). The row is Apple's `verifiedAvailabilityChips`, and the name claims are told to
 * the index (deduplicated, only with the community switch on) on the app's own scope, so a send is never cut off
 * by the page.
 *
 * Only a real IMDb title id has a row. [groups] null means the sources are not in yet.
 */
@Composable
fun rememberTitleLanguageChips(
    titleId: String?,
    isSeries: Boolean,
    groups: List<StreamGroup>?,
    limit: Int,
): List<LanguageIndexClient.Chip> {
    val appContext = LocalContext.current.applicationContext
    val contentKey = remember(titleId) { LanguageIndexClient.titleContentKey(titleId) }
    var chips by remember(contentKey) { mutableStateOf(emptyList<LanguageIndexClient.Chip>()) }
    var witnesses by remember(contentKey) { mutableStateOf<TitleLanguageWitnesses?>(null) }
    val currentGroups by rememberUpdatedState(groups.orEmpty())
    val streamCount = groups?.sumOf { it.streams.size } ?: 0
    val returns = rememberResumeCount()

    LaunchedEffect(contentKey, isSeries) {
        val key = contentKey ?: return@LaunchedEffect
        if (!LanguageIndexClient.isEnabled) return@LaunchedEffect
        witnesses = withContext(Dispatchers.IO) {
            coroutineScope {
                val availability = async { quietly { LanguageIndexClient.fetch(appContext, key) } }
                val spoken = async { quietly { SpokenLanguagesClient.spokenLanguages(titleId, isSeries) } }
                TitleLanguageWitnesses(availability.await(), spoken.await())
            }
        }
    }

    LaunchedEffect(contentKey, witnesses, streamCount, returns, limit) {
        val key = contentKey ?: return@LaunchedEffect
        val known = witnesses ?: return@LaunchedEffect
        if (streamCount > 0) delay(SOURCE_SETTLE_MS)
        val sources = currentGroups
        val (row, observed) = withContext(Dispatchers.IO) { titleLanguageRow(appContext, sources, known, limit) }
        chips = row
        if (observed.claimedAudio.isNotEmpty() || observed.claimedSub.isNotEmpty()) {
            LanguageIndexClient.contributeLater(
                appContext,
                key,
                observed.claimedAudio,
                observed.claimedSub,
                LanguageIndexClient.PROVENANCE_NAME,
            )
        }
    }
    return chips
}

/** The row for the listed sources, read against one snapshot of the verified track facts. */
private fun titleLanguageRow(
    context: Context,
    groups: List<StreamGroup>,
    witnesses: TitleLanguageWitnesses,
    limit: Int,
): Pair<List<LanguageIndexClient.Chip>, TitleLanguageObservations> {
    val facts = VerifiedTrackFactsStore.shared(context).snapshot()
    val observed = TitleLanguageObservations.from(groups) { facts.facts(it) }
    val row = LanguageIndexClient.verifiedAvailabilityChips(
        observedAudio = observed.claimedAudio,
        observedSub = observed.claimedSub,
        availability = witnesses.availability,
        tmdbSpoken = witnesses.spoken,
        minSeen = RemoteConfig.current().langIndexMinSeen,
        limit = limit,
        verifiedAudio = observed.verifiedAudio,
        verifiedSub = observed.verifiedSub,
    )
    return row to observed
}

/** How many times the page has come (back) into view: returning from the player re-reads the played facts. */
@Composable
private fun rememberResumeCount(): Int {
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    var resumes by remember(lifecycle) { mutableIntStateOf(0) }
    DisposableEffect(lifecycle) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) resumes += 1
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }
    return resumes
}

/** A best-effort read: any failure is no answer, never a crash; leaving the page still cancels. */
private suspend fun <T> quietly(block: suspend () -> T?): T? = try {
    block()
} catch (cancelled: CancellationException) {
    throw cancelled
} catch (_: Exception) {
    null
}

/**
 * "Also available in" and the languages, display only, matching Apple's row: the eyebrow heading, then one glass
 * pill per language. Nothing here takes a tap or a remote's focus, so the row never adds a D-pad stop on TV. TalkBack
 * reads the whole row once ("Also available in: English, Korean, French") instead of a pill at a time. Nothing
 * moves, so Reduce Motion has nothing to calm.
 *
 * Phone ([tv] false): one horizontally scrolling row, small pills. TV: rows of [TV_CHIPS_PER_ROW], larger pills.
 */
@OptIn(ExperimentalLayoutApi::class)
@Composable
fun TitleLanguageChipRow(
    chips: List<LanguageIndexClient.Chip>,
    tv: Boolean,
    modifier: Modifier = Modifier,
    horizontalPadding: Dp = 0.dp,
) {
    if (chips.isEmpty()) return
    val heading = stringResource(R.string.title_languages_heading)
    val spoken = stringResource(R.string.title_languages_spoken, chips.joinToString(", ") { it.label })
    val gap = VortXTheme.spacing.xs
    Column(
        modifier = modifier.clearAndSetSemantics { contentDescription = spoken },
        verticalArrangement = Arrangement.spacedBy(gap),
    ) {
        Text(
            text = heading,
            style = VortXTheme.type.eyebrow.copy(color = VortXTheme.colors.textTertiary),
            modifier = Modifier.padding(horizontal = horizontalPadding),
        )
        if (tv) {
            FlowRow(
                modifier = Modifier.padding(horizontal = horizontalPadding),
                horizontalArrangement = Arrangement.spacedBy(gap),
                verticalArrangement = Arrangement.spacedBy(gap),
                maxItemsInEachRow = TV_CHIPS_PER_ROW,
            ) {
                chips.forEach { LanguagePill(it.label, horizontal = 16.dp, vertical = 8.dp) }
            }
        } else {
            LazyRow(
                contentPadding = PaddingValues(horizontal = horizontalPadding),
                horizontalArrangement = Arrangement.spacedBy(gap),
            ) {
                items(chips, key = { it.code }) { LanguagePill(it.label, horizontal = 10.dp, vertical = 5.dp) }
            }
        }
    }
}

/** One language: the shared glass pill, never selected, the label in the secondary text colour. */
@Composable
private fun LanguagePill(label: String, horizontal: Dp, vertical: Dp) {
    Text(
        text = label,
        style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary),
        maxLines = 1,
        modifier = Modifier
            .vortxGlassChip(selected = false)
            .padding(horizontal = horizontal, vertical = vertical),
    )
}
