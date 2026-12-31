package com.vortx.android.engine

import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.Playable
import com.vortx.android.model.PlaybackContext
import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlaybackAudioIntent
import com.vortx.android.sources.ResolvedPin
import com.vortx.android.sources.SourcePin
import com.vortx.android.sources.SourcePinOrigin
import com.vortx.android.sources.SourcePinScope
import com.vortx.android.sources.SourcePrefsSnapshot
import com.vortx.android.usenet.UsenetReleaseMemory
import org.junit.Assert.*
import org.junit.Test

class EpisodeReleaseContinuityTest {
    private val installed = SourceInstallation()
    private val first = Episode("series:1:1", "First", 1, 1)
    private val next = Episode("series:1:2", "Second", 1, 2)
    private val detail = MetaDetail("series", MediaType.SERIES, "Test Series", videos = listOf(first, next))
    private val stamp = "aY2elURIYQa8xZ2J_hGkta4X9-7I4SO3goUfHNnr3yyeLoUyEcXHmT6mJaJBqPwdgE6X5"
    private val prefs = SourcePrefsSnapshot.DEFAULT.copy(audioLanguages = listOf("en"))
    private val pick = ManualEpisodeTarget(next) { true }

    private fun row(n: Int, file: String = "Test.Series.S01E0$n.1080p.WEB-DL.DDP5.1.H.264-NTb.mkv",
                    key: String = "row$n", route: String = "files/$key", label: String = "[TB+] 1080p",
                    group: String = "addon.id|1080p|WEB-DL") =
        StreamSource(key, "Aggregate", label, filename = file, url = "https://media.invalid/$route/$file",
            bingeGroup = group, nativePlaybackToken = key, sourceInstallation = installed)

    private fun select(from: StreamSource, vararg rows: StreamSource, manual: ManualEpisodeTarget? = null,
                       meta: MetaDetail = detail, origin: Episode = first, selected: Episode = next,
                       hearing: String? = "en", reading: SourcePrefsSnapshot = prefs, prepare: Boolean = false,
                       height: Int = 1080): List<StreamSource> {
        val active = Playable(from.url!!, meta.name, watchPartyVideoId = origin.id, mountIdentity = Any(),
            episodeTitle = origin.title)
        val proof = WatchedRelease.capture(from, active, height, hearing, 2L, observedEnglish = hearing == "en")
            ?: return emptyList()
        val groups = listOf(StreamGroup("Aggregate", rows.toList(), "https://media.invalid"))
        val open = if (prepare) null else EpisodePlaybackAccess(mainAudio = PlaybackAudioIntent(hearing,
            PlaybackAudioIntent.Role.MAIN, requireDecodedMain = true, allowOtherMain = !reading.preferredAudioOnly))
        return proof.freshEpisode(groups, StreamRanking.applyUserFilters(groups, reading), meta, selected,
            reading, hearing == "en", UsenetReleaseMemory.Snapshot.EMPTY, manual, open) { false }.flatMap { it.streams }
    }

    private fun delivered(n: Int, proxy: Boolean, tag: String = "Kw3"): StreamSource {
        val code = stamp + "_" + tag + "-" + stamp
        return row(n, route = if (proxy) "api/v1/proxy/e.$code.$stamp" else "api/v1/debrid/playback/$code/-/$stamp/$stamp")
    }

    @Test fun encryptedRoutePartsCannotNameAnEpisodeOrOverrideTheRealMember() {
        for (proxy in listOf(false, true)) for (manual in listOf(null, pick)) {
            val from = delivered(1, proxy)
            val good = delivered(2, proxy)
            assertEquals(listOf(good), select(from, good, manual = manual))
            for (tag in listOf("S8", "S01", "s12", "5x1", "9X5", "s2e9", "S05E11", "Ep3", "CY", "GD", "mo", "ROn")) {
                val offered = delivered(2, proxy, tag)
                assertEquals("mounted $tag", listOf(good), select(delivered(1, proxy, tag), good, manual = manual))
                assertEquals("candidate $tag", listOf(offered), select(from, offered, manual = manual))
                assertTrue(select(from, offered.copy(url = offered.url!!.replace("S01E02", "S01E03")), manual = manual).isEmpty())
            }
            for (bad in listOf(good.copy(url = good.url + "?season=1&episode=3"), good.copy(
                url = good.url!!.replace(stamp + "_Kw3-" + stamp, "Other.Show.S01E03")),
                good.copy(url = good.url.replace("/Test.Series", "/S01/E03/Test.Series"))))
                assertTrue(select(from, bad, manual = manual).isEmpty())
        }
    }

    @Test fun kidsPicksAndPreviousKeepTheActualNamedReleaseAndProfileFilters() {
        val kids = prefs.copy(isKids = true)
        for (proxy in listOf(false, true)) {
            val from = delivered(1, proxy)
            val good = delivered(2, proxy)
            for (manual in listOf(null, pick)) {
                assertEquals(listOf(good), select(from, good, manual = manual, reading = kids))
                for (bad in listOf(good.copy(title = "NSFW"), good.copy(title = "[TB+] 1080p CAM"),
                    good.copy(title = "1080p"), good.copy(sourceInstallation = SourceInstallation()),
                    good.copy(url = good.url!!.replace("media.invalid", "different.invalid")),
                    good.copy(bingeGroup = "another"), good.copy(filename = good.filename!!.replace("NTb", "Other"))))
                    assertTrue(select(from, bad, manual = manual, reading = kids).isEmpty())
            }
            assertEquals(listOf(from), select(good, from, manual = ManualEpisodeTarget(first) { true },
                origin = next, selected = first, reading = kids))
        }
    }

    @Test fun aPlainEpisodeWinsOverOneSidedRegionsYearsAndDisplayedExtras() {
        val missing = mutableSetOf<String>()
        for (pick in listOf(null, pick)) for (prepare in listOf(false, true)) {
            if (pick != null && prepare) continue
            val from = row(1)
            val exact = row(2)
            val alternate = row(2, key = "different")
            fun prefer(name: String, weak: StreamSource, prior: StreamSource = from, preferred: StreamSource = exact) {
                val ordered = select(prior, weak, preferred, manual = pick, prepare = prepare)
                if (ordered.firstOrNull() != preferred) missing += name
            }
            for (tag in listOf("UK", "AU", "1963", "1978", "2001")) {
                val member = exact.filename!!.replace("Series.", "Series.$tag.")
                prefer("member $tag", row(2, member, "different"))
                prefer("heading $tag", alternate.copy(description = "Test Series $tag S01E02"))
            }
            for (tag in listOf("OVA", "Movie", "Special", "NCOP"))
                prefer(tag, alternate.copy(description = tag + "\n" + alternate.filename))
            val same = alternate.copy(description = "Movie")
            val named = next.copy(title = "Movie")
            if (pick == null && select(from, same, exact, selected = named, prepare = prepare,
                    meta = detail.copy(videos = listOf(first, named))).firstOrNull() != same) missing += "catalogue title"
        }
        assertTrue(missing.toString(), missing.isEmpty())
    }

    @Test fun headingsAndFilesCannotContradictAConfirmedVersion() {
        for ((watched, foreign) in listOf("US" to "UK", "2022" to "1998")) {
            val from = row(1).copy(description = "Test Series ($watched) S01E01")
            val wrong = row(2).copy(description = "Test Series ($foreign) S01E02")
            val conflict = row(2, wrong.filename!!.replace("Series.", "Series.$foreign."))
            for (manual in listOf(null, pick)) {
                assertTrue(watched, select(from, wrong, manual = manual).isEmpty())
                assertTrue(watched, select(from, conflict, manual = manual).isEmpty())
                assertTrue(select(row(1), wrong, manual = manual, meta = detail.copy(name = "Test Series ($watched)")).isEmpty())
                assertEquals(listOf(row(2)), select(from, row(2), manual = manual))
            }
        }
    }

    @Test fun numberedHeadingsAndIndependentFileNamesMustAgreeOnTheSeriesVersion() {
        // The catalogue and opaque delivery paths supply no country or year.
        fun tagged(n: Int, version: String, inFile: Boolean, key: String): StreamSource {
            val plain = row(n, key = key).copy(url = "https://media.invalid/files/$key")
            val tag = if (version.first().isDigit()) "($version)" else version
            return if (inFile) plain.copy(filename = plain.filename!!.replace("Series.", "Series.$version."))
            else plain.copy(description = "Test Series $tag S01E0$n")
        }
        for ((version, other) in listOf("US" to "UK", "UK" to "US", "2022" to "1998", "1998" to "2022"))
            for (inFile in listOf(true, false)) for (manual in listOf(null, pick)) {
                val from = tagged(1, version, inFile, "a1")
                val wrong = tagged(2, other, !inFile, "b2")
                val same = tagged(2, version, !inFile, "c2")
                val plain = row(2)
                val case = "$version to $other, watched filename=$inFile, manual=" + (manual != null)
                assertTrue(case, select(from, wrong, manual = manual).isEmpty())
                assertEquals(case, listOf(same), select(from, wrong, same, manual = manual))
                assertEquals(case, listOf(plain), select(from, wrong, plain, manual = manual))
                // A lone version marker is only a tie-breaker on an otherwise verified release.
                assertEquals(case, listOf(wrong), select(row(1), wrong, manual = manual))
                assertEquals(case, plain, select(row(1), wrong, plain, manual = manual).firstOrNull())
            }
    }

    @Test fun alternateTeamsCannotAlsoChangeTheSpokenLanguage() {
        val exact = row(2)
        for (word in listOf("FRENCH", "GERMAN", "ITALIAN", "HINDI", "SPANISH")) for (manual in listOf(null, pick)) {
            val alternate = exact.filename!!.replace("-NTb", "-FLUX")
            fun other(file: String) = row(2, file.replace(".DDP", ".$word.DDP"))
            assertTrue(word, select(row(1), other(alternate), manual = manual).isEmpty())
            assertEquals(listOf(other(exact.filename)), select(row(1), other(exact.filename), manual = manual))
            assertEquals(listOf(row(2, alternate)), select(row(1), row(2, alternate), manual = manual))
            val from = row(1)
            val proof = requireNotNull(WatchedRelease.capture(from, Playable(from.url!!, "Episode",
                watchPartyVideoId = first.id, mountIdentity = Any()), 1080, "en", 2L))
            assertFalse(proof.namedEpisode(row(2, alternate), next))
            assertTrue(proof.namedEpisode(other(exact.filename), next))
        }
    }

    @Test fun aLabelOnTheMountedFileCannotReplaceTheActualDialogue() {
        val missing = mutableSetOf<String>()
        for ((label, heard) in listOf("English" to "ja", "Italian" to "en", "French" to "ko", "Korean" to "en")) {
            for (shape in listOf("line", "field", "group", "file", "mixed")) {
                fun file(n: Int): StreamSource {
                    val base = delivered(n, proxy = true)
                    return when (shape) {
                        "line" -> base.copy(description = label)
                        "field" -> base.copy(description = "Audio: $label")
                        "group" -> base.copy(bingeGroup = base.bingeGroup + "|" + label)
                        else -> {
                            val tag = if (shape == "mixed") ".$label.DUAL." else ".$label."
                            base.copy(filename = base.filename!!.replace(".DDP", tag + "DDP"),
                                url = base.url!!.replace(".DDP", tag + "DDP"))
                        }
                    }
                }
                for (manual in listOf(null, pick)) {
                    val offered = file(2)
                    if (!WatchedRelease.observeEpisodeAudio(file(1))) missing += "clock $label $shape"
                    if (select(file(1), offered, hearing = heard, manual = manual) != listOf(offered)) missing += "$label $shape"
                    val locked = prefs.copy(preferredAudioOnly = true, audioLanguages = listOf(heard))
                    if (shape != "mixed" && select(file(1), offered, hearing = heard, manual = manual, reading = locked).isNotEmpty())
                        missing += "locked $label $shape"
                    if (shape != "mixed" && select(file(1), offered, hearing = heard, prepare = true).isNotEmpty())
                        missing += "warm $label $shape"
                }
            }
        }
        for (tag in listOf("Italian", "🇮🇹", "DD+ 5.1 🇮🇹", "filename")) {
            fun member(n: Int) = if (tag == "filename") row(n, row(n).filename!!.replace(".1080p", ".ITALIAN.1080p"))
                else row(n).copy(description = tag)
            if (!WatchedRelease.observeEpisodeAudio(member(1)) ||
                select(member(1), member(2), hearing = "it") != listOf(member(2))) missing += "selected $tag"
        }
        assertTrue(missing.toString(), missing.isEmpty())
    }

    @Test fun technicalFieldsAndCaptionListsAreNotAudioLocks() {
        val missed = mutableSetOf<String>()
        for (manual in listOf(null, pick)) for (only in listOf(false, true)) {
            val settings = prefs.copy(preferredAudioOnly = only)
            for (label in listOf("🎧 DD+ 🔊 5.1 🗣 🇬🇧", "DDP5.1 | 🇬🇧", "Atmos 🇺🇸", "DD+ 5.1 🇬🇧 / 🇮🇹",
                "🇬🇧 English | 🇫🇷 French", "4K HDR | DV", "DV | HDR10+", "DV", "DoVi", "DV HDR", "CR", "WEB-DL | CR",
                "VO", "iT", "ITA ENG", "English Subs", "ENG SUB", "Subs", "[Subs]", "No subs", "Subs: 🇫🇷",
                "Subtitles: French, Spanish", "CC", "SDH", "Dubbed", "Original audio", "Only in 1080p")) {
                val name = label.replace("4K", "1080p")
                val from = row(1).copy(description = name)
                val offered = row(2).copy(description = name)
                if (select(from, offered, manual = manual, reading = settings) != listOf(offered)) missed += "$label $only"
            }
            for (tag in listOf("DV", "IT", "iT", "DUBBED")) {
                fun file(n: Int) = row(n, row(n).filename!!.replace("WEB-DL", "$tag.WEB-DL"))
                if (select(file(1), file(2), manual = manual, reading = settings) != listOf(file(2))) missed += "$tag.file $only"
            }
            for (text in listOf("DD+ 5.1 🇮🇹", "Audio: French | Subs: 🇬🇧", "Audio: Italian\nEnglish Subs")) {
                val offered = row(2).copy(description = text)
                if (select(row(1), offered, manual = manual, reading = settings).isEmpty() != only) missed += "$text $only"
            }
            for (text in listOf("Audio: DV", "Audio: CR", "No English"))
                if (select(row(1), row(2).copy(description = text), manual = manual, reading = settings).isNotEmpty())
                    missed += "ambiguous $text"
        }
        assertTrue(missed.toString(), missed.isEmpty())
    }

    @Test fun rotatingTorrentioFilesKeepTheReleaseForNextPicksAndPrevious() {
        val missed = mutableSetOf<String>()
        for (kind in listOf("4K HDR | DV", "4K DV", "🇮🇹", "DUBBED", "Italian", "🇯🇵")) {
            fun file(n: Int): StreamSource {
                val tag = if (kind == "DUBBED") "DUBBED." else ""
                val file = "Test.Series.S01E0$n.2160p.WEB-DL." + tag + "DDP5.1.H.265-NTb.mkv"
                return row(n, file, label = "[TB+] Torrentio 4K", group = "torrentio|" + n.toString().repeat(40))
                    .copy(description = kind.takeUnless { it == "DUBBED" })
            }
            val a = file(1)
            val b = file(2)
            if (!WatchedRelease.observeEpisodeAudio(a)) missed += "clock $kind"
            val heard = when (kind) { "🇯🇵" -> "ja"; "Italian" -> "it"; else -> "en" }
            for (manual in listOf(null, pick)) {
                if (select(a, b, manual = manual, height = 2160, hearing = heard) != listOf(b)) missed += kind
                assertTrue(select(a, b.copy(sourceInstallation = SourceInstallation()), manual = manual,
                    height = 2160, hearing = heard).isEmpty())
            }
            if (select(b, a, origin = next, selected = first, manual = ManualEpisodeTarget(first) { true },
                    height = 2160, hearing = heard) != listOf(a)) missed += "previous $kind"
            if (kind == "🇮🇹") assertTrue(select(a, b, reading = prefs.copy(preferredAudioOnly = true), height = 2160).isEmpty())
        }
        assertTrue(missed.toString(), missed.isEmpty())
    }

    @Test fun oneKnownServiceCanBeSpelledAsABadgeOrAnExplicitDeliveryRoute() {
        val missing = mutableSetOf<String>()
        fun hosted(n: Int, service: String, label: String = "1080p") =
            row(n, route = "streaming_provider/settings/playback/$service/" + "a".repeat(40) + "/$n", label = label)
        for (manual in listOf(null, pick)) for (strict in listOf(true, false)) {
            val settings = prefs.copy(preferredAudioOnly = strict)
            fun expect(name: String, from: StreamSource, offered: StreamSource) {
                if (select(from, offered, manual = manual, reading = settings) != listOf(offered)) missing += name
            }
            for ((service, badge) in listOf("torbox" to "[TB]", "realdebrid" to "[RD]",
                "alldebrid" to "[AD]", "premiumize" to "[PM]", "debridlink" to "[DL]")) {
                val label = "$badge StremThru Torz 1080p"
                expect(label, row(1, label = label), row(2, label = label))
                expect(service, hosted(1, service), hosted(2, service))
                expect("mixed $service", hosted(1, service, label), hosted(2, service))
                expect("only known $service", row(1, label = label), row(2, label = "1080p"))
            }
            expect("resolve", row(1, route = "resolve/torbox/id/a/1", label = "1080p"),
                row(2, route = "resolve/torbox/id/b/2", label = "[TB⚡] 1080p"))
            expect("plain watched", row(1, label = "1080p"), row(2, label = "[TB⚡️] 1080p"))
            for (bad in listOf(hosted(2, "realdebrid"), hosted(2, "torbox", "[RD] 1080p"),
                hosted(2, "realdebrid", "[TB⚡️] 1080p"), row(2, label = "[TB] [AD⚡] 1080p")))
                assertTrue(select(hosted(1, "torbox"), bad, reading = settings, manual = manual).isEmpty())
        }
        assertTrue(missing.toString(), missing.isEmpty())
    }

    @Test fun aPerFileServiceMaySpellItsBadgeWithLightningAndIncludeItsResolutionInTheNamespace() {
        val missing = mutableSetOf<String>()
        for (namespace in listOf("comet|torbox", "mediafusion|torbox|1080p")) {
            for (suffix in listOf(".1080p.WEB-DL", ".1080p.WEB-DL-NTb", ".1080p.WEB-DL-NTb[TGx]",
                ".1080p.WEB-DL-NTb[eztv.re]", ".1080p.WEB-DL.DDP5.1.Vyndros", " - Good (1080p WEB-DL x265 Ghost)")) {
                fun member(n: Int, label: String = "[TB⚡] 1080p"): StreamSource {
                    val id = if (n == 1) "a" else "b"
                    val name = "Test.Series.2022.S01E0$n$suffix.mkv"
                    val encoded = java.net.URLEncoder.encode(name, "UTF-8").replace("+", "%20")
                    return row(n, name, label = label, group = namespace + "|" + id.repeat(40))
                        .copy(url = "https://media.invalid/files/$id/$encoded")
                }
                val from = member(1)
                val good = member(2)
                for (manual in listOf(null, pick)) for (strict in listOf(true, false)) {
                    val reading = prefs.copy(preferredAudioOnly = strict)
                    val result = select(from, good, reading = reading, hearing = null, manual = manual)
                    if (result.firstOrNull() != good) missing += "$namespace$suffix"
                }
                if (namespace.startsWith("mediafusion")) {
                    fun rd(r: StreamSource) = r.copy(title = "[RD+] 1080p",
                        bingeGroup = r.bingeGroup!!.replace("torbox", "realdebrid"))
                    assertEquals(listOf(rd(good)), select(rd(from), rd(good)))
                    fun wrongGrade(r: StreamSource) = r.copy(bingeGroup = r.bingeGroup!!.replace("1080p", "720p"))
                    assertTrue(select(wrongGrade(from), wrongGrade(good)).isEmpty())
                }
                if (suffix == ".1080p.WEB-DL")
                    assertTrue(select(member(1, "1080p"), member(2, "1080p")).isEmpty())
                for (bad in listOf(member(2, "[RD⚡] 1080p"), good.copy(sourceInstallation = SourceInstallation()),
                    good.copy(bingeGroup = "mediafusion|realdebrid|1080p|" + "b".repeat(40)),
                    good.copy(filename = good.filename!!.replace("S01E02", "S01E03")),
                    good.copy(url = good.url!!.replace("2022.", "1978."))))
                    assertTrue(select(from, bad).isEmpty())
            }
        }
        assertTrue(missing.toString(), missing.isEmpty())
    }

    @Test fun decorativeOrTranslatedSeasonHeadingsNeedAnIndependentlyProvenNumberedEdition() {
        val missing = mutableSetOf<String>()
        for ((series, headings) in listOf(
            "Test Series" to listOf("Test Series The Complete Season 1", "Test Series (Apple TV+) S01", "Test Series MULTi S01",
                "[TGx] Test Series S01 1080p WEB-DL", "[ www.Torrenting.com ] - Test.Series.S01.1080p.WEB-DL",
                "Test Series TV Show S01", "Test Series Series S01", "Test Series iNTERNAL S01",
                "Test.Series.Integrale.S01", "Scissione S01", "Pack: S01", "Test Series Apple S01", "1.4 GB of S01"),
            "House" to listOf("House M.D. S01"), "The Office" to listOf("The Office USA S01"),
            "9-1-1" to listOf("911 S01"), "Marvel's Daredevil" to listOf("Daredevil S01"),
            "Money Heist" to listOf("La Casa de Papel S01"), "Dark" to listOf("Dark (Netflix) S01"))) {
            val meta = detail.copy(name = series)
            fun member(n: Int, key: String = "pick$n", team: String = "NTb") =
                row(n, row(n).filename!!.replace("Test.Series", series.replace(' ', '.')).replace("NTb", team), key)
            for (manual in listOf(null, pick)) for (heading in headings) {
                val before = member(1)
                val offered = member(2)
                val marked = offered.copy(description = "$heading\n" + offered.filename)
                val decorated = before.copy(description = "$heading\n" + before.filename)
                val other = member(2, "rival", "FLUX")
                val verified = member(2, "plain")
                val reversed = marked.copy(description = "$heading\n" + member(3).filename)
                if (select(before, other, marked, manual = manual, meta = meta).firstOrNull() != marked ||
                    select(decorated, marked, manual = manual, meta = meta).firstOrNull() != marked) missing += heading
                assertEquals(heading, verified, select(before, reversed, verified, manual = manual, meta = meta).firstOrNull())
                assertTrue(heading, select(before, marked.copy(filename = null, url = "https://media.invalid/files/no2",
                    description = heading), manual = manual, meta = meta).isEmpty())
            }
        }
        val original = row(1)
        val nextFile = row(2)
        for (contradiction in listOf("Test Series UK S01", "Test Series S02", "Other S01E02", "Title: Other Show",
            "Test Series S01E03", "Test Series UK (2019) S01", "Other Show S01E03 1080p WEB-DL", "Other Show S01 720p"))
            assertTrue(contradiction, select(original, nextFile.copy(description = "$contradiction\n" + nextFile.filename)).isEmpty())
        val translated = nextFile.copy(description = "Scissione S01\n" + nextFile.filename)
        val english = translated.copy(description = translated.description + "\nAudio: English")
        val unknown = row(2, key = "other-copy")
        assertEquals(english, select(original, unknown, english).first())
        assertEquals(unknown, select(original, translated, unknown).first())
        assertTrue(select(original, translated.copy(url = "https://media.invalid/files/opaque2")).isEmpty())
        assertTrue(select(original, translated.copy(description = translated.description + "\nAudio: French"),
            reading = prefs.copy(preferredAudioOnly = true)).isEmpty())
        val us = detail.copy(name = "Test Series (US)")
        assertEquals(1, select(original, nextFile.copy(description = "Test Series USA S01"), meta = us).size)
        val withoutProof = row(2, "Test.Series.S01E02.1080p.WEB-DL.mkv", "weak").copy(description = "Other Show S01")
        assertEquals(nextFile, select(original, withoutProof, nextFile).first())
        assertTrue(select(original, withoutProof).isEmpty())
        assertTrue(missing.toString(), missing.isEmpty())
    }

    @Test fun anInlinePackFolderStillHasToAgreeWithTheExactMemberAndQuality() {
        val missing = mutableSetOf<String>()
        val original = row(1)
        val wanted = row(2)
        for (separator in listOf("/", "\\", " | ", " > ", " → ", " ➡️ ", " - ")) {
            for (manual in listOf(null, pick)) {
                fun sent(folder: String, file: StreamSource = wanted) = file.copy(description = "📁 $folder$separator" + file.filename)
                for (title in listOf("Test.Series.S01.1080p.WEB-DL.DDP5.1.H.264-NTb", "Test Series S01 1080p WEB-DL")) {
                    val offered = sent(title)
                    if (select(original, offered, manual = manual) != listOf(offered) ||
                        select(sent(title, original), offered, manual = manual) != listOf(offered)) missing += title + separator
                }
                for (wrong in listOf("Test Series S02 1080p WEB-DL", "Test Series S01 720p WEB-DL",
                    "Test Series S01 1080p BluRay", "Test Series S01E03 1080p WEB-DL", "Test Series UK S01 1080p WEB-DL",
                    "Test Series S01 1080p WEB-DL-FLUX", "Test Series S01 1080p WEB-DL/sample.mkv"))
                    assertTrue(wrong + separator, select(original, sent(wrong), manual = manual).isEmpty())
            }
        }
        assertTrue(missing.toString(), missing.isEmpty())
    }

    @Test fun anInclusiveSeasonRangeOrListStillNeedsTheSelectedEpisodeInsideIt() {
        val missing = mutableSetOf<String>()
        for (season in 1..3) {
            val before = first.copy(id = "series:$season:1", season = season)
            val after = next.copy(id = "series:$season:2", season = season)
            val meta = detail.copy(videos = listOf(before, after))
            fun file(n: Int) = row(n, row(n).filename!!.replace("S01", "S0$season"))
            for (manual in listOf(null, ManualEpisodeTarget(after) { true })) {
                fun test(heading: String, accepted: Boolean) {
                    val offered = file(2).copy(description = "$heading\n" + file(2).filename)
                    val result = select(file(1), offered, origin = before, selected = after, manual = manual, meta = meta)
                    if ((result == listOf(offered)) != accepted) missing += "$heading season $season"
                }
                for (heading in listOf("Test.Series.S01-S03.1080p.WEB-DL", "S01-S03", "Test Series Season 1-9",
                    "Test Series S01-S03 COMPLETE", "Test Series S01 to S05", "Test Series S01 S02 S03",
                    "Test Series S01, S02, S03", "Test Series (Season 1 - 4)", "Seasons 1-4")) test(heading, true)
                for (heading in listOf("Test Series S04-S06", "Test Series Season 4-9", "Test Series S04, S05",
                    "Test Series S03-S01", "Test Series S01E03", "Test Series UK S01-S03")) test(heading, false)
                test("Test Series S01, S03", season != 2)
            }
        }
        assertTrue(missing.toString(), missing.isEmpty())
    }

    @Test fun shortEpisodeTitlesAndNonAdjacentNumbersCannotNameAnotherMember() {
        val missed = mutableSetOf<String>()
        fun named(title: String): StreamSource {
            val name = row(2).filename!!.replace("E02.", "E02." + title.replace(' ', '.') + ".")
            val encoded = java.net.URLEncoder.encode(name, "UTF-8").replace("+", "%20")
            return row(2, name).copy(url = "https://media.invalid/files/$encoded")
        }
        for (manual in listOf(false, true)) for (strict in listOf(false, true)) {
            fun offer(offered: StreamSource, caption: String): List<StreamSource> {
                val episode = next.copy(title = caption)
                return select(row(1), offered, manual = if (manual) ManualEpisodeTarget(episode) { true } else null,
                    selected = episode, meta = detail.copy(videos = listOf(first, episode)),
                    reading = prefs.copy(preferredAudioOnly = strict))
            }
            for (title in listOf("99", "42", "24", "Sub", "The Dub", "Multiple Choice", "The Only Way", "Me;You")) {
                val show = named(title)
                for (caption in listOf(title, "Episode 2"))
                    if (offer(show, caption) != listOf(show)) missed += "$title ($caption)"
            }
            for (title in listOf("03", "E03", "S01E03", "03.E04", "Sample", "Trailer", "No English",
                "Title;redirect=true", "Title;url", "A/B", "E02E03"))
                if (offer(named(title), "Episode 2").isNotEmpty()) missed += "unsafe " + title
            for (suffix in listOf("E02-E03", "E02E03", "E02-E12", "E02.03"))
                assertTrue(suffix, offer(row(2, row(2).filename!!.replace("E02", suffix)), "Episode 2").isEmpty())
        }
        assertTrue(missed.toString(), missed.isEmpty())
    }

    @Test fun aLiveNamedLinkCanRepeatAServiceWordAndAnOpaquePrefixButNeverRedirectOrRetarget() {
        val missing = mutableSetOf<String>()
        fun file(n: Int, end: String = "", folder: String = "files", label: String = "[RD+] 1080p"): StreamSource {
            val item = row(n, label = label, route = folder)
            return item.copy(url = item.url + end)
        }
        for (manual in listOf(null, pick)) for (strict in listOf(true, false)) {
            val settings = prefs.copy(preferredAudioOnly = strict)
            fun test(from: StreamSource, to: StreamSource, tag: String, ok: Boolean) {
                val offered = select(from, to, manual = manual, reading = settings)
                if (ok && offered != listOf(to)) missing += tag
                if (!ok) assertTrue(tag, offered.isEmpty())
            }
            for (word in listOf("?source=rd", "?src=rd", "?source=realdebrid", "/")) {
                val from = file(1, word)
                val to = file(2, word)
                test(from, to, word, true)
                test(from, to.copy(url = to.url!!.replace("media.invalid", "other.invalid")), "$word host", false)
                test(from, file(3, word), "$word wrong", false)
            }
            val prefix = "a%2Fb%2Fc/play"
            test(file(1, folder = prefix), file(2, folder = prefix), "prefix", true)
            test(file(1, folder = prefix), file(2), "lost prefix", false)
            test(file(1, "?source=rd", label = "[TB+] 1080p"), file(2, "?source=rd", label = "[TB+] 1080p"),
                "wrong declared service", false)
            for (item in listOf(file(2, folder = prefix), file(2, "/"), file(2, "?source=rd"))) {
                val before = item.copy(id = "previous", nativePlaybackToken = "previous", filename = file(1).filename,
                    url = item.url!!.replace("S01E02", "S01E01"))
                assertTrue(select(before, item, prepare = true).isEmpty())
            }
            test(file(1, folder = prefix), file(2, folder = "a%2Fb%2Fd/play"), "changed prefix", false)
            for (wrong in listOf("a%2F..%2Fb", "a%2FS01E03%2Fb", "a%2F%2Fb", "a%2Fother.mkv%2Fb",
                "a%2Fredirect%2Fb", "a%252Fb", "https%3A%2F%2Fother.invalid", "a%2F1%2F3"))
                test(file(1, folder = "$wrong/play"), file(2, folder = "$wrong/play"), wrong, false)
            for (bad in listOf("?source=tb", "?source=other", "?source=rd&source=rd", "?source=rd&redirect=true",
                "?source=rd&episode=1", "?redirect=true", "?src=https%3A%2F%2Fother.invalid", "?episode=1",
                "?source=rd%26url%3Dother", "?action=rd"))
                test(file(1, bad), file(2, bad), bad, false)
            for (change in listOf("", "?source=tb", "?src=rd"))
                test(file(1, "?source=rd"), file(2, change), "selector changed", false)
        }
        assertTrue(missing.toString(), missing.isEmpty())
    }

    private fun served(n: Int, playback: Boolean, group: String?, host: String = "media.invalid", key: String = "row$n",
                       name: String = row(n).filename!!) = row(n, file = name, key = key,
        route = if (playback) "api/v1/debrid/playback/config/-/FHBlQSm$key" else "media/$key").let {
        it.copy(bingeGroup = group, url = it.url!!.replace("media.invalid", host))
    }

    @Test fun completeNumberedFilesCanChangeHostOrDeliveryWhenEitherGroupIsMissing() {
        val failures = mutableListOf<String>()
        val group = "addon.id|1080p|WEB-DL"
        val labels = listOf(null to null, " " to group, group to null, null to group, group to "", group to group)
        for ((i, groups) in labels.withIndex()) for (a in listOf(true, false)) for (b in listOf(true, false))
            for (host in listOf("media.invalid", "cdn.invalid")) {
                val from = served(1, a, groups.first)
                val good = served(2, b, groups.second, host)
                val key = "$i $a/$b $host"
                if (!WatchedRelease.supportsEpisodePick(from)) failures += "pick $key"
                if (select(from, good) != listOf(good)) failures += "next $key"
                if (select(from, good, prepare = true) != listOf(good)) failures += "prepare $key"
                if (select(from, good, manual = pick) != listOf(good)) failures += "pick next $key"
                if (select(good, from, manual = ManualEpisodeTarget(first) { true },
                        origin = next, selected = first) != listOf(from)) failures += "previous $key"
            }
        assertTrue("failed " + failures.size + " " + failures.take(6), failures.isEmpty())
    }

    @Test fun aMissingGroupNeverSubstitutesForTheEditionOrPlayingFile() {
        val from = served(1, true, null)
        val good = served(2, false, "release", "cdn.invalid")
        fun member(old: String, new: String) =
            served(2, false, "release", "cdn.invalid", name = good.filename!!.replace(old, new))
        val failures = mutableListOf<String>()
        for ((i, bad) in listOf(
            member("NTb", "Other"), member("-NTb", ""), member("1080p", "720p"), member("WEB-DL", "WEBRip"),
            member("1080p.", ""), member("WEB-DL.", ""), member("Test.Series", "Other.Series"),
            member("S01E02", "S01E01"), member("S01E02", "S01E03"), member("S01E02", "S01E02E03"),
            good.copy(filename = null), good.copy(nativePlaybackToken = from.nativePlaybackToken),
            good.copy(sourceInstallation = SourceInstallation()), good.copy(addon = "Other"),
            good.copy(url = good.url!!.replace("S01E02", "S01E03")), good.copy(url = good.url + "?episode=3"),
            good.copy(url = good.url + "?expires=1234567890"), good.copy(url = good.url.replace("cdn.invalid", "127.0.0.1")),
            good.copy(url = good.url.replace("https:", "http:")), good.copy(url = good.url.replace("cdn.invalid", "cdn.invalid:8443")),
            good.copy(requestHeaders = mapOf("Cookie" to "synthetic")), good.copy(title = "[RD+] 1080p"),
            good.copy(url = null, infoHash = "a".repeat(40), fileIdx = 2), good.copy(url = null, nzbUrl = "https://news.invalid/file")
        ).withIndex()) {
            if (select(from, bad).isNotEmpty() || select(from, bad, manual = pick).isNotEmpty() ||
                select(from, bad, prepare = true).isNotEmpty()) failures += "row $i"
        }
        val anonymous = from.copy(filename = null)
        assertFalse(WatchedRelease.supportsEpisodePick(anonymous))
        assertTrue(select(anonymous, good).isEmpty())
        assertTrue(select(from.copy(title = "Other Series S01E01"), good).isEmpty())
        assertTrue(select(from, good, height = 2160).isEmpty())
        assertTrue(select(from, good, reading = prefs.copy(isKids = true)).isEmpty())
        assertTrue(select(from, good, good.copy(filename = "Other.Series.S01E02.1080p.WEB-DL.H.264-NTb.mkv")).isEmpty())
        assertTrue(select(from, from, manual = ManualEpisodeTarget(first) { true }, selected = first).isEmpty())
        val video = Playable(from.url!!, detail.name, watchPartyVideoId = first.id, mountIdentity = Any())
        val proof = requireNotNull(WatchedRelease.capture(from, video, 1080, "en", 2L))
        val again = served(1, false, null, "cdn.invalid", key = "different")
        val raw = listOf(StreamGroup(from.addon, listOf(again), "https://media.invalid"))
        assertTrue(proof.eligible(raw, null, 2L, UsenetReleaseMemory.Snapshot.EMPTY) { false }.isEmpty())
        assertTrue(failures.toString(), failures.isEmpty())
        assertEquals(listOf(good), select(from, good))
        val higher = member("WEB-DL", "BluRay")
        assertEquals(listOf(higher), select(from, higher))
        val fourK = member("1080p", "2160p").copy(title = "[TB+] 2160p")
        assertEquals(listOf(fourK), select(from, fourK))
        val grouped = from.copy(bingeGroup = "first")
        assertTrue(select(grouped, good.copy(bingeGroup = "second")).isEmpty())
        assertTrue(select(grouped, good.copy(bingeGroup = null, description = "Other Series S01E02")).isEmpty())
        assertTrue(select(grouped, good.copy(bingeGroup = null, sourceInstallation = SourceInstallation())).isEmpty())
        assertTrue(select(from.copy(videoHash = "a".repeat(16)), good.copy(videoHash = "A".repeat(16))).isEmpty())
    }

    @Test fun groupFreeContinuationsKeepVoicePreferenceStrictFiltersPinsAndPublicationBounds() {
        val from = served(1, false, null)
        val quiet = served(2, true, "first", "cdn.invalid", "quiet")
        val english = served(2, true, "second", "cdn.invalid", "english").copy(description = "Audio: English")
        val french = served(2, true, "third", "cdn.invalid", "french").copy(description = "Audio: French")
        val mixed = quiet.copy(description = "MULTi")
        val strict = prefs.copy(preferredAudioOnly = true)
        for (manual in listOf(null, pick)) {
            assertEquals(listOf(english, quiet, french), select(from, french, quiet, english, manual = manual))
            assertEquals(listOf(french), select(from, french, manual = manual))
            assertEquals(listOf(french, quiet, english), select(from, english, quiet, french, manual = manual, hearing = "fr"))
            assertTrue(select(from, french, manual = manual, reading = strict).isEmpty())
            for (row in listOf(quiet, mixed))
                assertEquals(listOf(row), select(from, row, manual = manual, hearing = null, reading = strict))
        }
        val base = "https://media.invalid"
        val origin = SourcePinOrigin.installed("viewer", listOf(org.json.JSONObject().put("transportUrl", base))).getValue(base)
        val pin = ResolvedPin(SourcePin(from.addon, "1080p", "WEB", quiet.bingeGroup, origin.token("viewer")),
            SourcePinScope.ENTRY, "viewer")
        val proof = requireNotNull(WatchedRelease.capture(from, Playable(from.url!!, detail.name,
            watchPartyVideoId = first.id, mountIdentity = Any()), 1080, "en", 2L))
        val access = EpisodePlaybackAccess(mainAudio = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN))
        val raw = listOf(StreamGroup(from.addon, listOf(quiet, english), base, pinOrigin = origin))
        fun choose(bound: ResolvedPin?, failed: StreamSource? = null) =
            proof.freshEpisode(raw, raw, detail, next, prefs, true, UsenetReleaseMemory.Snapshot.EMPTY,
                open = access, pin = bound) { it == failed }.flatMap { it.streams }
        assertEquals(listOf(english, quiet), choose(null))
        assertEquals(listOf(quiet, english), choose(pin))
        assertEquals(listOf(english, quiet), choose(pin.copy(profile = "other")))
        assertEquals(listOf(english), choose(pin, quiet))
        val second = served(2, false, "first", "files.invalid", "mirror")
        val shown = listOf(raw.single().copy(streams = listOf(quiet, second)))
        val verified = select(from, quiet, second)
        val deliveries = EpisodeDeliveries("batch", verified)
        assertTrue(deliveries.continues(quiet, second, "batch"))
        assertFalse(deliveries.continues(quiet, second, "old"))
        assertTrue(deliveries.next(quiet, "batch", shown) { it == second }.isEmpty())
        assertTrue(deliveries.next(second, "batch", shown) { false }.isEmpty())
    }

    @Test fun numberedPlaybackAndPlainFilesCanOmitOneBadgeButNeverContradictTheService() {
        val show = detail.copy(name = "Harbour")
        val errors = mutableListOf<String>()
        fun file(n: Int, playback: Boolean, host: String, group: String?): StreamSource {
            val name = "Harbour.S01E0$n.720p.WEB-DL.V1.x264-Crew.mp4"
            val path = if (playback) "api/v1/debrid/playback/config/-/FHBlQSmfirst" else "media"
            return row(n, file = name, route = path, label = if (playback) "[TB+] 720p" else "720p")
                .copy(url = "https://$host/$path/$name", bingeGroup = group)
        }
        for ((i, groups) in listOf(null to "edition", " " to "edition", "edition" to null,
            null to null, "edition" to "edition").withIndex()) for (playback in listOf(true, false))
            for (size in listOf(true, false)) {
                val prior = file(1, playback, "media.invalid", groups.first)
                val from = if (size) prior.copy(videoSize = 410_000_000L) else prior.copy(videoHash = "a".repeat(16))
                val good = file(2, !playback, "cdn.invalid", groups.second)
                val key = "$i/$playback/$size"
                if (select(from, good, meta = show, height = 720) != listOf(good)) errors += "auto $key"
                if (select(from, good, meta = show, height = 720, prepare = true) != listOf(good)) errors += "prepare $key"
                if (select(from, good, meta = show, height = 720, manual = pick) != listOf(good)) errors += "pick $key"
                val bad = good.copy(title = "[RD+] 720p")
                val named = from.copy(title = "[TB+] 720p")
                if (select(named, bad, meta = show, height = 720).isNotEmpty()) errors += "service $key"
                if (select(from, good, meta = show, height = 720, reading = prefs.copy(isKids = true)).isNotEmpty())
                    errors += "kids $key"
            }
        assertTrue("failed " + errors.size + " " + errors.take(6), errors.isEmpty())
    }

    @Test fun foregroundHttpRequiresAnIndependentNumberedMemberOnTheSamePublicOrigin() {
        val owner = "cdn.example.org"
        val group = "aio|1080p|WEB-DL|English"
        val live = EpisodePlaybackAccess(mainAudio = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN),
            permitsCleartext = { it == owner || it == "93.184.216.34" })
        fun file(n: Int, path: String, host: String = owner, family: String? = group): StreamSource {
            val key = path.replace("@", n.toString())
            val member = row(n, group = group).copy(description = "Audio: ENG")
            return member.copy(bingeGroup = family, url = "http://$host/" + key.substringBefore('?') + "/" +
                member.filename + key.substringAfter('?', "").let { if (it.isEmpty()) "" else "?$it" })
        }
        fun proof(from: StreamSource, origin: Episode = first): WatchedRelease? {
            val context = PlaybackContext(PlaybackContext.Owner("viewer", true), detail.id, origin.id, detail.type.id,
                origin.season, origin.episode, detail.name, null, PlaybackContext.Provenance(null, null, false, null, null), 1L)
            return WatchedRelease.capture(from, Playable(from.url!!, detail.name,
                watchPartyVideoId = origin.id, mountIdentity = Any(), playbackContext = context), 1080, "en", 2L)
        }
        fun offer(from: StreamSource, to: StreamSource, access: EpisodePlaybackAccess? = live,
                  manual: ManualEpisodeTarget? = null, only: Boolean = false): List<StreamSource> {
            val raw = listOf(StreamGroup(from.addon, listOf(to), "https://addon.invalid"))
            return proof(from)?.freshEpisode(raw, raw, detail, next, prefs.copy(preferredAudioOnly = only), true,
                UsenetReleaseMemory.Snapshot.EMPTY, manual, access) { false }.orEmpty().flatMap { it.streams }
        }
        val mistakes = mutableListOf<String>()
        val routes = listOf("f@", "dl/stamp@", "Test.Series/Season%2001", "media?token=stamp@",
            "api/v1/debrid/playback/config/-/FHBlQSm@", "api/v1/proxy/e.SYNTHETIC@", "media")
        for ((i, path) in routes.withIndex()) for (host in listOf(owner, "$owner:8080", "93.184.216.34")) {
            val from = file(1, path, host)
            val to = file(2, path, host)
            val mounted = listOf(StreamGroup(from.addon, listOf(from), "https://addon.invalid"))
            if (proof(from)?.eligible(mounted, null, 2L, UsenetReleaseMemory.Snapshot.EMPTY) { false }
                    ?.singleOrNull()?.streams != listOf(from)) mistakes += "retry $i $host"
            for (manual in listOf(null, pick)) for (strict in listOf(false, true)) {
                if (offer(from, to, manual = manual, only = strict) != listOf(to)) mistakes += "open $i $host"
            }
            val previous = proof(to, next)?.freshEpisode(mounted, mounted, detail, first, prefs, true,
                UsenetReleaseMemory.Snapshot.EMPTY, ManualEpisodeTarget(first) { true }, live) { false }
            if (previous?.singleOrNull()?.streams != listOf(from)) mistakes += "previous $i $host"
            if (offer(from, to, null).isNotEmpty() || offer(from, to, EpisodePlaybackAccess()).isNotEmpty())
                mistakes += "no gate $i"
        }
        val from = file(1, "f@")
        val good = file(2, "dl/file@")
        val bad = listOf(file(3, "f@"), file(2, "f@", "$owner:7777"), file(2, "f@", "other.example.org"),
            file(2, "f@", "127.0.0.1"), file(2, "f@", "localhost"), file(2, "f@", "user@$owner"),
            file(2, "resolve"), file(2, "api/v1/proxy/url"), file(2, "api/v1/proxy/e.stamp?redirect=true"),
            file(2, "media?token=next"), file(2, "dl?source=other"), file(2, "dl?redirect=https%3A%2F%2Fsite.invalid"),
            good.copy(requestHeaders = mapOf("Cookie" to "synthetic")), good.copy(sourceInstallation = SourceInstallation()),
            good.copy(url = good.url!!.replace("http:", "https:")), good.copy(url = good.url.replace("Test.Series", "Other.Show")),
            good.copy(url = null, infoHash = "a".repeat(40)), good.copy(nativePlaybackToken = from.nativePlaybackToken))
        for ((i, row) in bad.withIndex()) if (offer(from, row).isNotEmpty() || offer(from, row, manual = pick).isNotEmpty())
            mistakes += "unsafe $i"
        for (unsafe in listOf("127.0.0.1", "localhost", "169.254.1.1", "100.64.0.1", "0.0.0.0", "192.0.2.1", "224.0.0.1"))
            if (proof(file(1, "f@", unsafe)) != null) mistakes += "reserved $unsafe"
        val expiring = file(1, "media?token=a&expires=9999999999")
        for (route in listOf("media?token=a&expires=1234567890", "media?token=x&token=y", "dl?auth=key",
            "dl?token=http%3A%2F%2Fexample.org", "dl?token=foo&redirect=true"))
            if (offer(expiring, file(2, route)).isNotEmpty()) mistakes += route
        val hashed = from.copy(videoHash = "a".repeat(16), videoSize = 400_000_000L)
        val current = proof(hashed)
        if (current == null) mistakes += "retry capture"
        for (badRetry in listOf(hashed.url!!.replace(owner, "other.example.org"), hashed.url.replace(owner, "$owner:8080"),
            hashed.url.replace("http:", "https:"), hashed.url.replace("/f1/", "/f2/"), hashed.url.replace("S01E01", "S01E02"))) {
            val alternate = hashed.copy(url = badRetry, nativePlaybackToken = "renewed")
            val raw = listOf(StreamGroup(hashed.addon, listOf(alternate), "https://addon.invalid"))
            if (current?.eligible(raw, null, 2L, UsenetReleaseMemory.Snapshot.EMPTY) { false }?.isNotEmpty() == true)
                mistakes += "different retry"
        }
        if (offer(from, good) != listOf(good)) mistakes += "new folder"
        if (offer(from.copy(bingeGroup = null), good) != listOf(good)) mistakes += "missing group"
        assertTrue("failures " + mistakes.size + " " + mistakes.take(12), mistakes.isEmpty())
    }

    @Test fun explicitPicksAndRetriesRejectContraryMembersOnUngroupedAndUsenetRows() {
        val target = Episode("series:1:3", "Three", 1, 3)
        val meta = detail.copy(videos = listOf(first, next, target))
        val item = row(3).copy(bingeGroup = null)
        val name = requireNotNull(item.filename)
        val news = item.copy(url = null, nzbUrl = "https://news.invalid/$name.nzb")
        for (good in listOf(item, item.copy(filename = null), news, news.copy(filename = null),
            item.copy(url = null, isTorrent = true, infoHash = "a".repeat(40)))) {
            assertTrue(WatchedRelease.permitsPickedMember(good, meta, target))
            for (wrong in listOf(name.replace("S01E03", "S01E04"), name.replace("Test.Series", "Another.Show"))) {
                for (bad in listOf(good.copy(filename = wrong), good.copy(title = wrong), good.copy(description = wrong),
                    good.copy(url = "https://media.invalid/$wrong"), good.copy(nzbUrl = "https://news.invalid/$wrong.nzb"),
                    good.copy(url = "https://media.invalid/file?filename=$wrong")))
                    assertFalse(wrong, WatchedRelease.permitsPickedMember(bad, meta, target))
            }
            assertTrue(WatchedRelease.permitsPickedMember(good.copy(title = "E03 · 1080p"), meta, target))
            for (wrong in listOf("E04", "Show.E04v2.1080p", "Episode 4")) {
                assertFalse(WatchedRelease.permitsPickedMember(good.copy(title = wrong), meta, target))
                assertFalse(WatchedRelease.permitsPickedMember(good.copy(filename = "$wrong.mkv"), meta, target))
            }
            assertFalse(WatchedRelease.permitsPickedMember(good, meta, next))
            assertFalse(WatchedRelease.permitsPickedMember(good, meta.copy(videos = meta.videos + target), target))
        }
    }
}
