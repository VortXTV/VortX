package com.vortx.android.advisories

import com.vortx.android.player.PlaybackStartupEvidence
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class ContentAdvisoriesTest {
    private val series = AdvisorySubject.title("series", "show")!!
    private val first = AdvisorySubject.episode("show", "opaque", 0, 1)!!
    private val second = AdvisorySubject.episode("show", "second", 1, 2)!!
    private val violence = AdvisoryCategory.VIOLENCE
    private val language = AdvisoryCategory.LANGUAGE
    private val mild = AdvisoryValue(Severity.MILD)
    private val severe = AdvisoryValue(Severity.SEVERE, spoiler = true)

    @Test fun exactTitleAndVideoAreIndependentAndOnlySuppliedCategoriesSurvive() {
        val metadata = ContentAdvisories.selected(JSONObject("""{
            "id":"show", "type":"series", "genres":["Violence"], "description":"Frightening scenes",
            "links":[{"category":"Content advisory","name":"Language: Mild","url":"ignore"},
                     {"category":"Content rating","name":"Violence: Severe"}],
            "videos":[{"id":"opaque","season":0,"episode":1,
                "contentAdvisories":[{"category":"violence","severity":"severe","spoiler":true,"note":"private text"},
                                      {"category":"substances","severity":"none"}]}]
        }"""))!!
        assertEquals(mapOf(language to mild), metadata[series])
        assertEquals(mapOf(violence to severe), metadata[first])
        assertTrue(metadata[second].isEmpty())
        assertTrue(metadata[AdvisorySubject.episode("show", "other", 0, 1)!!].isEmpty())
        assertTrue(metadata[AdvisorySubject.episode("show", "opaque", 1, 1)!!].isEmpty())
        assertTrue(metadata[AdvisorySubject.episode("elsewhere", "opaque", 0, 1)!!].isEmpty())
        assertTrue(metadata[AdvisorySubject.title("movie", "show")!!].isEmpty())
        assertFalse(metadata.toString().contains("private text"))
    }

    @Test fun malformedConflictingAndUnattributedFactsStayUnavailable() {
        assertNull(ContentAdvisories.selected(JSONObject("""{
            "id":"film","type":"movie","mpaa":"R", "description":"Violence: Mild", "genres":["Sex"],
            "links":[{"category":"Content advisories","name":"Language: Mild"},
                     {"category":"Content advisories","name":"Language: Severe"},
                     {"category":"Genre","name":"Violence: Severe"},
                     {"category":"Content advisories","name":"Violence: Mild plot text"}],
            "contentAdvisories":[{"category":"violence","severity":3},
                                  {"category":"sex","severity":"mild","spoiler":"false"}]
        }""")))
        assertNull(ContentAdvisories.selected(JSONObject("""{
            "id":"show","type":"series","videos":[
             {"id":"opaque","season":0,"episode":1,"contentAdvisories":[{"category":"violence","severity":"mild"}]},
             {"id":"opaque","season":1,"episode":1}]
        }""")))
        assertNull(AdvisorySubject.title("tv", "show"))
        assertNull(AdvisorySubject.title("movie", " "))
        assertNull(AdvisorySubject.episode("show", "opaque", null, 1))
        assertNull(AdvisorySubject.episode("show", "opaque", 0, 0))
        assertNull(AdvisorySubject.episode("show", "show", 1, 1))
    }

    @Test fun optInAndPersonalGuideAreStrictlyScopedWithoutHistoryOrRawIds() {
        val slot = advisorySlot("viewer", 5, "profile", "binding")!!
        listOf(advisorySlot("other", 5, "profile", "binding"), advisorySlot("viewer", 5, "different", "binding"),
            advisorySlot("viewer", 6, "profile", "binding")).forEach { assertNotEquals(slot, it) }
        assertNull(advisorySlot("", 5, "profile", "binding"))
        assertNull(advisorySlot("viewer", 0, "profile", "binding"))
        assertFalse(slot.contains("viewer"))
        assertFalse(first.key.contains("opaque"))
        assertNotEquals(first.key, second.key)
        assertNotEquals(AdvisorySubject.episode("a:b", "c", 0, 1), AdvisorySubject.episode("a", "b:c", 0, 1))
        val guide = mapOf(language to mild, violence to severe)
        val stored = first.encode(guide)
        assertEquals(guide, first.decode(stored))
        assertTrue(second.decode(stored).isEmpty())
        assertTrue(series.decode(stored).isEmpty())
        assertTrue(first.decode(stored + "x").isEmpty())
        assertFalse(stored.contains("opaque"))
        val choice = AdvisorySettings(enabled = true, categories = setOf(language), seconds = 15, spoilers = true)
        assertEquals(choice, AdvisorySettings.read(choice.encode()))
        assertFalse(AdvisorySettings.read(null).enabled)
        assertFalse(AdvisorySettings.read(choice.encode() + "x").enabled)
        assertFalse(AdvisorySettings.read(choice.encode().replace("15", "60")).enabled)
        assertFalse(choice.copy(seconds = 0).atStart)
    }

    @Test fun personalRowsHaveProvenanceAndSpoilersStayHiddenBeforeExplicitReveal() {
        val all = AdvisorySettings(enabled = true, categories = setOf(violence, language))
        val provider = mapOf(violence to mild, AdvisoryCategory.SEX to severe)
        val personal = mapOf(violence to severe)
        val hidden = all.present(provider, personal)
        assertEquals(listOf(AdvisoryRow(violence, null, personal = true, hidden = true),
            AdvisoryRow(language, null, personal = false, hidden = false)), hidden)
        assertEquals(Severity.SEVERE, all.copy(spoilers = true).present(provider, personal).first().severity)
        assertEquals(AdvisoryRow(violence, Severity.MILD, personal = false, hidden = false),
            all.present(provider, emptyMap()).first())
        assertTrue(all.copy(enabled = false).present(provider, personal).isEmpty())
        assertTrue(all.copy(categories = emptySet()).present(provider, personal).isEmpty())
    }

    @Test fun onlyRealStartsOncePerEpisodeAcrossSwitchesRemountsAndRewinds() {
        val starts = AdvisoryStarts()
        val mpv = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK
        val exo = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME
        for (state in PlaybackStartupEvidence.entries - setOf(mpv, exo)) assertFalse(starts.claim(first, state, true))
        assertFalse(starts.claim(first, mpv, false))
        assertTrue(starts.claim(first, mpv, true))
        assertFalse(starts.claim(first, exo, true))
        assertTrue(starts.claim(second, exo, true))
        assertFalse(starts.claim(first, mpv, true))
        assertTrue(AdvisoryStarts().claim(first, exo, true))
    }

    @Test fun playbackRequiresAnExactViewerAndMediaWitness() {
        fun target(viewer: String? = "adult", privateSession: Boolean = false, bound: Boolean = true,
                   selected: String? = "opaque", season: Int? = 0, type: String = "series",
                   video: String = "opaque", number: Int? = 1) =
            playbackAdvisorySubject(viewer, "adult", bound, privateSession, type, "show", video, selected, season, number)
        assertEquals(first, target())
        assertNull(target(viewer = null))
        assertNull(target(viewer = "other"))
        assertNull(target(bound = false))
        assertNull(target(privateSession = true))
        assertNull(target(selected = "other"))
        assertNull(target(season = null))
        assertNull(target(type = "channel"))
        assertNull(target(type = "movie", selected = null, season = null, number = null))
        assertEquals(AdvisorySubject.title("movie", "show"), target(type = "movie", selected = "show",
            season = null, number = null, video = "show"))
    }

    @Test fun staleEditorCannotSaveIntoAnotherViewerOrEpisode() {
        val existing = AdvisorySnapshot(AdvisorySettings(), mapOf(first to mapOf(language to mild)))
        val next = existing.copy(settings = existing.settings.copy(enabled = true))
        assertTrue(existing.permits(existing, next, true))
        assertFalse(existing.permits(null, next, true))
        assertFalse(existing.permits(existing, next, false))
        assertFalse(existing.permits(next, next, true))
        assertFalse(existing.permits(existing, next.copy(guides = mapOf(second to mapOf(violence to mild))), true))
        assertFalse(existing.permits(existing, next.copy(settings = next.settings.copy(seconds = 900)), true))
    }

    @Test fun advisoryLinksRespectExplicitSpoilersAndRejectMalformedFlags() {
        val title = AdvisorySubject.title("movie", "film")!!
        val facts = ContentAdvisories.selected(JSONObject("""{
            "id":"film","type":"movie","links":[
              {"category":"Content advisories","name":"Violence: Severe","spoiler":true},
              {"category":"Content advisory","name":"Language: Mild","spoiler":1}]
        }"""))
        assertEquals(mapOf(violence to severe), facts?.get(title))
    }

    @Test fun scopedRowsCannotRetargetTheSelectedRecordOrBypassSpoilerFlags() {
        val facts = ContentAdvisories.selected(JSONObject("""{
            "id":"show","type":"series","contentAdvisories":[
              {"category":"violence","severity":"severe","isSpoiler":true},
              {"category":"language","severity":"mild","titleId":"unrelated"},
              {"category":"frightening","severity":"severe","spoiler":false,"isSpoiler":true}],
            "links":[{"category":"Content advisory","name":"Substances: Moderate","episodeId":"another"}],
            "videos":[{"id":"opaque","season":0,"episode":1,
                "contentAdvisories":[{"category":"language","severity":"mild","videoId":"wrong"},
                                    {"category":"violence","severity":"severe","episode":2}],
                "links":[{"category":"Content advisory","name":"Violence: Severe","isSpoiler":true},
                         {"category":"Content advisory","name":"Language: Mild","season":1}]}]
        }"""))
        assertEquals(mapOf(violence to severe), facts?.get(series))
        assertEquals(mapOf(violence to severe), facts?.get(first))
    }
}
