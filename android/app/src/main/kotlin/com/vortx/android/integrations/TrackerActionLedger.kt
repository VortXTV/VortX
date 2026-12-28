package com.vortx.android.integrations

import com.vortx.android.security.PersistentCredentialAvailability
import com.vortx.android.sync.ProviderRetryOutbox.Provider
import com.vortx.android.sync.SessionOwnerSnapshot
import java.util.UUID

/** Encrypted device-only duplicate vetoes. No request, title, score, token, or permission to send
 * is stored. Never evict unresolved work. A read may only reconcile an exact positive observation. */
internal object TrackerActionLedger {
    sealed interface Command
    class Inspect(val target: String? = null) : Command
    class Reserve(val target: String, val desired: String) : Command
    class Confirm(val marker: Marker, val observed: String) : Command
    class Marker(internal val row: String)
    class Status(val uncertain: Int, val marker: Marker?)
    class Access(private val scope: String = "", private val update: (Command, () -> Boolean) -> Status?) {
        fun apply(command: Command, current: () -> Boolean): Status? = update(command, current)
        fun activeKey(target: String) = ProviderSubmissionReceipt.digest(scope, target)
    }

    private const val LIMIT = 200
    private val format = Regex("[a-f0-9]{64}:[a-f0-9]{64}:[a-f0-9]{64}")

    fun apply(
        store: CredentialStoreAccess, account: SessionOwnerSnapshot.Account, profile: String,
        value: NativeProviderCredentials, provider: Provider, command: Command, current: () -> Boolean,
    ): Status? {
        if (!current() || profile.isBlank() || account.generation <= 0 ||
            value.scope != NativeProviderVault.scope(account)) return null
        val keys = NativeProviderCredentials.GROUPS[if (provider == Provider.TRAKT) 0 else 1]
        if (keys.any { value.value(it).isNullOrBlank() }) return null
        val events = keys.sorted().joinToString("|") { value.submissionNamespace(it) }
        val slot = "tracker.actions.v1." + ProviderSubmissionReceipt.digest(value.scope, account.generation, profile,
            provider.name, events)
        fun key(target: String) = ProviderSubmissionReceipt.digest(slot, target)
        fun outcome(id: String, desired: String) = ProviderSubmissionReceipt.digest(slot, id, desired)
        val snapshot = store.confirmedSnapshot(slot)
        if (!current() || snapshot.availability != PersistentCredentialAvailability.AVAILABLE || slot !in snapshot.values)
            return null
        val before = snapshot.values[slot]
        val rows = if (before == null) mutableListOf() else {
            if (before.length > LIMIT * 195) return null
            before.lines().toMutableList().takeIf { list ->
                list.size <= LIMIT && list.all(format::matches) && list.distinctBy { it.substringBefore(':') }.size == list.size
            } ?: return null
        }
        val marker = when (command) {
            is Inspect -> {
                val id = command.target?.let(::key)
                val match = rows.singleOrNull { it.substringBefore(':') == id }
                return Status(rows.size, match?.let(::Marker)).takeIf { current() }
            }
            is Reserve -> {
                val id = key(command.target)
                if (rows.size >= LIMIT || rows.any { it.substringBefore(':') == id }) return null
                val nonce = ProviderSubmissionReceipt.digest(UUID.randomUUID().toString())
                Marker(id + ":" + outcome(id, command.desired) + ":" + nonce).also { rows.add(it.row) }
            }
            is Confirm -> {
                val row = command.marker.row
                val id = row.substringBefore(':')
                if (row.substringAfter(':').substringBefore(':') != outcome(id, command.observed) || !rows.remove(row))
                    return null
                null
            }
        }
        val after = rows.takeIf { it.isNotEmpty() }?.joinToString("\n")
        if (!current() || !store.replaceConfirmed(mapOf(slot to before), mapOf(slot to after))) return null
        val check = store.confirmedSnapshot(slot)
        return Status(rows.size, marker).takeIf {
            current() && check.availability == PersistentCredentialAvailability.AVAILABLE &&
                slot in check.values && check.values[slot] == after
        }
    }
}
