package com.vortx.android.integrations

import java.security.MessageDigest
import org.json.JSONArray

/**
 * Short-lived duplicate veto, never a provider permission. Each line is an issue time and an opaque
 * digest. Reject an unexpectedly large, malformed or future-dated ledger instead of assuming absence.
 */
internal object ProviderSubmissionReceipt {
    private const val WINDOW_MS = 300_000L
    private const val MAX_ENTRIES = 128
    private val identifier = Regex("[a-f0-9]{64}")

    fun digest(vararg parts: Any?): String {
        val data = JSONArray().also { array -> parts.forEach { array.put(it) } }.toString()
        return MessageDigest.getInstance("SHA-256").digest(data.toByteArray()).joinToString("") { "%02x".format(it) }
    }

    fun reserve(before: String?, now: Long, installationEvent: String, owner: String, profile: String,
                service: String, release: String): String? {
        if (now <= 0L || !identifier.matches(release)) return null
        val id = digest(installationEvent, owner, profile, service, release)
        val kept = mutableListOf<String>()
        if (before != null) {
            if (before.length > 12_000 || !before.startsWith("1\n")) return null
            val lines = before.drop(2).lines()
            if (lines.size > MAX_ENTRIES) return null
            val seen = mutableSetOf<String>()
            for (line in lines) {
                val issued = line.substringBefore(':').toLongOrNull() ?: return null
                val previous = line.substringAfter(':')
                if (issued !in 1..now || !identifier.matches(previous) || !seen.add(previous)) return null
                if (now - issued >= WINDOW_MS) continue
                if (id == previous) return null
                kept.add(line)
            }
        }
        if (kept.size >= MAX_ENTRIES) return null
        kept.add("$now:$id")
        return kept.joinToString("\n", prefix = "1\n")
    }
}
