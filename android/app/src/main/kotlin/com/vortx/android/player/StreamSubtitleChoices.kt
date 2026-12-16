package com.vortx.android.player

import com.vortx.android.data.AddonManagementSnapshot
import com.vortx.android.model.InstalledAddon
import com.vortx.android.model.StreamSubtitle
import com.vortx.android.player.subtitles.SubtitleTimingMemory
import java.net.URI

/** Manual choices on one admitted direct file. Never part of the preloaded or transferable tracks. */
internal object StreamSubtitleChoices {
    private fun installation(file: StreamSubtitle, installed: List<InstalledAddon>): InstalledAddon? =
        installed.singleOrNull { StreamSubtitle.installation(it.transportUrl) == file.installation }
            ?.takeIf { !it.isDisabled && (it.providesStreams || it.providesMeta) }
            ?.takeIf { addon ->
                val uri = runCatching { URI(addon.transportUrl) }.getOrNull()
                uri != null && uri.scheme.equals("https", true) && uri.host != null && uri.rawUserInfo == null
            }

    // Local metadata may finish loading while an alternate source is being resolved.
    // Keep it for the current picture and decide visibility again on every menu and tap.
    fun inventory(state: PlayerSourceSwitchState, installed: List<InstalledAddon>, forcedLabel: String): List<AddonSubtitle> {
        val row = state.currentSource ?: return emptyList()
        val first = row.streamSubtitles.firstOrNull() ?: return emptyList()
        val media = state.playable
        if (row.sourceInstallation == null || row.nativePlaybackToken.isNullOrBlank() ||
            row.url != media.url || row.isMediaServer || row.isTorrent || row.isUsenet || row.communityJsTransport ||
            media.isLive || media.isTrailer || media.isTorrent || media.communityJsTransport ||
            media.headers.isNotEmpty() || media.userAgent != null || media.audioUrl != null ||
            media.viaStreamingServer || media.playbackLease != null || media.downloadedPlaybackAdmission != null ||
            !media.providerIsCurrent()) return emptyList()
        val addon = installation(first, installed) ?: return emptyList()
        val counts = row.streamSubtitles.groupingBy { it.lang.lowercase() }.eachCount()
        val seen = mutableMapOf<String, Int>()
        val titles = mutableMapOf<Pair<String, String>, Int>()
        return row.streamSubtitles.mapNotNull { file ->
            if (file.installation != first.installation) return@mapNotNull null
            val language = file.lang.lowercase()
            val number = (seen[language] ?: 0) + 1
            seen[language] = number
            val label = file.label ?: when {
                file.forced -> forcedLabel
                counts[language] != 1 -> "#$number"
                else -> null
            }
            val title = label?.let { name ->
                val key = language to name
                val ordinal = (titles[key] ?: 0) + 1
                titles[key] = ordinal
                if (ordinal == 1) name else name + " #" + ordinal
            }
            AddonSubtitle(file.id, file.url, file.lang, addon.name, title, addon.transportUrl,
                forced = file.forced, streamAttachment = file)
        }
    }

    fun menu(state: PlayerSourceSwitchState, offered: List<AddonSubtitle>, indexed: List<AddonSubtitle>): List<AddonSubtitle> {
        if (offered.isEmpty() || state.isSwitching) return indexed
        val files = state.currentSource?.streamSubtitles ?: return indexed
        val urls = indexed.mapTo(mutableSetOf()) { it.url }
        val ids = indexed.mapTo(mutableSetOf()) { it.originalInstalledBase to it.id }
        return offered.filter { row ->
            row.url !in urls && (row.originalInstalledBase to row.id) !in ids && files.any { it === row.streamAttachment }
        } + indexed
    }

    // A later indexed file at the same URL must not inherit transfer authority from a stream pick.
    fun timingKey(sub: AddonSubtitle): String? {
        val file = sub.streamAttachment ?: return SubtitleTimingMemory.addonSubtitleKey(sub.url)
        return SubtitleTimingMemory.addonSubtitleKey("stream\u0000${file.installation}\u0000${file.url}")
    }

    fun matchesFile(sub: AddonSubtitle): Boolean {
        val file = sub.streamAttachment ?: return false
        val base = sub.originalInstalledBase ?: return false
        return sub.actualFinalIndexUri == null && sub.id == file.id && sub.url == file.url &&
            sub.lang == file.lang && sub.forced == file.forced && StreamSubtitle.installation(base) == file.installation
    }

    class Selection(
        private val current: () -> PlayerSourceSwitchState,
        private val owns: (PlayerSourceSwitchState) -> Boolean,
    ) : () -> Boolean {
        override fun invoke(): Boolean = current().let { !it.isSwitching && owns(it) }

        // A pending replacement can fail. Its old picture still owns the already drawn cues,
        // but no new file read, preparation, or mount may use this weaker display check.
        fun retainsDisplay(): Boolean = owns(current())
    }

    /** The installed list is read locally on the tap. A later install cannot renew this selection. */
    fun permit(sub: AddonSubtitle, state: PlayerSourceSwitchState, snapshot: AddonManagementSnapshot,
               current: () -> PlayerSourceSwitchState, retainsOwner: () -> Boolean,
               adultLocalViewer: () -> Boolean): Selection? {
        val file = sub.streamAttachment ?: return null
        if (!matchesFile(sub) || state.currentSource?.streamSubtitles?.none { it === file } != false ||
            installation(file, snapshot.addons)?.transportUrl != sub.originalInstalledBase ||
            !snapshot.publishIfCurrent {}) return null
        return Selection(current) { now ->
            now.sessionKey == state.sessionKey && now.currentSource === state.currentSource &&
                now.playable === state.playable && adultLocalViewer() && now.playable.providerIsCurrent() &&
                retainsOwner()
        }
    }
}
