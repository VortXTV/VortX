package com.vortx.android.integrations

import com.vortx.android.mediaserver.JellyfinProgress
import com.vortx.android.model.PlaybackContext
import com.vortx.android.security.PersistentCredentialAvailability

/** The two pause records have no shared clock. Only the viewer can bind a title percentage to this cut. */
internal class ResumeDecision private constructor(
    val profile: String,
    private val cut: String,
    private val observations: String,
) {
    enum class Source { JELLYFIN, TRAKT }
    class Review internal constructor(internal val proof: String, val choice: Source?)
    class Change(val reviewed: Review, val choice: Source?)
    fun interface Access {
        fun resolve(pair: ResumeDecision, change: Change?, current: () -> Boolean): Review?
    }

    companion object {
        private val hash = Regex("[a-f0-9]{64}")
        private val row = Regex("[a-f0-9]{64}:[a-f0-9]{64}:(JELLYFIN|TRAKT)")
        private const val LIMIT = 64

        fun match(context: PlaybackContext, file: String, durationMs: Long, server: JellyfinProgress,
                  tracker: TraktPersonal.Pause): ResumeDecision? {
            val profile = context.owner.profileId
            if (!context.owner.usesEngineHistory || profile.isBlank() || !hash.matches(file) ||
                !server.exactTitle || server.watched || server.positionMs !in 1L until durationMs ||
                tracker.positionMs !in 1L until durationMs || tracker.positionMs == server.positionMs) return null
            val played = server.lastPlayed ?: return null
            val transfer = tracker.playbackId?.takeIf { it > 0 } ?: return null
            val cut = ProviderSubmissionReceipt.digest(file, context.type, context.contentId, context.videoId, durationMs)
            // Both services can move a pause without changing the whole millisecond shown by the player.
            val observations = ProviderSubmissionReceipt.digest(played.toString(), server.positionMs, server.positionTicks,
                transfer, tracker.pausedAt.toString(), tracker.positionMs, tracker.progress)
            return ResumeDecision(profile, cut, observations)
        }
    }

    // Device-only encrypted storage. No URL, title, account ID, playback position or token goes on disk.
    // The receipt only selects a suggestion after fresh authenticated reads. It cannot authorise a seek.
    fun resolve(secure: CredentialStoreAccess, account: String, events: String, change: Change?,
                current: () -> Boolean): Review? {
        if (!current()) return null
        val slot = "resume.choices.v1." + ProviderSubmissionReceipt.digest(account, profile)
        val key = ProviderSubmissionReceipt.digest(slot, events, cut)
        val snapshot = secure.confirmedSnapshot(slot)
        if (snapshot.availability != PersistentCredentialAvailability.AVAILABLE || slot !in snapshot.values) return null
        val before = snapshot.values[slot]
        val rows = if (before == null) emptyList() else {
            if (before.length > LIMIT * 144) return null
            before.lines().takeIf { lines ->
                lines.size <= LIMIT && lines.all(row::matches) && lines.distinctBy { it.substringBefore(':') }.size == lines.size
            } ?: return null
        }
        val previous = rows.singleOrNull { it.startsWith(key) }
        fun review(line: String?): Review {
            val choice = line?.takeIf { it.startsWith(key + ":" + observations + ":") }
                ?.let { Source.valueOf(it.substringAfterLast(':')) }
            return Review(ProviderSubmissionReceipt.digest(key, observations, line), choice)
        }
        if (change == null) return review(previous).takeIf { current() }
        if (change.reviewed.proof != review(previous).proof || !current()) return null
        val next = change.choice?.let { key + ":" + observations + ":" + it.name }
        val updated = (rows.filterNot { it == previous } + listOfNotNull(next)).takeLast(LIMIT)
        val after = updated.takeIf { it.isNotEmpty() }?.joinToString("\n")
        if (!current() || !secure.replaceConfirmed(mapOf(slot to before), mapOf(slot to after))) return null
        val verified = secure.confirmedSnapshot(slot)
        return review(next).takeIf {
            verified.availability == PersistentCredentialAvailability.AVAILABLE &&
                slot in verified.values && verified.values[slot] == after && current()
        }
    }
}
