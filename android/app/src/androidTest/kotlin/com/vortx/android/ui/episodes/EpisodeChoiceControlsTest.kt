package com.vortx.android.ui.episodes

import androidx.compose.foundation.layout.Column
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.vortx.android.R
import com.vortx.android.model.Episode
import com.vortx.android.ui.theme.VortXTheme
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class EpisodeChoiceControlsTest {
    @get:Rule val compose = createComposeRule()
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val row = Episode("tt0197772:1:2", "Hidden title", 1, 2)
    private val book = mutableStateOf(EpisodeBook())
    private var current = true
    private lateinit var input: InputModeManager

    private fun mount(tv: Boolean) {
        compose.setContent {
            input = LocalInputModeManager.current
            VortXTheme(useProfileTheme = false) {
                val choices = remember(book.value) {
                    EpisodeChoices(book.value, EpisodeIndex("tt0197772", listOf(row), book.value), { current }) {
                        book.value = it
                        true
                    }
                }
                Column {
                    EpisodeChoiceControls(choices, tv, manual = { true })
                    for (episode in choices.visible(listOf(row))) EpisodeLabelAction(episode, choices, tv) { true }
                }
            }
        }
    }

    private fun button(id: Int) = compose.onNodeWithText(context.getString(id))
    private fun remote(id: Int) {
        button(id).performSemanticsAction(SemanticsActions.RequestFocus).assertIsFocused()
            .performKeyInput { pressKey(Key.DirectionCenter) }
    }

    @Test fun touchLabelHideRevealUndoAndUnchangedAutomaticNext() {
        mount(false)
        button(R.string.whole_episode_label).performClick()
        compose.onNodeWithText(row.title).assertDoesNotExist()
        button(R.string.whole_episode_recap).performClick()
        button(R.string.whole_episode_save).performScrollTo().performClick()
        button(R.string.whole_episode_recap).assertExists()
        button(R.string.whole_episode_title).performClick()
        val hide = context.getString(R.string.whole_episode_hide, context.getString(R.string.whole_episode_recap))
        compose.onNodeWithText(hide).performScrollTo().performClick()
        button(R.string.whole_episode_save).performScrollTo().performClick()
        button(R.string.whole_episode_recap).assertDoesNotExist()
        button(R.string.whole_episode_reveal).performClick()
        button(R.string.whole_episode_recap).performClick()
        button(R.string.whole_episode_unlabelled).performClick()
        button(R.string.whole_episode_save).performScrollTo().performClick()
        compose.runOnIdle {
            assertTrue(book.value.labels.isEmpty())
            assertEquals(EpisodeRule(hide = true), book.value.recap)
        }
    }

    @Test fun remoteLabelsAnExactEpisodeAndRetiredProfileCannotClearIt() {
        mount(true)
        compose.runOnIdle { assertTrue(input.requestInputMode(InputMode.Keyboard)) }
        remote(R.string.whole_episode_label)
        remote(R.string.whole_episode_filler)
        remote(R.string.whole_episode_save)
        compose.runOnIdle { assertEquals(WholeKind.FILLER, book.value.labels.values.single()) }
        remote(R.string.whole_episode_title)
        remote(R.string.whole_episode_clear)
        compose.runOnIdle { current = false }
        remote(R.string.whole_episode_remove)
        compose.runOnIdle { assertEquals(WholeKind.FILLER, book.value.labels.values.single()) }
    }
}
