package com.vortx.android.usenet

import java.io.File

/** A device-local request for one cold start. Only fingerprints and a time go to disk. */
internal class ProtectedLaunchChoice(
    private val marker: File,
    private val supported: (Int) -> Boolean,
    private val now: () -> Long = System::currentTimeMillis,
) {
    class Grant(private val viewer: String, private val policy: String) {
        fun matches(current: String?, selected: NativeNzbInputs.RestrictedSaved) =
            current == viewer && selected.fingerprint == policy
    }

    private fun read(consume: Boolean): Grant? = runCatching {
        if (!marker.isFile || marker.length() !in 1..160) return null
        val fields = marker.readText().split('\n')
        if (consume && !marker.delete()) return null
        if (fields.size != 4 || !hash.matches(fields[2]) || !hash.matches(fields[3])) return null
        val created = fields[0].toLongOrNull() ?: return null
        val required = fields[1].toIntOrNull() ?: return null
        if (created <= 0L || now() - created !in 0 until 12 * 60 * 60_000L ||
            required !in setOf(1, 3) || (consume && !supported(required))) return null
        Grant(fields[2], fields[3])
    }.getOrNull()

    @Synchronized fun consume() = read(true)

    @Synchronized fun queued(viewer: String, policy: NativeNzbInputs.RestrictedSaved) =
        read(false)?.matches(viewer, policy) == true

    @Synchronized fun cancel(viewer: String, policy: NativeNzbInputs.RestrictedSaved) =
        queued(viewer, policy) && runCatching { marker.delete() }.getOrDefault(false)

    @Synchronized fun request(viewer: String, policy: NativeNzbInputs.RestrictedSaved, current: () -> Boolean) =
        runCatching {
            val required = policy.requiredFlags
            if (!hash.matches(viewer) || !current() || !supported(required)) return@runCatching false
            val temp = File.createTempFile("launch", null, marker.parentFile)
            try {
                temp.writeText("${now()}\n$required\n$viewer\n${policy.fingerprint}")
                if (!current() || !temp.renameTo(marker)) false
                else if (current()) true
                else { marker.delete(); false }
            } finally { temp.delete() }
        }.getOrDefault(false)

    private companion object { val hash = Regex("[a-f0-9]{64}") }
}
