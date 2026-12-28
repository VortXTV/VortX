package com.vortx.android.ui.episodes

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.width
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.unit.dp
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.RemoteInputRule
import com.vortx.android.data.AddonManagementSnapshot
import com.vortx.android.engine.EngineState
import com.vortx.android.model.Episode
import com.vortx.android.model.InstalledAddon
import com.vortx.android.ui.components.EpisodeVisit
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class EpisodeOrderDeviceTest {
    @get:Rule val compose = createComposeRule()
    @get:Rule val remote = RemoteInputRule()
    @get:Rule val root = TemporaryFolder()
    private val base = "https://example.invalid/manifest.json"
    private val path = """{"resource":"meta","id":"tt101","type":"series","extra":[]}"""
    private val detail = requireNotNull(EngineState.parseMetaDetail("""
        {"selected":{"metaPath":$path},"metaItems":[{"request":{"base":"$base","path":$path},
        "content":{"type":"Ready","content":{"type":"series","id":"tt101","name":"Test",
        "videos":[{"id":"v-a","season":1,"episode":2,"title":"Spoiler"},{"id":"v-b","season":2,"episode":1}],
        "episodeOrders":[{"order":"dvd","seriesId":"tt101","videos":[{"id":"d-a","season":1,"episode":9},
        {"id":"d-b","season":1,"episode":10}]}]}}}]}
    """.trimIndent()))
    private val visit = EpisodeVisit(Any(), Any(), detail.id, 1)
    private val jumps = mutableListOf<Episode>()

    private fun mount(tv: Boolean, evidence: Boolean = true) {
        if (tv) remote.enable()
        val installed = InstalledAddon(base, "Guide", providesMeta = true, rawDescriptorJson =
            """{"transportUrl":"$base","manifest":{"resources":["meta"],"types":["series"]}}""")
        val snapshot = AddonManagementSnapshot(listOf(installed), Any(), Any())
        val store = EpisodeOrderStore(root.root, "owner", "adult", detail.numbering!!)
        val access = EpisodeOrderAccess(evidence, { true }) { alive ->
            check(evidence)
            EpisodeOrderSession.open(detail, store, snapshot, alive) { detail }
        }
        compose.setContent {
            Box(Modifier.width(300.dp)) {
                EpisodeOrderControl(access, visit, tv, { true }) { jumps.add(it) }
            }
        }
    }

    private fun row(text: String) = compose.onNodeWithText(text)
    private fun visible(text: String): SemanticsNodeInteraction {
        compose.onNode(hasScrollToIndexAction()).performScrollToNode(hasText(text))
        return row(text).assertIsDisplayed()
    }

    private fun waitFor(text: String) {
        compose.waitUntil(5_000) { compose.onAllNodesWithText(text).fetchSemanticsNodes().isNotEmpty() }
    }

    @Test fun phoneCanLinkAndLocateAnExactCrossSeasonRecordWithoutPlaying() {
        mount(false)
        row("Episode numbering").performClick()
        waitFor("DVD first")
        compose.onNodeWithText("Spoiler", substring = true).assertDoesNotExist()
        visible("S2 E1").performClick()
        visible("Create link").performClick()
        row("Choose other side").performClick()
        visible("S1 E9").performClick()
        row("Review link").performClick()
        compose.runOnIdle { assertTrue(jumps.isEmpty()) }
        visible("Save link").performClick()
        waitFor("Show S2 E1")
        visible("Show S2 E1").performClick()
        compose.waitUntil(5_000) { jumps.isNotEmpty() }
        compose.runOnIdle { assertSame(detail.videos[1], jumps.single()) }
    }

    @Test fun televisionCanBrowseTheOtherDirectionAndCancelByRemote() {
        mount(true)
        remote.select(row("Episode numbering"))
        waitFor("DVD first")
        remote.select(visible("DVD first"))
        remote.select(visible("S1 E9"))
        remote.select(visible("Later · S1 E10"))
        row("Earlier · S1 E9").assertExists()
        row("Earlier · S1 E9").performKeyInput { pressKey(Key.Escape) }
        row("DVD first").performKeyInput { pressKey(Key.Escape) }
        compose.runOnIdle { assertTrue(jumps.isEmpty()) }
        row("Episode numbering").assertIsFocused()
    }

    @Test fun noEvidenceNeverOpensStorageOrShowsSave() {
        mount(false, evidence = false)
        row("Episode numbering").performClick()
        compose.onNodeWithText("No verified second order", substring = true).assertExists()
        row("Save link").assertDoesNotExist()
        compose.runOnIdle { assertTrue(jumps.isEmpty()) }
    }
}
