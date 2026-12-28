package com.vortx.android.person

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.engine.EngineState
import com.vortx.android.home.RecommendationMemory
import com.vortx.android.home.RecommendationOwner
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.player.PlaybackOwnerEpoch
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class CastMatchTest {
    private val book = CastMatchBook()
    private fun CastMatchBook.visit(who: CastAudience, detail: MetaDetail, route: String, credits: CastCredits) =
        visit(who, detail.castBasis(), route, credits)
    private val storage = mutableMapOf<String, String?>()
    private val memory = RecommendationMemory(storage::get) { key, value -> storage[key] = value }
    private var current = true
    private val token = requireNotNull(PlaybackOwnerEpoch.capture())
    private fun audience(profile: String = "one", revision: Long = 1L, binding: String = "a"): CastAudience {
        val link = JSONObject().put("kind", "own").put("value", binding)
        val user = JSONObject().put("account", link).put("deleted", false).put("parental", JSONObject().put("kids", false))
        val state = JSONObject().put("roster", JSONObject().put("profiles", JSONObject().put(profile, user)))
        val owner = RecommendationOwner.capture("acct", 1, profile,
            ContinueWatchingOwner(profile, "scope", "account.acct", true, revision), state) { current }!!
        val snapshot = memory.snapshot(owner)!!
        return CastAudience(snapshot, token) { memory.revision.value == snapshot.revision }
    }
    private val viewer = audience()
    private fun credit(id: Int, name: String) = CastMember(id, name, null, null)
    private fun title(index: Int, vararg actors: String) = MetaDetail(
        "tt" + (1_000_000 + index), MediaType.MOVIE, "Film $index", cast = actors.toList(),
        genres = listOf("Drama", "drama", "Mystery"), releaseInfo = "2020",
    )
    private fun visit(index: Int, vararg actors: CastMember, who: CastAudience = viewer) =
        book.visit(who, title(index), title(index).id, CastCredits(index, actors.toList()))!!

    @Test fun stableIdsMatchAliasesOnceEvenAcrossLanguagesAndNamesCannotOverrideDisagreeingIds() {
        visit(1, credit(4, "旧名"), credit(4, "Zoë Lane"), credit(5, "Alex Stone"))
        val page = visit(2, credit(4, "New Name"), credit(4, "Zoë Lane"), credit(6, "Alex Stone"))
        assertEquals(listOf("New Name"), page.cards.single().performers)
        assertEquals(listOf("Drama", "Mystery"), page.cards.single().genres)
        assertEquals("tt1000001", page.cards.single().item.id)
    }

    @Test fun chosenDetailProviderSuppliesCastAndGenresWhileCrewAndOtherProvidersStaySeparate() {
        val detail = EngineState.parseMetaDetail(
            """{"metaItems":[{"content":{"type":"Ready","content":{
               "id":"tt1000001","type":"movie","name":"Original","cast":[{"name":"Mina Cruz","id":1}],
               "director":"Alan Bell","writer":"Troy Ray","links":[{"category":"Genre","name":"Drama"},
               {"category":"Actor","name":"Emma Kai","role":"Captain"}]}}},
               {"content":{"type":"Ready","content":{"id":"tt1000001","type":"movie","cast":["Unselected Name"]}}}]}""",
        )!!
        assertEquals(listOf("Mina Cruz", "Emma Kai"), detail.castBasis().names)
        assertTrue(detail.castCredits.all { it.id < 0 })
        book.visit(viewer, detail, detail.id, CastCredits())
        val seed = title(2, "Alan Bell", "Troy Ray", "Emma Kai", "Unselected Name")
        val match = book.visit(viewer, seed, seed.id, CastCredits())!!.cards.single()
        assertEquals(listOf("Emma Kai"), match.performers)
        assertEquals(listOf("Drama"), match.genres)
    }

    @Test fun providerCrewCannotCreateSharedPerformerMatchesEvenWithAnActorLabel() {
        val detail = EngineState.parseMetaDetail(
            """{"metaItems":[{"content":{"type":"Ready","content":{
              "id":"tt1000001","type":"movie","name":"Original","cast":[{"name":"Dana Lee","job":"Director"}],
              "links":[{"category":"Actor","name":"Julia Fox","department":"Writing"},
                       {"category":"Actor","name":"Wren Smith","department":"Acting","known_for_department":"Sound"}]}}}]}""",
        )!!
        assertEquals(listOf("Wren Smith"), detail.castBasis().names)
        book.visit(viewer, detail, detail.id, CastCredits())
        val seed = title(2, "Dana Lee", "Julia Fox", "Wren Smith")
        assertEquals(listOf("Wren Smith"), book.visit(viewer, seed, seed.id, CastCredits())!!.cards.single().performers)
    }

    @Test fun providerNamesRequireWholeUnambiguousUnicodeNamesAndCannotComeFromCrew() {
        val first = title(1, "  Éva  Rios ", "Unknown Actor", "Mira", "John", "Alex Stone", "M. Smith")
            .copy(directors = listOf("Dana Lee"), writers = listOf("Sam Smith"))
        book.visit(viewer, first, first.id, CastCredits())
        visit(2, credit(23, "Alex Stone"))
        val top = title(3, "E\u0301va RIOS", "Unknown Actor", "Mira", "John Doe", "M. Smith", "Sam Smith", "Dana Lee")
        val page = book.visit(viewer, top, top.id, CastCredits(3, listOf(credit(24, "Alex Stone"))))!!
        assertEquals(listOf("Éva RIOS"), page.cards.single().performers)
    }

    @Test fun ambiguousHomonymsAndMalformedDisplayDataStayOut() {
        val first = title(1, "Alex Stone", "No Name", "A B", "No\tControls", "Actor Name", "https://a.b", "www.bad.test")
        book.visit(viewer, first, first.id, CastCredits())
        val seed = first.copy(id = title(2).id)
        assertTrue(book.visit(viewer, seed, seed.id,
            CastCredits(2, listOf(credit(3, "Alex Stone"), credit(4, "Alex Stone"))))!!.cards.isEmpty())
    }

    @Test fun castJobAndDepartmentAreRolesButKnownForIsOnlyBiographical() {
        val payload = JSONObject("""{"id":80,"cast":[
            {"id":11,"name":"Valid Performer","known_for_department":"Directing"},
            {"id":12,"name":"Actual Crew","job":"Director"},
            {"id":13,"name":"Actual Writer","department":"Writing"},
            {"id":14,"name":"Voice Talent","department":"Acting"},
            {"id":15,"name":"Ambiguous Credit","job":42}]}""")
        assertEquals(listOf(11, 14), TMDBPersonClient.castSheet(80, payload).members.map { it.id })
    }

    @Test fun guestLabelsCannotEstablishAnIntersection() {
        val names = arrayOf("Guest Star", "Guest Actor", "Cast Member", "Various Artists", "Not Specified")
        val first = title(1, *names)
        book.visit(viewer, first, first.id, CastCredits())
        val seed = title(2, *names)
        assertTrue(book.visit(viewer, seed, seed.id, CastCredits())!!.cards.isEmpty())
    }

    @Test fun aStableIdStillWorksWhenAnUnrelatedTitleIncludesAHomonym() {
        val one = credit(15, "Taylor Young")
        visit(1, one)
        visit(2, credit(16, one.name))
        val page = visit(3, one)
        assertEquals(title(1).id, page.cards.single().item.id)
    }

    @Test fun twoSelectionsRequireBothAndChangesKeepOnlyTwoPeople() {
        val a = credit(1, "Sam Lee")
        val b = credit(2, "Jo Clay")
        val c = credit(3, "Kai Frost")
        visit(1, a, c)
        visit(2, b)
        visit(3, a, b)
        val page = visit(4, a, b, c)
        assertEquals(listOf("Sam Lee", "Jo Clay", "Kai Frost"), page.performers)
        val pair = page.toggle(page.toggle(emptyList(), a.name), b.name)
        assertEquals(title(3).id, page.filtered(pair).single().item.id)
        assertEquals(listOf(b.name, c.name), page.toggle(pair, c.name))
        assertEquals(listOf(b.name), page.toggle(pair, a.name))
        assertTrue(page.filtered(listOf(b.name, c.name)).isEmpty())
    }

    @Test fun excludeSeedAliasesRepeatedTitlesBadRoutesAndLiveContent() {
        val actor = credit(4, "Sam Lee")
        visit(1, actor)
        assertTrue(visit(1, actor).cards.isEmpty())
        val seed = title(2, actor.name)
        assertTrue(book.visit(viewer, seed, "tmdb:1", CastCredits(1, listOf(actor)))!!.cards.isEmpty())
        assertNull(book.visit(viewer, seed, "tmdb:89", CastCredits(2, listOf(actor))))
        assertNull(book.visit(viewer, seed.copy(type = MediaType.TV), seed.id, CastCredits()))
        assertNull(book.visit(viewer, seed.copy(id = "https://private"), seed.id, CastCredits()))
    }

    @Test fun staleProfileBindingRevisionAndAdmissionCannotReenter() {
        val p = credit(6, "Asha Roy")
        visit(1, p)
        val old = visit(2, p)
        assertTrue(old.accepts(old.cards.single()))
        assertFalse(old.accepts(old.cards.single().copy(item = MetaItem("other", MediaType.MOVIE, "Other"))))
        assertTrue(visit(3, p, who = audience("two")).cards.isEmpty())
        assertFalse(old.accepts(old.cards.single()))
        assertTrue(visit(4, p, who = audience("two", binding = "b")).cards.isEmpty())
        assertTrue(visit(5, p, who = audience("two", 2, "b")).cards.isEmpty())
        current = false
        assertNull(book.visit(viewer, title(6), title(6).id, CastCredits()))
    }

    @Test fun hideTypedIdOrAliasRevokesOldTapAndDoesNotLeakThroughNameFallback() {
        val p = credit(4, "Sam Lee")
        visit(1, p)
        val old = visit(2, p)
        val card = old.cards.single()
        val undo = memory.hide(viewer.snapshot, card.item.copy(id = "tmdb:1"))!!
        assertFalse(old.accepts(card))
        val active = audience()
        assertTrue(visit(2, p, who = active).cards.isEmpty())
        assertNull(book.visit(active, title(1, p.name), title(1).id, CastCredits()))
        assertTrue(undo.undo())
        val exact = audience()
        memory.hide(exact.snapshot, card.item)!!
        assertTrue(visit(2, p, who = audience()).cards.isEmpty())
    }

    @Test fun typedAliasesSuppressDismissedMatchesWithoutCrossingFilmAndSeries() {
        val actor = credit(49, "Ana Grey")
        val seed = title(2)
        val series = title(3).copy(type = MediaType.SERIES)
        visit(1, actor)
        book.visit(viewer, series, series.id, CastCredits(1, listOf(actor)))
        for ((id, type) in listOf("tmdb:movie:1" to MediaType.MOVIE, "tmdb:tv:1" to MediaType.SERIES,
            "imdb:tt1000001" to MediaType.MOVIE, "imdb:tt1000003" to MediaType.SERIES)) {
            val undo = memory.hide(audience().snapshot, MetaItem(id, type, "Hidden"))!!
            val page = book.visit(audience(), seed, seed.id, CastCredits(2, listOf(actor)))!!
            assertEquals(id, 1, page.cards.size)
            assertNotEquals(type, page.cards.single().item.type)
            assertTrue(undo.undo())
        }
        assertNotNull(book.visit(audience(), seed, "tmdb:movie:2", CastCredits(2)))
        assertNull(book.visit(audience(), seed, "tmdb:tv:2", CastCredits(2)))
    }

    @Test fun progressVisitsRetainTheSameBoundedMatchInputsButNewCastDoesNot() {
        val seed = title(1, "Ava Moon")
        val updated = seed.copy(watchedVideoIds = setOf("test"), description = "Updated")
        assertEquals(seed.castBasis(), updated.castBasis())
        assertNotEquals(seed.castBasis(), updated.copy(cast = listOf("Other Name")).castBasis())
        val large = seed.copy(cast = List(1000) { "Guest Star" }, genres = List(1000) { "Drama" })
        assertEquals(64, large.castBasis().names.size)
        assertEquals(16, large.castBasis().genres.size)
    }

    @Test fun metadataIsBoundedAndNoThemesAreInferred() {
        val actor = credit(6, "Sam Lee")
        repeat(60) { visit(it + 1, actor) }
        val seed = title(65, actor.name).copy(genres = listOf("Biography"))
        val cards = book.visit(viewer, seed, seed.id, CastCredits())!!.cards
        assertTrue(cards.isNotEmpty())
        assertTrue(cards.size <= 48)
        assertTrue(cards.none { it.item.id == title(1).id })
        assertTrue(cards.all { it.genres.isEmpty() })
    }

    @Test fun existingCreditsResponseRequiresUniqueTypedTitleAndStrictPersonIds() {
        fun found(rows: String) = TMDBPersonClient.creditTitle(JSONObject("""{"movie_results":$rows}"""), "movie")
        assertEquals(80, found("""[{"id":80,"media_type":"movie"}]"""))
        assertNull(found("""[{"id":80},{"id":81}]"""))
        assertNull(found("""[{"id":"80"}]"""))
        assertNull(found("""[{"id":80,"media_type":"tv"}]"""))
        val payload = JSONObject("""{"id":80,"cast":[{"id":3,"name":"Person Three","roles":[{"character":"A"}]},
            {"id":"3","name":"Broken Alias"},{"id":4.1,"name":"Broken Credit"}],"crew":[{"id":7,"name":"Crew Member"}]}""")
        assertEquals(listOf(CastMember(3, "Person Three", "A", null)), TMDBPersonClient.castSheet(80, payload).members)
        assertTrue(TMDBPersonClient.castSheet(81, payload).members.isEmpty())
    }

    @Test fun tvReturnFollowsExactRouteChainOnlyWhileTheVisitIsCurrent() {
        val stack = CastMatchReturn()
        val first = MetaItem("tt1000001", MediaType.MOVIE, "A")
        val next = MetaItem("tt1000002", MediaType.MOVIE, "B")
        val last = MetaItem("tt1000003", MediaType.SERIES, "C")
        stack.push(first, 1, next, 2) { current }
        stack.push(next, 2, last, 3) { current }
        assertSame(next, stack.pop(last, 3, 4))
        assertSame(first, stack.pop(next, 4, 5))
        stack.push(first, 5, next, 6) { current }
        assertNull(stack.pop(next, 9, 10))
        stack.push(first, 10, next, 11) { current }
        current = false
        assertNull(stack.pop(next, 11, 12))
    }
}
