package com.vortx.android.debrid

import com.vortx.android.model.SourceInstallation
import com.vortx.android.ui.screens.landingAfter
import com.vortx.android.usenet.AddonUsenetRoutes
import com.vortx.android.usenet.AddonUsenetSelection
import com.vortx.android.usenet.AddonUsenetStore
import com.vortx.android.usenet.NativeNzbTransport
import com.vortx.android.usenet.UsenetFallbackCreates
import com.vortx.android.usenet.UsenetPlaybackProviders
import com.vortx.android.usenet.UsenetProviderRead
import com.vortx.android.usenet.UsenetProviderServer
import com.vortx.android.usenet.UsenetProviderServerList
import com.vortx.android.engine.debridResolveTarget
import com.vortx.android.engine.usenetPlaybackFailure
import com.vortx.android.engine.usenetResolveTarget
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.StreamSource
import com.vortx.android.ui.viewmodel.DebridCacheEvidence
import com.vortx.android.ui.viewmodel.debridCandidateFor
import com.vortx.android.ui.viewmodel.debridEpisodeForResolve
import com.vortx.android.ui.viewmodel.episodeForResolve
import com.vortx.android.ui.viewmodel.forOwner
import com.vortx.android.ui.viewmodel.routeStillCurrent
import com.vortx.android.ui.viewmodel.nativeDebridResumeRef
import com.vortx.android.ui.viewmodel.ownerBoundResult
import com.vortx.android.ui.viewmodel.torrentServicesFromCacheHits
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import org.json.JSONArray
import org.json.JSONObject

class DebridPlaybackProvenanceTest {

    @Test
    fun engineTargetCarriesInfoHashSelectedEpisodeAndFileIndexTogether() {
        val selected = Episode(
            id = "series:2:7",
            title = "Episode 7",
            season = 2,
            episode = 7,
        )
        val source = StreamSource(
            id = "opaque-handle#name",
            addon = "Test",
            title = "Season pack",
            isTorrent = true,
            infoHash = "authoritative-hash",
            fileIdx = 14,
        )

        val target = source.debridResolveTarget("fallback-handle", selected)

        assertEquals("authoritative-hash", target.infoHash)
        assertEquals(DebridResolver.Episode(2, 7), target.episode)
        assertEquals(14, target.fileIdx)
    }

    @Test
    fun engineTargetUsesHandleAndNoEpisodeForMovieSource() {
        val source = StreamSource(
            id = "fallback-handle#name",
            addon = "Test",
            title = "Movie",
            isTorrent = true,
            infoHash = null,
            fileIdx = 3,
        )

        val target = source.debridResolveTarget("fallback-handle", null)

        assertEquals("fallback-handle", target.infoHash)
        assertNull(target.episode)
        assertEquals(3, target.fileIdx)
    }

    @Test
    fun usenetTargetCarriesNzbHashRegexEpisodeAndFileIndexTogether() {
        val selected = Episode(
            id = "series:3:4",
            title = "Episode 4",
            season = 3,
            episode = 4,
        )
        val source = StreamSource(
            id = "opaque-source",
            addon = "Test",
            title = "Season pack",
            infoHash = "torrent-field-must-not-supply-usenet-identity",
            usenetKnownHash = "Authoritative-NZB-MD5",
            fileIdx = 9,
            nzbUrl = "https://example.invalid/fetch/pack",
            fileMustInclude = "(?i)S03E04.*\\.mkv$",
        )

        val target = source.usenetResolveTarget(selected)

        assertEquals("https://example.invalid/fetch/pack", target.nzbUrl)
        assertEquals("Authoritative-NZB-MD5", target.knownHash)
        assertEquals("(?i)S03E04.*\\.mkv$", target.fileMustInclude)
        assertEquals(DebridResolver.Episode(3, 4), target.episode)
        assertEquals(9, target.fileIdx)
    }

    @Test
    fun usenetResolveErrorsDescribeTheUsenetFailure() {
        assertEquals(
            "Usenet playback needs a TorBox debrid key or configured native NNTP provider.",
            usenetPlaybackFailure(DebridResolver.DebridException.NoKey).message,
        )
        assertEquals(
            "No playable video matched this Usenet source.",
            usenetPlaybackFailure(DebridResolver.DebridException.NoMatchingFile).message,
        )
        assertEquals(
            "TorBox is still preparing this NZB. It carries on in your account, so select this source again later to play it without starting over.",
            usenetPlaybackFailure(DebridResolver.DebridException.NotReady).message,
        )
        assertEquals(
            "Stopped waiting. TorBox carries on preparing this NZB in your account, so select this source again later to play it.",
            usenetPlaybackFailure(DebridResolver.DebridException.WaitStopped).message,
        )
        assertEquals(
            "Stopped waiting.",
            usenetPlaybackFailure(DebridResolver.DebridException.WaitStoppedBeforeJob).message,
        )
        // An own-provider failure names its actual cause, not a generic or TorBox message.
        val refused = com.vortx.android.usenet.NativeNzbTransport.Unavailable("nzb_indexer_error_code_501")
        assertEquals(com.vortx.android.usenet.UsenetFailureMessages.forLocalReason("nzb_indexer_error_code_501"),
            usenetPlaybackFailure(refused).message)
        val bare = com.vortx.android.usenet.NativeNzbTransport.Unavailable()
        assertTrue(bare === usenetPlaybackFailure(bare))
    }

    private enum class Interruption {
        SIGN_OUT_DURING_LOOKUP, SIGN_OUT_AFTER_ISSUE, CANCEL_LOOKUP,
        ROTATE_DURING_LOCAL_READ, ROTATE_BEFORE_CACHE_HINT, ROTATE_BEFORE_REUSE
    }

    @Test
    fun onlyTheUnissuedFallbackMayBeRetriedAfterAnInterruption() = runBlocking {
        for (event in Interruption.entries) {
            val identity = java.util.UUID.randomUUID().toString()
            val signedIn = DebridAccountOwnerState.Account(identity, generation = 1)
            val state = java.util.concurrent.atomic.AtomicReference<DebridAccountOwnerState>(signedIn)
            val keys = DebridKeys(InMemoryStore(), DebridAccountOwnerBinding().apply { bind { state.get() } })
            check(keys.setKey(DebridService.TOR_BOX, "fixture"))
            val calls = java.util.concurrent.CopyOnWriteArrayList<String>()
            val reading = CompletableDeferred<Unit>()
            val disconnected = java.util.concurrent.CountDownLatch(1)
            val resolver = DebridResolver(keys, usenetBase = "https://fixture.invalid/usenet", connection = { address ->
                object : HttpURLConnection(URL(address)) {
                    override fun connect() = Unit
                    override fun disconnect() = disconnected.countDown()
                    override fun usingProxy() = false
                    override fun getOutputStream() = ByteArrayOutputStream()
                    override fun getResponseCode() = 200
                    override fun getInputStream(): ByteArrayInputStream {
                        val path = url.path.substringAfterLast('/')
                        calls += path
                        if (event == Interruption.CANCEL_LOOKUP && reading.complete(Unit)) {
                            check(disconnected.await(5, java.util.concurrent.TimeUnit.SECONDS))
                        }
                        if ((event == Interruption.SIGN_OUT_DURING_LOOKUP && path == "mylist") ||
                            (event == Interruption.SIGN_OUT_AFTER_ISSUE && path == "createusenetdownload")) {
                            state.compareAndSet(signedIn, DebridAccountOwnerState.SignedOutLocal(2))
                        }
                        val response = JSONObject().put("success", path == "mylist").put("data", JSONArray())
                        return ByteArrayInputStream(response.toString().toByteArray())
                    }
                }
            })
            val saved = object : UsenetPlaybackProviders {
                override fun snapshot(owner: DebridOwnerToken?) = UsenetProviderRead.Available(requireNotNull(owner),
                    UsenetProviderServerList(servers = listOf(UsenetProviderServer(name = "Primary", host = "own.invalid",
                        port = 563, username = "fixture", password = "fixture", maxConnections = 2, useSSL = true))), 1L).also {
                    if (event == Interruption.ROTATE_BEFORE_CACHE_HINT && state.get() == signedIn)
                        check(keys.setKey(DebridService.TOR_BOX, "replacement"))
                }
                override fun isCurrent(owner: DebridOwnerToken, expectedRevision: Long) = expectedRevision == 1L
            }
            val hash = identity.replace("-", "")
            val coordinator = DebridCoordinator(resolver, keys, usenetProviderStore = saved, protectedRuntime = null,
                nzbTransport = NativeNzbTransport(serverBase = {
                    if ((event == Interruption.ROTATE_DURING_LOCAL_READ || event == Interruption.ROTATE_BEFORE_REUSE) &&
                        state.get() == signedIn)
                        check(keys.setKey(DebridService.TOR_BOX, "replacement"))
                    throw NativeNzbTransport.Unavailable("provider_timeout", coveredPost = hash)
                }))
            val candidate = DebridCoordinator.DebridCandidate(nzbUrl = "https://fixture.invalid/item", usenetKnownHash = hash)
            suspend fun play() = runCatching {
                when {
                    event == Interruption.ROTATE_BEFORE_REUSE && state.get() == signedIn ->
                        coordinator.resolvePlaybackRef(candidate)
                    event == Interruption.ROTATE_BEFORE_CACHE_HINT && state.get() == signedIn ->
                        coordinator.resolvePlaybackRef(candidate, confirmedUsenetURLs = candidate.usenetUrls.toSet())
                    else -> withProviderPlay({ true }) { coordinator.resolvePlaybackRef(candidate, permitsUsenetFallbackCreate = true) }
                }
            }
            if (event == Interruption.CANCEL_LOOKUP) {
                val pending = async { play() }
                withTimeout(5_000) { reading.await() }
                pending.cancelAndJoin()
                assertTrue(pending.isCancelled)
            } else assertTrue(play().isFailure)
            val issued = listOf("mylist", "createusenetdownload")
            val before = when (event) {
                Interruption.ROTATE_DURING_LOCAL_READ, Interruption.ROTATE_BEFORE_CACHE_HINT, Interruption.ROTATE_BEFORE_REUSE -> emptyList()
                Interruption.SIGN_OUT_AFTER_ISSUE -> issued
                else -> listOf("mylist")
            }
            assertEquals("interruption at $event", before, calls.toList())
            state.set(signedIn.copy(generation = 3))
            calls.clear()
            play()
            val expected = if (event == Interruption.SIGN_OUT_AFTER_ISSUE) listOf("mylist") else issued
            assertEquals("new gesture after $event", expected, calls.toList())
        }
    }

    @Test fun retiredGestureBeforeWorkerDispatchLeavesTheFallbackUnspentAndTheVaultReceiptIntact() = runBlocking {
        val account = TorrentFixture().apply { listed = false }
        val credential = account.keys.credentialSnapshot(DebridService.TOR_BOX)
        val hash = account.hash.take(32)
        var active = true
        account.onOpen = { if (it == "createusenetdownload") active = false }
        suspend fun tryCreate() = run {
            val pending = checkNotNull(UsenetFallbackCreates.claim(credential, hash)) { "no write reached the provider" }
            try {
                runCatching {
                    withProviderPlay({ active }) {
                        account.resolver.resolveUsenet("https://fixture.invalid/item", knownHash = hash,
                            expectedOwner = account.owner, fallbackClaim = pending)
                    }
                }.exceptionOrNull()
            } finally { pending.release() }
        }
        assertTrue(tryCreate() === DebridResolver.DebridException.OwnerChanged)
        assertFalse(active)
        assertEquals(listOf("mylist"), account.calls)
        assertTrue(account.writes.isEmpty())
        active = true
        assertTrue(tryCreate() === DebridResolver.DebridException.NotCached)
        assertTrue(active)
        assertEquals(listOf("mylist", "mylist"), account.calls)
        assertTrue(account.writes.isEmpty())
    }

    @Test fun anIssuedCreateSpendsTheOneFallbackDownloadEvenWithoutAReply() {
        val fixture = TorrentFixture()
        val credential = fixture.keys.credentialSnapshot(DebridService.TOR_BOX)
        val pending = checkNotNull(UsenetFallbackCreates.claim(credential, fixture.hash))
        assertNull("a pending claim still blocks a second", UsenetFallbackCreates.claim(credential, fixture.hash))
        pending.release()
        val issued = checkNotNull(UsenetFallbackCreates.claim(credential, fixture.hash))
        assertTrue(issued.spend())
        issued.release()
        assertNull("a spent claim stays spent", UsenetFallbackCreates.claim(credential, fixture.hash))
        assertFalse("a released claim cannot spend anything", pending.spend())
        checkNotNull(UsenetFallbackCreates.claim(credential, "nzb-b")).release()
    }

    @Test fun pendingFallbackCannotFollowAChangedCredentialIntoTheResolver() = runBlocking {
        val account = TorrentFixture()
        val nzb = "https://fixture.invalid/item"
        val before = account.keys.credentialSnapshot(DebridService.TOR_BOX)
        val pending = checkNotNull(UsenetFallbackCreates.claim(before, nzb))
        var requests = 0
        val resolver = DebridResolver(account.keys, connection = { requests++; error("stale fallback request") })
        for (value in listOf("replacement", before.key)) {
            check(account.keys.setKey(DebridService.TOR_BOX, value))
            val error = runCatching {
                withProviderPlay({ true }) { resolver.resolveUsenet(nzb, expectedOwner = account.owner, fallbackClaim = pending) }
            }.exceptionOrNull()
            assertTrue(error === DebridResolver.DebridException.OwnerChanged)
        }
        assertEquals(0, requests)
        pending.release()
    }

    @Test
    fun coordinatorClaimsOneTorBoxDownloadPerAccountAndNzb() {
        val coordinator = source("src/main/kotlin/com/vortx/android/debrid/DebridCoordinator.kt")
        assertTrue(coordinator.contains("fallbackClaim = UsenetFallbackCreates.claim(credential, candidate.usenetKnownHash?.lowercase() ?: url)"))
        assertTrue(coordinator.contains("expectedRevision = torBoxRevision, fallbackClaim = fallbackClaim)"))
        assertTrue(coordinator.contains("releaseFallbackCreate = { fallbackClaim?.release() }"))
        // A dispatched request may already be accepted even when the response is lost.
        val resolver = source("src/main/kotlin/com/vortx/android/debrid/DebridResolver.kt").substringAfter("suspend fun resolveUsenet(")
        val create = resolver.substringAfter("val created = requestForOwner(owner)").substringBefore("onCreateAcknowledged()")
        assertTrue(create.contains("issueOnce(") && create.contains("if (fallbackClaim?.spend() == false) throw DebridException.OwnerChanged"))
        val transport = resolver.substringAfter("private suspend fun issueOnce(").substringBefore("private fun requireSuccess(")
        assertTrue(transport.contains("sendCancellable(conn::disconnect, beforeDispatch)"))
        assertTrue(transport.contains("sendCancellable(call::cancel, beforeDispatch)"))
        val worker = resolver.substringAfter("val request = Runnable {").substringBefore("if (outcome.isFailure)")
        val dispatch = worker.indexOf("beforeDispatch?.invoke()")
        assertTrue(worker.indexOf("throw DebridException.OwnerChanged") in 0 until dispatch &&
            worker.lastIndexOf("if (!cont.isActive)") in 0 until dispatch && worker.indexOf("block()") > dispatch)
        // A viewer's wait reaches the TorBox leg, and the route's budget grows to hold it.
        assertTrue(coordinator.contains("wait = usenetWait"))
        assertTrue(coordinator.contains("timeoutMs = usenetRouteTimeoutMs(usenetWait)"))
        val owner = DebridOwnerToken(DebridOwnerScope.Account("owner-test-a"), 1)
        val a = DebridCredentialSnapshot("key-a", 1, owner)
        val b = a.copy(key = "key-b", revision = 2)
        val id = java.util.UUID.randomUUID().toString()
        val first = checkNotNull(UsenetFallbackCreates.claim(a, id))
        assertNull(UsenetFallbackCreates.claim(a, id))
        val rotated = checkNotNull(UsenetFallbackCreates.claim(b, id))
        val otherOwner = owner.copy(scope = DebridOwnerScope.Account("owner-test-b"))
        val other = checkNotNull(UsenetFallbackCreates.claim(a.copy(owner = otherOwner), id))
        assertFalse(first.matches(b, id))
        assertFalse(first.matches(a.copy(revision = 3), id))
        assertFalse(first.matches(a.copy(owner = owner.copy(generation = 2)), id))
        assertFalse(first.matches(a, "other"))
        first.release()
        val replacement = checkNotNull(UsenetFallbackCreates.claim(a, id))
        first.release()
        assertFalse("a superseded callback cannot spend its successor", first.spend())
        assertTrue(replacement.matches(a, id))
        assertTrue(rotated.matches(b, id))
        assertNull(UsenetFallbackCreates.claim(a, id))
        replacement.release()
        assertTrue(rotated.spend())
        assertFalse(rotated.spend())
        rotated.release()
        assertNull("issued stays spent on sign-in", UsenetFallbackCreates.claim(b.copy(owner = owner.copy(generation = 2)), id))
        other.release()
    }

    @Test
    fun onlyATappedSourceMayClaimTheTorBoxFallbackDownload() {
        fun flat(path: String) = source(path).replace(Regex("\\s+"), " ")
        // The coordinator's one entry serves taps, automatic picks, its own cached races and next-episode
        // preparation. Only a tap may spend the one TorBox download an account gets per NZB.
        val coordinator = flat("src/main/kotlin/com/vortx/android/debrid/DebridCoordinator.kt")
        assertTrue("the permission is off unless a caller grants it",
            coordinator.contains("permitsUsenetFallbackCreate: Boolean = false, ): DebridPlaybackRef? = try {"))
        assertTrue("a skipped local route cannot turn a partial provider set into a complete one", coordinator.contains(
            "val allLocalRoutes = (routes.addon || candidate.orderedUsenetServers.isEmpty()) && " +
                "(routes.saved || (providerRead != null && NativeNzbInputs.cloudOnly(providerRead, emptyList())))"))
        assertTrue("no incomplete or unavailable provider set can create a fallback job", coordinator.contains(
            "val fullSet = allLocalRoutes && loginBlock == null && NativeNzbInputs.eligibleServers(addon) == addon && " +
                "NativeNzbInputs.eligibleServers(saved) == saved && " +
                "candidate.source?.usenetServers.orEmpty().let { it.isEmpty() || it == addon }"))
        assertTrue("the complete set and explicit permission must both precede the one-use claim", coordinator.contains(
            "claimFallbackCreate = { url -> if (fullSet && permitsUsenetFallbackCreate) { " +
                "val credential = keys.credentialSnapshot(DebridService.TOR_BOX) " +
                "if (credential.owner != owner || credential.revision != torBoxRevision || !current()) " +
                "throw DebridResolver.DebridException.OwnerChanged fallbackClaim = UsenetFallbackCreates.claim("))
        assertFalse("the coordinator never grants the permission itself",
            coordinator.contains("permitsUsenetFallbackCreate = true"))
        val resolver = flat("src/main/kotlin/com/vortx/android/engine/NativePlaybackResolver.kt")
        assertTrue("the platform resolver hands the caller's permission to the coordinator, never its own",
            resolver.contains("playbackLifetimeIsCurrent = nzbOwner, permitsUsenetFallbackCreate = permitsUsenetFallbackCreate)"))
        assertTrue("the coordinator also retains the tapped viewer and native mount", resolver.contains(
            "val nzbOwner = nzbPlaybackLifetime(playbackIsCurrent, lifetime?.let { it::retained }) { " +
                "com.vortx.android.profile.ProfileStore.sharedOrNull()?.preparedPlaybackAccess }"))
        assertTrue(resolver.contains("viewer != null && PlaybackOwnerEpoch.isCurrent(viewer) && access != null && " +
            "profileAccess() === access && retained?.invoke() == true"))
        assertFalse(resolver.contains("permitsUsenetFallbackCreate = true"))
        val repository = flat("src/main/kotlin/com/vortx/android/engine/NativeCatalogRepository.kt")
        assertEquals("the repository grants the permission from the tapped-source entry only", 1,
            Regex("permitsUsenetFallbackCreate = true").findAll(repository).count())
        assertTrue(repository.contains("override suspend fun resolveExplicitPick(source: StreamSource, episode: Episode?): " +
            "Result<Playable> = resolveForeground(source, episode, permitsUsenetFallbackCreate = true)"))
        assertTrue(repository.contains("override suspend fun resolveForDownload(source: StreamSource, episode: Episode?): " +
            "Result<Playable> = resolveForeground(source, episode, permitsUsenetFallbackCreate = false, download = true)"))
        // A tapped server edition can also be explicit, but cannot reach the provider fallback.
        assertTrue(repository.contains("check((server != null) == source.isMediaServer)"))
        assertTrue(repository.contains("server.resolve(source, lifetime::retained) } else " +
            "com.vortx.android.debrid.withProviderSource(sourceCurrent, read.owner.profileID)"))
        val viewModel = flat("src/main/kotlin/com/vortx/android/ui/viewmodel/DetailViewModel.kt")
        assertEquals(1, Regex("resolveExplicitPick\\(").findAll(viewModel).count())
        assertTrue(viewModel.contains("if (explicitPick) repo.resolveExplicitPick(source, episode) else repo.resolve(source, episode)"))
        assertEquals("only the detail tap and the checked server version may be explicit", 2,
            Regex("explicitPick = ").findAll(viewModel).count())
        assertTrue(viewModel.contains("if (candidate === source) resolveForOwner(source, episode, actionOwner, explicitPick = manualPick, " +
            "serverStartMs = requestedServerStart(manualPick, false, startPositionOverrideMs))"))
        assertTrue(viewModel.contains("val choice = PlayerSwitchChoice(source, automatic, switchIsCurrent)"))
        assertTrue(viewModel.contains("private val explicit = source.isMediaServer && !automatic " +
            "fun current() = !explicit || gesture?.invoke() == true"))
        assertTrue(viewModel.contains("if (current()) dispatch(explicit) else"))
        assertTrue(viewModel.contains("choice.resolve(playAdmission) { explicit -> " +
            "resolveForOwner(source, episode, actionOwner, explicitPick = explicit)"))
    }

    @Test
    fun coordinatorTriesSavedNntpInPriorityBeforeTorBoxCloudAndDoesNotSwallowCancellation() {
        val coordinator = source("src/main/kotlin/com/vortx/android/debrid/DebridCoordinator.kt")
        val usenetBranch = coordinator.substringAfter("// USENET first:")
            .substringBefore("// Raw torrent only:")

        val native = usenetBranch.indexOf("UsenetProviderFallbackPolicy.firstReady")
        val torBox = usenetBranch.indexOf("keys.isConfigured(DebridService.TOR_BOX, owner)")
        assertTrue("saved NNTP priority must be attempted before TorBox cloud", native >= 0 && native < torBox)
        assertTrue(usenetBranch.contains("catch (cancel: CancellationException)"))
        assertTrue(usenetBranch.contains("throw cancel"))
        assertTrue(usenetBranch.contains("withTimeoutOrNull(RESOLVE_TIMEOUT_MS)"))
        assertTrue(usenetBranch.contains("same NZB/file/episode selection first"))
        assertTrue(usenetBranch.contains("native.cancel()"))
        assertTrue(usenetBranch.contains("isNativeFile = true"))
    }

    @Test
    fun detailSelectionReturnsTheExactEpisodeRequestedByTheUi() {
        val first = Episode("series:2:1", "Episode 1", 2, 1)
        val second = Episode("series:2:2", "Episode 2", 2, 2)
        val detail = MetaDetail(
            id = "series",
            type = MediaType.SERIES,
            name = "Series",
            videos = listOf(first, second),
        )

        assertEquals(second, detail.episodeForResolve("series:2:2"))
        assertNull(detail.episodeForResolve("series:2:9"))
    }

    @Test
    fun playBestPreservesSeasonZeroEpisodeProvenance() {
        val special = Episode("series:0:1", "Special 1", 0, 1)

        assertEquals(DebridResolver.Episode(0, 1), special.debridEpisodeForResolve())
    }

    @Test
    fun providerResponseCannotTriggerDownstreamWorkAfterOwnerChanges() = runBlocking {
        var current = true
        var downstreamRan = false

        val error = runCatching {
            ownerFencedRequest(ownerIsCurrent = { current }) {
                current = false
                "provider-response"
            }
            downstreamRan = true
        }.exceptionOrNull()

        assertTrue(error is DebridResolver.DebridException.OwnerChanged)
        assertFalse(downstreamRan)
    }

    @Test
    fun oneUserActionCannotPublishAResultFromAnotherOwnerGeneration() = runBlocking {
        val ownerA = DebridOwnerToken(DebridOwnerScope.Account("account-a"), generation = 1)
        val ownerB = DebridOwnerToken(DebridOwnerScope.Account("account-b"), generation = 2)
        var current: DebridOwnerToken? = ownerA

        val result = ownerBoundResult(
            expectedOwner = ownerA,
            currentOwner = { current },
        ) {
            current = ownerB
            Result.success("url-from-a")
        }

        assertTrue(result.exceptionOrNull() is DebridResolver.DebridException.OwnerChanged)
    }

    @Test
    fun accountCacheEvidenceIsReadableOnlyByItsOwnerGeneration() {
        val ownerA = DebridOwnerToken(DebridOwnerScope.Account("account-a"), generation = 1)
        val ownerB = DebridOwnerToken(DebridOwnerScope.Account("account-b"), generation = 2)
        val evidence = DebridCacheEvidence(
            owner = ownerA,
            credentialRevision = 7L,
            torrentServices = mapOf("hash-a" to DebridService.PREMIUMIZE),
            usenetUrls = setOf("nzb-a"),
        )

        assertEquals(evidence, evidence.forOwner(ownerA, credentialRevision = 7L))
        assertNull(evidence.forOwner(ownerA, credentialRevision = 8L))
        assertNull(evidence.forOwner(ownerB, credentialRevision = 7L))
    }

    @Test
    fun heldEpisodeSurvivesOnlyEquivalentCurrentProbeResults() {
        val owner = DebridOwnerToken(DebridOwnerScope.Account("account"), generation = 3L)
        val fence = com.vortx.android.sources.SourceRequestFence("profile")
        val token = fence.begin("profile", "episode")
        val viewer = com.vortx.android.player.PlaybackOwnerToken()
        val hash = "a".repeat(40)
        val empty = DebridCacheEvidence(owner, 7L, emptyMap(), emptySet(), request = token,
            eventRevision = 9L, playbackOwner = viewer)
        val changed = empty.copy(competing = mapOf(hash to setOf(DebridService.REAL_DEBRID, DebridService.ALL_DEBRID)))
        fun accepts(old: DebridCacheEvidence?, latest: DebridCacheEvidence?, selected: String? = hash) =
            old.routeStillCurrent(latest, selected, owner, 7L, 9L, token, viewer)
        assertTrue(accepts(null, empty))
        for (hit in listOf(hash, "b".repeat(40))) {
            assertTrue(accepts(null, empty.copy(torrentServices = mapOf(hit to DebridService.ALL_DEBRID))))
        }
        assertTrue(accepts(empty, changed, "b".repeat(40)))
        assertTrue(accepts(changed, changed.copy()))
        assertFalse(accepts(null, empty, null)) // other plans still require the exact observation
        assertFalse(accepts(empty, null))
        assertFalse(accepts(empty, changed))
        assertFalse(accepts(changed, empty))
        for (stale in listOf(empty.copy(owner = owner.copy(generation = 4L)),
            empty.copy(credentialRevision = 8L), empty.copy(eventRevision = 10L),
            empty.copy(request = fence.begin("profile", "episode")),
            empty.copy(playbackOwner = com.vortx.android.player.PlaybackOwnerToken()))) {
            assertFalse(accepts(null, stale))
            assertFalse(accepts(stale, empty))
        }
    }

    @Test
    fun lowerRankedFailoverWinnerRetainsExactSourceOnSecondPlayResume() {
        val owner = DebridOwnerToken(DebridOwnerScope.Account("account-a"), generation = 1)
        val labeledBest = StreamSource(
            id = "best",
            addon = "Best add-on",
            title = "Labeled best 4K HDR",
            quality = "2160p HDR",
            isTorrent = true,
            infoHash = "best-hash",
        )
        val failoverWinner = StreamSource(
            id = "winner",
            addon = "Failover add-on",
            title = "Actual winner 1080p Dolby Vision Atmos",
            quality = "1080p Dolby Vision Atmos",
            isTorrent = true,
            infoHash = "winner-hash",
        )
        val playbackRef = DebridCoordinator.DebridPlaybackRef(
            url = "https://example.invalid/first",
            service = DebridService.PREMIUMIZE,
            owner = owner,
            infoHash = failoverWinner.infoHash!!,
            torrentId = 3,
            fileId = 8,
            fileIdx = 1,
        )
        val stored = nativeDebridResumeRef(
            targetId = "movie",
            winner = DebridCoordinator.PlayableWinner(
                ref = playbackRef,
                candidate = DebridCoordinator.DebridCandidate(
                    infoHash = failoverWinner.infoHash,
                    source = failoverWinner,
                ),
            ),
            fallbackSource = labeledBest,
            savedAtMs = 1L,
        )

        val firstPlay = stored.playable(
            resolvedUrl = stored.url,
            resumeMs = 0L,
            mediaRef = null,
            expectedDurationMs = 7_200_000L,
        )
        val secondPlay = stored.copy(url = "https://example.invalid/resumed").playable(
            resolvedUrl = "https://example.invalid/resumed",
            resumeMs = 42_000L,
            mediaRef = null,
            expectedDurationMs = 7_200_000L,
        )

        assertFalse(labeledBest == failoverWinner)
        assertEquals(failoverWinner, stored.source)
        assertEquals(failoverWinner.title, firstPlay.title)
        assertEquals(failoverWinner.title, secondPlay.title)
        assertTrue(firstPlay.isDolbyVision)
        assertTrue(firstPlay.isAtmos)
        assertEquals(firstPlay.isDolbyVision, secondPlay.isDolbyVision)
        assertEquals(firstPlay.isAtmos, secondPlay.isAtmos)
        assertFalse(secondPlay.viaStreamingServer)
        assertEquals(42_000L, secondPlay.startPositionMs)
    }

    @Test
    fun cacheConfirmedTorrentUsesTheProviderThatProvedTheHit() {
        val hash = "abcdef0123456789"
        val owner = DebridOwnerToken(DebridOwnerScope.Account("account-a"), generation = 1)
        val cacheHits = mapOf(
            hash to DebridCoordinator.CacheHit(
                service = DebridService.PREMIUMIZE,
                files = listOf(
                    DebridResolver.DebridFile(
                        id = 1,
                        name = "Movie.mkv",
                        shortName = "Movie.mkv",
                        size = 1_000L,
                    ),
                ),
            ),
        )
        val evidence = DebridCacheEvidence(
            owner = owner,
            credentialRevision = 3L,
            torrentServices = torrentServicesFromCacheHits(cacheHits),
            usenetUrls = emptySet(),
        )
        val candidate = debridCandidateFor(
            source = StreamSource(
                id = "torrent",
                addon = "Test",
                title = "Movie",
                isTorrent = true,
                infoHash = hash.uppercase(),
            ),
            torrentServices = evidence.torrentServices,
        )!!

        assertEquals(DebridService.PREMIUMIZE, candidate.confirmedCachedService)
        assertEquals(
            DebridService.PREMIUMIZE,
            torrentResolveService(
                confirmedCachedService = candidate.confirmedCachedService,
                configuredServices = listOf(
                    DebridService.REAL_DEBRID,
                    DebridService.PREMIUMIZE,
                ),
            ),
        )
        assertNull(
            torrentResolveService(
                confirmedCachedService = DebridService.PREMIUMIZE,
                configuredServices = listOf(DebridService.REAL_DEBRID),
            ),
        )
    }

    @Test
    fun usenetCandidateRemainsTorBoxOnlyAndDoesNotInheritTorrentProviderEvidence() {
        val nzbUrl = "https://example.invalid/release.nzb"
        val candidate = debridCandidateFor(
            source = StreamSource(
                id = "usenet",
                addon = "Test",
                title = "Usenet release",
                infoHash = "torrent-field-must-not-supply-usenet-identity",
                usenetKnownHash = "authoritative-nzb-md5",
                fileIdx = 6,
                nzbUrl = nzbUrl,
                fileMustInclude = "(?i)movie.*\\.mkv$",
            ),
            torrentServices = mapOf("unrelated" to DebridService.PREMIUMIZE),
        )!!

        assertEquals(nzbUrl, candidate.nzbUrl)
        assertEquals("authoritative-nzb-md5", candidate.usenetKnownHash)
        assertEquals("(?i)movie.*\\.mkv$", candidate.fileMustInclude)
        assertEquals(6, candidate.fileIdx)
        assertNull(candidate.confirmedCachedService)
    }

    @Test
    fun staleOwnerReferenceIsRejectedEvenInsideFreshLinkWindow() = runBlocking {
        var state: DebridAccountOwnerState =
            DebridAccountOwnerState.Account("account-a", generation = 1)
        val binding = DebridAccountOwnerBinding().apply { bind { state } }
        val store = InMemoryStore()
        val keys = DebridKeys(store, binding)
        assertTrue(keys.setKey(DebridService.REAL_DEBRID, "key-a"))
        val oldOwner = keys.ownerToken()!!
        val ref = playbackRef(oldOwner)

        state = DebridAccountOwnerState.Account("account-a", generation = 2)

        val result = DebridCoordinator(DebridResolver(keys), keys).resumePlaybackURL(
            ref = ref,
            storedUrl = ref.url,
            linkSavedAtMillis = System.currentTimeMillis(),
        )

        assertEquals("", result.url)
        assertFalse(result.refreshed)
    }

    @Test
    fun currentOwnerReferenceKeepsFreshResumeInstant() = runBlocking {
        val binding = DebridAccountOwnerBinding().apply {
            bind { DebridAccountOwnerState.Account("account-a", generation = 1) }
        }
        val keys = DebridKeys(InMemoryStore(), binding)
        assertTrue(keys.setKey(DebridService.REAL_DEBRID, "key-a"))
        val ref = playbackRef(keys.ownerToken()!!)

        val result = DebridCoordinator(DebridResolver(keys), keys).resumePlaybackURL(
            ref = ref,
            storedUrl = ref.url,
            linkSavedAtMillis = System.currentTimeMillis(),
        )

        assertEquals(ref.url, result.url)
        assertTrue(result.refreshed)
    }

    @Test
    fun ownerChangeWhileFreshResumeIsEvaluatedRejectsTheStoredUrl() = runBlocking {
        var reads = 0
        val binding = DebridAccountOwnerBinding().apply {
            bind {
                reads++
                if (reads == 1) {
                    DebridAccountOwnerState.Account("account-a", generation = 1)
                } else {
                    DebridAccountOwnerState.Account("account-b", generation = 2)
                }
            }
        }
        val keys = DebridKeys(InMemoryStore(), binding)
        val ref = playbackRef(
            DebridOwnerToken(
                DebridOwnerScope.Account("account-a"),
                generation = 1,
            ),
        )

        val result = DebridCoordinator(DebridResolver(keys), keys).resumePlaybackURL(
            ref = ref,
            storedUrl = ref.url,
            linkSavedAtMillis = System.currentTimeMillis(),
        )

        assertEquals("", result.url)
        assertFalse(result.refreshed)
    }

    @Test
    fun staleExpectedOwnerStopsPlaybackResolveBeforeProviderWork() = runBlocking {
        val binding = DebridAccountOwnerBinding().apply {
            bind { DebridAccountOwnerState.Account("account-b", generation = 2) }
        }
        val keys = DebridKeys(InMemoryStore(), binding)
        val staleOwner = DebridOwnerToken(
            DebridOwnerScope.Account("account-a"),
            generation = 1,
        )
        val candidate = DebridCoordinator.DebridCandidate(
            infoHash = "0123456789abcdef",
        )

        val result = DebridCoordinator(DebridResolver(keys), keys).resolvePlaybackRef(
            candidate = candidate,
            expectedOwner = staleOwner,
        )

        assertNull(result)
    }

    private class TorrentFixture {
        val keys = DebridKeys(InMemoryStore(), DebridAccountOwnerBinding().apply {
            bind { DebridAccountOwnerState.Account("fixture", generation = 1) }
        }).also { check(it.setKey(DebridService.TOR_BOX, "fixture-key")) }
        val owner = checkNotNull(keys.ownerToken())
        val revision = keys.currentCredentialRevision()
        val hash = java.util.UUID.randomUUID().toString().replace("-", "") + "01234567"
        val episode = DebridResolver.Episode(2, 7)
        val link = "https://media.invalid/selected"
        val file = JSONObject().put("id", 7).put("name", "Show.S02E07.mkv").put("size", 1000)
        val row = JSONObject().put("id", 35).put("hash", hash).put("files", JSONArray().put(file))
            .put("download_finished", true).put("download_present", true).put("download_state", "cached")
        val calls = mutableListOf<String>()
        val writes = mutableListOf<String>()
        val redirects = mutableListOf<Boolean>()
        var onOpen: (String) -> Unit = {}
        var onRequest: (String) -> Unit = {}
        var status: (String) -> Int = { 200 }
        var cacheReply = JSONArray()
        val cacheQueries = mutableListOf<String>()
        var listed = true
        var success = true
        var duplicate = false
        var readyLink: Any = link
        var accepted = JSONObject().put("torrent_id", 35)
        val resolver = DebridResolver(keys, connection = { address ->
            onOpen(URL(address).path.substringAfterLast('/'))
            object : HttpURLConnection(URL(address)) {
                override fun connect() = Unit
                override fun disconnect() = Unit
                override fun usingProxy() = false
                override fun getOutputStream() = ByteArrayOutputStream().also { writes += path }
                private val path = url.path.substringAfterLast('/')
                override fun getResponseCode(): Int {
                    calls += path
                    redirects += instanceFollowRedirects
                    onRequest(path)
                    return status(path)
                }
                override fun getInputStream(): ByteArrayInputStream {
                    val data = when (path) {
                        "mylist" -> if (url.query.contains("id=")) row else JSONArray().also {
                            if (listed) it.put(row)
                            if (duplicate) it.put(row)
                        }
                        "requestdl" -> {
                            val kind = if (url.path.contains("/usenet/")) "usenet" else "torrent"
                            check(url.query == kind + "_id=35&file_id=7&redirect=false" ||
                                (kind == "torrent" && url.query.endsWith("&torrent_id=35&file_id=7&redirect=false")))
                            readyLink
                        }
                        "checkcached" -> {
                            cacheQueries += url.query
                            cacheReply
                        }
                        "createusenetdownload" -> JSONObject().put("usenetdownload_id", 35)
                        "createtorrent" -> accepted
                        else -> error("unexpected dispatch")
                    }
                    return ByteArrayInputStream(JSONObject().put("success", success).put("data", data).toString().toByteArray())
                }
            }
        })

        suspend fun renew(id: Int? = 35, fileId: Int? = 7) =
            resolver.reresolveLink(DebridService.TOR_BOX, hash, id, fileId, 19, episode, owner, revision)
    }

    private class EpisodeArticleFixture(name: String = "Show.S02E07.mkv", articleBytes: Long = 1000L) {
        val account = TorrentFixture()
        val url = "https://news.invalid/article/" + account.hash + ".nzb"
        val target = Episode("show:2:7", "Seven", 2, 7)
        var active = true
        var configured = true
        val policy = AddonUsenetSelection("slot", AddonUsenetRoutes(), { configured })
        val source = StreamSource("row", "News", "1080p", nzbUrl = url, filename = name,
            videoSize = articleBytes, nativePlaybackToken = "token", sourceInstallation = SourceInstallation("slot", policy))
        init {
            account.listed = false
            account.row.put("hash", account.resolver.usenetIdentifier(url))
        }
        fun choice(row: StreamSource = source) = ChosenEpisodeUsenet.forPress(row, target, "viewer") { active }
        val press = requireNotNull(choice())
        var renewal: ProviderRenewal? = null

        suspend fun read(article: String = url, profile: String = "viewer", cloudOnly: Boolean = true,
                         episode: DebridResolver.Episode = account.episode, wait: TorBoxUsenetWait? = null,
                         options: AddonUsenetSelection = policy, knownHash: String? = null) = withProviderSource({ true }, profile) {
            com.vortx.android.usenet.NativeNzbRouting.cloud(cloudOnly, { active }) { allowed ->
                account.resolver.resolveUsenet(article, knownHash, episode = episode, expectedOwner = account.owner,
                    allowCreate = allowed, addonSelection = options, expectedRevision = account.revision, wait = wait)
            }.also { renewal = kotlinx.coroutines.currentCoroutineContext()[ProviderSource]?.renewal }
        }

        suspend fun play(grant: ChosenEpisodeUsenet = press, block: suspend () -> String = { read() }) =
            grant.resolve(source, target) { runCatching { block() } }

        suspend fun pick(row: StreamSource): Result<String> {
            val article = row.usenetUrls.single()
            account.row.put("hash", row.usenetKnownHash ?: account.resolver.usenetIdentifier(article))
            return requireNotNull(choice(row)).resolve(row, target) {
                runCatching { read(article, knownHash = row.usenetKnownHash) }
            }
        }
    }

    @Test fun animeArticleChecksSeasonFoldersSeparatelyFromTheNumberedMember() {
        val name = "[SubsPlease] Dr. Stone S3 - 01 (1080p) [AB12CD34].mkv"
        fun accepts(path: String, sole: Boolean) = com.vortx.android.engine.WatchedRelease.matchesArticleVideo(
            name, DebridResolver.DebridFile(2, path, path.substringAfterLast('/').substringAfterLast('\\'), 500_000_000L),
            DebridResolver.Episode(3, 1), soleVideo = sole)
        for (sole in listOf(true, false)) {
            assertTrue(accepts(name, sole))
            assertTrue(accepts("Season 3/$name", sole))
            assertFalse(accepts("Season 2/$name", sole))
            assertFalse(accepts("S01-S02\\$name", sole))
            assertFalse(accepts(name.replace(" - 01", " - 02"), sole))
        }
    }

    @Test fun aGroupAndTitleAbbreviationInAnArticleIsNotARegionalEdition() {
        fun accepts(title: String, member: String) = com.vortx.android.engine.WatchedRelease.matchesArticleVideo(
            "$title.S05E01.1080p.BluRay.x264-TEAM",
            DebridResolver.DebridFile(2, member, member, 1_400_000_000L),
            DebridResolver.Episode(5, 1), soleVideo = true)
        assertTrue(accepts("Breaking.Bad", "team-bb.s05e01.1080p.mkv"))
        assertFalse(accepts("Breaking.Bad", "team-uk.s05e01.1080p.mkv"))
        assertFalse(accepts("Breaking.Bad", "other-bb.s05e01.1080p.mkv"))
        assertFalse(accepts("Breaking.Bad", "team-bb.s05e02.1080p.mkv"))
        assertFalse(accepts("The.Office.US", "The.Office.UK.S05E01.1080p.mkv"))
    }

    @Test fun soleArticleDoesNotMistakeACodecOrHeightForAnEpisode() {
        val name = "show.207.mkv"
        val file = DebridResolver.DebridFile(2, name, name, 500_000_000L)
        fun accepts(episode: Int) = com.vortx.android.engine.WatchedRelease.matchesArticleVideo(
            "Show.S02E0$episode.1080p.AMZN.WEB-DL.DDP5.1.H.264-NTb", file,
            DebridResolver.Episode(2, episode), soleVideo = true)
        assertTrue(accepts(7))
        assertFalse(accepts(8))
    }

    @Test fun aSingleArticleIdentifiesTheEpisodeEvenWhenThePostIncludesRecoveryData() = runBlocking {
        val name = "Show.S02E07.1080p.AMZN.WEB-DL.DDP5.1.H.264-NTb"
        val cases = listOf(
            "$name.mkv" to 1030L, "$name.mkv" to 1070L, "$name.mkv" to 1120L,
            name.replace('.', ' ') + ".mkv" to 1000L, "$name.mp4" to 1000L,
            name.replace("NTb", "Other") + ".mkv" to 1000L,
            "Show S02E07 1080p AMZN WEB-DL DDP5.1 H.264-Other.mkv" to 1120L,
            "ntb-show.s02e07.1080p.mkv" to 1000L,
            "s02e07.mkv" to 1000L,
            "Show (2020) - S02E07.mkv" to 1000L,
            name.replace("1080p", "720p") + ".mkv" to 1000L,
            "xqyrxzkdg.mkv" to 1000L,
            "video.mkv" to 1000L,
            "show.207.mkv" to 1000L,
            "Show.S02E07.720p.WEB-DL.H.264.mkv" to 1000L,
            "Show.S02E07.DDP5.1.H.265.mkv" to 1000L,
            "ntb-show.s02e07.720.mkv" to 1000L,
            "show.s02e07.h264.mkv" to 1000L,
            "show.h.264.mkv" to 1000L,
            "video.720.mkv" to 1000L,
        )
        val failures = mutableListOf<String>()
        for (listed in listOf(true, false)) for ((member, bytes) in cases) {
            val f = EpisodeArticleFixture(name, bytes)
            f.account.listed = listed
            f.account.file.put("name", member)
            val result = kotlinx.coroutines.withContext(EpisodeArticleListing(f.source, f.target, 2020)) { f.play() }
            if (result.getOrNull() != f.account.link || f.renewal?.file?.shortName != member)
                failures += "$listed $member $bytes"
            assertEquals(if (listed) emptyList() else listOf("createusenetdownload"), f.account.writes)
        }
        assertTrue(failures.joinToString(), failures.isEmpty())
    }

    @Test fun aBoundSingleArticleUsesTheSameIdentityBeforeAReadOrAPressRequestsTheLink() = runBlocking {
        val name = "Show.S02E07.1080p.WEB-DL.DDP5.1.H.264-NTb.mkv"
        val allowed = listOf("S02E07.Title.1080p.mkv", "Show.S02.E07.mkv", "nn-s02e07-1080p.mkv",
            "07.mkv", "E07.mkv", "207.mkv", "Show.207.1080p.web.h264-ntb.mkv", "7.mkv",
            "s02e07.mkv", "ntb-show.s02e07.1080p.mkv", "Show (2020) - S02E07.mkv",
            "show.2020.s02e07.mkv", "video.mkv", "9f86d081884c7d659a2feaa0c55ad007.mkv",
            "abc.s02e07.mkv", "Other.S02E07.mkv", "Other.Show.S02E07.mkv", "Other.207.1080p.web.h264-ntb.mkv")
        val refused = listOf("Show.S02.E08.mkv", "Show.S03.E07.mkv",
            "08.mkv", "E08.mkv", "208.mkv", "show.208.mkv", "Show.UK.S02E07.mkv", "Show.2006.S02E07.mkv",
            "Show (2006) - S02E07.mkv", "Movie.2024.1080p.BluRay.x264-Team.mkv",
            "Interview.mkv", "trailer.mkv", "Recap.mkv", "Show.S02E07E08.mkv", "Season 3/video.mkv")
        val failures = mutableListOf<String>()
        for (press in listOf(true, false)) for (member in allowed + refused) {
            val f = EpisodeArticleFixture(name)
            f.account.listed = !press
            f.account.file.put("name", member)
            val opened = kotlinx.coroutines.withContext(EpisodeArticleListing(f.source, f.target, 2020)) {
                if (press) f.play() else runCatching { f.read() }
            }
            if ((opened.getOrNull() == f.account.link) != (member in allowed) ||
                ("requestdl" in f.account.calls) != (member in allowed)) failures += "$press $member"
            assertEquals(if (press) listOf("createusenetdownload") else emptyList(), f.account.writes)
        }
        assertTrue(failures.joinToString(), failures.isEmpty())
    }

    @Test fun onlyATappedArticleRelaxesShortPostingAndUnpairedEditionChecks() = runBlocking {
        val errors = mutableListOf<String>()
        suspend fun check(post: String, leaf: String, ordinary: Boolean, tap: Boolean = ordinary) {
            for (route in listOf("tap", "read", "card")) {
                val f = EpisodeArticleFixture(post)
                f.account.listed = route != "card"
                f.account.file.put("name", leaf)
                val opened = kotlinx.coroutines.withContext(EpisodeArticleListing(f.source, f.target, 2020, tapped = route == "tap")) {
                    if (route == "card") f.play() else runCatching { f.read() }
                }
                val expected = if (route == "tap") tap else ordinary
                if ((opened.getOrNull() == f.account.link) != expected || ("requestdl" in f.account.calls) != expected)
                    errors += "$route $post $leaf"
                assertEquals(if (route == "card") listOf("createusenetdownload") else emptyList(), f.account.writes)
                if (opened.isSuccess) assertEquals(route == "tap", f.renewal?.tappedArticle)
            }
        }
        val suffix = ".S02E07.1080p.BluRay.x264-TEAM"
        val office = "The.Office.US$suffix"
        for (member in listOf("the.office", "office.us", "theoffice", "tlo", "la.oficina"))
            check(office, "$member$suffix.mkv", true)
        check("Money.Heist$suffix", "La.Casa.de.Papel.S02E07.mkv", true)
        check("The.Last.of.Us$suffix", "tlou.s02e07.mkv", true)
        check("The.Handmaids.Tale$suffix", "handmaids.tale.s02e07.mkv", true)
        check("Better.Call.Saul$suffix", "bettercallsaul.s02e07.mkv", true)
        check("Show.S02E07.mkv", "random.mkv", false, true)
        check("Show.S02E07.1080p.mkv", "alt.S02E07.720p.mkv", false, true)
        check("Show$suffix", "alt.uk.S02E07.mkv", false, true)
        check("Show$suffix", "alt.2006.S02E07.mkv", false, true)
        check("Show.2020$suffix", "alt.2006.S02E07.mkv", false)
        check("Show.2020$suffix", "alt.2020.2024.S02E07.mkv", true)
        check("Show.2020$suffix", "alt.S02E07.mkv", true)
        check(office, "the.office.uk.S02E07.mkv", false)
        for (member in listOf("random.mkv", "207.mkv", "7.mkv")) check(office, member, true)
        for (member in listOf("office.S02E08.mkv", "office.S03E07.mkv", "sample.mkv", "trailer.mkv", "8.mkv", "208.mkv"))
            check(office, member, false)
        for (short in listOf("Show.S02E07", "Show.S02E07.1080p", "Show S02E07 1080p")) {
            val f = EpisodeArticleFixture()
            f.account.listed = true
            f.account.file.put("name", "random.mkv")
            val row = f.source.copy(filename = short)
            assertNull(f.choice(row))
            kotlinx.coroutines.withContext(EpisodeArticleListing(row, f.target, 2020, tapped = true)) {
                assertEquals(short, f.account.link, f.read())
            }
            assertTrue(f.account.writes.isEmpty())
        }
        assertTrue(errors.joinToString(), errors.isEmpty())
    }

    @Test fun bareArticleNumbersKeepTheirVerifiedCoordinatesInTheDeliveryPath() = runBlocking {
        for (leaf in listOf("07.mkv", "E07.mkv", "207.mkv")) {
            val f = EpisodeArticleFixture("Show.S02E07.1080p.WEB-DL.H.264-NTb.mkv")
            f.account.file.put("name", leaf)
            f.account.readyLink = "https://media.invalid/selected/$leaf"
            assertEquals(leaf, f.account.readyLink, f.play().getOrNull())
            val other = EpisodeArticleFixture("Show.S02E07.1080p.WEB-DL.H.264-NTb.mkv")
            other.account.file.put("name", leaf)
            other.account.readyLink = "https://media.invalid/selected/$leaf?episode=8"
            assertTrue(leaf, other.play().isFailure)
        }
    }

    @Test fun anOpaqueAutomaticMemberRequiresTheSameArticleAndCannotReplaceASelectedPackMember() = runBlocking {
        val f = EpisodeArticleFixture("Show.S02E07.1080p.WEB-DL.H.264-NTb.mkv")
        f.account.listed = true
        f.account.file.put("name", "video.mkv")
        assertTrue(runCatching { f.read() }.isFailure)
        val other = f.source.copy(nzbUrl = "https://news.invalid/other.nzb")
        kotlinx.coroutines.withContext(EpisodeArticleListing(other, f.target, 2020)) {
            assertTrue(runCatching { f.read() }.isFailure)
        }
        f.account.row.getJSONArray("files").put(JSONObject().put("id", 8).put("name", "second.mkv").put("size", 1250))
        kotlinx.coroutines.withContext(EpisodeArticleListing(f.source, f.target, 2020)) {
            assertTrue(runCatching { f.read() }.isFailure)
        }
        assertFalse("requestdl" in f.account.calls)
        assertTrue(f.account.writes.isEmpty())
    }

    @Test fun aPressedReleaseNameNeedsTheSingleSelectedVideoAndTheOriginalArticleGrant() = runBlocking {
        val name = "Show.S02E07.1080p.AMZN.WEB-DL.DDP5.1.H.264-NTb"
        val f = EpisodeArticleFixture(name)
        f.account.file.put("name", "$name.mkv")
        assertEquals(f.account.link, f.play().getOrThrow())
        assertEquals("$name.mkv", f.renewal?.file?.shortName)
        assertTrue(f.play().isFailure)
        assertEquals(listOf("createusenetdownload"), f.account.writes)
        for (bad in listOf("Show.S02E07", "$name.nzb", "$name.exe", name.replace("E07", "E08"),
            name.replace("E07", "E07.Sample")))
            assertNull(bad, f.choice(f.source.copy(filename = bad)))
        for (other in listOf(name, "$name.srt", "$name.Sample.mkv",
            "s02e08.mkv", "s03e07.mkv", "video.preview.mkv", "show.208.mkv", "show.307.mkv",
            "Season 3/video.mkv", "sample.mkv", "Show - 08.mkv",
            name.replace("E07", "E08") + ".mkv", name.replace("Show", "Other.UK") + ".mkv")) {
            val mismatch = EpisodeArticleFixture(name)
            mismatch.account.file.put("name", other)
            assertTrue(other, mismatch.play().isFailure)
            assertFalse("requestdl" in mismatch.account.calls)
        }
    }

    @Test fun onePressedArticleCanCreateOnceAndAReadOrRetryCannotStartItAgain() = runBlocking {
        val f = EpisodeArticleFixture()
        assertTrue(runCatching { f.read() }.isFailure)
        assertEquals(listOf("mylist"), f.account.calls)
        assertTrue(f.account.writes.isEmpty())
        f.account.calls.clear()
        assertEquals(f.account.link, f.play().getOrThrow())
        assertEquals(listOf("mylist", "createusenetdownload", "mylist", "requestdl"), f.account.calls)
        assertEquals(7, f.renewal?.file?.id)
        assertTrue(f.renewal?.usenet == true)
        assertEquals(f.account.episode, f.renewal?.episode)
        assertTrue(f.play().isFailure)
        assertTrue(f.play(requireNotNull(f.choice())).isFailure)
        assertTrue(runCatching { f.read() }.isFailure)
        assertEquals(listOf("createusenetdownload"), f.account.writes)
        f.account.listed = true
        assertEquals(f.account.link, f.read())
        assertEquals(f.account.link, f.play(requireNotNull(f.choice())).getOrThrow())
        assertEquals(listOf("createusenetdownload"), f.account.writes)
    }

    @Test fun aShortPostingCannotIdentifyAnAnonymousVideoOrAContradictoryEpisode() = runBlocking {
        for (leaf in listOf("random.mkv", "07.mkv", "Other.S02E07.1080p-NTb.mkv", "Show.S02E08.1080p-NTb.mkv",
            "Show.S02E07.720p-NTb.mkv", "Show.S02E07.Trailer.1080p-NTb.mkv")) {
            val f = EpisodeArticleFixture()
            f.account.file.put("name", leaf)
            assertTrue(leaf, f.pick(f.source.copy(filename = null, title = "Show S02E07 1080p")).isFailure)
            assertNull(f.renewal)
        }
    }

    @Test fun aPressedPostingCanNameItsMemberInTheTitleOrTextUnderAnAgreeingPack() = runBlocking {
        val name = "Show.S02E07.1080p.AMZN.WEB-DL.DDP5.1.H.264-NTb"
        for (form in listOf("title", "text", "season", "range", "spaced", "credit", "numbered")) {
            val f = EpisodeArticleFixture()
            f.account.file.put("name", "$name.mkv")
            val row = when (form) {
                "title" -> f.source.copy(filename = null, title = "$name.mkv")
                "numbered" -> f.source.copy(filename = null, title = "Show S02E07 1080p")
                "text" -> f.source.copy(filename = null, description = "Show S01-S03\n$name.mkv")
                "season" -> f.source.copy(filename = "$name.mkv", description = "Show S02 Complete")
                "range" -> f.source.copy(filename = "$name.mkv", description = "Show S02E01-E10\n$name.mkv")
                "spaced" -> f.source.copy(filename = name.replace('.', ' '))
                else -> f.source.copy(filename = "$name.mkv", description = "Show.S02E07.Title.mkv")
            }
            assertEquals(form, f.account.link, f.pick(row).getOrNull())
            assertEquals(form, listOf("createusenetdownload"), f.account.writes)
            assertEquals(form, "$name.mkv", f.renewal?.file?.shortName)
        }
    }

    @Test fun aSubmissionReceiptSeparatesPostsAndIgnoresRotatedCredentials() = runBlocking {
        val f = EpisodeArticleFixture()
        suspend fun pick(address: String, hash: String? = null) =
            f.pick(f.source.copy(nzbUrl = address, usenetKnownHash = hash))
        assertTrue(pick(f.url + "?token=one").isSuccess)
        assertTrue(pick(f.url + "?token=two").isFailure)
        assertTrue(pick(f.url + ".other").isSuccess)
        val feed = "https://feed.invalid/get"
        assertTrue(pick("$feed?id=1&apikey=one").isSuccess)
        assertTrue(pick("$feed?apikey=two&id=1").isFailure)
        assertTrue(pick("$feed?id=2&apikey=two").isSuccess)
        val known = f.account.hash.take(32)
        assertTrue(pick("$feed?id=3", known).isSuccess)
        assertTrue(pick("$feed?id=4", known.uppercase()).isFailure)
        assertEquals(5, f.account.writes.size)
    }

    @Test fun localArticleRefusalsLeaveTheAutomaticLookupAvailable() = runBlocking {
        val f = EpisodeArticleFixture()
        f.account.listed = true
        f.account.file.put("name", "Other.S02E07.mkv")
        repeat(ProviderCircuitBreaker.CONSECUTIVE_FAILURE_THRESHOLD + 1) {
            val rejected = f.pick(f.source)
            assertTrue(rejected.exceptionOrNull() === DebridResolver.DebridException.NoMatchingFile)
        }
        assertFalse("requestdl" in f.account.calls)
        f.account.file.put("name", "Show.S02E07.mkv")
        assertEquals(f.account.link, f.read())
        assertTrue(f.account.writes.isEmpty())
    }

    @Test fun oneFullVideoCanHaveASmallCompanionButNotAnAmbiguousAliasOrTinySubstitute() = runBlocking {
        for (form in listOf("small", "duplicate", "tiny", "season", "clip")) {
            val f = EpisodeArticleFixture(articleBytes = 1_000_000_000L)
            f.account.file.put("size", if (form == "tiny") 60_000_000 else 930_000_000)
            if (form == "season") f.account.file.put("name", "Season 3/Show.S02E07.mkv")
            if (form == "clip") f.account.file.put("name", "Show.S02E07.Bloopers.1080p.WEB-DL.H.264-NTb.mkv")
            if (form == "small" || form == "duplicate") f.account.row.getJSONArray("files").put(
                JSONObject().put("id", 8).put("size", 10_000_000)
                    .put("name", if (form == "small") "intro.mp4" else "duplicate/Show.S02E07.mkv"))
            assertEquals(form, form == "small", f.play().isSuccess)
            assertEquals(form, form == "small", "requestdl" in f.account.calls)
            assertEquals(form, 1, f.account.writes.size)
        }
    }

    @Test fun anArticlePressNeverMovesToAPackSiblingWaitOrAnotherAccountRoute() = runBlocking {
        val f = EpisodeArticleFixture()
        val row = f.source
        for (bad in listOf(row.copy(filename = null), row.copy(filename = "Show.S02E08.mkv"),
            row.copy(filename = "Show.S02E07.Sample.mkv"), row.copy(fileIdx = 3), row.copy(fileMustInclude = ".*"),
            row.copy(description = "Show S03 Complete"), row.copy(description = "Show.S02E08.mkv"),
            row.copy(description = "Show S02E08-E10"), row.copy(nzbUrl = "http://192.168.1.10/article.nzb"),
            row.copy(filename = null, description = "Show.S02E07.mkv\nShow.S02E07.mp4"),
            row.copy(description = "Other.S02E07.mkv"), row.copy(title = "[RD+] 1080p"),
            row.copy(nzbUrls = listOf("https://news.invalid/another.nzb")), row.copy(isTorrent = true),
            row.copy(sourceInstallation = null), row.copy(nativePlaybackToken = null),
            row.copy(sourceInstallation = SourceInstallation("slot",
                AddonUsenetSelection("slot", AddonUsenetRoutes(torBox = false), { true })))))
            assertNull(f.choice(bad))
        assertTrue(f.press.resolve(row.copy(), f.target) { Result.success("unreachable") }.isFailure)
        assertTrue(f.press.resolve(row, f.target.copy(episode = 8)) { Result.success("unreachable") }.isFailure)
        suspend fun refused(block: suspend () -> String) {
            assertTrue(f.play(requireNotNull(f.choice()), block).isFailure)
        }
        refused { f.read(article = "https://news.invalid/other.nzb") }
        refused { f.read(profile = "someone else") }
        refused { f.read(episode = DebridResolver.Episode(2, 8)) }
        refused { f.read(wait = TorBoxUsenetWait { }) }
        refused { f.read(options = AddonUsenetSelection("other", AddonUsenetRoutes(), { true })) }
        assertTrue(f.account.calls.isEmpty())
        refused { f.read(cloudOnly = false) }
        assertEquals(listOf("mylist"), f.account.calls)
        assertTrue(f.account.writes.isEmpty())
    }

    @Test fun aPressedPackNeedsTheExactListedMemberWhetherHeldOrJustAdded() = runBlocking {
        for (held in listOf(true, false)) {
            val f = EpisodeArticleFixture()
            f.account.listed = held
            f.account.row.getJSONArray("files").put(
                JSONObject().put("id", 8).put("name", "Show.S02E08.mkv").put("size", 1000))
            assertEquals(f.account.link, f.play().getOrThrow())
            assertEquals(7, f.renewal?.file?.id)
            assertEquals(false, f.renewal?.soleArticleVideo)
            assertEquals(if (held) 0 else 1, f.account.writes.size)
            assertTrue(f.play().isFailure)
        }
    }

    @Test fun exactArticleNameSeparatesTwoEncodesButNeverTwoAliases() = runBlocking {
        for (held in listOf(true, false)) for (same in listOf(false, true)) {
            val f = EpisodeArticleFixture()
            f.account.listed = held
            val other = if (same) "Show.S02E07.mkv" else "Show.S02E07.Extended.mkv"
            f.account.row.getJSONArray("files").put(
                JSONObject().put("id", 8).put("name", other).put("size", 1500))
            val result = f.play()
            assertEquals(if (held) 0 else 1, f.account.writes.size)
            if (same) {
                assertTrue(result.isFailure)
                assertFalse(f.account.calls.contains("requestdl"))
            } else {
                assertEquals(f.account.link, result.getOrThrow())
                assertEquals(7, f.renewal?.file?.id)
            }
        }
    }

    @Test fun aStoppedOrUncertainArticleSubmissionCannotMoveOnToAnotherJob() = runBlocking {
        for (stop in listOf("before", "policy", "revision", "issue", "lost", "after")) {
            val f = EpisodeArticleFixture()
            f.account.onRequest = {
                if (it == "mylist") when (stop) {
                    "before" -> f.active = false
                    "policy" -> f.configured = false
                    "revision" -> check(f.account.keys.setKey(DebridService.TOR_BOX, "replacement"))
                }
                if (stop == "after" && it == "createusenetdownload") f.active = false
            }
            f.account.onOpen = { if (stop == "issue" && it == "createusenetdownload") f.active = false }
            f.account.status = { if (stop == "lost" && it == "createusenetdownload") 0 else 200 }
            assertTrue(stop, f.play().isFailure)
            f.active = true
            f.configured = true
            assertTrue(stop, f.play().isFailure)
            assertEquals(stop, if (stop == "lost" || stop == "after") 1 else 0, f.account.writes.size)
            assertFalse(f.account.calls.contains("requestdl"))
        }
        for (change in listOf("alias", "name", "size", "delivery", "pack")) {
            val f = EpisodeArticleFixture()
            when (change) {
                "alias" -> f.account.file.put("short_name", "Other.S02E07.mkv")
                "name" -> f.account.file.put("name", "Other.S02E07.mkv")
                "size" -> f.account.file.put("size", 0)
                "delivery" -> f.account.readyLink = "https://media.invalid/Show.S02E08.mkv"
                "pack" -> {
                    f.account.file.put("name", "Show.S02E07.Other.mkv")
                    f.account.row.getJSONArray("files").put(
                        JSONObject().put("id", 8).put("name", "Show.S02E08.mkv").put("size", 1000))
                }
            }
            assertTrue(change, f.play().isFailure)
            assertTrue(change, f.play().isFailure)
            assertEquals(change, listOf("createusenetdownload"), f.account.writes)
            assertEquals(change, change == "delivery", f.account.calls.contains("requestdl"))
            assertNull(f.renewal)
        }
    }

    private class ExistingFixture(val service: DebridService) {
        val fake = TorrentFixture()
        init { if (service != DebridService.TOR_BOX) check(fake.keys.setKey(service, "fixture")) }
        val revision = fake.keys.currentCredentialRevision()
        var allowed = true
        var playing = true
        var current = true
        val policy = AddonUsenetSelection("slot", AddonUsenetRoutes(services = setOf(service)), { allowed })
        val row = StreamSource("row", "Fixture", "1080p", isTorrent = true, infoHash = fake.hash, fileIdx = 19,
            filename = "Show.S02E07.mkv", videoSize = 1000L, nativePlaybackToken = "token",
            bingeGroup = "torrentio|" + fake.hash, sourceInstallation = SourceInstallation("slot", policy))
        val rd = service == DebridService.REAL_DEBRID
        val listed = JSONObject().put("hash", fake.hash).put("id", if (rd) "transfer" else 35)
            .put("status", "downloaded").put("statusCode", 4)
        val rows = JSONArray().put(listed)
        val file = JSONObject().put("id", 7).put("path", "/" + row.filename).put("bytes", 1000).put("selected", 1)
            .put("filename", row.filename).put("size", 1000).put("link", "https://restricted.invalid/abc")
        val info = JSONObject(listed.toString()).put("files", JSONArray().put(file))
            .put("links", JSONArray().put(if (rd) file.getString("link") else file))
        val unlocked = JSONObject().put("download", fake.link).put("link", fake.link)
        var total: String? = null
        val calls = fake.calls
        val resolver = if (service == DebridService.TOR_BOX) fake.resolver else DebridResolver(fake.keys, connection = { address ->
            object : HttpURLConnection(URL(address)) {
                override fun connect() = Unit
                override fun disconnect() = Unit
                override fun usingProxy() = false
                override fun getOutputStream() = ByteArrayOutputStream()
                override fun getHeaderField(name: String?) = if (name == "X-Total-Count") total else null
                override fun getResponseCode(): Int {
                    check(!instanceFollowRedirects)
                    check(requestMethod == if (rd && url.path.endsWith("/unrestrict/link")) "POST" else "GET")
                    calls += url.path
                    fake.onRequest(url.path)
                    return 200
                }
                override fun getInputStream(): ByteArrayInputStream {
                    fun ad(data: JSONObject) = JSONObject().put("status", "success").put("data", data)
                    val reply = when (url.path) {
                        "/rest/1.0/torrents" -> rows
                        "/rest/1.0/torrents/info/transfer" -> info
                        "/rest/1.0/unrestrict/link" -> unlocked
                        "/v4/magnet/status" -> ad(JSONObject().put("magnets", if (url.query.endsWith("&id=35")) info else rows))
                        "/v4/link/unlock" -> ad(unlocked)
                        else -> error("Unexpected provider operation")
                    }
                    return ByteArrayInputStream(reply.toString().toByteArray())
                }
            }
        })

        var renewal: ProviderRenewal? = null
        var fileProof: TorrentPlayback? = null
        suspend fun open(source: StreamSource = row, episode: DebridResolver.Episode? = fake.episode,
                         target: DebridService = service, profile: String = "viewer") =
            withProviderSource({ current }, "viewer") {
                resolver.resolveExistingTorrent(source, target, episode, fake.owner, revision, profile) { playing }.also {
                    val context = kotlinx.coroutines.currentCoroutineContext()[ProviderSource]
                    renewal = context?.renewal
                    fileProof = context?.torrentFile
                }
            }
    }

    private class IndexedResumeFixture {
        val f = ExistingFixture(DebridService.TOR_BOX)
        val row = f.row.copy(filename = null, description = "Show S02 1080p WEB-DL-FLUX", fileIdx = 3)
            .withDeclaredIndex(3)
        fun entry(id: Int, name: String) = JSONObject().put("id", id).put("name", name).put("size", 1000)
        val files = JSONArray().put(entry(50, "Show.S02E07.srt")).put(entry(62, "Show.S02E05.mkv"))
            .put(entry(24, "Show.S02E06.mkv")).put(f.fake.file)
        init { f.fake.row.put("files", files) }

        suspend fun open(source: StreamSource = row, transfer: Int = 35, file: Int = 7, allowed: Boolean = true) =
            ExistingTorrentRequest(source, TorrentRoutePreference(f.service, f.fake.owner, f.revision, "viewer",
                f.fake.hash) { f.playing }).resolve {
                kotlinx.coroutines.withContext(IndexedTorBoxResume(source, transfer, file, f.fake.episode) {
                    allowed && it == "Show.S02E07.mkv"
                }) { f.open(source) }
            }
    }

    @Test fun unnamedTorBoxResumeUsesTheFullArrayPositionAndTheIndependentlySavedFileId() = runBlocking {
        val fixture = IndexedResumeFixture()
        val f = fixture.f
        assertTrue(runCatching { f.open(fixture.row) }.isFailure)
        assertTrue(runCatching { withProviderPlay({ true }) { fixture.open() } }.isFailure)
        for (bad in listOf(fixture.row.copy().withDeclaredIndex("3"),
            fixture.row.copy(description = "Show S03").withDeclaredIndex(3),
            fixture.row.copy(description = "Show.S02E07.mkv\nOther.S02E07.mkv").withDeclaredIndex(3),
            fixture.row.copy(description = "1080p").withDeclaredIndex(3)))
            assertTrue(runCatching { fixture.open(bad) }.isFailure)
        assertTrue(f.calls.isEmpty())
        val proof = fixture.open()
        assertEquals(listOf("mylist", "mylist", "requestdl"), f.calls)
        assertEquals(7, proof.file.id)
        assertEquals(3, proof.index)
        assertEquals(35, f.renewal?.transfer)
        assertTrue(proof.identifies(fixture.row, f.fake.episode, "viewer", f.fake.link))
        assertFalse(proof.identifies(fixture.row.copy().withDeclaredIndex(3), f.fake.episode, "viewer", f.fake.link))
        assertTrue(f.fake.writes.isEmpty())
    }

    @Test fun unnamedResumeNeverSearchesForAnAlternativeMemberOrRepairsAnUncertainInventory() = runBlocking {
        suspend fun reject(change: IndexedResumeFixture.() -> Unit = {}, index: Int = 3,
                           transfer: Int = 35, file: Int = 7, allowed: Boolean = true) {
            val fixture = IndexedResumeFixture().apply(change)
            val row = fixture.row.copy(fileIdx = index).withDeclaredIndex(index)
            assertTrue(runCatching { fixture.open(row, transfer, file, allowed) }.isFailure)
            assertTrue(fixture.f.calls.all { it == "mylist" })
            assertTrue(fixture.f.fake.writes.isEmpty())
            assertNull(fixture.f.renewal)
            assertNull(fixture.f.fileProof)
        }
        reject(index = 0)
        reject(index = 2)
        reject(index = 4)
        reject(file = 3)
        reject(transfer = 34)
        reject(allowed = false)
        reject({ f.fake.listed = false })
        reject({ f.fake.duplicate = true })
        reject({ f.fake.row.put("download_present", false) })
        reject({ f.fake.onRequest = { if (f.calls.size == 2) f.fake.row.put("hash", "c".repeat(40)) } })
        reject({ f.fake.onRequest = { if (f.calls.size == 2) files.put(1, entry(62, "Show.S02E02.mkv")) } })
        reject({ f.fake.onRequest = { if (f.calls.size == 2) f.playing = false } })
        reject({ files.put(0, JSONObject.NULL) })
        reject({ files.put(0, entry(7, "Show.S02E07.srt")) })
        reject({ files.put(entry(84, "Show.S02E07.1080p.mkv")) })
        reject({ files.put(entry(84, "Other/Show.S02E07.mkv").put("size", 2)) })
        reject({ f.fake.file.put("name", "Show.S02E08.mkv") })
        reject({ f.fake.file.put("name", "../Show.S02E07.mkv") })
        reject({ f.fake.file.put("name", "Season 03/Show.S02E07.mkv") })
        reject({ f.fake.file.put("name", "E08/Show.S02E07.mkv") })
        reject({ files.put(entry(84, "Show.S02E07.1080p.mkv").put("short_name", "notes.txt")) })
        reject({ f.fake.file.put("name", "S02E08/Show.S02E07.mkv") })
        reject({ f.fake.file.put("short_name", "Show.S02E08.mkv") })
        reject({ f.fake.file.put("size", 900) })
        reject({ f.fake.file.put("mimetype", "text/plain") })
    }

    @Test fun anIndexedTransferCanUseOneRepeatedFilenameButNeverAnIndexAsAProviderFileId() = runBlocking {
        for (service in listOf(DebridService.REAL_DEBRID, DebridService.ALL_DEBRID, DebridService.TOR_BOX)) {
            val f = ExistingFixture(service)
            val name = f.row.filename!!
            fun row(text: String, index: Int? = 19) = f.row.copy(filename = null, description = text, fileIdx = index)
                .withDeclaredIndex(index)
            for (bad in listOf(row("1080p"), row(name, null), row("$name\nOther.S02E07.mkv"), row("Show.S02E08.mkv"))) {
                assertTrue(runCatching { f.open(bad) }.isFailure)
                assertTrue(f.calls.isEmpty())
            }
            val file = row("$name\n${name.uppercase()}\n👤 10")
            val receipt = f.open(file)
            assertTrue(receipt.identifies(file, f.fake.episode, "viewer", f.fake.link))
            assertFalse(receipt.identifies(row("Other.S02E07.mkv"), f.fake.episode, "viewer", f.fake.link))
            assertTrue(f.fake.writes.isEmpty())
        }
    }

    @Test fun existingPlayUsesOnlyTheFinishedTransferAndNeverConsumesTheCreatePermission() = runBlocking {
        for (service in listOf(DebridService.REAL_DEBRID, DebridService.ALL_DEBRID, DebridService.TOR_BOX)) {
            val f = ExistingFixture(service)
            val proof = withProviderPlay({ true }) {
                f.open().also { assertTrue(providerPlayIsCurrent()) }
            }
            assertEquals(when (service) {
                DebridService.REAL_DEBRID -> listOf("/rest/1.0/torrents", "/rest/1.0/torrents/info/transfer", "/rest/1.0/unrestrict/link")
                DebridService.ALL_DEBRID -> listOf("/v4/magnet/status", "/v4/magnet/status", "/v4/link/unlock")
                else -> listOf("mylist", "mylist", "requestdl")
            }, f.calls)
            assertTrue(f.fake.writes.isEmpty())
            assertEquals(if (service == DebridService.TOR_BOX) 35 else null, f.renewal?.transfer)
            assertEquals(service, proof.service)
            val provenance = requireNotNull(f.fileProof)
            assertTrue(provenance.existing === proof)
            assertEquals(f.fake.owner, provenance.ref.owner)
            assertEquals(f.revision, provenance.ref.credentialRevision)
            assertEquals(service, provenance.ref.service)
            assertEquals(f.fake.episode, provenance.ref.episode)
            assertEquals(proof.file.id, provenance.ref.fileId)
            assertEquals(proof.index, provenance.ref.fileIdx)
            assertEquals(19, proof.index)
            assertEquals(1000L, proof.file.size)
            fun accepts(row: StreamSource = f.row) = proof.identifies(row, f.fake.episode, "viewer", f.fake.link)
            assertTrue(accepts())
            assertFalse(accepts(f.row.copy(fileIdx = 7)))
            assertFalse(accepts(f.row.copy(bingeGroup = "another")))
            assertFalse(accepts(f.row.copy(nativePlaybackToken = "other")))
            assertFalse(accepts(f.row.copy(sourceInstallation = SourceInstallation("slot", f.policy))))
            assertFalse(proof.identifies(f.row, null, "viewer", f.fake.link))
            assertFalse(proof.identifies(f.row, f.fake.episode, "viewer", f.fake.link + "2"))
            f.allowed = false
            assertFalse(accepts())
        }
    }

    @Test fun existingMemberAcceptsRoundedHintsAndCaseChangesThroughDelivery() = runBlocking {
        for (service in listOf(DebridService.REAL_DEBRID, DebridService.ALL_DEBRID, DebridService.TOR_BOX)) {
            for (hint in listOf(980L, 1020L)) {
                val f = ExistingFixture(service)
                val source = f.row.copy(videoSize = hint)
                val name = "SHOW.S02E07.MKV"
                val restricted = "https://restricted.invalid/$name"
                val address = "https://media.invalid/show.s02e07.MKV?filename=$name"
                f.fake.file.put("name", "pack/$name").put("short_name", "show.s02e07.mkv")
                f.fake.readyLink = address
                f.file.put("path", "/$name").put("filename", name).put("link", restricted)
                if (f.rd) f.info.getJSONArray("links").put(0, restricted)
                f.unlocked.put("filename", "show.s02e07.MKV").put("filesize", 1000)
                    .put("link", address).put("download", address)

                val proof = f.open(source)
                assertEquals(1000L, proof.file.size)
                assertTrue(proof.identifies(source, f.fake.episode, "viewer", address))
                assertFalse(proof.identifies(source.copy(videoSize = 1021L), f.fake.episode, "viewer", address))
                assertFalse(proof.identifies(source.copy(fileIdx = 7), f.fake.episode, "viewer", address))
                assertFalse(proof.identifies(source, f.fake.episode, "sibling", address))
                assertEquals(3, f.calls.size)
                assertTrue(f.fake.writes.isEmpty())
            }
        }
    }

    @Test fun existingMemberStillRejectsOversizedDifferencesAndAmbiguousAliasesBeforeDelivery() = runBlocking {
        for (service in listOf(DebridService.REAL_DEBRID, DebridService.ALL_DEBRID, DebridService.TOR_BOX)) {
            for (hint in listOf(979L, 1021L, Long.MAX_VALUE)) {
                val f = ExistingFixture(service)
                val result = runCatching { f.open(f.row.copy(videoSize = hint)) }
                assertEquals(DebridResolver.DebridException.NoMatchingFile, result.exceptionOrNull())
                assertEquals(2, f.calls.size)
            }
        }
        val f = ExistingFixture(DebridService.TOR_BOX)
        f.fake.row.getJSONArray("files").put(JSONObject().put("id", 9).put("name", "SHOW.S02E07.MKV").put("size", 42))
        assertEquals(DebridResolver.DebridException.NoMatchingFile, runCatching { f.open() }.exceptionOrNull())
        assertEquals(2, f.calls.size)
    }

    @Test fun ambiguousInventoriesSelectionsAndSizesCannotMintADirectLink() = runBlocking {
        for (service in listOf(DebridService.REAL_DEBRID, DebridService.ALL_DEBRID)) {
            for (problem in listOf("duplicate", "changed", "busy", "bytes", "name", "alias", "link", "incomplete")) {
                val f = ExistingFixture(service)
                when (problem) {
                    "duplicate" -> f.rows.put(JSONObject(f.listed.toString()).put("id", 77))
                    "changed" -> f.info.put("hash", "f".repeat(40))
                    "busy" -> f.info.put("status", "downloading").put("statusCode", 2)
                    "bytes" -> f.file.put("bytes", 979).put("size", 979)
                    "name" -> f.file.put("path", "Other.S02E07.mkv").put("filename", "Other.S02E07.mkv")
                    "alias" -> f.info.getJSONArray(if (f.rd) "files" else "links").put(
                        JSONObject(f.file.toString()).put("id", 9).put("selected", 0).put("link", "https://restricted.invalid/def"))
                    "link" -> {
                        val wrong = "https://restricted.invalid/Show.S02E08.mkv"
                        if (f.rd) f.info.getJSONArray("links").put(0, wrong) else f.file.put("link", wrong)
                    }
                    "incomplete" -> if (f.rd) f.total = "2" else f.file.put("size", 1000.5)
                }
                assertTrue(problem, runCatching { f.open() }.isFailure)
                assertEquals(problem, if (problem == "duplicate" || f.rd && problem == "incomplete") 1 else 2, f.calls.size)
            }
            for ((field, value) in listOf("filename" to "Show.S02E08.mkv", "filesize" to 999)) {
                val f = ExistingFixture(service)
                f.unlocked.put(field, value)
                assertTrue(runCatching { f.open() }.isFailure)
                assertEquals(3, f.calls.size)
            }
        }
        val rd = ExistingFixture(DebridService.REAL_DEBRID)
        rd.file.put("selected", 0)
        assertTrue(runCatching { rd.open() }.isFailure)
        assertEquals(2, rd.calls.size)
    }

    @Test fun aSavedFileKeepsItsRouteDespiteCompetingServicesOnlyUntilTheSwitchExpires() = runBlocking {
        for (expire in listOf(false, true)) {
            val x = ExistingFixture(DebridService.REAL_DEBRID)
            val owner = x.fake.owner
            val preferred = TorrentRoutePreference(DebridService.TOR_BOX, owner, x.revision, "viewer", x.fake.hash) { true }
            val live = java.util.concurrent.atomic.AtomicBoolean(true)
            val saved = TorrentRoutePreference(x.service, owner, x.revision, "viewer", x.fake.hash, live::get)
            if (expire) x.fake.onRequest = { live.set(false) }
            val both = AddonUsenetSelection("slot", AddonUsenetRoutes(services = setOf(x.service, preferred.service)), { true })
            val source = x.row.copy(sourceInstallation = SourceInstallation("slot", both))
            val request = ExistingTorrentRequest(source, saved)
            val result = kotlinx.coroutines.withContext(preferred) {
                val opened = runCatching {
                    request.resolve {
                        assertTrue(kotlinx.coroutines.currentCoroutineContext()[TorrentRoutePreference] === saved)
                        assertTrue(kotlinx.coroutines.currentCoroutineContext()[ExistingTorrentRequest] === request)
                        x.open(source)
                    }
                }
                assertTrue(kotlinx.coroutines.currentCoroutineContext()[TorrentRoutePreference] === preferred)
                opened
            }
            if (expire) {
                assertTrue(result.isFailure)
                assertEquals(listOf("/rest/1.0/torrents"), x.calls)
            } else {
                assertEquals(x.service, result.getOrThrow().service)
                assertEquals(3, x.calls.size)
            }
            assertTrue(x.fake.writes.isEmpty())
        }
    }

    @Test fun existingPlayRequiresTheOriginalRequestAndRouteAtEveryDispatch() = runBlocking {
        val f = ExistingFixture(DebridService.TOR_BOX)
        for (row in listOf(f.row.copy(filename = null), f.row.copy(filename = "Show.S02E08.mkv"),
                f.row.copy(title = "[RD+]"), f.row.copy(filename = "Show.S02E07.Sample.mkv"),
                f.row.copy(sourceInstallation = null), f.row.copy(bingeGroup = "torrentio|" + "a".repeat(40)))) {
            assertTrue(runCatching { f.open(row) }.isFailure)
        }
        assertTrue(runCatching { f.open(target = DebridService.ALL_DEBRID) }.isFailure)
        assertTrue(runCatching { f.open(profile = "sibling") }.isFailure)
        f.playing = false
        assertTrue(runCatching { f.open() }.isFailure)
        assertTrue(f.calls.isEmpty())
        val pm = ExistingFixture(DebridService.PREMIUMIZE)
        assertTrue(runCatching { pm.open() }.isFailure)
        assertTrue(pm.calls.isEmpty())
        for (stop in listOf("owner", "back", "key", "policy", "last")) {
            val x = ExistingFixture(DebridService.TOR_BOX)
            x.fake.onRequest = {
                when (stop) {
                    "owner" -> x.current = false
                    "key" -> check(x.fake.keys.setKey(x.service, "replacement"))
                    "policy" -> x.allowed = false
                    "last" -> if (it == "requestdl") x.playing = false
                    else -> x.playing = false
                }
            }
            assertTrue(stop, runCatching { x.open() }.isFailure)
            assertEquals(stop, if (stop == "last") 3 else 1, x.calls.size)
            assertTrue(x.fake.writes.isEmpty())
        }
    }

    @Test fun existingPlayCannotSendAfterWorkerRevocationOrCancellation() = runBlocking {
        val denied = ExistingFixture(DebridService.TOR_BOX)
        denied.fake.onOpen = { denied.playing = false }
        assertTrue(runCatching { denied.open() }.isFailure)
        assertTrue(denied.calls.isEmpty())
        val f = ExistingFixture(DebridService.TOR_BOX)
        val task = async(start = kotlinx.coroutines.CoroutineStart.LAZY) { f.open() }
        f.fake.onOpen = { task.cancel() }
        task.join()
        assertTrue(task.isCancelled)
        assertTrue(f.calls.isEmpty())
    }

    @Test fun existingPlayRejectsStaleOrContradictoryDeliveryAndCanIdentifyAMovieByExactFile() = runBlocking {
        for (url in listOf("https://media.invalid/x?exp=1", "https://media.invalid/x?episode=8&season=2",
                "https://media.invalid/Other.S02E07.mkv", "https://media.invalid/video.zip", "https://127.0.0.1/file",
                "https://media.invalid/S02E08/file", "https://media.invalid/video?target=https://other.invalid/file")) {
            val f = ExistingFixture(DebridService.TOR_BOX)
            f.fake.readyLink = url
            assertTrue(runCatching { f.open() }.isFailure)
            assertEquals(3, f.calls.size)
        }
        val f = ExistingFixture(DebridService.TOR_BOX)
        val movie = f.row.copy(filename = "Movie.2024.mkv", fileIdx = null)
        f.fake.file.put("name", movie.filename)
        val proof = f.open(movie, null)
        assertTrue(proof.identifies(movie, null, "viewer", f.fake.link))
        check(f.fake.keys.setKey(f.service, "replacement"))
        assertFalse(proof.identifies(movie, null, "viewer", f.fake.link))
    }

    @Test fun installedSourceOnlyUsesItsAllowedServiceAndWrongServiceNeverOpensASocket() = runBlocking {
        val fake = TorrentFixture()
        check(fake.keys.setKey(DebridService.ALL_DEBRID, "fixture-ad"))
        var stored: String? = null
        val store = AddonUsenetStore({ stored }) { _, value -> stored = value; true }
        val restrict = AddonUsenetRoutes(torBox = false, services = setOf(DebridService.TOR_BOX))
        check(store.save(requireNotNull(store.capture("a")), restrict))
        val policy = requireNotNull(store.capture("a"))
        val source = StreamSource("id", "Same", "Episode", isTorrent = true, infoHash = fake.hash,
            sourceInstallation = SourceInstallation("a", policy))
        assertFalse(policy.admitsCloud()) // The separate explicit NZB choice still applies.
        val link = withTorrentInstallation(source) {
            fake.resolver.resolve(fake.hash, episode = fake.episode)
        }
        assertEquals(fake.link, link)
        assertEquals(listOf("mylist", "requestdl"), fake.calls)
        fake.calls.clear()
        fake.onOpen = { error("blocked provider must not open a connection") }
        assertTrue(runCatching { withTorrentInstallation(source) {
            fake.resolver.resolveWithIds(DebridService.ALL_DEBRID, fake.hash)
        } }.exceptionOrNull() is DebridResolver.DebridException.OwnerChanged)
        check(store.save(policy, restrict.copy(services = emptySet())))
        val denied = source.copy(sourceInstallation = SourceInstallation("a", store.capture("a")))
        for (row in listOf(source, denied, source.copy(sourceInstallation = SourceInstallation("b", policy)))) {
            assertTrue(runCatching { withTorrentInstallation(row) {
                fake.resolver.resolve(fake.hash, episode = fake.episode)
            } }.isFailure)
        }
        assertTrue(fake.calls.isEmpty())
    }

    @Test fun probeSendsOnlyTheAllowedHashAndDropsUnexpectedProviderRows() = runBlocking {
        val fake = TorrentFixture()
        val coordinator = DebridCoordinator(fake.resolver, fake.keys, protectedRuntime = null)
        val denied = "b".repeat(40)
        fake.cacheReply.put(fake.row).put(JSONObject(fake.row.toString()).put("hash", denied))
        val store = AddonUsenetStore({ slot -> if (slot == "a") "111" else "v1:1110000" }) { _, _ -> false }
        fun row(slot: String, hash: String) = StreamSource("id", "Same", "Film", isTorrent = true, infoHash = hash,
            sourceInstallation = SourceInstallation(slot, store.capture(slot)))
        val rows = listOf(row("a", fake.hash), row("a", denied), row("b", denied))
        val hits = coordinator.cacheCheck(TorrentProbeBatch(rows), fake.owner)
        assertEquals(setOf(fake.hash), hits.keys)
        assertEquals(listOf("hash=" + fake.hash + "&format=list&list_files=true"), fake.cacheQueries)
        var active = true
        fake.onRequest = { active = false }
        assertTrue(coordinator.cacheCheck(TorrentProbeBatch(rows) { active }, fake.owner).isEmpty())
        assertTrue(coordinator.cacheCheck(TorrentProbeBatch(listOf(row("b", denied))), fake.owner).isEmpty())
        assertEquals(listOf("checkcached", "checkcached"), fake.calls)
    }

    @Test fun editingAllowedServicesRetiresAReadBeforeItCanCreateOrLink() = runBlocking {
        val fake = TorrentFixture().apply { listed = false }
        var stored: String? = null
        val store = AddonUsenetStore({ stored }) { _, value -> stored = value; true }
        val policy = requireNotNull(store.capture("a"))
        val source = StreamSource("id", "Same", "Episode", isTorrent = true, infoHash = fake.hash,
            sourceInstallation = SourceInstallation("a", policy))
        fake.onRequest = { check(store.save(policy, policy.routes.copy(services = emptySet()))) }
        val result = runCatching { withProviderPlay({ true }) { withTorrentInstallation(source) {
            fake.resolver.resolve(fake.hash, episode = fake.episode)
        } } }
        assertTrue(result.isFailure)
        assertEquals(listOf("mylist"), fake.calls)
    }

    @Test fun renewalReadsTheExactOwnedTransferAndNeverSubmitsAgain() = runBlocking {
        val fake = TorrentFixture()
        repeat(10) { assertEquals(fake.link, fake.renew()) }
        assertEquals(List(10) { listOf("mylist", "requestdl") }.flatten(), fake.calls)
        assertFalse(fake.redirects.any { it })
    }

    @Test fun failedRenewalCannotAddEvenOnAuthOrMissingIdentifiers() = runBlocking {
        for (code in listOf(401, 403, 404, 503)) {
            val fake = TorrentFixture()
            fake.status = { if (it == "requestdl") code else 200 }
            assertTrue(runCatching { fake.renew() }.isFailure)
            assertEquals(listOf("mylist", "requestdl"), fake.calls)
        }
        val missing = TorrentFixture()
        assertTrue(runCatching { missing.renew(id = null) }.isFailure)
        assertTrue(runCatching { missing.renew(fileId = null) }.isFailure)
        assertTrue(missing.calls.isEmpty())
    }

    @Test fun renewalRejectsUnreadyWrongOrAmbiguousTransfersBeforeMinting() = runBlocking {
        val changes = listOf<TorrentFixture.() -> Unit>(
            { row.put("download_finished", false) }, { row.put("download_present", false) },
            { row.put("download_finished", "true") }, { row.remove("download_present") },
            { row.put("hash", "f".repeat(40)) }, { row.put("id", 36) }, { row.put("id", "35") },
            { file.remove("id") }, { file.put("id", 8) }, { file.put("name", "Show.S02E08.mkv") },
            { row.getJSONArray("files").put(JSONObject(file.toString()).put("id", 8)) },
            { row.getJSONArray("files").put(JSONObject(file.toString()).put("name", "Show.S02E08.mkv")) },
        )
        for (change in changes) {
            val fake = TorrentFixture().apply(change)
            assertTrue(runCatching { fake.renew() }.isFailure)
            assertEquals(listOf("mylist"), fake.calls)
        }
        val rotated = TorrentFixture()
        rotated.onRequest = { if (it == "mylist") check(rotated.keys.setKey(DebridService.TOR_BOX, "changed")) }
        assertTrue(runCatching { rotated.renew() }.isFailure)
        assertEquals(listOf("mylist"), rotated.calls)
    }

    @Test fun readinessFlagsCannotOverrideAContradictoryTransferState() = runBlocking {
        for (state in listOf("failed", "missingFiles", "error", "downloading", "queued", "unknown")) {
            val fake = TorrentFixture()
            fake.row.put("download_state", state)
            assertTrue(state, runCatching { fake.renew() }.isFailure)
            assertEquals(listOf("mylist"), fake.calls)
        }
        val absent = TorrentFixture()
        absent.row.remove("download_state")
        assertEquals(absent.link, absent.renew())
    }

    @Test fun renewalRequiresACurrentCredentialAndAnActualLink() = runBlocking {
        for (bad in listOf(JSONObject(), "http://", "not-a-link", "https://user@media.invalid/link")) {
            val fake = TorrentFixture().apply { readyLink = bad }
            assertTrue(runCatching { fake.renew() }.isFailure)
            assertEquals(listOf("mylist", "requestdl"), fake.calls)
        }
        val rotated = TorrentFixture()
        rotated.onRequest = { if (it == "requestdl") check(rotated.keys.setKey(DebridService.TOR_BOX, "changed")) }
        assertTrue(runCatching { rotated.renew() }.isFailure)
        assertEquals(listOf("mylist", "requestdl"), rotated.calls)
    }

    @Test fun reuseAndExplicitFreshPlayHaveDifferentSubmissionAuthority() = runBlocking {
        val existing = TorrentFixture()
        assertEquals(existing.link, existing.resolver.resolve(existing.hash, episode = existing.episode))
        assertEquals(listOf("mylist", "requestdl"), existing.calls)
        val fresh = TorrentFixture().apply { listed = false }
        assertTrue(runCatching { fresh.resolver.resolve(fresh.hash, episode = fresh.episode) }.isFailure)
        assertEquals(listOf("mylist"), fresh.calls)
        fresh.calls.clear()
        val result = withProviderPlay({ true }) { fresh.resolver.resolve(fresh.hash, episode = fresh.episode) }
        assertEquals(fresh.link, result)
        assertEquals(listOf("mylist", "createtorrent", "mylist", "requestdl"), fresh.calls)
        assertFalse(fresh.redirects.any { it })
    }

    @Test fun confirmedTorrentPreferenceChangesTheLiveResolverWithoutSpendingAnotherPlay() = runBlocking {
        val fake = TorrentFixture().apply { listed = false }
        check(fake.keys.setKey(DebridService.ALL_DEBRID, "fixture-ad"))
        val preferred = TorrentRoutePreference(DebridService.TOR_BOX, fake.owner,
            fake.keys.currentCredentialRevision(), "profile", fake.hash) { true }
        val link = withProviderPlay({ true }) {
            withProviderSource({ true }, "profile") {
                val result = kotlinx.coroutines.withContext(preferred) {
                    fake.resolver.resolve(fake.hash, episode = fake.episode)
                }
                assertFalse(claimProviderPlay())
                result
            }
        }
        assertEquals(fake.link, link)
        assertEquals(listOf("mylist", "createtorrent", "mylist", "requestdl"), fake.calls)
    }

    @Test fun preferenceCannotGrantAPermissionOrTransferAfterRevocationAndExplicitChoiceWins() = runBlocking {
        val fake = TorrentFixture()
        val stale = TorrentRoutePreference(DebridService.ALL_DEBRID, fake.owner, fake.revision,
            "profile", fake.hash) { false }
        suspend fun runHint(hint: TorrentRoutePreference, profile: String = "profile") =
            withProviderSource({ true }, profile) {
                kotlinx.coroutines.withContext(hint) { fake.resolver.resolve(fake.hash, episode = fake.episode) }
            }
        val hint = TorrentRoutePreference(DebridService.TOR_BOX, fake.owner, fake.revision,
            "profile", fake.hash) { true }
        assertTrue(runCatching { runHint(hint) }.isFailure)
        withProviderPlay({ true }) {
            assertTrue(runCatching { runHint(hint, "other") }.isFailure)
            assertTrue(runCatching { runHint(stale) }.isFailure)
            check(fake.keys.setKey(DebridService.TOR_BOX, "replacement"))
            assertTrue(runCatching { runHint(hint) }.isFailure)
            assertTrue(fake.calls.isEmpty())
            val link = withProviderSource({ true }, "profile") {
                kotlinx.coroutines.withContext(stale) {
                    fake.resolver.resolve(fake.hash, service = DebridService.TOR_BOX, episode = fake.episode)
                }
            }
            assertEquals(fake.link, link)
            assertEquals(listOf("mylist", "requestdl"), fake.calls)
        }
    }

    @Test fun revokingATieDuringTheFirstReadCannotDispatchTheCreateOrAnotherService() = runBlocking {
        var live = true
        val fake = TorrentFixture().apply {
            listed = false
            onRequest = { live = false }
        }
        val hint = TorrentRoutePreference(DebridService.TOR_BOX, fake.owner, fake.revision, "profile", fake.hash) { live }
        withProviderPlay({ true }) {
            withProviderSource({ true }, "profile") {
                assertTrue(runCatching {
                    kotlinx.coroutines.withContext(hint) { fake.resolver.resolve(fake.hash, episode = fake.episode) }
                }.isFailure)
            }
        }
        assertEquals(listOf("mylist"), fake.calls)
    }

    @Test fun oneActionCannotSubmitAgainAfterAnUncertainResponseOrRedirect() = runBlocking {
        for (status in listOf(307, 503, 0)) {
            val contenders = List(4) { TorrentFixture().apply {
                listed = false
                this.status = {
                    if (it != "createtorrent") 200
                    else if (status == 0) throw java.net.SocketTimeoutException("fixture timeout")
                    else status
                }
            } }
            withProviderPlay({ true }) {
                repeat(10) { attempt ->
                    val fake = contenders[attempt % contenders.size]
                    assertTrue(runCatching { fake.resolver.resolve(fake.hash, episode = fake.episode) }.isFailure)
                }
            }
            assertEquals(1, contenders.sumOf { fake -> fake.calls.count { it == "createtorrent" } })
            assertFalse(contenders.any { it.redirects.any { follow -> follow } })
        }
    }

    @Test fun credentialOrActionRetirementDoesNotAuthorizeAnotherRequest() = runBlocking {
        val old = TorrentFixture()
        check(old.keys.setKey(DebridService.TOR_BOX, "changed"))
        assertTrue(runCatching { old.renew() }.isFailure)
        assertTrue(old.calls.isEmpty())
        val fresh = TorrentFixture().apply { listed = false }
        var current = true
        fresh.onRequest = { current = false }
        withProviderPlay({ current }) {
            assertTrue(runCatching { fresh.resolver.resolve(fresh.hash, episode = fresh.episode) }.isFailure)
        }
        assertEquals(listOf("mylist"), fresh.calls)
    }

    @Test fun aRetiredCredentialCannotIssueAnAlreadyConstructedRequest() = runBlocking {
        val fake = TorrentFixture()
        fake.onOpen = { if (it == "requestdl") check(fake.keys.setKey(DebridService.TOR_BOX, "rotated")) }
        assertTrue(runCatching { fake.renew() }.isFailure)
        assertEquals(listOf("mylist"), fake.calls)
    }

    @Test fun aQueueIdentifierCannotStandInForThePromotedTransfer() = runBlocking {
        val fake = TorrentFixture().apply {
            listed = false
            accepted = JSONObject().put("queued_id", 432)
            onRequest = { if (it == "createtorrent") listed = true }
        }
        val result = withProviderPlay({ true }) {
            fake.resolver.resolveWithIds(DebridService.TOR_BOX, fake.hash, episode = fake.episode)
        }
        assertEquals(35, result.torrentId)
        assertEquals(7, result.fileId)
        assertEquals(listOf("mylist", "createtorrent", "mylist", "requestdl"), fake.calls)
    }

    @Test fun cloudBrowserOnlyListsFinishedVideosWithUnambiguousIds() = runBlocking {
        for (reason in listOf("subtitle", "archive", "empty", "refused", "duplicate", "queued", "partial")) {
            val fake = TorrentFixture()
            when (reason) {
                "subtitle" -> fake.file.put("name", "Movie.srt")
                "archive" -> fake.file.put("name", "Movie.rar")
                "empty" -> fake.file.put("size", 0L)
                "refused" -> fake.success = false
                "duplicate" -> fake.duplicate = true
                "queued" -> fake.row.put("download_state", "queued")
                "partial" -> fake.row.put("download_present", false)
            }
            if (reason == "refused") {
                val result = runCatching { fake.resolver.listCloudLibrary(DebridService.TOR_BOX) }
                assertEquals(DebridResolver.DebridException.NotReady, result.exceptionOrNull())
            } else {
                assertTrue(reason, fake.resolver.listCloudLibrary(DebridService.TOR_BOX).isEmpty())
            }
            assertEquals(listOf("mylist"), fake.calls)
        }
    }

    @Test fun cloudResolutionRejectsChangedFileUnderSameNumber() = runBlocking {
        for (reason in listOf("name", "size", "state", "hash", "refused")) {
            val fake = TorrentFixture()
            val listed = fake.resolver.listCloudLibrary(DebridService.TOR_BOX).single()
            when (reason) {
                "name" -> fake.file.put("name", "Other.mkv")
                "size" -> fake.file.put("size", 1200L)
                "state" -> fake.row.put("download_state", "queued")
                "hash" -> fake.row.put("hash", "c".repeat(40))
                "refused" -> fake.success = false
            }
            assertTrue(reason, runCatching { fake.resolver.resolveLibraryItem(listed) }.isFailure)
            assertEquals(listOf("mylist", "mylist"), fake.calls)
        }
    }

    @Test fun cloudResolutionKeepsOriginalFileAfterReordering() = runBlocking {
        val fake = TorrentFixture()
        val listed = fake.resolver.listCloudLibrary(DebridService.TOR_BOX).single()
        val other = JSONObject().put("id", 9).put("name", "Larger.mkv").put("size", 1500L)
        fake.row.put("files", JSONArray().put(other).put(fake.file))
        assertEquals(fake.link, fake.resolver.resolveLibraryItem(listed))
        assertEquals(listOf("mylist", "mylist", "requestdl"), fake.calls)
    }

    @Test fun invalidCloudTransferTotalRemainsUnknown() = runBlocking {
        val fake = TorrentFixture()
        fake.file.put("size", Long.MAX_VALUE)
        fake.row.getJSONArray("files").put(JSONObject().put("id", 8).put("name", "Film.srt").put("size", 64L))
        assertEquals(0L, fake.resolver.listCloudLibrary(DebridService.TOR_BOX).single().size)
        assertEquals(listOf("mylist"), fake.calls)
    }

    @Test fun cloudLibraryRechecksTheRecordedFileAfterTheListing() = runBlocking {
        val fake = TorrentFixture()
        val item = fake.resolver.listCloudLibrary(DebridService.TOR_BOX).single()
        fake.file.put("id", 19)
        assertTrue(runCatching { fake.resolver.resolveLibraryItem(item) }.isFailure)
        assertEquals(listOf("mylist", "mylist"), fake.calls)
    }

    private fun replayRealDebrid(fake: TorrentFixture, states: List<JSONObject>, events: MutableList<String>): DebridResolver {
        check(fake.keys.setKey(DebridService.REAL_DEBRID, "fixture"))
        val replies = states.iterator()
        return DebridResolver(fake.keys, connection = { address ->
            object : HttpURLConnection(URL(address)) {
                private val body = ByteArrayOutputStream()
                override fun connect() = Unit
                override fun disconnect() = Unit
                override fun usingProxy() = false
                override fun getOutputStream() = body
                override fun getResponseCode(): Int {
                    if (!url.path.contains("/selectFiles/")) return 200
                    events += body.toString("UTF-8")
                    return 204
                }
                override fun getInputStream(): ByteArrayInputStream {
                    val answer = when (val operation = url.path.substringAfterLast('/')) {
                        "torrents" -> JSONArray().put(JSONObject().put("id", "transfer").put("status", "downloaded"))
                        "addMagnet" -> JSONObject().put("id", "transfer").also { events += operation }
                        "transfer" -> replies.next().put("id", "transfer").put("hash", fake.hash)
                            .also { events += it.getString("status") }
                        "link" -> JSONObject().put("download", fake.link).also { events += body.toString("UTF-8") }
                        else -> error("unexpected dispatch")
                    }
                    return ByteArrayInputStream(answer.toString().toByteArray())
                }
            }
        })
    }

    @Test fun realDebridWaitsForTheCompleteInventoryEvenWhenConversionAlreadyNamesTheEpisode() = runBlocking {
        fun info(status: String, bytes: Int?): JSONObject {
            val files = JSONArray()
            if (bytes != null) files.put(JSONObject().put("id", 7).put("path", "S02E07.mkv").put("bytes", bytes)
                .put("selected", if (status == "downloaded") 1 else 0))
            return JSONObject().put("status", status).put("files", files).put("links", JSONArray().put("wanted"))
        }
        val observations = listOf(0, 500, null).map { provisional ->
            val fake = TorrentFixture()
            val events = mutableListOf<String>()
            val resolver = replayRealDebrid(fake, listOf(info("magnet_conversion", provisional),
                info("waiting_files_selection", 1000), info("downloaded", 1000)), events)
            val result = runCatching { withProviderPlay({ true }) {
                resolver.resolve(fake.hash, service = DebridService.REAL_DEBRID, episode = fake.episode)
            } }
            events to (result.getOrNull() == fake.link)
        }
        val expected = listOf("addMagnet", "magnet_conversion", "waiting_files_selection", "files=7",
            "downloaded", "link=wanted")
        assertEquals(List(3) { expected to true }, observations)
    }

    @Test fun realDebridDoesNotSelectFilesWhileAnotherTransferIsActive() = runBlocking {
        for (statuses in listOf(listOf("queued", "downloading"), listOf("compressing", "uploading"), listOf("unknown"))) {
            val fake = TorrentFixture()
            val events = mutableListOf<String>()
            val states = statuses.map { status ->
                JSONObject().put("status", status).put("files", JSONArray().put(JSONObject().put("id", 7)
                    .put("path", "S02E07.mkv").put("bytes", 1000)))
            }
            val resolver = replayRealDebrid(fake, states, events)
            val result = runCatching { withProviderPlay({ true }) {
                resolver.resolve(fake.hash, service = DebridService.REAL_DEBRID, episode = fake.episode)
            } }
            assertEquals(listOf("addMagnet") + statuses, events)
            assertEquals(DebridResolver.DebridException.NotReady, result.exceptionOrNull())
            assertEquals(0, ProviderCircuitBreaker.shared.status(DebridService.REAL_DEBRID.id, fake.hash).consecutiveFailures)
        }
    }

    @Test fun historicalRealDebridLinksNeverTreatAnUnknownVideoSizeAsTheSmallest() = runBlocking {
        for (size in listOf("1000", 1000, 4_500_000_000L, 0, -1, "1e3", "9223372036854775808", "1000.2", 1000.2)) {
            val fake = TorrentFixture()
            val events = mutableListOf<String>()
            fun video(id: Int, bytes: Any) = JSONObject().put("id", id).put("path", "Film.$id.mkv")
                .put("selected", 1).put("bytes", bytes)
            val info = JSONObject().put("status", "downloaded")
                .put("files", JSONArray().put(video(7, size)).put(video(8, 100)))
                .put("links", JSONArray().put("feature").put("shorter"))
            val resolver = replayRealDebrid(fake, listOf(info), events)
            val entry = resolver.listCloudLibrary(DebridService.REAL_DEBRID).single()
            val result = runCatching { resolver.resolveLibraryItem(entry) }
            if (size in listOf("1000", 1000, 4_500_000_000L)) {
                assertEquals(fake.link, result.getOrThrow())
                assertEquals(listOf("downloaded", "link=feature"), events)
            } else {
                assertTrue("$size", result.isFailure)
                assertEquals(listOf("downloaded"), events)
            }
        }
    }

    @Test fun realDebridOnlyUnlocksTheExactFileSelectedOnThisPlay() = runBlocking {
        for (case in listOf("ok", "extra", "wrong-only", "bad-flag", "alias", "wrong-path", "wrong-id", "wrong-size",
            "extra-link", "zero", "missing", "fractional", "negative", "string", "before-zero", "before-missing",
            "before-fractional", "before-string", "before-clip")) {
            val account = TorrentFixture()
            check(account.keys.setKey(DebridService.REAL_DEBRID, "fixture-rd"))
            val unlocked = mutableListOf<String>()
            val selections = mutableListOf<String>()
            var reads = 0
            val resolver = DebridResolver(account.keys, connection = { address ->
                object : HttpURLConnection(URL(address)) {
                    private val body = ByteArrayOutputStream()
                    override fun connect() = Unit
                    override fun disconnect() = Unit
                    override fun usingProxy() = false
                    override fun getOutputStream() = body
                    override fun getResponseCode(): Int {
                        if (!url.path.contains("/selectFiles/")) return 200
                        selections += body.toString("UTF-8")
                        return 204
                    }
                    override fun getInputStream(): ByteArrayInputStream {
                        val result = when (url.path.substringAfterLast('/')) {
                            "addMagnet" -> JSONObject().put("id", "transfer")
                            "transfer" -> {
                                val before = reads++ == 0
                                val change = if (before) case.substringAfter("before-", "") else case
                                val other = JSONObject().put("id", 3).put("path", "S02E06.mkv").put("bytes", 200)
                                    .put("selected", when (change) {
                                        "extra", "wrong-only", "alias" -> 1
                                        "bad-flag" -> "1"
                                        else -> 0
                                    })
                                val wanted = JSONObject().put("id", if (change == "wrong-id") 17 else 7)
                                    .put("path", when (change) {
                                        "wrong-path" -> "Other/S02E07.mkv"
                                        "clip" -> "S02E07.Sample01.mkv"
                                        else -> "S02E07.mkv"
                                    })
                                    .put("selected", if (before || change == "wrong-only") 0 else 1)
                                if (change != "missing") wanted.put("bytes", when (change) {
                                    "wrong-size" -> 1001
                                    "zero" -> 0
                                    "negative" -> -1
                                    "fractional" -> 1000.25
                                    "string" -> "1000"
                                    else -> 1000
                                })
                                val links = JSONArray()
                                if (change in listOf("extra", "wrong-only", "extra-link")) links.put("wrong")
                                if (change != "wrong-only") links.put("wanted")
                                JSONObject().put("id", "transfer").put("hash", account.hash)
                                    .put("status", "downloaded").put("files", JSONArray().put(other).put(wanted))
                                    .put("links", links)
                            }
                            "link" -> {
                                unlocked += body.toString("UTF-8")
                                JSONObject().put("download", account.link)
                            }
                            else -> error("unexpected provider operation")
                        }
                        return ByteArrayInputStream(result.toString().toByteArray())
                    }
                }
            })
            val result = runCatching { withProviderPlay({ true }) {
                resolver.resolve(account.hash, service = DebridService.REAL_DEBRID, episode = account.episode)
            } }
            if (case == "ok") assertEquals(account.link, result.getOrThrow()) else assertTrue(case, result.isFailure)
            assertEquals(case, if (case == "ok") listOf("link=wanted") else emptyList(), unlocked)
            assertEquals(case, if (case.startsWith("before-")) emptyList() else listOf("files=7"), selections)
            assertEquals(case, if (case.startsWith("before-")) 1 else 2, reads)
        }
    }

    @Test fun torBoxAppliesBoundsToAllRowsBeforeRenewalFiltersByFileId() = runBlocking {
        for (delta in -1..1) {
            val fake = TorrentFixture()
            val padding = "é".repeat(2047) + "a".repeat(2 + delta)
            fake.row.getJSONArray("files").put(JSONObject().put("id", 20).put("name", padding))
            val result = runCatching { fake.renew() }
            if (delta <= 0) assertEquals(fake.link, result.getOrThrow()) else assertTrue(result.isFailure)
            assertEquals(if (delta > 0) listOf("mylist") else listOf("mylist", "requestdl"), fake.calls)
        }
    }

    @Test fun boundedTorBoxPagesNeverTruncateAwayAnAmbiguousTransfer() = runBlocking {
        for (delta in -1..1) {
            val fake = TorrentFixture()
            val filler = JSONObject().put("id", 50).put("name", "readme.txt")
            val info = JSONArray()
            repeat(16_383 + delta) { info.put(filler) }
            val extra = JSONObject().put("id", 44).put("hash", "unrelated").put("files", info)
            val response = JSONObject().put("success", true).put("data", JSONArray().put(fake.row).put(extra))
            val resolver = DebridResolver(fake.keys, connection = { address ->
                object : HttpURLConnection(URL(address)) {
                    override fun connect() = Unit
                    override fun disconnect() = Unit
                    override fun usingProxy() = false
                    override fun getResponseCode() = 200
                    override fun getInputStream() = ByteArrayInputStream(response.toString().toByteArray())
                }
            })
            val result = runCatching { resolver.listCloudLibrary(DebridService.TOR_BOX) }
            if (delta <= 0) assertEquals("35", result.getOrThrow().single().providerId)
            else assertTrue(result.isFailure)
        }
    }

    @Test fun explicitAnimeMappingsStillChooseAUniqueRealVideoOnly() = runBlocking {
        for (pattern in listOf(null, "^Show - 027[.]mkv$", "/^Group/Show - 027[.]mkv$/i", "027", "sample01")) {
            val fake = TorrentFixture()
            fake.file.put("name", "Group/Show - 027.mkv")
            fake.row.getJSONArray("files").put(JSONObject().put("id", 3).put("name", "Show - 027.sample01.mkv"))
            val result = runCatching {
                fake.resolver.resolveUsenet("https://fixture.invalid/item", knownHash = fake.hash,
                    fileMustInclude = pattern, episode = fake.episode, fileIdx = 1, allowCreate = false)
            }
            if (pattern == null || pattern == "sample01") {
                assertTrue(result.isFailure)
                assertEquals(listOf("mylist"), fake.calls)
            } else {
                assertEquals(fake.link, result.getOrThrow())
                assertEquals(listOf("mylist", "requestdl"), fake.calls)
            }
        }
    }

    @Test fun unknownLengthInventoryStreamsStopAtTheFirstExcessByte() = runBlocking {
        val limit = 16 * 1024 * 1024
        for (service in listOf(DebridService.REAL_DEBRID, DebridService.TOR_BOX)) {
            val account = TorrentFixture()
            check(account.keys.setKey(service, "fixture"))
            val json = if (service == DebridService.REAL_DEBRID) "[]" else """{"success":true,"data":[]}"""
            for (delta in listOf(-1, 0, 1, 8192)) {
                val payload = ByteArray(limit + delta) { 32 }
                json.toByteArray().copyInto(payload)
                val input = ByteArrayInputStream(payload)
                val resolver = DebridResolver(account.keys, connection = { address ->
                    object : HttpURLConnection(URL(address)) {
                        override fun connect() = Unit
                        override fun disconnect() = Unit
                        override fun usingProxy() = false
                        override fun getResponseCode() = 200
                        override fun getInputStream() = input
                    }
                })
                val result = runCatching { resolver.listCloudLibrary(service) }
                if (delta > 0) assertTrue("$service $delta", result.isFailure)
                else assertTrue(result.getOrThrow().isEmpty())
                assertEquals("$service $delta", (delta - 1).coerceAtLeast(0), input.available())
            }
        }
    }

    @Test fun oversizedDeclaredResponsesAreNeverRead() = runBlocking {
        val account = TorrentFixture()
        val input = ByteArrayInputStream("""{"success":true,"data":[]}""".toByteArray())
        val initial = input.available()
        val resolver = DebridResolver(account.keys, connection = { address ->
            object : HttpURLConnection(URL(address)) {
                override fun connect() = Unit
                override fun disconnect() = Unit
                override fun usingProxy() = false
                override fun getResponseCode() = 200
                override fun getContentLengthLong() = 16L * 1024 * 1024 + 1
                override fun getInputStream() = input
            }
        })
        assertTrue(runCatching { resolver.listCloudLibrary(DebridService.TOR_BOX) }.isFailure)
        assertEquals(initial, input.available())
    }

    @Test fun alternativeProvidersRequireMatchingStatusAndPlayableEpisode() = runBlocking {
        for (service in listOf(DebridService.ALL_DEBRID, DebridService.PREMIUMIZE)) {
            val cases = if (service == DebridService.ALL_DEBRID)
                listOf("ok", "episode", "zip", "clip", "over-limit", "hash", "id", "string", "duplicate", "failed") else listOf("ok", "episode", "zip", "clip", "over-limit")
            for (case in cases) {
                val account = TorrentFixture()
                check(account.keys.setKey(service, "fixture"))
                val file = when (case) {
                    "episode" -> "Show.S02E08.mkv"
                    "zip" -> "Show.S02E07.zip"
                    "clip" -> "Show.S02E07.sample720p.mp4"
                    "over-limit" -> "é".repeat(2048) + "/Show.S02E07.mkv"
                    else -> "Show.S02E07.mkv"
                }
                val calls = mutableListOf<String>()
                val resolver = DebridResolver(account.keys, connection = { address ->
                    object : HttpURLConnection(URL(address)) {
                        override fun connect() = Unit
                        override fun disconnect() = Unit
                        override fun usingProxy() = false
                        override fun getOutputStream() = ByteArrayOutputStream()
                        override fun getResponseCode() = 200
                        override fun getInputStream(): ByteArrayInputStream {
                            val verb = url.path.substringAfterLast('/')
                            calls += verb
                            val envelope = JSONObject().put("status", "success")
                            val link = JSONObject().put("filename", file).put("path", file).put("link", account.link)
                            val payload = when (verb) {
                                "upload" -> JSONObject().put("magnets", JSONArray()
                                    .put(JSONObject().put("id", if (case == "string") "42" else 42))
                                    .also { if (case == "duplicate") it.put(JSONObject().put("id", 43)) })
                                "status" -> JSONObject().put("magnets", JSONObject()
                                    .put("id", if (case == "id") 43 else 42)
                                    .put("hash", if (case == "hash") "other" else account.hash)
                                    .put("statusCode", 4).put("links", JSONArray().put(link)))
                                "unlock" -> JSONObject().put("link", account.link)
                                "directdl" -> JSONObject().also { envelope.put("content", JSONArray().put(link)) }
                                else -> error("unexpected dispatch")
                            }
                            if (case == "failed" && verb == "status") envelope.put("status", "error")
                            return ByteArrayInputStream(envelope.put("data", payload).toString().toByteArray())
                        }
                    }
                })
                val resolved = runCatching { withProviderPlay({ true }) {
                    resolver.resolve(account.hash, service = service, episode = account.episode)
                } }
                if (case == "ok") assertEquals(account.link, resolved.getOrThrow()) else {
                    assertTrue("$service accepted $case", resolved.isFailure)
                    assertFalse("unlocked an unverified file", "unlock" in calls)
                }
            }
        }
    }

    @Test fun sharedOrMissingRestrictedLinksCannotChooseAnEpisode() = runBlocking {
        for (service in listOf(DebridService.REAL_DEBRID, DebridService.ALL_DEBRID, DebridService.PREMIUMIZE)) {
            for (cloud in listOf(false, true)) {
                for (other in listOf("https://media.invalid/one", "https://media.invalid/selected", " ", 42)) {
                    val account = TorrentFixture()
                    check(account.keys.setKey(service, "fixture"))
                    val answer = mutableListOf<String>()
                    val resolver = DebridResolver(account.keys, connection = { address ->
                        object : HttpURLConnection(java.net.URI(address).toURL()) {
                            override fun connect() = Unit
                            override fun disconnect() = Unit
                            override fun usingProxy() = false
                            override fun getOutputStream() = ByteArrayOutputStream()
                            override fun getResponseCode() = if (url.path.contains("/selectFiles/")) 204 else 200
                            override fun getInputStream(): ByteArrayInputStream {
                                val operation = url.path.substringAfterLast('/')
                                val files = JSONArray()
                                for (number in 1..2) {
                                    val file = "Show.S01E0$number.mkv"
                                    files.put(JSONObject().put("type", "file").put("id", number).put("selected", 1)
                                        .put("path", file).put("filename", file).put("name", file).put("size", number)
                                        .put("bytes", number).put("link", if (number == 1) other else account.link))
                                }
                                val rd = JSONObject().put("id", "transfer").put("hash", account.hash)
                                    .put("status", "downloaded").put("files", files)
                                    .put("links", JSONArray().put(other).put(account.link))
                                val ad = JSONObject().put("id", 42).put("hash", account.hash)
                                    .put("statusCode", 4).put("links", files)
                                val envelope = JSONObject().put("status", "success")
                                val result = when (operation) {
                                    "torrents" -> JSONArray().put(rd)
                                    "addMagnet", "transfer" -> rd
                                    "link", "unlock" -> {
                                        answer += operation
                                        envelope.put("download", account.link).put("data", JSONObject().put("link", account.link))
                                    }
                                    "upload", "status" -> envelope.put("data", JSONObject().put("magnets",
                                        if (cloud || operation == "upload") JSONArray().put(ad) else ad))
                                    "directdl", "list" -> envelope.put("content", files)
                                    else -> error("unexpected dispatch")
                                }
                                return ByteArrayInputStream(result.toString().toByteArray())
                            }
                        }
                    })
                    val selected = runCatching {
                        if (cloud) resolver.resolveLibraryItem(resolver.listCloudLibrary(service).last())
                        else withProviderPlay({ true }) { resolver.resolve(account.hash, service = service,
                            episode = DebridResolver.Episode(1, 2)) }
                    }
                    if ((other == "https://media.invalid/one" && (cloud || service != DebridService.REAL_DEBRID)) ||
                        (cloud && service == DebridService.PREMIUMIZE && other != account.link)) {
                        assertEquals(account.link, selected.getOrThrow())
                    } else {
                        assertTrue("$service cloud=$cloud accepted ambiguous links", selected.isFailure)
                        assertTrue(answer.isEmpty())
                    }
                }
            }
        }
    }

    private class CloudFixture(val service: DebridService) {
        val account = TorrentFixture()
        val requests = mutableListOf<String>()
        var body = "[]"
        var code = 200
        var total: Int? = null
        var afterRead: (() -> Unit)? = null
        init {
            check(account.keys.setKey(DebridService.TOR_BOX, ""))
            check(account.keys.setKey(service, "fixture"))
        }
        val resolver = DebridResolver(account.keys, connection = { address ->
            object : HttpURLConnection(java.net.URI(address).toURL()) {
                override fun connect() = Unit
                override fun disconnect() = Unit
                override fun usingProxy() = false
                override fun getHeaderField(name: String?) = if (name.equals("X-Total-Count", true)) total?.toString() else null
                override fun getResponseCode(): Int {
                    assertEquals("GET", requestMethod)
                    check(url.path == "/rest/1.0/torrents" || url.path == "/api/folder/list")
                    requests.add(url.query)
                    return code
                }
                override fun getInputStream(): ByteArrayInputStream {
                    afterRead?.invoke()
                    return ByteArrayInputStream(body.toByteArray())
                }
            }
        })
        val coordinator = DebridCoordinator(resolver, account.keys, protectedRuntime = null)
    }

    @Test fun cloudOffersMoreWhenTheFirstTransfersAreNotFinished() = runBlocking {
        val fake = CloudFixture(DebridService.REAL_DEBRID)
        fake.total = 2
        fake.body = """[{"id":"one","status":"downloading"}]"""
        val result = fake.coordinator.cloudLibrary()
        val first = result.getValue(fake.service)
        assertTrue(first.more && first.items.isEmpty() && first.rawCount == 1)
        fake.body = """[{"id":"two","status":"downloaded"}]"""
        val second = fake.coordinator.browseCloud(first, DebridResolver.CloudStep.More)
        assertEquals("two", second?.items?.single()?.providerId)
        assertEquals("limit=200&offset=1", fake.requests.last())
    }

    @Test fun cloudFolderOnlyRootIsBrowsable() = runBlocking {
        val fake = CloudFixture(DebridService.PREMIUMIZE)
        fake.body = """{"status":"success","folder_id":"root","content":[{"type":"folder","id":"tv+&","name":"TV"}]}"""
        assertTrue(fake.coordinator.cloudLibrary().containsKey(fake.service))
    }

    @Test fun cloudInventoryAdvancesRawOffsetsAndRetainsKnownFilesOnInterruption() = runBlocking {
        val fake = CloudFixture(DebridService.REAL_DEBRID)
        fun transfers(ids: IntRange) = ids.joinToString(prefix = "[", postfix = "]") {
            """{"id":"job$it","filename":"Episode$it.mkv","status":"downloaded"}"""
        }
        val more = DebridResolver.CloudStep.More
        fake.body = transfers(0..199)
        val first = fake.coordinator.cloudLibrary().getValue(fake.service)
        assertEquals(200, first.rawCount)
        assertTrue(first.more)
        val replay = checkNotNull(fake.coordinator.browseCloud(first, more))
        assertEquals(DebridResolver.CloudIssue.INCOMPLETE, replay.issue)
        assertEquals(first.items, replay.items)
        assertFalse(replay.more)
        fake.code = 401
        val expired = checkNotNull(fake.coordinator.browseCloud(first, more))
        assertEquals(DebridResolver.CloudIssue.SIGN_IN, expired.issue)
        assertFalse(expired.more)
        assertEquals(first.items.last().id to 200, expired.landingAfter(first, more))
        assertEquals(first.items, expired.items)
        fake.code = 503
        val partial = checkNotNull(fake.coordinator.browseCloud(first, more))
        assertEquals(DebridResolver.CloudIssue.INTERRUPTED, partial.issue)
        assertEquals(first.rawCount, partial.rawCount)
        assertEquals(first.items, partial.items)
        fake.code = 200
        fake.body = transfers(199..398)
        fake.total = 402
        val second = checkNotNull(fake.coordinator.browseCloud(partial, checkNotNull(partial.retry)))
        assertEquals(400, second.rawCount)
        assertEquals(399, second.items.size)
        assertEquals(second.items[200].id to 201, second.landingAfter(partial, more))
        assertEquals("footer:${fake.service.id}" to 201, partial.landingAfter(first, more))
        fake.body = transfers(399..400)
        val last = checkNotNull(fake.coordinator.browseCloud(second, more))
        assertEquals((0..400).map { "job$it" }, last.items.map { it.providerId })
        assertEquals(402, last.rawCount)
        assertTrue(last.items.all { it.listedOwner == first.owner && it.credentialRevision == first.revision })
        assertFalse(last.more)
        assertEquals(listOf(0, 200, 200, 200, 200, 400).map { "limit=200&offset=$it" }, fake.requests)
        fake.code = 204
        fake.total = null
        val end = checkNotNull(fake.coordinator.browseCloud(first, more))
        assertFalse(end.more)
        assertEquals(null, end.issue)
        assertEquals(first.items, end.items)
        fake.code = 200
        fake.body = transfers(200..400)
        assertEquals(DebridResolver.CloudIssue.INTERRUPTED, fake.coordinator.browseCloud(first, more)?.issue)
        fake.body = transfers(200..202)
        fake.afterRead = { check(fake.account.keys.setKey(fake.service, "new-fixture")) }
        assertEquals(null, fake.coordinator.browseCloud(first, more))
        val count = fake.requests.size
        assertEquals(null, fake.coordinator.browseCloud(first, more))
        assertEquals(count, fake.requests.size)
    }

    @Test fun cloudNavigatesOnlyVisibleFoldersAndReturnsThroughAnEmptyChild() = runBlocking {
        val fake = CloudFixture(DebridService.PREMIUMIZE)
        fake.body = """{"status":"success","folder_id":"root","content":[{"type":"folder","id":"tv+&","name":"TV"}]}"""
        val root = fake.coordinator.cloudLibrary().getValue(fake.service)
        val folder = root.folders.single()
        val parent = DebridResolver.CloudStep.Parent
        val enter = DebridResolver.CloudStep.Enter(folder)
        assertEquals(null, fake.coordinator.browseCloud(root, parent))
        assertEquals(null, fake.coordinator.browseCloud(root, DebridResolver.CloudStep.Enter(folder.copy(id = "other"))))
        assertEquals(listOf("apikey=fixture"), fake.requests)
        fake.body = """{"status":"success","folder_id":"wrong","content":[]}"""
        val wrong = checkNotNull(fake.coordinator.browseCloud(root, enter))
        assertEquals(DebridResolver.CloudIssue.INTERRUPTED, wrong.issue)
        assertEquals(root.folders, wrong.folders)
        assertEquals("apikey=fixture&id=tv%2B%26", fake.requests.last())
        val nested = """
            {"status":"success","folder_id":"tv+&","content":[
              {"type":"folder","id":"root","name":"Root"},
              {"type":"folder","id":"tv+&","name":"TV"},
              {"type":"folder","id":"next","name":"Season 2"},
              {"type":"file","id":"v","name":"Feature.mkv","link":"https://fixture.invalid/main"},
              {"type":"file","id":"","name":"Other.mkv","link":"https://fixture.invalid/other"},
              {"type":"file","id":"","name":"Bonus.mkv","link":"https://fixture.invalid/bonus"},
              {"type":"file","id":"same","name":"Duplicate.mkv","link":"https://fixture.invalid/a"},
              {"type":"file","id":"same","name":"Duplicate.mkv","link":"https://fixture.invalid/b"},
              {"type":"file","id":7,"name":"Numeric.mkv","link":"https://fixture.invalid/n1"},
              {"type":"file","id":"7","name":"String.mkv","link":"https://fixture.invalid/n2"},
              {"type":"folder","id":"8","name":"Conflict"},
              {"type":"file","id":8,"name":"Conflict.mkv","link":"https://fixture.invalid/n3"}
            ]}
        """
        fake.body = nested
        val child = checkNotNull(fake.coordinator.browseCloud(wrong, checkNotNull(wrong.retry)))
        assertEquals(listOf("v", "", ""), child.items.map { it.providerId })
        assertEquals(3, child.items.map { it.id }.toSet().size)
        assertEquals(listOf(folder), child.path)
        assertEquals(listOf("next"), child.folders.map { it.id })
        assertEquals(DebridResolver.CloudIssue.INCOMPLETE, child.issue)
        fake.body = """{"status":"success","folder_id":"next","content":[]}"""
        val empty = checkNotNull(fake.coordinator.browseCloud(child, DebridResolver.CloudStep.Enter(child.folders.single())))
        assertTrue(empty.items.isEmpty() && empty.path.size == 2)
        assertEquals("parent:${fake.service.id}" to 1,
            empty.landingAfter(child, DebridResolver.CloudStep.Enter(child.folders.single())))
        assertEquals("folder:${fake.service.id}:next" to 2, child.landingAfter(empty, parent))
        fake.body = nested
        assertEquals(child.items, fake.coordinator.browseCloud(empty, parent)?.items)
        fake.body = """{"status":"success","folder_id":"root","content":[]}"""
        assertTrue(fake.coordinator.browseCloud(child, parent)?.path?.isEmpty() == true)
        assertEquals("apikey=fixture", fake.requests.last())
    }

    @Test fun premiumizeCloudRejectsAllCrossFieldAliasesAndRetainsIndependentRows() = runBlocking {
        val account = TorrentFixture()
        check(account.keys.setKey(DebridService.PREMIUMIZE, "fixture"))
        val rows = JSONArray()
        val base = "https://media.invalid"
        fun file(id: String, stream: Any, direct: Any) {
            rows.put(JSONObject().put("id", id).put("type", "file").put("name", "$id.mkv")
                .put("stream_link", stream).put("link", direct))
        }
        file("one", "$base/A", "$base/X")
        file("two", "$base/X", "$base/B")
        file("bad-second", "$base/D#first", 42)
        file("shares-first", "$base/E", "$base/D#second")
        file("shares-last", "$base/F?part=1", "$base/G")
        file("bad-first", " ", "$base/F?part=1")
        file("independent", "$base/C", "$base/C")
        val signed = "$base/F?part=2&signature=value%2Bvalue#chapter"
        file("signed", signed, "$base/H")
        val resolver = DebridResolver(account.keys, connection = { address ->
            object : HttpURLConnection(java.net.URI(address).toURL()) {
                override fun connect() = Unit
                override fun disconnect() = Unit
                override fun usingProxy() = false
                override fun getResponseCode() = 200
                override fun getInputStream() = ByteArrayInputStream(
                    JSONObject().put("status", "success").put("content", rows).toString().toByteArray())
            }
        })
        val listed = resolver.listCloudLibrary(DebridService.PREMIUMIZE)
        assertEquals(listOf("independent", "signed"), listed.map { it.providerId })
        assertEquals("$base/C", resolver.resolveLibraryItem(listed.first()))
        assertEquals(signed, resolver.resolveLibraryItem(listed.last()))
    }

    @Test fun cloudCoordinatorRechecksTheSameCredentialAfterTheIoReturnHop() = runBlocking {
        val account = TorrentFixture()
        check(account.keys.setKey(DebridService.PREMIUMIZE, "original"))
        val item = DebridResolver.DebridLibraryItem("pm", DebridService.PREMIUMIZE, "movie", 1L, null, "file",
            null, null, account.link, credentialRevision = account.keys.currentCredentialRevision(), listedOwner = account.owner)
        val returned = java.util.concurrent.LinkedBlockingQueue<Runnable>()
        val caller = object : kotlinx.coroutines.CoroutineDispatcher() {
            override fun dispatch(context: kotlin.coroutines.CoroutineContext, block: Runnable) { returned.add(block) }
        }
        val coordinator = DebridCoordinator(account.resolver, account.keys)
        // A direct Premiumize link can finish on IO before withContext even suspends.
        // Hold the resolver's final provider check until the caller has yielded.
        val callerYielded = java.util.concurrent.CountDownLatch(1)
        val pending = async(caller) {
            runCatching {
                withProviderPlay({
                    check(callerYielded.await(5, java.util.concurrent.TimeUnit.SECONDS)) { "Caller did not suspend" }
                    true
                }) { coordinator.resolveLibraryItem(item) }
            }
        }
        try {
            checkNotNull(returned.poll(5, java.util.concurrent.TimeUnit.SECONDS)).run()
        } finally {
            callerYielded.countDown()
        }
        val handoff = checkNotNull(returned.poll(5, java.util.concurrent.TimeUnit.SECONDS))
        check(account.keys.setKey(DebridService.PREMIUMIZE, "replacement"))
        handoff.run()
        assertTrue(pending.await().exceptionOrNull() === DebridResolver.DebridException.OwnerChanged)
    }

    @Test fun phoneAndTvRetryConsumersCheckAdmissionAndClearOnlyTheirOwnRejectedReady() {
        for (tv in listOf(false, true)) {
            val path = if (tv) "ui/tv/TvApp.kt" else "ui/VortXApp.kt"
            val vm = if (tv) "playerVm" else "advanceVm"
            val ready = if (tv) "state" else "pb"
            val branch = source("src/main/kotlin/com/vortx/android/$path")
                .substringAfter("when (val $ready = retryPlayback)")
                .substringAfter("is Playback.Ready -> {").substringBefore("is Playback.Failed")
            val owned = branch.indexOf("$vm.playback.value !== $ready")
            val check = branch.indexOf("!$ready.isAdmitted()")
            val clear = branch.indexOf("$vm.clearPlayback()")
            val close = branch.indexOf("$ready.playable.playbackLease?.close()")
            val stop = branch.indexOf("return@LaunchedEffect", close)
            val mount = branch.indexOf("playing = ")
            assertTrue(path, owned >= 0 && check > owned && clear > check && close > clear && stop > close && mount > stop)
            assertTrue(branch.substring(check, close).contains("retryingSource = false"))
            if (!tv) assertTrue(branch.substring(check, close).contains("manualSourcePick = false"))
        }
    }

    @Test fun aListedLinkCannotOutliveItsCredential() = runBlocking {
        val fake = TorrentFixture()
        check(fake.keys.setKey(DebridService.PREMIUMIZE, "old"))
        val old = DebridResolver.DebridLibraryItem("pm", DebridService.PREMIUMIZE, "movie", 1L, null, "file",
            null, null, fake.link, credentialRevision = fake.keys.currentCredentialRevision())
        check(fake.keys.setKey(DebridService.PREMIUMIZE, "replacement"))
        assertTrue(runCatching { fake.resolver.resolveLibraryItem(old) }.isFailure)
        assertTrue(fake.calls.isEmpty())
    }

    @Test fun retryConsumesOnlyTheExactPlayingTransferFileOwnerAndProfile() = runBlocking {
        val fixture = TorrentFixture()
        val proof = withProviderSource({ true }, "profile") {
            fixture.resolver.resolve(fixture.hash, episode = fixture.episode)
            checkNotNull(kotlinx.coroutines.currentCoroutineContext()[ProviderSource]?.renewal)
        }
        suspend fun retry(profile: String = "profile") = withProviderSource({ true }, profile) {
            fixture.resolver.renewPlaying(proof, false, listOf(fixture.hash), fixture.episode, null, null)
        }
        fixture.calls.clear()
        // A new sibling does not displace the exact file captured by the playing instance.
        fixture.row.getJSONArray("files").put(JSONObject(fixture.file.toString()).put("id", 12))
        assertEquals(fixture.link, retry())
        assertEquals(listOf("mylist", "requestdl"), fixture.calls)
        fixture.calls.clear()
        assertTrue(runCatching { retry("replacement") }.isFailure)
        assertTrue(fixture.calls.isEmpty())
        fixture.row.put("id", 36)
        assertTrue(runCatching { retry() }.isFailure)
        fixture.row.put("id", 35)
        fixture.file.put("name", "Different.S02E07.mkv")
        assertTrue(runCatching { retry() }.isFailure)
        check(fixture.keys.setKey(DebridService.TOR_BOX, "new"))
        assertTrue(runCatching { retry() }.isFailure)
        assertEquals(listOf("mylist", "mylist"), fixture.calls)
    }

    @Test fun magnetAuthorityIsCapturedOnTapAndRetiredBeforeWorkOrPublication() {
        val root = "src/main/kotlin/com/vortx/android/"
        val screen = source(root + "ui/search/PlayLinkScreen.kt").substringAfter("fun resolveAndPlay(").substringBefore("fun play()")
        assertTrue(screen.substringBefore("scope.launch").contains("captureProviderGesture()"))
        val capture = source(root + "debrid/DebridResolver.kt").substringAfter("fun captureProviderGesture(")
            .substringBefore("internal suspend fun")
        assertTrue(capture.contains("PlaybackOwnerEpoch.capture()"))
        assertTrue(capture.contains("NativeProviderAccess.readDelivery(emptySet())"))
        assertTrue(capture.contains("NativeProviderAccess.readDelivery(emptySet(), credentials.owner) == credentials"))
        assertTrue(screen.contains("withProviderPlay(current)"))
        assertTrue(screen.substringAfter("val result =").substringBefore("onPlay(playable)").contains("!current()"))
        val catalog = source(root + "engine/NativeCatalogRepository.kt").substringAfter("override suspend fun resolveMagnet(")
            .substringBefore("override suspend fun signIn(")
        assertTrue(catalog.contains("check(!parental(read))"))
        assertFalse(catalog.contains("withProviderPlay("))
        val player = source(root + "player/PlayerScreen.kt")
        assertTrue(player.substringAfter("fun exitPlayer()").substringBefore("currentOnBack()")
            .contains("sourceSwitchCoordinator.invalidateIfCurrent(outerPlaybackSessionId)"))
    }

    @Test fun credentialRetirementBetweenResolutionAndAcceptanceClosesTheRejectedLeaseOnce() = runBlocking {
        val fixture = TorrentFixture()
        val admission = withProviderSource({ true }, "profile") {
            fixture.resolver.resolve(fixture.hash, episode = fixture.episode)
            checkNotNull(kotlinx.coroutines.currentCoroutineContext()[ProviderSource]?.admission)
        }
        var closes = 0
        val playable = com.vortx.android.model.Playable(fixture.link, "Selected",
            playbackLease = AutoCloseable { closes++ }, providerAdmission = admission)
        val ready = com.vortx.android.ui.viewmodel.Playback.Ready(playable)
        val pending = com.vortx.android.player.PlayerSourceSwitchResolution(
            playable = playable,
            commitGate = com.vortx.android.player.PlayerSourceSwitchCommitGate(),
            commitAuthorityIsCurrent = { true },
            commitAccepted = { error("stale admission") },
        )
        assertTrue(ready.isAdmitted())
        check(fixture.keys.setKey(DebridService.TOR_BOX, "replacement"))
        assertFalse(ready.isAdmitted())
        assertFalse(pending.commitIfCurrent { true })
        pending.discard()
        assertEquals(1, closes)
    }

    @Test fun providerAdmissionSurvivesTheNativeAndReadyHandoffs() {
        val root = "src/main/kotlin/com/vortx/android/"
        assertTrue(source(root + "engine/NativeCatalogRepository.kt").contains("playable.providerIsCurrent()"))
        assertTrue(source(root + "ui/viewmodel/DetailViewModel.kt").contains("playable.providerIsCurrent()"))
        assertTrue(source(root + "player/PlayerSourceSwitching.kt").contains("playable.providerIsCurrent()"))
    }

    @Test fun sameSourceRenewalAndCreationTransportRemainBoundAtTheActualCaller() {
        val root = "src/main/kotlin/com/vortx/android/"
        val vm = source(root + "ui/viewmodel/DetailViewModel.kt")
        val resolver = source(root + "debrid/DebridResolver.kt")
        val catalog = source(root + "engine/NativeCatalogRepository.kt")
        val retry = vm.substringAfter("fun retrySameSource(").substringBefore("fun retryNextSource(")
        assertTrue(retry.contains("providerRetry"))
        assertTrue(resolver.contains(".retryOnConnectionFailure(false)"))
        assertTrue(resolver.contains(".followRedirects(false)"))
        assertTrue(resolver.contains(".followSslRedirects(false)"))
        assertTrue(catalog.contains("withProviderSource(sourceCurrent, read.owner.profileID)"))
    }

    @Test fun automaticDenialsDoNotTripTheProviderBreakerForTheNextDeliberatePlay() = runBlocking {
        val fake = TorrentFixture().apply { listed = false }
        repeat(10) {
            assertTrue(runCatching { fake.resolver.resolve(fake.hash, episode = fake.episode) }.isFailure)
        }
        assertFalse(fake.calls.contains("createtorrent"))
        assertEquals(fake.link, withProviderPlay({ true }) { fake.resolver.resolve(fake.hash, episode = fake.episode) })
        assertEquals(1, fake.calls.count { it == "createtorrent" })
    }

    @Test fun sourceChecksCanOnlyNarrowAnExistingGesture() = runBlocking {
        withProviderSource({ true }, "profile") { assertFalse(providerPlayIsCurrent()) }
        withProviderPlay({ true }) {
            withProviderSource({ false }, "profile") { assertFalse(claimProviderPlay()) }
            withProviderSource({ true }, "profile") { assertTrue(claimProviderPlay()) }
            assertFalse(claimProviderPlay())
        }
    }

    private fun playbackRef(owner: DebridOwnerToken) =
        DebridCoordinator.DebridPlaybackRef(
            url = "https://example.invalid/video",
            service = DebridService.REAL_DEBRID,
            owner = owner,
            infoHash = "0123456789abcdef",
            torrentId = null,
            fileId = null,
            fileIdx = 4,
            episode = DebridResolver.Episode(season = 2, episode = 7),
        )

    private class InMemoryStore : DebridKeyValueStore {
        private val values = mutableMapOf<String, String>()
        private var claim: LegacyOwnerReservation = LegacyOwnerReservation.Missing

        override fun snapshot(vararg keys: String): DebridStorageSnapshot =
            DebridStorageSnapshot(
                DebridStorageAvailability.AVAILABLE,
                keys.distinct().associateWith { values[it] },
            )

        override fun write(values: Map<String, String?>): Boolean {
            values.forEach { (key, value) ->
                if (value == null) this.values.remove(key) else this.values[key] = value
            }
            return true
        }

        override fun legacyOwnerReservation(): LegacyOwnerReservation = claim

        override fun claimLegacyOwner(owner: String): Boolean {
            val existing = claim
            if (existing is LegacyOwnerReservation.Claimed) return existing.owner == owner
            claim = LegacyOwnerReservation.Claimed(owner)
            return true
        }
    }

    private fun source(relativePath: String): String {
        val candidates = listOf(
            File(relativePath),
            File("app/$relativePath"),
            File("android/app/$relativePath"),
        )
        return candidates.firstOrNull(File::isFile)?.readText()
            ?: error("Could not locate $relativePath from ${File(".").absolutePath}")
    }
}
