package com.vortx.android.iptv

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.engine.EngineState
import com.vortx.android.engine.NativePreviouslyWatched
import com.vortx.android.engine.nativeSavedLibraryItem
import com.vortx.android.engine.nativeContinueWatchingItem
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class LiveMembershipTest {
    private val source = "https://sample.invalid/manifest.json"
    private val other = "https://elsewhere.invalid/manifest.json"
    private val playlist = guideDigest(source)
    private fun group(vararg ids: String) = Catalog("$source|tv|private", "Group",
        ids.map { MetaItem(it, MediaType.TV, it) }, type = "tv")
    private val original = LiveStationBoard(listOf(group("old"))).rows.single()
    private val rules = LiveLockRules().withPlaylist(playlist, LivePlaylistLocks().toggleGroup(original))
    private fun films(base: String, vararg ids: String) = Catalog("$base|movie|new", "Films",
        ids.map { MetaItem(it, MediaType.MOVIE, it) }, type = "movie")

    @Test fun unverifiedCatalogueCannotCertifyItsOwnMembershipOrSuppressAnUnrelatedProvider() {
        val incoming = films(source, "incoming")
        val control = films(other, "incoming", "old")
        for (rows in listOf(emptyList(), listOf(group("incoming")), listOf(group("incoming").copy(hasNextPage = true)))) {
            val visible = rules.generalRows(rows + incoming + control)
            assertEquals(listOf(control.id), visible.map { it.id })
            assertEquals(listOf("incoming", "old"), visible.single().items.map { it.id })
        }
    }

    @Test fun malformedDuplicateAndSecondaryVideoIdsAreNotLostAtDisplayDeduplication() {
        val rows = EngineState.parseCatalogs("""{"catalogs":[[{"request":{"base":"$source",
            "path":{"type":"tv","id":"private"}},"content":{"type":"Ready","content":[
            {"id":"old","type":"tv","name":"Old"},{"id":"old","type":"tv",
            "behaviorHints":{"defaultVideoId":"default"},"videos":[{"id":"extra"}]},
            {"id":"unnamed","type":"movie"}]}}]]}""")
        val locked = LiveStationBoard(rows).rows.single()
        val saved = LiveLockRules().withPlaylist(playlist, LivePlaylistLocks().toggleGroup(locked))
        for (id in listOf("unnamed", "default", "extra")) assertFalse(id, saved.allowsGeneral(MediaType.MOVIE, id))
    }

    @Test fun defaultVideoAndPlaybackHistoryCannotDisguiseAStationAsAnOrdinaryFilm() {
        val detail = requireNotNull(EngineState.parseMetaDetail("""{"metaItems":[{"content":{"type":"Ready",
            "content":{"id":"film","type":"movie","name":"Film","behaviorHints":{"defaultVideoId":"old"}}}}]}"""))
        assertFalse(rules.allowsGeneral(detail))
        val resumed = nativeContinueWatchingItem(JSONObject("""{"metaId":"film","videoId":"old","type":"movie",
            "name":"Film","offsetMs":5,"durationMs":50}"""), emptyList())
        assertFalse(rules.allowsGeneral(resumed))
    }

    @Test fun storedVideoAliasesSurviveLibraryAndHistoryProjection() {
        val saved = nativeSavedLibraryItem(JSONObject("""{"kind":"standard","type":"movie","id":"film",
            "name":"Film","behaviorHints":{"defaultVideoId":"old"}}"""))
        val watched = NativePreviouslyWatched.titles(JSONObject("""{"history":[{"metaId":"film","videoId":"old",
            "name":"Film","type":"movie","updatedAt":5000}]}"""), emptySet()) { _, _ -> null }
        assertTrue(rules.generalItems(watched + saved).isEmpty())
    }

    private val viewer = ContinueWatchingOwner("viewer", guideDigest("owner"), "account.a", true, 11)
    private val session = Any()
    private fun board(vararg rows: Catalog) = LiveGroupPublication(session, viewer, 3L, rows.toList())

    @Test fun onlyCurrentPublishedMembershipCanNarrowTheDeniedSet() {
        val published = board(group("incoming"), group("next"), films(source, "ordinary"))
        val policy = published.policy(rules, session, viewer, 3L)
        assertSame(policy, published.policy(rules, session, viewer, 3L))
        assertFalse(policy.allowsGeneral(MediaType.MOVIE, "incoming"))
        assertFalse(policy.allowsGeneral(MediaType.MOVIE, "next"))
        assertFalse(policy.allowsGeneral(MediaType.MOVIE, "old"))
        val aliases = films(source, "ordinary", "incoming", "next", "old")
        val peer = films(other, "old", "incoming")
        assertEquals(listOf("ordinary", "old", "incoming"),
            policy.generalRows(listOf(aliases, peer)).flatMap { row -> row.items.map { it.id } })
        assertEquals(listOf("ordinary"), policy.generalItems(aliases.items).map { it.id })
        assertEquals(listOf(other), policy.generalProviders(listOf(source, other), MediaType.MOVIE, "incoming") { guideDigest(it) })
        assertEquals(listOf(other), policy.generalProviders(listOf(source, other), MediaType.SERIES, "show", "next") { guideDigest(it) })
        assertEquals(listOf(source, other), policy.generalProviders(listOf(source, other), MediaType.MOVIE, "ordinary") { guideDigest(it) })
        assertTrue(policy.generalProviders(listOf(source), MediaType.TV, "ordinary") { guideDigest(it) }.isEmpty())
        val next = board(group("next")).policy(rules, session, viewer, 3L)
        assertTrue(next.allowsGeneral(MediaType.MOVIE, "incoming"))
        assertFalse(next.allowsGeneral(MediaType.MOVIE, "old"))
        val unlocked = LiveLockRules()
        assertSame(unlocked, published.policy(unlocked, session, viewer, 3L))
    }

    @Test fun staleOwnerRevisionSessionOrPartialGroupWithholdsOnlyTheAffectedInstallation() {
        val current = board(group("incoming"))
        val unavailable = listOf(
            current.policy(rules, session, viewer.copy(profileId = "other"), 3L),
            current.policy(rules, session, viewer.copy(revision = 12), 3L),
            current.policy(rules, session, viewer.copy(accountSlot = guideDigest("new")), 3L),
            current.policy(rules, session, viewer.copy(principal = "account.b"), 3L),
            current.policy(rules, Any(), viewer, 3L),
            current.policy(rules, session, viewer, 4L),
            board().policy(rules, session, viewer, 3L),
            board(group("incoming").copy(pageLoading = true)).policy(rules, session, viewer, 3L),
            board(group("incoming"), group("partial").copy(hasNextPage = true)).policy(rules, session, viewer, 3L),
            board(group("incoming").copy(pagePrompt = com.vortx.android.model.CatalogPagePrompt.RETRY)).policy(rules, session, viewer, 3L),
            board(group("")).policy(rules, session, viewer, 3L),
        )
        for (policy in unavailable) {
            val rows = policy.generalRows(listOf(films(source, "incoming"), films(other, "incoming")))
            assertEquals(listOf(films(other).id), rows.map { it.id })
            assertEquals(listOf(other), policy.generalProviders(listOf(source, other), MediaType.MOVIE, "incoming") { guideDigest(it) })
        }
    }

    @Test fun newMembersAndAliasesRemainBlockedAcrossRepeatedLiveAndFilmRails() {
        fun item(id: String, video: String) = EngineState.parseCatalogs("""{"catalogs":[[{"request":{"base":"$source",
            "path":{"type":"movie","id":"more"}},"content":{"type":"Ready","content":[
            {"id":"$id","type":"movie","name":"Film","videos":[{"id":"$video"}]}]}}]]}""").single().items.single()
        val locked = group("incoming").copy(items = listOf(item("incoming", "target")))
        val mixed = films(source).copy(items = listOf(item("film", "target"), item("alias", "film")))
        val policy = board(locked, mixed).policy(rules, session, viewer, 3L)
        assertTrue(policy.generalRows(listOf(mixed)).isEmpty())
        for (id in listOf("incoming", "target", "film", "alias")) assertFalse(id, policy.allowsGeneral(MediaType.MOVIE, id))
        val live = group("target").copy(id = "$source|tv|other")
        assertTrue(LiveStationBoard(listOf(locked, live), emptyMap(), false, rules).channels.isEmpty())
    }

    @Test fun refreshPreservesKnownAliasesWithoutHidingUnrelatedSavedFilms() {
        val complete = rules.onBoard(listOf(group("incoming")))
        val partial = rules.onBoard(listOf(group("more").copy(pageLoading = true)), complete)
        val saved = listOf("old", "incoming", "more", "film").map { MetaItem(it, MediaType.MOVIE, it) } +
            MetaItem("preview", MediaType.SERIES, "Preview", liveAliases = setOf(guideDigest("live-id:incoming"))) +
            MetaItem("channel", MediaType.TV, "Channel")
        assertEquals(listOf("film"), partial.storedItems(saved).map { it.id })
        assertEquals(listOf("film"), rules.onBoard(emptyList(), partial).storedItems(saved).map { it.id })
        assertTrue(LiveLockRules.denied.storedItems(saved).isEmpty())
        assertTrue(partial.generalProviders(listOf(source), MediaType.MOVIE, "film") { guideDigest(it) }.isEmpty())
        assertFalse(partial.allowsGeneral(MediaType.MOVIE, "film"))
        val next = rules.onBoard(listOf(group("more")), partial)
        assertEquals(listOf("incoming", "film", "preview"), next.storedItems(saved).map { it.id })
    }

    @Test fun progressRefreshRetainsOnlyKnownDenialsUntilFullMembershipArrives() {
        val publication = board(group("incoming"))
        val saved = films(source, "incoming", "film").items
        val stale = publication.policy(rules, session, viewer, 4L)
        val pending = LiveGroupPublication(session, viewer, 4L, emptyList(), stale).policy(rules, session, viewer, 4L)
        for (policy in listOf(stale, pending)) {
            assertEquals(listOf("film"), policy.storedItems(saved).map { it.id })
            assertFalse(policy.allowsStation(playlist, "film"))
        }
        assertEquals(saved, publication.policy(rules, Any(), viewer, 4L).storedItems(saved))
        assertEquals(saved, rules.onBoard(listOf(group("next")), pending).storedItems(saved))
    }

    @Test fun liveOnlyRailsCannotLoseAliasLinksFromOtherKinds() {
        val rows = listOf(group("incoming"), group("alias", "control").copy(id = "$source|tv|other"))
        val bridge = films(source, "alias")
        val link = bridge.items.single().copy(liveAliases = setOf(guideDigest("live-id:incoming")))
        val publication = rules.onBoard(rows + bridge.copy(items = listOf(link)))
        val shown = LiveStationBoard(rows, emptyMap(), false, rules, published = publication)
        assertSame(rules, shown.locks)
        assertEquals(listOf("control"), shown.channels.map { it.id })
        assertTrue(LiveStationBoard(rows, emptyMap(), false, rules, published = rules.pending).channels.isEmpty())
    }

    @Test fun detailRetainsEveryVideoAliasCheckedBeforeParsing() {
        val policy = rules.onBoard(listOf(group("incoming")))
        for (key in listOf("videoId", "video_id", "defaultVideoId", "default_video_id", "resumeId", "unrelated")) {
            val item = JSONObject("""{"id":"film","name":"Film","type":"movie","videos":[{"id":"video","$key":"incoming"}]}""")
            val detail = EngineState.parseMetaDetail("""{"metaItems":[{"request":{"base":"$source"},
                "content":{"type":"Ready","content":$item}}]}""")
            assertEquals(key, key == "unrelated", policy.allowsMetadata(playlist, item))
            assertEquals(key, key == "unrelated", policy.allowsGeneral(checkNotNull(detail)))
        }
    }

    @Test fun directRowsAndPlaybackAliasesMustMatchTheirOwnInstallation() {
        val policy = board(group("incoming")).policy(rules, session, viewer, 3L)
        fun streams(base: String) = EngineState.parseStreamGroups("""{"streams":[{"request":{"base":"$base"},
            "content":{"type":"Ready","content":[
            {"name":"Secret","videoId":"incoming","url":"https://sample.invalid/one"},
            {"name":"Alias","behaviorHints":{"defaultVideoId":"incoming"},"url":"https://sample.invalid/two"},
            {"name":"Film","url":"https://sample.invalid/three"}]}}]}""")
        assertEquals(listOf("Film"), policy.generalStreams(streams(source)).single().streams.map { it.title })
        assertEquals(3, policy.generalStreams(streams(other)).single().streams.size)
        assertTrue(rules.pending.generalStreams(streams(source)).isEmpty())
        assertFalse(rules.pending.allowsGeneral(MediaType.MOVIE, "unknown"))
    }
}
