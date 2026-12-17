package com.vortx.android.downloads

import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.model.Playable
import com.vortx.android.player.subtitles.SubtitleTimingContract
import com.vortx.android.player.subtitles.ViewerSubtitleFile
import java.io.File
import java.security.MessageDigest
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow

/** One explicitly kept, normalized SRT per owner and download. Never part of the index, sync or backups. */
internal object DownloadCaptions {
    private val digest = Regex("[0-9a-f]{64}")
    private val uuid = Regex("[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}")
    private val filename = Regex(digest.pattern + "\\." + uuid.pattern + "\\.caption")
    private val mediaName = Regex(uuid.pattern + "\\.(mp4|mkv|avi|mov|m4v|webm|ts|wmv)")
    private val revisions = mutableMapOf<String, MutableStateFlow<Any>>()
    private const val CHECKSUM_BYTES = 32

    private fun name(row: DownloadRecord): String? {
        val ref = row.serverOriginal ?: return null
        if (!uuid.matches(row.id) || !digest.matches(ref.owner)) return null
        return ref.owner + "." + row.id + ".caption"
    }

    /** IO only. Recheck both the managed URI and the original file, even if the index has not changed. */
    fun forPlayback(base: File, playable: Playable, row: DownloadRecord): Slot? {
        val admission = playable.downloadedPlaybackAdmission ?: return null
        if (row.id != admission.recordId || row.playbackContext(admission.target.owner) != admission.target) return null
        fun identity(): String? = runCatching {
            if (!isDownloadedPlaybackAdmissionCurrent(playable) ||
                !DownloadStore.matchesManagedFileUri(row, playable.url)) return null
            val media = DownloadStore.completedPlaybackFile(row) ?: return null
            val stat = android.system.Os.stat(media.path)
            if (stat.st_size != row.bytesTotal) return null
            listOf(stat.st_dev, stat.st_ino, stat.st_size, media.lastModified()).joinToString(":")
        }.getOrNull()
        val media = identity() ?: return null
        return slot(base, row, ServerDownloads.viewer(), media) { identity() == media }
    }

    fun slot(base: File, row: DownloadRecord, viewer: String?, media: String, verify: () -> Boolean = { true }): Slot? {
        val ref = row.serverOriginal ?: return null
        val name = name(row) ?: return null
        if (row.remoteURL != ServerDownloads.MARKER || !ServerDownloads.visible(row, viewer) ||
            row.state != DownloadState.COMPLETED || row.bytesTotal <= 0 || row.bytesTotal != row.bytesDone ||
            row.transferGeneration != null || row.debridOwnerIdentity != null || row.debridOwnerGeneration != null ||
            row.isTorrent || !digest.matches(ref.edition) || media.isEmpty() ||
            !row.localFilename.startsWith(row.id + ".") || !mediaName.matches(row.localFilename)) return null
        val binding = ServerDownloads.digest("caption-v1", name, ref.edition, media, row.addedAt.toString(),
            row.localFilename, row.contentId, row.videoId, row.type, row.season.toString(), row.episode.toString())
        val dir = runCatching { File(base.canonicalFile, "download-captions") }.getOrNull() ?: return null
        val revision = synchronized(revisions) { revisions.getOrPut(name) { MutableStateFlow(Any()) } }
        return Slot(File(dir, name), binding, revision, verify)
    }

    class Slot internal constructor(
        private val file: File,
        private val binding: String,
        private val version: MutableStateFlow<Any>,
        private val verify: () -> Boolean,
    ) {
        val revision: StateFlow<Any> get() = version

        private fun checksum(bytes: ByteArray) = MessageDigest.getInstance("SHA-256").run {
            update(binding.toByteArray())
            digest(bytes)
        }

        fun exists() = runCatching { verify() && file.isFile && file.canonicalFile == file }.getOrDefault(false)

        fun read(expected: Any, current: () -> Boolean): ViewerSubtitleFile.Result.Loaded? = runCatching {
            if (version.value !== expected || !current() || !exists()) return null
            val data = file.inputStream().use {
                ViewerSubtitleFile.readCapped(it, SubtitleTimingContract.VIEWER_FILE_MAX_BYTES + CHECKSUM_BYTES)
            } ?: return null
            if (data.size <= CHECKSUM_BYTES) return null
            val bytes = data.copyOfRange(CHECKSUM_BYTES, data.size)
            if (!MessageDigest.isEqual(checksum(bytes), data.copyOf(CHECKSUM_BYTES))) return null
            val loaded = ViewerSubtitleFile.load(bytes, "Saved.srt") as? ViewerSubtitleFile.Result.Loaded ?: return null
            loaded.takeIf { it.format == ViewerSubtitleFile.Format.SRT && it.srtBytes().contentEquals(bytes) &&
                verify() && version.value === expected && current() }
        }.getOrNull()

        // The caller's final witness is lock-free. Never enter the index or the profile writer under revisions.
        private fun commit(expected: Any, current: () -> Boolean, change: () -> Boolean): Boolean {
            if (!verify()) return false
            return synchronized(revisions) {
                if (version.value !== expected || file.canonicalFile != file || !current() || !change()) false
                else { version.value = Any(); true }
            }
        }

        fun keep(fileToKeep: ViewerSubtitleFile.Result.Loaded, expected: Any, current: () -> Boolean): Boolean = runCatching {
            if (version.value !== expected || !current() || !verify()) return false
            val dir = file.parentFile ?: return false
            if (dir.canonicalFile != dir || (!dir.isDirectory && !dir.mkdir()) || dir.canonicalFile != dir) return false
            val bytes = fileToKeep.srtBytes()
            if (bytes.size !in 1..SubtitleTimingContract.VIEWER_FILE_MAX_BYTES) return false
            // The picker can decode several formats. Replace a saved file only when its normalized
            // text will reopen through the same bounded parser without a second transformation.
            val reopened = ViewerSubtitleFile.load(bytes, "Saved.srt") as? ViewerSubtitleFile.Result.Loaded ?: return false
            if (reopened.format != ViewerSubtitleFile.Format.SRT || !reopened.srtBytes().contentEquals(bytes)) return false
            val temp = File(dir, file.name + ".pending")
            if (!temp.createNewFile()) return false
            try {
                temp.outputStream().use { it.write(checksum(bytes)); it.write(bytes); it.fd.sync() }
                commit(expected, current) { temp.renameTo(file) }
            } finally {
                temp.delete()
            }
        }.getOrDefault(false)

        fun forget(expected: Any, current: () -> Boolean): Boolean = runCatching {
            commit(expected, current) { file.isFile && file.delete() }
        }.getOrDefault(false)
    }

    fun remove(base: File, row: DownloadRecord) {
        val name = name(row) ?: return
        clean(base, exact = name) { it == name }
    }

    fun removeViewer(base: File, owner: String) {
        if (digest.matches(owner)) clean(base) { it.startsWith(owner + ".") }
    }

    /** Only after trusted index hydration, before a writer can publish a staged file. */
    fun prune(base: File, records: List<DownloadRecord>) {
        val retained = records.mapNotNull(::name).toSet()
        clean(base, staging = true) { it !in retained }
    }

    private fun clean(base: File, exact: String? = null, staging: Boolean = false, matches: (String) -> Boolean) {
        synchronized(revisions) {
            revisions.filterKeys(matches).forEach { (key, value) -> value.value = Any(); revisions.remove(key) }
            runCatching {
                val dir = File(base.canonicalFile, "download-captions")
                if (!dir.isDirectory || dir.canonicalFile != dir) return
                val files = if (exact != null) arrayOf(File(dir, exact)) else dir.listFiles().orEmpty()
                for (file in files) {
                    val name = file.name.removeSuffix(".pending")
                    // A live writer owns its pending file until finally. Only startup cleans interrupted stages.
                    if (!filename.matches(name) || !(if (name == file.name) matches(name) else staging)) continue
                    if (file.isFile && file.canonicalFile == file) file.delete()
                }
            }
        }
    }
}
