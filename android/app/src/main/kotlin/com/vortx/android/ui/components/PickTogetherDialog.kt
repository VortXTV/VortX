package com.vortx.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.systemBarsPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.vortx.android.R
import com.vortx.android.foryou.ForYouGenre
import com.vortx.android.foryou.ForYouText
import com.vortx.android.home.GroupMatch
import com.vortx.android.home.GroupMaturity
import com.vortx.android.home.GroupMood
import com.vortx.android.home.GroupPool
import com.vortx.android.home.GroupRound
import com.vortx.android.home.GroupTitle
import com.vortx.android.home.GroupVote
import com.vortx.android.model.MediaType
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvFilterChip
import kotlinx.coroutines.launch

@Composable
private fun GroupMood.label() = stringResource(when (this) {
    GroupMood.ANY -> R.string.group_mood_any
    GroupMood.UPBEAT -> R.string.group_mood_upbeat
    GroupMood.ADVENTUROUS -> R.string.group_mood_adventurous
    GroupMood.SUSPENSEFUL -> R.string.group_mood_suspenseful
    GroupMood.HEARTFELT -> R.string.group_mood_heartfelt
})

@Composable
internal fun GroupButton(
    label: String, tv: Boolean, selected: Boolean = false, modifier: Modifier = Modifier, onClick: () -> Unit,
) {
    val target = modifier.heightIn(min = 48.dp)
    if (tv && !VortXTheme.reducedMotion) {
        TvFilterChip(label, selected, onClick, target, dialog = true)
    } else {
        var focused by remember { mutableStateOf(false) }
        val outline = if (focused) Modifier.border(3.dp, VortXTheme.colors.textPrimary, VortXShapes.pill) else Modifier
        Chip(label, selected, onClick, target.onFocusChanged { focused = it.isFocused }.then(outline), dialog = true)
    }
}

@Composable
private fun Choices(content: @Composable () -> Unit) {
    FlowRow(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp)) { content() }
}

@Composable
private fun Heading(text: String) {
    Text(text, style = VortXTheme.type.sectionTitle, modifier = Modifier.semantics { heading() })
}

@Composable
private fun formatLabel(preference: MediaType?) = stringResource(when (preference) {
    MediaType.MOVIE -> R.string.group_movie
    MediaType.SERIES -> R.string.group_series
    else -> R.string.group_either
})

@Composable
private fun VoteControls(
    tv: Boolean, round: GroupRound, labels: ForYouText, first: FocusRequester, change: (GroupRound) -> Unit,
) {
    val vote = round.votes[round.index]
    fun update(value: GroupVote) = change(round.choose(value))
    if (round.index == 0) {
        Text(stringResource(R.string.group_private), style = VortXTheme.type.body)
        Heading(stringResource(R.string.group_people))
        Choices {
            for (count in 2..6) {
                val modifier = Modifier.testTag("group-people-$count")
                GroupButton(count.toString(), tv, count == round.votes.size,
                    if (count == 2) modifier.focusRequester(first) else modifier) { change(round.resize(count)) }
            }
        }
    }
    Heading(stringResource(R.string.group_format))
    Choices {
        for (type in listOf(null, MediaType.MOVIE, MediaType.SERIES)) {
            val modifier = if (round.index > 0 && type == null) Modifier.focusRequester(first) else Modifier
            GroupButton(formatLabel(type), tv, type == vote.prefer, modifier) { update(vote.copy(prefer = type)) }
        }
    }
    Heading(stringResource(R.string.group_mood))
    Choices {
        for (mood in GroupMood.entries) {
            GroupButton(mood.label(), tv, vote.mood == mood, Modifier.testTag("group-mood-" + mood.name)) {
                update(vote.copy(mood = mood))
            }
        }
    }
    if (vote.mood != GroupMood.ANY) {
        val tags = vote.mood.genres
        Text(stringResource(R.string.group_mood_hint, labels.genre(tags.first()), labels.genre(tags.last())),
            style = VortXTheme.type.body)
    }
    Heading(stringResource(R.string.group_runtime))
    Choices {
        for (minutes in listOf(null, 30, 60, 90, 120, 150, 180)) {
            val label = if (minutes == null) stringResource(R.string.group_no_limit)
                else stringResource(R.string.group_minutes, minutes)
            GroupButton(label, tv, minutes == vote.minutes, Modifier.testTag("group-time-$minutes")) {
                update(vote.copy(minutes = minutes))
            }
        }
    }
    Heading(stringResource(R.string.group_rating))
    Choices {
        for (limit in listOf(GroupMaturity.ANY, GroupMaturity.GENERAL, GroupMaturity.PARENTAL, GroupMaturity.TEEN)) {
            val label = stringResource(when (limit) {
                GroupMaturity.ANY -> R.string.group_no_limit
                GroupMaturity.GENERAL -> R.string.group_general
                GroupMaturity.PARENTAL -> R.string.group_parental
                GroupMaturity.TEEN -> R.string.group_teen
            })
            GroupButton(label, tv, vote.maturity == limit, Modifier.testTag("group-rating-" + limit.name)) {
                update(vote.copy(maturity = limit))
            }
        }
    }
    Text(stringResource(R.string.group_limits), style = VortXTheme.type.body)
    Heading(stringResource(R.string.group_genres))
    Text(stringResource(R.string.group_cycle), style = VortXTheme.type.body)
    Choices {
        for (genre in ForYouGenre.entries) {
            val label = labels.genre(genre)
            val state = when (genre) {
                in vote.likes -> stringResource(R.string.group_like, label)
                in vote.avoids -> stringResource(R.string.group_avoid, label)
                else -> label
            }
            GroupButton(state, tv, genre in vote.likes || genre in vote.avoids,
                Modifier.testTag("group-genre-" + genre.key)) { update(vote.cycle(genre)) }
        }
    }
}

@Composable
private fun MatchSummary(match: GroupMatch, votes: List<GroupVote>, labels: ForYouText, relaxed: Boolean) {
    val title = match.title
    val evidence = title.evidence
    val details = listOfNotNull(
        formatLabel(title.item.type),
        evidence.minutes?.takeIf { title.item.type == MediaType.MOVIE }?.let { stringResource(R.string.group_minutes, it) },
        evidence.rating?.takeIf { GroupMaturity.TEEN.allows(it) || it == "R" || it == "TV-MA" },
    )
    Column(Modifier.fillMaxWidth().background(VortXTheme.colors.control, VortXShapes.control)
        .padding(20.dp).semantics { liveRegion = LiveRegionMode.Polite }, verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Text(title.item.name.displayLabel(), style = VortXTheme.type.screenTitle, modifier = Modifier.semantics { heading() })
        Text(details.joinToString("  ·  "), style = VortXTheme.type.label)
        val likes = votes.count { it.likes.isNotEmpty() }
        val formats = votes.count { it.prefer != null }
        for (mood in match.moods.distinct()) {
            val tags = mood.genres.filter(title.genres::contains).joinToString(" · ") { labels.genre(it) }
            Text(stringResource(R.string.group_mood_reason, mood.label(), tags), style = VortXTheme.type.body)
        }
        if (match.moods.isEmpty() && votes.any { it.mood != GroupMood.ANY }) {
            Text(stringResource(R.string.group_mood_no_match), style = VortXTheme.type.body)
        }
        if (likes > 0) Text(stringResource(R.string.group_genre_reason, match.genreMatches, likes), style = VortXTheme.type.body)
        if (match.matchedGenres.isNotEmpty()) {
            Text(match.matchedGenres.joinToString(" · ") { labels.genre(it) }, style = VortXTheme.type.cardTitle)
        }
        if (formats > 0) Text(stringResource(R.string.group_format_reason, match.formatMatches, formats), style = VortXTheme.type.body)
        if (votes.any { it.avoids.isNotEmpty() }) Text(stringResource(R.string.group_veto_reason), style = VortXTheme.type.body)
        if (votes.any { it.minutes != null || it.maturity != GroupMaturity.ANY })
            Text(stringResource(R.string.group_limit_reason), style = VortXTheme.type.body)
        if (votes.all { it == GroupVote() }) Text(stringResource(R.string.group_open_reason), style = VortXTheme.type.body)
        if (relaxed) Text(stringResource(R.string.group_relaxed), style = VortXTheme.type.label)
    }
}

@Composable
internal fun PickTogetherDialog(
    tv: Boolean, pool: GroupPool, current: () -> Boolean, onOpen: suspend (GroupTitle) -> Boolean, close: () -> Unit,
    accepts: (GroupTitle) -> Boolean,
) {
    var round by remember { mutableStateOf(GroupRound()) }
    var relaxed by remember(round) { mutableStateOf(false) }
    var option by remember(round, relaxed, pool) { mutableIntStateOf(0) }
    var opening by remember(round, pool) { mutableStateOf(false) }
    var failed by remember(round, option, pool) { mutableStateOf(false) }
    val context = LocalContext.current
    val labels = remember(context) { ForYouText(context) }
    val valid = current()
    val available = valid && pool.titles.isNotEmpty()
    val results = available && round.finished
    fun back() {
        if (!available || round.index == 0 || opening) close() else round = round.previous()
    }
    Dialog(onDismissRequest = ::back, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        val matches = remember(results, round, pool, relaxed) {
            if (results) pool.rank(round.votes, relaxLikes = relaxed) else emptyList()
        }
        val match = matches.getOrNull(option)
        val expired = match != null && !accepts(match.title)
        val canRelax = remember(results, round, pool, relaxed) {
            results && !relaxed && matches.isEmpty() && round.votes.any { it.likes.isNotEmpty() } &&
                pool.rank(round.votes, relaxLikes = true).isNotEmpty()
        }
        val first = remember { FocusRequester() }
        val input = LocalInputModeManager.current
        val scroll = rememberScrollState()
        LaunchedEffect(round.index, available, relaxed, failed, expired) {
            scroll.scrollTo(0)
            if (tv || input.inputMode == InputMode.Keyboard) {
                withFrameNanos { }
                try { first.requestFocus() } catch (_: IllegalStateException) { /* The visit ended. */ }
            }
        }
        Box(Modifier.fillMaxSize().background(VortXTheme.colors.canvas).systemBarsPadding(), contentAlignment = Alignment.TopCenter) {
            Column(Modifier.widthIn(max = 850.dp).fillMaxSize().verticalScroll(scroll).padding(if (tv) 32.dp else 20.dp),
                verticalArrangement = Arrangement.spacedBy(16.dp)) {
                Text(stringResource(R.string.group_title), style = VortXTheme.type.screenTitle, modifier = Modifier.semantics { heading() })
                when {
                    !available || failed || expired -> {
                        val message = if (!valid || failed || expired) R.string.group_changed else R.string.group_empty_home
                        Text(stringResource(message), style = VortXTheme.type.body, modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
                        GroupButton(stringResource(R.string.group_close), tv, modifier = Modifier.focusRequester(first), onClick = close)
                    }
                    !results -> {
                        Text(stringResource(R.string.group_person, round.index + 1, round.votes.size), style = VortXTheme.type.cardTitle,
                            modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
                        val rendered = round
                        VoteControls(tv, rendered, labels, first) { round = it }
                        Choices {
                            val next = if (round.index + 1 == round.votes.size) R.string.group_find else R.string.group_next
                            GroupButton(stringResource(next), tv, true, Modifier.testTag("group-confirm")) {
                                if (round === rendered) round = rendered.confirm()
                            }
                            if (round.index > 0) GroupButton(stringResource(R.string.group_back), tv, onClick = ::back)
                            GroupButton(stringResource(R.string.group_close), tv, onClick = close)
                        }
                    }
                    else -> key(round, pool) {
                        // Closing or replacing the displayed round cancels a pending local recheck.
                        val scope = rememberCoroutineScope()
                        if (match != null) {
                            Heading(stringResource(R.string.group_position, option + 1, matches.size))
                            MatchSummary(match, round.votes, labels, relaxed)
                        } else {
                            Heading(stringResource(R.string.group_empty))
                            Text(stringResource(if (canRelax) R.string.group_no_overlap else R.string.group_no_limits),
                                style = VortXTheme.type.body, modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
                        }
                        Choices {
                            if (match != null) {
                                GroupButton(stringResource(R.string.group_open), tv, true,
                                    Modifier.testTag("group-detail").focusRequester(first)) {
                                    if (!opening && matches.getOrNull(option) === match && current()) {
                                        opening = true
                                        scope.launch {
                                            if (!onOpen(match.title)) { opening = false; failed = true }
                                        }
                                    }
                                }
                                if (matches.size > 1) GroupButton(stringResource(R.string.group_another), tv,
                                    modifier = Modifier.testTag("group-another")) {
                                    if (!opening && current()) option = (option + 1) % matches.size
                                }
                            } else if (canRelax) {
                                GroupButton(stringResource(R.string.group_relax), tv, true,
                                    Modifier.testTag("group-relax").focusRequester(first)) { relaxed = true }
                            }
                            GroupButton(stringResource(R.string.group_edit), tv,
                                modifier = if (match == null && !canRelax) Modifier.focusRequester(first) else Modifier) {
                                if (!opening) round = round.edit()
                            }
                            GroupButton(stringResource(R.string.group_close), tv, onClick = close)
                        }
                        if (opening) Text(stringResource(R.string.group_checking), style = VortXTheme.type.label,
                            modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
                    }
                }
            }
        }
    }
}
