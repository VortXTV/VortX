package com.vortx.android.nzb

import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.SourceMeasurement
import com.vortx.android.model.StreamSource
import com.vortx.android.usenet.UsenetReleaseMemory
import java.time.ZonedDateTime
import java.time.format.DateTimeFormatter

/** Numeric observations only. Retry-After is a wait for a request, never a quota reset. */
internal data class NzbQuota(val remaining: Int?, val limit: Int?, val resetAt: Long?, val retryAt: Long?) {
    companion object {
        fun read(status: Int, nowSeconds: Long = System.currentTimeMillis() / 1_000, header: (String) -> String?): NzbQuota? {
            fun field(key: String) = header(key)?.takeIf { it.length <= 64 }?.trim()
            fun digits(text: String?) = text?.takeIf { it.isNotEmpty() && it.all { c -> c in '0'..'9' } }
            val remaining = digits(field("X-RateLimit-Remaining"))?.toIntOrNull()
            val limit = digits(field("X-RateLimit-Limit"))?.toIntOrNull()?.takeIf { it > 0 }
            val reset = digits(field("X-RateLimit-Reset"))?.takeIf { it.length == 10 }?.toLongOrNull()
                ?.takeIf { it >= 1_000_000_000 }
            val retry = if (status == 429) field("Retry-After")?.let { raw ->
                digits(raw)?.toIntOrNull()?.let { nowSeconds + it }
                    ?: runCatching { ZonedDateTime.parse(raw, DateTimeFormatter.RFC_1123_DATE_TIME).toEpochSecond() }.getOrNull()
            }?.takeIf { it > nowSeconds && it - nowSeconds <= 31_536_000 } else null
            if (remaining != null && limit != null && remaining > limit) return retry?.let { NzbQuota(null, null, null, it) }
            if (remaining == null && limit == null && reset == null && retry == null) return null
            return NzbQuota(remaining, limit, reset, retry)
        }
    }
}

/** Manual view only. Preserve every other slot and the relative order of equal observations. */
internal enum class NzbOrder {
    ORIGINAL, LARGEST, SMALLEST, AVAILABILITY, STATUS;

    fun arrange(rows: List<StreamSource>, releases: UsenetReleaseMemory.Snapshot,
                ready: (StreamSource) -> Boolean = { false }): List<StreamSource> {
        if (this == ORIGINAL) return rows
        val direct = rows.filter { it.measurement is SourceMeasurement.Nzb }
        if (direct.size < 2) return rows
        val ordered = direct.map { row ->
            val bytes = (row.measurement as SourceMeasurement.Nzb).bytes
            val priority = when (this) {
                ORIGINAL -> 0L
                LARGEST -> bytes?.let { -it }
                SMALLEST -> bytes
                AVAILABILITY, STATUS -> if (this == AVAILABILITY && ready(row)) -1L else when (StreamRanking.releaseVerdict(row, releases)) {
                    UsenetReleaseMemory.Verdict.DEAD -> 1L
                    UsenetReleaseMemory.Verdict.PLAYED, UsenetReleaseMemory.Verdict.OPENED ->
                        if (this == STATUS) -1L else 0L
                    null -> 0L
                }
            }
            row to priority
        }.sortedWith(compareBy<Pair<StreamSource, Long?>> { it.second == null }.thenBy { it.second }).iterator()
        return rows.map { if (it.measurement is SourceMeasurement.Nzb) ordered.next().first else it }
    }
}

/** Only fixed local sample values enter the preview. It cannot evaluate expressions or read settings. */
internal class NzbPreview(private val provider: String, private val title: String, private val description: String) {
    fun render(pattern: String): String? {
        if (pattern.length > MAX_LENGTH || pattern.count { it == '\n' } > 2 ||
            pattern.any { !it.isLetterOrDigit() && it !in " {}·.,_()[]|+\n–—-" }) return null
        var valid = false
        val result = tokens.replace(pattern) {
            valid = true
            when (it.value) {
                "{provider}" -> provider
                "{title}" -> title
                else -> description
            }
        }
        return result.takeIf { valid && '{' !in it && '}' !in it && it.length <= 320 }
    }

    companion object {
        const val MAX_LENGTH = 120
        const val DEFAULT = "{provider} · {title}\n{description}"
        private val tokens = Regex("""\{(?:provider|title|description)\}""")
    }
}
