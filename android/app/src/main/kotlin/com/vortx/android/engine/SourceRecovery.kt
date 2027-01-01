package com.vortx.android.engine

import com.vortx.android.model.MetaDetail
import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.nzb.NzbSearch
import com.vortx.android.player.PlaybackOwnerToken
import org.json.JSONObject

/** Opaque identity, including for installations with identical display names. No route or diagnostic text. */
internal class SourceFailure(val name: String?, val number: Int, val indexer: Boolean)

internal class SourceLookupFailed(val publication: String, reason: String) : IllegalStateException(reason)

/** Immutable admission from a settled foreground list. Keep provider records out of Compose. */
internal class SourceRecovery private constructor(
    val viewer: PlaybackOwnerToken,
    val detail: MetaDetail?,
    val search: NzbSearch?,
    val order: Map<String, Int>,
    val targets: MutableMap<SourceFailure, Target>,
    var remainingBytes: Long,
    val playing: Map<SourceInstallation, Target.Addon>,
) {
    sealed interface Target {
        class Addon(val leg: NativeProviderLeg, val installation: SourceInstallation) : Target
        class Indexer(val failure: NzbSearchFailure) : Target
    }

    var busy = false

    companion object {
        fun capture(
            viewer: PlaybackOwnerToken, detail: MetaDetail?, search: NzbSearch?, direct: NzbSourceAggregation,
            addons: List<VortxResourceAddon>, pages: List<VortxResourceSnapshot>,
            withheld: Set<String>, batch: VortxResourceProjection.SourceBatch,
            rememberPlaying: Boolean = false,
            installation: (VortxResourceAddon) -> SourceInstallation,
        ): SourceRecovery? {
            val replies = pages.filter { it.request.resource == VortxResourceRequest.Resource.STREAM }
            val byAddon = replies.associateBy { it.sourceUrls.keys.singleOrNull() }
            val failed = linkedMapOf<SourceFailure, Target>()
            val playing = mutableMapOf<SourceInstallation, Target.Addon>()
            for ((slot, addon) in addons.withIndex()) {
                if (addon.id in withheld) continue
                // An exception before a receipt leaves no page. An empty ready page is a successful lookup.
                val page = byAddon[addon.id]
                val request = batch.streamRequest(addon)
                if (page != null) {
                    val answer = page.groups.singleOrNull() ?: continue
                    if (page.request != request || answer.addonId != addon.id ||
                        page.sourceUrls[addon.id] != addon.transportUrl) continue
                    if (rememberPlaying && answer.status == "ready") {
                        val installed = installation(addon)
                        playing[installed] = Target.Addon(NativeProviderLeg(request, addon), installed)
                        continue
                    }
                    if (answer.status !in setOf("error", "timeout") ||
                        answer.errorCode in setOf("unsupported_resource", "invalid_request", "invalid_source",
                            "response_budget_exceeded", "body_too_large")) continue
                }
                val name = addon.manifestJson?.let { runCatching { JSONObject(it).opt("name") as? String }.getOrNull() }
                failed[SourceFailure(label(name), slot + 1, false)] =
                    Target.Addon(NativeProviderLeg(request, addon), installation(addon))
            }
            if (search != null) for (failure in direct.failures) {
                val position = direct.order.indexOf("nzbindexer:${failure.id}")
                if (position >= 0) failed[SourceFailure(label(failure.name), position + 1, true)] = Target.Indexer(failure)
            }
            if (failed.isEmpty() && playing.isEmpty()) return null
            val order = (addons.map { it.transportUrl } + direct.order).withIndex().associate { it.value to it.index }
            val used = replies.sumOf { page -> page.groups.sumOf { if (it.status == "ready") it.contentBytes ?: 0L else 0L } }
            return SourceRecovery(viewer, detail, search, order, failed, NATIVE_RESOURCE_RESULT_BYTES - used, playing)
        }

        private val opaqueToken = Regex("[a-zA-Z0-9_-]{24}")
        private val privateField = Regex(
            "bearer|authorization|authkey|apikey|datakey|credentials?|cookie|password|passwd|passkey|token|secret|sessionid|пароль|токен",
        )

        private fun label(value: String?) = value?.trim()?.takeIf { name ->
            name.length in 1..48 && name.all { it.isLetterOrDigit() || it in " -_+()&" } &&
                !opaqueToken.containsMatchIn(name) && !privateField.containsMatchIn(name.filter(Char::isLetterOrDigit).lowercase())
        }
    }
}

/** Insert one successful reply in its installation slot. Existing rows retain their tokens and badges. */
internal fun recoveredGroups(existing: List<StreamGroup>, addition: StreamGroup?, order: Map<String, Int>): List<StreamGroup> {
    if (addition == null || addition.streams.isEmpty()) return existing
    val position = order.getValue(addition.base)
    val same = existing.indexOfFirst { it.base == addition.base }
    val result = existing.toMutableList()
    if (same >= 0) {
        val before = result[same]
        result[same] = before.copy(streams = before.streams + addition.streams)
    } else {
        val index = existing.indexOfFirst { (order[it.base] ?: Int.MAX_VALUE) > position }
        result.add(if (index < 0) existing.size else index, addition)
    }
    return result
}

/** Preserve a late cache decoration without letting it overwrite a newer, recovered provider. */
internal fun keepSourceDecorations(groups: List<StreamGroup>, decorated: List<StreamGroup>): List<StreamGroup> {
    val tokens = mutableMapOf<String, StreamSource>()
    for (group in decorated) for (row in group.streams) {
        if (row.accountConfirmedCacheRevision != null) row.nativePlaybackToken?.let { tokens[it] = row }
    }
    if (tokens.isEmpty()) return groups
    return groups.map { group ->
        if (group.streams.none { it.nativePlaybackToken in tokens }) group
        else group.copy(streams = group.streams.map { tokens[it.nativePlaybackToken] ?: it })
    }
}
