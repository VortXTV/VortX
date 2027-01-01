package com.vortx.android.engine

import com.vortx.android.debrid.DebridResolver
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
                val link = requireNotNull(good.url).replace("media.invalid", "sgp1-2.media.invalid")
                val moved = good.copy(url = link)
                assertEquals(listOf(moved), select(from, moved, manual = manual, reading = kids))
                for (bad in listOf(moved.copy(requestHeaders = mapOf("Referer" to "fixture")),
                    moved.copy(url = link.replace("sgp1-2.media.invalid", "127.0.0.1")),
                    moved.copy(url = link.replace("sgp1-2.media.invalid", "sgp1-2.media.invalid:8443")),
                    moved.copy(url = link.replace("https:", "http:")),
                    moved.copy(filename = moved.filename!!.replace("NTb", "Other")),
                    moved.copy(sourceInstallation = SourceInstallation())))
                    assertTrue(select(from, bad, manual = manual, reading = kids).isEmpty())
                for (bad in listOf(good.copy(title = "NSFW"), good.copy(title = "[TB+] 1080p CAM"),
                    good.copy(title = "1080p"), good.copy(sourceInstallation = SourceInstallation()),
                    good.copy(bingeGroup = "another"), good.copy(filename = good.filename!!.replace("NTb", "Other"))))
                    assertTrue(select(from, bad, manual = manual, reading = kids).isEmpty())
            }
            assertEquals(listOf(from), select(good, from, manual = ManualEpisodeTarget(first) { true },
                origin = next, selected = first, reading = kids))
        }
    }

    @Test fun aChildKeepsTheSameInstallationAndTeamWhenOnlyTheGroupLanguageLabelChanges() {
        val kids = prefs.copy(isKids = true)
        val family = "addon.id|1080p|WEB-DL"
        for (add in listOf(false, true)) for (manual in listOf(null, pick)) {
            val origin = row(1, group = if (add) family else "$family|English")
            val target = row(2, group = if (add) "$family|English" else family)
            assertEquals(listOf(target), select(origin, target, reading = kids, manual = manual))
            assertTrue(select(origin, target, reading = kids, manual = manual, prepare = true).isEmpty())
            val relay = target.copy(url = target.url!!.replace("media.invalid", "other.invalid"))
            assertEquals(listOf(relay), select(origin, relay, reading = kids, manual = manual))
            for (bad in listOf(relay.copy(url = relay.url!!.replace("https:", "http:")),
                relay.copy(url = relay.url!!.replace("other.invalid", "other.invalid:8443")),
                target.copy(bingeGroup = "$family|German"), target.copy(description = "Lang: de"),
                target.copy(title = "1080p NSFW"), target.copy(sourceInstallation = SourceInstallation()),
                row(2, target.filename!!.replace("-NTb", "-Other"), group = target.bingeGroup!!)))
                assertTrue(select(origin, bad, reading = kids, manual = manual).isEmpty())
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
                // An unconfirmed change of country is unsafe in either direction.
                // A lone year on a regular episode is weaker than an exact spelling.
                val unqualified = if (inFile && version.first().isLetter()) emptyList() else listOf(plain)
                assertEquals(case, unqualified, select(from, wrong, plain, manual = manual))
                val expected = if (other.first().isLetter()) emptyList() else listOf(wrong)
                assertEquals(case, expected, select(row(1), wrong, manual = manual))
                assertEquals(case, plain, select(row(1), wrong, plain, manual = manual).firstOrNull())
            }
    }

    @Test fun bracketedReleasesWithTheSameNamedEpisodeCanChangeTeamWithoutASourceTag() {
        val before = first.copy(id = "series:4:5", season = 4, episode = 5)
        val after = next.copy(id = "series:4:6", season = 4, episode = 6)
        val show = detail.copy(name = "Dr. Stone", videos = listOf(before, after))
        val group = "agg|1080p|WEB-DL|English"
        fun file(n: Int, name: String) = row(n, name, key = name, group = group).copy(
            url = "https://media.invalid/d/" + java.net.URLEncoder.encode(name, "UTF-8").replace("+", "%20"))
        val origin = file(5, "[SubsPlease] Dr. Stone S4 - 05 (1080p) [AB12CD34].mkv")
        val other = file(6, "[Erai-raws] Dr. Stone S4 - 06 [1080p CR WEB-DL AVC AAC][MultiSub][0F0F1235].mkv")
        val same = file(6, "[SubsPlease] Dr. Stone S4 - 06 (1080p) [AB12CD35].mkv")
        for (manual in listOf(null, ManualEpisodeTarget(after) { true })) {
            fun available(vararg rows: StreamSource) = select(origin, *rows, manual = manual, meta = show,
                origin = before, selected = after)
            assertEquals(listOf(other), available(other))
            assertEquals(same, available(other, same).firstOrNull())
            val name = requireNotNull(other.filename)
            for (bad in listOf(other.copy(bingeGroup = "another"), other.copy(sourceInstallation = SourceInstallation()),
                other.copy(filename = name.replace("1080p", "720p")),
                other.copy(filename = name.replace("Stone", "Wrong")),
                other.copy(filename = name.replace("06 ", "07 ")))) assertTrue(available(bad).isEmpty())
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

    @Test fun translatedAudioFieldsCannotLetAnotherTeamChangeTheHeardLanguage() {
        for (group in listOf("addon.id|1080p|WEB-DL", "addon.id|1080p|WEB-DL|English")) {
            val from = row(1, group = group)
            val same = row(2, group = group)
            val other = row(2, same.filename!!.replace("-NTb", "-FLUX"), group = group)
            for (manual in listOf(null, pick)) {
                for (label in listOf("Sprache: de", "Lang: de", "Lang: it", "Langue: fr", "Idioma: es", "Lingua: it")) {
                    val wrong = other.copy(description = label)
                    assertTrue(label, select(from, wrong, manual = manual).isEmpty())
                    val matching = same.copy(description = label)
                    if (!group.endsWith("English"))
                        assertEquals(label, listOf(matching), select(from, matching, manual = manual))
                    assertTrue(select(from, matching, manual = manual, reading = prefs.copy(preferredAudioOnly = true)).isEmpty())
                }
                for (label in listOf("Sprache: en", "Lang: de / en", "Langue: en | Subtitles: fr", "Proxied: no")) {
                    val offered = other.copy(description = label)
                    assertEquals(label, listOf(offered), select(from, offered, manual = manual))
                }
            }
        }
    }

    @Test fun aRepeatedGroupLabelOnlyLosesWeightWhenTheHeardTrackContradictsIt() {
        val strict = prefs.copy(preferredAudioOnly = true)
        for (manual in listOf(null, pick)) for (proxy in listOf(false, true)) {
            fun member(n: Int, language: String, team: String = "NTb"): StreamSource {
                val r = delivered(n, proxy, team)
                return r.copy(bingeGroup = r.bingeGroup + "|" + language, filename = r.filename!!.replace("NTb", team),
                    url = r.url!!.replace("NTb", team), nativePlaybackToken = team + language + n)
            }
            val from = member(1, "French")
            val same = member(2, "French")
            val other = member(2, "English", "FLUX")
            val heard = member(2, "English").let { row ->
                row.copy(url = row.url!!.replace("_NTb-", "_Eng-"), nativePlaybackToken = "English2")
            }
            fun first(vararg rows: StreamSource, source: StreamSource = from, reading: SourcePrefsSnapshot = prefs) =
                select(source, *rows, manual = manual, reading = reading).firstOrNull()
            assertEquals(same, first(other, same))
            assertEquals(same, first(same, other))
            assertEquals(heard, first(other, same, heard))
            assertEquals(other, first(same, other, reading = strict))
            assertTrue(first(same, reading = strict) == null)
            val dub = same.copy(description = "Audio: French")
            assertEquals(other, first(dub, other))
            assertEquals(dub, first(dub))
            assertEquals(other, first(same, other, source = member(1, "English")))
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
            "House" to listOf("House M.D. S01"), "The Office (US)" to listOf("The Office USA S01"),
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
        val pack = nextFile.copy(description = "Test Series S02\n" + nextFile.filename)
        assertEquals(listOf(pack), select(original, pack))
        for (contradiction in listOf("Test Series UK S01", "Test Series S02E02", "Other S01E02", "Title: Other Show S01E02",
            "Test Series S01E03", "Test Series UK (2019) S01", "Other Show S01E03 1080p WEB-DL", "Other Show S01 720p"))
            assertTrue(contradiction, select(original, nextFile.copy(description = "$contradiction\n" + nextFile.filename)).isEmpty())
        val translated = nextFile.copy(description = "Scissione S01\n" + nextFile.filename)
        val english = translated.copy(description = translated.description + "\nAudio: English")
        val unknown = row(2, key = "other-copy")
        assertEquals(english, select(original, unknown, english).first())
        assertEquals(unknown, select(original, translated, unknown).first())
        assertEquals(1, select(original, translated.copy(url = "https://media.invalid/files/opaque2")).size)
        assertTrue(select(original, translated.copy(description = translated.description + "\nAudio: French"),
            reading = prefs.copy(preferredAudioOnly = true)).isEmpty())
        val us = detail.copy(name = "Test Series (US)")
        assertEquals(1, select(original, nextFile.copy(description = "Test Series USA S01"), meta = us).size)
        val withoutProof = row(2, "Test.Series.S01E02.1080p.WEB-DL.mkv", "weak").copy(description = "Other Show S01")
        assertEquals(nextFile, select(original, withoutProof, nextFile).first())
        assertEquals(listOf(withoutProof), select(original, withoutProof))
        assertTrue(missing.toString(), missing.isEmpty())
    }

    @Test fun anInlinePackFolderCannotOverrideTheMembersQualityOrChangeItsIdentity() {
        val missing = mutableSetOf<String>()
        val original = row(1)
        val wanted = row(2)
        for (separator in listOf("/", "\\", " | ", " > ", " → ", " ➡️ ", " - ")) {
            for (manual in listOf(null, pick)) {
                fun sent(folder: String, file: StreamSource = wanted) = file.copy(description = "📁 $folder$separator" + file.filename)
                for (title in listOf("Test.Series.S01.1080p.WEB-DL.DDP5.1.H.264-NTb", "Test Series S01 1080p WEB-DL",
                    "Test Series S01 720p WEB-DL", "Test Series S01 1080p BluRay")) {
                    val offered = sent(title)
                    if (select(original, offered, manual = manual) != listOf(offered) ||
                        select(sent(title, original), offered, manual = manual) != listOf(offered)) missing += title + separator
                }
                for (wrong in listOf("Test Series S02 1080p WEB-DL", "Test Series S01E03 1080p WEB-DL",
                    "Test Series UK S01 1080p WEB-DL",
                    "Test Series S01 1080p WEB-DL-FLUX", "Test Series S01 1080p WEB-DL/sample.mkv"))
                    assertTrue(wrong + separator, select(original, sent(wrong), manual = manual).isEmpty())
            }
        }
        assertTrue(missing.toString(), missing.isEmpty())
    }

    @Test fun aDisplayedSeasonRangeOrListCannotContradictTheNumberedMember() {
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
                    "Test Series S01, S03")) test(heading, true)
                for (heading in listOf("Test Series S03-S01", "Test Series S01E03", "Test Series UK S01-S03",
                    "Test Series UK S04-S06", "Test Series S04-S06 720p")) test(heading, false)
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
            "api/v1/debrid/playback/config/-/FHBlQSm@", "api/v1/proxy/e.SYNTHETIC@", "api/v1/proxy/SYNTHETIC@", "media")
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
        val proxy = file(1, "api/v1/proxy/SYNTHETIC@")
        for (badProxy in listOf(file(2, "api/v1/proxy/SYNTHETIC@", "$owner:7777"),
            file(2, "api/v1/proxy/SYNTHETIC@", "other.example.org"), file(3, "api/v1/proxy/SYNTHETIC@"),
            file(2, "api/v1/proxy/SYNTHETIC@?redirect=true"), file(2, "api/v1/proxy/second/target"),
            file(2, "api/v1/proxy/some.mkv"), file(2, "api/v1/proxy/SYNTHETIC@").copy(filename = null)))
            if (offer(proxy, badProxy).isNotEmpty()) mistakes += "proxy"
        for (host in listOf("100.64.0.1:3000", "100.127.255.254:3000")) {
            for (path in listOf("media", "api/v1/debrid/playback/config/-/FHBlQSm@")) {
                val prior = file(1, path, host)
                val wanted = file(2, path, host)
                if (offer(prior, wanted) != listOf(wanted) || offer(prior, file(3, path, host)).isNotEmpty() ||
                    offer(prior, file(2, path, "100.64.1.1:3000")).isNotEmpty()) mistakes += "home $host"
            }
        }
        for (host in listOf("100.63.255.255:3000", "100.128.0.1:3000"))
            if (offer(file(1, "media", host), file(2, "media", host)).isNotEmpty()) mistakes += "public $host"
        for (unsafe in listOf("127.0.0.1", "localhost", "169.254.1.1", "0.0.0.0", "192.0.2.1", "224.0.0.1"))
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

    @Test fun onlyKnownEncryptedRouteComponentsMayHideShortLanguageOrOrdinalFragments() {
        val missed = mutableSetOf<String>()
        fun member(n: Int, path: String) = row(n, route = path)
        for (code in listOf("aaaaaaaaaa_CY_bbbbbbbb", "abcdefghijk-SE-abcdefghij", "ab_" + "h".repeat(40),
            "mY_" + "b".repeat(20), "sn_" + "y".repeat(20), "mo-" + "g".repeat(37))) {
            for (route in listOf("api/v1/proxy/e.$code.$stamp", "api/v1/debrid/playback/$code/-/$stamp",
                "api/v1/debrid/playback/$stamp/-/$code/$stamp")) {
                val origin = member(1, route)
                val target = member(2, route)
                for (strict in listOf(true, false)) for (manual in listOf(null, pick)) {
                    val reading = prefs.copy(preferredAudioOnly = strict)
                    if (select(origin, target, manual = manual, reading = reading) != listOf(target)) missed += code
                    if (select(origin, member(3, route), manual = manual, reading = reading).isNotEmpty()) missed += "wrong file"
                    if (select(origin, target.copy(url = target.url + "?episode=3"), manual = manual,
                            reading = reading).isNotEmpty()) missed += "wrong query"
                }
                if (select(target, origin, origin = next, selected = first, manual = ManualEpisodeTarget(first) { true }) !=
                    listOf(origin)) missed += "previous $code"
            }
        }
        val from = row(1)
        for (folder in listOf("api/v1/debrid/playback/config/-/S01E03", "api/v1/debrid/playback/config/-/Sample",
            "normal/aaaaaaaaaaaaaaaaaaaa_S01E03", "api/v1/proxy/e.ABC.S01E03", "api/v1/debrid/playback/S03/E04"))
            assertTrue(folder, select(from, member(2, folder)).isEmpty())
        assertTrue(missed.toString(), missed.isEmpty())
    }

    @Test fun supplementHeadingsLoseToTheEpisodeWithoutPenalisingActualSeriesNamesOrSeasonPacks() {
        val missed = mutableSetOf<String>()
        for (anime in listOf(false, true)) {
            val show = if (anime) "Dandadan" else "Test Series"
            val catalog = detail.copy(name = show)
            fun file(n: Int, key: String): StreamSource {
                val member = if (anime) "[Crew] Dandadan - 0$n [1080p][HEVC].mkv" else row(n).filename!!
                val encoded = java.net.URLEncoder.encode(member, "UTF-8").replace("+", "%20")
                return row(n, member, key, group = "watched").copy(url = "https://media.invalid/files/$key/$encoded")
            }
            val before = file(1, "before")
            val plain = file(2, "plain")
            assertEquals("base $show", listOf(plain), select(before, plain, meta = catalog))
            for (manual in listOf(null, pick)) for (strict in listOf(true, false)) for (prepare in listOf(false, true)) {
                if (prepare && manual != null) continue
                for (heading in listOf("$show OVA", "OVA 2", "$show Movie", "Specials", "NCED", "$show Special Episode",
                    "Bonus", "OAD 1", "$show NCOP", "Special 01")) {
                    val extra = file(2, "extra").copy(description = heading)
                    if (select(before, extra, plain, manual = manual, meta = catalog, prepare = prepare,
                            reading = prefs.copy(preferredAudioOnly = strict)).firstOrNull() != plain) missed += heading
                }
            }
        }
        for (name in listOf("Special Ops Lioness", "Special A", "Movie Night", "Test Series")) {
            fun file(n: Int, key: String, team: String = "NTb") = row(n, row(n).filename!!
                .replace("Test.Series", name.replace(' ', '.')).replace("NTb", team), key)
            for (heading in listOf("$name S01 + Specials", "Special Edition", "Movie | Series", name)) {
                val wanted = file(2, "kept").copy(description = heading)
                if (select(file(1, "from"), file(2, "alt", "FLUX"), wanted,
                        meta = detail.copy(name = name)).firstOrNull() != wanted) missed += heading
            }
        }
        assertTrue(missed.toString(), missed.isEmpty())
    }

    @Test fun aKnownEditionYearPreservesTeamPriorityButAnUnconfirmedRemakeOrCountryDoesNot() {
        val failures = mutableSetOf<String>()
        for (manual in listOf(null, pick)) for (strict in listOf(true, false)) {
            val watch = row(1)
            val plain = row(2)
            val rival = row(2, plain.filename!!.replace("-NTb", "-FLUX"), key = "another")
            val otherAudio = row(2, key = "French1").copy(description = "Audio: French")
            val meta = detail.copy(releaseInfo = "2022–2025")
            fun choose(from: StreamSource, vararg rows: StreamSource) = select(from, *rows, manual = manual, meta = meta,
                reading = prefs.copy(preferredAudioOnly = strict)).firstOrNull()
            fun marked(n: Int, tag: String) = row(n, row(n).filename!!.replace("Series.", "Series.$tag."))
            fun headed(n: Int, tag: String) = row(n).copy(description = "Test Series ($tag) S01E0$n")
            for (tag in listOf("2021", "2022", "2023")) {
                for (offered in listOf(marked(2, tag), headed(2, tag), headed(2, "2022-2025"))) {
                    if (choose(watch, rival, offered) != offered) failures += "team $tag"
                    if (choose(watch, otherAudio, offered) != offered) failures += "audio $tag"
                }
                if (choose(headed(1, "2022"), headed(2, tag)) == null) failures += "year $tag"
                if (choose(marked(1, "2022"), headed(2, tag)) == null) failures += "file heading $tag"
            }
            if (choose(marked(1, "2022"), marked(2, "2023")) != null) failures += "two different file years"
            if (choose(marked(1, "2022"), rival, plain) != plain) failures += "one sided year"
            for (tag in listOf("UK", "AU", "1998", "2001-2008")) {
                if (choose(watch, headed(2, tag)) != null) failures += "wrong heading $tag"
                if (choose(watch, marked(2, tag), rival) != rival) failures += "unconfirmed file $tag"
            }
            if (choose(headed(1, "UK"), headed(2, "UK")) == null) failures += "matching country"
            if (choose(headed(1, "US"), headed(2, "UK")) != null) failures += "countries"
            for (seasonLabel in listOf("S01", "S01E02")) {
                val focus = marked(2, "US")
                val confirmed = focus.copy(description = "Test Series (2022) $seasonLabel")
                if (choose(marked(1, "US"), confirmed) != confirmed) failures += "heading year and file region"
                if (choose(marked(1, "US"), focus.copy(description = "Test Series (2001) $seasonLabel")) != null)
                    failures += "other year with region"
            }
        }
        assertTrue(failures.toString(), failures.isEmpty())
    }

    @Test fun trustTheNumberedMemberBeforeUnfamiliarHeadingsButRespectSeasonAndTitleConflicts() {
        val failures = mutableSetOf<String>()
        fun file(n: Int, series: String = "Test.Series", team: String = "-NTb", id: String = "file$n") =
            row(n, "$series.S01E0$n.1080p.WEB-DL.HEVC$team.mkv", id)
        for (manual in listOf(null, pick)) for (strict in listOf(true, false)) {
            val reading = prefs.copy(preferredAudioOnly = strict)
            fun expect(from: StreamSource, offered: StreamSource, label: String, kids: Boolean = false,
                       catalog: String = detail.name, wanted: Boolean = true) {
                val result = select(from, offered, manual = manual, meta = detail.copy(name = catalog),
                    reading = reading.copy(isKids = kids))
                if ((result == listOf(offered)) != wanted) failures += label
            }
            for (line in listOf("Test Series S01 (Season 1)", "Test Series Season 1 Complete S01", "Season 1 (S01)",
                "Test Series Season 2 (S02)", "Test Series S02 & S03", "Test Series S03~S04",
                "Test Series S01 and S02", "Test Series S01 & S02 & S03", "Test Series S01~S03",
                "Test Series (Apple TV+) S01", "Scissione S01", "Test Series MULTi S01", "Test Series iNTERNAL S01",
                "Test Series The Complete Season 1", "Test Series S01 | Test.Series.S01.1080p.WEB-DL",
                "Test Series (Apple TV+) S01E02", "WEB-DL • S01E02")) {
                val offer = file(2).copy(description = line)
                expect(file(1), offer, line)
                expect(file(1), offer, "kids $line", kids = true)
                if (!line.endsWith("S01E02")) expect(file(1).copy(description = line), offer, "both $line")
            }
            for ((series, catalog) in listOf("House.M.D" to "House", "Shingeki.no.Kyojin" to "Attack on Titan",
                "La.Casa.de.Papel" to "Money Heist", "Marvels.Daredevil" to "Daredevil", "Andor" to "Star Wars Andor")) {
                for (header in listOf("$catalog S01", "$catalog S01E02"))
                    expect(file(1, series), file(2, series).copy(description = header), header, catalog = catalog)
            }
            for (team in listOf("-FLUX", "")) {
                val weak = file(2, team = team, id = "unusual").copy(description = "Test Series (Apple TV+) S01")
                expect(file(1), weak, "alternate $team")
                val clean = file(2, team = "-Other", id = "clean")
                if (select(file(1), weak, clean, manual = manual, reading = reading).firstOrNull() != clean)
                    failures += "unfamiliar order $team"
            }
            for (heading in listOf("Test Series S02 & S03 720p", "Test Series UK S03~S04",
                "Other Show S02E03", "Test Series S02E02", "Title: Other Show S01E02", "Test Series UK S01E02"))
                expect(file(1), file(2).copy(description = heading), "wrong $heading", wanted = false)
        }
        assertTrue(failures.toString(), failures.isEmpty())
    }

    @Test fun anInlineFolderCanOmitReleaseTagsButNeverContradictTheNumberedFile() {
        val failures = mutableSetOf<String>()
        val before = row(1)
        val target = row(2)
        for (manual in listOf(null, pick)) for (separator in listOf("/", " ┈➤ ", " ➜ ", " ⤷ ", " ⟶ ", " ➡️ ")) {
            fun sent(folder: String, row: StreamSource) = row.copy(description = "📁 $folder$separator" + row.filename)
            for (folder in listOf("Test Series", "Test Series S01", "Test Series S01 1080p", "Test Series S01 WEB-DL",
                "Test Series/Season 1", "Test.Series.S01.COMPLETE", "Test Series S01-S04", "Test Series S01 1080p WEB-DL",
                "Test Series S01 720p", "Test Series S01 BluRay")) {
                val offered = sent(folder, target)
                if (select(sent(folder, before), offered, manual = manual) != listOf(offered)) failures += folder + separator
            }
            for (wrong in listOf("Other Show", "Trailers", "Extras", "Test Series Extras", "Test Series S02",
                "Test Series S01 1080p WEB-DL-FLUX",
                "Test Series S01E03", "Test Series/Other Show", "Test Series UK S01", "Test Series/Season 2"))
                if (select(before, sent(wrong, target), manual = manual).isNotEmpty()) failures += "wrong $wrong"
        }
        assertTrue(failures.toString(), failures.isEmpty())
    }

    @Test fun unknownBadgesDoNotNameATrackOrOverrideAConfirmedProvider() {
        val missed = mutableSetOf<String>()
        val plain = row(2, key = "other").copy(title = "1080p")
        for (manual in listOf(null, pick)) for (strict in listOf(true, false)) {
            val reading = prefs.copy(preferredAudioOnly = strict)
            fun choose(from: StreamSource, vararg offered: StreamSource) =
                select(from, *offered, manual = manual, reading = reading).firstOrNull()
            for (marker in listOf("ED", "DB", "PP", "ST", "OC", "XY")) for (bolt in listOf("⚡", " ⚡️", "")) {
                val badge = "[$marker$bolt] 1080p"
                val current = row(1).copy(title = badge)
                val before = row(1).copy(title = "1080p")
                val target = row(2).copy(title = badge)
                if (choose(current, target) != target || choose(current, plain) != plain ||
                    choose(before, target) != target) missed += badge
            }
            for ((a, b) in listOf("TB" to "AD", "TB" to "RD", "ED" to "DB", "PP" to "ST", "OC" to "TB")) {
                val before = row(1).copy(title = "[$a⚡] 1080p")
                if (choose(before, row(2).copy(title = "[$b⚡] 1080p")) != null) missed += "$a vs $b"
                if (choose(before, row(2).copy(title = "[$a⚡] [$b⚡] 1080p")) != null) missed += "$a and $b"
            }
        }
        assertTrue(missed.toString(), missed.isEmpty())
    }

    @Test fun aSubtitleFieldCannotNameOrContradictARealSpokenTrack() {
        val missed = mutableSetOf<String>()
        val plain = row(2)
        val other = row(2, plain.filename!!.replace("-NTb", "-FLUX"), "different")
        for (manual in listOf(null, pick)) for (strict in listOf(true, false)) {
            fun choose(from: StreamSource, vararg offered: StreamSource) =
                select(from, *offered, manual = manual, reading = prefs.copy(preferredAudioOnly = strict)).firstOrNull()
            for (marker in listOf("💬", "📝", "📜", "CC", "🔤", "💬 |", "SUBS:")) {
                for ((audio, sub) in listOf("English 5.1" to "French", "EN" to "FR", "ENG" to "FRE",
                    "English" to "French")) {
                    val line = "🔊 $audio | $marker $sub"
                    val right = plain.copy(description = line)
                    val foreign = plain.copy(description = "🔊 $sub | $marker $audio")
                    if (choose(row(1).copy(description = line), other, right) != right) missed += "wanted $line"
                    if (choose(row(1), foreign, other) != other) missed += "order $line"
                    if (choose(row(1), foreign) != foreign.takeUnless { strict }) missed += "only $line"
                }
            }
            for (line in listOf("🔊 English • French", "🔊 English French", "🎧 FR · EN", "🔊 English\n💬 French",
                "💬 French | Audio: English")) {
                val right = plain.copy(description = line)
                if (choose(row(1), right) != right) missed += line
            }
        }
        assertTrue(missed.toString(), missed.isEmpty())
    }

    @Test fun aKnownForeignFlagOnlyWinsAsTheFinalNonStrictChoice() {
        val missed = mutableSetOf<String>()
        val plain = row(2)
        val rival = row(2, plain.filename!!.replace("-NTb", "-FLUX"), "another")
        for ((language, symbols) in mapOf("en" to "🇨🇦 🇦🇺 🇳🇿 🇮🇪", "pl" to "🇵🇱", "pt" to "🇵🇹", "es" to "🇲🇽 🇦🇷",
            "nl" to "🇳🇱", "sv" to "🇸🇪", "uk" to "🇺🇦", "el" to "🇬🇷", "hu" to "🇭🇺", "zh" to "🇨🇳 🇹🇼",
            "sr" to "🇷🇸", "hr" to "🇭🇷", "bg" to "🇧🇬", "th" to "🇹🇭")) for (flag in symbols.split(' ')) {
            for (strict in listOf(true, false)) {
                val offered = plain.copy(description = flag)
                val from = row(1).copy(description = flag)
                val reading = prefs.copy(preferredAudioOnly = strict, audioLanguages = listOf(language))
                if (select(from, rival, offered, reading = reading, hearing = language).firstOrNull() != offered)
                    missed += "match $flag"
                if (language != "en") {
                    val english = reading.copy(audioLanguages = listOf("en"))
                    if (select(row(1), offered, rival, reading = english).firstOrNull() != rival) missed += "order $flag"
                    if (select(row(1), offered, reading = english).firstOrNull() != offered.takeUnless { strict })
                        missed += "strict=$strict $flag"
                }
            }
        }
        for (uncertain in listOf("🇧🇪", "🇨🇭", "🇪🇺")) {
            val target = plain.copy(description = uncertain)
            if (select(row(1), rival, target, reading = prefs.copy(preferredAudioOnly = true)).firstOrNull() != target)
                missed += uncertain
        }
        assertTrue(missed.toString(), missed.isEmpty())
    }

    @Test fun isolatedEpisodeAndFolderClaimsCannotContradictTheMemberOrSelectASupplement() {
        val candidate = row(2)
        val missed = mutableSetOf<String>()
        val from = row(1)
        val labels = listOf("S01 • E03", "🎬 Test Series 🍂 S01 🎞️ E03", "S01 • E02-E03",
            "Test Series (1999)/" + candidate.filename, "📁 Test Series UK/" + candidate.filename)
        for (manual in listOf(null, pick)) for (prepare in listOf(false, true)) {
            if (manual != null && prepare) continue
            fun choose(vararg values: StreamSource) = select(from, *values, manual = manual, prepare = prepare)
            for (heading in labels) if (choose(candidate.copy(description = heading)).isNotEmpty()) missed += heading
            for (heading in listOf("S01 • E02", "🎬 Test Series 🍂 S01 🎞️ E02")) {
                if (choose(candidate.copy(description = heading)).isEmpty()) missed += heading
            }
            for (extra in listOf("Behind.the.Scenes", "Deleted.Scenes", "Featurette", "Interview", "Inside.the.Episode",
                "Previously.On", "Sneak.Peek", "Bloopers")) {
                val clip = row(2, candidate.filename!!.replace("1080p", "$extra.1080p"), "clip")
                if (choose(clip, candidate).firstOrNull() != candidate) missed += extra
                if (extra in listOf("Behind.the.Scenes", "Deleted.Scenes", "Featurette") &&
                    choose(clip).isNotEmpty()) missed += "lone $extra"
            }
        }
        assertTrue(missed.toString(), missed.isEmpty())
    }

    @Test fun anAbsoluteEpisodeMustNotBeSubstitutedByASpecialOrAReleaseForAnotherYear() {
        val catalog = detail.copy(name = "Dandadan")
        fun file(n: Int, year: String = ""): StreamSource {
            val member = "[Crew] Dandadan$year - 0$n [1080p][HEVC].mkv"
            val encoded = java.net.URLEncoder.encode(member, "UTF-8").replace("+", "%20")
            return row(n, member, group = "watched").copy(url = "https://media.invalid/files/$encoded")
        }
        val from = file(1)
        val plain = file(2)
        for (manual in listOf(null, pick)) {
            assertEquals(listOf(plain), select(from, plain, meta = catalog, manual = manual))
            assertTrue(select(from, file(2, " 2024"), meta = catalog, manual = manual).isEmpty())
            for (heading in listOf("Movie", "Special", "OVA 2", "ONA", "OAD", "Specials", "🎬 Movie", "Dandadan OVA",
                "Dandadan Movie", "NCOP", "Creditless", "Type: OVA")) {
                val extra = plain.copy(description = heading + "\n" + plain.filename)
                assertTrue(heading, select(from, extra, meta = catalog, manual = manual).isEmpty())
            }
        }
    }

    @Test fun aRepeatedNumberedHeadingProvesOnlyTheMatchingNamedFile() {
        val missed = mutableSetOf<String>()
        fun offer(n: Int, separator: String, prefix: String): StreamSource {
            val value = row(n)
            return value.copy(description = "📂 " + prefix.replace("00", "0$n") + separator + value.filename)
        }
        for (manual in listOf(null, pick)) for (separator in listOf(" • ", " | ", " ┈➤ ", "/", "📁 /", " → ")) {
            for (prefix in listOf("Test Series S01E00 1080p", "Test.Series.S01E00.1080p.WEB-DL.DDP5.1.H.264-NTb",
                "S01E00", "Test Series (2022) S01E00 1080p WEB-DL", "[TGx] Test Series S01E00 1080p")) {
                val from = offer(1, separator, prefix)
                val right = offer(2, separator, prefix)
                if (select(from, right, manual = manual) != listOf(right)) missed += prefix + separator
            }
            for (wrong in listOf("Other Show S01E02", "Test Series S01E03", "Test Series S02E02",
                "Test Series UK S01E02", "Test Series S01E02 720p", "Test.Series.S01E02.1080p.WEB-DL.H.264-FLUX")) {
                if (select(row(1), offer(2, separator, wrong), manual = manual).isNotEmpty()) missed += wrong
            }
        }
        assertTrue(missed.take(12).toString(), missed.isEmpty())
    }

    @Test fun aUsenetPostingMayUseSpacesForTheCodecAndChannelSeparators() {
        val episode = DebridResolver.Episode(2, 7)
        val release = "Show S02E07 1080p AMZN WEB-DL DDP5 1 H 264-NTb"
        assertTrue(WatchedRelease.completeEpisodeRelease(release, episode))
        for (other in listOf("S02E08", "S02E07 08", "S02E07 Part 2", "S02E07 sample", "S02E07E08"))
            assertFalse(other, WatchedRelease.completeEpisodeRelease(release.replace("S02E07", other), episode))
    }

    @Test fun aPackHeadingCannotChangeAPositiveMemberIntoADifferentRelease() {
        val meta = detail.copy(releaseInfo = "2008-2013")
        val misses = mutableSetOf<String>()
        fun accepts(heading: String, manual: ManualEpisodeTarget?): Boolean {
            val named = row(2)
            val candidate = named.copy(description = "$heading\n${named.filename}")
            return select(row(1), candidate, manual = manual, meta = meta).firstOrNull() === candidate
        }
        for (manual in listOf(null, pick)) {
            for (label in listOf("Test Series (2008-2013) S01-S05 1080p BluRay x265-TEAM",
                "Test Series S01-S05 + Extras (1080p WEB-DL x265 Silence)",
                "Test Series (TV Series) S01-S02 1080p WEB-DL",
                "Test Series TV Series Seasons 1-2", "Test Series (An Alternate Title) S01-S02 1080p WEB-DL",
                "Test Series The Complete Series", "Test Series S01-S05 1080p [Bloopers]",
                "Test Series S01-S02 1080p WEB-DL x265-Other", "Test Series S01-S03 (Batch)")) {
                if (!accepts(label, manual)) misses += label
            }
            for (label in listOf("Test Series S02-S05", "Test Series S02-S05 + Extras"))
                if (!accepts(label, manual)) misses += label
            for (label in listOf("Test Series (1999) S01-S02", "Test Series S01-S05 720p", "Test Series S01E03",
                "Test Series S01-S05\nAudio: German\nTest Series S01E03")) {
                if (accepts(label, manual)) misses += "wrong $label"
            }
        }
        assertTrue(misses.joinToString(), misses.isEmpty())
    }

    @Test fun aSeasonPackCreditDoesNotVetoTheSelectedEpisodeFile() {
        val from = row(1).copy(videoSize = 1_400_000_000L)
        val clip = row(2, row(2).filename!!.replace(".1080p", ".Interview.1080p"), "clip")
            .copy(videoSize = 150_000_000L)
        val other = row(2, row(2).filename!!.replace("NTb", "FLUX"), "other")
        for (manual in listOf(null, pick)) for (only in listOf(false, true)) {
            val reading = prefs.copy(preferredAudioOnly = only)
            fun first(heading: String) = select(from, other, clip, row(2).copy(description = heading,
                videoSize = 1_400_000_000L), manual = manual, reading = reading).firstOrNull()?.filename
            for (heading in listOf("Test Series S01 1080p WEB-DL x265-Ghost", "Test Series S02 1080p WEB-DL x265-Ghost",
                "Test.Series.S01.1080p.ATVP.WEB-DL.DDP5.1.x265-Ghost"))
                assertEquals(heading, row(2).filename, first(heading))
            for (wrong in listOf("Other Series S01 1080p WEB-DL x265-Ghost",
                "Test Series S02 720p WEB-DL x265-Ghost", "Test.Series.S01E02.1080p.WEB-DL.x265-Ghost",
                "Test.Series.S01E03.1080p.WEB-DL.x265-NTb"))
                assertNotEquals(wrong, row(2).filename, first(wrong))
        }
    }

    @Test fun technicalCreditsIdentifyTeamsAndTheEpisodeTitleCanBeAHeading() {
        val failures = mutableSetOf<String>()
        fun file(n: Int, team: String, title: String): StreamSource {
            val member = "Test Series - S01E0$n - $title (1080p WEB-DL x265 $team).mkv"
            return row(n, member, "$team$n").copy(url = "https://media.invalid/files/$team/$n/" +
                java.net.URLEncoder.encode(member, "UTF-8").replace("+", "%20"))
        }
        val prior = file(1, "Ghost", "First")
        val alternate = file(2, "Silence", "Second")
        for (heading in listOf("Title: Second", "Second S01E02", "Show: Test Series S01E02", "Test Series S01",
            "Original / Test Series S01", "1.4 GB | Season 1")) for (manual in listOf(null, pick)) {
            val wanted = file(2, "Ghost", "Second").copy(description = heading)
            if (select(prior, alternate, wanted, manual = manual).firstOrNull() != wanted) failures += heading
        }
        assertTrue(failures.toString(), failures.isEmpty())
    }

    @Test fun aYearOnTheSeriesNameNeverDeclaresAudioByItself() {
        val failures = mutableSetOf<String>()
        for (show in listOf("Russian Doll", "Dutch", "The Spanish Princess", "DAN DA DAN", "Korean Odyssey")) {
            fun file(n: Int) = row(n, row(n).filename!!.replace("Test.Series", show.replace(' ', '.')))
                .copy(description = "🎬 $show (2019) 🍂 S01 🎞️ E0$n\n🎧 DD+ 🔊 5.1 🗣️ 🇬🇧")
            val meta = detail.copy(name = show)
            for (manual in listOf(null, pick)) {
                fun selectOne(a: StreamSource) = select(file(1), a, manual = manual, meta = meta,
                    reading = prefs.copy(preferredAudioOnly = true))
                if (selectOne(file(2)).isEmpty()) failures += show
                if (selectOne(file(2).copy(description = "$show (2019) S01\nAudio: French")).isNotEmpty())
                    failures += "French $show"
            }
        }
        assertTrue(failures.toString(), failures.isEmpty())
    }

    @Test fun creditedFilesKeepTheRealTeamAndDoNotTreatTheShowOrTitleAsSpokenAudio() {
        val failures = mutableSetOf<String>()
        val reading = prefs.copy(preferredAudioOnly = true)
        for (show in listOf("The Russian Doll", "Test Series")) {
            fun member(n: Int, caption: String): StreamSource {
                val file = row(n).filename!!.replace("Test.Series", show.replace(" ", "."))
                    .replace("1080p", "$caption.1080p")
                return row(n, file).copy(description = "$show S01 1080p WEB-DL\n$file")
            }
            val meta = detail.copy(name = show)
            for (manual in listOf(null, pick)) {
                val from = member(1, "First")
                for (title in listOf("The.Danish.Girl", "Part.II", "The.Russian.Job", "Three.Days.In.May")) {
                    val nextFile = member(2, title)
                    if (select(from, nextFile, manual = manual, meta = meta, reading = reading) != listOf(nextFile))
                        failures += "$show $title"
                }
                for (foreign in listOf("FRENCH", "French.German", "Audio.CZ", "DANISH")) {
                    if (select(from, member(2, foreign), manual = manual, meta = meta, reading = reading).isNotEmpty())
                        failures += "voice $foreign"
                }
            }
        }
        assertTrue(failures.toString(), failures.isEmpty())
    }

    @Test fun aDisplayCreditOrSiteDoesNotReplaceAFileCreditOrDisproveTheEpisode() {
        val failures = mutableSetOf<String>()
        val meta = detail.copy(name = "Dandadan")
        fun file(n: Int, team: String): StreamSource {
            val file = "[$team] Dandadan - S01E0$n.mkv"
            val key = team + n
            return row(n, file, key).copy(url = "https://media.invalid/files/$key/" +
                java.net.URLEncoder.encode(file, "UTF-8").replace("+", "%20"))
        }
        for (manual in listOf(null, pick)) for (label in listOf("[EMBER] Dandadan (Season 1) [1080p][HEVC x265 10bit]",
            "[Judas] Dandadan (Season 1) [1080p][HEVC x265 10bit]", "🔎 Index • S01E00", "💾 1.44 GB • S01 E00")) {
            fun member(n: Int, team: String) = file(n, team).let {
                it.copy(description = label.replace("00", "0$n") + "\n" + it.filename)
            }
            val from = member(1, "Judas")
            val right = member(2, "Judas")
            if (select(from, member(2, "EMBER"), right, manual = manual, meta = meta, hearing = "ja")
                    .firstOrNull() != right) failures += label
        }
        assertTrue(failures.toString(), failures.isEmpty())
    }

    @Test fun aConfirmedCaptionBeatsACompetingClipLabelAndTinySamplesLoseEvenWithAnExactName() {
        val prior = row(1).copy(videoSize = 1_400_000_000)
        val full = row(2, row(2).filename!!.replace("NTb", "FLUX"), "rival").copy(videoSize = 1_300_000_000)
        val small = row(2).copy(videoSize = 40_000_000)
        val episode = next.copy(title = "Previously On")
        val meta = detail.copy(videos = listOf(first, episode))
        for (manual in listOf(null, ManualEpisodeTarget(episode) { true })) {
            assertEquals(full, select(prior, small, full, selected = episode, manual = manual, meta = meta).first())
            val caption = row(2, row(2).filename!!.replace("1080p", "Previously.On.REPACK.1080p"))
            assertEquals(caption, select(prior, full, caption, selected = episode, manual = manual, meta = meta).first())
        }
    }

    @Test fun translatedEpisodeTitlesCanNameAnInterviewWhenOnlyTheTeamDiffers() {
        val prior = row(1)
        val base = row(2)
        val other = row(2, base.filename!!.replace("NTb", "FLUX"), "alternate")
        val translated = next.copy(title = "Das Interview")
        for (revision in listOf("", "MULTi.", "REPACK.", "PROPER.")) for (manual in listOf(null, ManualEpisodeTarget(translated) { true })) {
            val same = row(2, base.filename.replace("1080p", "The.Interview." + revision + "1080p"), "same")
            assertEquals(same, select(prior, other, same, manual = manual, selected = translated,
                meta = detail.copy(videos = listOf(first, translated))).first())
        }
        for (prefix in listOf("REPACK.Inside.the.Episode", "Inside.the.Episode", "Second.Extra")) {
            val extra = row(2, base.filename.replace("1080p", "$prefix.1080p"), "extra").copy(videoSize = 300_000_000L)
            val full = base.copy(videoSize = 4_000_000_000L)
            assertEquals(full, select(prior.copy(videoSize = 4_400_000_000L), extra, full).first())
        }
    }

    @Test fun aSeasonDirectoryOrYearCannotOverruleAnotherClaimFromTheSameFolder() {
        val missed = mutableSetOf<String>()
        fun packaged(n: Int, heading: String) = row(n).let { it.copy(description = "📂 $heading/" + it.filename) }
        for (manual in listOf(null, pick)) {
            for (heading in listOf("Test Series S01-S09 1080p WEB-DL/Season 1", "Test Series Seasons 1 to 9 Complete",
                "Test Series Seasons 1-4 + Extras", "Test Series (US)", "Test Series (2019)", "Test Series S01 (E01-E08) 1080p")) {
                val to = packaged(2, heading)
                if (select(packaged(1, heading), to, manual = manual) != listOf(to)) missed += heading
            }
            val from = packaged(1, "Test Series S01-S09 1080p WEB-DL/Season 1")
            for (heading in listOf("Test Series S01-S09 1080p WEB-DL/Season 2", "Test Series S02-S09 1080p/Season 1",
                "Test Series S01 1080p/Other Show", "Test Series S01/Trailers", "Test Series S01 (E03-E08) 1080p",
                "Test Series UK S01", "Test Series (1998)")) {
                if (select(from, packaged(2, heading), manual = manual).isNotEmpty()) missed += "wrong $heading"
            }
        }
        assertTrue(missed.toString(), missed.isEmpty())
    }

    @Test fun aWrittenLanguageOnTheFileRanksOnEitherSideOfTheResolution() {
        val names = mapOf("Dutch" to "nl", "Polish" to "pl", "Turkish" to "tr", "Swedish" to "sv",
            "Norwegian" to "no", "Finnish" to "fi", "Hebrew" to "he", "Vietnamese" to "vi",
            "Indonesian" to "id", "Croatian" to "hr", "Serbian" to "sr", "Bulgarian" to "bg",
            "Slovak" to "sk", "Icelandic" to "is", "Telugu" to "te", "Malayalam" to "ml", "Kannada" to "kn",
            "Bengali" to "bn", "Flemish" to "nl", "VF2" to "fr")
        val missed = mutableSetOf<String>()
        val plain = row(2)
        for ((name, language) in names) for (tags in listOf("$name.1080p", "1080p.$name")) {
            val spoken = row(2, plain.filename!!.replace("1080p", tags), "spoken")
            for (manual in listOf(null, pick)) {
                fun choose(vararg offered: StreamSource, heard: String = "en", strict: Boolean = false) =
                    select(row(1), *offered, manual = manual, reading = prefs.copy(
                        audioLanguages = listOf(heard), preferredAudioOnly = strict), hearing = heard).firstOrNull()
                if (choose(spoken, plain) != plain) missed += "order $tags"
                if (choose(spoken) != spoken) missed += "last $tags"
                if (choose(spoken, strict = true) != null) missed += "strict $tags"
                if (choose(plain, spoken, heard = language, strict = true) != spoken) missed += "wanted $tags"
            }
        }
        assertTrue(missed.toString(), missed.isEmpty())
    }

    @Test fun onlySpokenDeclarationsAreBindingOnANumberedFile() {
        val reading = prefs.copy(preferredAudioOnly = true)
        val missed = mutableSetOf<String>()
        for (tags in listOf("Dutch.Subtitles.1080p", "1080p.Dutch.Subtitles", "1080p.MULTi.Dutch",
            "1080p.Dutch.English", "Dutch.Crime.Story.1080p", "1080p.VOSTFR", "1080p.NORDiC")) {
            val offered = row(2, row(2).filename!!.replace("1080p", tags))
            if (select(row(1), offered, reading = reading).firstOrNull() != offered) missed += tags
        }
        fun team(n: Int) = row(n, row(n).filename!!.replace("-NTb", "-Dutch"))
        if (select(team(1), team(2), reading = reading).firstOrNull() != team(2)) missed += "credit"
        val series = detail.copy(name = "The Dutch")
        fun named(n: Int) = row(n, row(n).filename!!.replace("Test.Series", "The.Dutch"))
        if (select(named(1), named(2), meta = series, reading = reading).firstOrNull() != named(2)) missed += "series"
        assertTrue(missed.toString(), missed.isEmpty())
    }

    @Test fun presentationAroundTheSameFileCannotReplaceAnActualMemberOrItsLanguage() {
        val missed = mutableSetOf<String>()
        val exact = row(2)
        fun listed(n: Int, prefix: String): StreamSource = row(n).let { it.copy(description = prefix + it.filename) }
        val formats = listOf("→ ", "┈➤ ", "🗂️ ", "- ", "File 1: ", "Filename ", "Torrent: ", "Release: ",
            "Path: ", "[www.site.org] ", "www.site.org - ", "1.4 GB - ", "Test Series S01 » ",
            "Test Series S01 ▶️ ", "Test Series S01 :: ", "Test Series S01 1080p WEB-DL HEVC 10bit AAC 5.1 ┈➤ ")
        for (manual in listOf(null, pick)) {
            for (prefix in formats) {
                val offered = listed(2, prefix)
                if (select(listed(1, prefix), offered, manual = manual) != listOf(offered) ||
                    select(row(1), offered, manual = manual) != listOf(offered)) missed += prefix
            }
            for (prefix in listOf("Other Show S01 :: ", "Other Show/","Test Series S01E03 » ",
                "Trailer: ", "Test Series 720p :: ", "Test Series S02 ▶️ ", "Test Series UK S01 » ",
                "Test Series S01 1080p WEB-DL H.264-FLUX » ", "Test Series S01/E03/")) {
                val bad = listed(2, prefix)
                if (select(row(1), bad, manual = manual).isNotEmpty()) missed += "unsafe $prefix"
            }
            val unsupported = listed(2, "Test Series S01 GERMAN 1080p WEB-DL ┈➤ ")
            if (select(row(1), unsupported, manual = manual).singleOrNull() != unsupported ||
                select(row(1), unsupported, exact.copy(nativePlaybackToken = "sibling",
                    url = exact.url!!.replace("/row2/", "/sibling/")), manual = manual).firstOrNull() == unsupported ||
                select(row(1), unsupported, manual = manual,
                    reading = prefs.copy(preferredAudioOnly = true)).isNotEmpty()) missed += "folder language"
        }
        assertTrue(missed.toString(), missed.isEmpty())
    }

    @Test fun pairedAudioBadgesAndClockTitlesCannotMasqueradeAsAnUnrelatedLanguage() {
        val missed = mutableSetOf<String>()
        fun tag(n: Int, text: String) = row(n, row(n).filename!!.replace("1080p", "$text.1080p")).let {
            it.copy(description = it.filename)
        }
        for (manual in listOf(null, pick)) {
            val reading = prefs.copy(preferredAudioOnly = true)
            fun choose(one: StreamSource, two: StreamSource) =
                select(one, two, manual = manual, reading = reading).singleOrNull()
            for (name in listOf("ITA-ENG", "ENG-ITA", "12.00.AM", "01.00.PM")) {
                val first = tag(1, name)
                val next = tag(2, name)
                if (choose(first, next) != next) missed += name
            }
            for (name in listOf("ITA-FRA", "ITA-GER", "ITA", "FRENCH")) {
                if (choose(row(1), tag(2, name)) != null) missed += "unsafe $name"
            }
        }
        assertTrue(missed.toString(), missed.isEmpty())
    }

    @Test fun aWrappedCachedPackRequiresTheTwoNamedFilesAndDistinctBoundIndicesAtPlayback() {
        val hash = "a".repeat(40)
        val group = "torrentio|$hash"
        fun member(n: Int, idx: Int = n, file: String = row(n).filename!!): StreamSource =
            row(n, file, "pack$n", "resolve/torbox/SYNTHETIC/$hash/null/$idx", "[TB+] Torrentio\n1080p", group)
                .copy(description = file)
        fun StreamSource.replace(before: String, after: String) = copy(url = url!!.replaceFirst(before, after))
        val from = member(1)
        val nextFile = member(2)
        val wrongIndex = member(2, 1)
        val french = member(2, file = nextFile.filename!!.replace("1080p", "1080p.French"))
        for (manual in listOf(null, pick)) for (strict in listOf(false, true)) {
            val reading = prefs.copy(preferredAudioOnly = strict)
            fun choose(target: StreamSource, source: StreamSource = from, prepare: Boolean = false) =
                select(source, target, manual = manual, reading = reading, prepare = prepare)
            assertEquals(listOf(nextFile), choose(nextFile))
            assertEquals(listOfNotNull(french.takeUnless { strict }), choose(french))
            assertTrue(choose(nextFile, prepare = true).isEmpty())
            assertTrue(choose(nextFile, from.replace(hash, "b".repeat(40))).isEmpty())
            assertTrue(choose(nextFile, from.copy(title = "[RD+] Torrentio")).isEmpty())
            for ((index, bad) in listOf(wrongIndex, member(3), nextFile.copy(fileIdx = 1),
                nextFile.copy(sourceInstallation = SourceInstallation()), nextFile.copy(nativePlaybackToken = from.nativePlaybackToken),
                nextFile.copy(requestHeaders = mapOf("User-Agent" to "Fixture")), nextFile.copy(infoHash = hash, url = null),
                nextFile.copy(title = "[TB+] Torrentio\n[RD+] 1080p"), nextFile.copy(description = "Test Series S01E03"),
                member(2, file = nextFile.filename.replace("-NTb", "-FLUX")), nextFile.replace("S01E02", "S02E02"),
                nextFile.replace("Test.Series", "Other.Show"), nextFile.replace("S01E02", "S01E03"),
                nextFile.replace("-NTb", "-FLUX"), nextFile.replace("SYNTHETIC", "CHANGED"),
                nextFile.replace(hash, "b".repeat(40)), nextFile.replace("media.invalid", "other.invalid"),
                nextFile.replace("https:", "http:"), nextFile.replace("https:", "custom:"),
                nextFile.replace("/null/", "/unspecified/"), nextFile.replace("/2/", "/2t/"),
                nextFile.copy(url = nextFile.url + "?redirect=true")).withIndex()) {
                assertTrue("invalid member $index", choose(bad).isEmpty())
            }
        }
    }

    @Test fun earlyPreparationHoldsAnApparentSampleOrUncreditedUnrelatedHeadingForLiveComparison() {
        val from = row(1).copy(videoSize = 1_400_000_000L)
        val full = row(2, row(2).filename!!.replace("NTb", "FLUX"), "alternate").copy(videoSize = 1_400_000_000L)
        val sample = row(2).copy(videoSize = 20_000_000L)
        val dubious = row(2, "Test.Series.S01E02.1080p.WEB-DL.mkv").copy(description = "Other Show S01 1080p")
        for (suspect in listOf(sample, dubious)) {
            assertTrue(select(from, suspect, full, prepare = true).isEmpty())
            assertEquals(full, select(from, suspect, full).first())
            assertEquals(full, select(from, full, suspect, manual = pick).first())
        }
        assertEquals(row(2), select(from, row(2), full, prepare = true).first())
    }

    @Test fun aLabelInTheTechnicalTagsCannotOutrankAFullEpisodeWithTheSameAudio() {
        val from = row(1)
        val full = row(2)
        val file = full.filename!!
        val recap = row(2, file.replace("1080p", "Recap.1080p"), "recap")
        val title = row(2, file.replace("1080p", "Previously.On.1080p"), "proper")
        val foreign = row(2, file.replace("1080p", "ITALIAN.1080p"), "other-audio")
        val rival = row(2, file.replace("-NTb", "-FLUX"), "another-team")
        for (manual in listOf(null, pick)) {
            fun chosen(vararg offered: StreamSource) = select(from, *offered, manual = manual).first()
            for (label in listOf("Recap", "Interview", "Inside.the.Episode")) {
                val clip = row(2, file.replace("1080p", "1080p.$label"), "clip")
                assertEquals(label, full, chosen(clip, full))
            }
            assertEquals(title, chosen(recap, title))
            assertEquals(title, chosen(foreign, title))
            val interview = row(2, file.replace("1080p", "The.Interview.1080p"), "interview").copy(videoSize = 1_400_000_000L)
            assertEquals(interview, select(from.copy(videoSize = 3_000_000_000L), interview,
                rival.copy(videoSize = 12_000_000_000L), manual = manual).first())
        }
    }

    @Test fun aDisplayOnlyTitleCanRankButCannotNameTheEpisodeOrContradictTheShow() {
        val original = row(1)
        val proper = row(2, key = "plain")
        val other = row(2, proper.filename!!.replace("NTb", "FLUX"), "other")
        val missed = mutableSetOf<String>()
        for (manual in listOf(null, pick)) for (strict in listOf(true, false)) {
            val reading = prefs.copy(preferredAudioOnly = strict)
            fun choose(vararg offered: StreamSource, from: StreamSource = original, meta: MetaDetail = detail) =
                select(from, *offered, manual = manual, reading = reading, meta = meta).firstOrNull()
            val before = original.copy(description = "Title: The Opening")
            for (text in listOf("Title: Half Loop", "Title: Other Show", "Title: Closed Doors")) {
                val marked = row(2).copy(description = text)
                if (choose(marked) != marked || choose(other, marked, from = before) != marked ||
                    choose(marked, proper) != proper) missed += text
                val weak = row(2, "Test.Series.S01E02.1080p.WEB-DL.mkv").copy(description = text)
                if (choose(weak) != null) missed += "unproven $text"
            }
            for (heading in listOf("Title: Test Series UK", "Title: Other Show S01E02", "Title: Other Show S01",
                "Title: Test Series S01E03", "Title: Test Series (1998)", "Title: Other Show S01E01-E04")) {
                val offered = row(2).copy(description = heading)
                if (choose(offered, meta = detail.copy(releaseInfo = "2022")) != null) missed += "wrong $heading"
            }
        }
        assertTrue(missed.toString(), missed.isEmpty())
    }

    @Test fun matchingTranslatedMembersKeepTheRecognizedCatalogueYearOrSpelling() {
        val missed = mutableSetOf<String>()
        for ((series, catalogue, heading) in listOf(
            Triple("La.Casa.de.Papel", "Money Heist", "Money Heist (2017) S01E02"),
            Triple("The.Turkish.Detective", "Turkish Detective", "Turkish Detective (2023) S01"),
            Triple("Law.and.Order.SVU", "Law & Order Special Victims Unit", "Law & Order Special Victims Unit (1999) S01"),
            Triple("House.MD", "House", "House M.D. S01"))) {
            fun file(n: Int) = row(n, row(n).filename!!.replace("Test.Series", series))
            val from = file(1)
            val to = file(2).copy(description = heading)
            for (manual in listOf(null, pick)) {
                val meta = detail.copy(name = catalogue)
                if (select(from, to, manual = manual, meta = meta).singleOrNull() != to) missed += heading
                for (wrong in listOf("$catalogue UK S01", "$catalogue S02", "$catalogue S01E03")) {
                    if (select(from, to.copy(description = wrong), manual = manual, meta = meta).isNotEmpty())
                        missed += "wrong $wrong"
                }
            }
        }
        assertTrue(missed.toString(), missed.isEmpty())
    }

    @Test fun germanDlMeansTwoTracksAndDoesNotConfuseWebDlWithALanguage() {
        val strict = prefs.copy(preferredAudioOnly = true)
        fun tagged(n: Int, tag: String) = row(n, row(n).filename!!.replace("1080p", tag))
        for (manual in listOf(null, pick)) {
            for (tag in listOf("GERMAN.DL.1080p", "1080p.German.DL")) {
                val dual = tagged(2, tag)
                assertEquals(tag, dual, select(tagged(1, tag), dual, manual = manual, reading = strict).firstOrNull())
                assertTrue(select(row(1), dual.copy(description = "Audio: German only"), manual = manual,
                    reading = strict).isEmpty())
            }
            for (tag in listOf("GERMAN.1080p", "1080p.GERMAN", "1080p.GERMAN.WEB-DL", "1080p.German.DL2"))
                assertTrue(tag, select(row(1), tagged(2, tag), manual = manual, reading = strict).isEmpty())
        }
    }

    @Test fun displayOfTheShowOrCreditedTranslationCannotByItselfChangeAudio() {
        val strict = prefs.copy(preferredAudioOnly = true)
        val misses = mutableListOf<String>()
        for ((name, fileName, line) in listOf(
            Triple("The Turkish Detective", "Turkish.Detective", "The Turkish Detective S01"),
            Triple("The Turkish Detective", "The.Turkish.Detective", "The Turkish Detective S01E02 • The Turkish Detective"),
            Triple("Money Heist", "Money.Heist", "Money Heist AKA La Casa de Papel S01"),
            Triple("Dandadan", "[Judas] Dandadan - ", "DAN DA DAN S01"),
            Triple("Severance", "Severance", "Severance AKA Разделение S01 1080p"),
        )) {
            val meta = detail.copy(name = name)
            fun episode(n: Int): StreamSource {
                if (!fileName.startsWith("[")) return row(n, row(n).filename!!.replace("Test.Series", fileName))
                val file = fileName + "S01E0$n.mkv"
                val encoded = java.net.URLEncoder.encode(file, "UTF-8").replace("+", "%20")
                return row(n, file).copy(url = "https://media.invalid/files/row$n/$encoded")
            }
            val offered = episode(2).copy(description = line + "\n" + episode(2).filename)
            for (manual in listOf(null, pick)) {
                fun selected(candidate: StreamSource) =
                    select(episode(1), candidate, meta = meta, manual = manual, reading = strict).firstOrNull()
                if (selected(offered) != offered) misses += line
                if (selected(offered.copy(description = line + "\nAudio: German")) != null) misses += "audio $line"
                if (selected(offered.copy(description = line.replace("S01", "S03"))) != null) misses += "season $line"
            }
        }
        assertTrue(misses.toString(), misses.isEmpty())
    }

    @Test fun serviceSourceTagsAndVideoContainerExtensionsAreNotSpokenDeclarations() {
        val strict = prefs.copy(preferredAudioOnly = true)
        for (manual in listOf(null, pick)) {
            val extra = row(2).copy(description = "CR WEB-DL")
            assertEquals(extra, select(row(1), extra, manual = manual, reading = strict).firstOrNull())
            val ts = row(2, row(2).filename!!.replace(".mkv", ".ts"))
            assertEquals(ts, select(row(1), ts, manual = manual, reading = strict).firstOrNull())
            assertTrue(select(row(1), extra.copy(description = "Audio: CR"), manual = manual, reading = strict).isEmpty())
        }
    }

    @Test fun aSeasonOrTechnicalPrefixCannotHideAForeignFolderOrWrongEpisode() {
        val missed = mutableSetOf<String>()
        for (manual in listOf(null, pick)) for (separator in listOf("/", " ┈➤ ")) {
            fun folder(n: Int, text: String) =
                row(n).let { it.copy(description = text.replace("#", "$n") + separator + it.filename) }
            for (label in listOf("Test Series S01 Other Show", "Test Series S01 [UK]", "Test Series S01 Extras",
                "Test Series S01 Trailers", "Test Series S01 1080p Other Show", "Test Series S01 1080p Extras",
                "Test Series S01 1080p Trailers", "Test Series S01 1080p UK", "Test Series/S02/E02",
                "Test Series/S01/E03", "Test Series/S01/03", "Other Show/S01/E02",
                "Test Series S01 1080p S02E03")) {
                if (select(row(1), folder(2, label), manual = manual).isNotEmpty()) missed += "bad $label"
            }
            for (label in listOf("Test Series/S01/E0#", "Test Series S01 1080p WEB-DL",
                "Test Series S01 & S02", "Test Series S01 (Season 1)", "Test Series S01 1080p HEVC 10bit AAC 5.1",
                "Test Series (2022) The Complete Series (1080p)")) {
                val row = folder(2, label)
                if (select(folder(1, label), row, manual = manual) != listOf(row)) missed += "miss $label"
            }
        }
        assertTrue(missed.toString(), missed.isEmpty())
    }

    @Test fun aNumberedHeadingSeparatesListingFactsFromAContradictoryTitle() {
        val missed = mutableSetOf<String>()
        for (manual in listOf(null, pick)) for (separator in listOf(" • ", " · ")) {
            fun listed(n: Int, text: String) = row(n).let {
                it.copy(description = text + separator + "S01 E0$n\n" + it.filename)
            }
            for (text in listOf("⏱ 52m", "1 h 20 min", "1.44 GB", "🔎 Index", "WEB-DL", "5.1", "1080p WEB-DL",
                "NTb", "Dual Audio", "English, 1080p", "Test Series • Half Loop",
                "AVC • WEB-DL • 1.4 GB", "1080p · WEB-DL")) {
                val source = listed(1, text)
                val actual = listed(2, text)
                if (select(source, actual, manual = manual) != listOf(actual)) missed += text + separator
            }
            for (text in listOf("Other Show", "Other Show (UK)", "Other Show 1080p", "Other Show WEB-DL",
                "Other Show • Half Loop", "Other Show • WEB-DL", "Other Show - ", "Test Series UK",
                "Test Series • UK", "Test Series • 1998", "OTHER SHOW", "Extras", "Trailers", "Sample")) {
                if (select(row(1), listed(2, text), manual = manual,
                        meta = detail.copy(releaseInfo = "2022")).isNotEmpty()) missed += "wrong $text$separator"
            }
            val timed = listed(2, "⏱ 52m")
            for (wrong in listOf("S01E03", "S02E02"))
                if (select(row(1), timed.copy(description = "⏱ 52m" + separator + wrong), manual = manual)
                        .isNotEmpty()) missed += wrong
        }
        assertTrue(missed.toString(), missed.isEmpty())
    }

    @Test fun aSeasonBundleCanListExtrasWithoutNamingTheSelectedMemberAsAnExtra() {
        val missing = mutableSetOf<String>()
        for (manual in listOf(null, pick)) for (separator in listOf("/", " ┈➤ ")) {
            val other = row(2, row(2).filename!!.replace("-NTb", "-Other"), "other")
            fun folder(n: Int, name: String) = row(n).let { it.copy(description = name + separator + it.filename) }
            for (name in listOf("Test Series S01 1080p WEB-DL + Extras", "Test Series S01-S09 + Movie + Extras 1080p",
                "Test Series S01-S09 + Movie + Extras 1080p/Season 1", "Test Series S01 VOSTFR 1080p WEB-DL",
                "Test Series S01 720p + Extras")) {
                val chosen = folder(2, name)
                if (select(row(1), chosen, manual = manual).firstOrNull() != chosen ||
                    select(folder(1, name), chosen, manual = manual).firstOrNull() != chosen ||
                    select(row(1), other, chosen, manual = manual).firstOrNull() != chosen) missing += name + separator
            }
            for (name in listOf("Extras", "Trailers", "Other Show S01 + Extras", "Test Series S02 + Extras",
                "Test Series S01 1080p WEB-DL + Extras/Trailers",
                "Test Series S01 + Extras/Other Show", "Test Series S01 + Extras/Season 2"))
                if (select(row(1), folder(2, name), manual = manual).isNotEmpty()) missing += "wrong $name"
        }
        assertTrue(missing.toString(), missing.isEmpty())
    }

    @Test fun anExactDottedCalendarDateOrNumberedSizeIsNotAShowOrItsCountry() {
        val missed = mutableSetOf<String>()
        val show = detail.copy(name = "Dandadan")
        fun offer(n: Int, label: String): StreamSource {
            val member = "[Judas] Dandadan - S01E0$n.mkv"
            val escaped = java.net.URLEncoder.encode(member, "UTF-8").replace("+", "%20")
            return row(n, member).copy(url = "https://media.invalid/files/row$n/$escaped", description = "$label\n$member")
        }
        for (manual in listOf(null, pick)) for (strict in listOf(false, true)) {
            val reading = prefs.copy(preferredAudioOnly = strict, audioLanguages = listOf("ja"))
            fun selected(before: String, after: String) =
                select(offer(1, before), offer(3, after), offer(2, after), meta = show,
                    manual = manual, hearing = "ja", reading = reading).firstOrNull()
            for ((before, after) in listOf("EP 01 | 1.4 GB" to "EP 02 | 1.4 GB", "EP 01 | 940 MB" to "EP 02 | 0.7 GiB",
                "12.10.2014" to "12.10.2024", "29.02.2012" to "29.02.2024")) {
                if (selected(before, after) != offer(2, after)) missed += "held $after"
            }
            for (bad in listOf("EP 03 | 1.4 GB", "EP 02 | 0.000 GB", "EP 02 | broken GB",
                "EP 02 | 1.4 GB\nOther Show S01E02", "12.10.2024\nS01E03", "12.10.2024\nDandadan UK S01E02"))
                if (selected("EP 01 | 1.4 GB", bad) != null) missed += "opened $bad"
            for (bad in listOf("29.02.2023", "31.04.2024", "11.13.2024", "00.10.2024"))
                if (selected(bad.dropLast(4) + "2012", bad) != null) missed += "invalid $bad"
            if (strict && selected("12.10.2014", "12.10.2024\nAudio: German") != null) missed += "audio"
        }
        assertTrue(missed.toString(), missed.isEmpty())
    }
}
