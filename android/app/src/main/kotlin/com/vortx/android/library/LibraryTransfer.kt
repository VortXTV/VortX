package com.vortx.android.library

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.engine.NativeCatalogRepository
import com.vortx.android.model.LibraryPortability
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.profile.ProfileStore
import com.vortx.android.profile.WatchOverlayStore
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.io.OutputStream

/**
 * The read/write half of library import/export: turns the ACTIVE profile's saved titles into portable
 * [LibraryPortability] items and merges an imported file back in. [LibraryPortability] itself is pure
 * serialization with no persistence dependency, so this is the piece that binds it to real data, and
 * `LibraryTransferScreen` is the piece that binds it to a file.
 *
 * Android port of the `extension ProfileStore` in `app/SourcesShared/Profiles.swift:1314-1380`
 * (`exportActiveLibraryItems` / `importLibraryItems`). Apple can hang these off ProfileStore as a Swift
 * extension; Kotlin has no such thing, so they live here and take the store as a parameter. That is also
 * deliberate ownership hygiene: this file adds the behavior WITHOUT editing `profile/`, which owns profile
 * storage.
 *
 * PER-PROFILE INVARIANT (Apple's, honored on both sides): the owner profile's library lives in the
 * engine/account, every other profile reads and writes its own private `watch` overlay. [ProfileStore.
 * activeUsesEngineHistory] is the switch, exactly as on Apple.
 */
object LibraryTransfer {

    /**
     * The outcome of an [importLibraryItems] call, so the UI can tell the viewer what actually happened
     * instead of implying a silent success. Mirrors Apple's `(applied: Int, skipped: Int)` tuple, plus
     * [overlayUnsupported] for the one branch Android cannot do yet (see [importLibraryItems]).
     */
    data class ImportResult(
        val applied: Int,
        val skipped: Int,
        val overlayUnsupported: Boolean = false,
    )

    /**
     * The active profile's saved library + watch history as portable items. Pure read, mutates nothing.
     * Mirrors Apple `exportActiveLibraryItems`.
     *
     * Owner (engine-backed): the account library is the source of truth, read through
     * [NativeCatalogRepository.libraryPortableItems] (which keeps each entry's resume state and drops the
     * engine's `removed`/`temp` bookkeeping entries). Apple additionally folds its separate Continue
     * Watching list in by id; Android does not need that step because the engine's library entry already
     * carries the same `state` the CW rail is derived from, so the offset is present without the merge.
     *
     * Overlay profile: the private watch overlay already carries everything (progress + watched episodes)
     * at full fidelity, so it maps straight across.
     */
    internal suspend fun exportActiveLibraryItems(
        repo: NativeCatalogRepository,
        profiles: ProfileStore?,
        owner: ContinueWatchingOwner,
    ): List<LibraryPortability.Item> {
        val now = WatchOverlayStore.isoNow()
        // No ProfileStore yet = a single-profile install, which is the owner/engine case. Same default as
        // [ProfileStore.activeUsesEngineHistory] itself (`active?.usesEngineHistory ?: true`).
        val usesEngine = profiles?.activeUsesEngineHistory ?: true
        if (usesEngine) {
            return repo.libraryPortableItems(now, owner).getOrThrow()
        }
        return profiles?.watch.orEmpty().map { (metaId, entry) ->
            LibraryPortability.Item(
                metaId = metaId,
                type = entry.type,
                name = entry.name,
                poster = entry.poster,
                videoId = entry.videoId,
                timeOffsetMs = entry.timeOffsetMs,
                durationMs = entry.durationMs,
                lastWatched = entry.lastWatched,
                watchedVideoIds = entry.watchedVideoIds,
            )
        }
    }

    // Match the portable history byte budget in both directions, including before CREATE_DOCUMENT.
    internal const val MAX_FILE_BYTES = 16 * 1024 * 1024
    internal class FileLimit : IllegalArgumentException()

    internal fun encodeExport(items: List<LibraryPortability.Item>, profile: String): ByteArray =
        LibraryPortability.encode(items, profile).toByteArray(Charsets.UTF_8).also {
            if (it.size > MAX_FILE_BYTES) throw FileLimit()
        }

    internal fun readImport(input: InputStream, current: () -> Boolean): List<LibraryPortability.Item> {
        val bytes = ByteArrayOutputStream()
        val chunk = ByteArray(64 * 1024)
        while (true) {
            check(current())
            val remaining = MAX_FILE_BYTES - bytes.size()
            val count = input.read(chunk, 0, minOf(chunk.size, remaining + 1))
            check(current())
            if (count < 0) break
            check(count != 0)
            if (count > remaining) throw FileLimit()
            bytes.write(chunk, 0, count)
        }
        val entries = LibraryPortability.decode(bytes.toString(Charsets.UTF_8.name()))
        check(current())
        return entries
    }

    /** The resolver can block on open or a write. Never hold the account lock across provider IO. */
    internal fun writeExport(bytes: ByteArray, current: () -> Boolean, open: () -> OutputStream?) {
        if (bytes.size > MAX_FILE_BYTES) throw FileLimit()
        check(current())
        checkNotNull(open()).use { output ->
            var offset = 0
            while (offset < bytes.size) {
                check(current())
                val count = minOf(64 * 1024, bytes.size - offset)
                output.write(bytes, offset, count)
                offset += count
            }
        }
        check(current())
    }

    /** Only standard catalogue IDs are eligible. Each add must still belong to the original
     * picker and run through the repository's usual non-mirroring library action. */
    internal suspend fun importLibraryItems(
        repo: NativeCatalogRepository,
        profiles: ProfileStore?,
        items: List<LibraryPortability.Item>,
        owner: NativeCatalogRepository.LibraryTransferOwner,
        current: () -> Boolean,
    ): ImportResult {
        check(current() && owner.current())
        if (items.isEmpty()) return ImportResult(applied = 0, skipped = 0)
        if (profiles?.activeUsesEngineHistory == false) {
            return ImportResult(applied = 0, skipped = items.size, overlayUnsupported = true)
        }

        var applied = 0
        for (item in items) {
            if (!item.metaId.startsWith("tt") && !item.metaId.startsWith("tmdb")) continue
            check(current())
            val title = MetaItem(item.metaId, MediaType.fromId(item.type), item.name, item.poster)
            val result = repo.addToLibrary(title, owner.identity, current)
            check(current())
            if (result.isSuccess) applied++ else check(owner.current())
        }
        check(current() && owner.current())
        return ImportResult(applied = applied, skipped = items.size - applied)
    }
}
