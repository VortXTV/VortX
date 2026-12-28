package com.vortx.android.iptv

import com.vortx.android.data.AddonViewer
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.ui.components.permitsGuideEdit
import com.vortx.android.data.CatalogRepository
import com.vortx.android.data.PreviewCatalogRepository
import com.vortx.android.model.InstalledAddon
import com.vortx.android.security.ConditionalCredentialWrite
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class IPTVCleanupCoordinatorTest {
    private val ownerDigest = "a".repeat(64)
    private val registration = IPTVRegistration(
        slug = "slug1",
        manifestUrl = "https://iptv.vortx.tv/c/slug1/manifest.json",
    )
    private val playlist = IPTVPlaylist(
        id = registration.slug,
        name = "IPTV",
        kind = IPTVKind.M3U,
        transportUrl = registration.manifestUrl,
        createdAtMillis = 1_000L,
    )
    private val credentials = IPTVCredentials(m3uUrl = "https://provider.example/list.m3u")
    private val addon = InstalledAddon(
        transportUrl = registration.manifestUrl,
        name = "IPTV",
        rawDescriptorJson = "{}",
    )

    @Test fun playlistEditorSurvivesItsOwnCatalogueChangeOnly() = runBlocking {
        val opened = ContinueWatchingOwner("home", ownerDigest, "account.home", true, 2)
        var now = opened
        var active = true
        val editor = AddonViewer(true, PreviewCatalogRepository(0), Any(), ownerDigest) { active }
        val store = IPTVPlaylistStore(FakePersistence())
        val actor = actions().copy(isCurrent = { editor.ownsPlaylistEdit(opened, now) })
        val result = IPTVAddCoordinator(store, {
            now = opened.copy(revision = 3)
            Result.success(Unit)
        }, actor).complete(registration, playlist, credentials)
        assertTrue(result is IPTVAddOutcome.Added)
        assertTrue(actor.isCurrent())
        assertFalse(editor.ownsPlaylistEdit(opened, now.copy(profileId = "guest")))
        assertFalse(editor.ownsPlaylistEdit(opened, now.copy(principal = "account.other")))
        assertFalse(editor.ownsPlaylistEdit(opened, now.copy(accountSlot = "b".repeat(64))))
        assertFalse(editor.ownsPlaylistEdit(opened, now.copy(usesEngineHistory = false)))
        active = false
        assertFalse(actor.isCurrent())
    }

    @Test fun guideEditsRespectPlaylistProtection() {
        assertTrue(LiveLockRules().permitsGuideEdit(false))
        assertFalse(LiveLockRules(settings = true).permitsGuideEdit(false))
        assertTrue(LiveLockRules(settings = true).permitsGuideEdit(true))
        assertFalse(LiveLockRules.denied.permitsGuideEdit(true))
    }

    @Test
    fun `a fresh process never adopts a legacy or different account cleanup`() = runBlocking {
        for (origin in listOf(null, "b".repeat(64))) {
            val persistence = FakePersistence()
            val store = IPTVPlaylistStore(persistence)
            assertTrue(store.add(playlist, credentials))
            assertTrue(store.beginCleanup(IPTVPendingCleanup(playlist.id, playlist.transportUrl,
                IPTVCleanupOrigin.REMOVE, ownerDigest = origin)))
            val journal = persistence.cleanupJson
            val actor = actions().copy(installedAddons = { error("must not query another account") },
                removeAddon = { error("must not uninstall") }, revoke = { error("must not revoke") })
            val restarted = IPTVCleanupCoordinator(IPTVPlaylistStore(persistence), actor)
            assertFalse(restarted.resumeAll())
            assertFalse(restarted.resume(playlist.id))
            assertEquals(journal, persistence.cleanupJson)
            assertEquals(listOf(playlist), IPTVPlaylistStore(persistence).playlists())
            assertTrue(persistence.credentials.isNotEmpty())
        }
    }

    @Test
    fun `viewer replacement during a suspended lookup cannot remove a same URL add-on or revoke the slug`() = runBlocking {
        val persistence = FakePersistence()
        val store = IPTVPlaylistStore(persistence)
        assertTrue(store.add(playlist, credentials))
        assertTrue(store.beginCleanup(IPTVPendingCleanup(playlist.id, playlist.transportUrl,
            IPTVCleanupOrigin.REMOVE, ownerDigest = ownerDigest)))
        var current = true
        var calls = 0
        val actor = actions().copy(isCurrent = { current },
            installedAddons = { current = false; Result.success(listOf(addon)) },
            removeAddon = { calls++; Result.success(Unit) }, revoke = { calls++; true })
        assertFalse(IPTVCleanupCoordinator(store, actor).resume(playlist.id))
        val pending = (store.pendingCleanupState() as IPTVPendingCleanupRead.Available).cleanups.single()
        assertFalse(pending.addonRemoved)
        assertFalse(pending.workerRevoked)
        assertFalse(IPTVCleanupCoordinator(store, actor.copy(ownerDigest = "b".repeat(64),
            isCurrent = { true })).resumeAll())
        assertEquals(0, calls)
        assertTrue(IPTVCleanupCoordinator(store, actions()).resumeAll())
    }

    @Test
    fun `replacement journal at the same slug cannot inherit another owners stage`() = runBlocking {
        val store = IPTVPlaylistStore(FakePersistence())
        val old = IPTVPendingCleanup(playlist.id, playlist.transportUrl,
            IPTVCleanupOrigin.REMOVE, ownerDigest = ownerDigest)
        assertTrue(store.beginCleanup(old))
        val replacement = old.copy(ownerDigest = "b".repeat(64))
        val actor = actions().copy(installedAddons = {
            assertTrue(store.finishCleanup(playlist.id))
            assertTrue(store.beginCleanup(replacement))
            Result.success(emptyList())
        })
        assertFalse(IPTVCleanupCoordinator(store, actor).resume(playlist.id))
        assertFalse(store.whilePending(old) { error("stale row must never be acknowledged") })
        assertEquals(listOf(replacement), (store.pendingCleanupState() as IPTVPendingCleanupRead.Available).cleanups)
    }

    @Test
    fun `journal rejection prevents install and reports an unconfirmed failed revoke`() = runBlocking {
        val persistence = FakePersistence().apply { rejectCleanupWrites = true }
        var installCalls = 0
        var revokeCalls = 0
        val outcome = IPTVAddCoordinator(
            store = IPTVPlaylistStore(persistence),
            installAddon = {
                installCalls += 1
                Result.success(Unit)
            },
            cleanupActions = actions(
                revoke = {
                    revokeCalls += 1
                    false
                },
            ).copy(installedAddons = { Result.success(emptyList()) }),
        ).complete(registration, playlist, credentials)

        assertEquals(0, installCalls)
        assertEquals(1, revokeCalls)
        assertEquals(
            IPTVCleanupFailureState.UNCONFIRMED,
            (outcome as IPTVAddOutcome.Failed).cleanupState,
        )
        assertTrue(IPTVPlaylistStore(persistence).playlists().isEmpty())
    }

    @Test
    fun `journal rejection prevents install and reports a confirmed revoke truthfully`() = runBlocking {
        val persistence = FakePersistence().apply { rejectCleanupWrites = true }
        var installCalls = 0
        val outcome = IPTVAddCoordinator(
            store = IPTVPlaylistStore(persistence),
            installAddon = {
                installCalls += 1
                Result.success(Unit)
            },
            cleanupActions = actions(revoke = { true }).copy(installedAddons = { Result.success(emptyList()) }),
        ).complete(registration, playlist, credentials)

        assertEquals(0, installCalls)
        assertEquals(
            IPTVCleanupFailureState.NONE,
            (outcome as IPTVAddOutcome.Failed).cleanupState,
        )
    }

    @Test
    fun `cancellation after registration leaves durable rollback for restart`() = runBlocking {
        val persistence = FakePersistence()
        val store = IPTVPlaylistStore(persistence)
        val coordinator = IPTVAddCoordinator(
            store = store,
            installAddon = { throw CancellationException("left screen") },
            cleanupActions = actions(),
        )

        try {
            coordinator.complete(registration, playlist, credentials)
            throw AssertionError("Expected cancellation")
        } catch (_: CancellationException) {
            Unit
        }

        assertEquals(
            listOf(
                IPTVPendingCleanup(
                    slug = registration.slug,
                    transportUrl = registration.manifestUrl,
                    origin = IPTVCleanupOrigin.ADD_ROLLBACK,
                    ownerDigest = ownerDigest,
                ),
            ),
            (IPTVPlaylistStore(persistence).pendingCleanupState() as IPTVPendingCleanupRead.Available).cleanups,
        )
    }

    @Test
    fun `remove cleanup restart resumes after the last confirmed stage`() = runBlocking {
        val persistence = FakePersistence()
        val firstStore = IPTVPlaylistStore(persistence)
        assertTrue(firstStore.add(playlist, credentials))
        assertTrue(
            firstStore.beginCleanup(
                IPTVPendingCleanup(
                    slug = playlist.id,
                    transportUrl = playlist.transportUrl,
                    origin = IPTVCleanupOrigin.REMOVE,
                    ownerDigest = ownerDigest,
                ),
            ),
        )
        var removeFails = true
        var removeCalls = 0
        var revokeCalls = 0
        val first = IPTVCleanupCoordinator(
            firstStore,
            actions(
                removeAddon = {
                    removeCalls += 1
                    if (removeFails) Result.failure(IllegalStateException("engine busy")) else Result.success(Unit)
                },
                revoke = {
                    revokeCalls += 1
                    true
                },
            ),
        )

        assertFalse(first.resume(playlist.id))
        val staged =
            (IPTVPlaylistStore(persistence).pendingCleanupState() as IPTVPendingCleanupRead.Available).cleanups.single()
        assertTrue(staged.localRemoved)
        assertFalse(staged.addonRemoved)
        assertFalse(staged.workerRevoked)
        assertTrue(IPTVPlaylistStore(persistence).playlists().isEmpty())

        removeFails = false
        val restarted = IPTVCleanupCoordinator(
            IPTVPlaylistStore(persistence),
            actions(
                removeAddon = {
                    removeCalls += 1
                    Result.success(Unit)
                },
                revoke = {
                    revokeCalls += 1
                    true
                },
            ),
        )
        assertTrue(restarted.resume(playlist.id))
        assertEquals(2, removeCalls)
        assertEquals(1, revokeCalls)
        assertEquals(IPTVPendingCleanupRead.Absent, IPTVPlaylistStore(persistence).pendingCleanupState())
    }

    @Test
    fun `restart after failed revoke does not repeat confirmed local or addon removal`() = runBlocking {
        val persistence = FakePersistence()
        val store = IPTVPlaylistStore(persistence)
        assertTrue(store.add(playlist, credentials))
        assertTrue(
            store.beginCleanup(
                IPTVPendingCleanup(
                    slug = playlist.id,
                    transportUrl = playlist.transportUrl,
                    origin = IPTVCleanupOrigin.REMOVE,
                    ownerDigest = ownerDigest,
                ),
            ),
        )
        var removeCalls = 0
        var revokeCalls = 0
        val first = IPTVCleanupCoordinator(
            store,
            actions(
                removeAddon = {
                    removeCalls += 1
                    Result.success(Unit)
                },
                revoke = {
                    revokeCalls += 1
                    false
                },
            ),
        )

        assertFalse(first.resume(playlist.id))
        val staged =
            (IPTVPlaylistStore(persistence).pendingCleanupState() as IPTVPendingCleanupRead.Available).cleanups.single()
        assertTrue(staged.localRemoved)
        assertTrue(staged.addonRemoved)
        assertFalse(staged.workerRevoked)

        assertTrue(
            IPTVCleanupCoordinator(
                IPTVPlaylistStore(persistence),
                actions(
                    removeAddon = {
                        removeCalls += 1
                        Result.success(Unit)
                    },
                    revoke = {
                        revokeCalls += 1
                        true
                    },
                ).copy(installedAddons = { Result.success(emptyList()) }),
            ).resume(playlist.id),
        )
        assertEquals(1, removeCalls)
        assertEquals(2, revokeCalls)
    }

    @Test
    fun `committed add journal never rolls back after restart`() = runBlocking {
        val persistence = FakePersistence().apply { rejectCleanupDelete = true }
        var removeCalls = 0
        var revokeCalls = 0
        val outcome = IPTVAddCoordinator(
            store = IPTVPlaylistStore(persistence),
            installAddon = { Result.success(Unit) },
            cleanupActions = actions(
                removeAddon = {
                    removeCalls += 1
                    Result.success(Unit)
                },
                revoke = {
                    revokeCalls += 1
                    true
                },
            ),
        ).complete(registration, playlist, credentials)

        assertTrue((outcome as IPTVAddOutcome.Added).cleanupJournalPending)
        assertEquals(
            IPTVCleanupDisposition.COMMITTED,
            (IPTVPlaylistStore(persistence).pendingCleanupState() as IPTVPendingCleanupRead.Available)
                .cleanups
                .single()
                .disposition,
        )

        persistence.rejectCleanupDelete = false
        assertTrue(
            IPTVCleanupCoordinator(
                IPTVPlaylistStore(persistence),
                actions(
                    removeAddon = {
                        removeCalls += 1
                        Result.success(Unit)
                    },
                    revoke = {
                        revokeCalls += 1
                        true
                    },
                ),
            ).resume(registration.slug),
        )
        assertEquals(0, removeCalls)
        assertEquals(0, revokeCalls)
        assertEquals(listOf(playlist), IPTVPlaylistStore(persistence).playlists())
    }

    @Test
    fun `ambiguous committed write cannot erase durable rollback and fresh process replays it`() = runBlocking {
        val seed = FakePersistence()
        val seedStore = IPTVPlaylistStore(seed)
        assertTrue(seedStore.add(playlist, credentials))
        assertTrue(
            seedStore.beginCleanup(
                IPTVPendingCleanup(
                    slug = playlist.id,
                    transportUrl = playlist.transportUrl,
                    origin = IPTVCleanupOrigin.ADD_ROLLBACK,
                    ownerDigest = ownerDigest,
                ),
            ),
        )
        val prior = IPTVMetadataSnapshot(
            playlistsJson = seed.playlistsJson,
            removedJson = seed.removedJson,
            pendingCleanupJson = seed.cleanupJson,
        )
        var preferenceCache = prior
        var durableDisk = prior
        var writeCalls = 0
        val credentialDisk = seed.credentials.toMutableMap()
        val processBoundary = ConfirmedIPTVMetadata(
            readPersisted = { IPTVMetadataRead.Available(preferenceCache) },
            writePersisted = { next ->
                writeCalls += 1
                preferenceCache = next
                false
            },
        )
        val processStore = IPTVPlaylistStore(
            ConfirmedPersistence(processBoundary, credentialDisk),
        )

        assertFalse(processStore.markCleanupCommitted(playlist.id))
        assertTrue(preferenceCache.pendingCleanupJson.orEmpty().contains("\"disposition\":\"committed\""))
        assertEquals(prior, (processBoundary.read() as IPTVMetadataRead.Available).snapshot)

        var sameProcessAddonRemovals = 0
        var sameProcessRevokes = 0
        assertFalse(
            IPTVCleanupCoordinator(
                processStore,
                actions(
                    removeAddon = {
                        sameProcessAddonRemovals += 1
                        Result.success(Unit)
                    },
                    revoke = {
                        sameProcessRevokes += 1
                        true
                    },
                ),
            ).resume(playlist.id),
        )
        assertEquals(1, writeCalls)
        assertEquals(0, sameProcessAddonRemovals)
        assertEquals(0, sameProcessRevokes)
        assertEquals(prior, durableDisk)

        val freshBoundary = ConfirmedIPTVMetadata(
            readPersisted = { IPTVMetadataRead.Available(durableDisk) },
            writePersisted = { next ->
                durableDisk = next
                true
            },
        )
        val freshStore = IPTVPlaylistStore(
            ConfirmedPersistence(freshBoundary, credentialDisk),
        )
        assertEquals(
            IPTVCleanupDisposition.ROLLBACK,
            (freshStore.pendingCleanupState() as IPTVPendingCleanupRead.Available)
                .cleanups
                .single()
                .disposition,
        )

        var freshAddonRemovals = 0
        var freshRevokes = 0
        assertTrue(
            IPTVCleanupCoordinator(
                freshStore,
                actions(
                    removeAddon = {
                        freshAddonRemovals += 1
                        Result.success(Unit)
                    },
                    revoke = {
                        freshRevokes += 1
                        true
                    },
                ),
            ).resume(playlist.id),
        )
        assertEquals(1, freshAddonRemovals)
        assertEquals(1, freshRevokes)
        assertEquals(IPTVPendingCleanupRead.Absent, freshStore.pendingCleanupState())
        assertTrue(freshStore.playlists().isEmpty())
        assertTrue(credentialDisk.isEmpty())
    }

    @Test
    fun `corrupt journal blocks overwrite cleanup and add installation after restart`() = runBlocking {
        val persistence = FakePersistence().apply { cleanupJson = """[{"slug":"missing-fields"}]""" }
        val store = IPTVPlaylistStore(persistence)
        var installCalls = 0
        var revokeCalls = 0

        assertEquals(IPTVPendingCleanupRead.UnavailableOrCorrupt, store.pendingCleanupState())
        assertFalse(
            store.beginCleanup(
                IPTVPendingCleanup(
                    slug = "other",
                    transportUrl = "https://iptv.vortx.tv/c/other/manifest.json",
                    origin = IPTVCleanupOrigin.REMOVE,
                ),
            ),
        )
        val outcome = IPTVAddCoordinator(
            store = store,
            installAddon = {
                installCalls += 1
                Result.success(Unit)
            },
            cleanupActions = actions(
                revoke = {
                    revokeCalls += 1
                    true
                },
            ).copy(installedAddons = { Result.success(emptyList()) }),
        ).complete(registration, playlist, credentials)

        assertTrue(outcome is IPTVAddOutcome.Failed)
        assertEquals(0, installCalls)
        assertEquals(0, revokeCalls)
        assertEquals(IPTVCleanupFailureState.UNCONFIRMED, (outcome as IPTVAddOutcome.Failed).cleanupState)
        assertEquals("""[{"slug":"missing-fields"}]""", persistence.cleanupJson)
    }

    @Test
    fun `duplicate slug never installs or removes the prior valid playlist`() = runBlocking {
        val persistence = FakePersistence()
        val store = IPTVPlaylistStore(persistence)
        assertTrue(store.add(playlist, credentials))
        var installCalls = 0
        var revokeCalls = 0

        val outcome = IPTVAddCoordinator(
            store = store,
            installAddon = {
                installCalls += 1
                Result.success(Unit)
            },
            cleanupActions = actions(
                revoke = {
                    revokeCalls += 1
                    true
                },
            ),
        ).complete(
            registration,
            playlist.copy(name = "Replacement", createdAtMillis = 2_000L),
            IPTVCredentials(m3uUrl = "https://other.example/list.m3u"),
        )

        assertTrue(outcome is IPTVAddOutcome.Failed)
        assertEquals(0, installCalls)
        assertEquals(0, revokeCalls)
        assertEquals(listOf(playlist), IPTVPlaylistStore(persistence).playlists())
        assertEquals(credentials, IPTVPlaylistStore(persistence).credentials(playlist.id))
    }

    @Test
    fun `duplicate credential-only slug never installs revokes or overwrites the prior key`() = runBlocking {
        val priorCredential = """{"m3uURL":"https://prior.example/list.m3u"}"""
        val persistence = FakePersistence().apply {
            credentials[registration.slug] = priorCredential
        }
        var installCalls = 0
        var revokeCalls = 0

        val outcome = IPTVAddCoordinator(
            store = IPTVPlaylistStore(persistence),
            installAddon = {
                installCalls += 1
                Result.success(Unit)
            },
            cleanupActions = actions(
                revoke = {
                    revokeCalls += 1
                    true
                },
            ),
        ).complete(registration, playlist, credentials)

        assertTrue(outcome is IPTVAddOutcome.Failed)
        assertEquals(0, installCalls)
        assertEquals(0, revokeCalls)
        assertEquals(priorCredential, persistence.credentials[registration.slug])
        assertTrue(IPTVPlaylistStore(persistence).playlists().isEmpty())
    }

    @Test
    fun `metadata failure remains journaled and rollback converges after restart`() = runBlocking {
        val persistence = FakePersistence().apply { rejectMetadataWrites = true }
        var removeCalls = 0
        var revokeCalls = 0
        val firstStore = IPTVPlaylistStore(persistence)
        val outcome = IPTVAddCoordinator(
            store = firstStore,
            installAddon = { Result.success(Unit) },
            cleanupActions = actions(
                removeAddon = {
                    removeCalls += 1
                    Result.success(Unit)
                },
                revoke = {
                    revokeCalls += 1
                    true
                },
            ),
        ).complete(registration, playlist, credentials)

        assertEquals(
            IPTVCleanupFailureState.JOURNALED,
            (outcome as IPTVAddOutcome.Failed).cleanupState,
        )
        assertTrue(firstStore.playlists().isEmpty())
        assertTrue(firstStore.pendingCleanupState() is IPTVPendingCleanupRead.Available)

        persistence.rejectMetadataWrites = false
        assertTrue(
            IPTVCleanupCoordinator(
                IPTVPlaylistStore(persistence),
                actions(
                    removeAddon = {
                        removeCalls += 1
                        Result.success(Unit)
                    },
                    revoke = {
                        revokeCalls += 1
                        true
                    },
                ),
            ).resume(registration.slug),
        )
        assertEquals(1, removeCalls)
        assertEquals(1, revokeCalls)
        assertTrue(persistence.credentials.isEmpty())
        assertEquals(IPTVPendingCleanupRead.Absent, IPTVPlaylistStore(persistence).pendingCleanupState())
    }

    @Test
    fun mismatchedSavedRouteAndAliasesCannotStartRemoval() = runBlocking {
        for (variant in listOf(playlist.transportUrl + "#copy", playlist.transportUrl + "?a=1",
            playlist.transportUrl.replace(".tv/", ".tv:443/"), playlist.transportUrl.replace("slug1", "%73lug1"),
            playlist.transportUrl.replace("/c/", "/archive/%2e%2e/c/"),
            playlist.transportUrl.replace("slug1", "another"))) {
            val store = IPTVPlaylistStore(FakePersistence())
            assertTrue(store.add(playlist, credentials))
            val mismatch = variant.endsWith("/another/manifest.json")
            val entry = IPTVPendingCleanup(playlist.id, if (mismatch) variant else playlist.transportUrl,
                IPTVCleanupOrigin.REMOVE, ownerDigest = ownerDigest)
            assertTrue(store.beginCleanup(entry))
            val actor = actions(removeAddon = { error("unrelated installation") }, revoke = { error("another row still needs this feed") })
                .copy(installedAddons = { Result.success(listOf(addon, addon.copy(transportUrl = variant))) })
            assertFalse(IPTVCleanupCoordinator(store, actor).resume(playlist.id))
            assertEquals(listOf(playlist), store.playlists())
            assertEquals(listOf(entry), (store.pendingCleanupState() as IPTVPendingCleanupRead.Available).cleanups)
        }
    }

    @Test
    fun alreadyRemovedAddonRequiresCurrentAbsenceOnRetry() = runBlocking {
        for (restored in listOf("same", "alias", "ambiguous", "local", "unavailable", "unrelated")) {
            val store = IPTVPlaylistStore(FakePersistence())
            val entry = IPTVPendingCleanup(playlist.id, playlist.transportUrl, IPTVCleanupOrigin.REMOVE,
                localRemoved = true, addonRemoved = true, ownerDigest = ownerDigest)
            assertTrue(store.beginCleanup(entry))
            if (restored == "local") assertTrue(store.add(playlist, credentials))
            var revokes = 0
            val actor = actions(removeAddon = { error("never uninstall twice") }, revoke = { revokes++; true }).copy(
                installedAddons = {
                    when (restored) {
                        "same" -> Result.success(listOf(addon))
                        "alias" -> Result.success(listOf(addon.copy(transportUrl = playlist.transportUrl + "#copy")))
                        "ambiguous" -> Result.success(listOf(addon.copy(
                            transportUrl = playlist.transportUrl.replace("/c/", "/archive/%2e%2e/c/"))))
                        "local" -> Result.success(emptyList())
                        "unavailable" -> Result.failure(IllegalStateException("no current inventory"))
                        else -> Result.success(listOf(addon.copy(transportUrl = playlist.transportUrl.replace("slug1", "other"))))
                    }
                },
            )
            val allowed = restored == "unrelated"
            assertEquals(restored, allowed, IPTVCleanupCoordinator(store, actor).resume(playlist.id))
            assertEquals(if (allowed) 1 else 0, revokes)
            if (!allowed) assertEquals(listOf(entry), (store.pendingCleanupState() as IPTVPendingCleanupRead.Available).cleanups)
        }
    }

    @Test
    fun aReinstallDuringNativeRemovalCannotLoseItsPlaylist() = runBlocking {
        for (local in listOf(false, true)) {
            val store = IPTVPlaylistStore(FakePersistence())
            assertTrue(store.add(playlist, credentials))
            assertTrue(store.beginCleanup(IPTVPendingCleanup(playlist.id, playlist.transportUrl,
                IPTVCleanupOrigin.REMOVE, ownerDigest = ownerDigest)))
            var nativeRows = listOf(addon)
            var revokes = 0
            val actor = actions(removeAddon = {
                if (local) {
                    assertTrue(store.add(playlist, credentials))
                    nativeRows = emptyList()
                } else {
                    nativeRows = listOf(addon.copy(transportUrl = playlist.transportUrl + "?other"))
                }
                Result.success(Unit)
            }, revoke = { revokes++; true }).copy(installedAddons = { Result.success(nativeRows) })
            assertFalse(IPTVCleanupCoordinator(store, actor).resume(playlist.id))
            assertEquals(0, revokes)
            if (local) assertEquals(listOf(playlist), store.playlists())
            val saved = (store.pendingCleanupState() as IPTVPendingCleanupRead.Available).cleanups.single()
            assertTrue(saved.addonRemoved)
            assertFalse(saved.workerRevoked)
        }
    }

    @Test
    fun failedJournalCannotRevokeAnExistingInstallation() = runBlocking {
        for (case in listOf("exact", "alias", "unavailable", "restored")) {
            val store = IPTVPlaylistStore(FakePersistence().apply { rejectCleanupWrites = true })
            var revokes = 0
            val actor = actions(revoke = { revokes++; true }).copy(installedAddons = {
                when (case) {
                    "exact" -> Result.success(listOf(addon))
                    "alias" -> Result.success(listOf(addon.copy(transportUrl = playlist.transportUrl + "#copy")))
                    "unavailable" -> Result.failure(IllegalStateException("no current inventory"))
                    else -> {
                        assertTrue(store.add(playlist, credentials))
                        Result.success(emptyList())
                    }
                }
            })
            val outcome = IPTVAddCoordinator(store, { error("no journal") }, actor).complete(registration, playlist, credentials)
            assertEquals(case, 0, revokes)
            assertEquals(IPTVCleanupFailureState.UNCONFIRMED, (outcome as IPTVAddOutcome.Failed).cleanupState)
        }
    }

    @Test fun failedInstallKeepsCleanupSemanticsAndNeverEchoesTheManifest() = runBlocking {
        val store = IPTVPlaylistStore(FakePersistence())
        var revoked: String? = null
        val outcome = IPTVAddCoordinator(
            store = store,
            installAddon = { url -> Result.failure(IllegalArgumentException("Could not load $url")) },
            cleanupActions = actions(revoke = { revoked = it; true }).copy(installedAddons = { Result.success(emptyList()) }),
        ).complete(registration, playlist, credentials) as IPTVAddOutcome.Failed
        assertEquals(registration.slug, revoked)
        assertEquals(IPTVCleanupFailureState.NONE, outcome.cleanupState)
        assertFalse(outcome.message.contains(registration.slug))
    }

    @Test fun presentationKeysFollowTheExactInstallationWithoutRevealingTheLink() {
        val marker = "Hosted_Feed-42"
        val link = "https://iptv.vortx.tv/c/$marker/manifest.json"
        val first = addon.copy(transportUrl = link)
        assertFalse(first.presentationKey.contains(marker))
        assertEquals(first.presentationKey, first.copy(name = "Another name").presentationKey)
        assertFalse(first.presentationKey == first.copy(transportUrl = link.replace(marker, "Hosted_Feed-43")).presentationKey)
        assertEquals(link, first.transportUrl)
    }

    @Test fun diagnosticStringsDoNotExposePlaylistManagementOrLoginDetails() {
        val marker = "SyntheticFeed_42"
        val url = "https://iptv.vortx.tv/c/$marker/manifest.json"
        val pending = IPTVPendingCleanup(marker, url, IPTVCleanupOrigin.REMOVE, ownerDigest = ownerDigest)
        val error = IPTVConverterClient.mapRegisterResult(503, null, null, url).exceptionOrNull()!!
        assertFalse(error.message.orEmpty().contains(marker))
        val entries = listOf(playlist.copy(id = marker, transportUrl = url), IPTVRegistration(marker, url),
            credentials.copy(xtreamPass = marker), pending, IPTVCredentialRead.Present(marker),
            IPTVMetadataSnapshot(url, marker, marker), IPTVHttp.Response(503, url),
            addon.copy(transportUrl = url, rawDescriptorJson = url), error)
        entries.forEach { assertFalse(it.javaClass.simpleName, it.toString().contains(marker)) }
        assertEquals(url, pending.transportUrl)
        assertEquals(marker, pending.slug)
    }

    @Test fun cancellingDuringTheConverterReplyJournalsOnlyTheOriginalOwner() = runBlocking {
        for (switchAccount in listOf(false, true)) {
            val persistence = FakePersistence()
            var original = true
            var installs = 0
            var revokes = 0
            val coordinator = IPTVAddCoordinator(
                IPTVPlaylistStore(persistence),
                { installs++; Result.success(Unit) },
                actions(revoke = { revokes++; true }).copy(isCurrent = { original }),
            )
            val sent = CompletableDeferred<Unit>()
            val returned = CompletableDeferred<Unit>()
            val submission = IPTVSubmission(IPTVKind.M3U, "", "https://provider.example/source", "", "", "", "")
            val request = async {
                submission.add(coordinator) { _, _ ->
                    // Model a completed POST waiting to return from the converter's IO dispatcher.
                    withContext(Dispatchers.IO) {
                        sent.complete(Unit)
                        returned.await()
                        Result.success(registration)
                    }
                }
            }
            sent.await()
            if (switchAccount) original = false
            request.cancel()
            returned.complete(Unit)
            request.join()
            assertTrue(request.isCancelled)
            assertEquals(0, installs)
            assertEquals(0, revokes)
            val rebooted = IPTVPlaylistStore(persistence)
            assertTrue(rebooted.playlists().isEmpty())
            assertTrue(persistence.credentials.isEmpty())
            val pending = rebooted.pendingCleanupState() as IPTVPendingCleanupRead.Available
            assertEquals(listOf(IPTVPendingCleanup(registration.slug, registration.manifestUrl,
                IPTVCleanupOrigin.ADD_ROLLBACK, ownerDigest = ownerDigest)), pending.cleanups)
        }
    }

    @Test fun cancellationBeforeDispatchSendsNothingAndDuringInstallCannotCommit() = runBlocking {
        for (beforeDispatch in listOf(true, false)) {
            val persistence = FakePersistence()
            var requests = 0
            val request = async {
                val caller = this
                val coordinator = IPTVAddCoordinator(IPTVPlaylistStore(persistence), {
                    caller.cancel()
                    Result.success(Unit)
                }, actions())
                if (beforeDispatch) caller.cancel()
                IPTVSubmission(IPTVKind.M3U, "", "https://provider.example/source", "", "", "", "")
                    .add(coordinator) { _, _ -> requests++; Result.success(registration) }
            }
            request.join()
            assertTrue(request.isCancelled)
            assertEquals(if (beforeDispatch) 0 else 1, requests)
            val rebooted = IPTVPlaylistStore(persistence)
            assertTrue(rebooted.playlists().isEmpty())
            assertTrue(persistence.credentials.isEmpty())
            assertEquals(!beforeDispatch, rebooted.pendingCleanupState() is IPTVPendingCleanupRead.Available)
        }
    }

    @Test fun suspendedRegistrationCommitsOnlyTheOriginalSourceAndPassword() = runBlocking {
        val store = IPTVPlaylistStore(FakePersistence())
        val coordinator = IPTVAddCoordinator(store, { Result.success(Unit) }, actions())
        var password = " first value "
        val submitted = IPTVSubmission(
            IPTVKind.XTREAM, " Main channels ", "ignored", " https://provider.example ", " viewer ",
            password, " https://provider.example/guide ",
        )
        val sent = IPTVCredentials(xtreamHost = "https://provider.example", xtreamUser = "viewer",
            xtreamPass = password, xmltvUrl = "https://provider.example/guide")
        val response = CompletableDeferred<IPTVRegistration>()
        val adding = async(start = CoroutineStart.UNDISPATCHED) {
            submitted.add(coordinator) { source, name ->
                assertEquals(sent, source)
                assertEquals("Main channels", name)
                Result.success(response.await())
            }
        }
        assertFalse(adding.isCompleted)
        password = "replacement"
        response.complete(registration)
        assertTrue(adding.await() is IPTVAddOutcome.Added)
        assertEquals(sent, store.credentials(registration.slug))
        assertFalse(store.credentials(registration.slug)?.xtreamPass == password)
        assertEquals("Main channels", store.playlists().single().name)
    }

    @Test fun m3uSubmissionOmitsInactiveLoginFieldsAndBlankGuide() = runBlocking {
        val store = IPTVPlaylistStore(FakePersistence())
        val coordinator = IPTVAddCoordinator(store, { Result.success(Unit) }, actions())
        val submitted = IPTVSubmission(IPTVKind.M3U, " ", " https://provider.example/list.m3u ",
            "unselected", "unselected", "unselected", " ")
        val result = submitted.add(coordinator) { source, name ->
            assertEquals(credentials, source)
            assertEquals(null, name)
            Result.success(registration)
        }
        assertTrue(result is IPTVAddOutcome.Added)
        assertEquals(credentials, store.credentials(registration.slug))
        assertEquals("M3U playlist", store.playlists().single().name)
    }

    private fun inventoryRepo(load: suspend () -> Result<List<InstalledAddon>>) =
        object : CatalogRepository by PreviewCatalogRepository(0) {
            override suspend fun installedAddons() = load()
        }

    @Test fun eachMainSeesOnlyExactInstalledLinksOnTheSameDevice() = runBlocking {
        val alice = playlist.copy(name = "Alice channels")
        val bob = playlist.copy(id = "slug2", name = "Bob channels",
            transportUrl = "https://iptv.vortx.tv/c/slug2/manifest.json")
        val local = listOf(alice, bob, alice.copy(id = "mismatch", transportUrl = bob.transportUrl))
        var account = ownerDigest
        val second = "b".repeat(64)
        val mainA = AddonViewer(true, inventoryRepo { Result.success(listOf(addon)) }, Any(), ownerDigest) { account == ownerDigest }
        val installedB = addon.copy(transportUrl = bob.transportUrl)
        val mainB = AddonViewer(true, inventoryRepo {
            Result.success(listOf(installedB, addon.copy(transportUrl = alice.transportUrl + "?variant=2")))
        }, Any(), second) { account == second }
        assertEquals(listOf(alice), mainA.readMainPlaylists { local })
        account = second
        assertTrue(mainA.readMainPlaylists { error("old viewer cannot read the store") }.isEmpty())
        assertEquals(listOf(bob), mainB.readMainPlaylists { local })
        account = ownerDigest
        assertEquals(listOf(alice), mainA.readMainPlaylists { local })
    }

    @Test fun aPendingInventoryCannotPublishAfterMainChanges() = runBlocking {
        var current = true
        var reads = 0
        val inventory = CompletableDeferred<List<InstalledAddon>>()
        val main = AddonViewer(true, inventoryRepo { Result.success(inventory.await()) }, Any(), ownerDigest) { current }
        val load = async(start = CoroutineStart.UNDISPATCHED) {
            main.readMainPlaylists { reads++; listOf(playlist) }
        }
        assertFalse(load.isCompleted)
        assertEquals(0, reads)
        current = false
        inventory.complete(listOf(addon))
        assertTrue(load.await().isEmpty())
        assertEquals(0, reads)
    }

    @Test fun missingOrAmbiguousInventoryNeverFallsBackToAllDeviceRows() = runBlocking {
        suspend fun visible(load: suspend () -> Result<List<InstalledAddon>>) =
            AddonViewer(true, inventoryRepo(load), Any(), ownerDigest) { true }.readMainPlaylists { listOf(playlist) }
        assertTrue(visible { Result.failure(IllegalStateException("unavailable")) }.isEmpty())
        assertTrue(visible { error("viewer replaced") }.isEmpty())
        assertTrue(visible { Result.success(emptyList()) }.isEmpty())
        assertTrue(visible { Result.success(listOf(addon, addon)) }.isEmpty())
        assertTrue(visible { Result.success(listOf(addon.copy(isProtected = true))) }.isEmpty())
    }

    @Test fun onlyCurrentMainMayReadPlaylistNamesEvenWhenTheRouteIsRetained() = runBlocking {
        val repo = inventoryRepo { Result.success(listOf(addon)) }
        var current = true
        val main = AddonViewer(true, repo, Any(), ownerDigest) { current }
        val secondary = AddonViewer(true, repo, Any()) { true }
        val readOnly = AddonViewer(false, repo, Any(), ownerDigest) { true }
        var reads = 0
        suspend fun visible(viewer: AddonViewer?) = viewer.readMainPlaylists { reads++; listOf(playlist) }
        assertEquals(listOf(playlist), visible(main))
        assertTrue(visible(secondary).isEmpty())
        assertTrue(visible(readOnly).isEmpty())
        assertTrue(visible(null).isEmpty())
        assertEquals(1, reads)
        assertTrue(main.readMainPlaylists { current = false; listOf(playlist) }.isEmpty())
        assertTrue(visible(main).isEmpty())
        assertEquals(1, reads)
    }

    private fun actions(
        removeAddon: suspend (InstalledAddon) -> Result<Unit> = { Result.success(Unit) },
        revoke: suspend (String) -> Boolean = { true },
    ): IPTVCleanupActions {
        var inventory = listOf(addon)
        return IPTVCleanupActions(
            ownerDigest = ownerDigest,
            isCurrent = { true },
            installedAddons = { Result.success(inventory) },
            removeAddon = { row -> removeAddon(row).onSuccess { inventory = emptyList() } },
            revoke = revoke,
        )
    }

    private class FakePersistence : IPTVPersistence {
        var playlistsJson: String? = null
        var removedJson: String? = null
        var cleanupJson: String? = null
        val credentials = mutableMapOf<String, String>()
        var rejectCleanupWrites = false
        var rejectCleanupDelete = false
        var rejectMetadataWrites = false

        override fun readMetadata(): IPTVMetadataRead =
            IPTVMetadataRead.Available(
                IPTVMetadataSnapshot(
                    playlistsJson = playlistsJson,
                    removedJson = removedJson,
                    pendingCleanupJson = cleanupJson,
                ),
            )

        override fun writeMetadata(playlistsJson: String, removedJson: String): Boolean {
            if (rejectMetadataWrites) return false
            this.playlistsJson = playlistsJson
            this.removedJson = removedJson
            return true
        }

        override fun readCredential(slug: String): IPTVCredentialRead =
            credentials[slug]?.let { IPTVCredentialRead.Present(it) } ?: IPTVCredentialRead.Absent

        override fun writeCredential(slug: String, json: String?): Boolean {
            if (json == null) credentials.remove(slug) else credentials[slug] = json
            return true
        }

        override fun writeCredentialIfConfirmedAbsent(
            slug: String,
            json: String,
        ): ConditionalCredentialWrite {
            if (credentials.containsKey(slug)) return ConditionalCredentialWrite.ALREADY_PRESENT
            credentials[slug] = json
            return ConditionalCredentialWrite.WRITTEN
        }

        override fun writePendingCleanupJson(json: String?): Boolean {
            if (rejectCleanupWrites || (rejectCleanupDelete && json == null)) return false
            cleanupJson = json
            return true
        }
    }

    private class ConfirmedPersistence(
        private val metadata: ConfirmedIPTVMetadata,
        private val credentials: MutableMap<String, String>,
    ) : IPTVPersistence {
        private fun snapshot(): IPTVMetadataSnapshot? =
            (metadata.read() as? IPTVMetadataRead.Available)?.snapshot

        override fun readMetadata(): IPTVMetadataRead = metadata.read()

        override fun writeMetadata(playlistsJson: String, removedJson: String): Boolean {
            val current = snapshot() ?: return false
            return metadata.publish(
                current.copy(
                    playlistsJson = playlistsJson,
                    removedJson = removedJson,
                ),
            )
        }

        override fun readCredential(slug: String): IPTVCredentialRead =
            credentials[slug]?.let(IPTVCredentialRead::Present) ?: IPTVCredentialRead.Absent

        override fun writeCredential(slug: String, json: String?): Boolean {
            if (json == null) credentials.remove(slug) else credentials[slug] = json
            return true
        }

        override fun writeCredentialIfConfirmedAbsent(
            slug: String,
            json: String,
        ): ConditionalCredentialWrite {
            if (credentials.containsKey(slug)) return ConditionalCredentialWrite.ALREADY_PRESENT
            credentials[slug] = json
            return ConditionalCredentialWrite.WRITTEN
        }

        override fun writePendingCleanupJson(json: String?): Boolean {
            val current = snapshot() ?: return false
            return metadata.publish(current.copy(pendingCleanupJson = json))
        }
    }
}
