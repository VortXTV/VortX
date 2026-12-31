package com.vortx.android.engine

import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.Playable
import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlaybackAudioIntent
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
                for (bad in listOf(good.copy(title = "NSFW"), good.copy(sourceInstallation = SourceInstallation()),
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
}
