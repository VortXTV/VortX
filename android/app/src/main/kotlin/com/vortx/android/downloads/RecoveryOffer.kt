package com.vortx.android.downloads

import android.content.Context
import android.net.Uri
import com.vortx.android.engine.NativeCatalogRepository
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.model.Episode
import com.vortx.android.model.ServerOriginalReference
import com.vortx.android.usenet.NativeNzbTransport
import com.vortx.android.usenet.ProtectedNzbRuntime
import com.vortx.android.usenet.RecoveryFiles
import com.vortx.android.usenet.RecoveryInput
import com.vortx.android.usenet.RepairOptIn
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.isActive

/** Keep the same exact catalogue coordinates and automatic admission time as an ordinary download. */
internal fun recoveredDownloadRecord(
    title: String, contentId: String, episode: Episode?, viewer: String,
    id: String, extension: String, length: Long, digest: String,
): DownloadRecord {
    val videoId = episode?.id ?: contentId
    return DownloadRecord(
        id = id, contentId = contentId, videoId = videoId,
        type = if (episode == null) "movie" else "series",
        season = episode?.season, episode = episode?.episode, episodeReleaseAtMs = episode?.automaticReleaseAtMs,
        name = title, sourceName = "Recovered copy",
        remoteURL = ServerDownloads.RECOVERED, localFilename = "$id.$extension",
        serverOriginal = ServerOriginalReference(viewer,
            ServerDownloads.digest("recovered-v1", viewer, contentId, videoId, digest)),
        bytesDone = length, bytesTotal = length, state = DownloadState.COMPLETED,
    )
}

/** One foreground selection. Only the catalogue identity and viewer-scoped, completed
 * file survive. The private document grants, operation, digest and NZB never do. */
internal class RecoveryOffer(
    val title: String,
    private val contentId: String,
    private val episode: Episode?,
    private val viewer: String,
    val url: String,
    val file: NativeNzbTransport.Selection,
    val authority: ProtectedNzbRuntime.Authority,
    val selection: NativeCatalogRepository.RecoverySelection,
    val permission: RepairOptIn.Grant,
    val current: () -> Boolean,
) {
    private val consumed = AtomicBoolean()

    fun row(id: String, extension: String, length: Long, digest: String) =
        recoveredDownloadRecord(title, contentId, episode, viewer, id, extension, length, digest)

    /** Only after the separate download confirmation. No persisted Android document permissions. */
    suspend fun confirm(context: Context, original: Uri, parity: List<Uri>, digest: String): Boolean {
        if (!consumed.compareAndSet(false, true) || parity.size !in 1..RecoveryFiles.MAX_VOLUMES ||
            !RecoveryInput.validDigest(digest) || !current() || !selection.admit { true }) return false
        val parts = parity.toList()
        if (parts.size > 1 && !permission.allowsVolumes || original in parts ||
            parts.toSet().size != parts.size) return false
        val job = currentCoroutineContext()
        fun local(uri: Uri) = uri.scheme == "content" && uri.authority in localProviders
        if (!local(original) || !parts.all(::local)) return false
        fun open(uri: Uri): android.content.res.AssetFileDescriptor {
            check(job.isActive && current())
            return checkNotNull(context.contentResolver.openAssetFileDescriptor(uri, "r"))
        }
        if (!confirming.compareAndSet(false, true)) return false
        return try {
            DownloadDiscovery.run("debrid", isCurrent = { job.isActive && current() }) {
                DownloadManager.recoverCopy(this, digest,
                    original = { RecoveryDocument(open(original)) },
                    parity = parts.map { uri -> { RecoveryDocument(open(uri)) } },
                ) { acceptsLength ->
                    val packet = parts.single()
                    // Two bounded inputs, one returned buffer and room for the local index.
                    val vm = Runtime.getRuntime()
                    check(vm.maxMemory() - (vm.totalMemory() - vm.freeMemory()) >= 4L * RecoveryInput.LIMIT)
                    open(original).use { video ->
                        val length = video.length
                        fun read(fd: android.content.res.AssetFileDescriptor): ByteArray {
                            val size = fd.length
                            check(size in 1L..RecoveryInput.LIMIT.toLong() && acceptsLength(length))
                            return fd.createInputStream().use { stream ->
                                RecoveryInput.read(stream, size) { job.isActive && current() }
                            }
                        }
                        RecoveryInput.open(digest, acceptsLength, { read(video) }, { open(packet).use(::read) }, length)
                    }
                }
            } == true
        } finally {
            confirming.set(false)
        }
    }

    companion object {
        private val confirming = AtomicBoolean()
        private val localProviders = setOf("com.android.externalstorage.documents", "com.android.providers.downloads.documents")
    }
}
