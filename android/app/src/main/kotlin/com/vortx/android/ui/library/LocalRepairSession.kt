package com.vortx.android.ui.library

import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.net.Uri
import android.provider.DocumentsContract
import com.vortx.android.VortXApplication
import com.vortx.android.downloads.DiskState
import com.vortx.android.downloads.DownloadManager
import com.vortx.android.downloads.DownloadReaders
import com.vortx.android.downloads.DownloadStorage
import com.vortx.android.downloads.DownloadStore
import com.vortx.android.downloads.DownloadViewer
import com.vortx.android.downloads.DownloadedSelection
import com.vortx.android.downloads.OfflineSource
import com.vortx.android.downloads.RecoveryDocument
import com.vortx.android.downloads.ServerDownloads
import com.vortx.android.downloads.readyDownloadsAccess
import com.vortx.android.engine.NativeCatalogRepository
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.model.MediaType
import com.vortx.android.player.captionFile
import com.vortx.android.profile.AdmittedPickerRoster
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.profilepicker.isPickerRosterCurrent
import com.vortx.android.usenet.RecoveryFiles
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.isActive

internal fun localRepairPicker() = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
    addCategory(Intent.CATEGORY_OPENABLE)
    putExtra(Intent.EXTRA_LOCAL_ONLY, true)
    type = "video/*"
}

/** This visit owns one temporary, read-only selection. No persistable grant or saved URI. */
internal class RepairDocument private constructor(
    val copy: RepairCopy, private val uri: Uri, private val stamp: RecoveryFiles.Stamp,
) {
    fun verify(context: Context) = open(context, uri).use { file -> copy.takeIf { file.stamp() == stamp } }

    companion object {
        @Suppress("DEPRECATION")
        private fun open(context: Context, uri: Uri): RecoveryDocument {
            val authority = requireNotNull(uri.authority)
            require(uri.scheme == "content" && uri.query == null && uri.fragment == null &&
                uri.pathSegments.size == 2 && uri.pathSegments.first() == "document")
            val id = DocumentsContract.getDocumentId(uri)
            require(repairDocumentAllowed(authority, id) && DocumentsContract.buildDocumentUri(authority, id) == uri)
            val provider = requireNotNull(context.packageManager.resolveContentProvider(authority, 0))
            require(provider.applicationInfo.flags and (ApplicationInfo.FLAG_SYSTEM or ApplicationInfo.FLAG_UPDATED_SYSTEM_APP) != 0)
            return RecoveryDocument(requireNotNull(context.contentResolver.openAssetFileDescriptor(uri, "r")))
        }

        fun select(context: Context, uri: Uri, scope: String, current: () -> Boolean): RepairDocument {
            check(current())
            return open(context, uri).use { handle ->
                val before = handle.stamp()
                val hash = checkNotNull(repairFingerprint(handle, current))
                check(current() && handle.stamp() == before)
                val file = RepairCopy(repairDigest(scope, "document", uri.toString()), repairDigest(scope, hash), before.size, true)
                RepairDocument(file, uri, before)
            }
        }
    }
}

internal class RepairRow(
    val slot: String, val state: RepairState, val copy: RepairCopy? = null,
    val download: DownloadRecord? = null, val selected: RepairDocument? = null,
)

internal class RepairReview(
    val book: RepairBook, val rows: List<RepairRow>, val titles: List<RepairTitle>, val known: List<RepairTarget>,
) {
    private val targets = known.groupBy { it.key }.mapValues { it.value.singleOrNull() }

    fun label(key: String?) = targets[key]?.takeIf { it.admitted(known) }

    fun retains(shown: RepairReview, row: RepairRow): Boolean {
        val latest = rows.singleOrNull { it.slot == row.slot } ?: return false
        return book == shown.book && latest.state == RepairState.READY && latest.copy != null &&
            latest.copy == row.copy && latest.download === row.download
    }
}

internal sealed interface RepairAction {
    data class Match(val choice: RepairTarget) : RepairAction
    data object Undo : RepairAction
    data class Forget(val before: RepairLink) : RepairAction
    data class Reconnect(val before: RepairLink) : RepairAction
}

/** Only mounted adults may resolve existing saves. All calls run on IO, after a viewer opens the tool. */
internal class LocalRepairSession private constructor(
    private val app: VortXApplication, private val repository: NativeCatalogRepository,
    private val roster: AdmittedPickerRoster, private val viewer: DownloadViewer,
    private val mount: VortXApplication.WatchNextMount, val current: () -> Boolean,
) {
    private val prefs = captionFile(app)
    // This existing backup-excluded profile namespace is retired on account, binding or roster removal.
    private val key = viewer.preferencePrefix + "matches.v1"

    private fun approved() = current() && DownloadViewer.current() == viewer && mount.admit(current)
    private fun slot(row: DownloadRecord) = repairDigest(viewer.stamp, "download", row.id)
    private fun eligible(row: DownloadRecord) = row.state == DownloadState.COMPLETED &&
        (!ServerDownloads.scoped(row) || row.remoteURL == OfflineSource.MARKER) &&
        (row.tripViewer == null || row.tripViewer == viewer.stamp) && DownloadManager.storageOwnerCurrent(row)

    private fun downloaded(row: DownloadRecord, book: RepairBook): RepairRow {
        val slot = slot(row)
        val entry = DownloadStorage.review(DownloadStore.downloadsDirectory(), row)
        val copy = if (entry.state == DiskState.COMPLETE && DownloadStore.record(row.id) === row &&
            DownloadStore.completedPlaybackFile(row) != null)
            RepairCopy(slot, repairDigest(entry.witness, entry.stamp?.get("ctime").toString()), entry.bytes, false) else null
        val state = when {
            entry.state == DiskState.PARTIAL && !entry.partial -> book.state(slot, null, unverifiedBytes = entry.bytes)
            copy == null && entry.state != DiskState.MISSING -> RepairState.UNAVAILABLE
            else -> book.state(slot, copy)
        }
        return RepairRow(slot, state, copy, row)
    }

    suspend fun select(uri: Uri): RepairDocument {
        val job = currentCoroutineContext()
        check(approved())
        return RepairDocument.select(app, uri, viewer.stamp) { job.isActive && current() }.also { check(approved()) }
    }

    suspend fun inspect(document: RepairDocument? = null, series: RepairTitle? = null): RepairReview {
        val job = currentCoroutineContext()
        check(approved())
        val book = RepairBook.read(prefs.getString(key, null))
        val rows = buildList {
            if (document != null) {
                val copy = checkNotNull(document.verify(app))
                add(RepairRow(copy.slot, book.state(copy.slot, copy), copy, selected = document))
            }
            val active = DownloadStore.records.value
            val retired = DownloadStore.removed.value
            for (row in active) {
                job.ensureActive()
                check(current())
                if (eligible(row)) add(downloaded(row, book))
            }
            for (entry in retired) if (eligible(entry.row)) {
                val slot = slot(entry.row)
                add(RepairRow(slot, book.state(slot, null, retired = true), download = entry.row))
            }
            check(distinctBy { it.slot }.size == size)
            val present = mapTo(hashSetOf()) { it.slot }
            for (link in book.links) if (link.file.slot !in present) {
                // An index can retire or hide a copy. Its old link grants no read access to that file.
                val state = if (link.file.document) RepairState.RESELECT else RepairState.UNAVAILABLE
                add(RepairRow(link.file.slot, state))
            }
        }
        val ready = rows.filter { it.state == RepairState.READY }.mapNotNull { it.download }
        val saved = repository.savedPosterUpdates(roster.mount, roster.activeID).first()
        val library = repository.library(null).getOrThrow()
        check(library.owner == mount.owner && approved())
        val titles = buildList {
            library.items.filter {
                it.type in listOf(MediaType.MOVIE, MediaType.SERIES) && !it.liveEvidence &&
                    it.type.id to it.id in saved && safeRepairName(it.name, it.id)
            }.forEach { item ->
                val year = item.year?.takeIf { it.matches(Regex("[12][0-9]{3}")) }
                add(RepairTitle(item.id, item.name, year, item.type == MediaType.SERIES))
            }
            for (row in ready) if (safeRepairName(row.name, row.contentId) &&
                (row.type == "series" || row.type == "movie" && row.contentId == row.videoId &&
                    row.season == null && row.episode == null))
                add(RepairTitle(row.contentId, row.name, null, row.type == "series"))
        }.repairTitles()
        check(series == null || series in titles)
        val matches = book.links.flatMap { listOfNotNull(it.target, it.previous) }.toSet()
        val wanted = matches.mapTo(hashSetOf()) { it.take(64) }
        val known = buildList {
            for (title in titles) {
                job.ensureActive()
                if (!title.series) {
                    add(title.movie())
                    continue
                }
                if (title != series && repairDigest("title", title.id) !in wanted) continue
                check(current())
                // peekMeta reads only this mount's detail cache. Never request absent episodes.
                val detail = repository.peekMeta(MediaType.SERIES, title.id)
                val episodes = if (detail != null) {
                    val year = detail.releaseInfo?.take(4)?.takeIf { it.matches(Regex("[12][0-9]{3}")) }
                    if (detail.id != title.id || detail.type != MediaType.SERIES || detail.liveEvidence ||
                        detail.name != title.name || year != null && title.year != null && year != title.year ||
                        detail.videos.size > 10_000) continue
                    detail.videos.mapNotNull { ep ->
                        if (!ep.hasExplicitSeason || !ep.hasExplicitEpisode) return@mapNotNull null
                        RepairTarget(title.id, title.name, ep.id, ep.season, ep.episode,
                            ep.title.takeIf { safeRepairName(it, ep.id) }, title.year ?: year)
                    }
                } else {
                    ready.filter { it.type == "series" && it.contentId == title.id && it.season != null && it.episode != null }
                        .distinctBy { Triple(it.videoId, it.season, it.episode) }.map {
                            RepairTarget(title.id, title.name, it.videoId, it.season, it.episode, year = title.year)
                        }
                }
                // Only the open series needs a complete list. Check conflicts before retaining linked episodes.
                if (title == series) addAll(episodes)
                else episodes.filterTo(this) { it.key in matches && it.admitted(episodes) }
            }
        }
        check(approved())
        return RepairReview(book, rows, titles, known)
    }

    private fun save(beforeBook: RepairBook, raw: String, current: () -> Boolean) = mount.admit {
        if (!current()) return@admit false
        val before = prefs.getString(key, null)
        if (RepairBook.read(before) != beforeBook || !current()) return@admit false
        if (before == raw || prefs.edit().putString(key, raw).commit()) true else {
            // A failed commit can still have changed the in-memory preferences.
            prefs.edit().putString(key, before).apply()
            false
        }
    }

    suspend fun apply(shown: RepairReview, row: RepairRow, action: RepairAction): Boolean {
        val job = currentCoroutineContext()
        if (action is RepairAction.Forget) {
            if (row.slot != action.before.file.slot || !approved()) return false
            val next = shown.book.forget(action.before) ?: return false
            return save(shown.book, next.encode()) { job.isActive && current() }
        }
        val copy = row.copy ?: return false
        val selectedShow = (action as? RepairAction.Match)?.choice?.takeUnless { it.movie }?.let { choice ->
            shown.titles.single { it.series && it.id == choice.id }
        }
        val latest = inspect(row.selected, selectedShow)
        if (!latest.retains(shown, row)) return false
        val next = when (action) {
            is RepairAction.Match -> shown.book.match(copy, action.choice, latest.known)
            RepairAction.Undo -> {
                val previous = shown.book.link(copy)?.previous
                if (shown.label(previous) != latest.label(previous)) return false
                shown.book.undo(copy, latest.known)
            }
            is RepairAction.Reconnect -> {
                if (shown.label(action.before.target) != latest.label(action.before.target)) return false
                shown.book.reconnect(action.before, copy, latest.known)
            }
            is RepairAction.Forget -> return false
        } ?: return false
        val lease = row.download?.let { DownloadReaders.acquire(it.id) ?: return false }
        return lease.use {
            fun currentFile() = row.download?.let { eligible(it) && DownloadStore.record(it.id) === it } ?: true
            fun observe() = row.selected?.verify(app) ?: row.download?.let { downloaded(it, latest.book).copy }
            if (!approved()) return false
            shown.book.publish(next, copy, { job.isActive && current() && currentFile() }, ::observe,
                { prefs.getString(key, null) }) { raw ->
                save(shown.book, raw) { job.isActive && current() && currentFile() }
            }
        }
    }

    companion object {
        suspend fun open(app: VortXApplication, selection: DownloadedSelection): LocalRepairSession {
            val profiles = checkNotNull(ProfileStore.sharedOrNull())
            val roster = checkNotNull(profiles.pickerRoster.value)
            val manager = checkNotNull(app.syncManager)
            val viewer = checkNotNull(DownloadViewer.current())
            val mount = checkNotNull(app.captureWatchNextMount(selection.ownerToken))
            val policy = checkNotNull(readyDownloadsAccess(app))
            fun current() = selection.isCurrent() && profiles.pickerRoster.value === roster &&
                !profiles.needsPicker && profiles.active?.isKids == false && roster.activeID == selection.owner.profileId &&
                mount.owner.profileId == roster.activeID && app.isPickerRosterCurrent(manager, roster) &&
                !manager.pickerFileRecoveryPaused.value && policy.isCurrent()
            return LocalRepairSession(app, app.catalogRepository as NativeCatalogRepository, roster, viewer, mount, ::current)
                .also { check(it.approved()) }
        }
    }
}

internal fun safeRepairName(name: String, id: String) =
    !name.equals(id, true) && OfflineSource.safeName(name) && MixSeries(id, name).eligible()
