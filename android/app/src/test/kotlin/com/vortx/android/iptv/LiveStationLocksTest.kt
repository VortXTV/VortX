package com.vortx.android.iptv

import com.vortx.android.engine.EngineState
import com.vortx.android.engine.nativeContinueWatchingItem
import com.vortx.android.engine.nativeSavedLibraryItem
import com.vortx.android.home.mergeHomePreviews
import com.vortx.android.model.DiscoverCatalogOption
import com.vortx.android.model.DiscoverFilters
import com.vortx.android.model.DiscoverResult
import com.vortx.android.model.DiscoverTypeOption
import com.vortx.android.model.mergeDiscoverPreviews
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.data.AddonManagementSnapshot
import com.vortx.android.data.CatalogRepository
import com.vortx.android.data.HomeUpdate
import com.vortx.android.data.PreviewCatalogRepository
import com.vortx.android.model.InstalledAddon
import com.vortx.android.model.MediaRelation
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import org.junit.Assert.*
import org.junit.Test

class LiveStationLocksTest {
    private val owner = ContinueWatchingOwner("viewer", guideDigest("private owner"), "account.a", true, 11)
    private val one = "https://a.invalid/list/manifest.json"
    private val two = "https://b.invalid/list/manifest.json"
    private val private = MetaItem("secret", MediaType.TV, "Private", poster = "poster", logo = "logo",
        providerNumbers = setOf(984))
    private val ordinary = MetaItem("ordinary", MediaType.TV, "Ordinary")
    private val alternate = private.copy(name = "Other source", poster = null, logo = null, providerNumbers = emptySet())
    private fun row(base: String, name: String, vararg items: MetaItem) =
        Catalog("$base|tv|$name", name, items.toList(), type = "tv")
    private val locked = row(one, "Hidden", private)
    private val shared = row(one, "Other group", private.copy(name = "Alias"), ordinary)
    private val other = row(two, "Elsewhere", alternate)
    private val rows = listOf(locked, shared, other)
    private val source = guideDigest(one)
    private val raw = LiveStationBoard(rows)
    private val group = raw.playlists.getValue(source).first()
    private val channel = group.items.single().channel
    private val rules = LiveLockRules().withPlaylist(source, LivePlaylistLocks().toggleGroup(group))

    @Test fun groupLockRemovesArtworkAliasesGuideFavouritesRemindersAndNumberTuning() {
        val board = LiveStationBoard(rows, emptyMap(), false, rules)
        assertEquals(listOf(shared.title, other.title), board.rows.map { it.title })
        assertEquals(listOf(ordinary, alternate), board.rows.flatMap { rail -> rail.items.map { it.item } })
        assertFalse(board.playlists.values.flatten().any { it.title == locked.title })
        assertTrue(board.saved(listOf(channel.key, "tv|secret")).isEmpty())
        assertNull(board.byKey[channel.key])
        assertFalse(board.showsReminder(LiveReminder(channel.key, "Private", "Programme", 20, 50,
            stationKey = channel.stationKey)))
        assertFalse(board.showsReminder(LiveReminder("tv|secret", "Private", "Programme", 20, 50)))
        assertFalse(board.visibleNumbers(LiveChannelNumbers.lineup(raw.allChannels)).byNumber.containsKey(984))
        assertTrue(GuideBrowse.search(board.channels, emptyMap(), 0, "Private", false).isEmpty())
        assertTrue(liveNeighbours(rows, private, board).isEmpty())
        assertSame(alternate, board.rows.last().items.single().item)
    }

    @Test fun missingLoadingOrChangedGroupsNeverExposeAProtectedStationThroughAnotherRail() {
        for (partial in listOf(listOf(shared, other), listOf(locked.copy(items = emptyList()), shared),
                listOf(locked.copy(pageLoading = true), shared), listOf(locked, shared.copy(id = "invalid")))) {
            val board = LiveStationBoard(partial, emptyMap(), false, rules)
            assertFalse(board.channels.any { it.addonBase != two && it.id == private.id })
            assertFalse(board.showsReminder(LiveReminder("tv|secret", "Private", "Programme", 20, 50)))
        }
        val incoming = ordinary.copy(id = "new", name = "New")
        val board = LiveStationBoard(listOf(locked.copy(items = listOf(incoming)),
            shared.copy(items = listOf(incoming, private, ordinary))), emptyMap(), false, rules)
        assertEquals(listOf(ordinary), board.rows.single().items.map { it.item })
    }

    @Test fun stationLocksAndSettingsAreIndependentAndResettingTheLayoutCannotUnlock() {
        val station = LivePlaylistLocks().toggleChannel(channel)
        val policy = LiveLockRules(settings = true).withPlaylist(source, station)
        val board = LiveStationBoard(rows, mapOf(source to LiveChannelLayout()), false, policy)
        assertTrue(board.rows.none { rail -> rail.items.any { it.channel.key == channel.key } })
        assertTrue(board.byKey.containsKey(raw.channels.last().key))
        val after = policy.withPlaylist(source, station.toggleChannel(channel))
        assertFalse(after.protected)
        assertTrue(after.settings)
        assertEquals(raw.rows, LiveStationBoard(rows, emptyMap(), false, after).rows)
    }

    @Test fun unboundSearchLibraryHomeAndTitleLinksCannotReinterpretPrivateIdsAsMovies() {
        val movie = MetaItem("legitimate", MediaType.MOVIE, "Film")
        val alias = private.copy(type = MediaType.MOVIE)
        val mix = Catalog("mix", "More", listOf(private, alias, movie), type = "movie")
        assertEquals(listOf(mix.copy(items = listOf(movie))), rules.generalRows(rows + mix))
        assertEquals(listOf(movie), rules.generalItems(mix.items))
        assertFalse(rules.allowsGeneral(alias.type, alias.id))
        assertFalse(rules.allowsGeneral(ordinary.type, ordinary.id))
        assertTrue(rules.allowsGeneral(movie.type, movie.id))
        assertSame(rows, LiveLockRules().generalRows(rows))
    }

    @Test fun onlyOpaqueKeysPersistCorruptionDeniesAndMissingFilesStayUnrestricted() {
        val text = rules.copy(settings = true).encode()
        for (unsafe in listOf("Hidden", "Private", "poster", "logo", "secret", "viewer", ".invalid", "account.a")) {
            assertFalse(text.contains(unsafe))
        }
        assertEquals(rules.copy(settings = true), LiveLockRules.decode(text))
        assertEquals(LiveLockRules(), LiveLockRules.decode(null))
        for (bad in listOf("", "{}", text.replace(source, "x"), text.replace("true", "\"true\""),
                text.take(text.length / 2), text + "garbage", text + "{}")) {
            val rejected = LiveLockRules.decode(bad)
            assertTrue(rejected.unavailable)
            assertTrue(rejected.settings)
            assertTrue(LiveStationBoard(rows, emptyMap(), false, rejected).rows.isEmpty())
        }
    }

    @Test fun rejectedStaleWrongPlaylistAndExpiredApprovalsCannotArmAnotherRoute() {
        var now = 100L
        var current = true
        val route = Any()
        val otherRoute = Any()
        val ticket = LiveLockChallenge(owner, source, route, { current }, { now })
        assertNull(ticket.finish(false))
        assertNull(ticket.finish(true))
        val grant = LiveLockChallenge(owner, source, route, { current }, { now }).finish(true)!!
        assertTrue(grant.permits(owner, source, route))
        assertFalse(grant.permits(owner, guideDigest(two), route))
        assertFalse(grant.permits(owner, null, route))
        assertFalse(grant.permits(owner, source, otherRoute))
        for (changed in listOf(owner.copy(revision = 12), owner.copy(profileId = "kid"),
                owner.copy(principal = "account.b"), owner.copy(accountSlot = guideDigest("elsewhere")))) {
            assertFalse(grant.permits(changed, source, route))
        }
        now += 120_000
        assertFalse(grant.permits(owner, source, route))
        val old = LiveLockChallenge(owner, source, route, { current }, { now })
        current = false
        assertNull(old.finish(true))
        current = true
        assertNull(old.finish(true))
        val late = LiveLockChallenge(owner, null, route, { true }, { now })
        now += 120_000
        assertNull(late.finish(true))
        val cancelled = LiveLockChallenge(owner, null, route, { true }, { now })
        val settings = cancelled.finish(true)!!
        cancelled.close()
        assertFalse(settings.permits(owner, null, route))
    }

    @Test fun committedChoicesAreAccountBoundAndAnOldEditorCannotReplaceANewerRule() {
        val dir = java.nio.file.Files.createTempDirectory("station-locks-test").toFile()
        try {
            val store = LiveLockStore(dir)
            val first = store.read(owner.accountSlot)
            val route = Any()
            val grant = LiveLockChallenge(owner, source, route, { true }, { 1 }).finish(true)!!
            val saved = store.savedChanges.value
            val board = store.changes.value
            store.membershipChanged()
            assertNotSame(board, store.changes.value)
            assertSame(saved, store.savedChanges.value)
            assertSame(first, store.read(owner.accountSlot))
            val locks = LivePlaylistLocks().toggleGroup(group)
            assertFalse(store.save(first, owner, null, route, grant, settings = true))
            assertFalse(store.save(first, owner, source, Any(), grant, playlist = locks))
            assertTrue(store.save(first, owner, source, route, grant, playlist = locks))
            assertFalse(store.save(first, owner, source, route, grant, playlist = LivePlaylistLocks()))
            assertNotSame(saved, store.savedChanges.value)
            val restarted = LiveLockStore(dir)
            assertEquals(rules, restarted.read(owner.accountSlot).rules)
            assertFalse(restarted.read(guideDigest("other owner")).rules.protected)
            val setting = LiveLockChallenge(owner, null, route, { true }, { 1 }).finish(true)!!
            assertTrue(store.save(store.read(owner.accountSlot), owner, null, route, setting, settings = true))
            assertEquals(rules.copy(settings = true), LiveLockStore(dir).read(owner.accountSlot).rules)
            dir.listFiles()!!.single().writeText("damaged")
            assertTrue(LiveLockStore(dir).read(owner.accountSlot).rules.unavailable)
        } finally { dir.deleteRecursively() }
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun lateDetailAndBackupTapsCannotUseAnOldPublicationOrBorrowTheSameIdFromAnotherList() = runTest {
        val dir = java.nio.file.Files.createTempDirectory("station-routes-test").toFile()
        try {
            val store = LiveLockStore(dir)
            val event = MetaItem("live-match", MediaType.MOVIE, "Match", liveEvidence = true)
            val updates = MutableStateFlow(HomeUpdate(rows + row(one, "Event", event),
                profileId = owner.profileId, owner = owner))
            val repo = object : CatalogRepository by PreviewCatalogRepository(0) {
                override fun homeUpdates() = updates
                override fun continueWatchingOwner() = owner
                override suspend fun addonManagementSnapshot() = Result.success(AddonManagementSnapshot(emptyList()))
            }
            val vm = LiveViewModel(repo, backgroundScope, liveLocks = store)
            runCurrent()
            val opened = requireNotNull(vm.channelVisit(private, 1, channel.key))
            assertTrue(opened.current())
            val route = Any()
            val grant = LiveLockChallenge(owner, source, route, { true }, { 0 }).finish(true)!!
            assertTrue(store.save(store.read(owner.accountSlot), owner, source, route, grant,
                playlist = LivePlaylistLocks().toggleGroup(group)))
            assertFalse(opened.current())
            assertNull(vm.channelVisit(private, 2, channel.key))
            assertNull(vm.channelVisit(shared.items.first(), 2, channel.key))
            assertNull(vm.backupIndex(raw, opened.board, owner) { true })
            val visit = requireNotNull(vm.channelVisit(ordinary, 2))
            assertTrue(visit.station.exclusive)
            assertFalse(vm.admitsChannel(visit, private))
            assertEquals(listOf(one), visit.station.providers(listOf(one, two), owner, ordinary.type, ordinary.id) { it })
            val match = requireNotNull(vm.channelVisit(event, 3))
            assertSame("A scheduled event projected as a movie still needs its exact playlist",
                match.station, match.selectionFor(3, event))
            val alternative = requireNotNull(vm.channelVisit(alternate, 3, raw.channels.last().key))
            assertEquals(listOf(two), alternative.station.providers(listOf(one, two), owner, alternate.type, alternate.id) { it })
            updates.value = HomeUpdate(listOf(Catalog("movie", "Movies", listOf(MetaItem("v", MediaType.MOVIE, "Film")), type = "movie")),
                sequence = 2, owner = owner, profileId = owner.profileId, authoritative = true)
            runCurrent()
            assertFalse(alternative.current())
            assertEquals("Main still needs the editor to retire locks on a missing last playlist", owner, vm.boardOwner.value)
        } finally { dir.deleteRecursively() }
    }

    @Test fun unlockedSettingsCannotRestoreProtectedRelatedTitlesOrDisableOtherVideoAddons() {
        val related = MediaRelation(MediaRelation.Kind.RELATED, private)
        val movie = MediaRelation(MediaRelation.Kind.RELATED, MetaItem("film", MediaType.MOVIE, "Ordinary"))
        assertEquals(listOf(movie), rules.generalRelations(listOf(related, movie)))
        val liveManifest = """{"manifest":{"types":["series"],"catalogs":[{"type":"linear"}]}}"""
        val ordinaryManifest = """{"manifest":{"types":["movie"],"catalogs":[{"type":"movie"}]}}"""
        val direct = InstalledAddon(one, "List", rawDescriptorJson = liveManifest)
        val movies = InstalledAddon(two, "Films", rawDescriptorJson = ordinaryManifest)
        assertFalse(LiveLockRules().protectsSource(direct))
        assertTrue(LiveLockRules(settings = true).protectsSource(direct))
        assertFalse(LiveLockRules(settings = true).protectsSource(movies))
        assertTrue(LiveLockRules(settings = true).protectsSource(direct.copy(rawDescriptorJson = "broken")))
        assertTrue(rules.protectsSource(direct.copy(rawDescriptorJson = ordinaryManifest)))
        assertFalse(rules.protectsSource(movies))
    }

    @Test fun onlyAnImdbSeriesCalendarCanRemainVisibleBesideAStationLock() {
        val calendar = """ "behaviorHints":{"defaultVideoId":null,"hasScheduledVideos":true} """
        fun title(id: String = "tt9335498", type: String = "series", flags: String = calendar) =
            """{"id":"$id","type":"$type","name":"Demon Slayer",$flags}"""
        fun detail(raw: String) = requireNotNull(EngineState.parseMetaDetail(
            """{"metaItems":[{"content":{"type":"Ready","content":$raw}}]}"""))
        fun visible(raw: String): Boolean {
            val item = EngineState.parseLibrary("""{"catalog":[$raw]}""").single()
            val meta = detail(raw)
            return !item.liveEvidence && !meta.liveEvidence && rules.allowsGeneral(item) && rules.allowsGeneral(meta)
        }
        for (id in listOf("tt123456", "tt9335498", "tt1234567890")) assertTrue(visible(title(id)))
        for (id in listOf("tt12", "tt12345", "tt12345678901", "tt123456x", "tt１２３４５６", "channel:1"))
            assertFalse(visible(title(id)))
        assertFalse(visible(title(type = "movie")))
        for (flag in listOf("live", "isLive", "is_live", "scheduled", "isScheduled", "is_scheduled",
            "hasScheduledVideos", "has_scheduled_videos")) {
            assertFalse(visible(title(flags = """"$flag":true,$calendar""")))
            if (flag != "hasScheduledVideos") assertFalse(visible(title(
                flags = """"behaviorHints":{"$flag":true,"hasScheduledVideos":true}""")))
        }
        for (key in listOf("defaultVideoId", "featuredVideoId", "default_video_id", "featured_video_id"))
            assertFalse(visible(title(flags = """"behaviorHints":{"$key":"station","hasScheduledVideos":true}""")))
        assertFalse(visible(title(flags = """"_id":"different",$calendar""")))
        val saved = nativeSavedLibraryItem(org.json.JSONObject(title()).put("kind", "standard"))
        val history = org.json.JSONObject(title()).put("metaId", saved.id).put("offsetMs", 20).put("durationMs", 50)
        history.remove("id")
        val resumed = nativeContinueWatchingItem(history, listOf(saved))
        assertEquals(listOf(saved, resumed), rules.generalItems(listOf(saved, resumed)))
        assertFalse(LiveLockRules(unavailable = true).allowsGeneral(saved))
        val alias = org.json.JSONObject(title()).put("videoId", private.id)
        assertFalse(rules.allowsMetadata(source, alias))
        val library = title().replace(""""id"""", """"_id"""")
        assertTrue(rules.allowsGeneral(EngineState.parseLibrary("""{"catalog":[$library]}""").single()))
        val current = EngineState.parseContinueWatching(
            """{"items":[${library.dropLast(1)},"state":{"timeOffset":20000,"duration":50000}}]}""").single()
        assertTrue(rules.allowsGeneral(current))
        val episode = """{"id":"tt9335498:1:1","season":1,"episode":1,"title":"Pilot"}"""
        val normal = title().dropLast(1) + ""","videos":[$episode]}"""
        assertTrue(visible(normal))
        val child = title().dropLast(1) + ""","videos":[${title()}]}"""
        assertTrue(detail(child).liveEvidence)
        assertFalse(rules.allowsGeneral(detail(child)))
        val streams = EngineState.parseStreamGroups("""{"streams":[{"content":{"type":"Ready","content":[
            ${title().dropLast(1)},"url":"https://a.invalid/stream"}]}}]}""")
        assertTrue(streams.single().streams.single().liveEvidence)
        assertTrue(rules.generalStreams(streams).isEmpty())
    }

    @Test fun lateMixedRowsCannotTurnLiveFlagsOrScheduledChannelsIntoFilms() {
        for (field in listOf("is_live", "is_scheduled", "has_scheduled_videos")) {
            val raw = org.json.JSONObject().put(field, true)
            assertTrue(raw.liveEvidence())
            assertTrue(org.json.JSONObject().put("behaviorHints", raw).liveEvidence())
        }
        val preview = """{"catalogs":[[{"request":{"path":{"id":"mix","type":"movie"}},
            "content":{"type":"Ready","content":[
            {"id":"late","type":"Sports","name":"Match"},
            {"id":"other","type":"movie","name":"Schedule","behaviorHints":{"hasScheduledVideos":true}},
            {"id":"new","type":"series","name":"Broadcast","isLive":true},
            {"id":"ordinaryFilm","type":"movie","name":"Feature"}]}}]]}"""
        val rows = EngineState.parseCatalogs(preview)
        val entries = rows.single().items
        assertEquals(4, entries.size)
        assertEquals(listOf("Feature"), rules.generalRows(rows).single().items.map { it.name })
        val earlier = MetaItem("late", MediaType.MOVIE, "First")
        assertEquals(listOf("Feature"), rules.generalItems(mergeHomePreviews(listOf(earlier), entries)).map { it.name })
        val discover = EngineState.parseDiscoverCatalogs(preview).single().items
        assertEquals(listOf("Feature"), rules.generalItems(mergeDiscoverPreviews(listOf(earlier) + discover)).map { it.name })
        val saved = nativeSavedLibraryItem(org.json.JSONObject("""{"kind":"standard","id":"other","type":"event","name":"Item"}"""))
        val resumed = nativeContinueWatchingItem(org.json.JSONObject("""{"metaId":"other","name":"Playback","offsetMs":20,"durationMs":50}"""), listOf(saved))
        assertTrue(rules.generalItems(listOf(saved, resumed)).isEmpty())
    }

    @Test fun oldLiveDiscoveryCannotLeaveAGroupNameOrPageCursor() {
        val movies = DiscoverTypeOption("Movie", false, "movie")
        val filters = DiscoverFilters(types = listOf(DiscoverTypeOption("TV", true, "tv"), movies),
            catalogs = listOf(DiscoverCatalogOption("Private", true, "private")), hasNextPage = true)
        val result = rules.generalDiscover(DiscoverResult(listOf(private), filters, "opaque", owner))
        assertEquals(DiscoverResult(filters = DiscoverFilters(types = listOf(movies)), owner = owner), result)
    }

    @Test fun safeNeighboursRemainReachableAndNeverStepThroughALockedGroup() {
        val next = MetaItem("next", MediaType.TV, "Next")
        val lineup = listOf(row(one, "Before", ordinary), locked, row(one, "After", next))
        val board = LiveStationBoard(lineup, emptyMap(), false, rules)
        assertEquals(listOf(true to next), liveNeighbours(lineup, ordinary, board))
        assertEquals(listOf(false to ordinary), liveNeighbours(lineup, next, board))
        assertFalse(board.byKey.containsKey("tv|ordinary"))
    }

    @Test fun noEditorGrantExistsUntilSystemConfirmationSucceeds() {
        val route = Any()
        val rejected = LiveLockChallenge(owner, source, route, { true }, { 10 })
        assertFalse(rejected.Grant(10).permits(owner, source, route))
        assertNull(rejected.finish(false))
        assertFalse(rejected.Grant(10).permits(owner, source, route))
        val expired = LiveLockChallenge(owner, source, route, { true }, { 10 })
        val approval = expired.finish(true)!!
        assertTrue(approval.permits(owner, source, route))
        assertFalse(expired.Grant(10).permits(owner, source, route))
    }

    @Test fun alternateVideoAndEpisodeTargetsCannotReintroduceAProtectedId() {
        val movie = com.vortx.android.model.MetaDetail("film", MediaType.MOVIE, "Film")
        assertTrue(rules.allowsGeneral(movie))
        assertFalse(rules.allowsGeneral(movie.copy(movieVideoId = private.id)))
        val episode = com.vortx.android.model.Episode(private.id, "Episode", 1, 1)
        assertFalse(rules.allowsGeneral(movie.copy(type = MediaType.SERIES, videos = listOf(episode))))
        val detail = EngineState.parseMetaDetail("""{"metaItems":[{"content":{"type":"Ready","content":{
            "id":"show","name":"Show","type":"series","videos":[{"id":"late","isLive":true}]}}}]}""")!!
        assertFalse(rules.allowsGeneral(detail))
        assertTrue(LiveLockRules().allowsGeneral(detail))
    }

    @Test fun onlyUnboundLiveStreamRowsAreRemovedFromMixedMovieResults() {
        val rows = EngineState.parseStreamGroups("""{"streams":[{"content":{"type":"Ready","content":[
            {"name":"Broadcast","url":"https://a.invalid/first","isLive":true},
            {"name":"Schedule","url":"https://a.invalid/second","behaviorHints":{"hasScheduledVideos":true}},
            {"name":"VOD","url":"https://a.invalid/film"}]}}]}""")
        assertEquals(3, rows.single().streams.size)
        assertSame(rows, LiveLockRules().generalStreams(rows))
        assertEquals(listOf("VOD"), rules.generalStreams(rows).single().streams.map { it.title })
        assertTrue(rules.generalStreams(rows.map { it.copy(streams = it.streams.take(2)) }).isEmpty())
    }

    @Test fun lostViewerApprovalCannotReturnWhenTheSameProfileComesBack() {
        val route = Any()
        var current = true
        val ticket = LiveLockChallenge(owner, source, route, { current }, { 1 })
        val grant = ticket.finish(true)!!
        current = false
        assertFalse(grant.permits(owner, source, route))
        current = true
        assertFalse(grant.permits(owner, source, route))
    }

    @Test fun watchNextRefreshWithholdsKnownStationAliasesAndKeepsOrdinaryMovies() {
        val film = MetaItem("film", MediaType.MOVIE, "Film")
        val alias = MetaItem(private.id, MediaType.MOVIE, "Alias")
        val history = com.vortx.android.data.ContinueWatchingSnapshot(owner, listOf(private, alias, film))
        val received = com.vortx.android.tv.watchNextPublication(owner, Result.success(history), rules)!!
        assertEquals(listOf(film.id), received.items.map { it.id })
        assertEquals(emptyList<String>(), com.vortx.android.tv.watchNextPublication(owner,
            Result.success(history.copy(items = listOf(alias))), rules)!!.items.map { it.id })
    }

    @Test fun incompleteGroupExplainsWhyAnEntirePlaylistIsWithheldAndRemainsEditable() {
        val pending = LiveStationBoard(listOf(locked.copy(hasNextPage = true), shared, other), emptyMap(), false, rules)
        assertTrue(pending.incompleteLocks)
        assertEquals(listOf(alternate), pending.rows.flatMap { it.items.map { listing -> listing.item } })
        assertFalse(LiveStationBoard(rows, emptyMap(), false, rules).incompleteLocks)
        val missing = LiveStationBoard(emptyList(), emptyMap(), false, rules)
        assertTrue(missing.incompleteLocks)
        assertTrue(source in missing.lockSources)
    }
}
