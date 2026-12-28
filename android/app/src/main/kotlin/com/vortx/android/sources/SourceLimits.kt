package com.vortx.android.sources

import com.vortx.android.model.SourceMeasurement
import com.vortx.android.model.StreamSource
import java.math.BigInteger

internal enum class SourceMeasure(val key: String, val unit: String, val steps: List<Int>) {
    SIZE("size", "GiB", listOf(1, 2, 4, 8, 15, 30, 60, 100)),
    RATE("rate", "Mbps", listOf(2, 4, 8, 15, 25, 40, 60, 100)),
    SEEDS("seeds", "", listOf(0, 1, 5, 10, 25, 50, 100, 500)),
    AGE("age", "d", listOf(1, 7, 30, 90, 180, 365, 730, 1825)),
}

internal data class SourceRule(val measure: SourceMeasure, val type: String = "", val height: Int = 0) {
    val key: String get() = if (type.isEmpty()) measure.key else "$type.$height.${measure.key}"

    companion object {
        val heights = listOf(480, 720, 1080, 1440, 2160)
        val supported = buildList<SourceRule> {
            for (type in listOf("movie", "episode")) for (height in heights) {
                add(SourceRule(SourceMeasure.SIZE, type, height))
                add(SourceRule(SourceMeasure.RATE, type, height))
            }
            add(SourceRule(SourceMeasure.SEEDS))
            add(SourceRule(SourceMeasure.AGE))
        }.associateBy { it.key }
    }
}

private data class Interval(val low: Int?, val high: Int?) {
    fun accepts(value: Long?, scale: Long = 1L): Boolean =
        value == null || ((low == null || value >= low * scale) && (high == null || value <= high * scale))

    fun acceptsRate(file: SourceMeasurement.File): Boolean {
        // One Mbps is one bit per ten 100 ns ticks. Avoid rounding a cut down to whole milliseconds.
        val ticks = file.durationTicks?.let { BigInteger.valueOf(it) }
            ?: file.durationMs?.let { BigInteger.valueOf(it).multiply(BigInteger.valueOf(10_000L)) }
            ?: return true
        if (ticks.signum() <= 0) return true
        val scaledBits = BigInteger.valueOf(file.bytes).shiftLeft(3).multiply(BigInteger.TEN)
        fun threshold(mbps: Int) = ticks.multiply(BigInteger.valueOf(mbps.toLong()))
        return (low == null || scaledBits >= threshold(low)) && (high == null || scaledBits <= threshold(high))
    }
}

/** Device-local exact-file and waiting-torrent filters. Unknown evidence skips just that check. */
class SourceLimits private constructor(private val rules: Map<SourceRule, Interval>) {
    internal val active: Boolean get() = rules.isNotEmpty()
    internal val count: Int get() = rules.size
    internal val encoded: String by lazy {
        rules.entries.sortedBy { it.key.key }.joinToString(";") { (rule, range) ->
            "${rule.key}:${range.low ?: ""}:${range.high ?: ""}"
        }
    }

    internal fun hasRules(type: String, height: Int? = null): Boolean =
        rules.keys.any { it.type == type && (height == null || it.height == height) }

    internal fun value(rule: SourceRule, minimum: Boolean) = rules[rule]?.let { if (minimum) it.low else it.high }

    internal fun change(rule: SourceRule, minimum: Boolean, value: Int?): SourceLimits {
        if (SourceRule.supported[rule.key] != rule || (value != null && value !in rule.measure.steps)) return this
        val low = if (minimum) value else this.value(rule, true)
        val high = if (minimum) this.value(rule, false) else value
        if (low != null && high != null && low > high) return this
        return SourceLimits(if (low == null && high == null) rules - rule else rules + (rule to Interval(low, high)))
    }

    internal fun admits(source: StreamSource, nowMs: Long = android.os.SystemClock.elapsedRealtime()): Boolean {
        val fact = source.measurement ?: return true
        // Replacements can retain metadata via copy(). A new locator or transport invalidates that evidence.
        if (source.url != null || source.externalUrl != null || source.ytId != null || source.nzbUrl != null ||
            source.nzbUrls.isNotEmpty() || source.usenetServers.isNotEmpty() || source.usenetKnownHash != null ||
            source.fileMustInclude != null || source.communityJsTransport || source.sourceInstallation != null ||
            source.fileIdx != null) return true
        return when (fact) {
            is SourceMeasurement.Nzb -> true
            is SourceMeasurement.File -> {
                if (!source.isMediaServer || source.isTorrent || source.infoHash != null ||
                    fact.provider != source.vortxProvider || fact.sourceId != source.id || fact.bytes <= 0) return true
                rules[SourceRule(SourceMeasure.SIZE, fact.type, fact.height)]?.accepts(fact.bytes, 1L shl 30) != false &&
                    rules[SourceRule(SourceMeasure.RATE, fact.type, fact.height)]?.acceptsRate(fact) != false
            }
            is SourceMeasurement.Swarm -> {
                if (!source.isTorrent || source.isMediaServer || source.vortxProvider != null || source.nativePlaybackToken != null ||
                    source.accountConfirmedCacheRevision != null || !fact.hash.equals(source.infoHash, ignoreCase = true) ||
                    fact.observedMs < 0L || nowMs < fact.observedMs || nowMs - fact.observedMs >= SWARM_WINDOW_MS) return true
                rules[SourceRule(SourceMeasure.SEEDS)]?.accepts(fact.seeders) != false &&
                    rules[SourceRule(SourceMeasure.AGE)]?.accepts(fact.ageSeconds, 86_400L) != false
            }
        }
    }

    override fun equals(other: Any?) = other is SourceLimits && rules == other.rules
    override fun hashCode(): Int = rules.hashCode()

    companion object {
        val EMPTY = SourceLimits(emptyMap())
        // A screen may retain old search rows indefinitely. Never use their old observations on a later rank.
        internal const val SWARM_WINDOW_MS = 120_000L

        internal fun decode(raw: String?): SourceLimits {
            if (raw.isNullOrEmpty() || raw.length > 1024) return EMPTY
            val rows = raw.split(';').groupBy { it.substringBefore(':') }
            val rules = mutableMapOf<SourceRule, Interval>()
            for ((key, entries) in rows) {
                val rule = SourceRule.supported[key] ?: continue
                val fields = entries.singleOrNull()?.split(':') ?: continue
                if (fields.size != 3 || fields.drop(1).any { token ->
                        token.isNotEmpty() && rule.measure.steps.none { it.toString() == token }
                    }) continue
                val low = fields[1].toIntOrNull()
                val high = fields[2].toIntOrNull()
                if (low == null && high == null || low != null && high != null && low > high) continue
                rules[rule] = Interval(low, high)
            }
            return SourceLimits(rules)
        }
    }
}
