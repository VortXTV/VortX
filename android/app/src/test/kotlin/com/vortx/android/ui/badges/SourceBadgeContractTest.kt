package com.vortx.android.ui.badges

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.io.File
import kotlin.math.abs

class SourceBadgeContractTest {
    private val root = generateSequence(File(checkNotNull(System.getProperty("user.dir")))) { it.parentFile }
        .first { File(it, "test/fixtures/source-badges-v1.json").isFile }
    private fun fixture(name: String) = JSONObject(File(root, "test/fixtures/$name-v1.json").readText())
    private val spec = fixture("source-badges")
    private val colours = spec.getJSONObject("colour")
    private val asset = JSONObject(File(root, "android/app/src/main/res/raw/source_badges.json").readText())
    private val catalog = BadgeCatalogue(asset)
    private fun JSONObject.rows(key: String) = getJSONArray(key).let { a -> List(a.length(), a::getJSONObject) }
    private fun JSONObject.strings(key: String) = getJSONArray(key).let { a -> List(a.length(), a::getString) }
    private fun JSONObject.optional(key: String) = opt(key) as? String

    @Test fun shippedGeometryAndSwatchesMatchTheSharedContract() {
        for (key in listOf("shapes", "runStyles", "lookup", "badges", "layout")) {
            assertEquals(key, spec.get(key).toString(), asset.get(key).toString())
        }
        assertEquals(colours.getJSONArray("swatches").toString(), asset.getJSONArray("swatches").toString())
        assertEquals(spec.getJSONObject("conventions").getJSONObject("languageNames").toString(),
            asset.getJSONObject("languageNames").toString())
        for (v in spec.getJSONObject("pathGrammar").rows("parseVectors")) {
            val d = v.getString("d")
            if (v.has("error")) {
                assertThrows(d, IllegalArgumentException::class.java) { parseBadgePath(d) }
                continue
            }
            val expected = v.getJSONArray("segments")
            val parsed = parseBadgePath(d)
            assertEquals(expected.length(), parsed.size)
            parsed.forEachIndexed { i, segment ->
                val command = expected.getJSONArray(i)
                assertEquals(command.getString(0), segment.command)
                assertEquals(command.length() - 1, segment.values.size)
                segment.values.forEachIndexed { j, n -> assertEquals(command.getDouble(j + 1), n.toDouble(), 0.0001) }
            }
        }
        asset.getJSONObject("shapes").let { shapes ->
            for (key in shapes.keys()) for (path in shapes.getJSONObject(key).rows("paths")) {
                assertTrue(parseBadgePath(path.getString("d")).isNotEmpty())
            }
        }
    }

    @Test fun allLabelsHaveTheRightFullShortAndSpokenForms() {
        for (v in spec.rows("resolveVectors")) {
            val raw = v.getString("from")
            val badge = catalog.resolve(v.getString("kind"), raw)
            assertEquals(raw, v.optional("badge"), badge?.id)
            if (badge == null) continue
            assertEquals(raw, v.getString("label"), badge.label)
            assertEquals(raw, v.getString("category"), badge.category)
            assertEquals(raw, v.getString("spoken"), badge.spoken)
            assertEquals(raw, v.optional("shortLabel"), badge.shortLabel)
        }
    }

    @Test fun phoneAndTvKeepTheOriginalFactsAndOrder() {
        val cases = fixture("source-row-facts").rows("cases").associateBy { it.getString("id") }
        val rows = spec.getJSONObject("rows")
        for (v in rows.rows("vectors") + rows.rows("extraCases")) {
            val input = cases[v.optional("case")] ?: v
            val facts = input.getJSONObject("expect")
            val stream = input.getJSONObject("stream")
            val torrent = !stream.optional("infoHash").isNullOrEmpty() && stream.optional("url") == null && stream.optional("nzbUrl") == null
            fun id(kind: String, text: String) = catalog.resolve(kind, text)?.id ?: text
            val quality = listOfNotNull(facts.optional("qualityPill")?.let { id("quality", it) })
            val pills = facts.strings("trailingPills").map { id("pill", it) }
            val details = facts.strings("facts").map { id("fact", it) }
            fun cached(tv: Boolean) = if (facts.getBoolean("showsCached"))
                listOf(id("cached", if (tv) "showsCached on Android TV" else "showsCached")) else emptyList()
            val meta = details.filter { it == "size" || it == "seeders" }
            val phone = mapOf("badges" to quality + "addon" + listOfNotNull("torrent".takeIf { torrent }) + cached(false) + pills,
                "facts" to details)
            val tv = mapOf("meta" to quality + "addon" + meta, "badges" to cached(true) + pills + (details - meta.toSet()))
            for ((device, expected) in listOf("androidPhone" to phone, "androidTv" to tv)) {
                val target = v.getJSONObject("devices").getJSONObject(device)
                expected.forEach { (line, pieces) ->
                    val names = target.rows(line).map { it.optional("badge") ?: it.optional("keep") ?: it.optional("capsule") ?: it.getString("text") }
                    assertEquals(input.getString("id") + " $device $line", names, pieces)
                }
            }
        }
    }

    private fun checkLook(v: JSONObject, look: BadgeLook) {
        for ((key, rgb) in listOf("plate" to look.plate, "ink" to look.ink, "edge" to look.edge)) {
            val expected = v.getString(key).drop(1).toInt(16)
            for (shift in listOf(0, 8, 16)) assertTrue("$v $key $rgb",
                abs((expected shr shift and 255) - (rgb shr shift and 255)) <= 1)
        }
        assertTrue(v.toString(), badgeContrast(look.plate, look.ink) >= 4.5)
    }

    @Test fun automaticAndCustomTintVectors() {
        for (v in colours.rows("automaticVectors")) {
            val accent = v.getString("accent").drop(1).toInt(16)
            val palette = BadgePalette(accent)
            for (family in listOf("dark", "glass")) {
                val looks = v.getJSONObject(family)
                for (cat in looks.keys()) checkLook(looks.getJSONObject(cat), palette.tint(cat, glass = family == "glass"))
            }
        }
        for (v in colours.rows("customVectors")) {
            val palette = BadgePalette(v.getString("accent").drop(1).toInt(16))
            val category = v.getString("category")
            val custom = v.getString("custom")
            val tint = palette.custom(category, custom, v.getString("family") == "glass")
            assertEquals(v.toString(), v.getBoolean("ignored"), tint == null)
            if (tint != null) {
                checkLook(v, tint)
                assertEquals(v.optional("note"), tint.note)
            }
        }
    }

    @Test fun cachedInkOnAllSurfacesAndFixedStyles() {
        for (v in colours.rows("cachedVectors")) {
            val palette = BadgePalette(v.getString("accent").drop(1).toInt(16))
            val surfaces = v.getJSONObject("surfaces")
            for (name in surfaces.keys()) {
                val look = surfaces.getJSONObject(name)
                checkLook(look, palette.cached(look.getString("surface").drop(1).toInt(16)))
            }
        }
        val palette = BadgePalette(0xD97706)
        checkLook(colours.getJSONObject("fixed").getJSONObject("warning"), palette.look("warning", BadgePreferences("tinted"), 0))
        val plain = colours.getJSONObject("plain")
        checkLook(plain.getJSONObject("quality"), palette.look("quality", BadgePreferences("plain"), 0))
        checkLook(JSONObject(plain.toString()).put("edge", plain.getString("edgeSolid")),
            palette.look("audio", BadgePreferences("plain"), 0))
    }

    @Test fun chooserAndSettingsStayProfileScoped() {
        val settings = spec.getJSONObject("settings")
        val vectors = settings.getJSONObject("parseVectors")
        for (v in vectors.rows("badgeStyle")) assertEquals(v.getString("value"), BadgePreferences.read(v.opt("stored"), null, null).style)
        for (v in vectors.rows("badgeStyleChooserSeen")) assertEquals(v.getBoolean("value"), BadgePreferences.read(null, v.opt("stored"), null).seen)
        for (v in vectors.rows("badgeTints")) assertEquals(v.getString("canonical"), BadgePreferences.read(null, null, v.opt("stored")).tintJson)
        for (v in settings.getJSONObject("chooser").rows("cases")) {
            val g = v.getJSONObject("given")
            val e = v.getJSONObject("expect")
            val state = BadgePreferences.read(g.opt("badgeStyle"), g.opt("chooserSeen"), null)
            val action = v.optional("action")
            if (action == null) {
                assertEquals(v.getString("name"), e.getBoolean("show"), state.canOffer(
                    g.getString("trigger") == "sourceListRowsShown" && g.getInt("rowCount") > 0,
                    g.getBoolean("kidsProfile"), g.getBoolean("pinPromptVisible") || g.getBoolean("profilePickerVisible"),
                    g.getBoolean("playbackActive")))
            } else {
                val updated = if (action == "appClosedWhileShowing") state else state.choose(action.removePrefix("settings:"))
                assertEquals(e.getString("badgeStyle"), updated.style)
                assertEquals(e.getBoolean("chooserSeen"), updated.seen)
            }
        }
    }

    @Test fun accountAndProfileAreBothRequiredForLocalSettings() {
        assertNull(BadgeKeys.forProfile(null, "main"))
        val keys = BadgeKeys.forProfile("account-A", "main")!!
        val child = BadgeKeys.forProfile("account-A", "child")!!
        val other = BadgeKeys.forProfile("account-B", "main")!!
        assertNotEquals(keys.style, child.style)
        assertNotEquals(keys.seen, other.seen)
        assertNotEquals(keys.tints, other.tints)
        assertNotEquals(BadgeKeys.forProfile("A|B", "main")!!.seen, BadgeKeys.forProfile("A", "B|main")!!.seen)
        assertFalse(keys.style.contains("account-A"))
        assertFalse(keys.style.contains("main"))
    }

    @Test fun aHeldRemoteKeyMustBeReleasedBeforeTheDialogCloses() {
        val press = BadgePress()
        assertFalse(press.activate(23, down = true, repeat = 1))
        assertFalse(press.activate(23, down = false, repeat = 0))
        assertFalse(press.activate(23, down = true, repeat = 0))
        for (repeat in 1..6) assertFalse(press.activate(23, down = true, repeat = repeat))
        assertTrue(press.activate(23, down = false, repeat = 0))
        assertFalse(press.activate(23, down = false, repeat = 0))
        assertFalse(press.activate(23, down = true, repeat = 0))
        press.cancel()
        assertFalse(press.activate(23, down = false, repeat = 0))
    }

    @Test fun newStylesReachBothRowRenderersAndAppearanceWithoutChangingClassic() {
        val main = File(root, "android/app/src/main/kotlin/com/vortx/android")
        fun source(relative: String) = File(main, relative).readText()
        val phone = source("ui/components/SourceRow.kt")
        val tv = source("ui/tv/TvSourceList.kt")
        for (file in listOf(phone, tv)) {
            assertTrue(file.contains("LocalBadgeArt.current"))
            assertTrue(file.contains("SourceBadge("))
            assertTrue(file.contains("spokenByRow = "))
        }
        for (file in listOf(source("ui/screens/DetailScreen.kt"), tv)) {
            assertTrue(file.contains("SourceBadgeChooser("))
            assertTrue(file.contains("shownRows > 0"))
        }
        for (file in listOf(source("ui/screens/DetailScreen.kt"), source("ui/tv/TvDetailScreen.kt"))) {
            assertTrue(file.contains("autoWatch || playback is Playback.Ready"))
        }
        assertTrue(tv.contains("playbackPending = playbackPending"))
        assertTrue(tv.substringAfter("private fun TvBestSourceRow(").substringBefore("private fun TvSourceDepthRow(")
            .contains("SourceBadge("))
        assertTrue(source("ui/screens/AppearanceScreen.kt").contains("SourceBadgeSettings("))
        assertTrue(source("ui/tv/TvSettingsScreen.kt").contains("isTv = true"))
        assertTrue(source("profile/ProfileStore.kt").contains("forgetSourceBadges("))
        val backup = source("ui/screens/BackupRestoreScreen.kt")
        assertTrue(backup.contains("badgeKeys = badges.backupKeys"))
        assertTrue(backup.contains("request.review"))
        val review = source("backup/SettingsRestorePreview.kt")
        assertTrue(review.contains("SettingsBackup.restoreFields(source, badgeKeys)"))
        assertTrue(review.contains("SettingsBackup.makeBackup(allowed, bundleId, badgeKeys = badgeKeys)"))
        assertTrue(backup.contains("remember(badges.keys)"))
        assertTrue(backup.contains("badges.isCurrent()"))
        val settings = source("ui/badges/SourceBadgeSettings.kt")
        assertTrue(settings.contains("VortXTheme.reducedMotion"))
        assertTrue(settings.contains("KeyEvent.KEYCODE_MENU"))
        assertTrue(settings.contains("KeyEvent.KEYCODE_ESCAPE"))
        assertTrue(settings.substringAfter("private fun TintPicker(").contains(".badgeClick"))
        assertTrue(source("ui/badges/SourceBadge.kt").contains("baseline - run.float(\"rise\")"))
        assertTrue(settings.contains("KeyEvent.KEYCODE_DPAD_CENTER"))
        assertTrue(settings.contains("event.repeatCount"))
        val store = source("ui/badges/SourceBadgeStore.kt")
        assertTrue(store.contains("needsPicker"))
        assertTrue(store.contains("isKids"))
        assertTrue(settings.contains("LocalBadgeArt provides"))
        val renderer = source("ui/badges/SourceBadge.kt")
        assertTrue(renderer.contains("contentDescription = badge.spoken"))
        assertTrue(renderer.contains("if (spokenByRow) Modifier"))
        val best = tv.substringAfter("private fun TvBestSourceRow(").substringBefore("private fun TvSourceDepthRow(")
        assertFalse(best.contains("spokenByRow = true"))
    }
}
