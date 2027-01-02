package com.vortx.android.ui.viewmodel

import com.vortx.android.data.StreamLoadUpdate
import com.vortx.android.debrid.DebridCoordinator
import com.vortx.android.debrid.DebridOwnerScope
import com.vortx.android.debrid.DebridOwnerToken
import com.vortx.android.debrid.DebridResolver
import com.vortx.android.debrid.DebridService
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
import com.vortx.android.sources.SourceRequestFence
import com.vortx.android.sync.RevisionContext
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.MutableStateFlow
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
                "Up next: S01E06", "Episode: S01E06", "Separacion S01", "Season Pack S01", "Severance S02",
                "1080p Severance S01E06"))
                check(source.copy(description = "$heading\n$file"), detail, true)
            check(source.copy(description = "Severance.S01.1080p.ATVP.WEB-DL.DDP5.1.H.264-FLUX → $file"), detail, true)
            for (heading in listOf("Severance US S01", "1080p Severance UK S01", "Severance 1080p (1998) S01",
                "Severance (1998) S01E06", "Severance S02E07", "Severance S02 | S01E06",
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
        // A display-only season range cannot veto this exact credited episode.
        check(source.copy(description = "The Office US S02-S09 1080p BluRay x265-Silence\n$file"), detail, true)
        check(source.copy(description = "The Office US S02-S09 720p BluRay x265-Silence\n$file"), detail, false)
        check(source.copy(filename = "The Office US S02-S09/$file"), detail, false)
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

    @Test fun anInstalledResumeMayRepeatTheExactFileNumberButCannotLendItToAnotherRelease() {
        val episode = Episode("tt0001:7:1", "Episode 1", 7, 1)
        val detail = show("Example Chronicles").copy(videos = listOf(episode))
        val name = "Example.Chronicles.S01E143.1080p.WEB-DL.x265-TeamOne.mkv"
        for (icon in listOf("📄", "📂")) {
            val source = row(name).copy(title = "[TB+] 1080p", description = "$icon $name\n💾 678.5 MB",
                videoSize = 711_000_000, bingeGroup = "group|1080p")
            val groups = listOf(group(source))
            val video = Playable(source.url!!, source.title, watchPartyVideoId = episode.id,
                mediaRef = MediaRef(true, detail.id, season = 7, episode = 1, title = detail.name))
            store().saveReady(detail.id, detail.type, video, source, null, null, "mounted", groups)
            LastStreamStore.resetOwnerForTest()
            LastStreamStore.activateAccount("viewer")
            val saved = requireNotNull(store().load(detail.id, detail.type))
            assertNull(saved.source.filename)
            assertTrue(saved.url.isEmpty())
            val remembered = requireNotNull(currentRememberedSource(groups, saved, profile))
            fun proof(row: StreamSource = remembered, record: LastStreamStore.Record = saved,
                      raw: List<StreamGroup> = listOf(group(row)), viewer: String = profile) =
                sameFileResumeLabels(detail, episode, record, row, raw, viewer)
            val check = requireNotNull(proof())
            assertTrue(continueWatchingSources(remembered, null, emptyList(), 1080, episode, requireRemembered = true).isEmpty())
            assertEquals(listOf(remembered), continueWatchingSources(remembered, null, emptyList(), 1080, episode,
                requireRemembered = true, episodeCheck = check))
            val start = ContinueWatchingStart(episode, 123_000, check.forSource(remembered))
            assertTrue(start.acceptsPlayback(video, detail.id, profile, 1080))
            assertFalse(start.acceptsPlayback(video.copy(transportUrl = link("unknown.mkv")), detail.id, profile, 1080))
            assertFalse(start.acceptsPlayback(video.copy(watchPartyVideoId = "tt0001:7:2"), detail.id, profile, 1080))
            assertFalse(start.acceptsPlayback(video, detail.id, profile, 2160))
            for (other in listOf(name.replace("143", "144"), name.replace("TeamOne", "TeamTwo"),
                name.replace("Example.Chronicles", "Other.Show"), "unknown.mkv")) {
                assertNull(other, proof(source.copy(filename = other)))
                assertNull(other, proof(source.copy(description = "$icon $other")))
                assertFalse(other, start.acceptsPlayback(video.copy(title = other), detail.id, profile, 1080))
                assertFalse(other, start.acceptsPlayback(video.copy(url = link(other)), detail.id, profile, 1080))
            }
            assertNull(proof(source.copy(filename = null)))
            assertNull(proof(source.copy(nativePlaybackToken = null)))
            assertNull(proof(source.copy(sourceInstallation = null)))
            assertNull(proof(record = saved.copy(videoKey = null)))
            assertNull(proof(record = saved.copy(mediaId = "other")))
            assertNull(proof(raw = groups + groups))
            assertNull(proof(viewer = "other"))
            assertNull(sameFileResumeLabels(detail, episode.copy(episode = 2), saved, source, groups, profile))
            // An older release-only receipt must reproduce the URL's exact file claim too.
            val release = saved.copy(fileKey = null, episodeMember = null)
            assertNotNull(proof(record = release))
            val changed = source.copy(filename = name.replace("143", "144"))
            assertTrue(release.matches(changed))
            assertNull(proof(changed, release))
        }
    }

    @Test fun installedCountsStayWithThePresentedFileAndTheImmediateSuccessor() {
        fun ep(s: Int, n: Int) = Episode("tt0001:$s:$n", "Episode $n", s, n)
        val next = ep(7, 2)
        val old = ep(7, 1)
        val series = "Example Chronicles"
        fun verify(label: String, from: Episode = old, to: Episode = next, named: Boolean = true,
                   compact: Boolean = false) {
            val detail = show(series).copy(videos = listOf(from, to))
            fun file(name: String) = row(name).copy(nativePlaybackToken = name, bingeGroup = "g|1080p",
                videoSize = 700_000_000, url = if (named) link(name) else "https://media.invalid/d/" + name.hashCode().toUInt())
            val watched = file(label)
            val watch = Playable(watched.url!!, series, watchPartyVideoId = from.id,
                mediaRef = MediaRef(true, detail.id, season = from.season, episode = from.episode, title = series))
            store().saveReady(detail.id, detail.type, watch, watched, null, null, "mounted", listOf(group(watched)))
            LastStreamStore.resetOwnerForTest()
            LastStreamStore.activateAccount("viewer")
            val saved = requireNotNull(store().load(detail.id, detail.type))
            assertNull(saved.source.filename)
            assertTrue(saved.url.isEmpty())
            val resume = requireNotNull(resumeLabels(detail, from, saved, watched, listOf(group(watched)), profile)) { label }
            assertEquals(label, listOf(watched), continueWatchingSources(watched, null, emptyList(), null, from,
                requireRemembered = true, episodeCheck = resume))
            assertTrue(ContinueWatchingStart(from, 123, resume).acceptsPlayback(watch, detail.id, profile, null))
            fun advance(n: Int) = file(if (compact)
                label.replace(".112.", "." + (to.season * 100 + to.episode + n - 144) + ".")
                else label.replace("143", n.toString()).replace("E20.", "E" + (n - 123) + "."))
            val good = advance(144)
            val wrong = advance(145)
            val ordinary = file("Example.Chronicles.S0" + to.season + "E0" + to.episode + ".1080p.WEBRip.AV1.10bit.Opus.2.0-TeamOne.mkv")
            fun choose(vararg rows: StreamSource, owner: String = profile, target: Episode = to,
                       meta: MetaDetail = detail): List<StreamSource> {
                val groups = listOf(group(rows.first()).copy(streams = rows.toList()))
                val check = upNextLabels(meta, target, saved, groups, owner, wholeList = true)
                return continueWatchingSources(null, rows.first(), rows.toList(), null, target, episodeCheck = check)
                    .orderedForUpNext(saved, from.id, target, groups, owner, SourcePrefsSnapshot.DEFAULT, false,
                        check.seasonYear, meta.name, check)
            }
            assertEquals(label, good, choose(wrong, ordinary, watched, good).firstOrNull())
            assertTrue(label, choose(wrong, watched).isEmpty())
            if (!compact) assertFalse(label, good in choose(good, owner = "another"))
            assertTrue(label, choose(good, target = ep(7, 4), meta = detail.copy(videos = detail.videos + ep(7, 4))).isEmpty())
            if (!compact) assertTrue(label, choose(good.copy(bingeGroup = "other")).isEmpty())
            assertTrue(label, choose(good.copy(description = "Example.Chronicles.S07E03")).isEmpty())
            assertTrue(label, choose(good.copy(url = wrong.url)).isEmpty() || !named)
            assertTrue(label, choose(good.copy(url = good.url + "?episode=3")).isEmpty())
            if ("-TeamOne" in label) {
                val rival = file(good.filename!!.replace("-TeamOne", "-Other"))
                assertEquals(label, good, choose(rival, good).firstOrNull())
                assertEquals(label, rival, choose(rival).firstOrNull())
            }
            val start = ContinueWatchingStart(to, 0, upNextLabels(detail, to, saved, listOf(group(good)), profile).forSource(good))
            assertTrue(label, start.acceptsPlayback(Playable(good.url!!, series), detail.id, profile, null))
            assertFalse(label, start.acceptsPlayback(Playable(wrong.url!!, series), detail.id, profile, null))
        }
        val tail = "1080p.WEBRip.AV1.10bit.Opus.2.0-TeamOne.mkv"
        for (format in listOf("Example.Chronicles.143.", "Example.Chronicles.E143.", "Example.Chronicles.S07E143.",
            "Example.Chronicles.S01E143.", "Example.Chronicles.S08E20.", "Example Chronicles - 143 - ",
            "Example Chronicles Ep 143 ", "Example Chronicles Episode 143 ", "143 - Example Chronicles ")) {
            verify(format + tail)
            verify(format + tail, ep(6, 31), old, named = false)
        }
        verify("[TeamOne]_Example_Chronicles_143_[1080p].mkv")
        verify("Example Chronicles - 143 [1080p]-TeamOne.mkv")
        verify("143.mkv")
        verify("Example.Chronicles.112.1080p.hdtv-team.mkv", ep(1, 12), ep(2, 1), compact = true)
    }

    @Test fun aNamedInstalledEpisodeCanRenewItsTicketButNotItsMemberOrCatalogueTarget() {
        val from = Episode("tt0001:7:1", "Episode 1", 7, 1)
        val next = Episode("tt0001:7:2", "Episode 2", 7, 2)
        val detail = show("Example Chronicles").copy(videos = listOf(from, next))
        for (provider in listOf("direct", "Comet", "MediaFusion", "Torrentio")) {
            fun file(n: Int, episode: Int, ticket: String, index: Int = n): StreamSource {
                val name = "Example.Chronicles.E$n.1080p.WEB-DL.AV1-Team.mkv"
                val hash = "a".repeat(40)
                val url = when (provider) {
                    "Comet" -> "comet.invalid/$ticket/playback/$hash/0/$index/7/$episode"
                    "MediaFusion" -> "fusion.invalid/streaming_provider/$ticket/playback/torbox/$hash/7/$episode"
                    "Torrentio" -> "torrentio.strem.fun/resolve/torbox/$ticket/$hash/null/$index"
                    else -> "$ticket.invalid/play/$ticket"
                }
                return row(name).copy(title = "[TB+] $provider 1080p", nativePlaybackToken = ticket,
                    description = "📄 $name\n💾 678 MB", videoSize = 710_000_000, bingeGroup = "addon|1080p",
                    url = "https://$url/$name")
            }
            val watched = file(143, 1, "old")
            val player = Playable(watched.url!!, detail.name, watchPartyVideoId = from.id,
                mediaRef = MediaRef(true, detail.id, season = 7, episode = 1, title = detail.name))
            store().saveReady(detail.id, detail.type, player, watched, null, null, "mounted", listOf(group(watched)))
            LastStreamStore.resetOwnerForTest()
            LastStreamStore.activateAccount("viewer")
            val saved = requireNotNull(store().load(detail.id, detail.type))
            val fresh = file(143, 1, "fresh")
            val groups = listOf(group(fresh))
            assertEquals(provider, fresh, currentRememberedSource(groups, saved, profile))
            assertNotNull(provider, resumeLabels(detail, from, saved, fresh, groups, profile))
            assertNull(currentRememberedSource(groups, saved, "another"))
            assertFalse(saved.samePresentedMember(file(144, 2, "other")))
            assertFalse(saved.samePresentedMember(fresh.copy(title = "[RD+] 1080p")))
            assertFalse(saved.samePresentedMember(fresh.copy(description = "Example Chronicles 145 1080p")))
            assertFalse(saved.samePresentedMember(fresh.copy(url = fresh.url + "?episode=3")))
            val good = file(144, 2, "again")
            fun follows(row: StreamSource): Boolean {
                val check = upNextLabels(detail, next, saved, listOf(group(row)), profile)
                return continueWatchingSources(null, row, listOf(row), 1080, next, episodeCheck = check).isNotEmpty()
            }
            assertTrue(provider, follows(good))
            assertFalse(follows(file(145, 2, "wrong")))
            assertFalse(follows(good.copy(description = "Example Chronicles 145 1080p")))
            if (provider == "Comet" || provider == "MediaFusion") assertFalse(follows(file(144, 3, "wrong")))
            if (provider == "Torrentio" || provider == "Comet") {
                assertFalse(saved.samePresentedMember(file(143, 1, "fresh", 144)))
                val repeated = file(144, 2, "again", 143)
                assertFalse(follows(repeated))
                assertFalse(follows(repeated.copy(url = repeated.url!!.replace("/143/", "/0143/"))))
            }
        }
    }

    @Test fun aStandaloneFilmCannotSubstituteForAnEpisodeOfTheSeries() {
        check(row("Example.The.Movie.2007.1080p.BluRay.AV1-Team.mkv"), show("Example"), false)
        check(row("Example.Movie.Club.S01E06.1080p.WEB-Team.mkv"), show("Example Movie Club"), true)
    }

    @Test fun aSavedPackProofNamesOneFileAndAllowsOnlyItsDistinctNeighbour() {
        val from = Episode("tt0001:7:1", "Episode 1", 7, 1)
        val to = Episode("tt0001:7:2", "Episode 2", 7, 2)
        val detail = show("Harbour").copy(videos = listOf(from, to))
        val hash = "a".repeat(40)
        for (pack in listOf(true, false)) {
            fun member(n: Int): StreamSource {
                val name = "[SubsPlease] Harbour - $n (1080p) [ABCD12" + (n % 90) + "].mkv"
                val base = if (pack) "https://torrentio.strem.fun/resolve/realdebrid/KEY/$hash/null/$n/"
                    else "https://$n-4.download.real-debrid.com/d/ABCDEFGH$n/"
                return row(name).copy(title = "[RD+] 1080p", nativePlaybackToken = name, videoSize = 1_500_000_000,
                    videoHash = "10abcdef00000$n", url = base + link(name).substringAfterLast('/'),
                    bingeGroup = if (pack) "torrentio|$hash" else "x|1080p|web")
            }
            val old = member(143)
            val right = member(144)
            val wrong = member(145)
            val watch = Playable(old.url!!, detail.name, watchPartyVideoId = from.id,
                mediaRef = MediaRef(true, detail.id, season = 7, episode = 1, title = detail.name))
            store().saveReady(detail.id, detail.type, watch, old, null, null, "mounted", listOf(group(old)))
            LastStreamStore.resetOwnerForTest()
            LastStreamStore.activateAccount("viewer")
            val saved = requireNotNull(store().load(detail.id, detail.type))
            assertNull(saved.source.filename)
            assertTrue(saved.url.isEmpty())
            val resume = requireNotNull(resumeLabels(detail, from, saved, old, listOf(group(old)), profile)) { "pack=$pack" }
            assertTrue(ContinueWatchingStart(from, 123, resume).acceptsPlayback(watch, detail.id, profile, null))
            assertFalse(saved.samePresentedMember(right))
            if (!pack) {
                val prior = saved.copy(countMember = null, countVideo = null)
                val legacy = prior.copy(nextCount = requireNotNull(prior.countKey(old)))
                assertTrue(legacy.samePresentedMember(old))
                assertFalse(legacy.followsCount(right, to))
            }
            fun choose(row: StreamSource, owner: String = profile): Boolean {
                val groups = listOf(group(row))
                val check = upNextLabels(detail, to, saved, groups, owner)
                return continueWatchingSources(null, row, listOf(row), null, to, episodeCheck = check).isNotEmpty() &&
                    ContinueWatchingStart(to, 0, check.forSource(row))
                        .acceptsPlayback(Playable(row.url!!, detail.name), detail.id, owner, null)
            }
            assertTrue("pack=$pack", choose(right))
            assertFalse(choose(wrong))
            assertFalse(choose(right, "other"))
            assertFalse(choose(right.copy(videoHash = old.videoHash)))
            assertFalse(choose(right.copy(url = wrong.url)))
            val sameFile = if (pack) right.url!!.replace("/144/", "/143/")
                else right.url!!.replace("ABCDEFGH144", "ABCDEFGH143")
            assertFalse(choose(right.copy(url = sameFile)))
        }
    }

    @Test fun aPlainNumberedFileMaySupplyTheRegionOfItsOwnSeasonPack() {
        val detail = show("The Office", "2005-2013")
        for (news in listOf(false, true)) for (family in listOf("addon|1080p|web", null)) {
            fun member(file: String, heading: String) = row(file, news).copy(
                description = "$heading\n$file\n1.4 GB", bingeGroup = family, videoSize = 1_400_000_000)
            val pack = "The Office.S01.COMPLETE.1080p.WEB-DL-FLUX"
            val saved = remembered(detail, member("The Office (US) - S01E05 - The Fight.mkv", pack))
            val file = "The Office (US) - S01E06 - The Client.mkv"
            fun accepts(name: String, heading: String) =
                ordered(detail, saved, member(name, heading), selected = target.copy(title = "The Client")).isNotEmpty()
            for (heading in listOf(pack, "The Office US S01", "The Office S01-S05"))
                assertTrue(heading, accepts(file, heading))
            for (heading in listOf("The Office UK S01", "The Office Movers S01", "The Office S02", "The Office S01 Bonus Disc"))
                assertFalse(heading, accepts(file, heading))
            for (wrong in listOf(file.replace("US", "UK"), file.replace(" (US)", ""), file.replace("E06", "E07"),
                file.replace(".mkv", " - Webisode.mkv"))) assertFalse(wrong, accepts(wrong, pack))
        }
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
            val manual = remembered(detail, before, choice = "fra", heard = "eng")
            assertEquals("fr", manual.dialogue)
            assertEquals(listOf(fr, en), ordered(detail, manual, en, fr, prefs = english))
            assertEquals(listOf(en), ordered(detail, manual, fr, en, prefs = english.copy(preferredAudioOnly = true)))
            val chosen = remembered(detail, before, choice = "eng", heard = "fra")
            assertEquals("en", chosen.format?.rankingLanguage)
            assertEquals(listOf(en, fr), ordered(detail, chosen, fr, en, prefs = english))
            assertNull(remembered(detail, before, heard = "https://media.invalid/?token=abc").format?.rankingLanguage)
            if (family == null) {
                assertNull(chosen.editionKey)
                assertEquals("en", chosen.dialogue)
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

    @Test fun anUnmarkedUsenetEpisodeKeepsItsTeamAndVoiceAgainstDirectAndCachedRows() {
        val detail = show("Fargo")
        val prefs = SourcePrefsSnapshot.DEFAULT.copy(audioLanguages = listOf("en"))
        fun file(key: String, team: String, news: Boolean, language: String?, title: String = "1080p") =
            release("Fargo", 6, team, key, news, audio = language).copy(title = title, videoSize = 1_400_000_000)
        val old = release("Fargo", 5, "FLUX", "old", true).copy(videoSize = 1_400_000_000)
        val saved = remembered(detail, old, heard = "eng")
        val panel = EpisodePickOrder(old, target, prefs, PlaybackBingeAudioPreference().inherited("en"), detail.name)
        val other = file("other", "NTb", false, "English")
        val cached = other.copy(title = "[RD+] 1080p")
        val dub = file("dub", "FLUX", true, "German", "[RD+] 1080p")
        val good = file("good", "FLUX", true, "English")
        val neutral = file("neutral", "FLUX", true, null)
        for (own in listOf(good, neutral)) {
            for (rival in listOf(other, cached, cached.copy(videoSize = 200_000_000), dub)) {
                for (rows in listOf(listOf(rival, own), listOf(own, rival))) {
                    assertEquals(own, ordered(detail, saved, *rows.toTypedArray(), prefs = prefs).first())
                    assertEquals(own, panel.ordered(rows, pinned = false).first())
                }
            }
        }
        val miss = good.copy(title = "[RD download] 1080p")
        assertEquals(other, ordered(detail, saved, miss, other, prefs = prefs).first())
        assertEquals(other, panel.ordered(listOf(miss, other), pinned = false).first())
        assertEquals(listOf(dub), ordered(detail, saved, dub, prefs = prefs))
        assertEquals(listOf(dub), panel.ordered(listOf(dub), pinned = false))
        assertEquals(listOf(cached, good), ordered(detail, saved, cached, good, prefs = prefs, pin = true))
        assertEquals(listOf(cached, good), panel.ordered(listOf(cached, good), pinned = true))
        assertTrue(ordered(detail, saved, dub, prefs = prefs.copy(preferredAudioOnly = true)).isEmpty())
    }

    @Test fun aTrackChosenDuringUsenetPlaybackSurvivesProgressAndStorageButNotAnExplicitFilter() {
        val detail = show("Fargo")
        val prefs = SourcePrefsSnapshot.DEFAULT.copy(audioLanguages = listOf("en"))
        val before = release("Fargo", 5, "FLUX", "old", true)
        val video = Playable("https://media.invalid/resolved", detail.name, watchPartyVideoId = previous.id,
            mediaRef = MediaRef(true, detail.id, season = 1, episode = 5, title = detail.name))
        val session = store()
        session.saveReady(detail.id, detail.type, video, before, null, null, "current", listOf(group(before)),
            heardLanguage = "en")
        session.saveProgress(detail.id, "current", 10_000, force = true, dialogue = "fra", heardLanguage = "fr")
        session.saveProgress(detail.id, "current", 11_000, force = true, heardLanguage = "en")
        session.saveProgress(detail.id, "retired", 12_000, force = true, dialogue = "de")
        LastStreamStore.resetOwnerForTest()
        LastStreamStore.activateAccount("viewer")
        val saved = requireNotNull(store().load(detail.id, detail.type))
        assertNull(saved.editionKey)
        assertEquals("fr", saved.dialogue)
        assertEquals("fr", saved.format?.rankingLanguage)
        assertEquals(11_000L, saved.positionMs)
        val en = release("Fargo", 6, "FLUX", "en", true, audio = "English").copy(title = "[RD+] 1080p")
        val fr = release("Fargo", 6, "FLUX", "fr", true, audio = "French")
        assertEquals(listOf(fr, en), ordered(detail, saved, en, fr, prefs = prefs))
        assertEquals(listOf(en), ordered(detail, saved, fr, en, prefs = prefs.copy(preferredAudioOnly = true)))
        assertEquals(listOf(en, fr), ordered(detail, saved, en, fr, prefs = prefs.copy(useAddonOrder = true)))
        assertEquals(listOf(en), ordered(detail, saved, en, prefs = prefs))
    }

    @Test fun sameEpisodeCanRefreshTheCacheLabelGroupAndDeliveryButNotItsFileOrService() {
        val detail = show("Fargo", "2014")
        for (news in listOf(false, true)) {
            fun published(mark: String, key: String) = release("Fargo", 5, "FLUX", key, news).copy(
                id = "$mark Add-on 1080p $key", title = "$mark Add-on 1080p".trim(),
                url = if (news) null else "https://$key.invalid/open/${key.repeat(8)}",
                nzbUrl = if (news) "https://news.invalid/getnzb/${key.repeat(8)}.nzb" else null,
                videoSize = 1_400_000_000L, bingeGroup = "group|en")
            val old = published("[RD+]", "abc1")
            val saved = remembered(detail, old)
            val fresh = published("", "def2").copy(bingeGroup = null, videoSize = 1_428_000_000L)
            fun choose(row: StreamSource) = currentRememberedSource(listOf(group(row)), saved, profile)
            assertSame(fresh, choose(fresh))
            assertNull(currentRememberedSource(listOf(group(fresh)), saved, profile, allowFreshMember = false))
            val plain = remembered(detail, published("", "abc1"))
            assertSame(old, currentRememberedSource(listOf(group(old)), plain, profile))
            val moved = fresh.copy(bingeGroup = "group|fr")
            assertSame(moved, choose(moved))
            for (bad in listOf(moved.copy(videoSize = 1_428_000_001L), moved.copy(title = "[TB+] 1080p"),
                moved.copy(title = "[RD download] 1080p"), moved.copy(filename = old.filename!!.replace("FLUX", "NTb")),
                moved.copy(filename = old.filename!!.replace("E05", "E06")), moved.copy(liveEvidence = true),
                moved.copy(requestHeaders = mapOf("Origin" to "test")))) assertNull(choose(bad))
        }
    }

    @Test fun aSecondInstallationListingTheSameUrlCannotSupplyOrVetoTheSavedEpisode() {
        val detail = show("Fargo")
        for (news in listOf(false, true)) {
            val old = release("Fargo", 5, "FLUX", "one", news).copy(title = "[RD+] 1080p", videoSize = 1_400_000_000L)
            val saved = remembered(detail, old)
            for (row in listOf(old, old.copy(id = "label", title = "1080p"))) {
                val other = row.copy(addon = "Second", nativePlaybackToken = "other", sourceInstallation = SourceInstallation())
                fun second(copy: StreamSource) = group(copy, "https://second.invalid/manifest.json").copy(addon = "Second")
                val both = listOf(second(other), group(row))
                assertSame(row, currentRememberedSource(both, saved, profile))
                assertNull(currentRememberedSource(listOf(second(other)), saved, profile))
                assertNull(currentRememberedSource(listOf(second(other)), saved, profile, both))
                assertNull(currentRememberedSource(both, saved, "another"))
                for (bad in listOf(other.copy(sourceInstallation = installed), other.copy(nativePlaybackToken = row.nativePlaybackToken)))
                    assertNull(currentRememberedSource(listOf(second(bad), group(row)), saved, profile))
            }
        }
    }

    @Test fun anAutomaticRelistKeepsThePlayedFileButOnlyTheNewInstallationReplyCanReopenIt() {
        val file = "Fargo.S01E05.1080p.BluRay.x264-FLUX.mkv"
        val old = row(file).copy(title = "[TB+] 1080p", videoSize = 2_400_000_000L,
            bingeGroup = "torrentio|" + "a".repeat(40), url = link(file) + "?sig=old")
        val video = Playable(requireNotNull(old.url), "Fargo", watchPartyVideoId = previous.id,
            mediaRef = MediaRef(true, "tt0001", season = 1, episode = 5))
        val fence = SourceRequestFence(profile)
        val first = fence.begin(profile, previous.id)
        val bridge = SourceIndexPublicationBridge()
        bridge.accept(first, "old", listOf(group(old)))
        val receipt = requireNotNull(bridge.repairOrigin(first, old) { groups ->
            store().directRetryHint("tt0001", MediaType.SERIES, video, old, groups, profile)
        })
        val hint = requireNotNull(receipt.hint)
        val fresh = old.copy(url = link(file) + "?sig=new", nativePlaybackToken = "new")
        val next = fence.begin(profile, previous.id)
        val rows = bridge.accept(next, "new", listOf(group(fresh)))
        assertNull(bridge.repairOrigin(next, old) { null })
        assertFalse(bridge.permitsResume(first, "old", rows, old))
        assertEquals(receipt.installation, LastStreamStore.installationKey(rows.single(), profile))
        assertSame(fresh, renewedDirectSource(hint, old, profile, rows, rows))
        assertNull(renewedDirectSource(hint, old, profile, emptyList(), rows))
        assertNull(renewedDirectSource(hint, old, "another", rows, rows))
        val replaced = listOf(group(fresh.copy(sourceInstallation = SourceInstallation())))
        assertNull(renewedDirectSource(hint, old, profile, replaced, replaced))
        // No historical file key: preserve only an unambiguous publication of the mounted row.
        val single = requireNotNull(bridge.repairOrigin(next, fresh) { null })
        assertNull(single.hint)
        assertEquals(receipt.installation, single.installation)
        bridge.accept(next, "new", rows + group(fresh.copy(nativePlaybackToken = "other"), "https://another.invalid/manifest.json"))
        assertNull(bridge.repairOrigin(next, fresh) { null })
    }

    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    @Test fun aRefusedRefreshKeepsOnlyThePresentedDeliveryAndWaitsForTheWatchedAddon() = kotlinx.coroutines.test.runTest {
        val failed = row("Fargo.S01E05.1080p.WEB-DL.x265-FLUX.mkv")
        assertNull(failed.videoSize)
        val fresh = failed.copy(url = failed.url + "?sig=fresh", nativePlaybackToken = "new")
        val reply = com.vortx.android.engine.NativeCatalogRepository.SourceRetryResult(listOf(group(fresh)), 1)
        for (latency in listOf(18_000L, 32_000L, 48_000L)) {
            val (page, retry) = refreshPlayingListing(failed, { true }) { kotlinx.coroutines.delay(latency); reply }
            assertSame(reply, page)
            assertNull(retry)
        }
        val now = testScheduler.currentTime
        val silent = refreshPlayingListing(failed, { true }) { kotlinx.coroutines.delay(55_000L); reply }
        assertEquals(50_000L, testScheduler.currentTime - now)
        assertNull(silent.first)
        assertSame(failed, silent.second)
        // Native refresh returns null for a denied, missing or empty listing.
        assertSame(failed, refreshPlayingListing(failed, { true }) { null }.second)
        assertNull(refreshPlayingListing(failed, { false }) { null }.second)
        val expired = failed.copy(url = failed.url + "?expires=1")
        assertNull(refreshPlayingListing(expired, { true }) { null }.second)
    }

    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    @Test fun aSlowUnrelatedProviderDoesNotDelayAReplacementFromTheServingInstallation() = kotlinx.coroutines.test.runTest {
        val old = row("Fargo.S01E05.1080p.WEB-DL.x265-FLUX.mkv")
        val fresh = old.copy(url = old.url + "?sig=renewed", nativePlaybackToken = "new")
        val group = group(fresh)
        val key = checkNotNull(LastStreamStore.installationKey(group, profile))
        for (target in listOf(previous, null)) {
            val response = StreamLoadUpdate(listOf(group), 1, 2, terminal = false,
                selectionReady = false, sourcePublicationId = "fresh",
                settledEpisodeSources = target?.let { mapOf(installed to it) }.orEmpty(),
                settledMovieSources = if (target == null) setOf(installed) else emptySet())
            assertTrue(response.confirmsRepair(target, old, key, profile))
            assertFalse(response.confirmsRepair(target, fresh, key, profile))
            val stable = old.copy(nativePlaybackToken = "relisted")
            assertTrue(response.copy(groups = listOf(group(stable))).confirmsRepair(target, old, key, profile))
            assertFalse(response.copy(groups = listOf(group(stable.copy(nativePlaybackToken = null))))
                .confirmsRepair(target, old, key, profile))
            assertFalse(response.confirmsRepair(target, old.copy(sourceInstallation = SourceInstallation()), key, profile))
            assertFalse(response.confirmsRepair(target, old, key, "other"))
            assertFalse(response.copy(timedOut = true).confirmsRepair(target, old, key, profile))
            assertFalse(response.copy(groups = listOf(group, group)).confirmsRepair(target, old, key, profile))
            val fence = SourceRequestFence(profile)
            val token = fence.begin(profile, target?.id)
            val complete = MutableStateFlow<SourceRequestFence.Token?>(null)
            val rows = MutableStateFlow(response.copy(groups = emptyList()))
            val waiting = async {
                awaitRememberedPublication(token, MutableStateFlow(EpisodeSourceSettlement(token)),
                    complete, { fence.accepts(it, profile) }, rows,
                    mayStartEarly = { _, reply -> reply.confirmsRepair(target, old, key, profile) }) { null }
            }
            val started = testScheduler.currentTime
            kotlinx.coroutines.delay(500)
            assertFalse(waiting.isCompleted)
            rows.value = response
            assertEquals(token to response, waiting.await())
            assertEquals(500L, testScheduler.currentTime - started)
        }
    }

    @Test fun aReplacementCannotSupplyItsOwnPremiereYearWhenTheOriginalIsGone() {
        fun choose(title: String, year: String?, date: String): StreamSource? {
            val detail = show(title, year)
            val prefix = title.replace(' ', '.')
            val ending = "S01E05.1080p.WEB-DL.DDP5.1.H.264-FLUX.mkv"
            val old = row("$prefix.$ending").copy(videoSize = 1_400_000_000L, nativePlaybackToken = "old")
            val saved = remembered(detail, old, heard = "en")
            val alternate = row("$prefix.$date.$ending").copy(videoSize = old.videoSize)
            val offered = listOf(group(alternate))
            return relistedDirectSource(offered, offered, saved, profile, detail, previous,
                SourcePrefsSnapshot.DEFAULT, 1080)
        }
        assertNull(choose("Fargo", null, "1984"))
        assertNull(choose("Fargo", "2014", "1984"))
        assertNotNull(choose("Fargo", "2014", "2014"))
        assertNotNull(choose("Class of 2007", "2023", "2023"))
    }

    @Test fun freshPressPrefersTheSameFileThenTheWatchedTeamAcrossInstalledListings() {
        for (series in listOf(true, false)) {
            val detail = if (series) show("Fargo", "2014")
                else MetaDetail("tt0001", MediaType.MOVIE, "Fargo", releaseInfo = "1996")
            val stem = if (series) "Fargo.S01E05" else "Fargo.1996"
            val name = "$stem.1080p.WEB-DL.DDP5.1.H.264-FLUX.mkv"
            val old = row(name).copy(title = "[RD+] Add-on 1080p", videoSize = 1_400_000_000L,
                bingeGroup = "agg|1080p|web", nativePlaybackToken = "old")
            val saved = if (series) remembered(detail, old, heard = "en") else {
                val play = Playable(old.url!!, detail.name, watchPartyVideoId = detail.id,
                    mediaRef = MediaRef(false, detail.id, title = detail.name, year = 1996))
                store().saveReady(detail.id, detail.type, play, old, null, null, "film", listOf(group(old)))
                store().saveProgress(detail.id, "film", 1_200_000, force = true, heardLanguage = "eng")
                LastStreamStore.resetOwnerForTest()
                LastStreamStore.activateAccount("viewer")
                checkNotNull(store().load(detail.id, detail.type))
            }
            val prefs = SourcePrefsSnapshot.DEFAULT.copy(audioLanguages = listOf("en"))
            fun choose(vararg rows: StreamSource, hidden: StreamSource? = null): StreamSource? {
                val shown = group(old).copy(streams = rows.toList())
                val raw = shown.copy(streams = shown.streams + listOfNotNull(hidden))
                return relistedDirectSource(listOf(shown), listOf(raw), saved, profile, detail,
                    previous.takeIf { series }, prefs, 1080)
            }
            fun pick(id: String, file: String) = old.copy(id = id, nativePlaybackToken = id, filename = file,
                url = link(file) + "?sig=new-$id")
            val other = pick("other", name.replace("FLUX", "NTb"))
            val same = pick("service", name).copy(title = "[TB+] Add-on 1080p")
            val repack = pick("repack", name.replace(".1080p.", ".REPACK.1080p."))
            val english = other.copy(id = "en", nativePlaybackToken = "en", url = other.url + "e", description = "Audio: English")
            assertSame(stem, other, choose(other))
            val unmeasured = other.copy(videoSize = null)
            assertSame(stem, unmeasured, choose(unmeasured))
            assertNull(stem, choose(other.copy(description = "WEB-DL\n🇩🇪")))
            val line = requireNotNull(other.filename) + "\nSize: 1.4 GB"
            val mistakes = mutableListOf<String>()
            for (suffix in listOf("\n🇩🇪", "\n🇫🇷", "\nAudio: German", "\n🗣 German", "\n🔊 GER", "\n🌐 DE",
                "\nGerman", "\nLanguages: German", "\nLanguage: German", " | 🇩🇪")) {
                if (choose(other.copy(description = line + suffix)) != null) mistakes += suffix
            }
            for (suffix in listOf("", "\n🇬🇧 / 🇩🇪", "\n🇬🇧", "\nAudio: English, German", "\nSubtitles: 🇩🇪")) {
                if (choose(other.copy(description = line + suffix)) == null) mistakes += "reject $suffix"
            }
            if (series && choose(pick("year", name.replace("Fargo.", "Fargo.1984."))) != null) mistakes += "other year"
            assertEquals(stem, emptyList<String>(), mistakes)
            val subtitles = other.copy(description = "Subtitles: 🇩🇪")
            assertSame(stem, subtitles, choose(subtitles))
            val multilingual = other.copy(description = "🇩🇪\n🇬🇧")
            assertSame(stem, multilingual, choose(multilingual))
            assertSame(english, choose(other, english))
            val tagged = english.copy(bingeGroup = old.bingeGroup + "|English")
            assertSame(tagged, choose(tagged))
            assertSame(tagged, choose(other, tagged))
            assertNull(choose(tagged.copy(bingeGroup = old.bingeGroup + "|Remux")))
            assertSame(repack, choose(other, repack))
            assertSame(same, choose(other, same))

            // Reopening a card after a restart. A different add-on may use its own group
            // and sort order. An exact file still outranks a re-encode, then the team wins.
            fun moved(row: StreamSource) = row.copy(addon = "Second", sourceInstallation = SourceInstallation(),
                bingeGroup = "another|1080p|web")
            fun elsewhere(vararg copies: StreamSource) = group(copies.first(), "https://second.invalid/manifest.json")
                .copy(addon = "Second", streams = copies.toList())
            fun press(vararg groups: StreamGroup, kids: Boolean = false) = relistedDirectSource(groups.toList(),
                groups.toList(), saved, profile, detail, previous.takeIf { series },
                prefs.copy(isKids = kids, useAddonOrder = true), 1080)
            if (!series) {
                assertEquals(1_200_000, saved.positionMs)
                assertEquals("en", saved.dialogue)
            }
            val exact = moved(pick("exact", name))
            val proper = pick("proper", name.replace(".1080p.", ".PROPER.1080p."))
            val codec = pick("codec", name.replace("H.264", "HEVC")).copy(videoSize = 1_122_000_000L)
            val team = moved(codec)
            val alternate = moved(english)
            val lost = group(old).copy(streams = emptyList())
            val misses = mutableListOf<String>()
            fun expect(id: String, wanted: StreamSource, found: StreamSource?) {
                if (wanted !== found) misses += "$id -> ${found?.id}"
            }
            for ((i, file) in listOf(
                name.replace("WEB-DL", "AMZN.WEB-DL").replace("H.264-FLUX", "H.264-NTb"),
                name.replace("H.264", "H.265"), proper.filename!!,
                name.replace("DDP5.1.H.264-FLUX", "DD+5.1.H264-NTb"),
                name.replace("DDP5.1.H.264-FLUX", "AAC2.0.x264-KiNGS"),
                name.replace("DDP5.1.H.264-FLUX", "HEVC-Other"),
            ).withIndex()) {
                val fresh = pick("relisted", file).copy(description = "Audio: English")
                val changed = moved(fresh)
                expect("same $i", fresh, choose(fresh))
                expect("other $i", changed, press(lost, elsewhere(changed)))
            }
            val labels = listOf("1080p.WEB.h264-ETHEL", "1080p.WEBRip.x265-NTb",
                "1080p.WEB-DL.DDP5.1.Atmos.H.264-NTb", "1080p.MAX.WEB-DL.H.264-NTb",
                "1080p.BluRay.x265.10bit-Other", "1080p.NF.WEB-DL.DD5.1.AVC-NTb",
                "1080p.PROPER.WEB-DL.AAC2.0.H264-FLUX", "2160p.WEB-DL.H265-FLUX",
                "1080p.WEB-DL.HEVC-Group", "1080p.WEB-DL.AVC-ABC", "1080p.WEB-DL.x264-KiNGS",
                "1080p.WEB-DL.x265.10bit-FLUX", "1080p.WEB-DL.DDP5.1.H264-Other")
            for (title in if (series) listOf(stem, "$stem.Episode.Five") else listOf(stem, "Fargo")) {
                for ((i, label) in labels.withIndex()) for (kind in listOf("mkv", "mp4")) {
                    val row = pick("alt", "$title.$label.$kind").let {
                        if (label.startsWith("2160p")) it.copy(title = "[RD+] Add-on 4K") else it
                    }
                    val remote = moved(row)
                    expect("$title $kind $i", row, choose(row))
                    expect("$title other $kind $i", remote, press(elsewhere(remote)))
                }
            }
            val mp4 = moved(pick("mp4", name.replace("H.264-FLUX.mkv", "x265-FLUX.mp4")))
            val blu = moved(pick("blu", name.replace("WEB-DL", "BluRay")))
            expect("container", team, press(elsewhere(mp4, team)))
            expect("kind", team, press(elsewhere(blu, team)))
            expect("voice", alternate, press(elsewhere(moved(other), alternate)))
            expect("same file", exact, press(elsewhere(exact)))
            expect("team", team, press(elsewhere(alternate, team)))
            expect("same file later", exact, press(group(proper), elsewhere(alternate, team, exact)))
            expect("team later", codec, press(elsewhere(alternate), group(codec)))
            for (named in listOf(proper, pick("dotted", name.replace("H.264", "H.265")))) {
                expect("team before other ${named.id}", named, choose(other, named))
                expect("team across add-ons ${named.id}", named, press(elsewhere(alternate), group(named)))
            }
            expect("kids", codec, press(group(codec), kids = true))
            assertEquals(stem, emptyList<String>(), misses)
            assertNull(press(elsewhere(exact), kids = true))
            assertNull(press(group(english), kids = true))
            assertNull(press(group(old), elsewhere(exact)))
            assertNull(press(elsewhere(exact.copy(videoSize = 1_400_000_001L))))
            assertNull(press(elsewhere(alternate.copy(description = "Audio: French"))))
            assertNull(press(elsewhere(team.copy(url = old.url))))
            if (!series) for (cut in listOf("Extended", "Directors.Cut", "Theatrical", "Unrated")) {
                val changed = moved(pick("different", name.replace(".1080p", ".$cut.1080p")))
                assertSame(changed, press(elsewhere(changed)))
                assertSame(alternate, press(elsewhere(changed, alternate)))
            }
            for (change in listOf("Sample", "GERMAN", "Commentary", "HDCAM")) {
                val bad = moved(pick("cut", name.replace("DDP5.1", change)))
                assertNull(change, press(elsewhere(bad)))
            }
            assertNull(choose(other, hidden = old))
            assertNull(choose(other.copy(description = "Audio: German")))
            for (bad in listOf(other.copy(videoSize = 50_000_000L), other.copy(bingeGroup = "other"),
                other.copy(title = "[RD download] 1080p"), other.copy(url = other.url + "&file=7"),
                other.copy(url = old.url), other.copy(requestHeaders = mapOf("Origin" to "test")),
                other.copy(sourceInstallation = null), other.copy(nativePlaybackToken = null),
                other.copy(videoSize = 0L), other.copy(addon = "Different"), other.copy(liveEvidence = true),
                same.copy(videoSize = 1_000_000_000L), same.copy(title = "[TB download] 1080p"),
                pick("short", name.replace(".1080p", ".Sample.1080p")),
                pick("wrong", name.replace("Fargo", "Other").replace("FLUX", "NTb")),
                pick("foreign", name.replace(".1080p", ".GERMAN.1080p").replace("FLUX", "NTb")),
                pick("preview", name.replace(".1080p", ".Trailer.1080p").replace("FLUX", "NTb")),
                pick("low", name.replace("1080p", "720p").replace("FLUX", "NTb")),
                pick("wrong", name.replace("E05", "E06").replace("1996", "2014").replace("FLUX", "NTb")))) {
                assertNull("$stem ${bad.id} ${bad.title}", choose(bad))
            }
        }
    }

    @Test fun aRelistedFilmRetainsTheOriginalSizeAcrossWritesAndRestart() {
        val name = "Fargo.1996.1080p.WEB-DL-FLUX.mkv"
        val file = row(name).copy(videoSize = 2_000_000_000L, nativePlaybackToken = "first")
        val detail = MetaDetail("tt0001", MediaType.MOVIE, "Fargo", releaseInfo = "1996")
        val player = Playable(file.url!!, detail.name, watchPartyVideoId = detail.id,
            mediaRef = MediaRef(false, detail.id, title = detail.name, year = 1996))
        store().saveReady(detail.id, detail.type, player, file, null, null, "movie", listOf(group(file)))
        store().saveProgress(detail.id, "movie", 43_000, force = true)
        LastStreamStore.resetOwnerForTest()
        LastStreamStore.activateAccount("viewer")
        val saved = requireNotNull(store().load(detail.id, detail.type))
        assertEquals(43_000L, saved.positionMs)
        assertEquals(file.videoSize, saved.source.videoSize)
        val copy = file.copy(id = "new", addon = "Film", sourceInstallation = SourceInstallation(),
            nativePlaybackToken = "film", url = file.url + "?sig=renewed")
        fun choose(row: StreamSource): StreamSource? {
            val listed = listOf(group(row, "https://film.invalid/manifest.json").copy(addon = row.addon))
            return relistedDirectSource(listed, listed, saved, profile, detail, null, SourcePrefsSnapshot.DEFAULT, 1080)
        }
        assertSame(copy, choose(copy))
        assertNull(choose(copy.copy(videoSize = null)))
        assertNull(choose(copy.copy(videoSize = 1)))
        assertNull(choose(copy.copy(videoSize = 2_000_000_001L)))
        assertNull(choose(copy.copy(filename = name.replace("1996", "2017"))))
    }

    @Test fun onlyAnotherInstalledCopyOfThePresentedFileMayFillAMissingReply() {
        val detail = show("Fargo")
        val old = release("Fargo", 5, "FLUX", "one", false)
            .copy(videoSize = 1_400_000_000L, title = "[RD+] 1080p")
        val saved = remembered(detail, old)
        val fresh = old.copy(id = "fresh", addon = "Second", sourceInstallation = SourceInstallation(),
            nativePlaybackToken = "other", url = old.url!!.substringBefore('?') + "?sig=renewed")
        fun second(vararg copies: StreamSource) = group(fresh, "https://second.invalid/manifest.json")
            .copy(addon = "Second", streams = copies.toList())
        fun choose(raw: List<StreamGroup>, shown: List<StreamGroup> = raw, who: String = profile) =
            relistedDirectSource(shown, raw, saved, who, detail, previous, SourcePrefsSnapshot.DEFAULT, 1080)
        val other = second(fresh)
        assertSame(fresh, choose(listOf(other)))
        assertSame(fresh, choose(listOf(group(old).copy(streams = emptyList()), other)))
        assertSame(fresh, choose(listOf(group(old.copy(filename = "Fargo.S01E05.1080p.WEB-DL-NTb.mkv")), other)))
        assertNull(choose(listOf(other), listOf(other), "different"))
        assertNull(choose(listOf(other), emptyList()))
        assertNull(choose(listOf(other, other)))
        assertNull(choose(listOf(group(old), other), listOf(other)))
        assertNull(choose(listOf(group(old), other)))
        assertNull(choose(listOf(second(fresh, fresh.copy(id = "alias", url = "https://media.invalid/two")))))
        val conflict = fresh.copy(id = "bad", nativePlaybackToken = "extra", filename = "Fargo.S01E06.1080p.WEB-DL-NTb.mkv")
        assertNull(choose(listOf(second(fresh, conflict)), listOf(other)))
        assertNull(choose(listOf(second(fresh.copy(id = "https://media.invalid/byid", url = fresh.url + " more")))))
        assertNull(choose(listOf(second(fresh.copy(description = fresh.filename!!.replace("FLUX", "NTb"))))))
        assertNull(choose(listOf(second(fresh.copy(quality = "720p")))))
        for (bad in listOf(fresh.copy(videoSize = 1L), fresh.copy(filename = fresh.filename!!.replace("E05", "E04")),
            fresh.copy(filename = fresh.filename!!.replace("FLUX", "NTb")), fresh.copy(title = "Fargo S01E06"),
            fresh.copy(title = "[TB+] 1080p"), fresh.copy(url = fresh.url + "&file=7"), fresh.copy(liveEvidence = true),
            fresh.copy(requestHeaders = mapOf("Origin" to "test")), fresh.copy(sourceInstallation = null),
            fresh.copy(nativePlaybackToken = null), fresh.copy(url = fresh.url + "&expires=1"),
            fresh.copy(infoHash = "a".repeat(40)), fresh.copy(ytId = "yt"))) {
            assertNull(bad.id, choose(listOf(second(bad))))
            assertNull(choose(listOf(other), listOf(second(bad))))
        }
    }

    @Test fun aMissingReplyRanksHeardBeforeHeightWithinTheWatchedTeamAndGroup() {
        val detail = show("Fargo")
        val saved = remembered(detail, release("Fargo", 5, "FLUX", "old", false).copy(bingeGroup = "pack"), heard = "fr")
        val issue = SourceInstallation()
        fun copy(id: String, team: String, height: Int, audio: String?) =
            release("Fargo", 6, team, id, false, audio = audio).let {
                it.copy(sourceInstallation = issue, addon = "Other", bingeGroup = "pack",
                    title = "${height}p", filename = it.filename!!.replace("1080p", "${height}p"))
            }
        fun order(vararg rows: StreamSource, strict: Boolean = false): List<StreamSource> {
            val groups = listOf(group(rows.first(), "https://other.invalid/manifest.json")
                .copy(addon = "Other", streams = rows.toList()))
            val labels = upNextLabels(detail, target, saved, groups, profile, wholeList = true)
            val prefs = SourcePrefsSnapshot.DEFAULT.copy(audioLanguages = listOf("en"), preferredAudioOnly = strict)
            return continueWatchingSources(null, rows.first(), rows.toList(), 1080, target, episodeCheck = labels)
                .orderedForUpNext(saved, previous.id, target, groups, profile, prefs, false, replyLabels = labels)
        }
        for (team in listOf("FLUX", "NTb")) {
            val unknown = copy("unknown", team, 1080, null)
            val english = copy("english", team, 1080, "English")
            val french = copy("french", team, 2160, "French")
            val same = copy("same", team, 1080, "French")
            assertEquals(listOf(same, french, unknown, english), order(english, unknown, french, same))
            assertEquals(listOf(english), order(english, french, strict = true))
            assertTrue(order(copy("small", team, 720, "French")).isEmpty())
            val german = copy("german", team, 1080, "German")
            if (team == "FLUX") assertEquals(listOf(german), order(german))
            else assertTrue(order(german).isEmpty())
        }
    }

    @Test fun onlyAnExactNumberedMemberCanBeTriedLastAndTheWatchedSpellingStaysSure() {
        val detail = show("Ghosts", "2019")
        val saved = remembered(detail, release("Gespenster", 5, "FLUX", "old", false))
        val issue = SourceInstallation()
        fun copy(name: String, number: Int = 6) = release(name, number, "FLUX", name, false)
            .copy(sourceInstallation = issue, addon = "Other")
        val familiar = copy("Gespenster")
        val right = copy("Ghosts")
        val group = group(right, "https://other.invalid/manifest.json").copy(addon = "Other")
        fun order(vararg rows: StreamSource): List<StreamSource> {
            val groups = listOf(group.copy(streams = rows.toList()))
            val labels = upNextLabels(detail, target, saved, groups, profile, wholeList = true)
            return continueWatchingSources(null, rows.first(), rows.toList(), null, target, episodeCheck = labels)
                .orderedForUpNext(saved, previous.id, target, groups, profile, SourcePrefsSnapshot.DEFAULT,
                    false, replyLabels = labels)
        }
        for (other in listOf(copy("Ghosts.US"), copy("Ghosts.2024"), copy("Ghosts.of.Beirut"))) {
            assertEquals(listOf(right, other), order(other, right))
            assertEquals(listOf(familiar, other), order(other, familiar))
            assertEquals(listOf(other), order(other))
            assertTrue(order(other.copy(url = link("Ghosts.S01E07.mkv"))).isEmpty())
            assertTrue(order(other.copy(url = link("Ghosts.UK"))).isEmpty())
            assertTrue(order(other.copy(description = "Ghosts.S01E07")).isEmpty())
        }
        assertTrue(order(copy("Other", 7)).isEmpty())
        assertTrue(order(copy("Other").copy(description = "Behind the Scenes")).isEmpty())
    }

    @Test fun anotherInstallationPrefersHeardThenUnlabelledBeforeForeignAndHonoursExplicitLanguage() {
        val detail = show("Fargo")
        val old = release("Fargo", 5, "FLUX", "one", false).copy(videoSize = 1_400_000_000L)
        val saved = remembered(detail, old, heard = "en")
        val issue = SourceInstallation()
        fun copy(key: String, lang: String?) = old.copy(id = key, sourceInstallation = issue, addon = "Other",
            nativePlaybackToken = key, url = old.url!!.substringBefore('?') + "?sig=" + key,
            description = lang?.let { "Audio: $it" })
        val english = copy("first", "English")
        val french = copy("second", "French")
        val unknown = copy("third", null)
        fun choose(vararg sources: StreamSource, strict: Boolean = false, languages: List<String> = listOf("en")): StreamSource? {
            val reply = listOf(group(english,"https://other.invalid/manifest.json").copy(addon = "Other", streams = sources.toList()))
            val prefs = SourcePrefsSnapshot.DEFAULT.copy(audioLanguages = languages, preferredAudioOnly = strict)
            return relistedDirectSource(reply, reply, saved, profile, detail, previous, prefs, 1080)
        }
        assertSame(english, choose(french, unknown, english))
        assertSame(english, choose(french, unknown, english, languages = emptyList()))
        assertSame(unknown, choose(french, unknown))
        assertSame(french, choose(french))
        assertNull(choose(french, strict = true))
    }

    @Test fun aSavedSpellingBelongsOnlyToItsOwnEpisodeAndDelivery() {
        for ((name, heading, file) in listOf(
            Triple("The Office", "The Office (US) S01 1080p BluRay x265-GRP", "S01E05.mkv"),
            Triple("Attack on Titan", "Shingeki no Kyojin S01", "S01E05.mkv"),
            Triple("Law & Order: Special Victims Unit", "Law and Order SVU S01", "S01E05.mkv"),
            Triple("The Office", "The Office US S01", "The.Office.US.S01E05.mkv"),
            Triple("Daredevil", "Marvels Daredevil S01", "Marvels.Daredevil.S01E05.mkv"),
            Triple("Andor", "Star Wars Andor S01", "Star.Wars.Andor.S01E05.mkv"),
            Triple("Demon Slayer", "Kimetsu no Yaiba S01", "[GRP] Kimetsu no Yaiba - 05 [1080p].mkv"),
        )) {
            val detail = show(name).copy(videos = (1..6).map { Episode("tt0001:1:$it", "Episode $it", 1, it) })
            val slot = "https://media.invalid/d/" + "a".repeat(40) + "/1"
            for (address in listOf(link(file).replace("https://media.invalid", "http://192.168.1.20:3000"),
                link(file).replace("media.invalid", "media.invalid:8443"), slot)) {
                fun listing(seeds: Int): StreamSource {
                    val label = "$heading\n$file\n👤 $seeds 💾 680 MB"
                    return row(file).copy(id = "$address#1080p$label", url = address, description = label,
                        nativePlaybackToken = "issued-$seeds", videoSize = 712_048_432L)
                }
                val saved = remembered(detail, listing(12))
                for (seeds in listOf(12, 15)) {
                    val fresh = listing(seeds)
                    val groups = listOf(group(fresh))
                    val message = "$file / $heading / $address / $seeds"
                    assertSame(message, fresh, currentRememberedSource(groups, saved, profile))
                    if (saved.fileKey == null) {
                        if (seeds != 12) assertEquals(message, address != slot, saved.copy(copyName = null).sameFile(fresh))
                        for (wrong in listOf(null, "unknown.mkv", "Other.S01E05.mkv", "S01E05-NewTeam.mkv"))
                            assertFalse(message, saved.sameFile(fresh.copy(filename = wrong)))
                    }
                    val check = if (saved.episodeMember != null)
                        resumeLabels(detail, previous, saved, fresh, groups, profile)
                    else sameFileResumeLabels(detail, previous, saved, fresh, groups, profile)
                    assertNotNull(message, check)
                    assertSame(message, fresh, continueWatchingSources(fresh, null, emptyList(), 1080, previous,
                        requireRemembered = true, episodeCheck = check).singleOrNull())
                    val start = ContinueWatchingStart(previous, 120_000, check!!.forSource(fresh))
                    val actual = Playable(address, fresh.title, watchPartyVideoId = previous.id)
                    fun accepts(play: Playable) = start.acceptsPlayback(play, detail.id, profile, 1080)
                    assertTrue(message, accepts(actual))
                    for (bad in listOf("", "Another Show S01E05", "Trailer S01E05", "S01E06", "unknown.mkv"))
                        assertFalse("$message / $bad", accepts(actual.copy(title = bad)))
                    assertFalse(message, accepts(actual.copy(url = link("unknown.mkv"))))
                    assertFalse(message, accepts(actual.copy(transportUrl = link("Other.S01E05.mkv"))))
                }
            }
        }
    }

    @Test fun aSavedDirectEpisodeCannotChangeItsMemberAfterTheListingWasAccepted() {
        val detail = show("Fargo", "2014")
        for (numbered in listOf(true, false)) {
            val file = if (numbered) "Fargo.S01E05.1080p.WEB-DL.x265-FLUX.mkv" else "Fargo.005.1080p.AV1-Team.mkv"
            val old = row(file).copy(title = "[TB+] 1080p", videoSize = 1_400_000_000L)
            val saved = remembered(detail, old)
            assertEquals(file, numbered, saved.episodeMember != null)
            val fresh = if (numbered) old.copy(id = "next", nativePlaybackToken = "fresh",
                url = link(file).replace("media.invalid", "fresh.invalid")) else old
            val groups = listOf(group(fresh))
            assertSame(fresh, currentRememberedSource(groups, saved, profile))
            val check = if (saved.episodeMember != null)
                resumeLabels(detail, previous, saved, fresh, groups, profile)
            else sameFileResumeLabels(detail, previous, saved, fresh, groups, profile)
            val start = ContinueWatchingStart(previous, 120_000, check?.forSource(fresh))
            val current = Playable(fresh.url!!, fresh.title, watchPartyVideoId = previous.id)
            fun accepts(play: Playable) = start.acceptsPlayback(play, detail.id, profile, 1080)
            assertTrue(file, accepts(current))
            assertTrue(file, accepts(current.copy(url = link(file), title = detail.name)))
            assertTrue(file, accepts(current.copy(transportUrl = link(file))))
            for (wrong in listOf("unknown.mkv", file.removeSuffix(".mkv") + "-NewTeam.mkv", "Fargo.S01E06.mkv")) {
                assertFalse(wrong, accepts(current.copy(url = link(wrong))))
                assertFalse(wrong, accepts(current.copy(transportUrl = link(wrong))))
                assertFalse(wrong, accepts(current.copy(title = wrong)))
                assertFalse(wrong, accepts(current.copy(url = link(file) + "?file=$file&file=$wrong")))
            }
        }
    }

    @Test fun aRenewedEpisodeStillRejectsNewContradictoryDisplayAndResolvedClaims() {
        val detail = show("Fargo", "2014")
        for (news in listOf(false, true)) {
            val old = release("Fargo", 5, "FLUX", "one", news).copy(title = "[RD+] 1080p", videoSize = 1_400_000_000L)
            val saved = remembered(detail, old)
            val fresh = old.copy(id = "two", nativePlaybackToken = "two", description = "13d")
            fun checks(row: StreamSource) = resumeLabels(detail, previous, saved, row, listOf(group(row)), profile)
            val labels = requireNotNull(checks(fresh))
            for (line in listOf("480p", "2160p", "1996", "Recap", "Extras", "Fargo S01E05 Recap",
                "Other Show S01E05", "Fargo UK S01E05", fresh.filename!!.replace("FLUX", "NTb"),
                "Fargo (1998) S01E05", "Fargo S01E06")) {
                assertNull(line, checks(fresh.copy(description = "$line\n${fresh.filename}")))
                assertNull(line, checks(fresh.copy(quality = line)))
                assertNull(line, checks(fresh.copy(title = line)))
            }
            val start = ContinueWatchingStart(previous, 0, labels.forSource(fresh))
            val played = Playable(link(fresh.filename!!), "Fargo")
            assertTrue(start.acceptsPlayback(played, detail.id, profile, 1080))
            assertFalse(start.acceptsPlayback(played.copy(title = "Other Show S01E05"), detail.id, profile, 1080))
            assertFalse(start.acceptsPlayback(played.copy(title = "Recap"), detail.id, profile, 1080))
            assertFalse(start.acceptsPlayback(played.copy(url = link(fresh.filename!!.replace("FLUX", "NTb"))),
                detail.id, profile, 1080))
            assertFalse(start.acceptsPlayback(played.copy(transportUrl = link("Fargo.S01E06.mkv")), detail.id, profile, 1080))
        }
    }

    @Test fun oneOmittedContainerDoesNotChangeTheEpisodeOrChooseBetweenContainers() {
        val detail = show("Fargo")
        for (news in listOf(false, true)) {
            val video = release("Fargo", 5, "FLUX", "old", news).copy(videoSize = 1_400_000_000L)
            val name = requireNotNull(video.filename).removeSuffix(".mkv")
            val bare = video.copy(filename = name, id = "bare", nativePlaybackToken = "bare")
            val mp4 = release("Fargo", 5, "FLUX", "mp4", news).copy(filename = "$name.mp4", videoSize = video.videoSize)
            fun choose(saved: LastStreamStore.Record, vararg rows: StreamSource) =
                currentRememberedSource(listOf(group(rows.first()).copy(streams = rows.toList())), saved, profile)
            val withEnding = remembered(detail, video)
            val noEnding = remembered(detail, bare)
            assertSame(bare, choose(withEnding, bare))
            assertSame(video, choose(noEnding, video))
            assertSame(mp4, choose(noEnding, mp4))
            assertNull(choose(withEnding, mp4))
            assertNull(choose(noEnding, video, mp4))
            assertNull(choose(noEnding, mp4, video))
            assertNull(choose(noEnding, bare.copy(filename = "$name.mkv.mp4")))
            assertNull(choose(noEnding, bare.copy(filename = "$name.nzb")))
            assertNull(choose(noEnding, bare.copy(filename = name.replace("E05", "E06"))))
            assertNull(choose(noEnding, bare.copy(filename = name.replace("FLUX", "NTb"))))
            for ((saved, row) in listOf(withEnding to bare, noEnding to video)) {
                val check = requireNotNull(resumeLabels(detail, previous, saved, row, listOf(group(row)), profile))
                assertSame(row, continueWatchingSources(row, null, emptyList(), 1080, previous,
                    requireRemembered = true, episodeCheck = check).singleOrNull())
            }
        }
    }

    @Test fun aPlaybackCodeCanRotateButAnEpisodeOrFileSelectorStillBindsTheMember() {
        val row = release("Fargo", 5, "FLUX", "one", false).copy(videoSize = 1_400_000_000L)
        val path = "https://media.invalid/playback?"
        val old = row.copy(url = path + "d=" + "ac13".repeat(16))
        val saved = remembered(show("Fargo"), old)
        val fresh = row.copy(url = path + "d=" + "bd24".repeat(16), id = "new", nativePlaybackToken = "new")
        fun choose(item: StreamSource) = currentRememberedSource(listOf(group(item)), saved, profile)
        assertSame(fresh, choose(fresh))
        for (suffix in listOf("&index=2", "&season=1&episode=6", "&d=other", "&filename=Other.mkv"))
            assertNull(choose(fresh.copy(url = fresh.url + suffix)))
        assertNull(choose(fresh.copy(url = path + "d=2")))
        assertNull(choose(fresh.copy(url = path + "selector=" + "bd24".repeat(16))))
    }

    @Test fun aCatalogueTitleCanLegitimatelyBeNamedExtrasOnResume() {
        val detail = show("Extras")
        val row = release(detail.name, 5, "FLUX", "one", false).copy(videoSize = 1_400_000_000L)
        val saved = remembered(detail, row)
        val labels = requireNotNull(resumeLabels(detail, previous, saved, row, listOf(group(row)), profile))
        val start = ContinueWatchingStart(previous, 0L, labels.forSource(row))
        assertTrue(start.acceptsPlayback(Playable(link(row.filename!!), detail.name), detail.id, profile, 1080))
    }

    @Test fun losingOnlyACacheMarkDoesNotRevokeTheExactPresentedEpisode() {
        val detail = show("Fargo")
        for (news in listOf(false, true)) {
            val old = release("Fargo", 5, "FLUX", "before", news).copy(title = "[RD+] 1080p", videoSize = 1_400_000_000)
            val saved = remembered(detail, old)
            assertNotNull(saved.episodeMember)
            val plain = old.copy(title = "1080p", nativePlaybackToken = "fresh")
            val sameService = plain.copy(title = "[RD] 1080p")
            for (fresh in listOf(plain, sameService)) {
                assertTrue(saved.samePresentedMember(fresh))
                assertNull(currentRememberedSource(listOf(group(fresh)), saved, profile, allowFreshMember = false))
                assertSame(fresh, currentRememberedSource(listOf(group(fresh)), saved, profile))
            }
            val changed = if (news) plain.copy(nzbUrl = "https://news.invalid/another")
                else plain.copy(url = "https://media.invalid/another")
            for (bad in listOf(changed, plain.copy(videoSize = 50_000_000), plain.copy(title = "[TB+] 1080p"),
                plain.copy(title = "[RD download] 1080p"), plain.copy(title = "[RD+] [TB download] 1080p"),
                plain.copy(filename = old.filename!!.replace("E05", "E06")), plain.copy(description = "Fargo S01E06"))) {
                assertFalse(saved.samePresentedMember(bad))
            }
            val mixed = group(plain).copy(streams = listOf(plain, plain.copy(title = "[TB+] 1080p")))
            assertNull(currentRememberedSource(listOf(mixed), saved, profile))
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
            val remux = other.copy(videoSize = 14_000_000_000)
            val small = full.copy(videoSize = 550_000_000)
            val compact = remembered(detail, old.copy(videoSize = 550_000_000))
            assertEquals(small, ordered(detail, compact, remux, small).first())
            assertEquals(small, ordered(detail, compact, small, remux).first())
            assertEquals(small, ordered(detail, saved, remux, small).first())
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

    @Test fun confirmedDebridMembersOrderOnlyCachedSuccessorsOnTheSameInstallation() {
        val detail = show("Fargo")
        val link = "https://media.invalid/stream/private-ticket"
        val hash = "a".repeat(40)
        fun file(number: Int, team: String, key: String, torrent: String, index: Int) =
            release("Fargo", number, team, key, false).copy(title = "[RD+] 1080p", url = null,
                isTorrent = true, infoHash = torrent, fileIdx = index, bingeGroup = "torrentio|$torrent")
                .withDeclaredIndex(index)
        val old = file(5, "FLUX", "prior", hash, 4)
        val played = Playable(link, detail.name, watchPartyVideoId = previous.id,
            mediaRef = MediaRef(true, detail.id, season = 1, episode = 5, title = detail.name))
        val ref = DebridCoordinator.DebridPlaybackRef(link, DebridService.REAL_DEBRID,
            DebridOwnerToken(DebridOwnerScope.Account("viewer"), 1L), hash, 101, 33, 4,
            DebridResolver.Episode(1, 5), credentialRevision = 2L)
        fun present(receipt: DebridCoordinator.DebridPlaybackRef? = ref, row: StreamSource = old,
                    video: Playable = played): LastStreamStore.Record {
            store().saveReady(detail.id, detail.type, video, row, receipt, null, "mount", listOf(group(row)))
            store().saveProgress(detail.id, "mount", 89_000, force = true, heardLanguage = "en")
            LastStreamStore.resetOwnerForTest()
            LastStreamStore.activateAccount("viewer")
            return requireNotNull(store().load(detail.id, detail.type))
        }
        val watched = present()
        assertNotNull(watched.torrentMember)
        assertNotNull(watched.format?.rankingTeam)
        assertEquals("en", watched.format?.rankingLanguage)
        assertNull(watched.dialogue)
        assertNull(watched.editionKey)
        val stored = context.getSharedPreferences(ProfileStore.PREFS_FILE, 0).all.toString()
        assertFalse(stored.contains("FLUX") || stored.contains(link) || stored.contains("token-prior"))
        val rival = file(6, "NTb", "rival", "b".repeat(40), 0)
        val same = file(6, "FLUX", "same", "c".repeat(40), 0)
        val pack = file(6, "FLUX", "pack", hash, 5)
        val dub = file(6, "FLUX", "german", "d".repeat(40), 0).let {
            it.copy(filename = it.filename!!.replace("1080p.", "1080p.GERMAN.")).withDeclaredIndex(0)
        }
        for (invalid in listOf(watched.copy(fileIdx = 2), watched.copy(releaseKey = null),
            watched.copy(debridService = DebridService.TOR_BOX), watched.copy(torrentMember = null))) {
            assertFalse(invalid.ranksWithTeam(same, listOf(group(same)), profile, 1, 6))
        }
        for (next in listOf(same, pack)) {
            assertEquals(listOf(next, rival), ordered(detail, watched, rival, next))
            assertEquals(listOf(next, dub), ordered(detail, watched, dub, next))
            assertEquals(listOf(rival, next), ordered(detail, watched, rival, next, pin = true))
            assertEquals(listOf(rival, next), ordered(detail, watched, rival, next, owner = "other"))
            assertEquals(listOf(rival, next), ordered(detail, watched.copy(torrentMember = null), rival, next))
            assertFalse(watched.sameFile(next))
        }
        val direct = release("Fargo", 6, "NTb", "link", false)
        assertEquals(listOf(same, direct, rival), ordered(detail, watched, rival, direct, same))
        val otherDub = file(6, "NTb", "otherDub", "e".repeat(40), 0).let {
            it.copy(filename = it.filename!!.replace("1080p.", "1080p.GERMAN.")).withDeclaredIndex(0)
        }
        val preferred = SourcePrefsSnapshot.DEFAULT.copy(audioLanguages = listOf("en"), preferredAudioOnly = false)
        for (addonOrder in listOf(true, false)) {
            assertEquals(listOf(direct, same), ordered(detail, watched, otherDub, direct, same,
                prefs = preferred.copy(useAddonOrder = addonOrder), pin = !addonOrder))
        }
        assertEquals(listOf(direct, same, rival), ordered(detail, watched, otherDub, direct, rival, same, prefs = preferred))
        assertEquals(listOf(rival), ordered(detail, watched, rival, same.copy(title = "Uncached").withDeclaredIndex(0)))
        val strict = SourcePrefsSnapshot.DEFAULT.copy(audioLanguages = listOf("en"), preferredAudioOnly = true)
        assertEquals(listOf(same), ordered(detail, watched, dub, same, prefs = strict))
        for (bad in listOf(same.copy(), pack.copy(fileIdx = 4).withDeclaredIndex(4),
            same.copy(title = "[TB+] 1080p").withDeclaredIndex(0), same.copy(bingeGroup = old.bingeGroup).withDeclaredIndex(0),
            same.copy(description = "Fargo S01E07").withDeclaredIndex(0), same.copy(infoHash = "0".repeat(40)).withDeclaredIndex(0))) {
            assertFalse(watched.ranksWithTeam(bad, listOf(group(bad)), profile, 1, 6))
        }
        assertTrue(ordered(show("Another Show"), watched, same).isEmpty())
        for (bad in listOf(null, ref.copy(url = "$link/else"), ref.copy(infoHash = same.infoHash!!),
            ref.copy(fileIdx = 3), ref.copy(episode = DebridResolver.Episode(1, 6)), ref.copy(service = DebridService.TOR_BOX),
            ref.copy(owner = DebridOwnerToken(DebridOwnerScope.Account("other"), 2L)))) {
            val prior = present(bad)
            assertNull(prior.format)
            assertEquals(listOf(rival, same), ordered(detail, prior, rival, same))
        }
        assertNull(present(row = old.copy()).format)
        assertNull(present(video = played.copy(isTorrent = true)).format)
    }

    @Test fun upNextKeepsTheReleaseWhenOnlyAnotherDeliveryIsCached() {
        val detail = show("Fargo")
        for (news in listOf(false, true)) for (family in listOf(null, "provider|season")) {
            fun copy(number: Int, team: String, service: String, key: String) =
                release("Fargo", number, team, key, news, audio = "English")
                    .copy(title = "[$service+] 1080p", bingeGroup = family)
            val saved = remembered(detail, copy(5, "FLUX", "RD", "watched"), heard = "en")
            val next = copy(6, "FLUX", "TB", "same")
            val prior = copy(6, "FLUX", "RD", "preferred")
            val other = copy(6, "NTb", "RD", "other")
            fun first(vararg rows: StreamSource) = ordered(detail, saved, *rows).firstOrNull()
            assertEquals(next, first(next))
            assertEquals(next, first(other, next))
            assertEquals(prior, first(next, prior))
            assertEquals(other, first(next.copy(title = "[TB+] [RD+] 1080p"), other))
            assertEquals(other, first(next.copy(filename = next.filename!!.replace("E06", "E07")), other))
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

    @Test fun aCachedSupplementOrShortClipCannotDisplaceAnAdmittedFullEpisodeOnTheCard() {
        val detail = show("Fargo")
        for (news in listOf(false, true)) for (family in listOf(null, "fixed")) {
            fun file(number: Int, team: String) = release("Fargo", number, team, "$team-$number", news)
                .copy(title = "[RD+] 1080p", bingeGroup = family, videoSize = 1_400_000_000)
            val saved = remembered(detail, file(5, "FLUX"))
            val cached = file(6, "FLUX")
            val episode = file(6, "NTb").copy(title = "[RD download] 1080p")
            fun fullFirst(clip: StreamSource) {
                val expected = listOf(episode, clip)
                assertEquals(clip.filename, expected, ordered(detail, saved, clip, episode))
                assertEquals(clip.filename, expected, ordered(detail, saved, episode, clip))
            }
            for (word in listOf("Clip", "Recap", "Extra", "Extras", "Bloopers")) {
                val clip = cached.copy(filename = cached.filename!!.replace("E06.", "E06.$word."))
                for (row in listOf(clip.copy(videoSize = 60_000_000), clip.copy(videoSize = null))) {
                    assertEquals(word, listOf(episode), ordered(detail, saved, row, episode))
                    assertTrue(word, ordered(detail, saved, row).isEmpty())
                }
            }
            for (word in listOf("Promo", "Interview", "The.Interview")) {
                val clip = cached.copy(filename = cached.filename!!.replace("E06.", "E06.$word."))
                fullFirst(clip.copy(videoSize = 60_000_000))
                fullFirst(clip.copy(videoSize = null))
            }
            val smaller = cached.copy(videoSize = 200_000_000)
            val download = release("Fargo", 6, "FLUX", "delayed", news).copy(title = "[RD download] 1080p",
                videoSize = 1_400_000_000L, bingeGroup = family)
            for (unavailable in listOf(episode, download)) {
                assertEquals(smaller, ordered(detail, saved, unavailable, smaller).first())
                assertEquals(smaller, ordered(detail, saved, smaller, unavailable).first())
            }
            fullFirst(cached.copy(videoSize = 60_000_000))
            fullFirst(cached.copy(videoSize = null, description = "60 MB"))
            val interview = cached.copy(filename = cached.filename!!.replace("E06.", "E06.The.Interview."), videoSize = null)
            val actual = target.copy(title = "The Interview")
            val titled = detail.copy(videos = listOf(previous, actual))
            assertEquals(interview, ordered(titled, saved, episode, interview, selected = actual).first())
            assertEquals(cached, ordered(detail, saved, episode, cached).first())
            assertEquals(interview, ordered(detail, saved, interview, episode, pin = true).first())
            assertEquals(interview, ordered(detail, saved, interview, episode, owner = "other-profile").first())
            val strict = SourcePrefsSnapshot.DEFAULT.copy(audioLanguages = listOf("en"), preferredAudioOnly = true)
            val excluded = episode.copy(description = "Audio: German")
            assertEquals(listOf(interview), ordered(detail, saved, interview, excluded, prefs = strict))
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

    @Test fun aPresentedFileWithoutATeamCanResumeUnderItsLocalPackTitle() {
        for ((series, heading, file) in listOf(
            Triple("Fargo", "Fargo - Saison 1", "Fargo - S01E05 - Rhinoceros.mkv"),
            Triple("Fargo", "Fargo (2014-2024) S01-S05 Complete", "Fargo - S01E05 - Rhinoceros.mkv"),
            Triple("Attack on Titan", "[Judas] Shingeki no Kyojin (Season 1) [1080p][HEVC x265 10bit]",
                "Attack.on.Titan.S01E05.1080p.mkv"),
            Triple("Money Heist", "La Casa de Papel S01", "Money.Heist.S01E05.1080p.mkv"),
        )) for (news in listOf(true, false)) {
            val detail = show(series)
            val watched = row(file, news).copy(description = "$heading\n$file", videoSize = 1_500_000_000)
            val saved = remembered(detail, watched)
            assertNotNull(saved.episodeMember)
            assertTrue(saved.sameFile(watched))
            fun admit(candidate: StreamSource): Boolean {
                val groups = listOf(group(candidate))
                val current = currentRememberedSource(groups, saved, profile) ?: return false
                val check = resumeLabels(detail, previous, saved, current, groups, profile) ?: return false
                return continueWatchingSources(current, null, emptyList(), null, previous,
                    requireRemembered = true, episodeCheck = check).singleOrNull() === candidate
            }
            val fresh = watched.copy(nativePlaybackToken = "fresh")
            assertTrue("$file news=$news", admit(fresh))
            for (wrong in listOf("$series S02", "Trailer S01E05", "$series S01E06", "Bonus S01E05"))
                assertFalse(wrong, admit(fresh.copy(description = "$wrong\n$file")))
            assertFalse(admit(fresh.copy(filename = file.replace("E05", "E06"))))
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
