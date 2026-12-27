package com.vortx.android.ui.theme

import java.io.File
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Guard the shared phone, tablet and TV hosts in addition to the compositing tests. */
class GlassControlWiringTest {
    private fun source(path: String): String {
        val relative = "src/main/kotlin/com/vortx/android/$path.kt"
        return listOf(File(relative), File("app/$relative"), File("android/app/$relative")).first(File::isFile).readText()
    }

    @Test fun playerPanelsProtectBrightFootageWithoutWeakeningOpaqueMode() {
        for (path in listOf("player/PlayerChrome", "player/SubtitleEarTimingBar", "player/StillWatching")) {
            val host = source(path)
            assertTrue(path, ".vortxPlayerPanel(" in host)
            assertFalse(path, ".vortxGlassPanel(" in host)
        }
        val theme = source("ui/theme/VortXGlass")
        assertTrue("A neutral 60% shade", "playerPanelShade = 0.60f" in theme)
        val panel = theme.substringAfter("fun Modifier.vortxPlayerPanel(").substringBefore("@Composable")
        assertTrue("Respect opaque controls", "rememberGlassOpaque()" in panel && "surface1" in panel)
        assertTrue("Use the neutral shade", "scrimColor.copy(alpha = VortXGlass.playerPanelShade)" in panel)
    }

    @Test fun brightFootageKeepsNestedPanelPromptsReadable() {
        val player = source("player/PlayerChrome")
        val picker = player.substringAfter("private fun SubtitleLinePickerSheet(").substringBefore("internal fun rememberSubtitleFileImport(")
        for (label in listOf("strings.linePrompt", "strings.lineNoMatch", "lineClock(line.shownStartMs)")) {
            assertTrue(label, "$label, color = Color.White.copy(alpha = .94f)" in picker)
        }
        assertTrue("selection?.fill ?: VortXTheme.colors.artworkFill(" in player)
        assertFalse("color = if (muted) emberAccent" in player)
        val ear = source("player/SubtitleEarTimingBar")
        assertFalse("color = if (done) emberAccent" in ear)
        assertTrue("Keep the first mark visible under TV focus", "textDecoration = if (done) TextDecoration.Underline" in ear)
    }

    @Test fun interestsUseDialogControlsAndKeepActionsOutsideTheScroll() {
        for (file in listOf("ui/foryou/ForYouHomeRows", "ui/tv/TvForYou")) {
            val chip = source(file).substringAfter(": ForYouChip = ").substringBefore("\n}")
            assertTrue("$file uses dialog controls", "dialog = true" in chip)
        }
        val picker = source("ui/foryou/ForYouPickers").substringAfter("fun ForYouInterestsPicker(").substringBefore("fun ForYouPeoplePicker(")
        assertTrue("The content scrolls within a bounded column", ".weight(1f" in picker && ".verticalScroll(" in picker)
        assertTrue("A save failure stays above the actions when scrolled", "\n        }\n        error?.let" in picker)
        assertTrue("Long translations can wrap", "FlowRow(" in picker.substringAfter("error?.let"))
        val dialog = source("ui/foryou/ForYouHomeRows").substringAfter("fun ForYouPickerDialog(")
        assertTrue("System navigation and keyboard must not cover actions",
            "navigationBarsPadding()" in dialog && "imePadding()" in dialog)
    }

    @Test fun navigationAndSelectedActionsUseProfileGlass() {
        val shell = source("ui/VortXApp")
        assertTrue(shell.contains("vortxGlassStrip(VortXGlass.navigationFillAlpha)"))
        assertTrue(shell.contains("indicatorColor = selection.fill"))
        assertTrue(shell.contains("selectedIconColor = selection.ink"))
        assertTrue(source("ui/screens/DetailScreen").substringAfter("fun BackChip(")
            .substringBefore("fun DetailSkeleton(").contains("VortXGlass.navigationFillAlpha"))
        val rail = source("ui/tv/TvShell")
        assertTrue(rail.contains("VortXGlass.navigationFillAlpha"))
        assertTrue(rail.contains("VortXGlass.chipSelectedAlpha"))
        for (path in listOf("ui/components/PrimaryButton", "ui/components/Chip", "ui/tv/TvComponents")) {
            assertTrue(path, "glassAction(" in source(path))
        }
    }

    @Test fun playerLeavesTheBottomOfThePictureClear() {
        val chrome = source("player/PlayerChrome")
        val transport = chrome.substringAfter("fun TransportBar(").substringBefore("private fun tvHeaderControlModifier(")
        assertFalse("No strip behind the scrubber", "Gradient(" in transport || ".background(" in transport)
        assertTrue(chrome.substringAfter("private fun PlaybackIconButton(").substringBefore("private fun ChromeIcon(")
            .contains("VortXGlass.playerControlFillAlpha"))
        val next = source("ui/VortXApp").substringAfter("fun UpNextOverlay(").substringBefore("fun RetryingSourceOverlay(")
        assertTrue("The episode label has its own shadow", "VortXGlass.inkShadow" in next)
        assertTrue("The primary episode action stays filled", "vortxGlassProminent(" in next)
        assertTrue("The secondary action stays visible", "glassAction(VortXGlass.chipSelectedAlpha)" in next)
    }

    @Test fun iconButtonBackRoutesKeepTheirDescriptionsAndSeparateLift() {
        for (screen in listOf("AddonsScreen", "HomeCatalogBrowseScreen", "ProfilesScreen", "AppearanceScreen")) {
            val host = source("ui/screens/$screen")
            assertTrue(screen, "NavigationBackIcon(" in host && "IconButton(" in host)
            assertFalse(screen, "Icon(VortXIcons.back," in host)
        }
        assertTrue("NavigationBackIcon(contentDescription = \"Back to Library\")" in source("ui/screens/PreviouslyWatchedScreen"))
        val back = source("ui/theme/VortXGlass").substringAfter("fun NavigationBackIcon(").substringBefore("\n}")
        val navigation = source("ui/theme/VortXGlass").substringAfter("fun NavigationIcon(").substringBefore("\n}")
        assertTrue("VortXGlass.navigationFillAlpha" in back && "NavigationIcon(" in back)
        assertTrue("VortXGlass.Shadow.disc" in navigation && "VortXGlass.chipSelectedAlpha" in navigation)
        for (host in listOf("TvShell", "TvComponents", "TvSourceList")) {
            assertTrue(host, "vortxControlLift(" in source("ui/tv/$host"))
        }
    }

    @Test fun passivePlayerPillsStayTranslucentAndChoicesGetAdaptiveInk() {
        for (host in listOf("PlayerGestures", "PlaybackMetadataPill", "PlayerSubtitleDrop")) {
            val player = source("player/$host")
            assertTrue(host, "vortxPlayerGlass(" in player && "VortXGlass.inkShadow" in player)
            assertFalse(host, "vortxGlassProminent(" in player)
        }
        val sheet = source("player/PlayerChrome").substringAfter("val optionRow:").substringBefore("if (styledSources) {")
        assertTrue("VortXGlass.chipSelectedAlpha" in sheet && "selection?.ink" in sheet)
        assertTrue("VortXGlass.sourceFillAlpha" in sheet && "Role.RadioButton" in sheet)
    }

    @Test fun overflowAndPlayerMenusUseOneLiftAndSelectedInk() {
        for (host in listOf("ui/VortXApp", "ui/screens/DetailScreen", "ui/tv/TvDetailScreen", "ui/tv/TvSourceList")) {
            val screen = source(host)
            assertTrue(host, "GlassDropdownMenu(" in screen && "vortxMenuChoice(" in screen)
        }
        val menu = source("ui/theme/VortXGlass").substringAfter("fun GlassDropdownMenu(").substringBefore("\n}")
        assertTrue("Use one native menu elevation", "shadowElevation" in menu && "vortxGlassPanel" !in menu)
    }

    @Test fun toolbarKeepsThePartyGateAndConnectedStateWithALiftedGlyph() {
        val party = source("party/WatchPartyActions").substringAfter("fun WatchPartyToolbarIcon(").substringBefore("\n}")
        assertTrue("if (room == null) return" in party && "room::open" in party && "Modifier.size(48.dp)" in party)
        assertTrue("NavigationIcon(Icons.Filled.Group" in party && "WatchPartyClientSession.UiState.Phase.CONNECTED" in party)
        val shell = source("ui/VortXApp")
        assertTrue("Both layouts must use the same profile control",
            shell.split("NavigationIcon(VortXIcons.profiles").size == 3)
    }

    @Test fun tvBackAndAddOnControlsKeepTheirFocusRimAndLift() {
        for (host in listOf("TvBackupRestoreScreen", "TvProfilesScreen", "TvDebridKeysScreen",
            "TvHomeCatalogBrowse", "TvLibraryRoutes", "TvWhosWatchingScreen")) {
            assertTrue(host, "VortXGlass.navigationFillAlpha" in source("ui/tv/$host"))
        }
        for (host in listOf("TvAddonExtras", "TvAddonsScreen")) {
            val controls = source("ui/tv/$host")
            assertTrue(host, "VortXGlass.sourceFillAlpha" in controls && "focusedBorder" in controls)
            assertTrue(host, "vortxControlLift(" in controls)
        }
        assertTrue("Selected light fills need a contrasting TV focus ring",
            "BorderStroke(3.dp, ink)" in source("ui/tv/TvComponents"))
    }

    @Test fun everySkipKindAndCountdownKeepsTheSameFilledActionWhileFocusMoves() {
        val skip = source("player/PlayerScreen").substringAfter("BoxScope.SkipButton(").substringBefore("\n}\n")
        val action = skip.substringAfter("val primaryActionSelected").substringBefore("if (remainingSeconds != null) {")
        val words = source("player/PlayerControlWords").substringAfter("fun playerSkipWords(").substringBefore("\n}")
        for (kind in listOf("INTRO", "RECAP", "CREDITS", "PREVIEW")) {
            assertTrue(kind, "SkipSegment.Kind.$kind ->" in words)
        }
        assertTrue("playerSkipWords(active.kind)" in skip && "words.timer" in skip && "words.manual" in skip)
        assertTrue("glassAction(" in action && ".vortxGlassProminent(" in action)
        assertFalse("Cancel focus cannot turn Skip into a quiet link", "if (primaryActionSelected)" in action)
        assertTrue("selected = cancelActionSelected" in skip && "onCancel(active)" in skip)
    }

    @Test fun artworkControlsKeepTheirLiftAndDoNotSampleThePicture() {
        val glass = source("ui/theme/VortXGlass")
        val chip = glass.substringAfter("fun Modifier.vortxGlassChip(").substringBefore("fun Modifier.vortxGlassRow(")
        assertTrue("glassAction(" in chip && "artworkFill(" in chip && "Shadow.disc" in chip)
        assertTrue("artworkFill(" in glass.substringAfter("fun GlassDropdownMenu(").substringBefore("\n}"))
        val tv = source("ui/tv/TvComponents").substringAfter("fun TvFilterChip(").substringBefore("\n}")
        assertTrue("selection?.fill ?: colors.artworkFill(" in tv && "focusedContainerColor = fill" in tv &&
            "selection?.ink" in tv && "vortxControlLift(" in tv && "this.selected = selected" in tv)
        for (path in listOf("ui/components/SourceRow", "ui/tv/TvSourceList", "ui/screens/DetailScreen",
            "party/WatchPartyPanel", "ui/tv/TvShell")) {
            val host = source(path)
            assertTrue(path, "artworkFill(" in host)
            assertFalse(path, ".blur(" in host.substringAfter("fun TvSourceDepthRow(").substringBefore("\n}"))
        }
    }

    @Test fun searchAndWaitTextShareTheSourceSurface() {
        for (name in listOf("SourceSearchField", "TorBoxWaitStrip")) {
            val host = source("ui/components/$name")
            assertTrue(name, "artworkFill(" in host && "artworkDetail" in host)
        }
        val filter = source("ui/components/SourceQuickFilterControls")
        assertTrue("GlassDropdownMenu(" in filter && "vortxMenuChoice(" in filter && "choice?.ink" in filter)
        for (name in listOf("ui/tv/TvSourceList", "ui/screens/DetailScreen")) {
            val notice = source(name).substringAfter("downloadNotice?.let {").substringBefore("\n            }")
            assertTrue(name, "sourceNotice(" in notice)
        }
    }

    @Test fun sourceAndEpisodeSurfacesUseDedicatedContrastOnBothLayouts() {
        for (path in listOf("ui/components/SourceRow", "ui/screens/DetailScreen", "ui/tv/TvSourceList")) {
            assertTrue(path, "VortXGlass.sourceFillAlpha" in source(path))
        }
        for (path in listOf("ui/components/CinemaEpisodeCard", "ui/tv/TvDetailSections",
            "ui/components/Poster", "ui/tv/TvCinemaCards")) {
            assertTrue(path, "episodeShade" in source(path))
        }
    }
}
