package com.vortx.android.iptv

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import java.time.Instant
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class LiveGuideEditingTest {
    private val a = LiveGuideChannel("same", "tv", "One", null, "https://a.example/private/manifest.json")
    private val b = a.copy(name = "Two", logo = "https://b.example/image", addonBase = "https://b.example/manifest.json")
    private val now = Instant.parse("2027-10-31T01:00:00Z").toEpochMilli()
    private fun video(name: String, minutes: Int = 0) = JSONObject().put("id", "show.$minutes").put("title", name)
        .put("released", Instant.ofEpochMilli(now + minutes * 60_000L).toString())
    private fun listings(channel: LiveGuideChannel, vararg videos: JSONObject) =
        LiveGuideLoader.Schedule.Loaded(LiveGuidePolicy.programmes(JSONArray(videos.toList()), channel))
    private val raw = mapOf(a.stationKey to listings(a, video("News"), video("More", 30)),
        b.stationKey to listings(b, video("Match"), video("Talk", 30)))
    private val xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <tv><channel id="private.xml"><display-name>North</display-name><icon src="https://example.invalid/remote"/></channel>
        <programme channel="private.xml" start="20271031013000 +0100" stop="20271031013000 +0000">
          <title lang="en">Night &amp; Day</title><title lang="fr">Nuit</title><title lang="fr-CA">Soir</title>
          <desc lang="en">Opening</desc><desc lang="fr">Début</desc>
        </programme></tv>
    """.trimIndent()
    private fun parse(text: String = xml) = LocalXmlGuide.read(text.byteInputStream())
    private fun projection(settings: GuideEdits, visible: List<LiveGuideChannel> = listOf(a,b), revoked: Set<String> = emptySet()) =
        GuideProjection(visible, settings, revoked)
    private fun row(settings: GuideEdits, channel: LiveGuideChannel = a) =
        (projection(settings).schedules(raw)[channel.stationKey] as LiveGuideLoader.Schedule.Loaded).programmes.first()

    @Test fun directAndMappedClocksUseTheSelectedSourceWithoutMovingProviderActions() {
        val original = raw.getValue(a.stationKey).programmes.first()
        assertSame(original, row(GuideEdits()))
        val settings = GuideEdits().sourceShift(a.guideSource, 60).adjust(a, GuideAdjustment(minutes = -15))
        val shifted = row(settings)
        assertEquals(now + 45 * 60_000L, shifted.startMs)
        assertEquals(original.id, shifted.id)
        assertEquals(original.occurrence, shifted.occurrence)
        assertEquals(now, original.startMs)
        assertFalse(LiveReminderPolicy.canRemind(shifted, now))
        assertNull(LiveGuidePolicy.restartProgramme((projection(settings).schedules(raw).getValue(a.stationKey)
            as LiveGuideLoader.Schedule.Loaded).programmes, shifted.startMs))
        assertEquals(original, LiveGuidePolicy.restartProgramme(raw.getValue(a.stationKey).programmes, now))
        val linked = settings.sourceShift(b.guideSource, -45).adjust(a, GuideAdjustment(b.stationKey, b.stationKey, 15))
        val mapped = row(linked)
        assertEquals(now - 30 * 60_000L, mapped.startMs)
        assertEquals("Match", mapped.title)
        assertEquals(a.stationKey, mapped.stationKey)
        assertNull(mapped.occurrence)
        assertTrue(mapped.displayOnly)
        assertEquals(b.logo, projection(linked).logo(a))
        assertSame(raw.getValue(b.stationKey).programmes.first().occurrence, row(linked, b).occurrence)
        assertEquals(GuideEdits(), settings.sourceShift(a.guideSource, 0).adjust(a, GuideAdjustment()))
    }

    @Test fun onlyVisibleStationsCanContributeLogoOrGuideAndMappingsNeverChain() {
        val linked = GuideEdits().adjust(a, GuideAdjustment(b.stationKey, b.stationKey))
            .adjust(b, GuideAdjustment(a.stationKey))
        assertEquals("Match", row(linked).title)
        assertEquals("News", row(linked, b).title)
        for (visible in listOf(listOf(a), listOf(a, b.copy(scheduleDisabled = true)))) {
            val view = projection(linked, visible)
            assertNull(view.source(a))
            assertFalse(view.schedules(raw)[a.stationKey] is LiveGuideLoader.Schedule.Loaded)
        }
        assertNull(projection(linked, listOf(a)).logo(a))
        for (key in listOf(a.stationKey, b.stationKey)) {
            val view = projection(linked, revoked = setOf(key))
            assertNull(view.source(a))
            assertFalse(view.schedules(raw)[a.stationKey] is LiveGuideLoader.Schedule.Loaded)
        }
        val wrong = mapOf(b.stationKey to raw.getValue(a.stationKey))
        assertFalse(projection(linked).schedules(wrong)[a.stationKey] is LiveGuideLoader.Schedule.Loaded)
    }

    @Test fun xmlKeepsElapsedTimeAcrossTheRepeatedHourAndHonoursTitleAndDescriptionPreferences() {
        val guide = parse()
        val listing = guide.channels.single()
        val linked = GuideEdits(local = guide).adjust(a, GuideAdjustment(listing.key))
        val expected = listOf("fr-ca" to "Soir", "fr-FR" to "Nuit", "de" to "Night & Day")
        for ((language, title) in expected) {
            val show = row(linked.copy(language = language))
            assertEquals(title, show.title)
            assertEquals(if (language == "de") "Opening" else "Début", show.overview)
            assertEquals(now - 1_800_000L, show.startMs)
            assertEquals(now + 1_800_000L, show.endMs)
            assertTrue(show.displayOnly)
            assertNull(show.occurrence)
        }
        val moved = row(linked.sourceShift(LocalXmlGuide.SOURCE, 45))
        assertEquals(now + 900_000L, moved.startMs)
        assertEquals(GuideEdits(), linked.replaceLocal(null))
        assertTrue(linked.replaceLocal(parse()).stations.isEmpty())
        val encoded = requireNotNull(linked.encode())
        assertEquals(linked, GuideEdits.decode(encoded))
        for (secret in listOf("private.xml", "example", "https:", "manifest", "file:", "<tv>")) {
            assertFalse(encoded.contains(secret))
        }
    }

    @Test fun rejectRemoteDeclarationsMalformedOffsetsUndeclaredChannelsAndBoundedInputOverflow() {
        val invalid = listOf(
            xml.replace("<tv>", "<!DOCTYPE tv SYSTEM 'file:///unavailable'><tv>"),
            xml.replace("<tv>", "<!DOCTYPE tv [<!ENTITY a SYSTEM 'https://example.invalid/'>]><tv>"),
            xml.replace("+0100", "+1831"), xml.replace(" +0100", ""),
            xml.replace("20271031013000 +0100", "20270230013000 +0000"),
            xml.replace(" +0100", " +0000"), xml.replace("channel=\"private.xml\"", "channel=\"other\""),
            xml.replace("Night &amp; Day", "x".repeat(513)), xml.replace("North", "file:///private"),
            xml.replace("<tv>", "<tv><channel id=\"private.xml\"><display-name>Other</display-name></channel>"),
            xml.replace("<tv>", "<tv>" + "<x>".repeat(20) + "</x>".repeat(20)),
            xml + " ".repeat(LocalXmlGuide.MAX_BYTES), "<tv/>",
        )
        invalid.forEachIndexed { index, text ->
            assertTrue("Rejected case $index", runCatching { parse(text) }.isFailure)
        }
        assertThrows(CancellationException::class.java) {
            LocalXmlGuide.read(xml.byteInputStream()) { throw CancellationException() }
        }
    }

    @Test fun exactProviderRepeatsCollapseOnlyForDisplayAndCannotGrantNewRights() {
        val first = video("Report")
        val repeated = listings(a, first, JSONObject(first.toString()), video("Update", 30))
        val different = listings(a, first, JSONObject(first.toString()).put("unmapped", "different"), video("Update", 30))
        val tied = listings(a, first, video("Report").put("id", "another"), video("Update", 30))
        val blank = listings(a, video("Report").put("id", ""), video("Report").put("id", ""), video("Update", 30))
        fun visible(rows: LiveGuideLoader.Schedule.Loaded) =
            LiveGuidePolicy.cells(rows.programmes, LiveGuideWindow(now, now + 3_600_000L), 3f)
        assertEquals(2, visible(repeated).size)
        assertEquals(3, repeated.programmes.size)
        assertTrue(visible(repeated).first().programme.ambiguousSlot)
        assertNull(LiveGuidePolicy.restartProgramme(repeated.programmes, now))
        for (schedule in listOf(different, tied, blank)) assertEquals(3, visible(schedule).size)
    }

    @Test fun groupsKeepVisibleOrderAndMissingGroupsNeverResurrectHiddenStations() {
        fun rail(channel: LiveGuideChannel) = Catalog("${channel.addonBase}|tv|all", "Regional",
            listOf(MetaItem(channel.id, MediaType.TV, channel.name)), type = "tv")
        val board = LiveStationBoard(listOf(rail(a), rail(b)))
        val chosen = board.rows.last()
        val settings = GuideEdits(openingGroup = guideDigest(chosen.id), populated = true)
        assertEquals(listOf(b.stationKey), settings.shown(board.channels, board.rows, raw).map { it.stationKey })
        assertTrue(settings.shown(board.channels, board.rows, raw - b.stationKey).isEmpty())
        assertEquals(listOf(a.stationKey), settings.shown(listOf(a), board.rows.take(1), raw).map { it.stationKey })
        assertTrue(settings.shown(listOf(a), board.rows, raw).isEmpty())
        assertEquals(settings, GuideEdits.decode(settings.encode()))
    }

    @Test fun badSettingsNeverCorruptTheLastGoodMappingOrCrossAccountsAndRetiredAccess() {
        val publisher = ContinueWatchingOwner("viewer", "personal-slot", "account.test", true, 1)
        val memory = mutableMapOf<String, String>()
        var reject = false
        val storage = object : LiveTVStorage {
            override fun read(key: String) = memory[key]
            override fun keys(prefix: String) = memory.keys.filter { it.startsWith(prefix) }.toSet()
            override fun write(key: String, value: String?) {
                if (reject) throw IllegalStateException()
                if (value == null) memory.remove(key) else memory[key] = value
            }
            override fun clear() = memory.clear()
        }
        var owner = "test"
        val live = LiveTVPreferences(storage, publisher.profileId) { owner }
        val state = live.state.value
        val empty = GuideEdits()
        val saved = empty.adjust(a, GuideAdjustment(b.stationKey, b.stationKey, 720)).sourceShift(a.guideSource, -720)
        assertNull(empty.encode())
        assertNull(GuideEdits.decode("x".repeat(2_000_000)))
        assertNull(GuideEdits.decode("{}"))
        val original = live.guideChanges.value
        assertTrue(live.saveGuideEdits(state, publisher, empty, saved) { true })
        val revision = live.guideChanges.value
        assertNotEquals(original, revision)
        assertEquals(saved, live.guideEdits(state, publisher) { true })
        assertFalse(live.saveGuideEdits(state, publisher, empty, empty) { true })
        assertFalse(live.saveGuideEdits(state, publisher, saved, empty) { false })
        assertEquals(revision, live.guideChanges.value)
        assertNull(live.guideEdits(state, publisher) { false })
        assertEquals(empty, live.guideEdits(state, publisher.copy(accountSlot = "other")) { true })
        assertNull(live.guideEdits(state, publisher.copy(principal = "account.other")) { true })
        assertFalse(memory.toString().contains("private"))
        assertFalse(memory.toString().contains("personal-slot"))
        reject = true
        assertFalse(live.saveGuideEdits(state, publisher, saved, empty) { true })
        reject = false
        assertEquals(saved, live.guideEdits(state, publisher) { true })
        for (bad in listOf(721, -721, Int.MAX_VALUE)) {
            assertTrue(runCatching { empty.sourceShift(a.guideSource, bad).encode() }.isFailure)
            assertTrue(runCatching { saved.adjust(a, GuideAdjustment(minutes = bad)).encode() }.isFailure)
        }
        assertTrue(runCatching { saved.copy(language = "https://example.invalid").encode() }.isFailure)
        assertTrue(runCatching { saved.copy(stations = mapOf("url" to GuideAdjustment(minutes = 5))).encode() }.isFailure)
        live.retireFixtures("other", publisher.profileId)
        assertEquals(saved, live.guideEdits(state, publisher) { true })
        live.retireFixtures("test", publisher.profileId)
        assertNull(live.guideEdits(state, publisher) { true })
        assertEquals(empty, live.guideEdits(live.state.value, publisher) { true })
        owner = "other"
        assertNull(live.guideEdits(live.state.value, publisher) { true })
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun pastSearchKeepsProviderTimesAndWithholdsPlaybackWhenOnlyHistoricalRowsRemain() = runTest {
        val videos = JSONArray().put(video("Earlier", -180)).put(video("Last", -90))
        val meta = JSONObject().put("id", a.id).put("type", a.type).put("videos", videos)
        val loader = LiveGuideLoader(this, clock = { now }) { JSONObject().put("meta", meta).toString() }
        loader.request(a)
        advanceUntilIdle()
        assertEquals(LiveGuideLoader.Schedule.Unavailable, loader.schedules.value[a.stationKey])
        val matches = GuideBrowse.search(listOf(a), loader.forDisplay(loader.schedules.value), now, "", false, GuideFilter.PAST)
        val show = requireNotNull(matches.single().programme)
        assertEquals("Earlier", show.title)
        assertEquals(now - 180 * 60_000L, show.startMs)
        assertTrue(show.displayOnly)
        assertFalse(loader.admitsWatch(a, show))
        assertFalse(loader.admitsReminder(a, show))
        assertTrue(GuideBrowse.search(listOf(a), loader.schedules.value, now, "Earlier", false).isEmpty())
    }

    @Test fun ambiguousCellsKeepTheirAlternativeAndRepeatedWallTimesKeepTheOffset() {
        val different = listings(a, video("Report"), video("Film").put("id", "other"), video("Update", 30))
        val cells = LiveGuidePolicy.cells(different.programmes, LiveGuideWindow(now, now + 3_600_000L), 3f)
        val first = LiveGuidePolicy.segments(cells).first() as LiveGuideSegment.Cell
        assertEquals(1, first.alternatives)
        assertEquals("Film", LiveGuidePolicy.otherListings(different.programmes, first.cell.programme).single().title)
        val identical = listings(a, video("Report"), video("Report"), video("Update", 30))
        assertTrue(LiveGuidePolicy.otherListings(identical.programmes, identical.programmes.first()).isEmpty())
        val clock = java.text.SimpleDateFormat("HH:mm", java.util.Locale.ROOT).apply {
            timeZone = java.util.TimeZone.getTimeZone("Europe/London")
        }
        val hour = first.cell.programme.copy(startMs = now - 1_800_000L, endMs = now + 1_800_000L)
        assertEquals("01:30 +01:00 – 01:30 Z", hour.guideTime(clock))
        assertEquals("01:30 +01:00", hour.copy(knownEnd = false).guideTime(clock))
    }

    @Test fun deliveredEditsRemainBoundedEvenWithLargeFanOutAndNeverUseScoreArtwork() {
        val linked = GuideEdits().adjust(a, GuideAdjustment(b.stationKey, b.stationKey))
        val donor = b.copy(name = "City v United 4-0")
        assertNull(projection(linked, listOf(a, donor)).logo(a))
        val huge = mapOf(b.stationKey to LiveGuideLoader.Schedule.Loaded(List(33_000) { raw.getValue(b.stationKey).programmes.first() }))
        var limited = false
        val schedules = projection(linked).schedules(huge) { limited = true }
        assertTrue(limited)
        assertEquals(LiveGuideLoader.Schedule.Unavailable, schedules[a.stationKey])
        assertSame(huge[b.stationKey], schedules[b.stationKey])
    }

    @Test fun inputRejectsAmbiguousEncodingsAndExcessRecordsAndPrefersTheBaseBeforeRegionalVariants() {
        val extra = xml.replace("""<title lang="fr">""", """<title lang="fr-BE">Belgique</title><title lang="fr">""")
        val guide = parse(extra)
        assertEquals("Nuit", guide.channels.single().programmes(a.stationKey, "fr-FR").single().title)
        val channels = (0..256).joinToString("") { """<channel id="c$it"><display-name>Channel</display-name></channel>""" }
        val programmes = """<programme channel="private.xml" start="20271031013000 +0100" stop="20271031013000 +0000"><title>Show</title></programme>"""
        for (bad in listOf(xml.replace("UTF-8", "UTF-16"), xml.replace("<tv>", "<tv>$channels"),
                xml.replace("</tv>", programmes.repeat(4096) + "</tv>"), xml.replace(" +0100", " +1861"))) {
            assertTrue(runCatching { parse(bad) }.isFailure)
        }
    }

    @Test fun repeatedIdsInOneProviderGroupAreNeverListingOrArtworkChoices() {
        val item = MetaItem(b.id, MediaType.TV, b.name, logo = b.logo)
        val first = Catalog("${a.addonBase}|tv|all", "Main", listOf(item.copy(name = a.name, logo = null)), type = "tv")
        val second = Catalog("${b.addonBase}|tv|all", "Other", listOf(item), type = "tv")
        val mixed = second.copy(items = listOf(item, item.copy(name = "Another")))
        val settings = GuideEdits().adjust(a, GuideAdjustment(b.stationKey, b.stationKey))
            .adjust(b, GuideAdjustment(a.stationKey, a.stationKey))
        for (catalogs in listOf(listOf(first, second, second), listOf(first, mixed))) {
            val board = LiveStationBoard(catalogs)
            val view = projection(settings, board.channels)
            assertTrue(a.stationKey in view.stations)
            assertFalse(b.stationKey in view.stations)
            assertNull(view.source(a))
            assertNull(view.source(b))
            assertNull(view.logo(a))
        }
        val shared = LiveStationBoard(listOf(first, second, second.copy(id = "${b.addonBase}|tv|region")))
        val displayed = shared.channels.single { it.stationKey == a.stationKey }
        assertEquals(b.stationKey, projection(settings, shared.channels).source(displayed)?.stationKey)
    }

    @Test fun exactXmlRepeatsCompareAllMetadataNotJustChosenLanguageAndTimes() {
        val record = "<programme" + xml.substringAfter("<programme").substringBefore("</programme>") + "</programme>"
        fun doubled(other: String) = parse(xml.replace("</tv>", other + "</tv>")).channels.single().listings
        assertEquals(1, doubled(record).size)
        assertEquals(2, doubled(record.replace("Nuit", "Minuit")).size)
        assertEquals(2, doubled(record.replace("</programme>", "<category>Weather</category></programme>")).size)
    }

    @Test fun borrowingSportsPreservesScoreMaskingAndEventClassification() {
        val sports = b.copy(eventChannel = true)
        val original = listings(sports, video("Blue won").put("overview", "Blue beat Red"), video("Recap", 60))
        val settings = GuideEdits().adjust(a, GuideAdjustment(b.stationKey))
        val view = projection(settings, listOf(a, sports))
        val mapped = view.schedules(mapOf(b.stationKey to original))
        val show = (mapped.getValue(a.stationKey) as LiveGuideLoader.Schedule.Loaded).programmes.first()
        val event = GuideBrowse.eventProgramme(GuideBrowse.eventStation(a), show)
        assertTrue(event)
        assertNull(safeGuideText(show.title, event))
        assertNull(safeGuideText(requireNotNull(show.overview), event))
        assertEquals(show, GuideBrowse.search(listOf(a), mapped, now, "Blue", true).single().programme)
    }

    @Test fun borrowedXmlSportsKeepTitleAndDescriptionProtectionsAfterReopening() {
        val basic = xml.replace("Night &amp; Day", "Blue won").replace("Opening", "Blue beat Red")
        for (source in listOf(basic.replace("</programme>", "<category>Sports</category></programme>"),
                basic.replace("North", "Local Sports"))) {
            val guide = parse(source)
            val linked = GuideEdits(local = guide).adjust(a, GuideAdjustment(guide.channels.single().key))
            val reopened = requireNotNull(GuideEdits.decode(linked.encode()))
            val show = row(reopened)
            val event = GuideBrowse.eventProgramme(GuideBrowse.eventStation(a), show)
            assertTrue(event)
            assertNull(safeGuideText(show.title, event))
            assertNull(safeGuideText(requireNotNull(show.overview), event))
            assertFalse(requireNotNull(reopened.encode()).contains("<category>"))
            assertTrue(show.displayOnly)
            assertNull(show.occurrence)
        }
    }
}
