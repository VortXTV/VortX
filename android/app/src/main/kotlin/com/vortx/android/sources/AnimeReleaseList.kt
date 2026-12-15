package com.vortx.android.sources

import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import java.security.MessageDigest
import java.util.IdentityHashMap

private const val TITLE = """(?:tt[0-9]{1,12}|(?:kitsu|anidb|anilist|mal|tmdb|tvdb):[1-9][0-9]{0,11})"""
private val titleId = Regex(TITLE)
private val targetId = Regex("""movie $TITLE|series (?:$TITLE:(?:0|[1-9][0-9]{0,4}):[1-9][0-9]{0,5}|kitsu:[1-9][0-9]{0,11}:[1-9][0-9]{0,5})""")
private val infoHash = Regex("[a-fA-F0-9]{40}")
private val credit = Regex("[A-Za-z][A-Za-z0-9 -]{1,31}")
private val digest = Regex("[0-9a-f]{64}")
private fun hash(text: String) = MessageDigest.getInstance("SHA-256").digest(text.toByteArray()).toHexString()

internal fun animeViewerKey(owner: String, profile: String, slot: String = ""): String =
    hash("anime-v1|${owner.length}:$owner${profile.length}:$profile$slot")

/** Both cache decorations copy rows in place. Never use an ID or hash lookup to recover lost evidence. */
internal fun retainIndexedTorrentEvidence(
    raw: List<StreamGroup>,
    decorated: List<StreamGroup>,
    marker: String,
    suffix: String,
) {
    if (raw.size != decorated.size) return
    decorated.forEachIndexed { i, group ->
        val before = raw[i]
        if (before === group || before.base != group.base || before.addon != group.addon ||
            before.streams.size != group.streams.size) return@forEachIndexed
        for ((j, row) in group.streams.withIndex()) {
            val original = before.streams[j]
            if (row === original || original.indexedTorrentEvidence == null) continue
            val tagged = row.id == original.id + suffix
            val expected = original.copy(
                id = if (tagged) row.id else original.id,
                description = if (tagged) original.description?.let { "$it · $marker" } ?: marker else original.description,
                accountConfirmedCacheRevision = row.accountConfirmedCacheRevision,
            )
            if (expected == row) row.withIndexedTorrentEvidence(original)
        }
    }
}

/** Only title-bound episode IDs verified against this detail can match. Never derive an episode from release text. */
internal fun animeReleaseTarget(detail: MetaDetail, selected: String?): String? {
    val id = detail.id
    if (!titleId.matches(id) || detail.hasEpisodeChoices) return null
    when (detail.type) {
        MediaType.MOVIE -> return "movie $id".takeIf { (selected == null || selected == id) && detail.videos.isEmpty() }
        MediaType.SERIES -> {
            val episode = detail.videos.singleOrNull { it.id == selected } ?: return null
            val numbered = "$id:${episode.season}:${episode.episode}"
            val absolute = id.startsWith("kitsu:") && episode.season == 1 && selected == "$id:${episode.episode}"
            return "series $selected".takeIf { (selected == numbered || absolute) && targetId.matches(it) }
        }
        else -> return null
    }
}

/** An explicitly supplied anime list. The title, episode and torrent identifiers never go to storage. */
internal data class AnimeReleaseList(val source: String, val entries: Set<String>, val enabled: Boolean) {
    override fun toString() = "AnimeReleaseList(${entries.size})"
    fun encode() = listOf(if (enabled) "on" else "off", source).plus(entries).joinToString("\n")

    companion object {
        val EMPTY = AnimeReleaseList("", emptySet(), false)
        const val MAX_CHARS = 16_384
        const val MAX_ROWS = 512

        fun parse(input: String): AnimeReleaseList? {
            if (input.length > MAX_CHARS) return null
            val lines = input.replace("\r\n", "\n").trimEnd('\n').split('\n', limit = 102)
            val name = lines.first()
            if (lines.size !in 2..101 || !credit.matches(name) || name != name.trim()) return null
            val entries = linkedSetOf<String>()
            for (line in lines.drop(1)) {
                val fields = line.split(' ', limit = 5)
                if (fields.size != 4) return null
                val (type, id, torrent, index) = fields
                val number = index.toIntOrNull() ?: return null
                if (!targetId.matches("$type $id") || !infoHash.matches(torrent) || number < 0 || number.toString() != index ||
                    !entries.add(hash("$type $id ${torrent.lowercase()} $number"))) return null
            }
            return AnimeReleaseList(name, entries, true)
        }

        fun decode(raw: String): AnimeReleaseList? {
            if (raw.length > MAX_CHARS) return null
            val fields = raw.split('\n', limit = 103)
            if (fields.size !in 3..102 || fields[0] !in listOf("on", "off") ||
                !credit.matches(fields[1]) || fields[1] != fields[1].trim()) return null
            val entries = fields.drop(2).toSet()
            if (entries.size != fields.size - 2 || entries.any { !digest.matches(it) }) return null
            return AnimeReleaseList(fields[1], entries, fields[0] == "on")
        }
    }

    fun matches(target: String, groups: List<StreamGroup>): AnimeReleaseMatches {
        // A row without evidence may compare equal to a row with evidence. Never borrow its mark.
        val rows = IdentityHashMap<StreamSource, Boolean>()
        if (enabled) for (row in groups.asSequence().flatMap { it.streams }.take(MAX_ROWS)) {
            val index = row.indexedTorrentEvidence ?: continue
            val torrent = row.infoHash ?: continue
            if (!row.isTorrent || row.isMediaServer || row.url != null || row.externalUrl != null || row.ytId != null ||
                row.isUsenet || row.fileMustInclude != null || !infoHash.matches(torrent) || StreamRanking.isNonVideo(row)) continue
            rows[row] = hash("$target ${torrent.lowercase()} $index") in entries
        }
        return AnimeReleaseMatches(source, rows)
    }
}

/** Presentation only, inside one filtered group. Non-torrent and unknown slots never move. */
internal class AnimeReleaseMatches(private val source: String, private val rows: IdentityHashMap<StreamSource, Boolean>) {
    val count = rows.values.count { it }
    fun label(row: StreamSource): String? = if (rows[row] == true) "Anime · $source" else null

    fun order(input: List<StreamSource>, sort: String, pinned: Boolean, useAddonOrder: Boolean): List<StreamSource> {
        if (count == 0 || sort != "best" || pinned || useAddonOrder) return input
        val (preferred, rest) = input.filter { rows.containsKey(it) }.partition { rows[it] == true }
        if (preferred.isEmpty() || rest.isEmpty()) return input
        val ordered = (preferred + rest).iterator()
        return input.map { if (rows.containsKey(it)) ordered.next() else it }
    }
}

/** A held press belongs to this exact row in its composition slot, even for equal IDs or files. */
internal class SourcePressKey(private val source: StreamSource) {
    override fun equals(other: Any?) = other is SourcePressKey && source === other.source
    override fun hashCode() = System.identityHashCode(source)
}
