package com.vortx.android.ui.viewmodel

import com.vortx.android.engine.WatchedRelease
import com.vortx.android.engine.WatchedRelease.Companion.EpisodeLabelCheck
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaRef
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.Playable
import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.profile.LastStreamStore
import com.vortx.android.profile.ProfileStore
import com.vortx.android.profile.UserProfile
import com.vortx.android.sources.SourcePinOrigin
import com.vortx.android.sources.SourcePrefsSnapshot
import com.vortx.android.sync.RevisionContext
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test

class ContinueWatchingLabelTest {
    private val installed = SourceInstallation()
    private val profile = UserProfile.OWNER_ID
    private val context = RevisionContext()
    private val previous = Episode("tt0001:1:5", "Episode 5", 1, 5)
    private val target = Episode("tt0001:1:6", "Episode 6", 1, 6)
    private fun show(name: String, year: String? = null) = MetaDetail("tt0001", MediaType.SERIES, name,
        releaseInfo = year, videos = listOf(previous, target))
    private fun link(name: String) = "https://media.invalid/d/" +
        java.net.URLEncoder.encode(name, "UTF-8").replace("+", "%20")
    private fun row(file: String, news: Boolean = false) = StreamSource(file, "Addon", "1080p",
        url = if (news) null else link(file), nzbUrl = if (news) "https://news.invalid/item" else null,
        filename = file, nativePlaybackToken = "token", sourceInstallation = installed)
    private fun check(row: StreamSource, detail: MetaDetail, expected: Boolean, saved: LastStreamStore.Record? = null) {
        val labels = upNextLabels(detail, target, saved, listOf(group(row)), profile)
        val selected = continueWatchingSources(null, row, listOf(row), null, target, episodeCheck = labels)
        assertEquals("${row.filename} / ${row.description}", expected, selected.isNotEmpty())
    }

    @Before fun launch() {
        LastStreamStore.resetOwnerForTest()
        LastStreamStore.activateAccount("viewer")
    }
    @After fun quit() = LastStreamStore.resetOwnerForTest()

    @Test fun bracketCreditsAreNotNamesAndCannotHideClipsOrAnotherEpisode() {
        val detail = show("Solo Leveling")
        val start = ContinueWatchingStart(target, 0, EpisodeLabelCheck(detail, target))
        fun accepts(name: String, expected: Boolean) {
            for (news in listOf(false, true)) check(row(name, news), detail, expected)
            assertEquals(name, expected, start.acceptsPlayback(Playable(link(name), detail.name), detail.id, profile, null))
        }
        for (name in listOf("[SubsPlease] Solo Leveling - 06 (1080p) [9F8E7D6C].mkv",
            "[DKB] Solo Leveling - S01E06 [1080p][HEVC x265 10bit][Multi-Subs].mkv",
            "[Yameii] Solo Leveling - S01E06 [English Dub] [CR WEB-DL 1080p] [9F8E7D6C].mkv",
            "[TorrentCouch]Solo.Leveling.S01E06.1080p.WEB-DL.mkv")) accepts(name, true)
        for (tag in listOf("Trailer", "sample", "preview", "teaser", "bonus", "NCED", "featurette",
            "S01E07", "S02", "Episode 7")) accepts("[$tag] Solo Leveling - S01E06 [1080p].mkv", false)
        accepts("[SubsPlease] Frieren - 06 (1080p) [9F8E7D6C].mkv", false)
        accepts("[DKB] Solo Leveling Arise - S01E06 [1080p].mkv", false)
        val direct = link("[DKB] Solo Leveling - S01E06 [1080p].mkv")
        for (folder in listOf("Trailer", "S02", "S01E07", "Solo.Leveling.Arise.S01E06"))
            assertFalse(start.acceptsPlayback(Playable(direct.replace("/d/", "/d/$folder/"), detail.name), detail.id, profile, null))
    }

    @Test fun headingsYieldOnlyToANamedNumberedRelease() {
        val detail = show("Severance", "2022")
        val file = "Severance.S01E06.1080p.ATVP.WEB-DL.DDP5.1.H.264-FLUX.mkv"
        for (news in listOf(false, true)) {
            val source = row(file, news)
            for (heading in listOf("Severance 1080p S01", "Severance WEB-DL S01", "Severance (2022-2025) S01",
                "Up next: S01E06", "Episode: S01E06", "Separacion S01", "Season Pack S01", "1080p Severance S01E06"))
                check(source.copy(description = "$heading\n$file"), detail, true)
            check(source.copy(description = "Severance.S01.1080p.ATVP.WEB-DL.DDP5.1.H.264-FLUX → $file"), detail, true)
            for (heading in listOf("Severance US S01", "1080p Severance UK S01", "Severance 1080p (1998) S01",
                "Severance (1998) S01E06", "Severance S02", "Severance S02 | S01E06",
                "Title: [Trailer] Severance S01E06", "📁 [NCED] Severance S01E06", "File: [bonus] Severance S01E06",
                "Trailer S01E06", "Bonus S01E06", "Episode: S01E07", "Other.S01E06.1080p.mkv"))
                check(source.copy(description = "$heading\n$file"), detail, false)
            check(row("S01E06.mkv", news).copy(description = "Other S01E06"), detail, false)
            check(source.copy(quality = "[Trailer] S01E06"), detail, false)
        }
    }

    @Test fun aSeasonCollectionCanContainTheSelectedSeason() {
        val detail = show("The Office US", "2005")
        val file = "The Office (US) (2005) - S01E06 - Hot Girl 1080p BluRay x265-Silence.mkv"
        val source = row(file, true)
        check(source.copy(description = "The Office US S01-S09 1080p BluRay x265-Silence\n$file"), detail, true)
        check(source.copy(description = "The Office US S02-S09 1080p BluRay x265-Silence\n$file"), detail, false)
    }

    @Test fun aYearInTheTitleIsNotTheBroadcastYear() {
        for ((name, year) in listOf("Reply 1988" to "2015", "Class of 2007" to "2023",
            "Space: 1999" to "1975", "Blade Runner 2099" to "2026")) {
            val detail = show(name, year)
            val title = name.replace(":", "").replace(' ', '.')
            for (news in listOf(false, true)) {
                val source = row("$title.S01E06.1080p.WEB-DL-TEAM.mkv", news)
                check(source, detail, true)
                assertTrue(WatchedRelease.permitsPickedMember(source, detail, target))
                check(row("$title.1978.S01E06.1080p.WEB-DL-TEAM.mkv", news), detail, false)
            }
        }
        check(row("Reply.1997.S01E06.1080p.WEB-DL.mkv", true), show("Reply 1988", "2015"), false)
        check(row("Battlestar.Galactica.1978.S01E06.mkv", true), show("Battlestar Galactica", "2004"), false)
    }

    private fun group(source: StreamSource, base: String = "https://addon.invalid/manifest.json"): StreamGroup {
        val descriptor = JSONObject().put("transportUrl", base).put("manifest", JSONObject().put("name", "Addon"))
        val origin = SourcePinOrigin.installed(profile, listOf(descriptor)).getValue(base)
        return StreamGroup("Addon", listOf(source), base, origin)
    }

    private fun store() = LastStreamStore(context) { profile }

    private fun release(series: String, number: Int, team: String, key: String, news: Boolean,
                        mode: String = "SDR", audio: String? = null): StreamSource {
        val name = "$series.S01E0$number.1080p.WEB-DL.$mode.x265-$team.mkv"
        return row(name, news).copy(id = key, nativePlaybackToken = "token-$key",
            url = if (news) null else "https://media.invalid/open/$key?sig=private-$key",
            nzbUrl = if (news) "https://news.invalid/entry/$key?sig=private-$key" else null,
            description = audio?.let { "Audio: $it" })
    }

    private fun remembered(detail: MetaDetail, watched: StreamSource, choice: String? = null,
                           heard: String? = null, progress: String? = null): LastStreamStore.Record {
        val video = Playable(watched.url ?: "https://media.invalid/resolved", detail.name, watchPartyVideoId = previous.id,
            mediaRef = MediaRef(true, detail.id, season = 1, episode = 5, title = detail.name))
        store().saveReady(detail.id, detail.type, video, watched, null, null, "presented", listOf(group(watched)), choice, heard)
        if (progress != null) store().saveProgress(detail.id, "presented", 10_000L, force = true, heardLanguage = progress)
        store().saveProgress(detail.id, "stale", 11_000L, force = true, heardLanguage = "de")
        LastStreamStore.resetOwnerForTest()
        LastStreamStore.activateAccount("viewer")
        return requireNotNull(store().load(detail.id, detail.type))
    }

    private fun ordered(detail: MetaDetail, saved: LastStreamStore.Record, vararg choices: StreamSource,
                        prefs: SourcePrefsSnapshot = SourcePrefsSnapshot.DEFAULT, pin: Boolean = false,
                        origin: String = previous.id, owner: String = profile, selected: Episode = target): List<StreamSource> {
        val groups = listOf(group(choices.first()).copy(streams = choices.toList()))
        val labels = upNextLabels(detail, selected, saved, groups, owner)
        return continueWatchingSources(null, choices.first(), choices.toList(), null, selected, episodeCheck = labels,
            keepOrder = pin || prefs.useAddonOrder)
            .orderedForUpNext(saved, origin, selected, groups, owner, prefs, pin, labels.seasonYear, detail.name)
    }

    @Test fun aPlainNameSettlesALongerNameOnlyWithinTheSameTeam() {
        for (news in listOf(true, false)) for ((title, wrong) in listOf("Dark" to "Dark.Matter",
            "Ghosts" to "Ghosts.of.Beirut", "You" to "You.Me.Her", "From" to "From.Dusk.Till.Dawn")) {
            val detail = show(title)
            val saved = remembered(detail, release(wrong, 5, "FLUX", "before", news))
            val other = release(wrong, 6, "FLUX", "other", news)
            val right = release(title, 6, "NTb", "right", news)
            val own = release(title, 6, "FLUX", "own", news)
            assertEquals(title, listOf(other, right), ordered(detail, saved, other, right))
            assertEquals(title, listOf(other, right), ordered(detail, saved, right, other))
            assertEquals(title, listOf(own, other, right), ordered(detail, saved, right, other, own))
            assertEquals(title, listOf(own, other), ordered(detail, saved, own, other))
            assertEquals(title, listOf(other, own), ordered(detail, saved, other, own, pin = true))
            val english = SourcePrefsSnapshot.DEFAULT.copy(audioLanguages = listOf("en"))
            val dub = own.copy(description = "Audio: German")
            assertEquals(title, listOf(other), ordered(detail, saved, dub, other, prefs = english))
            check(other, detail, false)
            check(other, detail, true, saved)
        }
    }

    @Test fun aPlainRowWinsWithinTheSameReleaseButAnUnfamiliarHeadingIsStillUsable() {
        val detail = show("Fargo")
        for (news in listOf(true, false)) for (family in listOf(null, "fixed")) {
            val saved = remembered(detail, release("Fargo", 5, "FLUX", "old", news).copy(bingeGroup = family))
            val plain = release("Fargo", 6, "FLUX", "plain", news).copy(bingeGroup = family)
            for (heading in listOf("Kitchen Show S01", "The Sopranos S01E06", "Fargo Extra S01", "Kitchen Show", "Best Match")) {
                val odd = release("Fargo", 6, "FLUX", "odd", news).copy(bingeGroup = family,
                    description = "$heading\n${plain.filename}")
                assertEquals(heading, listOf(plain, odd), ordered(detail, saved, odd, plain))
                assertEquals(listOf(odd, plain), ordered(detail, saved, odd, plain, pin = true))
                assertEquals(listOf(odd, plain), ordered(detail, saved, odd, plain,
                    prefs = SourcePrefsSnapshot.DEFAULT.copy(useAddonOrder = true)))
                assertEquals(listOf(odd), ordered(detail, saved, odd))
                assertEquals(listOf(plain, odd), ordered(detail, saved, plain, odd))
            }
        }
    }

    @Test fun aPresentedUngroupedTeamOrdersOnlyAdmittedRowsFromItsOwnInstallation() {
        for (news in listOf(true, false)) {
            val detail = show("Money Heist")
            val saved = remembered(detail, release("La.Casa.de.Papel", 5, "FLUX", "prior", news, "HDR10"))
            val same = release("La.Casa.de.Papel", 6, "FLUX", "same", news, "HDR10")
            val other = release("Money.Heist", 6, "NTb", "other", news)
            val sdr = release("La.Casa.de.Papel", 6, "FLUX", "sdr", news)
            assertNull(saved.editionKey)
            assertNull(saved.dialogue)
            assertEquals(listOf(same, sdr, other), ordered(detail, saved, other, sdr, same))
            assertEquals(listOf(same, sdr), ordered(detail, saved, sdr, same))
            assertEquals(listOf(other), ordered(detail, saved, other))
            assertEquals(listOf(other, same), ordered(detail, saved, other, same, pin = true))
            assertEquals(listOf(other, same), ordered(detail, saved, other, same,
                prefs = SourcePrefsSnapshot.DEFAULT.copy(useAddonOrder = true)))
            for (prefs in listOf(SourcePrefsSnapshot.DEFAULT.copy(preferTerms = listOf("NTb")),
                SourcePrefsSnapshot.DEFAULT.copy(excludeTerms = listOf("remux"), avoidBehavior = "rank")))
                assertEquals(listOf(same, other), ordered(detail, saved, other, same, prefs = prefs))
            assertEquals(listOf(other, same), ordered(detail, saved, other, same, origin = target.id))
            assertEquals(listOf(other), ordered(detail, saved, other, same, owner = "child"))
            check(same.copy(filename = same.filename!!.replace("E06", "E07")), detail, false, saved)
            check(same.copy(filename = same.filename.replace("Papel", "Papel.Other")), detail, false, saved)
            val text = context.getSharedPreferences(ProfileStore.PREFS_FILE, android.content.Context.MODE_PRIVATE)
                .all.values.joinToString()
            assertFalse(text.contains("FLUX") || text.contains("Papel") || text.contains("media.invalid") ||
                text.contains("news.invalid") || text.contains("private-prior") || text.contains("token-prior"))
            LastStreamStore.activateAccount("another")
            assertNull(store().load(detail.id, detail.type))
            LastStreamStore.activateAccount("viewer")
        }
    }

    @Test fun aFallbackTrackCannotOverrideTheConfiguredLanguagesOrVetoTheOnlyCopy() {
        val detail = show("Fargo")
        val english = SourcePrefsSnapshot.DEFAULT.copy(audioLanguages = listOf("en"))
        for (news in listOf(true, false)) {
            val saved = remembered(detail, release("Fargo", 5, "FLUX", "old", news), heard = "fr")
            assertNull(saved.editionKey)
            assertNull(saved.dialogue)
            val en = release("Fargo", 6, "NTb", "en", news, audio = "English")
            val fr = release("Fargo", 6, "NTb", "fr", news, audio = "French")
            val unknown = release("Fargo", 6, "NTb", "unlabelled", news)
            val same = release("Fargo", 6, "FLUX", "same", news, audio = "English")
            assertEquals(listOf(en, unknown, fr), ordered(detail, saved, en, unknown, fr, prefs = english))
            assertEquals(listOf(same, en, unknown, fr), ordered(detail, saved, en, unknown, fr, same, prefs = english))
            assertEquals(listOf(fr, unknown, en), ordered(detail, saved, en, unknown, fr,
                prefs = english.copy(audioLanguages = listOf("en", "fr"))))
            assertEquals(listOf(fr), ordered(detail, saved, fr, prefs = english))
            assertEquals(listOf(en), ordered(detail, saved, en, prefs = english))
            assertEquals(listOf(en), ordered(detail, saved, fr, en, prefs = english.copy(preferredAudioOnly = true)))
            assertEquals(listOf(en, fr), ordered(detail, saved, en, fr, prefs = english, pin = true))
            assertEquals(listOf(en, fr), ordered(detail, saved, en, fr, prefs = english.copy(useAddonOrder = true)))
            assertEquals(listOf(en, fr), ordered(detail, saved, en, fr, prefs = english, origin = target.id))
        }
    }

    @Test fun heardMainAudioCanOrderTheSameTeamButCannotBecomePlaybackIntentOrBroadenTheFilter() {
        val detail = show("Fargo")
        val english = SourcePrefsSnapshot.DEFAULT.copy(audioLanguages = listOf("en"))
        for ((news, family) in listOf(true to null, false to null, false to "fixed")) {
            val before = release("Fargo", 5, "FLUX", "old", news).copy(bingeGroup = family)
            val en = release("Fargo", 6, "FLUX", "english", news, audio = "English").copy(bingeGroup = family)
            val fr = release("Fargo", 6, "FLUX", "french", news, audio = "French").copy(bingeGroup = family)
            for (saved in listOf(remembered(detail, before, heard = "fra"),
                remembered(detail, before, heard = "en", progress = "fr"))) {
                assertEquals("fr", saved.format?.rankingLanguage)
                assertNull(saved.dialogue)
                assertEquals(listOf(en, fr), ordered(detail, saved, fr, en, prefs = english))
                assertEquals(listOf(fr), ordered(detail, saved, fr, prefs = english))
                val bilingual = english.copy(audioLanguages = listOf("en", "fr"))
                for (prefs in listOf(bilingual, bilingual.copy(preferTerms = listOf("English")),
                    bilingual.copy(avoidBehavior = "rank", excludeTerms = listOf("remux"))))
                    assertEquals(listOf(fr, en), ordered(detail, saved, en, fr, prefs = prefs))
                val strict = english.copy(preferredAudioOnly = true)
                assertEquals(listOf(en), ordered(detail, saved, fr, en, prefs = strict))
                assertEquals(listOf(en), ordered(detail, saved, fr, en, prefs = strict, pin = true))
                assertEquals(listOf(en), ordered(detail, saved, fr, en, prefs = strict.copy(useAddonOrder = true)))
                assertEquals(listOf(en, fr), ordered(detail, saved, en, fr, prefs = english, pin = true))
                assertEquals(listOf(en, fr), ordered(detail, saved, en, fr, prefs = english.copy(useAddonOrder = true)))
                assertEquals(listOf(en, fr), ordered(detail, saved, en, fr, prefs = english.copy(preferTerms = listOf("English"))))
            }
            if (family != null) {
                val manual = remembered(detail, before, choice = "fra", heard = "eng")
                assertEquals("fr", manual.dialogue)
                assertEquals(listOf(fr, en), ordered(detail, manual, en, fr, prefs = english))
                assertEquals(listOf(en), ordered(detail, manual, fr, en, prefs = english.copy(preferredAudioOnly = true)))
            }
            val chosen = remembered(detail, before, choice = "eng", heard = "fra")
            assertEquals("en", chosen.format?.rankingLanguage)
            assertEquals(listOf(en, fr), ordered(detail, chosen, fr, en, prefs = english))
            assertNull(remembered(detail, before, heard = "https://media.invalid/?token=abc").format?.rankingLanguage)
            if (family == null) {
                assertNull(chosen.editionKey)
                assertNull(chosen.dialogue)
                assertEquals(LastStreamStore.UpNextMatch.OTHER,
                    chosen.upNextMatch(en, listOf(group(en)), profile, target.season, target.episode))
                val old = chosen.copy(format = chosen.format?.copy(rankingTeam = null, rankingLanguage = null))
                assertEquals(listOf(fr, en), ordered(detail, old, fr, en, prefs = english))
            }
        }
    }

    @Test fun knownTitleNumberSurvivesTheSavedEditionYearCheck() {
        val detail = show("Reply 1988", "2015")
        fun file(series: String, n: Int) = row("$series.S01E0$n.1080p.ATVP.WEB-DL.DDP5.1.H.264-FLUX.mkv")
            .copy(bingeGroup = "fixed")
        val watched = file("Reply.1988", 5)
        val played = Playable(watched.url!!, detail.name, watchPartyVideoId = previous.id,
            mediaRef = MediaRef(true, detail.id, season = 1, episode = 5, title = detail.name, year = 2015))
        store().saveReady(detail.id, detail.type, played, watched, null, null, "mount", listOf(group(watched)))
        val saved = requireNotNull(store().load(detail.id, detail.type))
        val good = file("Reply.1988", 6)
        val other = file("Reply.1997", 6)
        check(good, detail, true, saved)
        check(other, detail, false, saved)
        check(file("Reply", 6), detail, false, saved)
        assertEquals(LastStreamStore.UpNextMatch.TEAM, saved.upNextMatch(good, listOf(group(good)), profile, 1, 6))
        assertEquals(LastStreamStore.UpNextMatch.CONFLICT, saved.upNextMatch(other, listOf(group(other)), profile, 1, 6))
    }

    @Test fun aMisnumberedOrAmbiguousMountCannotTeachANewTitle() {
        val detail = show("Attack on Titan")
        val file = "Shingeki.no.Kyojin.S01E05.1080p.mkv"
        val watched = row(file)
        val next = row(file.replace("E05", "E06"))
        val played = Playable(watched.url!!, detail.name, watchPartyVideoId = previous.id,
            mediaRef = MediaRef(true, detail.id, season = 1, episode = 5))
        for (bad in listOf(watched.copy(filename = "Shingeki.no.Kyojin.mkv"),
            watched.copy(filename = next.filename), watched.copy(description = "Episode S01E09"),
            watched.copy(title = "[TB+] [RD+]"), watched.copy(url = link("Other.S01E05.mkv")))) {
            store().saveReady(detail.id, detail.type, played, bad, null, null, "mount", listOf(group(bad)))
            check(next, detail, false, store().load(detail.id, detail.type))
        }
    }

    @Test fun aliasNeedsThePresentedNumberedFileAfterRestartEvenWithoutATeam() {
        for ((name, alias) in listOf("Attack on Titan" to "Shingeki.no.Kyojin", "The Office" to "The.Office.US",
            "House" to "House.MD", "Law & Order: Special Victims Unit" to "Law.and.Order.SVU")) {
            val detail = show(name)
            for (news in listOf(true, false)) {
                val watched = row("$alias.S01E05.1080p.mkv", news).copy(title = "[TB+] 1080p").let {
                    if (news) it else it.copy(url = "https://media.invalid/file")
                }
                val next = row("$alias.S01E06.1080p.mkv", news)
                val groups = listOf(group(watched))
                val played = Playable(watched.url ?: "https://media.invalid/resolved", name, watchPartyVideoId = previous.id,
                    mediaRef = MediaRef(true, detail.id, season = 1, episode = 5))
                store().saveReady(detail.id, detail.type, played, watched, null, null, "mount", groups)
                LastStreamStore.resetOwnerForTest()
                LastStreamStore.activateAccount("viewer")
                val saved = requireNotNull(store().load(detail.id, detail.type))
                assertNull(saved.editionKey)
                val values = context.getSharedPreferences(ProfileStore.PREFS_FILE, android.content.Context.MODE_PRIVATE)
                    .all.values.joinToString()
                assertFalse(values.contains(alias) || values.contains("media.invalid") || values.contains("news.invalid"))
                check(next, detail, false)
                check(next, detail, true, saved)
                check(next.copy(title = "[TB+] 1080p"), detail, true, saved)
                check(next.copy(title = "[RD+] 1080p"), detail, false, saved)
                check(next.copy(title = "[TB+] [RD+] 1080p"), detail, false, saved)
                check(next, detail, false, saved.copy(format = null))
                check(row("$alias.UK.S01E06.1080p.mkv", news), detail, false, saved)
                check(row("$alias.Other.S01E06.1080p.mkv", news), detail, false, saved)
                val current = group(next)
                val outside = group(next.copy(sourceInstallation = SourceInstallation()), "https://other.invalid/install")
                val labels = upNextLabels(detail, target, saved, listOf(current, outside), profile)
                val routed = ContinueWatchingStart(target, 0, labels.forSource(next))
                val member = requireNotNull(next.filename)
                val result = Playable(link(member), name, watchPartyVideoId = target.id)
                assertTrue(routed.acceptsPlayback(result, detail.id, profile, null))
                assertFalse(routed.copy(episodeCheck = labels.forSource(outside.streams.single()))
                    .acceptsPlayback(result, detail.id, profile, null))
                assertFalse(upNextLabels(detail, target, saved, listOf(current, current), profile).agrees(member))
                assertFalse(upNextLabels(detail, target, saved, listOf(current), "other").agrees(member))
                assertFalse(upNextLabels(detail, target, saved.copy(installation = null), listOf(current), profile)
                    .agrees(member))
                assertTrue(saved.sameVideo(previous.id))
                assertFalse(saved.sameVideo(target.id))
            }
        }
        for ((name, other) in listOf("Dark" to "Dark.Matter", "Money Heist" to "Money.Heist.Korea",
            "You" to "You.Me.Her", "Lupin" to "Lupin.the.Third"))
            check(row("$other.S01E06.1080p.WEB-DL-TEAM.mkv"), show(name), false)
    }

    @Test fun anInstalledLongOrLocalizedNameDoesNotLoseToAnotherTeam() {
        for ((title, alias) in listOf("Spartacus" to "Spartacus.Blood.and.Sand",
            "Demon Slayer" to "Demon.Slayer.Kimetsu.no.Yaiba", "Frieren" to "Frieren.Beyond.Journeys.End",
            "Euphoria" to "Skins", "The Office" to "Office")) {
            val detail = show(title)
            for ((news, family) in listOf(true to null, false to null, false to "fixed")) {
                fun file(series: String, n: Int, team: String) =
                    release(series, n, team, "$series-$n-$team", news).copy(bingeGroup = family)
                val saved = remembered(detail, file(alias, 5, "FLUX"))
                val learned = file(alias, 6, "FLUX")
                val plain = file(title.replace(' ', '.'), 6, "NTb")
                val strict = SourcePrefsSnapshot.DEFAULT.copy(audioLanguages = listOf("en"), preferredAudioOnly = true)
                assertEquals(title, listOf(learned), ordered(detail, saved, learned, prefs = strict))
                assertEquals(title, listOf(learned, plain), ordered(detail, saved, learned, plain))
                assertEquals(title, listOf(learned, plain), ordered(detail, saved, plain, learned))
                val own = file(title.replace(' ', '.'), 6, "FLUX")
                val winner = if (alias.startsWith(title.replace(' ', '.') + ".")) own else learned
                assertEquals(title, winner, ordered(detail, saved, plain, learned, own).first())
                assertEquals(title, listOf(learned, plain), ordered(detail, saved, learned, plain, pin = true))
                assertEquals(title, listOf(plain), ordered(detail, saved, learned, plain, owner = "another"))
                check(learned, detail, false)
                check(file(alias, 7, "FLUX"), detail, false, saved)
                check(file("$alias.Other", 6, "FLUX"), detail, false, saved)
            }
        }
    }

    @Test fun anUncachedOrTinyTeamRowCannotOutrankAnInstantFullEpisode() {
        val detail = show("Fargo")
        for ((news, family) in listOf(true to null, false to null, false to "fixed")) {
            fun file(n: Int, team: String) = release("Fargo", n, team, "$team-$n", news)
                .copy(title = "[RD+] 1080p", bingeGroup = family, videoSize = 1_400_000_000)
            val old = file(5, "FLUX")
            val saved = remembered(detail, old)
            val other = file(6, "NTb")
            val full = file(6, "FLUX")
            assertEquals(listOf(full, other), ordered(detail, saved, other, full))
            val fifth = full.copy(videoSize = 280_000_000)
            assertEquals(fifth, ordered(detail, saved, other, fifth).first())
            assertEquals(other, ordered(detail, saved, fifth.copy(videoSize = 279_999_999), other).first())
            val collection = full.copy(description = "Kitchen Show S01\n${full.filename}")
            for (candidate in listOf(full.copy(videoSize = 90_000_000), full.copy(title = "[RD download] 1080p"))) {
                val plain = candidate.copy(id = "plain", nativePlaybackToken = "plain")
                assertEquals(collection, ordered(detail, saved, plain, collection).first())
                assertEquals(collection, ordered(detail, saved, collection, plain).first())
            }
            for (short in listOf(full.copy(title = "[RD download] 1080p"), full.copy(title = "[TB download] 1080p"),
                full.copy(videoSize = 60_000_000), full.copy(videoSize = null, description = "90 MB"))) {
                assertEquals(other, ordered(detail, saved, other, short).first())
                assertEquals(other, ordered(detail, saved, short, other).first())
            }
            val text = other.copy(videoSize = null, description = "1.4 GB")
            val noSize = saved.copy(source = saved.source.copy(videoSize = null))
            val tiny = full.copy(videoSize = null, description = "90 MB")
            assertEquals(text, ordered(detail, noSize, tiny, text).first())
            assertEquals(other, ordered(detail, saved, other, full.copy(title = "[RD+] [TB+] 1080p")).first())
            assertTrue(ordered(detail, saved, full.copy(title = "[TB download] 1080p")).isEmpty())
            assertEquals(listOf(full), ordered(detail, saved, full))
        }
    }

    @Test fun otherTeamsMustFitTheHeardOrConfiguredLanguageEvenWithoutAnEditionKey() {
        val detail = show("Fargo")
        val prefs = SourcePrefsSnapshot.DEFAULT.copy(audioLanguages = listOf("en"))
        for ((news, family) in listOf(true to null, false to null, false to "fixed")) {
            fun file(team: String, key: String, audio: String?, n: Int = 6) =
                release("Fargo", n, team, key, news, audio = audio).copy(bingeGroup = family)
            val saved = remembered(detail, file("FLUX", "old", "French", 5), heard = "fr")
            val own = file("FLUX", "heard", "French")
            val plain = file("FLUX", "unknown", null)
            val alternate = file("NTb", "also", "French")
            val neutral = file("NTb", "neutral", null)
            val english = file("NTb", "preferred", "English")
            val fallback = file("FLUX", "dub", "German")
            val wrong = file("NTb", "other", "German")
            val expected = listOf(plain, english, neutral, own, alternate, fallback)
            assertEquals(expected, ordered(detail, saved, wrong, fallback, english, neutral, alternate, plain, own, prefs = prefs))
            assertEquals(0, ordered(detail, saved, wrong, prefs = prefs).size)
            assertTrue(ordered(detail, saved, wrong, prefs = prefs, pin = true).isEmpty())
            assertTrue(ordered(detail, saved, wrong, prefs = prefs.copy(useAddonOrder = true)).isEmpty())
            assertEquals(listOf(fallback), ordered(detail, saved, fallback, prefs = prefs))
            assertEquals(listOf(alternate, fallback), ordered(detail, saved, fallback, alternate, prefs = prefs))
            assertEquals(listOf(neutral, fallback), ordered(detail, saved, fallback, neutral, prefs = prefs))
            assertEquals(listOf(english), ordered(detail, saved, alternate, fallback, english,
                prefs = prefs.copy(preferredAudioOnly = true)))
            assertEquals(listOf(english, alternate), ordered(detail, saved, english, alternate,
                prefs = prefs.copy(audioLanguages = listOf("en", "fr"), preferredAudioOnly = true)))
            assertEquals(listOf(plain, alternate), ordered(detail, saved, alternate, plain, prefs = prefs))
            assertEquals(listOf(english, alternate), ordered(detail, saved, english, alternate, prefs = prefs, pin = true))
        }
    }

    @Test fun theTeamHintNeedsTheRightTechnicalFactsAndMaySurviveProgressWithoutAudio() {
        val detail = show("Fargo")
        val before = release("Fargo", 5, "FLUX", "earlier", true).copy(title = "[RD+] 1080p")
        val saved = remembered(detail, before, heard = "fr")
        val next = release("Fargo", 6, "FLUX", "same", true).copy(title = "[RD+] 1080p")
        fun matches(row: StreamSource) = saved.ranksWithTeam(row, listOf(group(row)), profile, 1, 6)
        assertTrue(matches(next))
        for ((from, to) in listOf("1080p" to "720p", "1080p" to "2160p", "WEB-DL" to "HDTV",
            "Fargo." to "Fargo.US.", "Fargo" to "Farscape", "FLUX" to "FLUXY"))
            assertFalse(to, matches(next.copy(filename = next.filename!!.replace(from, to))))
        assertFalse(matches(next.copy(title = "[TB+] 1080p")))
        val playable = Playable("https://media.invalid/resolved", detail.name, watchPartyVideoId = previous.id,
            mediaRef = MediaRef(true, detail.id, season = 1, episode = 5, title = detail.name))
        store().saveReady(detail.id, detail.type, playable, before, null, null, "mounted", listOf(group(before)),
            heardLanguage = "fr")
        store().saveProgress(detail.id, "mounted", 12_000, force = true)
        val retained = requireNotNull(store().load(detail.id, detail.type))
        assertEquals("fr", retained.format?.rankingLanguage)
        assertNull(retained.dialogue)
    }

    @Test fun missingWatchedHeightCannotPullALowerCopyAheadOfTheFirstAdmittedFile() {
        val detail = show("Fargo")
        for (news in listOf(false, true)) {
            val watched = release("Fargo", 5, "FLUX", "old", news)
            val saved = remembered(detail, watched.copy(filename = watched.filename!!.replace(".1080p", ""), title = "WEB-DL"))
            assertNull(saved.format?.height)
            val first = release("Fargo", 6, "NTb", "first", news)
            val own = release("Fargo", 6, "FLUX", "own", news)
            assertEquals(own, ordered(detail, saved, first, own).first())
            for (height in listOf("480p", "720p")) {
                val lower = own.copy(filename = own.filename!!.replace("1080p", height), title = height)
                assertEquals(listOf(first, lower), ordered(detail, saved, first, lower))
                assertEquals(listOf(lower), ordered(detail, saved, lower))
            }
        }
    }

    @Test fun supplementsLoseToTheEpisodeUnlessTheCaptionActuallyNamesIt() {
        for ((news, family) in listOf(true to null, false to null, false to "fixed")) {
            val detail = show("Fargo")
            val saved = remembered(detail, release("Fargo", 5, "FLUX", "old", news).copy(bingeGroup = family))
            val episode = release("Fargo", 6, "NTb", "ordinary", news).copy(bingeGroup = family)
            val own = release("Fargo", 6, "FLUX", "own", news).copy(bingeGroup = family)
            for (word in listOf("Interview", "The.Interview", "Promo", "Recap", "Making.Of", "Commentary",
                "Deleted.Scenes", "Gag.Reel", "Bloopers", "Omake")) {
                val labelled = own.copy(filename = own.filename!!.replace("E06.", "E06.$word."))
                assertEquals(word, episode, ordered(detail, saved, labelled, episode).first())
                assertEquals(word, episode, ordered(detail, saved, episode, labelled).first())
                if (word == "The.Interview") {
                    val actual = target.copy(title = "The Interview")
                    val titled = detail.copy(videos = listOf(previous, actual))
                    assertEquals(labelled, ordered(titled, saved, episode, labelled, selected = actual).first())
                }
            }
        }
    }

    @Test fun changedPresentationStillNeedsTheExactSavedMemberAndCompatibleLabels() {
        val detail = show("Fargo", "2014")
        for (news in listOf(false, true)) for (series in listOf("Fargo", "Fargo.The.Series")) {
            val old = release(series, 5, "FLUX", "old", news).copy(description = "12d", videoSize = 1_500_000_000)
            val saved = remembered(detail, old)
            val fresh = old.copy(description = "13d", nativePlaybackToken = "renewed")
            assertNotNull(saved.episodeMember)
            fun admit(row: StreamSource): Boolean {
                val groups = listOf(group(row))
                val current = currentRememberedSource(groups, saved, profile) ?: return false
                val labels = resumeLabels(detail, previous, saved, current, groups, profile) ?: return false
                return continueWatchingSources(current, null, emptyList(), 1080, previous,
                    requireRemembered = true, episodeCheck = labels).singleOrNull() === row
            }
            assertTrue(series, admit(fresh))
            for (heading in listOf("Fargo S01E06", "Fargo (1998) S01", "Fargo UK S01", "[Trailer] Fargo S01E05",
                "Fargo S01E01-08 1080p Extras"))
                assertFalse(heading, admit(fresh.copy(description = "$heading\n${fresh.filename}")))
            assertFalse(admit(fresh.copy(filename = fresh.filename!!.replace("E05.", "E05.Interview."))))
            assertNull(resumeLabels(detail, target, saved, fresh, listOf(group(fresh)), profile))
            assertNull(resumeLabels(detail, previous, saved, fresh, listOf(group(fresh)), "other"))
            assertNull(resumeLabels(detail, previous, saved, fresh, listOf(group(fresh), group(fresh)), profile))
            val check = requireNotNull(resumeLabels(detail, previous, saved, fresh, listOf(group(fresh)), profile))
            val start = ContinueWatchingStart(previous, 12_000, check.forSource(fresh))
            val file = requireNotNull(fresh.filename)
            assertTrue(start.acceptsPlayback(Playable(link(file), detail.name), detail.id, profile, 1080))
            for (bad in listOf(file.replace("E05", "E06"), file.replace(".S01", ".1998.S01"), "[Omake 05] $file"))
                assertFalse(bad, start.acceptsPlayback(Playable(link(bad), detail.name), detail.id, profile, 1080))
        }
    }

    @Test fun bareNumbersNeedTheSameFirstSeasonAndDoNotHideASecondClaimOrClip() {
        val first = (1..6).map { Episode("tt0001:1:$it", "Episode $it", 1, it) }
        val later = Episode("tt0001:2:6", "Episode 6", 2, 6)
        val detail = show("Spy x Family").copy(videos = first + later)
        fun admits(name: String, wanted: Episode, season: Int): Boolean {
            val source = row(name)
            val labels = upNextLabels(detail, wanted, null, listOf(group(source)), profile, priorSeason = season)
            return continueWatchingSources(null, source, listOf(source), null, wanted, episodeCheck = labels).isNotEmpty()
        }
        val bare = "[Erai-raws] Spy x Family - 06 [1080p][Multiple Subtitle][AB12CD34].mkv"
        assertTrue(admits(bare, target, 1))
        assertFalse(admits(bare, target, 2))
        assertFalse(admits(bare, later, 2))
        assertTrue(admits("[Erai-raws] Spy x Family S2 - 06 [1080p][HEVC x265 10bit].mkv", later, 2))
        for (tail in listOf("07 - Sunset", "06-07", "06.5", "Omake 06", "06 (Clean Ending)", "06 [OVA]"))
            assertFalse(tail, admits("[Erai-raws] Spy x Family S2 - $tail [1080p].mkv", later, 2))
    }

    @Test fun filmNumbersAndBracketCreditsDoNotSupplyEpisodeCoordinates() {
        val film = ContinueWatchingStart(null, 1_000)
        for (name in listOf("[1994] Pulp Fiction - 1080p BluRay x265.mkv", "[007] Goldfinger - 1964 (1080p BluRay x265).mkv",
            "[1974] The Godfather - 2 (1080p BluRay).mkv", "[Special] K-On! The Movie - 1080p.mkv",
            "[SubsPlease] Haikyuu!! Season 4 Movie - 1080p [AB12CD34].mkv",
            "Mission Impossible 2 - 2000 (1080p BluRay).mkv")) {
            assertTrue(name, film.acceptsPlayback(Playable(link(name), name), "movie", profile, null))
            assertTrue(name, film.acceptsPlayback(Playable("https://media.invalid/opaque", name), "movie", profile, null))
        }
        for (name in listOf("Fargo.S01E02.1080p.mkv", "Movie.Trailer.1080p.mkv", "Movie.zip"))
            assertFalse(name, film.acceptsPlayback(Playable(link(name), "Movie"), "movie", profile, null))
        assertFalse(film.acceptsPlayback(Playable("https://media.invalid/opaque?s=1&e=2", "Movie"), "movie", profile, null))
    }

    @Test fun providerPostingSuffixesDoNotSplitThePresentedTeam() {
        val detail = show("Fargo")
        val other = release("Fargo", 6, "NTb", "other", true)
        for (suffix in listOf("-postbot", "-xpost", "-Obfuscated", "[TGx]", "[eztv.re]")) {
            fun own(number: Int, tag: String) = release("Fargo", number, "FLUX$tag", "own-$number", true)
            for ((a, b) in listOf(suffix to "", "" to suffix)) {
                val saved = remembered(detail, own(5, a))
                val same = own(6, b)
                assertEquals(suffix, listOf(same, other), ordered(detail, saved, other, same))
            }
        }
    }
}
