package com.vortx.android.player.queue

import android.content.Context
import com.vortx.android.data.CatalogRepository
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.home.continueWatchingOwnerIsKnown
import com.vortx.android.model.Catalog
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.episodes.EpisodeBook
import com.vortx.android.ui.episodes.EpisodeBookStore
import com.vortx.android.ui.episodes.EpisodeKey
import com.vortx.android.ui.episodes.episodeBookChanges
import com.vortx.android.ui.episodes.episodeDigest
import com.vortx.android.ui.viewmodel.detailPrimaryEpisode
import java.io.File
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** Local, off-main policy checks only. The original catalog objects remain the playback targets. */
internal object PlaybackQueuePolicy {
    fun visible(repo: CatalogRepository, root: File, owner: ContinueWatchingOwner, items: List<MetaItem>) = runCatching {
        check(owner.profileId.isNotBlank() && continueWatchingOwnerIsKnown(owner, owner.profileId))
        val revision = episodeBookChanges.value
        val admitted = repo.admitClientHomeRows(
            listOf(Catalog("playback-queue", "Playback queue", items)), owner,
        ).getOrThrow().flatMap { it.items }
        val visible = if (owner.principal.startsWith("account.") && admitted.any { it.preferredEpisode != null }) {
            val book = EpisodeBookStore(root, owner.principal.removePrefix("account."), owner.profileId).readSnapshot()
            admitted.filter { shown(it, book) }
        } else admitted
        check(episodeBookChanges.value == revision && repo.continueWatchingOwner() == owner)
        visible
    }

    /** Read local episode rules off Main, then prove the original selection again before persisting. */
    suspend fun addFromDetail(
        context: Context,
        repo: CatalogRepository,
        queue: PlaybackQueueStore,
        owner: ContinueWatchingOwner,
        detail: MetaDetail,
        episode: Episode?,
        selected: String?,
        playNext: Boolean,
        current: () -> Boolean,
    ): Boolean {
        val item = PlaybackQueueAcceptedTarget.fromDetail(detail, episode, selected) ?: return false
        val revision = episodeBookChanges.value
        if (!current()) return false
        val allowed = withContext(Dispatchers.IO) {
            visible(repo, context.noBackupFilesDir, owner, listOf(item)).getOrNull() == listOf(item)
        }
        // The provider digest is admission evidence, never part of the persisted catalogue identity.
        return allowed && revision == episodeBookChanges.value && current() &&
            queue.add(owner, item.copy(liveSource = null), playNext)
    }

    /** A queued route must pass the same profile and exact episode checks before opening any sources. */
    fun openingCheck(
        context: Context,
        repo: CatalogRepository,
        queue: PlaybackQueueStore?,
        token: PlaybackQueueToken,
    ): suspend (MetaDetail) -> Boolean = { detail ->
        withContext(Dispatchers.IO) {
            val original = token.entry.item
            if (queue == null || !queue.accepts(token) || !PlaybackQueueAcceptedTarget.canOpen(original, detail)) {
                return@withContext false
            }
            val item = if (original.type == MediaType.SERIES && original.preferredEpisode == null) {
                val primary = detailPrimaryEpisode(detail)?.first ?: return@withContext false
                PlaybackQueueAcceptedTarget.fromDetail(detail, primary, primary.id) ?: return@withContext false
            } else original.copy(liveAliases = detail.liveAliases, liveSource = detail.liveSource)
            visible(repo, context.noBackupFilesDir, token.owner, listOf(item)).getOrNull() == listOf(item) &&
                queue.accepts(token)
        }
    }

    fun shown(item: MetaItem, book: EpisodeBook): Boolean {
        val episode = item.preferredEpisode ?: return true
        if (book.labels.isEmpty()) return true
        val key = EpisodeKey(episodeDigest(item.id), episode.season, episode.episode, absolute = false)
        return book.rule(book.labels[key])?.hide != true &&
            book.rule(book.labels[key.copy(absolute = true)])?.hide != true
    }
}
