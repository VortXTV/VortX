package com.vortx.android.downloads

import android.content.Context
import android.text.format.Formatter
import android.util.AtomicFile
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.usenet.RecoveryFiles
import com.vortx.android.usenet.RecoveryInput
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.net.URI

/** Storage admission and index publication are independent. Only VERIFIED binds the next body or Ready. */
internal enum class DownloadIndexWrite { MEMORY, CHECKPOINT, VERIFIED }

/**
 * Device-local persistence for offline downloads. Android port of Apple `app/SourcesShared/DownloadStore.swift`.
 *
 * The index is a JSON file at `filesDir/Downloads/index.json`; the media files sit alongside it at
 * `filesDir/Downloads/<id>.<ext>`. `filesDir` is the Android analogue of Apple's `Application Support`: app-private
 * internal storage, no permission needed, removed with the app.
 *
 * This store is intentionally NOT synced (no VortX-account / E2E write): a download is a physical file on one
 * device, and syncing the LIST to a device that lacks the file is misleading. It also NEVER touches `libraryItem`
 * documents -- a download is a local file plus this local index, nothing more.
 *
 * TIMESTAMP NOTE (a deliberate divergence, safe only because of the no-sync rule above): [DownloadRecord.addedAt]
 * is epoch MILLIS here, while Apple's `index.json` writes `addedAt` as an ISO8601 string. That is not a
 * cross-platform bug of the kind the profile roster hit (`profiles.modified` in millis on Android vs seconds on
 * Apple) because this index is never read by another platform -- it is a device-local file that only ever this
 * app writes and reads. If a future round ever syncs the download list, the wire format has to be reconciled
 * FIRST; do not assume this field is portable as-is.
 *
 * Apple's store is `@MainActor`-isolated and every mutation hops to the main actor. Android has no such ambient
 * isolation and the [DownloadWorker] writes progress from a WorkManager background thread, so the record list is
 * guarded by [hydrationGate] instead and published through a [StateFlow] for Compose. The lock is held only for
 * in-memory list math plus the index read/write, never across a network or media transfer.
 */
object DownloadStore {

    private val hydrationGate = OneTimeHydrationGate()
    private const val RECLAIM_TOMBSTONE_SUFFIX = ".reclaiming"
    private val managedMediaFilename = Regex(
        "^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\\.(mp4|mkv|avi|mov|m4v|webm|ts|flv|wmv)$",
    )

    /** Newest-first, matching Apple's `records` ordering, for direct consumption by the downloads list. */
    private val _records = MutableStateFlow<List<DownloadRecord>>(emptyList())
    val records: StateFlow<List<DownloadRecord>> = _records.asStateFlow()

    private val _removed = MutableStateFlow<List<RemovedDownload>>(emptyList())
    internal val removed: StateFlow<List<RemovedDownload>> = _removed.asStateFlow()
    internal fun allIndexedRows() = _records.value + _removed.value.map { it.row }

    @Volatile
    private var appContext: Context? = null

    /** Hydrate exactly once per process, under the same lock used by every live mutation. */
    fun init(context: Context) {
        hydrationGate.hydrate {
            appContext = context.applicationContext
            ensureDownloadsDirectoryExists()
            // Only a fully decoded index proves which tombstones belong to committed removals. Missing and corrupt
            // indexes preserve every reclaim artifact for manual/forensic recovery instead of guessing it is safe.
            if (DownloadIndexHydration.authorizesArtifactRecovery(loadLocked())) {
                recoverReclaimArtifactsLocked()
                DownloadCaptions.prune(context.noBackupFilesDir, allIndexedRows())
            }
        }
    }

    // MARK: Locations

    /**
     * `filesDir/Downloads`, created on demand. Apple additionally marks this directory excluded-from-iCloud-backup
     * (downloaded media is large and re-downloadable). The Android analogue is declarative, not an API call: the
     * `files/Downloads` exclusions in `res/xml/backup_rules.xml` + `res/xml/data_extraction_rules.xml`, wired from
     * `AndroidManifest.xml`, keep this directory out of Auto Backup and device-transfer alike.
     */
    fun downloadsDirectory(): File {
        val context = requireNotNull(appContext) { "DownloadStore.init(context) must run before any file access" }
        return DownloadDirectoryPolicy.trustedDownloadsDirectory(context.filesDir)
    }

    private fun indexFile(): File = File(downloadsDirectory(), "index.json")

    /**
     * Absolute file for a record's media, rebuilt from the CURRENT `filesDir` so a relocated app data dir never
     * strands a stored absolute path (the reason Apple persists only the filename stem, not a path).
     */
    fun fileFor(record: DownloadRecord): File = File(downloadsDirectory(), record.localFilename)

    /**
     * The in-progress file a transfer appends to, renamed onto [fileFor] only once the transfer completes.
     *
     * Apple gets this separation for free: URLSession writes to a system-managed temp and hands it over at
     * `didFinishDownloadingTo`, so `<id>.<ext>` never exists in a partial state. Android's worker owns the write, so
     * without a distinct `.part` name a half-downloaded file would sit at the record's real path and read as playable
     * media to anything that checks [fileExists] alone. The rename is within one directory, so it is atomic and
     * costs no copy of a multi-GB file.
     */
    fun partFileFor(record: DownloadRecord): File = File(downloadsDirectory(), "${record.localFilename}.part")

    /** Recheck before opening for append. A peer never replaces a complete file or a pending reclaim. */
    internal fun checkedPeerPart(record: DownloadRecord, directory: File): File {
        val files = checkNotNull(managedFilesFor(record, directory))
        val part = File(directory, record.localFilename + ".part")
        check(files.part.name == part.name && files.tombstone.name == record.localFilename + RECLAIM_TOMBSTONE_SUFFIX)
        fun absent(file: File) = java.nio.file.Files.notExists(file.toPath(), java.nio.file.LinkOption.NOFOLLOW_LINKS)
        check(absent(files.media) && absent(files.tombstone))
        check(!java.nio.file.Files.isSymbolicLink(part.toPath()))
        if (record.bytesDone == 0L) check(absent(part))
        else check(part.isFile && part.length() == record.bytesDone)
        return part
    }

    /**
     * Create the Downloads directory. THROWS on a real failure so the worker can surface a directory-creation
     * fault at the write step instead of a later opaque error, mirroring Apple's
     * `ensureDownloadsDirectoryExists()`.
     *
     * Apple additionally downgrades the directory's file-protection class to
     * `completeUntilFirstUserAuthentication` here, so a transfer that COMPLETES while the device is LOCKED can
     * still create its file (the #132 root cause). Android has NO equivalent call: app-private storage is
     * credential-encrypted (CE), which is already exactly "readable/writable after the first unlock since boot"
     * -- i.e. Android's DEFAULT is what Apple has to opt into. The residual locked-write window that remains on
     * Android (before first unlock, or a locked work profile) is handled by the park-for-unlock path in
     * [DownloadManager], not by a protection-class change here. See [DownloadManager.parkForUnlock].
     */
    fun ensureDownloadsDirectoryExists() {
        val dir = downloadsDirectory()
        if (!dir.exists() && !dir.mkdirs() && !dir.isDirectory) {
            throw java.io.IOException("Could not create Downloads directory at ${dir.absolutePath}")
        }
        // Re-check after mkdir: canonical validation must guard the root itself, not just filenames below it.
        if (!dir.isDirectory || dir.canonicalFile != dir) {
            throw java.io.IOException("Downloads directory is redirected outside app files storage")
        }
    }

    /**
     * True when the media file for a completed record actually exists on disk (guards play-from-local against a
     * row whose file was purged out from under us -- Android reclaims app storage under pressure much as tvOS does).
     */
    fun fileExists(record: DownloadRecord): Boolean = fileFor(record).isFile

    /** The rename succeeded but the index did not. Never replace another partial or touch a newer row. */
    internal fun restoreUncommittedPartial(row: DownloadRecord, bytes: Long): Boolean =
        hydrationGate.withLock {
            if (record(row.id) !== row) return@withLock false
            val files = managedFilesFor(row) ?: return@withLock false
            runCatching {
                files.part.name == row.localFilename + ".part" && !files.part.exists() &&
                    files.media.isFile && files.media.length() == bytes && files.media.renameTo(files.part)
            }.getOrDefault(false)
        }

    /** Completed, still indexed and inside our managed directory. Run on the IO dispatcher. */
    internal fun completedPlaybackFile(record: DownloadRecord): File? {
        if (!ServerDownloads.visible(record)) return null
        return hydrationGate.withLock {
            if (record.state != DownloadState.COMPLETED || this.record(record.id) != record) return@withLock null
            completedFileLocked(record)
        }
    }

    private fun completedFileLocked(record: DownloadRecord): File? {
        val files = managedFilesFor(record) ?: return null
        if (files.part.name != record.localFilename + ".part" ||
            files.tombstone.name != record.localFilename + RECLAIM_TOMBSTONE_SUFFIX ||
            !java.nio.file.Files.notExists(files.part.toPath(), java.nio.file.LinkOption.NOFOLLOW_LINKS) ||
            !java.nio.file.Files.notExists(files.tombstone.toPath(), java.nio.file.LinkOption.NOFOLLOW_LINKS) ||
            RecoveryStaging.pending(files.media)) return null
        return files.media.takeIf { matchesCompletedMedia(record, it) }
    }

    /** Ordinary legacy rows may lack a final length. A server original always needs an exact size. */
    internal fun matchesCompletedMedia(record: DownloadRecord, media: File): Boolean {
        if (!media.isFile) return false
        return matchesCompletedLength(record, media.length()) && OfflineFile.matches(record, media)
    }

    private fun matchesCompletedLength(record: DownloadRecord, length: Long) =
        length > 0 && (length == record.bytesTotal || record.serverOriginal == null && record.bytesTotal <= 0 &&
            (record.bytesDone <= 0 || length == record.bytesDone))

    internal fun serverPartialSize(row: DownloadRecord): Long? = hydrationGate.withLock {
        val files = managedFilesFor(row) ?: return@withLock null
        if (files.part.name != row.localFilename + ".part" || files.media.exists() ||
            files.tombstone.exists() || files.part.exists() && !files.part.isFile) return@withLock null
        files.part.length()
    }

    /** Display only. Check the worker's managed partial off the UI thread, never the progress estimate alone. */
    internal fun retryAction(record: DownloadRecord): DownloadRetryAction? {
        if (record.remoteURL == PeerDownload.MARKER) {
            return DownloadRetryAction.CHOOSE_SOURCE.takeIf {
                this.record(record.id) === record && PeerReselection.supports(record)
            }
        }
        if (this.record(record.id) != record) return null
        val part = managedFilesFor(record)?.part?.takeIf { it.name == "${record.localFilename}.part" }
        val partialBytes = part?.let { if (it.isFile) it.length() else 0L }
        return DownloadRetryAction.forTransfer(
            record.state, record.bytesDone, record.bytesTotal, partialBytes, record.representationETag,
        )
    }

    // MARK: Persistence

    /** A repair interrupted between the index write and final rename has no authority
     * to play a file at that name, even if the file has the correct size. */
    internal fun settledRecoveryRows(rows: List<DownloadRecord>, directory: File) = rows.filter { row ->
        (!ServerDownloads.recovered(row) && row.remoteURL != OfflineSource.MARKER) ||
            (managedMediaFilename.matches(row.localFilename) &&
            row.localFilename.startsWith("${row.id}.") && !RecoveryStaging.pending(File(directory, row.localFilename)))
    }

    private fun loadLocked(): DownloadIndexHydration.Receipt<List<DownloadRecord>> {
        val file = indexFile()
        val removedIds = mutableMapOf<String, String>()
        var cleanedRequests = false
        return DownloadIndexHydration.readAtomically(
            indexFile = file,
            openRead = { AtomicFile(file).openRead() },
            decode = { decodeIndexForLoad(it, removedIds) { cleanedRequests = true } },
        ).also { receipt ->
            if (receipt is DownloadIndexHydration.Receipt.Loaded) {
                val sorted = receipt.value.sortedByDescending { it.addedAt }
                val settled = settledRecoveryRows(sorted, downloadsDirectory()).map {
                    if (it.serverOriginal != null && it.state in setOf(DownloadState.DOWNLOADING, DownloadState.QUEUED))
                        it.copy(state = DownloadState.PAUSED, transferGeneration = null, errorText = ServerDownloads.RESELECT)
                    else it
                }
                _removed.value = settled.mapNotNull { row ->
                    removedIds[row.id]?.let { RemovedDownload(row, it) }
                }
                _records.value = settled.filterNot { it.id in removedIds }
                // Old playback locators must also disappear from the durable index. No file is removed.
                if (cleanedRequests || settled != sorted || sorted.any { ServerDownloads.scoped(it) && it.serverOriginal == null })
                    persistLocked()
            }
        }
    }

    /**
     * Encode + durably replace the index through [AtomicFile]. Its write path retains the prior file until the new
     * bytes are flushed (`fd.sync`) and finalized, so a process death cannot turn a media tombstone into a claimed
     * committed deletion merely because a direct index overwrite was torn.
     */
    internal fun indexBytes(records: List<DownloadRecord>, removed: List<RemovedDownload> = emptyList()): ByteArray? {
        val array = JSONArray()
        records.forEach { array.put(recordToJson(it)) }
        if (removed.isNotEmpty()) {
            val ids = records.mapTo(hashSetOf()) { it.id }
            for ((row, witness) in removed) {
                if (!DownloadStorage.stopped(row) || !ids.add(row.id)) return null
                array.put(recordToJson(row).put("inBin", witness))
            }
        }
        return array.toString().toByteArray(Charsets.UTF_8).takeIf { it.size <= DownloadIndexHydration.MAX_INDEX_BYTES }
    }

    private fun persistLocked(records: List<DownloadRecord> = _records.value, replacementCurrent: (() -> Boolean)? = null): Boolean =
        writeIndexLocked(DownloadBin(records, _removed.value), replacementCurrent)

    private fun writeIndexLocked(bin: DownloadBin, replacementCurrent: (() -> Boolean)?): Boolean {
        return runCatching {
            ensureDownloadsDirectoryExists()
            val bytes = indexBytes(bin.active, bin.removed) ?: return@runCatching false
            val atomic = AtomicFile(indexFile())
            val output = atomic.startWrite()
            fun writeAndSync() {
                output.write(bytes)
                output.fd.sync()
            }
            if (replacementCurrent != null) return@runCatching DownloadReplacement.persistIndex(
                expected = bytes, current = replacementCurrent, writeAndSync = ::writeAndSync,
                finish = { atomic.finishWrite(output) }, abort = { atomic.failWrite(output) },
                openRead = { AtomicFile(indexFile()).openRead() },
                restore = { persistLocked(_records.value) },
            )
            try {
                writeAndSync()
                atomic.finishWrite(output)
                true
            } catch (failure: Throwable) {
                atomic.failWrite(output)
                false
            }
        }.getOrDefault(false)
    }

    // MARK: CRUD

    fun record(id: String): DownloadRecord? = _records.value.firstOrNull { it.id == id }

    /**
     * True when a completed (or in-flight) download already exists for this exact video -- drives the
     * "Downloaded" / "Downloading" state on a source row so a user can't queue a title twice.
     */
    fun hasDownload(videoId: String): Boolean =
        _records.value.any { it.videoId == videoId && it.state != DownloadState.FAILED && ServerDownloads.visible(it) }

    private fun DownloadRecord.forPublication(): DownloadRecord =
        if (state == DownloadState.COMPLETED && !ServerDownloads.scoped(this)) ServerDownloads.sanitize(this) else this

    fun upsert(record: DownloadRecord) {
        hydrationGate.withLock {
            if (_removed.value.any { it.row.id == record.id }) return@withLock
            _records.value = downloadIndexAfterUpsert(_records.value, record.forPublication())
            persistLocked()
        }
    }

    internal fun admitOriginal(row: DownloadRecord, prior: DownloadRecord?, current: () -> Boolean): Boolean =
        hydrationGate.withLock {
            if (row.serverOriginal == null || this.record(row.id) !== prior ||
                allIndexedRows().any { (it.id == row.id || it.serverOriginal == row.serverOriginal) && it !== prior }) return@withLock false
            val updated = if (prior == null) downloadIndexAfterUpsert(_records.value, row) else _records.value.map {
                if (it === prior) row else it
            }
            if (!current() || !persistLocked(updated, current)) return@withLock false
            _records.value = updated
            true
        }

    /** A first save must leave a readable empty index before creating any staging file.
     * An incomplete or unreadable store never grants permission to replace its contents. */
    internal fun recoveryIndexReady(
        receipt: DownloadIndexHydration.Receipt<List<DownloadRecord>>, rows: List<DownloadRecord>,
        directory: File, initialise: () -> Boolean,
    ): Boolean = when (receipt) {
        DownloadIndexHydration.Receipt.Missing -> rows.isEmpty() && directory.list()?.isEmpty() == true && initialise()
        DownloadIndexHydration.Receipt.Unreadable -> false
        is DownloadIndexHydration.Receipt.Loaded -> receipt.value.size == rows.size &&
            receipt.value.associate { it.id to it.localFilename } == rows.associate { it.id to it.localFilename }
    }

    private fun recoveryIndexReceipt(): DownloadIndexHydration.Receipt<List<DownloadRecord>> {
        val file = indexFile()
        return DownloadIndexHydration.readAtomically(file, { AtomicFile(file).openRead() }, ::decodeIndexRecords)
    }

    private fun recoveryIndexReadyLocked(current: () -> Boolean): Boolean {
        return recoveryIndexReady(recoveryIndexReceipt(), allIndexedRows(), downloadsDirectory()) {
            current() && persistLocked(emptyList(), current)
        }
    }

    /** Both staging names belong to this one random transfer. The verified header
     * selects the final extension, never a filename supplied by a document provider. */
    internal fun beginRecovery(row: DownloadRecord, current: () -> Boolean): RecoveryFiles.Output? =
        hydrationGate.withLock {
            if (!current() || !ServerDownloads.recovered(row) || row.localFilename != "${row.id}.mp4" ||
                row.bytesTotal !in 12..RecoveryFiles.MAX_VIDEO || allIndexedRows().any {
                    it.id == row.id || it.serverOriginal == row.serverOriginal
                }) return@withLock null
            val mp4 = managedFilesFor(row) ?: return@withLock null
            val mkv = managedFilesFor(row.copy(localFilename = "${row.id}.mkv")) ?: return@withLock null
            for (files in listOf(mp4, mkv)) {
                if (files.tombstone.name != files.media.name + RECLAIM_TOMBSTONE_SUFFIX ||
                    files.part.name != files.media.name + ".part" || files.media.exists() ||
                    files.part.exists() || files.tombstone.exists()) return@withLock null
            }
            if (!recoveryIndexReadyLocked(current) || !current()) return@withLock null
            RecoveryDocument.create(mp4.tombstone, mkv.tombstone)
        }

    internal fun offlineStage(row: DownloadRecord, current: () -> Boolean): File? = hydrationGate.withLock {
        if (!current() || OfflineSource.duration(row, staging = true) == null ||
            allIndexedRows().any { it.id == row.id || it.serverOriginal == row.serverOriginal }) return@withLock null
        val files = managedFilesFor(row) ?: return@withLock null
        if (files.tombstone.name != row.localFilename + RECLAIM_TOMBSTONE_SUFFIX ||
            files.part.name != row.localFilename + ".part" || files.media.exists() || files.part.exists() ||
            files.tombstone.exists() || RecoveryStaging.pending(files.media) ||
            !recoveryIndexReadyLocked(current) || !current()) return@withLock null
        files.tombstone
    }

    /** Called under the manager's viewer and generation gate with all media IO complete. */
    internal fun commitRecovery(row: DownloadRecord, current: () -> Boolean): Boolean = hydrationGate.withLock {
        val files = managedFilesFor(row) ?: return@withLock false
        val rows = _records.value
        if ((!ServerDownloads.recovered(row) && (OfflineSource.duration(row) == null ||
                !OfflineFile.matches(row, files.tombstone))) ||
            files.tombstone.name != row.localFilename + RECLAIM_TOMBSTONE_SUFFIX ||
            files.part.name != row.localFilename + ".part" ||
            allIndexedRows().any { it.id == row.id || it.localFilename == row.localFilename ||
                it.serverOriginal == row.serverOriginal }) return@withLock false
        if (!recoveryIndexReadyLocked(current)) return@withLock false
        val updated = downloadIndexAfterUpsert(rows, row)
        val moved = RecoveryStaging.commit(files.tombstone, files.media, files.part, row.bytesTotal, current,
            writeIndex = { persistLocked(updated, current) },
            rollback = { persistLocked(rows) { true } })
        if (moved) _records.value = updated
        moved
    }

    /** Reuse the atomic reclaim protocol in reverse. Until the index commits, a private
     * tombstone is disposable. A committed row lets existing restart recovery finish the rename. */
    internal fun stageRecovery(
        row: DownloadRecord, bytes: ByteArray, current: () -> Boolean, admit: (() -> Boolean) -> Boolean,
    ): Boolean {
        val files = managedFilesFor(row) ?: return false
        val staged = files.tombstone
        if (!ServerDownloads.recovered(row) || bytes.size > RecoveryInput.LIMIT || bytes.size.toLong() != row.bytesTotal ||
            staged.name != row.localFilename + RECLAIM_TOMBSTONE_SUFFIX || files.media.exists() ||
            files.part.exists() || !current()) return false
        if (!admit { hydrationGate.withLock { recoveryIndexReadyLocked(current) && current() && staged.createNewFile() } })
            return false
        val key = RecoveryStaging.fileKey(staged) ?: return false
        fun ownsFile() = RecoveryStaging.fileKey(staged) == key
        var committed = false
        try {
            staged.outputStream().use { output ->
                var offset = 0
                while (offset < bytes.size) {
                    if (!current()) return false
                    val count = minOf(64 * 1024, bytes.size - offset)
                    output.write(bytes, offset, count)
                    offset += count
                }
                output.fd.sync()
            }
            if (staged.length() != row.bytesTotal || !current()) return false
            val chunk = ByteArray(64 * 1024)
            try {
                java.io.DataInputStream(staged.inputStream()).use { stored ->
                    var offset = 0
                    while (offset < bytes.size) {
                        if (!current()) return false
                        val count = minOf(chunk.size, bytes.size - offset)
                        stored.readFully(chunk, 0, count)
                        for (i in 0 until count) if (chunk[i] != bytes[offset + i]) return false
                        offset += count
                    }
                    if (stored.read() != -1) return false
                }
            } finally {
                chunk.fill(0)
            }
            return admit { commitRecovery(row) { current() && ownsFile() }.also { committed = it } }
        } finally {
            if (!committed && ownsFile()) staged.delete()
        }
    }

    /** Publish the new UUID only after its index entry is durable. Never rename old bytes onto it. */
    internal fun replaceFailed(old: DownloadRecord, next: DownloadRecord, current: () -> Boolean): Boolean =
        hydrationGate.withLock {
            val updated = DownloadReplacement.swap(_records.value, old, next) ?: return@withLock false
            val from = managedFilesFor(old) ?: return@withLock false
            val to = managedFilesFor(next) ?: return@withLock false
            if (from.part.name != old.localFilename + ".part" || (from.part.exists() && !from.part.isFile) ||
                from.tombstone.name != old.localFilename + RECLAIM_TOMBSTONE_SUFFIX ||
                to.part.name != next.localFilename + ".part" || to.tombstone.name != next.localFilename + RECLAIM_TOMBSTONE_SUFFIX ||
                from.tombstone.exists() || to.media.exists() || to.part.exists() || to.tombstone.exists() ||
                !current()) return@withLock false
            DownloadReclaimTransaction().reclaim(from.media, from.tombstone, from.part) {
                if (!runCatching { current() && persistLocked(updated, current) }.getOrDefault(false)) false else {
                    _records.value = updated
                    true
                }
            } == DownloadReclaimTransaction.Result.RECLAIMED
        }

    /**
     * Mutate a record in place (progress / state transitions) and persist. No-op if the id is gone (e.g. the user
     * deleted the row while a late worker callback arrived).
     *
     * `persistIndex = false` is for high-frequency PROGRESS ticks: they only need the published records for the
     * UI, and re-encoding + rewriting the JSON index on every tick would be a disk write several times per
     * second. State transitions keep the default and persist.
     */
    fun update(id: String, persistIndex: Boolean = true, mutate: (DownloadRecord) -> DownloadRecord) {
        val write = if (persistIndex) DownloadIndexWrite.CHECKPOINT else DownloadIndexWrite.MEMORY
        updateIf(id, write, predicate = { true }, mutate = mutate)
    }

    /**
     * Atomically mutate only when the current row still satisfies [predicate]. Returns the published row, or null
     * when the id disappeared or its ownership changed before this callback arrived.
     * With [requireDurable], a failed disk commit leaves the published row untouched and returns null.
     * With [DownloadIndexWrite.VERIFIED], read the committed index back before admitting body bytes or Ready. Report a
     * storage failure to the worker separately from a retired generation.
     */
    internal fun updateIf(
        id: String,
        write: DownloadIndexWrite = DownloadIndexWrite.CHECKPOINT,
        predicate: (DownloadRecord) -> Boolean,
        requireDurable: Boolean = false,
        writeIndex: (List<DownloadRecord>, (() -> Boolean)?) -> Boolean = ::persistLocked,
        mutate: (DownloadRecord) -> DownloadRecord,
    ): DownloadRecord? = hydrationGate.withLock {
        val current = _records.value
        val index = current.indexOfFirst { it.id == id }
        if (index < 0 || !predicate(current[index])) return@withLock null
        val updated = mutate(current[index]).forPublication()
        val updatedRecords = current.toMutableList().also { it[index] = updated }
        if (write == DownloadIndexWrite.VERIFIED) {
            if (!writeIndex(updatedRecords) { _records.value === current }) {
                throw DownloadWriteException("Could not save the download details", null)
            }
        } else if (requireDurable && !writeIndex(updatedRecords, null)) return@withLock null
        _records.value = updatedRecords
        if (write == DownloadIndexWrite.CHECKPOINT && !requireDurable) writeIndex(_records.value, null)
        updated
    }

    /**
     * Remove a record AND its bounded on-disk artifacts. The caller ([DownloadManager]) cancels any live transfer
     * first. The file move and index commit use the same tombstone protocol as watched reclaim, so an index-write
     * failure cannot leave an in-memory or rebooted row pointing at a permanently deleted file.
     */
    fun remove(id: String) {
        hydrationGate.withLock {
            val current = _records.value
            val record = current.firstOrNull { it.id == id } ?: return@withLock
            if (record.state != DownloadState.COMPLETED && !DownloadReaders.busy(id)) removeRecordLocked(current, record)
        }
    }

    /** Same durable index for ordinary and removed rows. A bin entry cannot be played or
     * resumed, but still owns its original media, partial and any saved caption until purge. */
    internal fun changeStorage(
        entry: DownloadFootprint, action: DiskAction, current: () -> Boolean,
    ): Boolean = DownloadReaders.exclusive(entry.row.id) {
        hydrationGate.withLock {
            val row = entry.row
            val before = DownloadBin(_records.value, _removed.value)
            val directory = downloadsDirectory()
            if (!current() || !DownloadStorage.safeIndex(directory) || !recoveryIndexReadyLocked(current)) return@withLock false
            val after = before.commit(directory, entry, action, current, ::writeIndexLocked) ?: return@withLock false
            _records.value = after.active
            _removed.value = after.removed
            if (action == DiskAction.PURGE) appContext?.let { DownloadCaptions.remove(it.noBackupFilesDir, row) }
            true
        }
    } == true

    /** Safe, completed-only transaction used by the opt-in watched-download path. */
    internal fun removeCompletedForWatchedReclaim(record: DownloadRecord): WatchedDownloadReclaimResult =
        DownloadReaders.exclusive(record.id) {
            hydrationGate.withLock {
                val current = _records.value
                val live = current.firstOrNull { it.id == record.id && it.state == DownloadState.COMPLETED }
                    ?: return@withLock WatchedDownloadReclaimResult.NO_MATCHING_COMPLETED_DOWNLOAD
                // The policy selected [record] from an earlier snapshot. Recheck the entire immutable row before
                // moving bytes: a late event may share an id yet no longer name the same file/media after a lifecycle
                // transition, and must become a harmless no-op.
                if (!DownloadWatchedReclaimPolicy.matchesCapturedCompletedRecord(record, live) ||
                    completedFileLocked(live) == null) {
                    return@withLock WatchedDownloadReclaimResult.NO_MATCHING_COMPLETED_DOWNLOAD
                }
                when (removeRecordLocked(current, live)) {
                    DownloadReclaimTransaction.Result.RECLAIMED -> WatchedDownloadReclaimResult.RECLAIMED
                    DownloadReclaimTransaction.Result.FILE_RENAME_FAILED -> WatchedDownloadReclaimResult.FILE_RENAME_FAILED
                    DownloadReclaimTransaction.Result.INDEX_WRITE_FAILED_ROLLED_BACK ->
                        WatchedDownloadReclaimResult.INDEX_WRITE_FAILED_ROLLED_BACK
                    DownloadReclaimTransaction.Result.INDEX_WRITE_FAILED_RECOVERY_REQUIRED ->
                        WatchedDownloadReclaimResult.INDEX_WRITE_FAILED_RECOVERY_REQUIRED
                }
            }
        } ?: WatchedDownloadReclaimResult.NO_MATCHING_COMPLETED_DOWNLOAD

    /** The selector must compare against an exact managed path, never a path from the JSON index unchecked. */
    internal fun matchesManagedFileUri(record: DownloadRecord, rawUri: String): Boolean {
        val media = managedFilesFor(record)?.media ?: return false
        return runCatching {
            val uri = URI(rawUri)
            uri.scheme.equals("file", ignoreCase = true) && File(uri).canonicalFile == media.canonicalFile
        }.getOrDefault(false)
    }

    private fun removeRecordLocked(
        current: List<DownloadRecord>,
        record: DownloadRecord,
        confirm: (() -> Boolean)? = null,
    ): DownloadReclaimTransaction.Result {
        val files = managedFilesFor(record) ?: return DownloadReclaimTransaction.Result.FILE_RENAME_FAILED
        val remaining = current.filterNot { it.id == record.id }
        if (confirm?.invoke() == false || !OfflineFile.matches(record, files.media))
            return DownloadReclaimTransaction.Result.FILE_RENAME_FAILED
        val stillOwned = if (record.remoteURL == OfflineSource.MARKER) {
            { confirm?.invoke() != false && OfflineFile.matches(record, files.tombstone) }
        } else confirm
        return DownloadReclaimTransaction().reclaim(
            mediaFile = files.media,
            tombstoneFile = files.tombstone,
            stalePartFile = files.part,
        ) {
            if (persistLocked(remaining, stillOwned)) {
                _records.value = remaining
                true
            } else false
        }.also { result ->
            if (result == DownloadReclaimTransaction.Result.RECLAIMED) {
                appContext?.let { DownloadCaptions.remove(it.noBackupFilesDir, record) }
            }
        }
    }

    private data class ManagedFiles(val media: File, val part: File, val tombstone: File)

    /**
     * Validate every filename before deletion/rename. A corrupted or hostile index can still render a row, but it
     * can never make this store touch a path outside its private Downloads directory.
     */
    private fun managedFilesFor(record: DownloadRecord, folder: File? = null): ManagedFiles? = runCatching {
        val filename = record.localFilename
        if (!managedMediaFilename.matches(filename) || !filename.startsWith("${record.id}.")) return@runCatching null
        val directory = (folder ?: downloadsDirectory()).canonicalFile
        val media = File(directory, filename).canonicalFile
        if (media.parentFile != directory || media.name != filename) return@runCatching null
        ManagedFiles(
            media = media,
            part = File(directory, "$filename.part").canonicalFile,
            tombstone = File(directory, "$filename$RECLAIM_TOMBSTONE_SUFFIX").canonicalFile,
        ).takeIf { files ->
            files.part.parentFile == directory && files.tombstone.parentFile == directory
        }
    }.getOrNull()

    /**
     * Complete an interrupted reclaim before publishing records. A tombstone with a live row is restored (or removed
     * when the original already exists); a tombstone without a row is the post-index-commit residue and is deleted.
     * Unindexed partials may be a failed index rollback. Only clean a leftover part for a known completed download.
     */
    private fun recoverReclaimArtifactsLocked() {
        val directory = downloadsDirectory().canonicalFile
        val recordsByFilename = allIndexedRows().associateBy { it.localFilename }
        val removedByName = _removed.value.associateBy { it.row.localFilename }
        val contents = directory.listFiles().orEmpty()
        contents.forEach { file ->
            val name = file.name
            // A valid-looking filename can still be a symlink. Canonical validation prevents recovery cleanup from
            // traversing it to an arbitrary target outside the managed owner directory.
            val canonicalArtifact = runCatching { file.canonicalFile }.getOrNull() ?: return@forEach
            if (canonicalArtifact.parentFile != directory || canonicalArtifact.name != name) return@forEach
            when {
                name.endsWith(RECLAIM_TOMBSTONE_SUFFIX) -> {
                    val mediaName = name.removeSuffix(RECLAIM_TOMBSTONE_SUFFIX)
                    if (!managedMediaFilename.matches(mediaName)) return@forEach
                    val record = recordsByFilename[mediaName]
                    val media = runCatching { File(directory, mediaName).canonicalFile }.getOrNull() ?: return@forEach
                    if (media.parentFile != directory || media.name != mediaName || RecoveryStaging.pending(media))
                        return@forEach
                    val removed = removedByName[mediaName]
                    if (removed != null && !removed.canRestore(media, canonicalArtifact)) return@forEach
                    DownloadReclaimTransaction().recoverTombstone(
                        mediaFile = media,
                        tombstoneFile = canonicalArtifact,
                        indexStillHasRecord = record != null,
                    )
                }
                name.endsWith(".part") -> {
                    val mediaName = name.removeSuffix(".part")
                    if (mediaName in removedByName || !managedMediaFilename.matches(mediaName) || RecoveryStaging.pending(File(directory, mediaName)))
                        return@forEach
                    val record = recordsByFilename[mediaName]
                    if (record?.state == DownloadState.COMPLETED) runCatching { canonicalArtifact.delete() }
                }
            }
        }

        // Read back any attempted index repair once, and only when a pending marker exists.
        // Keep all marked files out of generic tombstone handling until this last pass.
        val durableNames by lazy {
            (recoveryIndexReceipt() as? DownloadIndexHydration.Receipt.Loaded)?.value?.map { it.localFilename }?.toSet()
        }
        for (file in contents) {
            if (!file.name.endsWith(RecoveryStaging.PENDING_SUFFIX)) continue
            val name = file.name.removeSuffix(RecoveryStaging.PENDING_SUFFIX)
            if (!managedMediaFilename.matches(name) || name in recordsByFilename) continue
            RecoveryStaging.cleanInterrupted(File(directory, name), File(directory, name + RECLAIM_TOMBSTONE_SUFFIX),
                indexCleared = durableNames?.contains(name) == false)
        }
    }

    // MARK: Storage usage

    /**
     * Total bytes of downloads currently on disk (sums ACTUAL file sizes, not the recorded totals, so a
     * partially-deleted file reports honestly).
     *
     * Counts the `.part` of an in-flight transfer too: those bytes genuinely occupy the volume, and a storage figure
     * that ignored them would under-report exactly while a multi-GB download is filling the disk. (On Apple the
     * in-flight bytes live in a system temp outside the Downloads dir, so its equivalent sum sees 0 for them.)
     */
    private fun totalBytesOnDisk(rows: List<DownloadRecord>): Long = ServerDownloads.visibleRows(rows).sumOf { record ->
        runCatching {
            val done = fileFor(record).takeIf { it.isFile }?.length() ?: 0L
            val partial = partFileFor(record).takeIf { it.isFile }?.length() ?: 0L
            done + partial
        }.getOrDefault(0L)
    }

    /** Human-readable total storage used, e.g. "3.4 GB". Apple: `ByteCountFormatter` with `.file` count style. */
    fun formattedTotalSize(rows: List<DownloadRecord>): String = formatBytes(totalBytesOnDisk(rows))

    /**
     * Recorded byte total for a subset of records (the larger of done/total per record). Reads the INDEX, not the
     * filesystem, so it is cheap enough to call while rendering a grouped list. Feeds the per-show folder header.
     */
    fun recordedSize(records: List<DownloadRecord>): String =
        formatBytes(DownloadQueuePolicy.recordedSizeBytes(records))

    fun formatBytes(bytes: Long): String {
        val context = appContext ?: return "$bytes B"
        return Formatter.formatFileSize(context, bytes)
    }

    // MARK: Grouping (per-show download folders)

    /**
     * The device's downloads as per-show FOLDERS (one group per series) plus standalone movies, derived on demand
     * from the flat [records] index. A pure DERIVATION: it adds no persisted state and does NOT change the on-disk
     * layout (files stay flat under the Downloads dir), so the rebuild-from-current-dir path keeps working
     * unchanged, and nothing here touches a `libraryItem` document.
     *
     * GROUP ORDER is newest-activity-first, matching the flat list ([records] is already `addedAt`-desc, so the
     * first record of each key marks the group's newest activity). WITHIN a show folder the episodes are sorted by
     * SEASON then EPISODE ascending, regardless of download order, with any episode missing a season/episode number
     * sinking to the end (tie-broken oldest-first) so the folder always reads S1E1, S1E2, S2E1... A movie (or a
     * series record carrying no season/episode) forms its own single-item group and renders as a plain row.
     */
    fun groupedDownloads(snapshot: List<DownloadRecord>): List<DownloadGroup> {
        val order = mutableListOf<String>()
        val byKey = LinkedHashMap<String, MutableList<DownloadRecord>>()
        for (record in snapshot) {
            val key = groupKey(record)
            if (byKey[key] == null) {
                order.add(key)
                byKey[key] = mutableListOf()
            }
            byKey.getValue(key).add(record)
        }
        return order.mapNotNull { key ->
            val items = byKey[key] ?: return@mapNotNull null
            val head = items.firstOrNull() ?: return@mapNotNull null
            val sorted = if (head.type == "series") items.sortedWith(episodeOrder) else items
            DownloadGroup(id = key, title = head.name, poster = head.poster, type = head.type, records = sorted)
        }
    }

    /** One non-recursive directory inventory for the whole screen. Never open a media file to infer
     * duration. This is display evidence only. Play still validates the exact indexed copy anew. */
    internal fun readyInventory(snapshot: List<DownloadRecord>, directory: File): List<DownloadRecord> =
        readyFileSizes(snapshot, directory).keys.toList()

    private fun readyFileSizes(snapshot: List<DownloadRecord>, directory: File): Map<DownloadRecord, Long> {
        val sizes = hashMapOf<String, Long>()
        val entries = hashSetOf<String>()
        java.nio.file.Files.find(directory.toPath(), 1, { path, attributes ->
            val name = path.fileName.toString()
            entries += name
            if (attributes.isRegularFile) sizes[name] = attributes.size()
            false
        }).use { it.count() }
        return snapshot.filter { row ->
            val name = row.localFilename
            row.state == DownloadState.COMPLETED && hasManagedCanonicalIdentity(row) &&
                "$name.part" !in entries && "$name$RECLAIM_TOMBSTONE_SUFFIX" !in entries &&
                name + RecoveryStaging.PENDING_SUFFIX !in entries &&
                matchesCompletedLength(row, sizes[name] ?: 0L) &&
                OfflineFile.matches(row, File(directory, name))
        }.associateWith { sizes.getValue(it.localFilename) }
    }

    internal fun offlineInventory(
        snapshot: List<DownloadRecord>, directory: File = downloadsDirectory(),
        live: List<DownloadRecord>? = null, offlineOwner: String? = OfflineOwner.currentKey(),
        serverViewer: String? = if (snapshot.any(ServerDownloads::scoped)) ServerDownloads.viewer() else null,
        availableBytes: () -> Long = { directory.usableSpace },
    ): OfflineInventory {
        val files = if (snapshot.isEmpty()) emptyMap() else readyFileSizes(snapshot, directory)
        val index = (live ?: _records.value).associateBy { it.id }
        val admitted = files.filterKeys { record ->
            index[record.id] == record && if (record.remoteURL == OfflineSource.MARKER)
                OfflineSource.visible(record, offlineOwner) else ServerDownloads.visible(record, serverViewer)
        }
        return OfflineInventory(admitted, runCatching(availableBytes).getOrNull()?.takeIf { it > 0 })
    }

    /** Validate local copies before grouping, so a series folder never pulls active siblings into Ready. */
    internal fun readyDownloads(
        snapshot: List<DownloadRecord>,
        available: ((DownloadRecord) -> Boolean)? = null,
    ): List<DownloadGroup> {
        if (available != null) return groupedDownloads(snapshot.filter { it.state == DownloadState.COMPLETED && available(it) })
        if (snapshot.isEmpty()) return emptyList()
        val files = readyInventory(snapshot, downloadsDirectory())
        val indexed = _records.value.associateBy { it.id }
        val viewer = if (files.any(ServerDownloads::scoped)) ServerDownloads.viewer() else null
        return groupedDownloads(files.filter { indexed[it.id] == it && ServerDownloads.visible(it, viewer) })
    }

    /**
     * Grouping key: a series collects ALL its episodes under the series id ([DownloadRecord.contentId]), so every
     * downloaded episode of the same show lands in one folder; a movie stands alone under its own
     * [DownloadRecord.videoId] (for a movie `contentId == videoId`, so this is unique per movie). The `series:` /
     * `movie:` prefixes keep the two namespaces from ever colliding on an id that happens to match.
     */
    private fun groupKey(record: DownloadRecord): String = when {
        record.type == "series" -> "series:${record.contentId}"
        record.serverOriginal != null -> "original:${record.id}"
        else -> "movie:${record.videoId}"
    }

    /**
     * Season-then-episode ascending; an unknown season or episode sorts last (so a stray untagged episode never
     * jumps ahead of S1E1), tie-broken oldest-added-first for a stable order.
     */
    private val episodeOrder = Comparator<DownloadRecord> { a, b ->
        val seasonA = a.season ?: Int.MAX_VALUE
        val seasonB = b.season ?: Int.MAX_VALUE
        if (seasonA != seasonB) return@Comparator seasonA.compareTo(seasonB)
        val episodeA = a.episode ?: Int.MAX_VALUE
        val episodeB = b.episode ?: Int.MAX_VALUE
        if (episodeA != episodeB) return@Comparator episodeA.compareTo(episodeB)
        a.addedAt.compareTo(b.addedAt)
    }

    // MARK: JSON

    internal fun recordToJson(record: DownloadRecord): JSONObject = encodeRecord(ServerDownloads.sanitize(record))

    private fun encodeRecord(record: DownloadRecord): JSONObject = JSONObject().apply {
        put("id", record.id)
        put("contentId", record.contentId)
        put("videoId", record.videoId)
        put("type", record.type)
        put("name", record.name)
        record.poster?.let { put("poster", it) }
        record.season?.let { put("season", it) }
        record.episode?.let { put("episode", it) }
        record.episodeReleaseAtMs?.let { put("episodeReleaseAtMs", it) }
        record.tripViewer?.let { put("tripViewer", it) }
        record.tripRelease?.let { put("tripRelease", it) }
        if (record.remoteURL == ServerDownloads.MARKER && record.serverOriginal != null)
            record.tripRuntimeMs?.let { put("tripRuntimeMs", it) }
        record.sourceName?.let { put("sourceName", it) }
        record.qualityText?.let { put("qualityText", it) }
        record.isDolbyVision?.let { put("isDolbyVision", it) }
        record.isAtmos?.let { put("isAtmos", it) }
        put("isTorrent", record.isTorrent)
        record.headers?.takeIf { it.isNotEmpty() }?.let { headers ->
            put("headers", JSONObject().apply { headers.forEach { (k, v) -> put(k, v) } })
        }
        put("remoteURL", record.remoteURL)
        record.serverOriginal?.let { ref ->
            put("serverOriginal", JSONObject().put("owner", ref.owner).put("edition", ref.edition).apply {
                ref.playerDurationMs?.let { put("playerDurationMs", it) }
                ref.playerFileWitness?.let { put("playerFileWitness", it) }
            })
        }
        record.debridOwnerIdentity?.let { put("debridOwnerIdentity", it) }
        record.debridOwnerGeneration?.let { put("debridOwnerGeneration", it) }
        put("localFilename", record.localFilename)
        put("bytesTotal", record.bytesTotal)
        put("bytesDone", record.bytesDone)
        put("state", record.state.wireValue)
        record.transferGeneration?.let { put("transferGeneration", it) }
        if (record.transferRetryCount > 0) put("transferRetryCount", record.transferRetryCount)
        record.representationETag?.let { put("representationETag", it) }
        put("addedAt", record.addedAt)
        record.errorText?.let { put("errorText", it) }
        record.retryNote?.let { put("retryNote", it) }
        record.taskIdentifier?.let { put("taskIdentifier", it) }
        record.seasonBoundary?.let { put("seasonBoundary", it.toJson()) }
        record.peerCheckpoint?.takeIf { hasManagedCanonicalIdentity(record) && PeerCheckpoint.eligible(record, it) }
            ?.let { put("peerCheckpoint", it) }
    }

    private fun JSONObject.tripDigest(key: String) =
        (opt(key) as? String)?.takeIf { value -> value.length == 64 && value.all { it in '0'..'9' || it in 'a'..'f' } }

    internal fun recordFromJson(json: JSONObject): DownloadRecord? {
        val id = json.optString("id").takeIf { it.isNotBlank() } ?: return null
        val headers = json.optJSONObject("headers")?.let { obj ->
            obj.keys().asSequence().associateWith { obj.optString(it) }
        }
        val row = DownloadRecord(
            id = id,
            contentId = json.optString("contentId"),
            videoId = json.optString("videoId"),
            type = json.optString("type"),
            name = json.optString("name"),
            poster = json.optStringOrNull("poster"),
            season = if (json.has("season")) json.optInt("season") else null,
            episode = if (json.has("episode")) json.optInt("episode") else null,
            episodeReleaseAtMs = when (val raw = json.opt("episodeReleaseAtMs")) {
                null -> null
                is Int -> raw.toLong()
                is Long -> raw
                else -> Long.MAX_VALUE
            },
            // Never turn a damaged owner marker into a legacy, device-wide copy.
            tripViewer = if (json.has("tripViewer")) json.tripDigest("tripViewer").orEmpty() else null,
            tripRelease = json.tripDigest("tripRelease"),
            tripRuntimeMs = when (val value = json.opt("tripRuntimeMs")) {
                is Long -> value
                is Int -> value.toLong()
                else -> null
            }?.takeIf { it in 1L..86_400_000L && json.opt("remoteURL") == ServerDownloads.MARKER },
            sourceName = json.optStringOrNull("sourceName"),
            qualityText = json.optStringOrNull("qualityText"),
            // Old index rows contain only display quality such as "4K", not codec capabilities.
            // Absence is therefore unknown and must be established from the completed local file.
            isDolbyVision = json.optBooleanOrNull("isDolbyVision"),
            isAtmos = json.optBooleanOrNull("isAtmos"),
            isTorrent = json.optBoolean("isTorrent", false),
            headers = headers,
            remoteURL = json.optString("remoteURL"),
            serverOriginal = ServerDownloads.readReference(json.optJSONObject("serverOriginal")),
            debridOwnerIdentity = json.optStringOrNull("debridOwnerIdentity"),
            debridOwnerGeneration = if (json.has("debridOwnerGeneration")) {
                json.optLong("debridOwnerGeneration")
            } else {
                null
            },
            localFilename = json.optString("localFilename"),
            bytesTotal = json.optLong("bytesTotal", 0L),
            bytesDone = json.optLong("bytesDone", 0L),
            state = DownloadState.fromWire(json.optString("state")),
            transferGeneration = json.optStringOrNull("transferGeneration"),
            transferRetryCount = json.optInt("transferRetryCount", 0).coerceAtLeast(0),
            representationETag = json.optStringOrNull("representationETag"),
            // Read as LONG, never optInt: this is epoch millis and exceeds 2^31, which an Int read would
            // truncate (the same trap the sync engine documents for its document `version`). A truncated
            // addedAt would silently scramble the newest-first ordering + the episode tie-break.
            addedAt = json.optLong("addedAt", System.currentTimeMillis()),
            errorText = json.optStringOrNull("errorText"),
            retryNote = json.optStringOrNull("retryNote"),
            taskIdentifier = if (json.has("taskIdentifier")) json.optInt("taskIdentifier") else null,
            seasonBoundary = DownloadedSeasonBoundary.read(json.optJSONObject("seasonBoundary")),
        )
        val safe = ServerDownloads.sanitize(row, declared = json.has("serverOriginal"))
        val tag = json.opt("peerCheckpoint") as? String ?: return safe
        return if (hasManagedCanonicalIdentity(safe) && PeerCheckpoint.eligible(safe, tag))
            safe.copy(peerCheckpoint = tag) else safe
    }

    /**
     * An index is trustworthy only when EVERY JSON array member decodes into one distinct persisted row. Silently
     * dropping a bad member would make a corrupt index look like a successful removal and authorize tombstone cleanup.
     * [recordFromJson] retains its legacy defaults, so older valid rows remain accepted without weakening completeness.
     */
    internal fun decodeIndexRecords(index: String): List<DownloadRecord> = decodeIndexForLoad(index) {}

    internal fun decodeIndexForLoad(
        index: String, removedIds: MutableMap<String, String>? = null, onCleanup: () -> Unit,
    ): List<DownloadRecord> {
        val array = JSONArray(index)
        val seenIds = HashSet<String>(array.length())
        var cleaned = false
        val records = List(array.length()) { position ->
            val row = array.optJSONObject(position)
                ?: throw IllegalArgumentException("Download index row $position is not an object")
            requireCanonicalHydrationFields(row, position)
            val record = recordFromJson(row)
                ?: throw IllegalArgumentException("Download index row $position is not decodable")
            if (!hasManagedCanonicalIdentity(record)) {
                throw IllegalArgumentException("Download index row $position has invalid managed identity")
            }
            if (!seenIds.add(record.id)) {
                throw IllegalArgumentException("Download index contains duplicate id ${record.id}")
            }
            if (row.has("inBin")) {
                val witness = row.opt("inBin") as? String
                require(witness != null && witness.matches(Regex("[a-f0-9]{64}")) && DownloadStorage.stopped(record))
                removedIds?.put(record.id, witness)
            }
            if (record.state == DownloadState.COMPLETED &&
                (row.optString("remoteURL") != record.remoteURL || row.has("headers") ||
                    row.has("representationETag") && record.representationETag == null)) cleaned = true
            record
        }
        // Nothing authorizes a rewrite until even the last row passed the identity checks.
        if (cleaned) onCleanup()
        return records
    }

    /**
     * These are the fields every Android writer has emitted since downloads were introduced. Do not add optional
     * capability/owner/transfer fields here: their absence is legitimate on older rows and [recordFromJson] preserves
     * those defaults. Required identity/state fields, however, must not be guessed while recovery can delete bytes.
     */
    private fun requireCanonicalHydrationFields(row: JSONObject, position: Int) {
        val required = listOf("id", "contentId", "videoId", "type", "name", "remoteURL", "localFilename", "state")
        if (required.any { key -> row.requiredNonBlankString(key) == null }) {
            throw IllegalArgumentException("Download index row $position is missing a required field")
        }
        val state = requireNotNull(row.requiredNonBlankString("state"))
        if (DownloadState.entries.none { it.wireValue == state }) {
            throw IllegalArgumentException("Download index row $position has invalid state")
        }
        if (row.requiredNonBlankString("type") !in setOf("movie", "series")) {
            throw IllegalArgumentException("Download index row $position has invalid type")
        }
    }

    internal fun hasManagedCanonicalIdentity(record: DownloadRecord): Boolean =
        managedMediaFilename.matches(record.localFilename) && record.localFilename.startsWith("${record.id}.")

    private fun JSONObject.requiredNonBlankString(key: String): String? =
        (opt(key) as? String)?.takeIf { it.isNotBlank() }

    /** `optString` returns "" for an absent key, which would turn a null poster/error into an empty string. */
    private fun JSONObject.optStringOrNull(key: String): String? =
        if (has(key) && !isNull(key)) optString(key).takeIf { it.isNotEmpty() } else null

    private fun JSONObject.optBooleanOrNull(key: String): Boolean? =
        if (has(key) && !isNull(key)) optBoolean(key) else null
}

/** Publish the later episode and any exact earlier-finale revocation in one index snapshot. */
internal fun downloadIndexAfterUpsert(current: List<DownloadRecord>, record: DownloadRecord): List<DownloadRecord> {
    val index = current.indexOfFirst { it.id == record.id }
    val next = if (index >= 0) {
        current.toMutableList().also { it[index] = record }
    } else {
        listOf(record) + current
    }
    return next.map { origin ->
        val boundary = origin.seasonBoundary
        if (boundary != null && origin.serverOriginal?.owner == record.serverOriginal?.owner &&
            boundary.matchesOrigin(origin) && boundary.isDisprovedByLaterEpisode(record)) {
            origin.copy(seasonBoundary = null)
        } else {
            origin
        }
    }
}

/**
 * One-shot hydration barrier. The load-and-publish block and every later mutation share this lock, so a delayed disk
 * read must publish before a live mutation and can never run again to resurrect stale state.
 */
internal class OneTimeHydrationGate {
    private val lock = Any()
    private var hydrated = false

    fun hydrate(loadAndPublish: () -> Unit) {
        synchronized(lock) {
            if (hydrated) return
            loadAndPublish()
            hydrated = true
        }
    }

    fun <T> withLock(block: () -> T): T = synchronized(lock) {
        check(hydrated) { "DownloadStore must hydrate before mutation" }
        block()
    }
}

/**
 * A virtual "folder" of downloads for one show (all episodes of a series) or a single movie, derived from the flat
 * download index by [DownloadStore.groupedDownloads]. Purely a view model: it holds no state of its own. See
 * [DownloadStore.groupedDownloads] for the grouping + season/episode ordering rules.
 */
data class DownloadGroup(
    /** `series:<seriesId>` for a show folder, or `movie:<videoId>` for a standalone movie. */
    val id: String,
    /** The show title (or movie title). For a series every episode carries the series name. */
    val title: String,
    val poster: String?,
    /** "series" (a show folder) or "movie" (a standalone row). */
    val type: String,
    /** For a series, episodes sorted season-then-episode; for a movie, the one record. */
    val records: List<DownloadRecord>,
) {
    /** True for a show folder (a series). A movie group renders as a plain row instead of a folder. */
    val isShow: Boolean get() = type == "series"

    /** Number of downloads in the folder (episode count for a show). */
    val count: Int get() = records.size
}
