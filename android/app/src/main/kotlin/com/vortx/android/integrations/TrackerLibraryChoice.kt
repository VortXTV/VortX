package com.vortx.android.integrations

import com.vortx.android.model.MediaType
import com.vortx.android.sync.ProviderRetryOutbox.Provider
import com.vortx.android.sync.SessionOwnerSnapshot
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.asContextElement
import kotlinx.coroutines.withContext

/** Exactly the services shown for one library action. No credential is read in the repository's
 * commit callback. Its synchronous handoff captures this choice before any predecessor wait. */
internal class TrackerLibraryChoice(
    val account: SessionOwnerSnapshot.Account, private val type: MediaType, private val id: String,
    private val add: Boolean, displayed: Map<Provider, Long>, val current: () -> Boolean,
) {
    private val claimed = AtomicBoolean()
    private val routes = displayed.filter { (provider, epoch) ->
        epoch > 0 && (provider == Provider.TRAKT || add && provider == Provider.SIMKL)
    }
    fun claim(owner: SessionOwnerSnapshot.Account, kind: MediaType, title: String, adding: Boolean) =
        account == owner && kind == type && title == id && adding == add && routes.isNotEmpty() &&
            current() && claimed.compareAndSet(false, true)

    fun epoch(provider: Provider): Long? = routes[provider]?.takeIf { current() }

    companion object {
        // The repository callback is synchronous, but callers may move between dispatchers.
        // An unlabelled action, import or ordinary library update carries no mirror permission.
        private val selection = ThreadLocal<TrackerLibraryChoice?>()
        fun atCommit(): TrackerLibraryChoice? = selection.get()
        suspend fun <T> run(choice: TrackerLibraryChoice?, work: suspend () -> T): T =
            withContext(selection.asContextElement(choice)) { work() }
    }
}
