package com.vortx.android.ui.components

import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTextReplacement
import androidx.compose.ui.test.pressKey
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.engine.SourceFailure
import com.vortx.android.nzb.NzbOrder
import com.vortx.android.ui.screens.NzbPreviewCard
import com.vortx.android.ui.theme.VortXTheme
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class SourceRecoveryControlsDeviceTest {
    @get:Rule val compose = createComposeRule()

    @Test fun touchCanChangeAndRestoreLocalSort() {
        val choice = mutableStateOf(NzbOrder.ORIGINAL)
        compose.setContent { VortXTheme { NzbSortChip(false, choice.value) { choice.value = it } } }
        for (sort in listOf(NzbOrder.SMALLEST, NzbOrder.ORIGINAL)) {
            compose.onNodeWithTag("nzb-sort").performClick()
            compose.onNodeWithTag("nzb-sort-$sort").performClick()
            compose.runOnIdle { assertEquals(sort, choice.value) }
        }
    }

    @Test fun remoteRetriesOnlyOneInstallationAndOfflinePressDoesNothing() {
        val offline = mutableStateOf(false)
        val notice = SourceFailure("Fixture", 2, true)
        var calls = 0
        compose.setContent {
            VortXTheme {
                SourceRetryControl(notice, true, offline.value, SourceRetryStage.FAILED) { calls++ }
            }
        }
        val target = compose.onNodeWithTag("retry-indexer-2")
        target.performSemanticsAction(SemanticsActions.RequestFocus)
        target.performKeyInput { pressKey(Key.DirectionCenter) }
        compose.runOnIdle { assertEquals(1, calls); offline.value = true }
        target.performKeyInput { pressKey(Key.DirectionCenter) }
        compose.runOnIdle { assertEquals(1, calls) }
    }

    @Test fun invalidPreviewIsReplacedWithAUsefulLocalHint() {
        compose.setContent { VortXTheme { NzbPreviewCard() } }
        compose.onNodeWithTag("nzb-preview-toggle").performClick()
        val pattern = compose.onNodeWithTag("nzb-preview-input")
        pattern.performTextReplacement("{apiKey}")
        compose.onNodeWithTag("nzb-preview-invalid").assertExists()
        pattern.performTextReplacement("{title} · {provider}")
        compose.onNodeWithTag("nzb-preview-result").assertExists()
        compose.onNodeWithTag("nzb-preview-invalid").assertDoesNotExist()
    }
}
