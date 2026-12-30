package com.vortx.android.player

import androidx.activity.compose.BackHandler
import androidx.annotation.StringRes
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.focusGroup
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusProperties
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.type
import androidx.compose.ui.input.key.onKeyEvent
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.vortx.android.R
import com.vortx.android.player.subtitles.SubtitleEarTool
import com.vortx.android.ui.theme.vortxPlayerPanel

/**
 * Keep the picture and subtitle visible. Touch marks the two events directly. A remote uses one
 * focused button for both presses and asks which event came first once the interval is captured.
 */
@Composable
internal fun SubtitleEarTimingBar(
    bar: SubtitleEarBarUi?,
    paused: Boolean,
    onPlay: () -> Unit,
    emberAccent: Color,
    onPress: (SubtitleEarTool.Control) -> Unit,
    onAnswer: (SubtitleEarTool.First) -> Unit,
    onClose: () -> Unit,
    modifier: Modifier = Modifier,
) {
    if (bar == null) return
    BackHandler { onClose() }
    Column(
        modifier = modifier
            .widthIn(max = 560.dp)
            .vortxPlayerPanel(RoundedCornerShape(16.dp))
            // Arrow presses stay on the bar: the controls under it are not part of this tool, and an arrow
            // that reached the player could move the playhead between the two presses. A pair of controls
            // moves between its two with left and right first.
            .onKeyEvent { event -> event.key in ARROWS }
            .focusProperties { onExit = { cancelFocusChange() } }
            .focusGroup()
            .padding(horizontal = 16.dp, vertical = 12.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        when {
            paused && !bar.asking -> {
                val focus = remember { FocusRequester() }
                LaunchedEffect(Unit) {
                    withFrameNanos { }
                    runCatching { focus.requestFocus() }
                }
                Prompt(R.string.subtitle_timing_t_ear_prompt_paused)
                BarButton(R.string.subtitle_timing_t_ear_play, emberAccent, Modifier.focusRequester(focus), onClick = onPlay)
            }
            bar.form == SubtitleEarTool.Form.TOUCH -> TouchStep(bar, emberAccent, onPress)
            bar.asking -> RemoteQuestion(emberAccent, onAnswer)
            else -> RemoteMarkStep(bar, emberAccent, onPress)
        }
    }
}

/** Touch and pointer: two buttons, pressed once each in either order. */
@Composable
private fun TouchStep(bar: SubtitleEarBarUi, emberAccent: Color, onPress: (SubtitleEarTool.Control) -> Unit) {
    val (left, right) = remember { FocusRequester() to FocusRequester() }
    Prompt(when {
        bar.heard -> R.string.subtitle_timing_t_ear_prompt_see
        bar.seen -> R.string.subtitle_timing_t_ear_prompt_hear
        else -> R.string.subtitle_timing_t_ear_prompt_touch
    })
    Row(horizontalArrangement = Arrangement.spacedBy(12.dp), modifier = Modifier.pairNavigation(left, right)) {
        BarButton(R.string.subtitle_timing_t_ear_hear, emberAccent, done = bar.heard, modifier = Modifier.weight(1f).focusRequester(left)) {
            onPress(SubtitleEarTool.Control.HEAR)
        }
        BarButton(R.string.subtitle_timing_t_ear_see, emberAccent, done = bar.seen, modifier = Modifier.weight(1f).focusRequester(right)) {
            onPress(SubtitleEarTool.Control.SEE)
        }
    }
}

/** Remote: the one focused Mark control. Both presses land on it, so short offsets can be entered. */
@Composable
private fun RemoteMarkStep(bar: SubtitleEarBarUi, emberAccent: Color, onPress: (SubtitleEarTool.Control) -> Unit) {
    val focus = remember { FocusRequester() }
    LaunchedEffect(Unit) {
        withFrameNanos { }
        runCatching { focus.requestFocus() }
    }
    val again = bar.marks == 1
    Prompt(if (again) R.string.subtitle_timing_t_ear_prompt_again else R.string.subtitle_timing_t_ear_prompt_remote)
    BarButton(if (again) R.string.subtitle_timing_t_ear_mark_again else R.string.subtitle_timing_t_ear_mark,
        emberAccent, modifier = Modifier.focusRequester(focus)) {
        onPress(SubtitleEarTool.Control.MARK)
    }
}

/** Remote, after the second Mark: the answer gives the sign. */
@Composable
private fun RemoteQuestion(emberAccent: Color, onAnswer: (SubtitleEarTool.First) -> Unit) {
    val (left, right) = remember { FocusRequester() to FocusRequester() }
    LaunchedEffect(Unit) {
        withFrameNanos { }
        runCatching { left.requestFocus() }
    }
    Prompt(R.string.subtitle_timing_t_ear_question)
    Row(horizontalArrangement = Arrangement.spacedBy(12.dp), modifier = Modifier.pairNavigation(left, right)) {
        BarButton(R.string.subtitle_timing_t_ear_sound, emberAccent, modifier = Modifier.focusRequester(left)) {
            onAnswer(SubtitleEarTool.First.SOUND)
        }
        BarButton(R.string.subtitle_timing_t_ear_subtitle, emberAccent, modifier = Modifier.focusRequester(right)) {
            onAnswer(SubtitleEarTool.First.SUBTITLE)
        }
    }
}

@Composable
private fun Prompt(@StringRes text: Int) {
    Text(
        text = stringResource(text),
        modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
        color = Color.White.copy(alpha = .94f),
        fontSize = 14.sp,
        textAlign = TextAlign.Center,
    )
}

/** One outlined control of the bar; [done] marks a moment already pressed. */
@Composable
private fun BarButton(
    @StringRes label: Int,
    emberAccent: Color,
    modifier: Modifier = Modifier,
    done: Boolean = false,
    onClick: () -> Unit,
) {
    var focused by remember { mutableStateOf(false) }
    val shape = RoundedCornerShape(10.dp)
    Text(
        text = stringResource(label),
        textAlign = TextAlign.Center,
        color = Color.White,
        fontSize = 15.sp,
        fontWeight = if (done) FontWeight.Black else FontWeight.SemiBold,
        textDecoration = if (done) TextDecoration.Underline else null,
        modifier = modifier
            .clip(shape)
            .border(
                if (focused) 3.dp else if (done) 2.dp else 1.dp,
                if (focused) Color.White else if (done) emberAccent else Color.White.copy(alpha = 0.45f),
                shape,
            )
            .onFocusChanged { focused = it.isFocused }
            .clickable(role = Role.Button, onClick = onClick)
            .heightIn(min = 48.dp)
            .padding(horizontal = 20.dp, vertical = 12.dp),
    )
}

/** Left and right move between a pair of controls here, so the bar can keep every arrow to itself. */
private fun Modifier.pairNavigation(left: FocusRequester, right: FocusRequester): Modifier = onKeyEvent { event ->
    when {
        event.type != KeyEventType.KeyDown -> false
        event.key == Key.DirectionLeft -> true.also { runCatching { left.requestFocus() } }
        event.key == Key.DirectionRight -> true.also { runCatching { right.requestFocus() } }
        else -> false
    }
}

private val ARROWS = setOf(Key.DirectionLeft, Key.DirectionRight, Key.DirectionUp, Key.DirectionDown)
