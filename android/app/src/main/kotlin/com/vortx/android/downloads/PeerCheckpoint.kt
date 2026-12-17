package com.vortx.android.downloads

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import com.vortx.android.engine.PeerDownloadFile
import com.vortx.android.model.DownloadRecord
import com.vortx.android.player.PlaybackOwnerEpoch
import java.security.KeyStore
import java.security.MessageDigest
import javax.crypto.KeyGenerator
import javax.crypto.Mac
import javax.crypto.SecretKey
import javax.crypto.spec.SecretKeySpec

/**
 * Two local checks, neither of which can open a source. The first identifies the accepted
 * bytes within one download. The second authenticates those bytes, lengths and catalogue
 * coordinates for the exact device, account, profile and newly confirmed file.
 */
internal class PeerCheckpoint private constructor(private val selected: PeerDownloadFile, private val scope: SecretKey) {
    fun seal(row: DownloadRecord, file: PeerDownloadFile, done: Long, total: Long, prefix: String): String? {
        if (selected !== file || !file.owner.isActive) return null
        val payload = ServerDownloads.digest("peer-stop-v1", row.id, row.localFilename, row.contentId,
            row.videoId, row.type, row.season.toString(), row.episode.toString(), done.toString(), total.toString(), prefix)
        return try {
            "$prefix." + Mac.getInstance(ALGORITHM).run {
                init(scope)
                doFinal(payload.toByteArray()).toHex()
            }
        } catch (_: java.security.GeneralSecurityException) {
            null
        } catch (_: java.security.ProviderException) {
            null
        }
    }

    fun reopen(row: DownloadRecord, file: PeerDownloadFile): String? {
        val tag = row.peerCheckpoint?.takeIf { eligible(row, it) } ?: return null
        val prefix = tag.substringBefore('.')
        val actual = seal(row, file, row.bytesDone, row.bytesTotal, prefix) ?: return null
        return prefix.takeIf { MessageDigest.isEqual(actual.toByteArray(), tag.toByteArray()) }
    }

    companion object {
        private const val ALGORITHM = "HmacSHA256"
        private const val KEY = "vortx.downloads.peer-checkpoint.v1"
        private val format = Regex("[a-f0-9]{64}\\.[a-f0-9]{64}")

        fun eligible(row: DownloadRecord, tag: String) = tag.length == 129 && format.matches(tag) &&
            row.bytesDone in 1 until row.bytesTotal && PeerReselection.supports(row)

        private fun ByteArray.toHex(): String = toHexString()

        fun prefix(id: String, bytesDigest: ByteArray) =
            ServerDownloads.digest("peer-prefix-v1", id, bytesDigest.toHex())

        /** Called off the UI thread, after the confirmation gesture and before entering the queue lock. */
        fun forConfirmedFile(file: PeerDownloadFile): PeerCheckpoint? {
            return try {
                if (!PlaybackOwnerEpoch.isCurrent(file.owner)) return null
                val viewer = ServerDownloads.viewer() ?: return null
                val evidence = bind(installationKey(), viewer, file)
                evidence.takeIf { PlaybackOwnerEpoch.isCurrent(file.owner) && ServerDownloads.viewer() == viewer }
            } catch (_: Exception) {
                // A missing keystore must not break a fresh transfer or admit an older prefix.
                null
            }
        }

        fun bind(installation: SecretKey, viewer: String, file: PeerDownloadFile): PeerCheckpoint {
            val label = ServerDownloads.digest("peer-selection-v1", viewer, file.hash, file.index.toString())
            val derived = Mac.getInstance(ALGORITHM).run {
                init(installation)
                doFinal(label.toByteArray())
            }
            return try { PeerCheckpoint(file, SecretKeySpec(derived, ALGORITHM)) } finally { derived.fill(0) }
        }

        @Synchronized
        private fun installationKey(): SecretKey {
            val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
            if (store.containsAlias(KEY)) return store.getKey(KEY, null) as SecretKey
            return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_HMAC_SHA256, "AndroidKeyStore").run {
                init(KeyGenParameterSpec.Builder(KEY, KeyProperties.PURPOSE_SIGN).setKeySize(256).build())
                generateKey()
            }
        }
    }
}
