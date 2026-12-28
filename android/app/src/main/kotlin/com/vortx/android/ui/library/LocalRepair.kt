package com.vortx.android.ui.library

import com.vortx.android.downloads.DownloadExport
import com.vortx.android.usenet.RecoveryFiles
import com.vortx.android.usenet.RecoveryInput
import java.security.MessageDigest

internal fun repairDigest(vararg values: String) = MessageDigest.getInstance("SHA-256")
    .digest(values.joinToString("") { "${it.length}:$it" }.toByteArray()).toHexString()

/** A filename can never authorize or identify a match. Only a current title or an exact video can. */
internal data class RepairTarget(
    val id: String, val name: String, val video: String = id, val season: Int? = null,
    val episode: Int? = null, val episodeName: String? = null, val year: String? = null,
) {
    val key by lazy {
        repairDigest("title", id) + repairDigest("video", video, season.toString(), episode.toString(),
            name, year.orEmpty(), episodeName.orEmpty())
    }
    val movie get() = season == null && episode == null

    fun admitted(known: List<RepairTarget>): Boolean {
        if (!MixSeries(id, name).eligible() || known.singleOrNull { it.key == key } != this) return false
        if (known.any {
                if (it.id == id) it.movie != movie || it.name != name || it.year != year
                else it.movie == movie && it.name.equals(name, true) && it.year == year
            }) return false
        if (movie) return id == video && episodeName == null
        val point = MixPoint(season ?: return false, episode ?: return false)
        val addressed = if (season == 0) episode > 0 && video == "$id:0:$episode" else MixEpisode(video, point).addresses(id)
        return addressed && known.none {
            it != this && it.id == id && (it.video == video || it.season == season && it.episode == episode)
        }
    }
}

internal data class RepairTitle(val id: String, val name: String, val year: String?, val series: Boolean) {
    fun movie() = RepairTarget(id, name, year = year)
}

/** Downloads have no year. Enrich only when all known sources agree on one title and year. */
internal fun List<RepairTitle>.repairTitles() = groupBy { it.id }.values.mapNotNull { aliases ->
    val title = aliases.first()
    val years = aliases.mapNotNull { it.year }.distinct()
    if (years.size > 1 || aliases.any { it.series != title.series || it.name != title.name }) null
    else title.copy(year = years.singleOrNull())
}.groupBy { Triple(it.name.trim().lowercase(), it.year, it.series) }.values.mapNotNull { it.singleOrNull() }
    .sortedBy { it.name.lowercase() }

internal data class RepairCopy(val slot: String, val proof: String, val bytes: Long, val document: Boolean) {
    init { require(RecoveryInput.validDigest(slot) && RecoveryInput.validDigest(proof) && bytes > 0) }
}

internal data class RepairLink(val file: RepairCopy, val target: String, val previous: String? = null) {
    init {
        fun valid(value: String) = value.length == 128 && value.chunked(64).all(RecoveryInput::validDigest)
        require(valid(target) && previous != target && (previous == null || valid(previous)))
    }
}

internal enum class RepairState { READY, MISSING, REPLACED, RETIRED, RESELECT, UNAVAILABLE }

/** Viewer-local overlay. The original download, player identity, document grants and history never enter it. */
internal data class RepairBook(val links: List<RepairLink>) {
    init { require(links.size <= LIMIT && links.distinctBy { it.file.slot }.size == links.size) }

    fun link(file: RepairCopy) = links.singleOrNull { it.file == file }

    fun state(slot: String, current: RepairCopy?, retired: Boolean = false, unverifiedBytes: Long? = null): RepairState {
        val saved = links.singleOrNull { it.file.slot == slot }
        return when {
            retired -> RepairState.RETIRED
            unverifiedBytes != null -> if (saved != null && unverifiedBytes != saved.file.bytes)
                RepairState.REPLACED else RepairState.UNAVAILABLE
            current == null -> if (saved?.file?.document == true) RepairState.RESELECT else RepairState.MISSING
            current.slot != slot || saved != null && current != saved.file -> RepairState.REPLACED
            else -> RepairState.READY
        }
    }

    fun match(file: RepairCopy, target: RepairTarget, known: List<RepairTarget>): RepairBook? {
        val before = link(file)
        if (state(file.slot, file) != RepairState.READY || before?.target == target.key ||
            !target.admitted(known) || before == null && links.size == LIMIT) return null
        val next = RepairLink(file, target.key, before?.target)
        return RepairBook(if (before == null) links + next else links.map { if (it == before) next else it })
    }

    /** A stale link is private metadata only. Discarding it must never inspect or delete its replacement. */
    fun forget(before: RepairLink): RepairBook? = if (before in links) RepairBook(links - before) else null

    fun undo(file: RepairCopy, known: List<RepairTarget>): RepairBook? {
        val before = link(file) ?: return null
        val previous = before.previous ?: return RepairBook(links - before)
        if (known.singleOrNull { it.key == previous }?.admitted(known) != true) return null
        return RepairBook(links.map { if (it == before) RepairLink(file, previous) else it })
    }

    /** Moving a document needs both a user-chosen destination and every byte of the old copy. */
    fun reconnect(before: RepairLink, file: RepairCopy, known: List<RepairTarget>): RepairBook? {
        if (!before.file.document || before !in links || file.copy(slot = before.file.slot) != before.file ||
            links.any { it != before && it.file.slot == file.slot } ||
            known.singleOrNull { it.key == before.target }?.admitted(known) != true) return null
        return RepairBook(links.map { if (it == before) before.copy(file = file) else it })
    }

    /** Compare the displayed copy and the whole book. The writer repeats the comparison under its owner gate. */
    fun publish(next: RepairBook, expected: RepairCopy, current: () -> Boolean, observe: () -> RepairCopy?,
                load: () -> String?, write: (String) -> Boolean): Boolean =
        current() && observe() == expected && read(load()) == this && current() && write(next.encode())

    fun encode() = "v1" + links.joinToString("") {
        val file = it.file
        "\n${if (file.document) "d" else "m"}|${file.slot}|${file.proof}|${file.bytes}|${it.target}|${it.previous.orEmpty()}"
    }

    companion object {
        const val LIMIT = 256

        fun read(raw: String?): RepairBook {
            if (raw == null) return RepairBook(emptyList())
            require(raw.length in 2..(LIMIT * 420 + 2))
            val rows = raw.split('\n', limit = LIMIT + 2)
            require(rows.first() == "v1" && rows.size <= LIMIT + 1)
            return RepairBook(rows.drop(1).map { row ->
                val parts = row.split('|', limit = 7)
                require(parts.size == 6 && parts[0] in setOf("d", "m"))
                RepairLink(RepairCopy(parts[1], parts[2], parts[3].toLong(), parts[0] == "d"),
                    parts[4], parts[5].ifEmpty { null })
            }).also { require(it.encode() == raw) }
        }
    }
}

internal fun repairDocumentAllowed(authority: String?, id: String) =
    authority == "com.android.externalstorage.documents" && DownloadExport.allowedFolder(id) &&
        id.substringAfterLast('.').lowercase() in setOf("mp4", "mkv")

/** Read only the selected whole file through the provider handle. A name or equal size never proves a move. */
internal fun repairFingerprint(file: RecoveryFiles.Handle, current: () -> Boolean): String? {
    if (!current()) return null
    val before = file.stamp()
    if (!before.input() || before.size !in 12..RecoveryFiles.MAX_VIDEO) return null
    val hash = MessageDigest.getInstance("SHA-256")
    val buffer = ByteArray(256 * 1024)
    try {
        var position = 0L
        while (position < before.size) {
            if (!current()) return null
            val size = minOf(if (position < 12L) 12L - position else buffer.size.toLong(), before.size - position).toInt()
            val start = if (position < 12) position.toInt() else 0
            val count = file.readAt(position, buffer, start, size)
            if (count !in 1..size) return null
            position += count
            if (position == 12L && RecoveryInput.container(buffer) == null) return null
            hash.update(buffer, start, count)
        }
        return hash.digest().toHexString().takeIf { current() && file.stamp() == before }
    } finally { buffer.fill(0) }
}
