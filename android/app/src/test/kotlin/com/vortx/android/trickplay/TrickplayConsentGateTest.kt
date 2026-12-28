package com.vortx.android.trickplay

import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.sources.TrackViewer
import com.vortx.android.sync.RevisionContext
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.URI
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class TrickplayConsentGateTest {

    @Test
    fun `opt out after admission before post revokes permit and disconnects active request`() {
        val gate = TrickplayConsentGate()
        val request = CommunityTrickplayRequestControl()
        val connection = RecordingConnection()
        val admission = gate.admit()

        request.register(connection)
        assertTrue(gate.permits(admission))
        assertTrue(request.isActive())

        gate.revoke()
        request.cancel()

        assertFalse(gate.permits(admission))
        assertFalse(request.isActive())
        assertTrue(connection.disconnected)
    }

    @Test
    fun `local seeking survives all read and upload combinations`() {
        for (read in listOf(false, true)) for (upload in listOf(false, true)) {
            val access = TrickplayPermissions({ true }, { read }, { upload })
            assertTrue(access.local())
            assertTrue(read == access.canRead())
            assertTrue(upload == access.canUpload())
            assertTrue((read || upload) == access.canResolve())
        }
    }

    @Test
    fun `withdrawal is per purpose and a later opt in does not revive work from this playback`() {
        var read = true
        var share = false
        var active = true
        fun mount() = TrickplayPermissions({ active }, { read }, { share })
        val mounted = mount()
        share = true
        assertFalse(mounted.canUpload())
        val optedIn = mount()
        val download = CommunityTrickplayRequestControl(optedIn::canRead)
        val upload = CommunityTrickplayRequestControl(optedIn::canUpload)
        assertTrue(upload.isActive())
        read = false
        assertFalse(download.isActive())
        read = true
        assertFalse(download.isActive())
        assertTrue(upload.isActive())
        val another = mount()
        share = false
        assertFalse(upload.isActive())
        assertFalse(another.canUpload())
        assertTrue(another.canRead())
        share = true
        assertFalse(upload.isActive())
        val fresh = mount()
        assertTrue(fresh.canUpload())
        active = false
        assertFalse(fresh.canRead())
        assertFalse(fresh.canUpload())
        assertFalse(fresh.local())
        val lateConnection = RecordingConnection()
        CommunityTrickplayRequestControl(fresh::canRead).register(lateConnection)
        assertTrue(lateConnection.disconnected)
    }

    @Test
    fun `stop writing when permission expires during a body or before its completion`() {
        val body = ByteArray(100_000) { 23 }
        val denied = ByteArrayOutputStream()
        assertFalse(writeTrickplayBody(denied, body) { false })
        assertTrue(denied.size() == 0)
        val partial = ByteArrayOutputStream()
        assertFalse(writeTrickplayBody(partial, body) { partial.size() == 0 })
        assertTrue(partial.size() in 1 until body.size)
        val finalChunk = ByteArrayOutputStream()
        assertFalse(writeTrickplayBody(finalChunk, byteArrayOf(7)) { finalChunk.size() == 0 })
        val complete = ByteArrayOutputStream()
        assertTrue(writeTrickplayBody(complete, body) { true })
        assertTrue(complete.toByteArray().contentEquals(body))
    }

    @Test
    fun sameEpochAccessChangeBlocksStoredGrantAndQueuedFinalWithoutDisablingReads() {
        val owner = PlaybackOwnerToken()
        val viewer = TrackViewer(owner, Any(), "adult", "scope", "synthetic")
        for (replacement in listOf(null, viewer.copy(access = Any()))) {
            var current: TrackViewer? = viewer
            val sharing = PreviewSharing(RevisionContext(), viewer) { current }
            assertFalse(sharing.enabled())
            sharing.setEnabled(true)
            val access = TrickplayPermissions({ owner.isActive }, { true }, sharing::enabled)
            assertTrue(access.canUpload())
            val queue = TrickplayUploadCoordinator()
            val first = requireNotNull(queue.request("item", TrickplayUploadCoordinator.Kind.PROGRESSIVE, 1, 2, 0, true, true))
            val pending = queue.request("item", TrickplayUploadCoordinator.Kind.FINAL, 2, 3, 0, true, true)
            assertTrue(pending is TrickplayUploadCoordinator.Admission.Deferred)
            val upload = CommunityTrickplayRequestControl(access::canUpload)
            assertTrue(upload.isActive())

            current = replacement
            assertTrue(owner.isActive)
            val next = queue.complete(first.claim, TrickplayUploadCoordinator.Outcome.FAILED).nextClaim
            assertTrue(next?.kind == TrickplayUploadCoordinator.Kind.FINAL)
            val sink = ByteArrayOutputStream()
            assertFalse(writeTrickplayBody(sink, byteArrayOf(7), access::canUpload))
            assertTrue(sink.size() == 0)
            assertFalse(upload.isActive())
            assertFalse(sharing.enabled())
            assertTrue(access.canRead())
            assertTrue(access.local())

            current = viewer
            assertTrue(sharing.enabled())
            assertFalse(access.canUpload())
        }
    }

    private class RecordingConnection : HttpURLConnection(URI("https://example.invalid").toURL()) {
        var disconnected = false

        override fun disconnect() {
            disconnected = true
        }

        override fun usingProxy(): Boolean = false

        override fun connect() = Unit
    }
}
