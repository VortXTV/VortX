package com.vortx.android.engine

import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.Playable
import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlaybackAudioIntent
import com.vortx.android.sources.SeriesSourceSticky
import com.vortx.android.sources.SourcePrefsSnapshot
import com.vortx.android.ui.viewmodel.ContinueWatchingStart
import com.vortx.android.ui.viewmodel.acceptsPlayback
import com.vortx.android.ui.viewmodel.continueWatchingSources
import com.vortx.android.usenet.UsenetReleaseMemory
import org.junit.Assert.*
import org.junit.Test

class WatchedChoiceTest {
    private val previous = Episode("show:1:1", "First", 1, 1)
    private val next = Episode("show:1:2", "Old Friends", 1, 2)
    private val detail = MetaDetail("show", MediaType.SERIES, "Ghosts", videos = listOf(previous, next))
    private val prefs = SourcePrefsSnapshot.DEFAULT.copy(audioLanguages = listOf("en"))
    private val installation = SourceInstallation()

    private fun row(n: Int, series: String = "Ghosts", label: String = "", team: String = "FLUX", id: String = "n$n",
                    name: String = "$series.S01E0$n.${label}1080p.AMZN.WEB-DL.DDP5.1.H.264-$team.mkv"): StreamSource {
        val leaf = java.net.URLEncoder.encode(name, "UTF-8").replace("+", "%20")
        return StreamSource(id, "Fixture", "[RD+] 1080p", filename = name, bingeGroup = "fixed",
            nativePlaybackToken = id, sourceInstallation = installation, url = "https://media.invalid/m/$leaf")
    }

    private fun admitted(
        vararg rows: StreamSource, watched: StreamSource = row(1), reading: SourcePrefsSnapshot = prefs,
        target: Episode = next, meta: MetaDetail = detail, from: Episode = previous, manual: Boolean = false,
    ): List<String> {
        val played = Playable(watched.url!!, meta.name, watchPartyVideoId = from.id, mountIdentity = Any())
        val proof = WatchedRelease.capture(watched, played, 1080, "en", 2L, observedEnglish = true) ?: return emptyList()
        val group = listOf(StreamGroup(watched.addon, rows.toList(), "https://addon.invalid"))
        val picked = if (manual) ManualEpisodeTarget(target) { true } else null
        val eligible = proof.freshEpisode(group, group, meta, target, reading, true, UsenetReleaseMemory.Snapshot.EMPTY,
            picked, EpisodePlaybackAccess(mainAudio = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN,
                requireDecodedMain = true, allowOtherMain = !reading.preferredAudioOnly))) { false }
        return StreamRanking.rankedCandidates(eligible, StreamRanking.signature(watched), watched.bingeGroup,
            prefs = reading, automaticBinge = true).map { it.id }
    }

    @Test fun episodeCopiesKeepPictureAfterSpokenLanguageWithoutDroppingAlternatives() {
        val failures = mutableListOf<String>()
        for ((before, other) in listOf("" to "HDR10.", "HDR10." to "", "" to "DV.HDR10.",
            "HDR10." to "DV.HDR10.", "DV.HDR10." to "HDR10.", "HLG." to "", "" to "DV.")) {
            for (family in listOf("fixed", null, "comet|torbox|")) {
                fun file(n: Int, mode: String, id: String, language: String = ""): StreamSource {
                    val group = family?.let { if (it.endsWith('|')) it + (if (mode == before) "1" else "2").repeat(39) + n else it }
                    return row(n, id = id, name = "Ghosts.S01E0$n.${language}2160p.WEB-DL.DDP5.1.${mode}H.265-NTb.mkv")
                        .copy(title = "[TB+] 2160p", bingeGroup = group, videoSize = if (mode.isEmpty()) 5_000_000_000 else 7_400_000_000)
                }
                val source = file(1, before, "watched")
                val played = Playable(source.url!!, detail.name, watchPartyVideoId = previous.id, mountIdentity = Any())
                val proof = requireNotNull(WatchedRelease.capture(source, played, 2160, "en", 2L, observedEnglish = true))
                val sticky = SeriesSourceSticky.Preference(source.addon, source.bingeGroup, 2160,
                    SeriesSourceSticky.WatchedClass.INSTANT)
                val live = EpisodePlaybackAccess(mainAudio = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN,
                    requireDecodedMain = true, allowOtherMain = true))
                val same = file(2, before, "same")
                val changed = file(2, other, "changed")
                fun verify(input: List<StreamSource>, expected: List<StreamSource>) {
                    val groups = listOf(StreamGroup(source.addon, input, "https://addon.invalid"))
                    fun checkOrder(route: String, rows: List<StreamSource>) {
                        if (rows != expected) failures += "$family [$before/$other] $route ${input.map { it.id }} -> ${rows.map { it.id }}"
                    }
                    checkOrder("rank", StreamRanking.rankedCandidates(groups, StreamRanking.signature(source),
                        source.bingeGroup, sticky = sticky, prefs = prefs, keepInstantSource = true))
                    for (path in listOf("next", "hand", "early")) {
                        val picked = if (path == "hand") ManualEpisodeTarget(next) { true } else null
                        val selected = proof.freshEpisode(groups, groups, detail, next, prefs, true,
                            UsenetReleaseMemory.Snapshot.EMPTY, picked, if (path == "early") null else live) { false }
                        val files = selected.flatMap { it.streams }
                        // A cold read never speculatively opens a confirmed foreign-language fallback.
                        if (path == "early" && expected.last().id == "German") assertEquals(expected.first(), files.firstOrNull())
                        else checkOrder(path, files)
                    }
                }
                verify(listOf(changed, same), listOf(same, changed))
                verify(listOf(same, changed), listOf(same, changed))
                verify(listOf(changed), listOf(changed))
                val heard = file(2, other, "heard", "ENGLISH.")
                val dub = file(2, before, "German", "GERMAN.")
                verify(listOf(dub, heard), listOf(heard, dub))
            }
        }
        assertTrue("${failures.size} failures: ${failures.take(10)}", failures.isEmpty())
    }

    @Test fun pictureDoesNotPromoteAnotherCodecOverTheUngroupedWatchedRelease() {
        fun file(n: Int, tags: String) = row(n, id = tags,
            name = "Ghosts.S01E0$n.ENGLISH.1080p.WEB-DL.DDP5.1.$tags-FLUX.mkv").copy(bingeGroup = null)
        val source = file(1, "DV.H.264")
        val watched = file(2, "DV.HDR10.H.264")
        val alternative = file(2, "DV.H.265")
        val signature = StreamRanking.signature(source)
        val sticky = SeriesSourceSticky.Preference(source.addon, null, 1080, SeriesSourceSticky.WatchedClass.INSTANT)
        fun ranked(vararg rows: StreamSource) = StreamRanking.rankedCandidates(
            listOf(StreamGroup(source.addon, rows.toList(), "https://addon.invalid")), signature,
            sticky = sticky, prefs = prefs, keepInstantSource = true)
        assertTrue(StreamRanking.continuesWatchedRelease(watched, source.addon, sticky, null, signature))
        assertFalse(StreamRanking.continuesWatchedRelease(alternative, source.addon, sticky, null, signature))
        assertEquals(listOf(alternative), ranked(alternative))
        assertEquals(listOf(watched, alternative), ranked(alternative, watched))
        assertEquals(listOf(watched, alternative), ranked(watched, alternative))
    }

    @Test fun pictureNeverSwapsDifferentCountriesOrYearsInTheSameGroup() {
        for ((series, other) in listOf("Ghosts.US" to "Ghosts.UK", "Ghosts.2021" to "Ghosts.1998")) {
            val source = row(1, series)
            val watched = row(2, series, label = "HDR10.", id = "watched")
            val alternative = row(2, other, id = "alternative")
            val offered = listOf(watched, alternative)
            val ranked = StreamRanking.rankedCandidates(
                listOf(StreamGroup(source.addon, offered, "https://addon.invalid")), StreamRanking.signature(source),
                source.bingeGroup, prefs = prefs, automaticBinge = true)
            assertEquals(series, offered, ranked)
        }
    }

    @Test fun pictureIsAnEpisodeTieBreakNeverAnAdmissionOrAReplacementForAnExplicitOrder() {
        val previous = row(1).copy(description = "HDR10 spot", title = "DV 1080p")
        val same = row(2, id = "same")
        val changed = row(2, id = "changed", name = same.filename!!.replace("H.264", "HDR10.H.264"))
        val original = listOf(changed, same)
        fun ranked(rows: List<StreamSource>, hint: String? = StreamRanking.signature(previous),
                   reading: SourcePrefsSnapshot = prefs, binge: Boolean = true) = StreamRanking.rankedCandidates(
            listOf(StreamGroup(previous.addon, rows, "https://addon.invalid")), hint, previous.bingeGroup,
            prefs = reading, automaticBinge = binge)
        assertEquals(listOf(same, changed), ranked(original))
        assertEquals(original, ranked(original, binge = false))
        assertEquals(original, ranked(original, hint = null))
        assertEquals(original, ranked(original, hint = "1080p WEB-DL"))
        assertEquals(original, ranked(original, reading = prefs.copy(useAddonOrder = true)))
        assertEquals(original, ranked(original, reading = prefs.copy(preferTerms = listOf("hdr10"))))
        assertEquals(listOf(changed), ranked(original, reading = prefs.copy(hdrOnly = true)))
        assertEquals(original, WatchedRelease.preferPicture(original, StreamRanking.EpisodePicture.SDR, prefs, true) { 0 })
        for (different in listOf(same.copy(sourceInstallation = SourceInstallation()), same.copy(bingeGroup = "other"),
            row(2, team = "Other"), row(3), row(2, label = "Sample."), row(2, label = "Behind.The.Scenes."),
            row(2, name = same.filename.replace("WEB-DL", "WEBRip")))) {
            val offered = listOf(changed, different)
            assertEquals(different.filename, offered, ranked(offered))
        }
        val proper = row(2, label = "Previously.On.")
        val dub = row(2, label = "ITALIAN.", name = changed.filename!!.replace("1080p", "ITALIAN.1080p"))
        assertEquals(listOf(proper, dub), WatchedRelease.preferPicture(listOf(proper, dub),
            StreamRanking.EpisodePicture.HDR, prefs, false) { if (it == dub) 2 else 1 })
        val expanded = row(2, id = "clip", label = "Behind.The.Scenes.")
        assertEquals(listOf(changed, expanded), WatchedRelease.preferPicture(listOf(expanded, changed),
            StreamRanking.EpisodePicture.SDR, prefs, false) { 0 })
        val second = same.copy(id = "second", url = "https://media.invalid/fresh", nativePlaybackToken = "second")
        val outsider = row(2, team = "Rival", id = "rival")
        val mixed = listOf(changed, outsider, same, second)
        assertEquals(listOf(same, outsider, second, changed),
            WatchedRelease.preferPicture(mixed, StreamRanking.EpisodePicture.SDR, prefs, false) { 0 })
    }

    @Test fun pictureRequiresPositiveTagsOrACompleteNumberedRelease() {
        fun mode(tags: String) = StreamRanking.episodePicture("Ghosts.S01E01.$tags.mkv")
        assertNull(StreamRanking.episodePicture(null))
        assertNull(StreamRanking.episodePicture("1080p Dolby Vision"))
        assertNull(mode("1080p"))
        assertEquals(StreamRanking.EpisodePicture.SDR, mode("2160p.WEB-DL.x265-NTb"))
        assertEquals(StreamRanking.EpisodePicture.HDR, mode("No.DV.HDR10"))
        assertEquals(StreamRanking.EpisodePicture.HDR, mode("HLG"))
        assertEquals(StreamRanking.EpisodePicture.DV, mode("DoVi"))
        assertEquals(StreamRanking.EpisodePicture.DV_HDR, mode("Dolby.Vision.HDR10+"))
        assertEquals(StreamRanking.EpisodePicture.SDR, StreamRanking.episodePicture("DV.S01E01.SDR.mkv"))
    }

    @Test fun completeFilesAndKnownLanguageStillPass() {
        assertEquals(listOf("n2"), admitted(row(2)))
        assertEquals(listOf("n2"), admitted(row(2), manual = true))
        assertTrue(admitted(row(3)).isEmpty())
        assertTrue(admitted(row(2, "Another.Show")).isEmpty())
        assertTrue(admitted(row(2, "Ghosts.UK"), watched = row(1, "Ghosts.US")).isEmpty())
    }

    @Test fun languageAfterATitleIsStillTrackEvidence() {
        val strict = prefs.copy(preferredAudioOnly = true)
        for (tag in listOf("iTALiAN", "French", "Portuguese", "Tamil", "Hindi", "SPANiSH", "Ita", "Fra", "Deu")) {
            val dub = row(2, label = "Old.Friends.$tag.", id = "dub")
            val alternate = row(2, label = "Old.Friends.$tag.", team = "Other", id = "other")
            assertEquals(tag, "n2", admitted(dub, row(2)).firstOrNull())
            assertTrue(tag, admitted(dub, reading = strict).isEmpty())
            assertTrue(tag, admitted(alternate).isEmpty())
            assertEquals(tag, listOf("dub"), admitted(dub))
            assertNull(tag, WatchedRelease.upNextAudioRank(dub, "en", next.title, strict))
        }
    }

    @Test fun anExactCatalogueNameIsRequiredToMaskATerminalLanguage() {
        val strict = prefs.copy(preferredAudioOnly = true)
        val file = row(2, label = "Going.Dutch.")
        val known = next.copy(title = "Going Dutch")
        val part = next.copy(title = "Going Dutch (1)")
        assertNotNull(WatchedRelease.upNextAudioRank(file, "en", known.title, strict))
        assertNull(WatchedRelease.upNextAudioRank(file, "en", part.title, strict))
        assertNull(WatchedRelease.upNextAudioRank(file, "en", "", strict))
        assertNotNull(WatchedRelease.upNextAudioRank(row(2, label = "Going.Dutch.(1)."), "en", part.title, strict))
        assertNotNull(WatchedRelease.upNextAudioRank(row(2, label = "Dutch."), "en", "Dutch", strict))
        assertNotNull(WatchedRelease.upNextAudioRank(row(2, label = "Going.Ita."), "en", "Going Ita", strict))
        assertNotNull(WatchedRelease.upNextAudioRank(row(2, label = "This.Is.It."), "en", "", strict))
    }

    @Test fun repeatTitleIsSafeOnlyWhenTheEpisodeIsTheSame() {
        for (word in listOf("Episode.2.", "Ep.2.", "Episode2.", " - Episode 2 ")) {
            val second = row(2, label = word)
            assertEquals(word, listOf("n2"), admitted(second))
            assertEquals(word, listOf("n2"), admitted(row(2).copy(description = "Ghosts S01E02 $word")))
            assertTrue(word, admitted(row(2, label = word.replace("2", "3"))).isEmpty())
        }
        assertEquals(listOf("n2"), admitted(row(2), watched = row(1, label = "Episode.1.")))
        for (suffix in listOf("-E03", "E03", ".Episode.2.E03", ".Episode.2E03", ".Episode.3E04", ".Ep.2-3"))
            assertTrue(suffix, admitted(row(2, name = row(2).filename!!.replace("E02", "E02$suffix"))).isEmpty())
    }

    @Test fun anUnconfirmedCountryIsNotAnEditionMatch() {
        for ((before, after) in listOf("Ghosts" to "Ghosts.US", "Ghosts.US" to "Ghosts")) {
            assertTrue(admitted(row(2, after), watched = row(1, before)).isEmpty())
            assertTrue(admitted(row(2, after), watched = row(1, before), manual = true).isEmpty())
        }
        assertTrue(admitted(row(2, "Ghosts.UK"), meta = detail.copy(name = "Ghosts US")).isEmpty())
    }

    @Test fun aWholeMemberMayRepeatButNeverContradictAnEarlierMember() {
        fun path(n: Int, join: String, earlier: String? = null) = row(n).let {
            it.copy(url = "https://media.invalid/resolve/${earlier ?: it.filename}$join${it.filename}")
        }
        for (join in listOf("/", "/null/", "/2/")) {
            val watched = path(1, join)
            assertEquals(join, listOf("n2"), admitted(path(2, join), watched = watched))
            assertTrue(join, admitted(path(2, join, row(3).filename), watched = watched).isEmpty())
            assertTrue(join, admitted(path(2, join, row(2, team = "Other").filename), watched = watched).isEmpty())
        }
    }

    @Test fun packPresentationCannotOverruleAnIndependentlyNamedEpisode() {
        val correct = row(2)
        for (prefix in listOf("S01/", "Season 1/", "Downloads/", "Ghosts S01 1080p WEB-DL-FLUX[rartv]/",
            "Ghosts.S01.1080p.WEB-DL.DDP5.1.H.264-FLUX[ettv]/",
            "Ghosts (2022) Season 1 S01 (1080p ATVP WEB-DL x265 HEVC 10bit)/",
            "Ghosts S01 720p BluRay x265\n", "Ghosts S01 2160p WEB-DL\n", "Ghosts S01 E01-E06\n")) {
            val show = detail.copy(releaseInfo = "2022")
            assertEquals(prefix, listOf("n2"), admitted(correct.copy(description = prefix + correct.filename), meta = show))
            if (!prefix.contains("E01-")) {
                val first = row(1)
                assertEquals(prefix, listOf("n2"), admitted(correct,
                    watched = first.copy(description = prefix + first.filename), meta = show))
            }
        }
        for (prefix in listOf("Season 2/", "Ghosts S01E03/", "Ghosts S01E04-E06\n", "Ghosts S01 [TB+]/",
            "Ghosts S01 Trailer/", "Ghosts S01 Audio: French/"))
            assertTrue(prefix, admitted(correct.copy(description = prefix + correct.filename)).isEmpty())
        val lower = row(2, name = correct.filename!!.replace("1080p", "720p"))
        assertTrue(admitted(lower.copy(description = "Ghosts S01 1080p WEB-DL\n" + lower.filename)).isEmpty())
    }

    @Test fun nestedSeasonInACollectionMustAgreeWithItsMember() {
        val heading = "Ghosts S01 S02 S03 S04 1080p/Season 1/"
        fun member(number: Int, folder: String = heading, team: String = "NTb"): StreamSource {
            val file = "Ghosts.S01E0$number.1080p.BluRay.x265-$team.mkv"
            return row(number, id = "n$number-$team", name = file).copy(
                description = folder + file, bingeGroup = "addon.id|1080p|WEB-DL")
        }
        for (manual in listOf(true, false)) {
            assertEquals(listOf("n2-NTb"), admitted(member(2), watched = member(1), manual = manual))
            val previous = member(1).copy(description = null)
            val alternate = member(2, team = "EDITH").copy(description = null)
            assertEquals("n2-NTb", admitted(alternate, member(2), watched = previous, manual = manual).firstOrNull())
            for (invalid in listOf("Season 2", "Season 1-2", "Season 1/Season 2"))
                assertTrue(invalid, admitted(member(2, heading.replace("Season 1", invalid)), watched = member(1), manual = manual).isEmpty())
        }
    }

    @Test fun aTranslatedListingCannotDeclareAudioOrAReplacementSeries() {
        val strict = prefs.copy(preferredAudioOnly = true)
        for (heading in listOf("La casa de papel (2017)", "Sousou no Frieren (2023)", "Shingeki no Kyojin (2013)")) {
            val named = row(2).copy(description = heading + "\n" + row(2).filename)
            assertEquals(heading, listOf("n2"), admitted(named, reading = strict))
            assertTrue(admitted(named.copy(description = named.description + "\nAudio: French"), reading = strict).isEmpty())
            assertTrue(admitted(row(2, "Other.Series").copy(description = heading), reading = strict).isEmpty())
        }
    }

    @Test fun theWatchedNameCanProveAnAliasButTheIncomingRowCannot() {
        val show = detail.copy(name = "Money Heist")
        val origin = row(1, "La.Casa.de.Papel")
        val second = row(2, "La.Casa.de.Papel")
        for (item in listOf(second.copy(bingeGroup = null),
            second.copy(url = null, nzbUrl = "https://news.invalid/${second.filename}.nzb"))) {
            fun allows(source: StreamSource, before: StreamSource? = origin, from: String = previous.id) =
                WatchedRelease.permitsPickedMember(source, show, next, before, from)
            assertTrue(allows(item))
            assertFalse(allows(item, null))
            assertFalse(allows(item, from = "stale"))
            assertFalse(allows(item, second))
            assertFalse(allows(item.copy(filename = row(2, "Money.Heist.Berlin").filename)))
            assertFalse(allows(item.copy(description = "Another Series S01E02")))
            assertFalse(allows(item.copy(url = "https://media.invalid/two?filename=Another.Show.S01E02.mkv")))
        }
        val bracket = row(2, name = "[SubsPlease] Ghosts - 02 (1080p) [FFFF1234].mkv")
        assertTrue(WatchedRelease.permitsPickedMember(bracket, detail, next))
        assertFalse(WatchedRelease.permitsPickedMember(bracket.copy(filename = bracket.filename!!.replace("02", "03")), detail, next))
    }

    @Test fun continueWatchingRejectsExplicitContradictionsBeforeResolutionOrQualityRanking() {
        val check = WatchedRelease.Companion.EpisodeLabelCheck(detail, next)
        val target = ContinueWatchingStart(next, 0L, check)
        val right = row(2)
        val lower = row(2, name = right.filename!!.replace("1080p", "720p")).copy(title = "[RD+] 720p")
        fun choices(vararg rows: StreamSource) = continueWatchingSources(null, rows.first(), rows.toList(),
            1080, next, episodeCheck = check)
        assertEquals(listOf(right), choices(right))
        assertEquals(listOf(right.copy(filename = null, url = "https://media.invalid/file")),
            choices(right.copy(filename = null, url = "https://media.invalid/file")))
        for (name in listOf("Ghosts.E08.1080p.mkv", "[EMBER] Ghosts - 08.mkv", "Ghosts - 08.mkv",
            "08 - A Title.mkv", "S1 - 08.mkv", "S2 - 02.mkv", "Ghosts.UK.S01E02.1080p.mkv",
            "Ghosts.Remade.S01E02.1080p.mkv", "Ghosts.S01E02.sample.mkv")) {
            val wrong = row(2, id = "bad", name = name)
            assertTrue(name, choices(wrong).isEmpty())
            assertTrue(name, choices(wrong, lower).isEmpty())
            assertEquals(name, listOf(right), choices(wrong, right))
            assertFalse(name, target.acceptsPlayback(Playable(wrong.url!!, "Ghosts"), detail.id, "p", 1080))
        }
        assertTrue(choices(right.copy(url = null, nzbUrl = "https://news.invalid/Other.Show.S01E02.mkv.nzb")).isEmpty())
    }

    @Test fun onlyTheRealShowAndEpisodeNamesMaskClipWords() {
        val series = detail.copy(name = "Trailer Park Boys")
        val title = next.copy(title = "The Sample")
        val check = WatchedRelease.Companion.EpisodeLabelCheck(series, title)
        val real = row(2, "Trailer.Park.Boys", label = "The.Sample.")
        val teaser = row(2, "Trailer.Park.Boys", label = "The.Sample.Trailer.", id = "short")
        val target = ContinueWatchingStart(title, 0L, check)
        val rows = continueWatchingSources(null, teaser, listOf(real, teaser), 1080, title, episodeCheck = check)
        assertEquals(listOf(real), rows)
        assertTrue(target.acceptsPlayback(Playable(real.url!!, series.name), detail.id, "p", 1080))
        assertFalse(target.acceptsPlayback(Playable(teaser.url!!, series.name), detail.id, "p", 1080))
        val named = next.copy(title = "Preview")
        val preview = WatchedRelease.Companion.EpisodeLabelCheck(detail, named)
        val complete = row(2, label = "Preview.").copy(videoSize = 1_000_000_000)
        val small = complete.copy(id = "small", nativePlaybackToken = "small", videoSize = 60_000_000)
        val meta = detail.copy(videos = listOf(previous, named))
        assertTrue(preview.agrees(complete.filename!!))
        assertEquals(listOf(complete), continueWatchingSources(null, small, listOf(complete), 1080, named, episodeCheck = preview))
        assertFalse(WatchedRelease.permitsPickedMember(small, meta, named))
        assertTrue(WatchedRelease.permitsPickedMember(complete, meta, named))
        assertTrue(admitted(small, target = named, meta = meta).isEmpty())
        assertEquals(listOf(complete.id), admitted(complete, target = named, meta = meta))
        assertFalse(preview.agrees(row(2, label = "Preview.Sample.").filename!!))
    }

    @Test fun onlyTheSeriesOrTargetSeasonYearCanCorroborateADatedMember() {
        val second = Episode("show:2:1", "Another", 2, 1, released = "2025-02-10")
        val show = detail.copy(releaseInfo = "2020", videos = listOf(previous, second))
        for (year in listOf(2020, 2022, 2023, 2024, 2025, 2026, 2028)) {
            val file = row(2).filename!!.replace("S01E02", "S02E01")
            val wanted = year == 2020 || year in 2024..2026
            val dated = row(2, name = file.replace("Ghosts.", "Ghosts.$year."))
            val label = row(2, name = file).copy(description = "Ghosts ($year) S02")
            for (candidate in listOf(dated, label)) {
                assertEquals("$year ${candidate.description}", wanted,
                    admitted(candidate, target = second, meta = show).isNotEmpty())
            }
            assertEquals("manual $year", wanted, WatchedRelease.permitsPickedMember(dated, show, second, row(1), previous.id))
        }
    }

    @Test fun aManualPickVetoesExtrasAndKnownYearConflicts() {
        val show = detail.copy(releaseInfo = "2021")
        for (label in listOf("Trailer", "sample", "Featurette"))
            assertFalse(label, WatchedRelease.permitsPickedMember(row(2, label = "$label.").copy(videoSize = 60_000_000), show, next))
        assertFalse(WatchedRelease.permitsPickedMember(row(2, "Ghosts.2019"), show, next))
    }

    @Test fun aCountrylessHeadingDoesNotChangeThePresentedFilesCountry() {
        val show = detail.copy(releaseInfo = "2021")
        val label = WatchedRelease.Companion.EpisodeLabelCheck(show, next, remembered = { stem, country, years ->
            if (stem == "ghosts") country == "ghosts us" && (years == null || 2021 in years) else null
        })
        val us = row(2, "Ghosts.US")
        fun accepted(item: StreamSource) = continueWatchingSources(null, item, listOf(item), 1080, next, episodeCheck = label)
        for (heading in listOf("Ghosts", "Ghosts S01", "Ghosts (2021) S01", "Ghosts Season 1", "Ghosts S01-S09")) {
            val item = us.copy(description = heading + "\n" + us.filename)
            assertEquals(heading, listOf(item), accepted(item))
            assertTrue(heading, accepted(row(2).copy(description = heading)).isEmpty())
            assertTrue(heading, accepted(row(2, "Ghosts.UK").copy(description = heading)).isEmpty())
        }
        val outOfSeason = us.copy(description = "Ghosts S02")
        assertEquals(listOf(outOfSeason), accepted(outOfSeason))
        for (heading in listOf("Ghosts UK S01", "Ghosts AU S01", "Ghosts (2019) S01", "Ghosts S02E02"))
            assertTrue(heading, accepted(us.copy(description = heading)).isEmpty())
        val wrong = "Ghosts (2019) S01"
        assertTrue(admitted(us.copy(description = wrong), watched = row(1, "Ghosts.US").copy(description = wrong),
            meta = show).isEmpty())
    }

    @Test fun everyLeadingCreditIsCheckedWithoutTreatingTeamsAsClips() {
        val check = WatchedRelease.Companion.EpisodeLabelCheck(detail, next)
        fun file(credit: String) = row(2, name = "$credit Ghosts - S01E02 (1080p) [1234ABCD].mkv")
        fun permits(item: StreamSource) = WatchedRelease.permitsPickedMember(item, detail, next)
        val failures = mutableListOf<String>()
        for (tag in listOf("Making Of", "Gag Reel", "Deleted Scene", "Creditless Opening", "Promo", "PV", "OP", "ED",
            "Extra", "Menu", "Interview", "Special", "CM", "Clip", "Recap", "Blooper", "SP1", "Opening", "Ending",
            "BTS", "Teaser", "NCOP", "NCED", "Web Preview", "Trailer", "Behind the Scenes", "Bloopers", "NCOP 1",
            "Omake", "Mini Anime", "Commentary", "Outtakes", "Picture Drama", "OVA", "Promo Video",
            "Clean Opening", "Textless Ending", "Special Features", "Highlights")) {
            for (credit in listOf("[$tag]", "[SubsPlease] [$tag]", "[$tag][CR]")) {
                val item = file(credit)
                if (check.agrees(item.filename!!) || permits(item) ||
                    permits(item.copy(url = null, nzbUrl = "https://news.invalid/file.nzb"))) failures += credit
            }
        }
        assertTrue(failures.toString(), failures.isEmpty())
    }

    @Test fun supplementWordsYieldToTheFullEpisodeUnlessTheyAreItsTitle() {
        val full = row(2)
        for (label in listOf("Commentary", "Podcast", "Gag.Reel")) {
            val item = row(2, label = "$label.", id = "extra").copy(videoSize = 1_400_000_000L)
            val named = next.copy(title = label.replace('.', ' '))
            for (manual in listOf(false, true)) {
                assertEquals(label, full.id, admitted(item, full, manual = manual).firstOrNull())
                assertEquals(label, listOf(item.id), admitted(item, target = named,
                    meta = detail.copy(videos = listOf(previous, named)), manual = manual))
            }
        }
    }

    @Test fun adjacentCreditsAndARealTeamNameCanDescribeOneEpisode() {
        val check = WatchedRelease.Companion.EpisodeLabelCheck(detail, next)
        for (credit in listOf("[SubsPlease] [CR]", "[Erai-raws] [NF]", "[ASW].[Dual Audio]", "[Judas]_[BD]",
            "[Judas][Dual Audio]", "[Bonus-Raws]", "[Special-Subs]", "[PV-Subs]", "[OPFans]")) {
            val item = row(2, name = "$credit Ghosts - S01E02 (1080p) [1234ABCD].mkv")
            for (candidate in listOf(item, item.copy(url = "https://media.invalid/file"))) {
                assertEquals(credit, listOf(candidate), continueWatchingSources(null, candidate, listOf(candidate),
                    1080, next, episodeCheck = check))
                assertTrue(credit, WatchedRelease.permitsPickedMember(candidate, detail, next))
            }
        }
        for (credit in listOf("[SubsPlease] [S02]", "[ASW][E03]", "[S01E03] [CR]", "[Judas] [03]"))
            assertFalse(credit, check.agrees("$credit Ghosts - S01E02 (1080p) [1234ABCD].mkv"))
    }

    @Test fun anInclusivePackMayListItsQualityAndAudioButCannotReplaceTheMember() {
        val origin = Episode("show:2:5", "Before", 2, 5)
        val target = Episode("show:2:6", "After", 2, 6)
        val show = detail.copy(name = "Severance", releaseInfo = "2022", videos = listOf(origin, target))
        val checker = WatchedRelease.Companion.EpisodeLabelCheck(show, target)
        fun file(n: Int, heading: String) = row(n, name = "Severance.S02E0$n.1080p.WEB-DL.H.264-FLUX.mkv")
            .let { it.copy(description = heading + "\n" + it.filename) }
        val failures = mutableListOf<String>()
        for (heading in listOf("Severance S02E01-10 1080p ITA ENG", "Severance S02E01-E10 1080p WEB-DL",
            "Severance S02 1080p ITA ENG", "S02E01-10 1080p", "Severance S02 E01-E10", "Severance S02E01~10") +
            listOf("1080p WEB-DL x265", "Complete 1080p", "1080p Ita Eng", "(1080p AMZN WEB-DL)",
                "[1080p]", "1080p MULTi", "1080p HEVC", "Full HD", "1080p H264 ITA ENG AC3 5.1 Sub Ita Eng",
                "+ EXTRAS").map { "Severance S02E01-E10 $it" }) {
            val item = file(6, heading)
            for (manual in listOf(false, true)) if (admitted(item, watched = file(5, heading),
                    target = target, meta = show, from = origin, manual = manual) != listOf(item.id))
                failures += "$heading manual=$manual"
            if (continueWatchingSources(null, item, listOf(item), 1080, target, episodeCheck = checker) != listOf(item))
                failures += "$heading resume"
            if (!WatchedRelease.permitsPickedMember(item.copy(url = null, nzbUrl = "https://news.invalid/video.nzb"), show, target))
                failures += "$heading usenet"
        }
        val wrapped = file(6, "Severance S02E01-E10").let { it.copy(description = it.description!!.replace("\n", "/")) }
        assertEquals(listOf(wrapped.id), admitted(wrapped, watched = file(5, "Severance S02"), target = target, meta = show, from = origin))
        assertTrue(WatchedRelease.permitsPickedMember(wrapped, show, target))
        assertEquals(listOf(wrapped), continueWatchingSources(null, wrapped, listOf(wrapped), 1080, target, episodeCheck = checker))
        for (heading in listOf("Severance S02E01-05 1080p", "Severance S03E01-E10", "Severance S02E01-S03E10",
            "Severance S02E00~10", "Severance S02E01-E10 1080p Trailer", "Severance S02E01-E10 1080p Other Show",
            "Severance S02E01-E10 1080p UK", "Severance S02E01-E10 1080p 1999", "Severance S02E01-E10 E07",
            "Severance S02E01-10 1080p S02E07", "Other Show S02E01-E10", "Severance S02 E01-E10.mkv",
            "Severance (1999) S02E01-10 1080p")) {
            val wrong = file(6, heading)
            if (!admitted(wrong, watched = file(5, "Severance S02"), target = target, meta = show, from = origin).isEmpty() ||
                checker.agreesDisplay(heading, wrong.filename!!) || WatchedRelease.permitsPickedMember(wrong, show, target))
                failures += "wrong $heading"
        }
        val strict = prefs.copy(preferredAudioOnly = true)
        for (heading in listOf("Severance S02E01-10 1080p ITA FRA", "Severance S02E01-10 1080p ITA Subs ENG"))
            if (admitted(file(6, heading), watched = file(5, "Severance S02"), reading = strict, target = target,
                    meta = show, from = origin).isNotEmpty()) failures += "language $heading"
        assertTrue(failures.toString(), failures.isEmpty())
    }

    @Test fun aLearnedLongerNameCannotBeatTheCatalogueOrProveAThirdShow() {
        for ((name, longer) in listOf("Ghosts" to "Ghosts.of.Beirut", "Spartacus" to "Spartacus.Blood.and.Sand",
            "From" to "From.Dusk.Till.Dawn", "Frieren" to "Frieren.Beyond.Journeys.End")) {
            val meta = detail.copy(name = name)
            val from = row(1, longer)
            val learned = row(2, longer, id = "alias")
            val plain = row(2, name, id = "catalogue")
            val other = row(2, "$name.Other", id = "other")
            for (manual in listOf(false, true)) {
                fun choices(vararg rows: StreamSource) = admitted(*rows, watched = from, meta = meta, manual = manual)
                assertEquals(name, plain.id, choices(learned, plain, other).firstOrNull())
                assertEquals(name, plain.id, choices(plain, other, learned).firstOrNull())
                assertEquals(name, listOf(learned.id), choices(learned, other))
                assertTrue(name, choices(other, plain.copy(sourceInstallation = SourceInstallation())).isEmpty())
                assertTrue(name, choices(plain.copy(url = other.url), plain.copy(title = "[TB+] 1080p")).isEmpty())
            }
            assertTrue(WatchedRelease.permitsPickedMember(learned, meta, next, from, previous.id))
            assertFalse(WatchedRelease.permitsPickedMember(learned.copy(sourceInstallation = SourceInstallation()),
                meta, next, from, previous.id))
            assertFalse(WatchedRelease.permitsPickedMember(other, meta, next, from, previous.id))
        }
        assertTrue(admitted(row(2), watched = row(1, "Ghosts.UK")).isEmpty())
        assertTrue(admitted(row(2), watched = row(1, "Ghosts.AU")).isEmpty())
    }

    @Test fun seasonYearsDoNotEraseLiteralTitlesOrExcuseUnknownDates() {
        val from = Episode("show:2:3", "Three", 2, 3)
        val target = Episode("show:2:4", "Four", 2, 4)
        fun check(title: String, release: String, name: String, before: String, after: String, accepted: Boolean) {
            val show = detail.copy(name = title, releaseInfo = release, videos = listOf(from, target))
            fun member(n: Int, heading: String) = row(n, name = "$name.S02E0$n.1080p.WEB-DL.H264-NTb.mkv")
                .copy(description = heading)
            val old = member(3, before)
            val fresh = member(4, after)
            for (manual in listOf(false, true)) assertEquals("$before -> $after manual=$manual", accepted,
                admitted(fresh, watched = old, target = target, meta = show, from = from, manual = manual).isNotEmpty())
            assertEquals("panel $before -> $after", accepted, WatchedRelease.permitsPickedMember(fresh, show, target, old, from.id))
        }
        for (heading in listOf("Space 1999 (1975) S02", "Space: 1999 (1975) S02"))
            check("Space: 1999", "1975-1977", "Space.1999", heading, heading, true)
        check("Space: 1999", "1975-1977", "Space.1999", "Space 1999 S02", "Space 1999 (1995) S02", false)
        for (heading in listOf("Severance (2025) S02", "Severance [2025] S02", "Severance 2025 S02 1080p")) {
            check("Severance", "2022", "Severance", heading, heading, true)
            check("Severance", "2022", "Severance", "Severance S02", heading, false)
            check("Severance", "2022", "Severance", heading, "Severance (2026) S02", false)
        }
        check("Severance", "2022", "Severance", "Severance (1999) S02", "Severance (1999) S02", false)
    }

    @Test fun seasonDescriptionsStillRejectContradictoryMembersAndEditions() {
        val show = detail.copy(name = "Ghosts (US)", releaseInfo = "2021")
        val before = row(1, "Ghosts.US")
        val checker = WatchedRelease.Companion.EpisodeLabelCheck(show, next)
        val member = row(2, "Ghosts.US")
        val display = member.copy(description = "Ghosts US S02-S03 + Extras\n" + member.filename)
        for (manual in listOf(false, true))
            assertEquals(listOf(member.id), admitted(display, watched = before, meta = show, manual = manual))
        assertEquals(listOf(display), continueWatchingSources(null, display, listOf(display), 1080, next, episodeCheck = checker))
        for (description in listOf("Ghosts UK S01-S03 1080p OtherGroup", "Ghosts US (2015-2019) S01-S03",
            "Ghosts US S02-S03 + Extras 720p", "Ghosts US S03-S01", "Ghosts US S01-S03\nS01E03",
            "Ghosts US S01E03 1080p", "Ghosts US S01-S03 2160p", "Ghosts US (2024-2021) S01-S03")) {
            val candidate = row(2, "Ghosts.US").let { it.copy(description = description + "\n" + it.filename) }
            for (manual in listOf(false, true))
                assertTrue("$description manual=$manual",
                    admitted(candidate, watched = before, meta = show, manual = manual).isEmpty())
            assertTrue("$description resume",
                continueWatchingSources(null, candidate, listOf(candidate), 1080, next, episodeCheck = checker).isEmpty())
        }
    }

    @Test fun releaseNotesAndChecksumsDoNotDisqualifyTheCompleteEpisodeName() {
        val failures = mutableListOf<String>()
        fun check(title: String, year: String, folder: String, member: (Int) -> String) {
            val from = Episode("show:2:5", "Before", 2, 5)
            val target = Episode("show:2:6", "After", 2, 6)
            val show = detail.copy(name = title, releaseInfo = year, videos = listOf(from, target))
            fun file(n: Int) = row(n, name = member(n)).let {
                it.copy(description = folder.ifEmpty { it.filename!!.removeSuffix(".mkv") } + "\n" + it.filename)
            }
            val before = file(5)
            val offered = file(6)
            val label = folder.ifEmpty { offered.filename!! }
            for (manual in listOf(false, true)) {
                val choices = admitted(offered, watched = before, target = target, from = from, meta = show, manual = manual)
                if (choices.firstOrNull() != offered.id) failures += "$label manual=$manual"
            }
            val checker = WatchedRelease.Companion.EpisodeLabelCheck(show, target)
            if (continueWatchingSources(null, offered, listOf(offered), 1080, target, episodeCheck = checker) != listOf(offered))
                failures += "$label resume"
        }
        check("Dr. Stone", "2019", "") { "[SubsPlease] Dr. Stone S2 - 0$it (1080p) [1A2B3C45].mkv" }
        check("Breaking Bad", "2008", "Breaking Bad (2008-2013) S01-S05 1080p BluRay x265-FLUX") {
            "Breaking.Bad.S02E0$it.1080p.BluRay.x265-FLUX.mkv"
        }
        check("The Office (US)", "2005", "The Office 2005-2013 S01-S09") {
            "The.Office.US.S02E0$it.1080p.WEB-DL.x265-FLUX.mkv"
        }
        check("Attack on Titan", "2013", "Attack on Titan (Shingeki no Kyojin) S01-S04 1080p") {
            "Attack.on.Titan.S02E0$it.1080p.WEB-DL.x265-FLUX.mkv"
        }
        for (caption in listOf("Fargo (TV Series) S01-S05 1080p", "Fargo TV Series Seasons 1-5",
            "Fargo (2014) S01-S05 + Extras (1080p BluRay x265 HEVC 10bit AAC 5.1 Silence)",
            "Fargo (2014-2024) S01-S05 1080p CustomRelease-NEWGROUP")) {
            check("Fargo", "2014", caption) { "Fargo.S02E0$it.1080p.BluRay.x265-FLUX.mkv" }
        }
        assertTrue(failures.joinToString(), failures.isEmpty())
    }

    @Test fun aNamedBracketCrewCanChangeOnlyOnTheMatchingLiveEdition() {
        val from = Episode("show:4:5", "Before", 4, 5)
        val target = Episode("show:4:6", "After", 4, 6)
        val show = detail.copy(name = "Dr. Stone", videos = listOf(from, target))
        fun member(n: Int, team: String, name: String = "Dr. Stone", quality: Int = 1080) =
            row(n, id = "$team$n", name = "[$team] $name S4 - 0$n (${quality}p) [AB12CD34].mkv")
        val old = member(5, "SubsPlease")
        val fresh = member(6, "Judas")
        val watched = member(6, "SubsPlease")
        for (manual in listOf(false, true)) {
            fun choices(vararg rows: StreamSource) = admitted(*rows, watched = old, target = target,
                meta = show, from = from, manual = manual)
            assertEquals(listOf(fresh.id), choices(fresh))
            assertEquals(watched.id, choices(fresh, watched).firstOrNull())
            for (wrong in listOf(member(6, "Omake"), member(6, "Judas", "Other Show"), member(6, "Judas", quality = 720),
                member(7, "Judas"), fresh.copy(title = "[TB+] 1080p"), fresh.copy(bingeGroup = "different"),
                fresh.copy(sourceInstallation = SourceInstallation()), fresh.copy(url = "https://media.invalid/file")))
                assertTrue(wrong.id, choices(wrong).isEmpty())
        }
    }

    @Test fun aResolverPackNeedsTheBoundHashIndexServiceAndBracketTeam() {
        val hash = "c".repeat(40)
        fun member(n: Int, team: String = "Judas", quality: String = ""): StreamSource {
            val raw = row(n, name = "[$team] Ghosts - S01E0$n$quality.mkv")
            return raw.copy(bingeGroup = "torrentio|$hash", title = "[RD+] Torrentio\n1080p",
                url = raw.url!!.replace("/m/", "/resolve/realdebrid/fixture/$hash/null/$n/"))
        }
        for (manual in listOf(false, true)) for (tags in listOf("", " (1080p) [AB12CD34]")) {
            val old = member(1, quality = tags)
            val good = member(2, quality = tags)
            fun choose(item: StreamSource) = admitted(item, watched = old, manual = manual)
            fun altered(before: String, after: String) = good.copy(url = good.url!!.replace(before, after))
            assertEquals("bound $tags manual=$manual", listOf(good.id), choose(good))
            for (bad in listOf(member(2, "Other", tags), member(3, quality = tags), altered(hash, "d".repeat(40)),
                altered("/null/2/", "/null/1/"), altered("/fixture/", "/changed/"), altered("realdebrid", "torbox"),
                altered("media.invalid", "other.invalid"), good.copy(fileIdx = 1), good.copy(title = "[RD download] 1080p"),
                good.copy(sourceInstallation = SourceInstallation()), good.copy(requestHeaders = mapOf("X-Test" to "x"))))
                assertTrue(bad.id, choose(bad).isEmpty())
        }
    }

    @Test fun signsAndTechnicalTailsCannotHideASecondMember() {
        val from = Episode("show:4:5", "Before", 4, 5)
        val target = Episode("show:4:6", "A New World", 4, 6)
        for ((title, tail) in listOf("Dr. Stone" to "[1080p][HEVC x265 10bit][Multi-Subs]",
            "Dr. Stone" to "- A New World (1080p)", "Bocchi the Rock!" to "(1080p) [AB12CD34]",
            "Steins;Gate 0" to "(1080p)", "Love, Chunibyo & Other Delusions!" to "(1080p)",
            "Fruits Basket (2019)" to "(1080p)", "Dr. Stone" to "[1080p AMZN WEB-DL AVC EAC3][MultiSub]")) {
            val show = detail.copy(name = title, videos = listOf(from, target))
            fun item(n: Int, extra: String = "") = row(n, name = "[Judas] $title S4 - 0$n $tail$extra.mkv")
            for (manual in listOf(false, true)) {
                fun accepted(file: StreamSource) = admitted(file, watched = item(5), target = target, meta = show,
                    from = from, manual = manual)
                assertEquals("$title $tail", listOf("n6"), accepted(item(6)))
                assertTrue(title, accepted(item(6, " [07]")).isEmpty())
                assertTrue(title, accepted(item(6, " [Omake]")).isEmpty())
            }
        }
    }

    @Test fun aSpacedOrdinalKeepsTheRawMemberAndSubtitleCountIsNotSpokenAudio() {
        val strict = prefs.copy(preferredAudioOnly = true)
        fun member(n: Int, spaces: String, voice: String = "") =
            row(n, name = "[Judas] Ghosts${spaces}S1 - 0$n [1080p AMZN WEB-DL AVC EAC3][MultiSub]$voice.mkv")
        val before = member(1, " ")
        val target = member(2, " ".repeat(3000))
        assertEquals(listOf(target.id), admitted(target, watched = before, reading = strict))
        assertTrue(WatchedRelease.permitsPickedMember(target, detail, next))
        assertTrue(admitted(member(3, " ".repeat(3000)), watched = before).isEmpty())
        assertTrue(admitted(member(2, " ", "[Italian]"), watched = before, reading = strict).isEmpty())
    }

    @Test fun creditedSeasonOrdinalsNeedTheirOwnUnambiguousEpisodeMapping() {
        val failures = mutableListOf<String>()
        for ((name, season, tag) in listOf(Triple("Dr. Stone", 4, "S4"), Triple("Jujutsu Kaisen", 2, "2nd Season"),
            Triple("Spy x Family", 3, "Season 3"), Triple("Jujutsu Kaisen", 1, ""), Triple("Dr. Stone", 2, "S2"))) {
            val before = Episode("show:$season:5", "Before", season, 5)
            val target = Episode("show:$season:6", "After", season, 6)
            val show = detail.copy(name = name, videos = listOf(before, target))
            val check = WatchedRelease.Companion.EpisodeLabelCheck(show, target)
            val format = when (tag) {
                "S4", "S2" -> " (1080p) [AB12CD34]"
                "2nd Season" -> ""
                else -> " [1080p CR WEB-DL AVC AAC][MultiSub][AB12CD34]"
            }
            val team = if (season == 2) "ASW" else if (season == 4) "SubsPlease" else "Erai-raws"
            fun file(n: Int, marker: String = tag, showName: String = name) =
                row(n, name = "[$team] $showName" + (if (marker.isEmpty()) "" else " $marker") + " - 0$n$format.mkv")
            val item = file(6)
            for (manual in listOf(false, true)) if (admitted(item, watched = file(5), meta = show, target = target,
                    from = before, manual = manual) != listOf(item.id)) failures += "$tag manual=$manual"
            if (!WatchedRelease.permitsPickedMember(item, show, target)) failures += "$tag pick"
            if (continueWatchingSources(null, item, listOf(item), 1080, target, episodeCheck = check) != listOf(item))
                failures += "$tag resume"
            for (wrong in listOf(file(7), file(6, "S9"), file(6, "9th Season"), file(6, showName = "Other Name"),
                item.copy(url = file(7).url), item.copy(url = file(6, "S9").url))) {
                if (admitted(wrong, watched = file(5), meta = show, target = target, from = before).isNotEmpty() ||
                    WatchedRelease.permitsPickedMember(wrong, show, target) ||
                    continueWatchingSources(null, wrong, listOf(wrong), 1080, target, episodeCheck = check).isNotEmpty())
                    failures += "$tag wrong " + wrong.filename
            }
            if (season > 1 && admitted(file(6, ""), watched = file(5, ""), meta = show, target = target, from = before).isNotEmpty())
                failures += "$tag inferred an absolute episode"
            if (season == 1) {
                val mixed = show.copy(videos = show.videos + Episode("show:2:1", "More", 2, 1))
                val complete = mixed.copy(videos = (1..4).map { Episode("show:1:$it", "Episode $it", 1, it) } + mixed.videos)
                val mapped = WatchedRelease.Companion.EpisodeLabelCheck(complete, target)
                if (!mapped.agrees(item.filename!!) || !WatchedRelease.permitsPickedMember(item, complete, target) ||
                    continueWatchingSources(null, item, listOf(item), 1080, target, episodeCheck = mapped) != listOf(item))
                    failures += "known first-season ordinal"
                for (manual in listOf(false, true)) {
                    if (admitted(item, watched = file(5), meta = complete, target = target,
                            from = before, manual = manual) != listOf(item.id)) failures += "season one manual=$manual"
                }
                val multi = WatchedRelease.Companion.EpisodeLabelCheck(mixed, target)
                if (WatchedRelease.permitsPickedMember(item, mixed, target) || multi.agrees(item.filename) ||
                    admitted(item, watched = file(5), meta = mixed, target = target, from = before).isNotEmpty())
                    failures += "unmapped absolute number across seasons"
            }
        }
        assertTrue(failures.toString(), failures.isEmpty())
    }
}
