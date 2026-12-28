package com.vortx.android.ui.episodes

import com.vortx.android.data.AddonManagementSnapshot
import com.vortx.android.model.*
import com.vortx.android.profile.UserProfile
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class EpisodeOrderSessionTest {
    @get:Rule val root = TemporaryFolder()
    private val detail = orderDetail()
    private val proof = requireNotNull(detail.numbering)
    private val addon = InstalledAddon(source, "Guide", providesMeta = true,
        rawDescriptorJson = JSONObject().put("transportUrl", source)
            .put("manifest", JSONObject("""{"resources":["meta"],"types":["series"]}""")).toString())
    private val owner = UserProfile("owner", "Owner", "a", isOwner = true)
    private val viewer = UserProfile("guest", "Guest", "b")
    private var current = true
    private var published = true
    private var fresh: MetaDetail? = detail
    private fun store() = EpisodeOrderStore(root.root, "account-one", "viewer-one", proof)
    private suspend fun open(rows: List<InstalledAddon> = listOf(addon), read: suspend () -> MetaDetail? = { fresh }) =
        EpisodeOrderSession.open(detail, store(), AddonManagementSnapshot(rows, Any(), Any()) { action ->
            if (published) action()
            published
        }, { current }, read)

    @Test fun onlyOneUnrestrictedConfirmedViewerAndOneParentCanReview() {
        fun allowed(active: UserProfile, profiles: List<UserProfile> = listOf(owner, active),
                    private: Boolean = false, restricted: Boolean = false, pending: Boolean = false) =
            orderViewerAllowed(profiles, active.id, private, restricted, pending)
        assertTrue(allowed(viewer))
        assertTrue(allowed(owner, listOf(owner)))
        assertFalse(allowed(viewer, private = true))
        assertFalse(allowed(viewer, restricted = true))
        assertFalse(allowed(viewer, pending = true))
        assertFalse(allowed(viewer.copy(isKids = true)))
        assertFalse(allowed(viewer.copy(pin = "set")))
        assertFalse(allowed(viewer, listOf(viewer)))
        assertFalse(allowed(viewer, listOf(owner, viewer, viewer)))
        assertFalse(allowed(viewer, listOf(owner, viewer, owner.copy(id = "other"))))
    }

    @Test fun missingDisabledOrAmbiguousInstallationAndChangedCacheHaveNoAccess() = runBlocking {
        assertNull(open(emptyList()))
        assertNull(open(listOf(addon, addon)))
        assertNull(open(listOf(addon.copy(isDisabled = true))))
        assertNull(open(listOf(addon.copy(providesMeta = false))))
        assertNull(open(listOf(addon.copy(transportUrl = "https://guide.invalid/replaced/manifest.json"))))
        assertNull(open(listOf(addon.copy(rawDescriptorJson = addon.rawDescriptorJson.replace("series", "movie")))))
        assertNull(open(listOf(addon.copy(rawDescriptorJson = "invalid"))))
        val protected = open(listOf(addon.copy(name = source)))!!
        assertFalse(protected.label.contains("configured"))
        assertFalse(protected.label.contains("guide.invalid"))
        assertTrue(open()!!.label.contains("Guide"))
        fresh = null
        assertNull(open())
        fresh = orderDetail(base = "https://other.invalid/manifest.json")
        assertNull(open())
    }

    @Test fun delayedAdmissionAndProviderRetirementCannotSaveOrJump() = runBlocking {
        val session = open()!!
        val review = EpisodeOrderReview(proof, AlternateOrder.DVD, session.initial)
        val next = review.add(listOf(0, 1), listOf(0))!!
        assertTrue(session.save(review, next))
        val saved = EpisodeOrderReview(proof, AlternateOrder.DVD, next)
        val link = saved.links.single()
        assertSame(detail.videos[1], session.locate(saved, link, 1))
        assertNull(session.locate(saved, link, 2))
        assertNull(session.locate(saved, link.copy(), 1))
        fresh = orderDetail(orderMeta().apply {
            getJSONArray("episodeOrders").getJSONObject(0).getJSONArray("videos").getJSONObject(0).put("id", "replaced")
        })
        assertNull(session.locate(saved, link, 1))
        assertFalse(session.save(saved, saved.reset()))
        fresh = detail
        published = false
        assertNull(session.locate(saved, link, 1))
        assertFalse(session.save(saved, saved.reset()))
        assertEquals(next, store().read())
        assertNull(open())
    }

    @Test fun delayedReadCannotHandOffAfterOwnerChangeAndOldScreenCannotUndoAnotherEditor() = runBlocking {
        var retire = false
        val session = open(read = { if (retire) current = false; detail })!!
        val review = EpisodeOrderReview(proof, AlternateOrder.DVD, session.initial)
        val next = review.add(listOf(0), listOf(1))!!
        retire = true
        assertFalse(session.save(review, next))
        assertEquals(OrderBook(), store().read())
        current = true
        retire = false
        assertFalse(session.save(review, next))
        val reopened = open()!!
        assertTrue(reopened.save(review, next))
        val saved = EpisodeOrderReview(proof, AlternateOrder.DVD, next)
        assertTrue(store().save(next, OrderBook()) { true })
        assertNull(reopened.locate(saved, saved.links.single(), 0))
        assertFalse(reopened.save(saved, saved.reset()))
    }

    @Test fun aRevokedProviderAndReplacedEvidenceCannotReviveAnOldConfirmation() = runBlocking {
        val session = open()!!
        val review = EpisodeOrderReview(proof, AlternateOrder.DVD, session.initial)
        val next = review.add(listOf(0), listOf(1))!!
        published = false
        assertFalse(session.save(review, next))
        published = true
        assertFalse(session.save(review, next))
        val reopened = open()!!
        fresh = null
        assertFalse(reopened.save(review, next))
        fresh = detail
        assertFalse(reopened.save(review, next))
        assertEquals(OrderBook(), store().read())
    }

    @Test fun changingTheDestinationOfAnExistingLinkNeedsExplicitRemoval() = runBlocking {
        val session = open()!!
        val review = EpisodeOrderReview(proof, AlternateOrder.DVD, session.initial)
        val next = review.add(listOf(0), listOf(1))!!
        assertTrue(session.save(review, next))
        val saved = EpisodeOrderReview(proof, AlternateOrder.DVD, next)
        val other = review.add(listOf(0), listOf(2))!!
        assertFalse(session.save(saved, other))
        assertEquals(next, store().read())
    }

    @Test fun metadataReplacedDuringSaveIsCheckedAtPublication() = runBlocking {
        var reads = 0
        val session = open(read = { if (++reads <= 2) detail else null })!!
        val review = EpisodeOrderReview(proof, AlternateOrder.DVD, session.initial)
        assertFalse(session.save(review, review.add(listOf(0), listOf(2))!!))
        assertEquals(OrderBook(), store().read())
        assertTrue(root.root.walk().none { it.isFile })
    }
}
