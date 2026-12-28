package com.vortx.android.security

import com.vortx.android.mediaserver.MediaServerRepository
import com.vortx.android.profile.ProfileStore
import com.vortx.android.usenet.UsenetReleaseMemory
import java.io.File
import javax.xml.parsers.DocumentBuilderFactory
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.w3c.dom.Element

class CredentialBackupRulesTest {

    @Test
    fun everyCredentialFileIsExcludedFromLegacyBackup() {
        val excluded = excludes(readXml("backup_rules.xml"), parentTag = "full-backup-content")

        assertEquals(expectedExcludedFiles, excluded.filter { it.startsWith("vortx_") }.toSet())
    }

    @Test
    fun everyCredentialFileIsExcludedFromCloudBackupAndDeviceTransfer() {
        val xml = readXml("data_extraction_rules.xml")

        assertEquals(expectedExcludedFiles, excludes(xml, parentTag = "cloud-backup"))
        assertEquals(expectedExcludedFiles, excludes(xml, parentTag = "device-transfer"))
    }

    /**
     * The usenet release memory is this device's own: its marks were found on this device's providers and belong
     * to the owner signed in here, and the engine forget it owes is a debt of this device's engine. A copy restored
     * on another device could pay, or bring back, a debt that is not its own, so the file rides in no backup and
     * no transfer. The rules name the file the store opens.
     */
    @Test
    fun theDeviceLocalPlaybackMemoryFileRidesInNoBackupAndNoTransfer() {
        val file = UsenetReleaseMemory.PREFERENCES_FILE + ".xml"
        val xml = readXml("data_extraction_rules.xml")

        assertTrue(file in excludes(readXml("backup_rules.xml"), parentTag = "full-backup-content"))
        assertTrue(file in excludes(xml, parentTag = "cloud-backup"))
        assertTrue(file in excludes(xml, parentTag = "device-transfer"))
    }

    /**
     * The last played source, the saved subtitle timings and the per-series subtitle choices share the settings
     * file with the settings a restore is meant to bring back, and a rule can only exclude a whole file. Each of
     * them names the owner that saved it, so a restored copy is read by that owner alone. The settings file is
     * not excluded.
     */
    @Test
    fun theSettingsFileStillRidesInBackup() {
        val settings = ProfileStore.PREFS_FILE + ".xml"
        val xml = readXml("data_extraction_rules.xml")

        assertFalse(settings in excludes(readXml("backup_rules.xml"), parentTag = "full-backup-content"))
        assertFalse(settings in excludes(xml, parentTag = "cloud-backup"))
        assertFalse(settings in excludes(xml, parentTag = "device-transfer"))
    }

    @Test
    fun theViewerTorrentPriorityNeverTravelsInAnOsBackupOrTransfer() {
        val file = com.vortx.android.debrid.TorrentCacheOrder.PREFS_FILE + ".xml"
        val xml = readXml("data_extraction_rules.xml")
        assertTrue(file in excludes(readXml("backup_rules.xml"), parentTag = "full-backup-content"))
        assertTrue(file in excludes(xml, parentTag = "cloud-backup"))
        assertTrue(file in excludes(xml, parentTag = "device-transfer"))
    }

    @Test
    fun localAddonRouteRulesNeverTravelInOsBackupOrTransfer() {
        val directory = com.vortx.android.usenet.AddonUsenetStore.DIRECTORY
        val xml = readXml("data_extraction_rules.xml")
        assertTrue(directory in excludes(readXml("backup_rules.xml"), "full-backup-content", "file"))
        assertTrue(directory in excludes(xml, "cloud-backup", "file"))
        assertTrue(directory in excludes(xml, "device-transfer", "file"))
    }

    private fun readXml(name: String): Element {
        val candidates = listOf(
            File("src/main/res/xml/$name"),
            File("app/src/main/res/xml/$name"),
            File("android/app/src/main/res/xml/$name"),
        )
        val file = candidates.firstOrNull(File::isFile)
            ?: error("Could not locate $name from ${File(".").absolutePath}")
        return DocumentBuilderFactory.newInstance().newDocumentBuilder().parse(file).documentElement
    }

    private fun excludes(root: Element, parentTag: String, domain: String = "sharedpref"): Set<String> {
        val parents =
            if (root.tagName == parentTag) listOf(root) else {
                val nodes = root.getElementsByTagName(parentTag)
                (0 until nodes.length).mapNotNull { nodes.item(it) as? Element }
            }
        return parents.flatMap { parent ->
            val nodes = parent.getElementsByTagName("exclude")
            (0 until nodes.length).mapNotNull { nodes.item(it) as? Element }
        }.filter { it.getAttribute("domain") == domain }
            .map { it.getAttribute("path") }
            .filter { it.startsWith("vortx_") }
            .toSet()
    }

    private companion object {
        val expectedCredentialFiles = setOf(
            "vortx_sync_session.xml",
            "vortx_sync_session_plain.xml",
            "vortx_native_provider_credentials.xml",
            "vortx_native_provider_credentials_plain.xml",
            "vortx_native_streaming_credentials.xml",
            "vortx_native_streaming_credentials_plain.xml",
            "vortx_debrid_keys.xml",
            "vortx_debrid_keys_plain.xml",
            "vortx_auth_identity.xml",
            "vortx_auth_identity_plain.xml",
            "vortx_trakt_tokens.xml",
            "vortx_trakt_tokens_plain.xml",
            "vortx_simkl_tokens.xml",
            "vortx_simkl_tokens_plain.xml",
            MediaServerRepository.META_PREFS + ".xml",
            MediaServerRepository.ACCOUNTS_PREFS + ".xml",
            "vortx_mediaserver_tokens.xml",
            "vortx_mediaserver_tokens_plain.xml",
            "vortx_iptv_creds.xml",
            "vortx_iptv_creds_plain.xml",
            com.vortx.android.network.NetworkShareStore.ENCRYPTED_FILE + ".xml",
            com.vortx.android.network.NetworkShareStore.ENCRYPTED_FILE + "_plain.xml",
            // A restored LAN-server choice would silently enroll network/Cast authority on another device.
            "vortx_streaming_server_device.xml",
        )

        /** Device-local playback memory kept in a file of its own. */
        val expectedDeviceLocalMemoryFiles = setOf(
            "vortx_usenet_release_memory.xml",
            // The Live TV favourites, recent channels and reminders: what this device's owner chose here.
            "vortx_live.xml",
            com.vortx.android.notifications.EpisodeReminderStore.PREFERENCES_FILE + ".xml",
            // The tracks this device's players verified inside the files its owner played here
            // (VerifiedTrackFactsStore.PREFERENCES_FILE).
            "vortx_verified_track_facts.xml",
            // The next episodes this device prepared for Up next, per profile (PreparedEpisodePickStore.PREFS_FILE).
            "vortx_prepared_episode_picks.xml",
            // The active viewer's local caption looks and accessibility priorities.
            "vortx_caption_looks.xml",
            // Home folders and catalogue visibility are private to this installation.
            "vortx_home_layout.xml",
            "vortx_track_priorities.xml",
            com.vortx.android.model.TrackPreferencesStore.AUTO_SKIP_KINDS_FILE + ".xml",
            com.vortx.android.model.TrackPreferencesStore.TRAILER_AUTOPLAY_FILE + ".xml",
            "vortx_browsing_effects.xml",
            "vortx_torrent_order.xml",
            // Watch Party visibility belongs to this installation, even across device transfer.
            "vortx_watch_party_device.xml",
            // Preview uploads need an explicit grant for the viewer on this device.
            "vortx_preview_consent.xml",
            "vortx_update_observations.xml",
        )

        val expectedExcludedFiles = expectedCredentialFiles + expectedDeviceLocalMemoryFiles
    }
}
