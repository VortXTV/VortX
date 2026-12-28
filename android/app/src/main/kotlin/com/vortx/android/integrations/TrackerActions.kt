package com.vortx.android.integrations

import com.vortx.android.account.providerWatchlistUrl
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.sync.ProviderRetryOutbox.Provider
import com.vortx.android.sync.SessionOwnerSnapshot
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject

internal object TrackerActions {
    private val active = ConcurrentHashMap.newKeySet<String>()

    class Drop internal constructor(val body: String, val target: String) {
        fun confirmed(status: Int, response: String) = ProviderWatchlistReceipt.confirmsDrop(body, status, response)
    }

    fun dropTarget(detail: MetaDetail): Drop? {
        if (detail.type != MediaType.SERIES || detail.liveEvidence || detail.hasEpisodeChoices) return null
        val title = TraktPersonal.title(detail.type, detail.id) ?: return null
        val row = JSONObject().put("ids", title.ids()).put("to", "dropped")
        return Drop(JSONObject().put("shows", JSONArray().put(row)).toString(), title.receiptKey)
    }

    /** Only a deliberate, confirmed status change. Use the existing SIMKL list operation and
     * one-shot credential gate. No playback event, watchlist removal or history mutation. */
    suspend fun drop(
        account: SessionOwnerSnapshot.Account, profile: String, epoch: Long, drop: Drop, current: () -> Boolean,
    ): TraktPersonal.Result = withContext(Dispatchers.IO) {
        if (!SIMKLAuth.isConfigured || !current()) return@withContext TraktPersonal.Blocked
        val credential = SIMKLAuth.validWatchlistCredential(account, epoch) ?: return@withContext TraktPersonal.Blocked
        val access = NativeProviderAccess.trackerActions(account, profile, epoch, Provider.SIMKL)
        perform(access, drop.target, "dropped", current) {
            val response = ProviderMirrorTransport.postPlayback(credential.operation,
                { current() && credential.matches() }, providerWatchlistUrl(ProviderWatchlistReceipt.Operation.SIMKL_ADD),
                SIMKLAuth.authHeaders(credential.bearer), drop.body)
            if (response != null && current() && credential.operation.isCurrent() && credential.matches() &&
                drop.confirmed(response.status, response.body)) TraktPersonal.Saved
            else TraktPersonal.Unavailable
        }
    }

    /** A confirmed conflict did not create this check-in. A separate confirmation is required to
     * replace it. A lost response or an interrupted replacement must never prompt another send. */
    suspend fun checkIn(
        access: TrackerActionLedger.Access, target: TraktManualCheckInPolicy.Target, current: () -> Boolean,
        send: suspend ((String) -> Unit) -> TraktCheckIn.Result,
    ): TraktCheckIn.Result? = withContext(Dispatchers.IO) {
        val id = when (target) {
            is TraktManualCheckInPolicy.Target.Movie -> "checkin|movie|${target.id}"
            is TraktManualCheckInPolicy.Target.EpisodeTarget -> "checkin|show|${target.id}|${target.season}|${target.episode}"
        }
        val marker = access.apply(TrackerActionLedger.Reserve(id, "checkin"), current)?.marker ?: return@withContext null
        currentCoroutineContext().ensureActive()
        if (!current()) return@withContext null
        var receipt: String? = null
        val reply = send { receipt = it }
        currentCoroutineContext().ensureActive()
        if (!current()) return@withContext null
        if (TraktManualCheckInPolicy.confirmed(target, reply.status, receipt) &&
            access.apply(TrackerActionLedger.Confirm(marker, "checkin"), current) != null) reply
        else TraktCheckIn.Result(null, reply.previousRemoved)
    }

    /** A missing response, cancellation or lost lease leaves the local veto intact. An explicit
     * rating read can resolve an exact score, never a missing row or an inferred removal. */
    suspend fun perform(
        access: TrackerActionLedger.Access, target: String, desired: String?, current: () -> Boolean,
        submit: suspend () -> TraktPersonal.Result,
    ): TraktPersonal.Result = withContext(Dispatchers.IO) {
        val key = access.activeKey(target)
        if (!current() || !active.add(key)) return@withContext TraktPersonal.Blocked
        try {
            val initial = access.apply(TrackerActionLedger.Inspect(target), current)
                ?: return@withContext TraktPersonal.Blocked
            val marker = if (desired == null) initial.marker else {
                if (initial.marker != null) return@withContext TraktPersonal.Uncertain
                access.apply(TrackerActionLedger.Reserve(target, desired), current)?.marker
                    ?: return@withContext TraktPersonal.Blocked
            }
            currentCoroutineContext().ensureActive()
            if (!current()) return@withContext TraktPersonal.Blocked
            val result = try { submit() }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { TraktPersonal.Unavailable }
            currentCoroutineContext().ensureActive()
            if (!current()) return@withContext TraktPersonal.Blocked
            if (marker == null) return@withContext result
            val observed = when {
                desired == null && result is TraktPersonal.Rating -> "rating:${result.score}"
                desired == "remove" && result == TraktPersonal.Removed -> desired
                desired != null && desired != "remove" && result == TraktPersonal.Saved -> desired
                else -> null
            }
            if (observed != null && access.apply(TrackerActionLedger.Confirm(marker, observed), current) != null)
                result else TraktPersonal.Uncertain
        } finally { active.remove(key) }
    }
}
