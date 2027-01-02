package com.vortx.android.engine

import com.vortx.android.downloads.DownloadManager
import com.vortx.android.model.SourceMeasurement
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.singularity.LanguageIndexClient
import com.vortx.android.sources.ResolvedPin
import com.vortx.android.sources.SeriesSourceSticky
import com.vortx.android.sources.SourceLimits
import com.vortx.android.sources.SourcePinOrigin
import com.vortx.android.sources.SourcePinStore
import com.vortx.android.sources.SourcePrefsSnapshot
import com.vortx.android.sources.SourceType
import com.vortx.android.usenet.UsenetReleaseMemory
import java.util.concurrent.ConcurrentHashMap

/// Ranks loaded streams so the strongest source surfaces first and the hero "Watch" button can
/// auto-pick one. The Android port of `app/SourcesShared/StreamRanking.swift`.
///
/// The dominant signals mirror the Apple ranker's, in strict priority order:
///   1. source-type tier (media-server > debrid/cached > usenet > torrent > direct), 15000-spaced
///   2. debrid-cached / instant (+8000, clears the whole quality spread within a tier)
///   3. resolution, then source ladder (remux > bluray > web > ...)
///   4. HDR/DV, audio (Atmos > TrueHD > DTS-HD > ...), file size tiebreak, seeder health
///   5. junk / fake-quality / implausible-size guards sink a source below every legitimate stream
///
/// ON TOP of that core scorer sits the FULL user-preference layer (the Android port of Apple's
/// preference-driven ranking, previously absent here): source-type order + add-on-order mode, keyword
/// Hide/Require filters (substring or regex), Smart Source Selection Prefer/Avoid chips, safety mode,
/// instant-only / dead-torrent / AV1 / HDR / max&min resolution / unknown-resolution / preferred-audio /
/// max-file-size filters, the foreign-audio language demotion, per-title + provider pins, and the
/// continuity + bingeGroup next-episode bonuses. The layer reads an immutable [SourcePrefsSnapshot]
/// (Apple's frozen-snapshot race fix), so an off-thread rank never races a Settings edit. With the DEFAULT
/// (empty) snapshot every filter is a no-op and scoring is byte-identical to the pre-layer core scorer.
object StreamRanking {

    /** Equal positive stickiness and negative recent-failure weights, kept below one source-type tier. */
    const val STICKY_WEIGHT = 6_000

    /** Caps continuity + binge + sticky so their sum cannot jump across two source-type tiers. */
    const val CALLER_BONUS_CEILING = 8_000

    /** Maximum wanted-provider wait after the first playable source arrives. */
    const val WANTED_SOURCE_DEADLINE_SECONDS = 12.0

    // ---- Installed preference snapshot (the frozen copy the ranker reads) ----

    /// The active reading, the Android analogue of Apple's globally-reachable `SourcePreferences.reading`.
    /// A caller with a stream list installs a fresh snapshot (built off the store) before ranking; every
    /// entry point below reads it via the default parameter. Defaults to [SourcePrefsSnapshot.DEFAULT] so
    /// a call made before any store installs one ranks exactly like the old core-only scorer.
    @Volatile
    private var installedReading: SourcePrefsSnapshot = SourcePrefsSnapshot.DEFAULT

    /// Install the active reading. Invalidates the memoized score cache when the fingerprint changed
    /// (scores embed the tier weights + language/chip offsets), mirroring Apple's `invalidateCaches()` on a
    /// preference change.
    fun installReading(snapshot: SourcePrefsSnapshot) {
        if (snapshot.cacheTag != installedReading.cacheTag) invalidateCaches()
        installedReading = snapshot
    }

    /// The active reading (installed snapshot, or the empty default). Mirrors Apple `reading`.
    fun reading(): SourcePrefsSnapshot = installedReading

    // ---- Remembered usenet releases ----

    /// What this device remembers about usenet releases, as the source list last captured it. Empty until a
    /// list installs one, so a rank before that (or in a unit test) is unchanged.
    @Volatile
    private var installedReleases: UsenetReleaseMemory.Snapshot = UsenetReleaseMemory.Snapshot.EMPTY

    fun installReleases(snapshot: UsenetReleaseMemory.Snapshot) { installedReleases = snapshot }

    /// A release missing on every provider sinks below junk and every bonus, yet stays listed. A pin
    /// (+1,000,000) still wins: the viewer chose that release.
    const val DEAD_RELEASE_SINK = -500_000

    /// What this device remembers about a usenet row, null for any other row or a release it never tried.
    fun releaseVerdict(s: StreamSource, releases: UsenetReleaseMemory.Snapshot = installedReleases): UsenetReleaseMemory.Verdict? =
        if (!s.isUsenet || releases.isEmpty) null else releases.verdict(s.usenetUrls, s.fileIdx, includesMissing = s.usenetServers.isEmpty())?.takeUnless {
            // A saved-only lookup may have answered a different row sharing this link.
            it == UsenetReleaseMemory.Verdict.DEAD && s.usenetServers.isNotEmpty()
        }

    /// The row labels for what this device remembers about a usenet release.
    const val RELEASE_DEAD_LABEL = "Unavailable"
    const val RELEASE_PLAYED_LABEL = "Opened"
    const val RELEASE_STARTED_LABEL = "Playback started"

    /// The row's plain label for what this device remembers: [RELEASE_DEAD_LABEL] or [RELEASE_PLAYED_LABEL].
    fun releaseLabel(s: StreamSource, releases: UsenetReleaseMemory.Snapshot = installedReleases): String? =
        when (releaseVerdict(s, releases)) {
            UsenetReleaseMemory.Verdict.DEAD -> RELEASE_DEAD_LABEL
            UsenetReleaseMemory.Verdict.OPENED -> RELEASE_PLAYED_LABEL
            UsenetReleaseMemory.Verdict.PLAYED -> if (releases.releaseOutcomes) RELEASE_STARTED_LABEL else RELEASE_PLAYED_LABEL
            null -> null
        }

    private fun releaseSink(s: StreamSource, releases: UsenetReleaseMemory.Snapshot): Int =
        if (releaseVerdict(s, releases) == UsenetReleaseMemory.Verdict.DEAD) DEAD_RELEASE_SINK else 0

    /// Add-on order keeps the add-on's order but still lists known-missing releases last (stable).
    internal fun knownDeadLast(streams: List<StreamSource>, releases: UsenetReleaseMemory.Snapshot = installedReleases): List<StreamSource> {
        if (releases.isEmpty) return streams
        val (dead, live) = streams.partition { releaseVerdict(it, releases) == UsenetReleaseMemory.Verdict.DEAD }
        return live + dead
    }

    /// With add-on order the first eligible live row is final unless a later pin could win.
    /// Keep the original first playable row as fallback when every eligible release is missing.
    private fun firstInAddonOrder(
        groups: List<StreamGroup>,
        prefs: SourcePrefsSnapshot,
        pin: ResolvedPin?,
        releases: UsenetReleaseMemory.Snapshot,
    ): StreamSource? {
        var firstPlayable: StreamSource? = null
        var firstLive: StreamSource? = null
        for (group in groups) for (stream in group.streams) {
            if (!stream.isFeatureCandidate || isNonVideo(stream) || !passesUserFilters(stream, prefs)) continue
            if (pin != null && SourcePinStore.matches(stream, group.pinOrigin, pin)) return stream
            if (firstPlayable == null) firstPlayable = stream
            if (firstLive == null && releaseVerdict(stream, releases) != UsenetReleaseMemory.Verdict.DEAD) {
                if (pin == null) return stream
                firstLive = stream
            }
        }
        return firstLive ?: firstPlayable
    }

    // ---- Public ranking entry points ----

    /// Each group's streams sorted best-first (stable within equal scores, so add-on order is preserved
    /// among ties), and the GROUPS themselves ordered by their strongest member so the best add-on block
    /// leads. Applies the user filters first. In the user's explicit add-on-order mode the streams keep
    /// add-on order (the "don't re-rank" choice) and groups are not reordered, matching Apple. Mirrors
    /// Apple `rankedGroups`, with the extra group ordering the Android grouped-list UI wants.
    fun rankedGroups(
        groups: List<StreamGroup>,
        prefs: SourcePrefsSnapshot = installedReading,
        pin: ResolvedPin? = null,
        releases: UsenetReleaseMemory.Snapshot = installedReleases,
        orderRows: ((List<Int>, List<Int>) -> List<Int>?)? = null,
    ): List<StreamGroup> {
        val filtered = applyUserFilters(groups, prefs)
        if (prefs.useAddonOrder) {
            return if (releases.isEmpty) filtered else filtered.map { it.copy(streams = knownDeadLast(it.streams, releases)) }
        }
        fun value(stream: StreamSource, group: StreamGroup) =
            score(stream, prefs) + pinBonus(stream, group.pinOrigin, pin) + releaseSink(stream, releases)
        val scores = if (orderRows != null && filtered.sumOf { it.streams.size } in 2..4096)
            filtered.flatMap { group -> group.streams.map { value(it, group) } } else null
        val order = scores?.let { orderRows?.invoke(it, filtered.map { group -> group.streams.size }) }
        var offset = 0
        val ranked = filtered.map { group ->
            val sorted = if (order != null) {
                group.streams.indices.map { group.streams[order[offset + it] - offset] }
            } else group.streams
                .mapIndexed { index, s ->
                    ScoredStream(s, scores?.get(offset + index) ?: value(s, group), index)
                }
                .sortedWith(compareByDescending<ScoredStream> { it.score }.thenBy { it.index })
                .map { it.stream }
            offset += group.streams.size
            group.copy(streams = sorted)
        }
        return ranked.sortedByDescending { g ->
            g.streams.firstOrNull()?.let { score(it, prefs) + pinBonus(it, g.pinOrigin, pin) + releaseSink(it, releases) }
                ?: Int.MIN_VALUE
        }
    }

    /// The single best playable stream across ALL groups, for the one-press "Watch". Applies the user
    /// filters + pin bonus; excludes YouTube-trailer sources (never the feature auto-pick). Null when there
    /// is nothing to play. Mirrors Apple `best(_:pin:)`.
    fun best(
        groups: List<StreamGroup>,
        prefs: SourcePrefsSnapshot = installedReading,
        pin: ResolvedPin? = null,
        releases: UsenetReleaseMemory.Snapshot = installedReleases,
    ): StreamSource? {
        if (prefs.useAddonOrder) return firstInAddonOrder(groups, prefs, pin, releases)
        val filtered = applyUserFilters(groups, prefs)
        return playablePairs(filtered)
            .maxByOrNull { score(it.stream, prefs) + pinBonus(it.stream, it.pinOrigin, pin) + releaseSink(it.stream, releases) }
            ?.stream
    }

    /// best() with the continuity and bingeGroup bonuses applied on top of the base score. bingeGroup
    /// (exact, from the add-on) outweighs the quality-signature heuristic; both fall back to the plain best
    /// when absent. An applicable pin wins in add-on-order mode too. Mirrors Apple
    /// `best(_:continuity:binge:pin:)`.
    fun best(
        groups: List<StreamGroup>,
        continuity: String?,
        binge: String? = null,
        pin: ResolvedPin? = null,
        sticky: SeriesSourceSticky.Preference? = null,
        providerPenalty: ((String) -> Boolean)? = null,
        prefs: SourcePrefsSnapshot = installedReading,
        releases: UsenetReleaseMemory.Snapshot = installedReleases,
        keepInstantSource: Boolean = false,
        automaticBinge: Boolean = keepInstantSource,
    ): StreamSource? {
        if (automaticBinge || keepInstantSource) {
            return rankedCandidates(groups, continuity, binge, pin, sticky, providerPenalty, prefs, releases,
                keepInstantSource, automaticBinge).firstOrNull()
        }
        val hasHint = !continuity.isNullOrEmpty()
        val hasBinge = !binge.isNullOrEmpty()
        val hasSticky = !sticky?.addon.isNullOrEmpty() || !sticky?.bingeGroup.isNullOrEmpty()
        if (prefs.useAddonOrder || (!hasHint && !hasBinge && pin == null && !hasSticky && providerPenalty == null)) {
            return best(groups, prefs, pin, releases)
        }
        val filtered = applyUserFilters(groups, prefs)
        return playablePairs(filtered).maxByOrNull {
            score(it.stream, prefs) +
                callerBonuses(it.stream, it.addon, continuity, binge, sticky) +
                pinBonus(it.stream, it.pinOrigin, pin) +
                healthPenalty(it.addon, providerPenalty) +
                releaseSink(it.stream, releases)
        }?.stream
    }

    /// The full ranked candidate list, best-first, ranked EXACTLY as [best] picks its winner (score +
    /// continuity + binge + pin), de-duplicated by playable handle. Feeds the batch-download auto-retry
    /// (#119 remainder): on a failed episode it drops the winning source and queues the NEXT distinct
    /// source with the identical ranking. Mirrors Apple `rankedCandidates`.
    fun rankedCandidates(
        groups: List<StreamGroup>,
        continuity: String?,
        binge: String? = null,
        pin: ResolvedPin? = null,
        sticky: SeriesSourceSticky.Preference? = null,
        providerPenalty: ((String) -> Boolean)? = null,
        prefs: SourcePrefsSnapshot = installedReading,
        releases: UsenetReleaseMemory.Snapshot = installedReleases,
        keepInstantSource: Boolean = false,
        automaticBinge: Boolean = keepInstantSource,
    ): List<StreamSource> {
        val binged = automaticBinge || keepInstantSource
        val filtered = applyUserFilters(if (binged) bingeGroups(groups, sticky, keepInstantSource) else groups, prefs)
        val pairs = playablePairs(filtered)
        val ordered: List<StreamSource> = if (prefs.useAddonOrder) {
            val inOrder = knownDeadLast(pairs.map { it.stream }, releases)
            if (pin != null) {
                firstPinned(filtered, pin)?.let { listOf(it) + inOrder } ?: inOrder
            } else {
                inOrder
            }
        } else {
            pairs.mapIndexed { offset, pair ->
                Triple(
                    offset,
                    pair.stream,
                    score(pair.stream, prefs) +
                        callerBonuses(pair.stream, pair.addon, continuity, binge, sticky) +
                        pinBonus(pair.stream, pair.pinOrigin, pin) +
                        healthPenalty(pair.addon, providerPenalty) +
                        releaseSink(pair.stream, releases),
                )
            }
                .sortedWith(compareByDescending<Triple<Int, StreamSource, Int>> { it.third }.thenBy { it.first })
                .map { it.second }
        }
        if (!binged) return ordered.distinctBy(::handleOf)
        // The watched add-on and release lead, then the watched class: after an instant episode a hash the debrid
        // service still has to prove follows every instant row, inside and outside the watched release. Every
        // other admitted source keeps its rank. Mirrors Apple `ChosenReleaseContinuityPolicy.precedesAutomatic`.
        val watched = pairs.filter { continuesWatchedRelease(it.stream, it.addon, sticky, binge, continuity) }
            .mapTo(HashSet()) { it.stream }
        val keepsInstant = keepInstantSource || sticky?.keepsInstantSource == true
        // Several installations may return the same handle with different playback tokens. Preserve
        // the winning row and its token before collapsing duplicates for retries.
        val ranked = ordered.sortedWith(compareBy({ it !in watched }, { keepsInstant && isPeerToPeer(it) }))
            .distinctBy(::handleOf)
        return WatchedRelease.preferPicture(ranked, episodePicture(continuity), prefs, pin != null) { row ->
            if (releaseVerdict(row, releases) == UsenetReleaseMemory.Verdict.DEAD ||
                junkClass(qualityText(row)) != null || implausibleForResolution(qualityText(row))) null
            else WatchedRelease.upNextAudioRank(row, null, "", prefs)?.let { voice ->
                // Within each audio tier the watched signature still leads, even without a binge group.
                voice * 2 + if (row in watched) 0 else 1
            }
        }
    }

    /// The full ranked candidate list, best-first, de-duplicated by playable handle and capped per add-on
    /// so a single flooding add-on cannot bury the rest. Feeds a flat quality-labelled picker; the grouped
    /// UI uses [rankedGroups] instead. Applies the user filters. Stable within equal scores.
    fun rankedFlat(
        groups: List<StreamGroup>,
        prefs: SourcePrefsSnapshot = installedReading,
        perAddonCap: Int = PER_ADDON_CAP,
        releases: UsenetReleaseMemory.Snapshot = installedReleases,
    ): List<StreamSource> {
        val filtered = applyUserFilters(groups, prefs)
        val perAddonCount = HashMap<String, Int>()
        val seenHandles = HashSet<String>()
        return playablePairs(filtered)
            .mapIndexed { index, pair ->
                ScoredStream(pair.stream, score(pair.stream, prefs) + releaseSink(pair.stream, releases), index)
            }
            .sortedWith(compareByDescending<ScoredStream> { it.score }.thenBy { it.index })
            .map { it.stream }
            .filter { s ->
                val handle = handleOf(s)
                if (!seenHandles.add(handle)) return@filter false
                val count = perAddonCount.getOrDefault(s.addon, 0)
                if (count >= perAddonCap) return@filter false
                perAddonCount[s.addon] = count + 1
                true
            }
    }

    // ---- Next-episode + pin bonuses (applied on top of score) ----

    /// The stream's quality text, exposed for source-continuity hints (the "rememberedQuality" the player
    /// carries between episodes). Mirrors Apple `signature`.
    fun signature(s: StreamSource): String = qualityText(s)

    // A single source ladder for the score, row, picker and comparison. A title word like
    // "Web" cannot overrule an explicit HDTV tag. A qualified WEB-DL or WebRip can.
    private enum class ReleaseClass(val score: Int, val tag: String? = null, val comparison: String? = tag) {
        REMUX(230, "Remux"), BLURAY(150, "BluRay"), WEB(75, "WEB", "WEB-DL"), RIP(50, "WEB", "WebRip"),
        HDTV(-150, comparison = "HDTV"), DVD(-200), TV(-300),
    }

    private fun releaseClass(text: String): ReleaseClass? = when {
        "remux" in text && boundedMatch(text, "remux") -> ReleaseClass.REMUX
        ("blu" in text || "rip" in text) && boundedMatch(text, "blu[ ._-]?ray|b[dr][ ._-]?rip") -> ReleaseClass.BLURAY
        "web" in text && boundedMatch(text, "web[ ._-]?(?:dl|hd|cap)") -> ReleaseClass.WEB
        "web" in text && boundedMatch(text, "web[ ._-]?rip") -> ReleaseClass.RIP
        "hdtv" in text && boundedMatch(text, "hdtv") -> ReleaseClass.HDTV
        "dvd" in text && boundedMatch(text, "dvd[ ._-]?rip") -> ReleaseClass.DVD
        text.contains("tvrip") || text.contains("satrip") || "pdtv" in text && boundedMatch(text, "pdtv") -> ReleaseClass.TV
        "web" in text && bareWeb.containsMatchIn(text) -> ReleaseClass.WEB
        else -> null
    }

    // A WEB tag after the height may precede a codec, container or file size.
    private val bareWeb = Regex(
        """(?<![a-z0-9])(?:^\s*web\s*$|amzn[ ._-]web|[0-9]{1,6}(?:[.,][0-9]{1,3})?\s*[gm]i?b\s+web\s*$|(?:4k|uhd|(?:[0-9]{3,5}\s*[x×]\s*)?(?:2160|1440|1080|720|576|540|480)[pi]?)[\s._-]+web(?=\s*$|[\s._-]+(?:(?:aac|eac3|ac3|dts|ddp?)(?:[12567][.][01])?|[xh][._-]?26[45]|av1|hevc|atmos|hdr10\+?|dv)(?![a-z0-9])|[\s·]+(?:💾\s*)?[0-9]{1,6}(?:[.,][0-9]{1,3})?\s*[gm]i?b(?![a-z0-9]|\s*\/)))(?![a-z0-9])""",
    )

    private fun sourceGrade(text: String): Int? = releaseClass(text)?.score

    internal data class EpisodeFile(val height: Int?, val grade: Int?, val team: String?) {
        fun accepts(next: EpisodeFile, floor: Int, multiple: Boolean = false): Boolean =
            (next.height == null || next.height >= floor) &&
                (grade == null || if (next.grade == null) !multiple else next.grade >= grade) &&
                (team == null || if (next.team == null) !multiple else team == next.team)

        fun retaining(previous: EpisodeFile?) = copy(grade = grade ?: previous?.grade, team = team ?: previous?.team)
    }

    internal val bracketCredit = Regex(
        """(?i)(\([^()]{0,144}\b(?:[xh]\.?26[45]|hevc|avc|av1))(?:[ ._-]+\d{1,2}bit)?[ ._-]+([a-z][a-z0-9]{2,23})\)(?=\.[a-z0-9]{2,5}$)""",
    )

    internal fun episodeFile(stream: StreamSource): EpisodeFile {
        val base = stream.filename.orEmpty().substringAfterLast('/').substringAfterLast('\\')
        val file = mediaFileTags(base)
        // Provider members must agree with the numbered member's trailing codec credit.
        // A direct service's per-file namespace has its own release identity.
        val credited = if ((stream.isTorrent || stream.isUsenet) && '(' in base)
            bracketCredit.replace(base, "$1-$2") else base
        if (credited == base && file.grade != null) return file
        return file.copy(
            grade = file.grade ?: sourceGrade(technicalTags(signature(stream))),
            team = if (credited == base) file.team else mediaFileTags(credited).team,
        )
    }

    /** Only explicit technical tags in a filename. A bare episode number is not a resolution. */
    internal fun mediaFileTags(base: String, direct: Boolean = false): EpisodeFile {
        val name = stripTemplateBlobs(base.lowercase())
        val sizes = re("""(?<![a-z0-9])(?:[0-9]{3,5}\s*[x×]\s*|(?=[0-9]{3,4}[pi]))(2160|1440|1080|720|576|540|480|360|240)[pi]?(?![a-z0-9])""")
        val height = sizes.findAll(name).minOfOrNull { it.groupValues[1].toInt() }
            ?: if (boundedMatch(name, "4k|uhd")) 2160 else null
        // Direct leaves always have a recognised container. A trailing WEB tag ends just before it.
        val grade = sourceGrade(if (direct) name.substringBeforeLast('.') else name)
        return EpisodeFile(height, grade, fileTeam(name))
    }

    private fun fileTeam(file: String): String? {
        val prefix = firstMatch(file, """(?<=^\[)[a-z][a-z0-9]{2,23}(?:-raws)?(?=\][ ._-])""")
        // A posting tool or tracker may sign the name after the actual release credit.
        // Keep the original filename intact for all member, language and delivery checks.
        val suffix = firstMatch(file, """(?<![a-z0-9])(?:[xh]\.?26[45]|hevc|avc|av1)-[a-z][a-z0-9]{2,23}""" +
            """(?=(?:-(?:postbot|xpost|obfuscated))?(?: *\[(?:tgx|rartv|rarbg|eztv(?:\.re)?|ettv|publichd|no-rar)])?""" +
            """(?:\.(?:mkv|mp4|m4v|webm|mov))?$)""")?.substringAfterLast('-')
        return listOfNotNull(prefix, suffix).filterNot(::nonTeamTag).distinct().sorted().joinToString("|").ifEmpty { null }
    }

    internal fun nonTeamTag(value: String) =
        re("""^(?:[a-f0-9]{8}|[xh]26[45]|hevc|avc|av1|web|webrip|bluray|remux|aac\d*|ac3|eac3|flac|opus|dts|truehd|hdr\d*|uhd|sdr|(?:dual|multi)(?:audio|subs?|dub)?|audio|subs?|dub(?:bed)?|eng|jpn|ita|rus|fre|fra|deu|ger|spa|hin|[a-z]{3}dub)$""").matches(value) ||
            langTokens.values.any { value in it }

    /// Prefer the next episode from the same release family as what is playing: same resolution and flavor
    /// usually means the same release group, which the provider often already has hot. Mirrors Apple
    /// `continuityBonus`.
    fun continuityBonus(s: StreamSource, hint: String?): Int {
        if (hint.isNullOrEmpty()) return 0
        val text = qualityText(s)
        var bonus = 0
        val previous = highestHeight(hint) { it == 2160 || it == 1080 || it == 720 }
        if (previous != 0 && highestHeight(text) { it == previous } == previous) bonus = 800
        // Title words are not release continuity. Use the same precedence as the picker.
        if ("remux" in hint || "web" in hint) {
            val previousTag = releaseClass(hint)?.tag
            if (previousTag != null && previousTag == releaseClass(text)?.tag) {
                if (previousTag == "Remux") bonus += 500
                else if (previousTag == "WEB") bonus += 300
            }
        }
        if (rangeTag(hint.lowercase()) != null && rangeTag(text) != null) bonus += 300
        return bonus
    }

    /// An exact bingeGroup match is the strongest next-episode signal there is: the add-on is telling us
    /// this stream is the same release as the last one, so auto-next stays on the same group with no quality
    /// jump mid-binge. Mirrors Apple `bingeBonus`.
    fun bingeBonus(s: StreamSource, group: String?): Int {
        if (group.isNullOrEmpty() || s.bingeGroup != group) return 0
        return 2500
    }

    /** One matching add-on or binge-group signal earns the sticky weight once. */
    fun stickyBonus(
        s: StreamSource,
        addon: String,
        sticky: SeriesSourceSticky.Preference?,
    ): Int {
        if (sticky == null) return 0
        if (!sticky.addon.isNullOrEmpty() && addon.equals(sticky.addon, ignoreCase = true)) return STICKY_WEIGHT
        if (!sticky.bingeGroup.isNullOrEmpty() && s.bingeGroup == sticky.bingeGroup) return STICKY_WEIGHT
        return 0
    }

    /** Recent provider failure is a demotion, never an exclusion. */
    fun healthPenalty(addon: String, isUnhealthy: ((String) -> Boolean)?): Int =
        if (isUnhealthy?.invoke(addon) == true) -STICKY_WEIGHT else 0

    /**
     * Shared bonus block used by best and rankedCandidates to keep their first choice identical.
     *
     * The continuity and binge-group hints describe the stream playing NOW. Below the explicitly chosen
     * resolution they earn nothing: otherwise one fallback episode (1080p missing, 720p played) becomes the
     * next episode's baseline and a binge slides 1080p, 720p, 480p. Lower releases keep their plain rank as
     * fallbacks. Mirrors Apple's chosen-release quality floor.
     */
    fun callerBonuses(
        s: StreamSource,
        addon: String,
        hint: String?,
        binge: String?,
        sticky: SeriesSourceSticky.Preference?,
    ): Int {
        val continuing = if (meetsQualityFloor(s, sticky?.resolution)) {
            continuityBonus(s, hint) + bingeBonus(s, binge)
        } else {
            0
        }
        return minOf(continuing + stickyBonus(s, addon, sticky), CALLER_BONUS_CEILING)
    }

    /** A release at or above the chosen [floor] resolution meets it; no recorded floor means every release does. */
    fun meetsQualityFloor(s: StreamSource, floor: Int?): Boolean =
        floor == null || floor <= 0 || resolutionRank(s) >= floor

    /// The resolution a source advertises, null when its text carries none. Recorded with an explicit pick as
    /// the binge quality floor. Mirrors Apple `knownResolution`.
    fun knownResolution(s: StreamSource): Int? = knownResolution(qualityText(s))

    /// A user-pinned source floats above everything else. The bonus dwarfs the entire score range (quality
    /// spread 4313, cached +8000, source-type tier gap 15000) so a matching stream wins the one-press
    /// auto-pick and tops the list, yet it is still only a *score*, so the player's invisible failover hops
    /// straight off it if it turns out to be dead. Mirrors Apple `pinBonus`.
    fun pinBonus(s: StreamSource, origin: SourcePinOrigin?, pin: ResolvedPin?): Int {
        if (pin == null || !SourcePinStore.matches(s, origin, pin)) return 0
        return 1_000_000
    }

    /// Coarse release flavor for a pin's human label only: Remux > BluRay > WEB, "" when none is tagged.
    /// Mirrors Apple `releaseFlavor`.
    fun releaseFlavor(s: StreamSource): String = releaseClass(qualityText(s))?.tag.orEmpty()

    /// Whether a streams-loading wait should stop now and hand the result to [best]. For a RESUME
    /// ([rememberedQuality] set), it holds out until a stream MATCHING that quality has loaded, and (unless
    /// the user ranks torrents on top, or uses add-on order) a NON-TORRENT one, with a generous ceiling so a
    /// quality that never returns cannot hang the resume. With no remembered quality it keeps the short
    /// snappy window. Mirrors Apple `resolveSettled`.
    fun resolveSettled(
        groups: List<StreamGroup>,
        loaded: Int,
        total: Int,
        secondsSinceFirstPlayable: Double,
        rememberedQuality: String?,
        wantedAddon: String? = null,
        prefs: SourcePrefsSnapshot = installedReading,
    ): Boolean {
        if (groups.isEmpty()) return false
        if (total > 0 && loaded >= total) return true
        val hint = rememberedQuality
        if (hint.isNullOrEmpty()) return secondsSinceFirstPlayable > 4
        if (!wantedAddon.isNullOrEmpty()) {
            val wantedReady = groups.any { group ->
                group.addon.equals(wantedAddon, ignoreCase = true) &&
                    group.streams.any { it.isFeatureCandidate }
            }
            return wantedReady || secondsSinceFirstPlayable > WANTED_SOURCE_DEADLINE_SECONDS
        }
        val torrentOK = prefs.useAddonOrder || prefs.typeOrder.firstOrNull() == SourceType.TORRENT
        val qualityReady = groups.any { group ->
            group.streams.any { s ->
                s.isFeatureCandidate && continuityBonus(s, hint) > 0 && (torrentOK || !s.isTorrent)
            }
        }
        return qualityReady || secondsSinceFirstPlayable > 16
    }

    // ---- Playable pairing + pin resolution ----

    /// Streams paired with their source group's add-on, the form pin matching needs (a flattened stream
    /// loses which add-on it came from, which a `global`/provider pin keys on). Excludes YouTube-trailer
    /// sources (a trailer is never the feature auto-pick). Mirrors Apple `playablePairs`.
    ///
    /// Note the Android predicate is `isFeatureCandidate`, where Apple's is `playableURL != nil &&
    /// !isYouTubeTrailer`: on Android a raw torrent has no pre-resolved playable URL (it resolves through
    /// the debrid path at play time, not a local streaming server), yet is still rankable + playable, so
    /// requiring a URL here would wrongly drop every torrent.
    private fun playablePairs(groups: List<StreamGroup>): List<PlayablePair> =
        groups.flatMap { g -> g.streams.map { PlayablePair(g.addon, it, g.pinOrigin) } }
            .filter { it.stream.isFeatureCandidate }

    /// The first playable stream that matches a pin, in add-on/list order. Used by the add-on-order path.
    /// Mirrors Apple `firstPinned`.
    private fun firstPinned(groups: List<StreamGroup>, pin: ResolvedPin?): StreamSource? {
        if (pin == null) return null
        return playablePairs(groups).firstOrNull { SourcePinStore.matches(it.stream, it.pinOrigin, pin) }?.stream
    }

    private data class PlayablePair(val addon: String, val stream: StreamSource, val pinOrigin: SourcePinOrigin?)

    /**
     * Whether an automatic binge pick may use [source]: the watched class (instant playback never trades down to a
     * raw peer-to-peer torrent) and the quality floor (never below the watched resolution). The watched add-on
     * and release are an order ([continuesWatchedRelease]), not a filter, so a missing release falls back to
     * any source that keeps the class and floor; only when nothing qualifies does the viewer choose. Manual lists
     * never go through this. Unknown labels are admitted and checked by the player after the first frame.
     *
     * After an instant episode a hash with no cache marker is only a candidate a resolver under
     * [withBingeTransport] may turn into a debrid link and must refuse as a raw swarm ([allowDebridResolution]):
     * the next episode's hashes usually arrive before any cache check, the watched release's included. A
     * synchronous player hop, which never proves a hash, passes false and never sees one.
     */
    fun admitsBingeSource(
        source: StreamSource,
        sticky: SeriesSourceSticky.Preference?,
        keepInstantSource: Boolean,
        allowDebridResolution: Boolean = false,
    ): Boolean {
        if ((keepInstantSource || sticky?.keepsInstantSource == true) && isPeerToPeer(source) &&
            !allowDebridResolution) return false
        val floor = sticky?.resolution ?: return true
        val label = knownResolution(source) ?: return true
        return label >= floor
    }

    /**
     * Whether [source] continues the watched add-on and release: the watched add-on, and the same bingeGroup when
     * one is known, else the same release signature as the watched [continuity] text (resolution, flavor, codec
     * and dynamic range). With no watched add-on only a bingeGroup can name the release. Mirrors Apple
     * `ChosenReleaseContinuityPolicy` priority 3.
     */
    fun continuesWatchedRelease(
        source: StreamSource,
        addon: String,
        sticky: SeriesSourceSticky.Preference?,
        binge: String?,
        continuity: String?,
    ): Boolean {
        val wanted = sticky?.addon?.trim()?.takeIf { it.isNotEmpty() }
        if (wanted != null && (!wanted.equals(addon.trim(), true) || !wanted.equals(source.addon.trim(), true))) return false
        val group = sticky?.bingeGroup?.takeIf { it.isNotBlank() } ?: binge?.takeIf { it.isNotBlank() }
        if (group != null) return source.bingeGroup == group
        if (wanted == null) return false
        val watched = releaseSignature(continuity) ?: return true
        return releaseSignature(qualityText(source)) == watched
    }

    /** The release traits a bingeGroup-less add-on keeps across episodes; null when the text names no resolution. */
    private data class ReleaseSignature(val resolution: Int, val flavor: String, val codec: String?, val range: String)

    private fun releaseSignature(text: String?): ReleaseSignature? {
        val t = text?.lowercase()?.takeIf { it.isNotBlank() } ?: return null
        val resolution = knownResolution(t) ?: return null
        val flavor = releaseClass(t)?.tag.orEmpty()
        val range = when {
            isDolbyVisionDisplayText(t) -> "dv"
            hdrTag(t) != null -> "hdr"
            else -> "sdr"
        }
        return ReleaseSignature(resolution, flavor, codecTag(t), range)
    }

    private fun bingeGroups(
        groups: List<StreamGroup>,
        sticky: SeriesSourceSticky.Preference?,
        keepInstantSource: Boolean,
    ): List<StreamGroup> = groups.mapNotNull { group ->
        // Every caller of the binge ranking resolves under the binge transport, which proves or refuses a hash.
        val accepted = group.streams.filter { admitsBingeSource(it, sticky, keepInstantSource, allowDebridResolution = true) }
        if (accepted.isEmpty()) null else group.copy(streams = accepted)
    }

    // ---- Display helpers (labels the source UI renders) ----

    /// A short resolution tag for the quality badge ("4K" / "1080p" / …), or "Other" when the resolution
    /// can't be determined. Mirrors Apple `qualityLabel`.
    fun qualityLabel(source: StreamSource): String = qualityFacts(source).label

    private fun qualityLabel(t: String): String {
        val height = knownResolution(t) ?: return "Other"
        if (height < 4000) return "${height}p"
        return if (implausibleForResolution(t, height)) "Other" else "4K"
    }

    /// The flavour tags WITHOUT the resolution label (Remux · HDR · Atmos · HEVC · Cached, plus a junk
    /// class when the name reads as a low-quality release), for the source row's detail line. Mirrors Apple
    /// `flavorTags`.
    fun flavorTags(source: StreamSource): List<String> = flavorTags(source, qualityText(source))

    private fun flavorTags(source: StreamSource, t: String): List<String> {
        val tags = mutableListOf<String>()
        releaseClass(t)?.tag?.let { tags += it }
        if (isDolbyVisionDisplayText(t)) tags += "DV"
        hdrTag(t)?.let { tags += it }
        audioFormatTag(t)?.let { tags += it }
        channelTag(t)?.let { tags += it }
        codecTag(t)?.let { tags += it }
        // A media-server copy is direct-play from your own box, not a debrid cache: label it honestly
        // ("Direct") and never as "Cached".
        if (source.isMediaServer) tags += "Direct"
        else if (isCached(source, t)) tags += "Cached"
        // The junk class names the file, so it shows on a media server copy too, as on Apple. Display only:
        // the score still skips the junk penalty for a media server.
        junkClass(t)?.let { tags += it }
        return tags
    }

    /// The one audio format a row names, best first. "DTS-HD.MA" reads DTS-HD MA, and "DD5.1" reads DD
    /// (a digit after DD defeats a plain word boundary). AAC needs no letter on either side, so "AAC2.0"
    /// and "HE-AAC" read AAC while a name such as "Isaac" does not. Mirrors Apple `flavorTags`, which
    /// still reads any "aac".
    private fun audioFormatTag(t: String): String? = when {
        t.contains("atmos") -> "Atmos"
        t.contains("truehd") || t.contains("true-hd") -> "TrueHD"
        matches(t, """dts[ .-]?hd[ .-]?ma""") -> "DTS-HD MA"
        t.contains("dts-hd") || t.contains("dts hd") || t.contains("dtshd") -> "DTS-HD"
        t.contains("dts") -> "DTS"
        t.contains("eac3") || t.contains("e-ac3") || t.contains("ddp") || t.contains("dd+") -> "DD+"
        t.contains("ac3") || matches(t, """(?<![a-z0-9])dd(?=[ .]?[257]\.[01]|(?![a-z0-9]))""") -> "DD"
        matches(t, """(?<![a-z])aac(?![a-z])""") -> "AAC"
        else -> null
    }

    /// The channel layout, never a size ("17.1 GB", "7.1 GB") or a profile run into a resolution
    /// ("p7.1080p"). Mirrors Apple `flavorTags`.
    private fun channelTag(t: String): String? = when {
        matches(t, """(?<![0-9])7\.1(?![0-9])(?!\s*(gb|gib|mb|mib))""") -> "7.1"
        matches(t, """(?<![0-9])5\.1(?![0-9])(?!\s*(gb|gib|mb|mib))""") -> "5.1"
        else -> null
    }

    /// The video codec, best first; a bounded "AVC" reads H.264. Mirrors Apple `flavorTags`.
    private fun codecTag(t: String): String? = when {
        t.contains("hevc") || t.contains("x265") || t.contains("h265") || t.contains("h.265") -> "HEVC"
        boundedMatch(t, "av1") -> "AV1"
        t.contains("x264") || t.contains("h264") || t.contains("h.264") || boundedMatch(t, "avc") -> "H.264"
        else -> null
    }

    /// The parsed file size ("12.4 GB" / "850 MB"), or null when the add-on didn't advertise one. Mirrors
    /// Apple `sizeText`.
    fun sizeText(source: StreamSource): String? {
        val t = qualityText(source)
        firstMatch(t, """(\d+(?:\.\d+)?)\s*(gb|gib)""")?.let { return it.uppercase().replace("GIB", "GB") }
        firstMatch(t, """(\d+(?:\.\d+)?)\s*(mb|mib)""")?.let { return it.uppercase().replace("MIB", "MB") }
        return null
    }

    // A provider's file hint is never an observed transfer length. Do not parse a
    // bitrate, a neighbouring variant, or a season/episode size conflict as a file.
    private val advertisedSize = Regex(
        """(?<![\p{L}\d.,+\-])(\d{1,12}(?:\.\d{1,6})?)\s*(GiB|MiB|GB|MB)(?![\p{L}\d]|\s*(?:/|per\s))""",
        RegexOption.IGNORE_CASE,
    )

    private val advertisedRange = Regex(
        """\d\s*(?:[GM]i?B\s*)?(?:\p{Pd}|[~/−]|to|or)\s*\d{1,12}(?:\.\d{1,6})?\s*[GM]i?B\b""",
        RegexOption.IGNORE_CASE,
    )

    // For episode comparisons only. A season total beside a file size is ambiguous.
    internal fun episodeSizeBytes(source: StreamSource): Long? {
        source.videoSize?.takeIf { it > 0 }?.let { return it }
        var bytes: Long? = null
        for (field in listOfNotNull(source.title, source.description, source.quality, source.filename)) {
            if (advertisedRange.containsMatchIn(field)) return null
            for (match in advertisedSize.findAll(field)) {
                val scale = when (match.groupValues[2].lowercase()) {
                    "gib" -> 1L shl 30
                    "mib" -> 1L shl 20
                    "gb" -> 1_000_000_000L
                    else -> 1_000_000L
                }
                val value = match.groupValues[1].toBigDecimal() * scale.toBigDecimal()
                if (value < java.math.BigDecimal.ONE || value > Long.MAX_VALUE.toBigDecimal()) return null
                if (bytes != null && bytes != value.toLong()) return null
                bytes = value.toLong()
            }
        }
        return bytes
    }

    internal fun downloadSizeHint(source: StreamSource): String {
        if (source.isMediaServer) return "Download unavailable"
        if (!source.isFeatureCandidate || (!source.isTorrent && source.url?.let(DownloadManager::isHLSPlaylistURL) == true))
            return "Size unknown"
        source.videoSize?.let { bytes ->
            if (bytes <= 0) return "Size unknown"
            val unit = when {
                bytes >= 1_000_000_000 -> 1_000_000_000L to "GB"
                bytes >= 1_000_000 -> 1_000_000L to "MB"
                bytes >= 1_000 -> 1_000L to "KB"
                else -> 1L to "B"
            }
            val amount = bytes.toBigDecimal().divide(unit.first.toBigDecimal(), 2, java.math.RoundingMode.HALF_UP)
            return "Est. " + amount.stripTrailingZeros().toPlainString() + " " + unit.second
        }
        val fields = listOfNotNull(source.title, source.description, source.quality, source.filename).distinct()
        if (fields.any(advertisedRange::containsMatchIn)) return "Size unknown"
        val candidates = fields.flatMap { field ->
            advertisedSize.findAll(field).map { match ->
                val amount = match.groupValues[1].toBigDecimal()
                val unit = when (match.groupValues[2].lowercase()) {
                    "gib" -> "GiB"
                    "mib" -> "MiB"
                    "gb" -> "GB"
                    else -> "MB"
                }
                val scale = when (unit) { "GiB" -> 1L shl 30; "MiB" -> 1L shl 20; "GB" -> 1_000_000_000L; else -> 1_000_000L }
                if (amount.signum() <= 0 || amount * scale.toBigDecimal() > Long.MAX_VALUE.toBigDecimal()) return@map null
                amount.stripTrailingZeros().toPlainString() + " " + unit
            }
        }.distinct()
        return candidates.singleOrNull()?.let { "Est. $it" } ?: "Size unknown"
    }

    /// Everything a switcher row should say: the resolution label plus the flavor tags, and the file size
    /// when advertised. Mirrors Apple `sourceDetail`.
    fun sourceDetail(
        source: StreamSource,
        releases: UsenetReleaseMemory.Snapshot = installedReleases,
    ): Pair<String, String?> {
        val tags = listOfNotNull(releaseLabel(source, releases), qualityLabel(source)) + flavorTags(source)
        return tags.joinToString(" · ") to sizeText(source)
    }

    /// Enriched label for the Watch-Now button, derived from the EXACT stream [best] will play so the
    /// button can never promise a quality it doesn't deliver: "4K · HDR · Remux", "1080p · WEB". Mirrors
    /// Apple `watchLabel`.
    fun watchLabel(source: StreamSource): String {
        val t = qualityText(source)
        val tags = mutableListOf(qualityLabel(source))
        if (isDolbyVisionDisplayText(t)) tags += "DV"
        else if (hdrTag(t) != null) tags += "HDR"
        releaseClass(t)?.tag?.let { tags += it }
        return tags.joinToString(" · ")
    }

    /// A one-line rationale for WHY the auto-pick chose this source (#16), shown ONCE on the recommended
    /// pick. Surfaces the two decisive factors the per-row tags do not convey (instant-from-cache, and
    /// top of the viewer's source-type order) plus the Smart-Source Prefer/Avoid reason. Null when neither
    /// applies. Mirrors Apple `pickReason`.
    fun pickReason(source: StreamSource, prefs: SourcePrefsSnapshot = installedReading): String? {
        val t = qualityText(source)
        val why = mutableListOf<String>()
        // The viewer's own media server is instant because it is theirs, not because a service cached it.
        if (isCached(source, t)) why += if (source.isMediaServer) "instant from your server" else "instant from cache"
        if (prefs.typeOrder.firstOrNull() == sourceType(source, t)) why += "your preferred source type"
        prefs.preferTerms.firstOrNull { t.contains(it) }?.let { why += "preferred: $it" }
        if (prefs.avoidBehavior == "rank") {
            if (!prefs.useAddonOrder && prefs.patterns.matches(t)) {
                why += "ranked down by your Avoid list"
            } else if (prefs.keywordsAreRegex) {
                prefs.excludeRegex?.let { if (it.containsMatchIn(t)) why += "ranked down" }
            } else {
                prefs.excludeTerms.firstOrNull { t.contains(it) }?.let { why += "ranked down: $it" }
            }
        }
        return if (why.isEmpty()) null else why.joinToString(" · ")
    }

    /** Preserve the shared v1 corpus's capped readings. Live lists only report exact counts. */
    fun rowFacts(source: StreamSource, prefs: SourcePrefsSnapshot = installedReading): SourceRowFacts =
        rowFacts(source, prefs, exact = false)

    internal fun badgeFacts(source: StreamSource, prefs: SourcePrefsSnapshot = installedReading, showSwarm: Boolean = true): SourceRowFacts =
        rowFacts(source, prefs, exact = true, showSwarm = showSwarm)

    private fun rowFacts(source: StreamSource, prefs: SourcePrefsSnapshot, exact: Boolean, showSwarm: Boolean = true): SourceRowFacts {
        val facts = qualityFacts(source)
        val text = facts.text
        val tags = flavorTags(source, text)
        return SourceRowFacts.from(
            tags = tags,
            qualityLabel = facts.label,
            size = sizeText(source),
            seeders = if (showSwarm) swarmCount(source, tags, exact) else null,
            languageCodes = audioLanguageCodes(source),
            viewerLanguages = prefs.audioLanguages,
        )
    }

    /** Only a raw torrent can advertise a swarm. A resolved or mixed transport is insufficient.
     * Read the whole integer token once. The sorting parser can truncate fractions and cap overflow. */
    private fun swarmCount(source: StreamSource, tags: List<String>, exact: Boolean): Int? {
        if ("Cached" in tags || !SourceRowFacts.rawSwarm(source)) return null
        if (exact) {
            val fact = source.measurement as? SourceMeasurement.Swarm ?: return null
            if (source.fileIdx != null || source.nativePlaybackToken != null || source.sourceInstallation != null ||
                source.communityJsTransport || source.requestHeaders.isNotEmpty() || fact.hash.all { it == '0' } ||
                !fact.hash.equals(source.infoHash, ignoreCase = true) || fact.observedMs < 0 ||
                fact.currentViewer?.invoke() != true || fact.currentPublication?.invoke() != true) return null
            val age = android.os.SystemClock.elapsedRealtime() - fact.observedMs
            if (age !in 0L until SourceLimits.SWARM_WINDOW_MS) return null
            return fact.seeders?.takeIf { it in 1L..1_000_000L }?.toInt()
        }
        // An unnamed stream repeats its description as its title. Never splice a label in one
        // field to unrelated digits in another or read a grouped/fractional number as a prefix.
        val labelled = re("""(?:👤[:\s]*|(?<![a-z0-9])seed(?:er)?s?\s*:\s*)([0-9]+)(?=$|\s|[|/,])(?![\s,/]+[0-9])""")
        val paired = re(DISPLAY_SEEDERS)
        val fields = listOfNotNull(source.title, source.description, source.filename, source.quality).distinct()
        val reports = fields.asSequence().flatMap { field ->
            val text = cleanedText(listOf(field))
            labelled.findAll(text) + paired.findAll(text)
        }
        val digits = reports.singleOrNull()?.groupValues?.get(1) ?: return null
        val count = digits.toIntOrNull()?.takeIf { it > 0 } ?: return null
        return count.coerceAtMost(1_000_000)
    }

    /// The audio language codes a row shows, read the way [languageScore] reads audio: only in the technical
    /// tags after the year or resolution, so a title word ("The English Patient") is not a language, and
    /// without the subtitle tags (VOSTFR, legendado, korsub). [languageCodesAdvertised] stays as it is for
    /// the language index. Mirrors Apple `audioLanguageCodes`.
    internal fun audioLanguageCodes(source: StreamSource): List<String> {
        val tags = streamTechnicalTags(source)
        return langTokens.keys.filter { claimsAudioLanguage(tags, it) }.sorted()
    }

    // A complete Audio line can precede the first resolution marker in a pack listing.
    // Never split a track list or take the first two letters of a longer value.
    private val episodeAudioField = Regex("""(?i)(?<![a-z0-9])audio[\t\p{Zs}]*[:=：＝]""")
    // Also check looser separators for contradictory claims, without granting them
    // the same authority as a complete "Audio:" field.
    private val audioLabel = Regex("""(?i)(?<![a-z0-9])audio(?:[\t\p{Zs}]*[:=：＝._\p{Pd}]|[\t\p{Zs}]+(?=\S)|(?=[\[(]))""")
    private val nonLanguageTags = setOf("aac", "ac3", "dts", "hdr", "web")
    private val codecAndChannels = Regex("""(?i)(?:aac|ac3|dts)\s+[1-9]\.[01](?:\.[246])?""")

    internal fun isEpisodeTrackLine(line: String): Boolean {
        val label = episodeAudioField.find(line.trimStart()) ?: return false
        return label.range.first == 0 && declaredEpisodeTrack(line.trimStart().drop(label.value.length)) != null
    }

    private fun declaredEpisodeTrack(value: String): String? {
        val raw = value.trim().lowercase().replace("\uFE0F", "")
        val tag = when {
            raw.startsWith('[') && raw.endsWith(']') || raw.startsWith('(') && raw.endsWith(')') ->
                raw.substring(1, raw.lastIndex).trim()
            else -> raw
        }
        if (tag in subtitleContextTokens || tag == "中字") return null
        langTokens.entries.firstOrNull { tag in it.value }?.let { return it.key }
        if (tag.length !in 2..3 || !tag.all { it in 'a'..'z' }) return null
        return LanguageIndexClient.foldLanguage(tag)?.takeIf { it in langTokens }
    }

    /** A badge can list possible languages. An automatic change needs a single unambiguous audio tag. */
    internal fun continuityLanguage(source: StreamSource): String? {
        val text = qualityText(source)
        if (boundedMatch(text, """(?:multi|hard|soft)?[ ._-]?sub(?:s|bed|titles?|titling)?|cc|sdh|captions?|vostfr|korsub|legendado""") ||
            text.contains("中字") || text.contains("字幕")) return null
        val tags = streamTechnicalTags(source)
        // Only an explicit audio field can turn an ISO code into track evidence.
        var labeled: String? = null
        var declared: String? = null
        if ("audio" in text) {
            val field = re("""(?<![a-z0-9])audio[\t\p{Zs}.:_=\[(-]+([a-z]{2,3})(?![a-z0-9])""")
            val values = listOfNotNull(source.title, source.description, source.quality, source.filename)
            for (value in values) {
                // Keep the field boundaries. Audio: ENG must not consume the start
                // of a filename, nor can a second or unknown code be discarded.
                val normalized = stripTemplateBlobs(value.lowercase())
                for (line in value.lineSequence()) {
                    val label = audioLabel.find(line) ?: continue
                    val payload = line.substring(label.range.last + 1).trim()
                    if (payload.lowercase() in nonLanguageTags || codecAndChannels.matches(payload)) continue
                    val track = declaredEpisodeTrack(payload) ?: return null
                    if (declared != null && declared != track || labeled != null && labeled != track) return null
                    declared = track
                    // An inline field can contradict a claim but only a standalone line adds new evidence.
                    if (line.take(label.range.first).isBlank() && episodeAudioField.matches(label.value)) labeled = track
                }
                for (match in field.findAll(normalized)) {
                    val raw = match.groupValues[1]
                    if (raw in nonLanguageTags) continue
                    val language = LanguageIndexClient.foldLanguage(raw) ?: return null
                    if (language !in langTokens || labeled != null && labeled != language) return null
                    val end = normalized.substring(match.range.last + 1).trimStart(' ', '\t', ']', ')').firstOrNull()
                    if (end != null && end !in "\r\n") return null
                    labeled = language
                }
            }
        }
        return langTokens.keys.singleOrNull { code ->
            code == labeled || langTokens.getValue(code).any { token ->
                token !in subtitleContextTokens && token.any(Char::isLetter) && boundedMatch(tags, token)
            }
        }.takeIf { declared == null || declared == it }
    }

    /// "1 seeder", "1,402 seeders": en-US grouping on every device so all platforms print the same text.
    fun seedersText(count: Int): String = SourceRowFacts.seedersText(count)

    /// The row's facts with formats spelled out for a screen reader ("Dolby Vision, HDR10 plus, ...").
    fun spokenRowFacts(facts: SourceRowFacts): String = SourceRowFacts.spoken(facts)

    /// Display-only seeder reading for the facts line: [seederCount] first, then the colon-less plural forms
    /// "seeds N" or "seeders N", only when a peers or leech token follows, so "The Bad Seed 2018" never
    /// reads as seeders. Capped at 1,000,000. Ranking, Sort by Seeders, the hide-dead filter and the
    /// source-index upload keep [seederCount] and its colon rule.
    fun displaySeeders(source: StreamSource): Int? {
        val text = qualityText(source)
        seederCount(text)?.let { return it }
        val digits = re(DISPLAY_SEEDERS).find(text)?.groupValues?.getOrNull(1) ?: return null
        return digits.toLongOrNull()?.let { minOf(it, 1_000_000L).toInt() }
    }

    /// True when [text] names Dolby Vision for a row's DV pill: the router's wide test without its bare
    /// profile branch, so "x264 p5" or "s01e05.p7" is not DV, while "dv p7 fel", "p7 fel", "dvhdr" and
    /// "bl+rpu" are. Routing and the ranking bonus keep the wide [isDolbyVision].
    fun isDolbyVisionDisplay(text: String): Boolean = isDolbyVisionDisplayText(text.lowercase())

    /// True when a source advertises Dolby Vision (the only pre-play DV signal, a text parse). Mirrors
    /// Apple `isDolbyVision`.
    fun isDolbyVision(source: StreamSource): Boolean = isDolbyVisionText(qualityText(source))

    /// True when a source advertises Dolby Atmos / object audio, routed to the ExoPlayer engine for
    /// bitstream passthrough. Text parse, the only pre-play signal.
    fun isAtmos(source: StreamSource): Boolean = qualityText(source).contains("atmos")

    // ---- Quality picker builders (the visible resolution + flavor dropdowns) ----

    /// The best stream per distinct resolution label (4K, 1080p, …), best-first. Mirrors Apple
    /// `resolutionOptions`.
    fun resolutionOptions(
        groups: List<StreamGroup>,
        prefs: SourcePrefsSnapshot = installedReading,
    ): List<Pair<String, StreamSource>> {
        val playable = groups.flatMap { it.streams }.filter { it.isFeatureCandidate }
        val bestByLabel = HashMap<String, StreamSource>()
        for (s in playable) {
            val label = qualityLabel(s)
            val existing = bestByLabel[label]
            if (existing != null && score(existing, prefs) >= score(s, prefs)) continue
            bestByLabel[label] = s
        }
        return bestByLabel.map { it.key to it.value }.sortedByDescending { score(it.second, prefs) }
    }

    /// Distinct choices for the visible quality picker: the best stream per resolution-and-flavor
    /// combination, labelled "4K · Dolby Vision · Remux" etc. Best-first. Mirrors Apple `qualityOptions`.
    fun qualityOptions(groups: List<StreamGroup>): List<Pair<String, StreamSource>> {
        val playable = groups.flatMap { it.streams }.filter { it.isFeatureCandidate }
        val best = HashMap<String, Pair<Int, StreamSource>>()
        for (s in playable) {
            val label = pickerLabel(s)
            val sc = score(s)
            val current = best[label]
            if (current != null && current.first >= sc) continue
            best[label] = sc to s
        }
        return best.map { it.key to it.value.second }.sortedByDescending { score(it.second) }
    }

    // Every feature candidate has a tier, including "Others". Only classify all rows when the menu opens.
    fun hasQualityOptions(groups: List<StreamGroup>): Boolean =
        groups.any { group -> group.streams.any { it.isFeatureCandidate } }

    /// The resolution tiers that actually have playable sources, in fixed order, for the first level of the
    /// quality picker. Everything that is not 4K/1080p/720p lands in "Others". Mirrors Apple `tiers`.
    fun tiers(groups: List<StreamGroup>): List<String> {
        val playable = groups.flatMap { it.streams }.filter { it.isFeatureCandidate }
        val present = HashSet<String>()
        for (s in playable) present += tier(s)
        return listOf("4K", "1080p", "720p", "Others").filter { present.contains(it) }
    }

    /// Second level of the quality picker: distinct flavor variants inside one resolution tier, best
    /// variant of each, best-first, capped at 8. Mirrors Apple `variantOptions`.
    fun variantOptions(groups: List<StreamGroup>, wantedTier: String): List<Pair<String, StreamSource>> {
        val playable = groups.flatMap { it.streams }
            .filter { it.isFeatureCandidate && tier(it) == wantedTier }
        val best = HashMap<String, Pair<Int, StreamSource>>()
        for (s in playable) {
            val tags = pickerTags(qualityText(s))
            val label = if (tags.isEmpty()) "Standard" else tags.joinToString(" · ")
            val sc = score(s)
            val current = best[label]
            if (current != null && current.first >= sc) continue
            best[label] = sc to s
        }
        return best.map { entry ->
            val selected = entry.value.second
            (entry.key + "  ·  " + downloadSizeHint(selected)) to selected
        }
            .sortedByDescending { score(it.second) }
            .take(8)
    }

    /// The flavor tags for the [qualityOptions] / [variantOptions] label of one stream (Apple's inline
    /// tag-building in those builders).
    private fun pickerLabel(s: StreamSource): String {
        val t = qualityText(s)
        return (listOf(qualityLabel(t)) + pickerTags(t)).joinToString(" · ")
    }

    private fun pickerTags(t: String): List<String> {
        val tags = mutableListOf<String>()
        if (isDolbyVisionDisplayText(t)) tags += "Dolby Vision"
        else if (hdrTag(t) != null) tags += "HDR"
        releaseClass(t)?.tag?.let { tags += it }
        if (t.contains("atmos")) tags += "Atmos"
        else if (t.contains("truehd")) tags += "TrueHD"
        else if (t.contains("dts-hd") || t.contains("dts hd")) tags += "DTS-HD"
        return tags
    }

    private fun tier(s: StreamSource): String = when (qualityLabel(s)) {
        "4K" -> "4K"
        "1080p" -> "1080p"
        "720p" -> "720p"
        else -> "Others"
    }

    // ---- Auto-failover helpers (the player's silent quality-plunge guard) ----

    /// The stream's resolution as a comparable tier number, the same scale [score] uses, so the player's
    /// auto-failover can compare how far a candidate would drop below the best cached option. Mirrors Apple
    /// `resolutionRank`.
    fun resolutionRank(s: StreamSource): Int = resolution(qualityText(s))

    /// Whether a source plays instantly (debrid-cached / direct), parsing the quality text for the caller.
    /// Mirrors Apple `isCachedSource`.
    fun isCachedSource(s: StreamSource): Boolean = isCached(s, qualityText(s))

    /** Project this exact occurrence with a closed vocabulary, without consulting the host text cache. */
    internal fun comparisonTokens(source: StreamSource, grades: Boolean = false): Pair<String, Boolean> {
        val text = cleanedText(listOf(source.title, source.description, source.quality, source.filename))
        val quality = qualityLabel(text)
        val tokens = mutableListOf(if (quality == "4K") "2160p" else quality)
        val release = releaseClass(text)
        if (grades) release?.comparison?.let { tokens += it }
        else release?.tag?.let { tokens += if (it == "WEB") "WEB-DL" else it }
        if (isDolbyVisionDisplayText(text)) tokens += "DV"
        hdrTag(text)?.let { tokens += it }
        if (boundedMatch(text, "atmos")) tokens += "Atmos"
        when {
            boundedMatch(text, """hevc|[xh]\.?265""") -> tokens += "HEVC"
            boundedMatch(text, "av1") -> tokens += "AV1"
            boundedMatch(text, """[xh]\.?264|avc""") -> tokens += "H.264"
        }
        // A proposed grade observes only direct rows. Cache markers and unverified revisions do not count.
        val instant = if (!grades) isCached(source, text) else !source.url.isNullOrBlank() && source.infoHash == null &&
            !cacheMiss(text)
        return tokens.joinToString(" ") to instant
    }

    /// A raw torrent that would play peer to peer: no add-on link, and not marked cached by the viewer's debrid
    /// service (a confirmed-cached hash resolves through debrid at play time). Cached and uncached debrid
    /// links, usenet, media servers and direct HTTP are never peer to peer. The binge source-class rule keys on
    /// it. Mirrors Apple `isPeerToPeer`.
    fun isPeerToPeer(s: StreamSource): Boolean = s.isTorrent && !isCachedSource(s)

    /// The resolution tier of the best CACHED (instant) playable source across the loaded groups, or 0 when
    /// nothing cached is loaded yet. The auto-failover uses this as the ceiling reference. Mirrors Apple
    /// `bestCachedResolution`.
    fun bestCachedResolution(groups: List<StreamGroup>): Int {
        var best = 0
        for (group in groups) {
            for (s in group.streams) {
                if (!s.isFeatureCandidate) continue
                val text = qualityText(s)
                if (!isCached(s, text)) continue
                best = maxOf(best, resolution(text))
            }
        }
        return best
    }

    /// The coarse resolution TIER for the one-tier-drop cap. Mirrors Apple `resolutionTierStep`.
    fun resolutionTierStep(res: Int): Int = when {
        res >= 2160 -> 4
        res >= 1440 -> 3
        res >= 1080 -> 3
        res >= 720 -> 2
        res >= 480 -> 1
        else -> 0
    }

    /// File size in GB for a "by size" sort of the source list; 0 when no size is advertised. Mirrors Apple
    /// `sizeForSort`.
    fun sizeForSort(s: StreamSource): Double {
        val text = qualityText(s)
        val gb = sizeGB(text)
        return if (gb > 0) gb else sizeMB(text) / 1024
    }

    /// Seeder count for a "by seeders" sort; -1 when none is advertised. Mirrors Apple `seedersForSort`.
    fun seedersForSort(s: StreamSource): Int = seederCount(qualityText(s)) ?: -1

    // ---- User filters ----

    /// Aggregator "reasons / statistics" pseudo-streams (AIOStreams Stream-Expression output, SeaDex/SEL
    /// setups, etc.) are a filter EXPLANATION, not playable video. Detect by the diagnostic headings these
    /// add-ons emit and drop them from EVERY path. Mirrors Apple `isNonVideo`.
    fun isNonVideo(s: StreamSource): Boolean = qualityFacts(s).nonVideo

    private val nonVideoMarkers = listOf(
        "included reasons", "removal reasons", "excluded resolution", "stream expression",
        "year matching", "no streams found", "no results found", "stream statistics",
    )

    /// Strip the non-video diagnostic pseudo-streams unconditionally (BEFORE the user-filter early-out), so
    /// they are gone even when the user has no quality filters active. Mirrors Apple `stripNonVideo`.
    private fun stripNonVideo(groups: List<StreamGroup>): List<StreamGroup> =
        groups.mapNotNull { group ->
            val kept = group.streams.filter { !isNonVideo(it) }
            if (kept.isEmpty()) null else group.copy(streams = kept)
        }

    /// Whether a stream survives the user's keyword + safety + numeric filters (Settings > Streams). Default
    /// preferences pass everything, so this is a no-op until the user opts in. Mirrors Apple
    /// `passesUserFilters`.
    fun passesUserFilters(s: StreamSource, prefs: SourcePrefsSnapshot = installedReading): Boolean {
        val kids = prefs.isKids
        if (!kids && prefs.noFiltersActive) return true // fast path: nothing opted in (and not a Kids profile)
        val text = qualityText(s)
        if (kids) {
            // Kids profile: always hide explicit content and CAM/fake junk, whatever the user filters say.
            if (isAdultContent(text) || junkClass(text) != null) return false
        }
        if (prefs.noFiltersActive) return true
        // The Require (include) terms are ALWAYS a hard require in both Avoid modes. The Hide (exclude)
        // terms only DROP here when avoidBehavior == "hide"; in "rank" mode they stop dropping and instead
        // sink the score in computeScore. On a Kids profile the Avoid words always DROP (a parental hide
        // tool), whatever avoidBehavior says.
        val avoidRanks = prefs.avoidBehavior == "rank" && !kids
        if (!avoidRanks && prefs.patterns.matches(text)) return false
        if (prefs.keywordsAreRegex) {
            if (!avoidRanks) prefs.excludeRegex?.let { if (it.containsMatchIn(text)) return false }
            prefs.includeRegex?.let { if (!it.containsMatchIn(text)) return false }
        } else {
            val exclude = prefs.excludeTerms
            val include = prefs.includeTerms
            if (!avoidRanks && exclude.any { text.contains(it) }) return false
            if (include.isNotEmpty() && include.none { text.contains(it) }) return false
        }
        when (prefs.safetyMode) {
            "balanced" -> if (junkClass(text) != null) return false
            "strict" -> if (junkClass(text) != null || implausibleForResolution(text)) return false
            else -> {}
        }
        // Instant-only keeps cached debrid + plain direct links; a media-server direct play from your own
        // box is instant by definition, so exempt it or it would be hidden by this filter.
        if (prefs.instantOnly && !s.isMediaServer && !isCached(s, text)) return false
        if (prefs.hideDeadTorrents && sourceType(s, text) == SourceType.TORRENT) {
            val seeders = seederCount(text)
            if (seeders == 0) return false // explicitly-dead swarm
        }
        if (prefs.excludeAV1 && boundedMatch(text, "av1")) return false // no Apple AV1 hw decode
        if (prefs.hdrOnly && rangeTag(text) == null) return false
        if (prefs.maxResolution > 0 && resolution(text) > prefs.maxResolution) return false // cap known res
        if (prefs.minResolution > 0) {
            val res = knownResolution(text)
            if (res != null && res < prefs.minResolution) return false // floor KNOWN res; unlabelled kept (#117)
        }
        if (prefs.hideUnknownResolution && knownResolution(text) == null) return false // (#117)
        // Best-effort audio-language filter (#117): drop ONLY when the parse POSITIVELY identifies a single
        // foreign-audio release (languageScore's conservative negative case).
        if (prefs.preferredAudioOnly && languageScore(s, text, prefs) < 0) return false
        if (prefs.maxFileSizeGB > 0) {
            val gb = if (sizeGB(text) > 0) sizeGB(text) else sizeMB(text) / 1024
            if (gb > 0 && gb > prefs.maxFileSizeGB) return false // unknown-size sources pass
        }
        return !prefs.limits.active || prefs.limits.admits(s)
    }

    /// Explicit-content blocklist for Kids profiles, matched as bounded tokens. Mirrors Apple
    /// `isAdultContent`.
    private fun isAdultContent(text: String): Boolean {
        val terms = listOf("xxx", "porn", "porno", "hentai", "brazzers", "onlyfans", "nsfw", "jav", "camgirl")
        return terms.any { boundedMatch(text, it) }
    }

    /// Drop streams that fail the user filters, and any group left empty. Always strips non-video
    /// diagnostic pseudo-streams first (unconditional on Apple too). No-op filtering when nothing is set
    /// (and not a Kids profile). Mirrors Apple `applyUserFilters`.
    /**
     * The optional title-match filter (#172): hide streams whose release name matches [target] below [threshold]
     * percent. A stream naming no release always stays, and so does every stream when the filter would leave none,
     * so a strict setting never makes a title look like it has no sources. Mirrors Apple `titleMatched`.
     */
    fun titleMatched(groups: List<StreamGroup>, target: SourceTitleMatch.Target?, threshold: Int): List<StreamGroup> {
        if (threshold <= 0 || target == null) return groups
        val kept = groups.mapNotNull { group ->
            val streams = group.streams.filter {
                it.archive != null || SourceTitleMatch.passes(listOf(it.filename, it.description, it.title), target, threshold)
            }
            if (streams.isEmpty()) null else group.copy(streams = streams)
        }
        // Keep refusal rows visible, but they cannot suppress the fallback for ordinary sources.
        return if (kept.any { group -> group.streams.any { it.archive == null } }) kept else groups
    }

    fun applyUserFilters(
        groups: List<StreamGroup>,
        prefs: SourcePrefsSnapshot = installedReading,
    ): List<StreamGroup> {
        val stripped = stripNonVideo(groups)
        if (prefs.noFiltersActive && !prefs.isKids) return stripped
        return stripped.mapNotNull { group ->
            val kept = group.streams.filter { passesUserFilters(it, prefs) }
            if (kept.isEmpty()) null else group.copy(streams = kept)
        }
    }

    // ---- Smart Source Selection (Lane A) score offsets ----

    /// The Prefer-term boost plus, when Avoid behavior is "rank", the Avoid-term demotion. +2500 is a
    /// within-tier lift small enough that prefer + cache (+8000) + the max quality spread (4313) stays under
    /// the 15000 tier step; -20000 sinks a source below the quality spread but keeps it above the -100000
    /// junk floor so it stays visible. Mirrors Apple `chipScoreOffset`.
    fun chipScoreOffset(text: String, prefs: SourcePrefsSnapshot): Int {
        var offset = 0
        if (prefs.preferTerms.isNotEmpty() && prefs.preferTerms.any { text.contains(it) }) {
            offset += 2500
        }
        if (prefs.avoidBehavior == "rank" && avoidMatches(text, prefs)) {
            offset -= 20_000
        }
        return offset
    }

    /// Whether the stream text matches the viewer's Avoid (Hide / exclude) terms, honoring regex vs
    /// substring mode. Used only by the "rank" Avoid path. Mirrors Apple `avoidMatches`.
    private fun avoidMatches(text: String, prefs: SourcePrefsSnapshot): Boolean {
        if (prefs.patterns.matches(text)) return true
        if (prefs.keywordsAreRegex) {
            return prefs.excludeRegex?.containsMatchIn(text) ?: false
        }
        return prefs.excludeTerms.any { text.contains(it) }
    }

    // ---- Audio-language demotion ----

    /// Audio-language markers per ISO code. Full words use substring matching; short codes and CJK glyphs
    /// are checked bounded. Deliberately conservative. Mirrors Apple `langTokens`.
    private val langTokens: Map<String, List<String>> = mapOf(
        "en" to listOf("english", "🇬🇧", "🇺🇸"),
        "es" to listOf("spanish", "español", "espanol", "castellano", "latino"),
        "fr" to listOf("french", "français", "francais", "truefrench", "vostfr"),
        "de" to listOf("german", "deutsch"),
        "it" to listOf("italian", "italiano"),
        "pt" to listOf("portuguese", "português", "portugues", "dublado", "legendado"),
        "hi" to listOf("hindi", "🇮🇳"),
        "ja" to listOf("japanese", "日本", "日本語"),
        "ko" to listOf("korean", "한국", "korsub"),
        "zh" to listOf("chinese", "mandarin", "cantonese", "中文", "中字", "国语", "粤语", "简体", "繁體"),
        "ar" to listOf("arabic", "العربية"),
        "ru" to listOf("russian", "русск"),
    )

    /// Subtitle-context tokens that also live in [langTokens] (korsub = Korean SUBS, vostfr = French SUBS,
    /// legendado = Portuguese SUBS): they must NOT drive the foreign-AUDIO demotion. Mirrors Apple
    /// `subtitleContextTokens`.
    private val subtitleContextTokens: Set<String> = setOf("korsub", "vostfr", "legendado")
    private val audioMarkers = langTokens.values.flatten().filterNot { it in subtitleContextTokens }

    // A file can identify the language of a commentary track or subtitles without making any
    // claim about the main audio. Keep explicit audio declarations, even on the same line.
    private val ancillaryLanguage by lazy {
        val language = audioMarkers.filter { it.all(Char::isLetter) }.joinToString("|") { Regex.escape(it) }
        Regex("""(?i)(?<![a-z0-9])(?:sub(?:titles?)?(?:$language)|(?:$language)[ ._-]+(?:subbed|subtitles?|commentary))(?![a-z0-9])""")
    }
    // Scope a labelled subtitle language to its own field. In particular, leave the next
    // "Audio: ..." intact on a combined track line.
    private val subtitleField = Regex(
        """(?i)(?<![a-z0-9])sub(?:s|titles?)?(?:[ \t]*[:=][ \t]*|[ \t]+)(?!audio\b)[\p{L}]{2,24}(?![\p{L}0-9])""",
    )
    private val explicitAudio = Regex("""(?i)(?<![a-z0-9])audio[ .:_=-]+$""")
    internal fun dialogueTags(text: String): String {
        if (!text.contains("sub", true) && !text.contains("commentary", true)) return text
        val main = subtitleField.replace(text, " ")
        return ancillaryLanguage.replace(main) {
            if (explicitAudio.containsMatchIn(main.take(it.range.first))) it.value else " "
        }
    }

    /// Demote ONLY a release that clearly advertises a single foreign audio language (and not the viewer's).
    /// Priority is the viewer's SELECTED audio language; a release carrying that language, or any
    /// multi-language release, is never demoted. If NONE of the preferred codes are detectable by
    /// [langTokens], keep the release (score 0) rather than over-hide (#136). Mirrors Apple `languageScore`.
    fun languageScore(source: StreamSource, text: String, prefs: SourcePrefsSnapshot = installedReading): Int {
        val preferred = prefs.audioLanguages
        if (preferred.isEmpty()) return 0
        // Technical tags are slices of the cleaned fields. Without any literal audio
        // marker there, no language can be demoted. Skip reparsing the individual fields.
        val full = qualityText(source)
        if (audioMarkers.none { it in full }) return 0
        if (preferred.any { claimsLanguage(text, it) }) return 0 // carries the viewer's language: rank normally
        if (isMultiLanguage(text)) return 0 // multi-language: never demote
        // We can only judge "clearly foreign" against a viewer language we can actually detect (#136).
        if (preferred.none { langTokens[it] != null }) return 0
        // Single, clearly-foreign release: match the foreign token only in the technical-tags portion, which
        // also skips the title after an add-on name that carries only the quality (see streamTechnicalTags).
        val tags = dialogueTags(streamTechnicalTags(source))
        val foreign = langTokens.keys.filter { !preferred.contains(it) }
        return if (foreign.any { claimsAudioLanguage(tags, it) }) -5000 else 0
    }

    /// True when `text` advertises language `code` (full words by substring, short codes + CJK glyphs
    /// bounded). Mirrors Apple `claimsLanguage`.
    private fun claimsLanguage(text: String, code: String): Boolean =
        (langTokens[code] ?: emptyList()).any { token ->
            token in text && (token.length > 3 || boundedMatch(text, token))
        }

    /// True when `text` advertises AUDIO language `code`, ignoring subtitle-context tokens (korsub / vostfr
    /// / legendado) so a burned-in-subtitle release is never read as foreign audio. Mirrors Apple
    /// `claimsAudioLanguage`.
    private fun claimsAudioLanguage(text: String, code: String): Boolean =
        (langTokens[code] ?: emptyList()).any { token ->
            if (subtitleContextTokens.contains(token)) return@any false
            token in text && (token.length > 3 || boundedMatch(text, token))
        }

    /// The ISO codes `text` plausibly advertises, using the SAME [langTokens] map + boundary matching the
    /// ranker uses. Case-insensitive; sorted, de-duplicated. Public reuse point for a language-index client.
    /// Mirrors Apple `languageCodesAdvertised`.
    fun languageCodesAdvertised(text: String): List<String> {
        val lowered = text.lowercase()
        return langTokens.keys.filter { claimsLanguage(lowered, it) }.sorted()
    }

    /// True when a release advertises more than one audio language (explicit multi/dual markers, two or more
    /// distinct detected languages, or two or more country flags). Mirrors Apple `isMultiLanguage`.
    fun isMultiLanguage(text: String): Boolean {
        if (text.contains("multi") || text.contains("dual")) return true
        if (langTokens.keys.count { claimsLanguage(text, it) } >= 2) return true
        return flagCount(text) >= 2
    }

    /// Number of country-flag emoji in `text` (a pair of regional-indicator scalars U+1F1E6..U+1F1FF, so
    /// the scalar count over two is the flag count). Mirrors Apple `flagCount`.
    private fun flagCount(text: String): Int {
        var indicators = 0
        var i = 0
        while (i < text.length) {
            val cp = text.codePointAt(i)
            if (cp in 0x1F1E6..0x1F1FF) indicators++
            i += Character.charCount(cp)
        }
        return indicators / 2
    }

    // ---- Provider classification (intra-tier hook; offset is neutral 0 today) ----

    /// Known debrid / usenet services detected from the stream text. Mirrors Apple `ServiceProvider`.
    enum class ServiceProvider {
        REAL_DEBRID, ALL_DEBRID, PREMIUMIZE, TORBOX, DEBRID_LINK, OFFCLOUD, EASYNEWS, UNKNOWN
    }

    /// Service detection. The two-letter tags are only honoured with their "+" suffix or in brackets.
    /// Mirrors Apple `provider`.
    fun provider(text: String): ServiceProvider {
        if (isRealDebrid(text)) return ServiceProvider.REAL_DEBRID
        if (text.contains("alldebrid") || text.contains("all-debrid") || text.contains("[ad+]") ||
            "ad+" in text && matches(text, """\bad\+""")) return ServiceProvider.ALL_DEBRID
        if (text.contains("premiumize") || text.contains("[pm+]") ||
            "pm+" in text && matches(text, """\bpm\+""")) return ServiceProvider.PREMIUMIZE
        if (text.contains("torbox") || text.contains("[tb+]") ||
            "tb+" in text && matches(text, """\btb\+""")) return ServiceProvider.TORBOX
        if (text.contains("debrid-link") || text.contains("debridlink") || text.contains("[dl+]")) return ServiceProvider.DEBRID_LINK
        if (text.contains("offcloud") || text.contains("[oc+]")) return ServiceProvider.OFFCLOUD
        if (text.contains("easynews")) return ServiceProvider.EASYNEWS
        return ServiceProvider.UNKNOWN
    }

    /// Intra-tier provider preference. NEUTRAL: no service is favoured or penalised. Kept as the hook for a
    /// future user-configurable per-provider order. Mirrors Apple `providerOffset`.
    fun providerOffset(provider: ServiceProvider): Int = 0

    /// Matches the Real-Debrid service name plus the bracketed/delimited "RD"/"RD+" tags. Mirrors Apple
    /// `isRealDebrid`.
    fun isRealDebrid(text: String): Boolean {
        if (text.contains("realdebrid") || text.contains("real-debrid") || text.contains("real debrid")) return true
        return "rd" in text && matches(text, """\brd\+?\b""")
    }

    // ---- Scoring ----

    private data class ScoredStream(val stream: StreamSource, val score: Int, val index: Int)

    /// The within-tier seeder tiebreak cap, held strictly below the tier-step headroom so a hot swarm never
    /// lets a torrent cross its source-type tier. Mirrors Apple `seederTiebreakCap`.
    private const val SEEDER_TIEBREAK_CAP = 180

    /// Default per-add-on cap for the flat picker so one add-on returning thousands of near-duplicate
    /// sources cannot bury every other add-on's answers.
    private const val PER_ADDON_CAP = 12

    // Add-ons can reuse an ID across episodes, refreshed files and delivery types.
    // Preserve field boundaries for language detection. No URL, hash or request headers are retained.
    private data class ScoreKey(
        val title: String, val description: String?, val quality: String?, val filename: String?,
        val mediaServer: Boolean, val usenet: Boolean, val torrent: Boolean,
        val hasUrl: Boolean, val hasHash: Boolean, val preferences: String, val demoted: Boolean,
    )

    private val scoreCache = ConcurrentHashMap<ScoreKey, Int>()

    /// Drop memoized scores; called when ranking preferences or pins change (scores embed them). Mirrors
    /// Apple `invalidateCaches`.
    fun invalidateCaches() {
        scoreCache.clear()
    }

    /// A score is reusable only when the fields read by computeScore and the preferences agree.
    fun score(source: StreamSource, prefs: SourcePrefsSnapshot = installedReading): Int {
        if (source.archive != null) return -1_000_000
        // Add-ons may reuse a handle for a changed title. Never reuse a demotion after a list match changes.
        val demoted = prefs.patterns.active && prefs.avoidBehavior == "rank" && prefs.patterns.matches(qualityText(source))
        val key = ScoreKey(
            source.title, source.description, source.quality, source.filename,
            source.isMediaServer, source.isUsenet, source.isTorrent,
            source.url != null, source.infoHash != null, prefs.cacheTag, demoted,
        )
        scoreCache[key]?.let { return it }
        val value = computeScore(source, prefs)
        if (scoreCache.size > 32_768) scoreCache.clear()
        scoreCache[key] = value
        return value
    }

    private fun computeScore(source: StreamSource, prefs: SourcePrefsSnapshot): Int {
        val text = qualityText(source)
        val height = resolution(text)
        var score = height
        // Source ladder: STRICT, the dominant within-resolution key (a remux must beat a bigger WEB-DL).
        score += sourceGrade(text) ?: 0
        // Only a positive display tag earns range credit. A bare profile can still guide the decoder.
        score += when (rangeTag(text)) {
            "DV" -> 45
            "HDR10+" -> 24
            "HDR10", "HDR" -> 18
            else -> 0
        }
        // File size: a small final tiebreak (cap +12), never a primary signal.
        score += minOf((sizeGB(text) * 0.15), 12.0).toInt()
        // Audio ladder (object-based > lossless > lossy).
        if (text.contains("atmos")) score += 26
        else if (text.contains("dts:x") || text.contains("dtsx") || text.contains("dts-x")) score += 24
        else if (text.contains("truehd") || text.contains("true-hd")) score += 20
        else if (text.contains("dts-hd ma") || text.contains("dts-hd.ma") || text.contains("dts-ma")) score += 16
        else if (text.contains("dts-hd") || text.contains("dts hd") || text.contains("dtshd") || text.contains("flac") || text.contains("lpcm") || boundedMatch(text, "pcm")) score += 12
        else if (text.contains("eac3") || text.contains("e-ac3") || text.contains("dd+") || text.contains("ddp") || text.contains("ddplus")) score += 8
        else if (text.contains("dts")) score += 6
        else if (text.contains("ac3") || boundedMatch(text, "dd") || text.contains("dolby digital")) score += 4
        // AV1: many Android TV boxes still software-decode 4K AV1; nudge toward HEVC/H.264 peers.
        if (boundedMatch(text, "av1")) {
            score -= if (height == 4000) 1500 else 150
        }
        // 3D releases render as a split frame on a flat panel.
        if (boundedMatch(text, "3d") || "sbs" in text && boundedMatch(text, """hsbs|half[ .\-_]?sbs|sbs[ .\-_]?3d""")) score -= 2000
        // Hardcoded-subtitle rips are watchable but defaced.
        if (text.contains("korsub") || boundedMatch(text, "hc")) score -= 200
        // Preferred-language demotion: a release that clearly advertises a foreign audio language (and no
        // preferred one) sinks 5,000 points, enough to fall below a same-cache same-type peer one resolution
        // tier down. Untagged releases (most English originals) are never penalised.
        score += languageScore(source, text, prefs)
        // Smart Source Selection (Lane A): the Prefer boost and, in "rank" mode, the Avoid demotion.
        score += chipScoreOffset(text, prefs)
        // Cached dominates within its tier (+8000 clears the max quality spread).
        val cached = isCached(source, text)
        if (cached) score += 8000
        // Source type is the top-level key (15000-spaced tier weight, from the user's typeOrder).
        val type = sourceType(source, text, cached)
        score += prefs.tierWeight(type)
        // Provider weighting is neutral. Only classify a service when a caller needs its identity.
        // Raw torrents live or die by swarm health; a dead swarm sinks, a hot one earns a capped tiebreak.
        if (type == SourceType.TORRENT) {
            seederCount(text)?.let { seeders ->
                score += if (seeders == 0) -800 else minOf(seeders * 8, SEEDER_TIEBREAK_CAP)
            }
        }
        // Fake-quality + junk guards sink a source below every legitimate stream. NOT applied to a
        // media-server source: that is the user's OWN file on their OWN box.
        if (!source.isMediaServer) {
            if (implausibleForResolution(text, height)) score -= 100_000
            if (junkClass(text) != null) score -= 100_000
        }
        return score
    }

    // ---- Source-type classification ----

    /// Classify a stream into the five user-rankable source categories. Mirrors Apple `sourceType`. A
    /// media-server direct-play copy is tiered purely by its [StreamSource.isMediaServer] provenance flag
    /// (the Android analogue of the Apple `vortxProvider != nil` check), regardless of the text below.
    private fun sourceType(source: StreamSource, text: String, cached: Boolean? = null): SourceType {
        if (source.isMediaServer) return SourceType.MEDIA_SERVER
        if (source.isUsenet) return SourceType.USENET
        if (text.contains("usenet") || text.contains("nzb") || text.contains("easynews") || text.contains("📰")) return SourceType.USENET
        // Resolved torrent = debrid/cached, detected STRUCTURALLY (add-on-agnostic). A RAW torrent has an
        // infoHash and NO url; once a debrid/cached service resolves it, the stream gains a direct url while
        // keeping the original infoHash. So url + infoHash together means "a torrent a service already
        // resolved to an instant link" -> debrid tier, no matter how the add-on formats (or fails to tag)
        // its service tag, and regardless of any negative cache marker. Without this, a url+infoHash stream
        // carrying an unrecognized/uncached tag form falls through to .direct (tier 0, below torrents) -- the
        // "played a torrent over my debrid" regression. Mirrors Apple StreamRanking.swift:624
        // (`if s.url != nil, s.infoHash != nil { return .debrid }`), in the same position (after usenet,
        // before the tag branches).
        if (source.url != null && source.infoHash != null) return SourceType.DEBRID
        if ('[' in text && matches(text, """\[(rd|ad|pm|tb|dl|oc|ed|st|db|pp|putio)([+⚡⏳⬇🔄]|\s+download|\s+[cu])?\]""")) return SourceType.DEBRID
        if ((')' in text || "⚡" in text || "⏳" in text || "⬇" in text) &&
            matches(text, """(?<![a-z0-9])(rd|ad|pm|tb|dl|oc|ed|st|db|pp)(?![a-z0-9])\s*[⚡⏳⬇)]""") ||
            "(instant" in text && matches(text, """\(instant\s+(rd|ad|pm|tb|dl|oc|ed|st|db|pp)\)""")
        ) return SourceType.DEBRID
        if (text.contains("debrid") || text.contains("premiumize") || text.contains("torbox") ||
            text.contains("offcloud") || text.contains("pikpak") || text.contains("put.io")
        ) return SourceType.DEBRID
        if (source.isTorrent) return SourceType.TORRENT
        if (cached ?: isCached(source, text)) return SourceType.DEBRID
        return SourceType.DIRECT
    }

    // A cache miss is not a direct link or a grant to start a provider transfer.
    internal fun reportsCacheMiss(source: StreamSource) = cacheMiss(qualityText(source))

    private fun cacheMiss(text: String) = "uncached" in text ||
        boundedMatch(text, """(?:un|non)[ ._-]*cached|not[ ._-]+(?:cached|instant|ready|available)|cached[\s:=._()\[\]-]+false""") ||
        matches(text, """❌|⏳|⬇|🎟|\[(?:rd|ad|pm|tb|dl|oc|ed|st|db|pp|putio)\s+download\]""")

    internal fun hasCachedBadge(source: StreamSource): Boolean {
        val text = qualityText(source)
        return !cacheMiss(text) && cachedBadge(text)
    }

    private fun cachedBadge(text: String) =
        text.contains("⚡") || "+]" in text && matches(text, """\[(rd|ad|pm|tb|dl|oc|ed|st|db|pp|putio)\+\]""") ||
        "instant" in text && matches(text, """instant\s*(rd|ad|pm|tb|dl|oc|ed|st|db|pp|putio)(?![a-z0-9])""") ||
        "cached" in text && boundedMatch(technicalTags(text), "cached") || text.contains("🎫")

    /// Whether this stream plays instantly (debrid-cached / direct). Explicit add-on markers override the
    /// handle-shape heuristic. Order matters: "uncached" contains "cached", so negatives test first. Mirrors
    /// Apple `isCached`.
    private fun isCached(source: StreamSource, text: String): Boolean {
        if (cacheMiss(text)) return false
        if (cachedBadge(text)) return true
        // Plain URL with no contrary marker = instant. EXACT Apple parity (StreamRanking.swift:1236
        // `s.url != nil && s.infoHash == nil`), replacing the earlier `!source.isTorrent` shorthand which
        // silently diverged three ways: a RESOLVED torrent (url + infoHash, no marker) read cached (+8000)
        // where Apple keeps it uncached; an unmarked USENET .nzb (url == null) read cached, so it wrongly
        // survived Instant-only and wore a "Cached" badge; and ytId/externalUrl streams read cached. The
        // same-prefs cross-platform rank order must match Apple, so the shape test is now identical.
        return source.url != null && source.infoHash == null
    }

    // ---- Text parsing ----

    private val regexCache = ConcurrentHashMap<String, Regex>()
    // Filtering, the immediate Watch pick and the sorted list all inspect the same descriptions.
    private class QualityFacts(val text: String) {
        val nonVideo = nonVideoMarkers.any { it in text }
        // Tiers, row badges and the player menu share the label for these exact four text fields.
        @Volatile private var cachedLabel: String? = null
        val label: String get() = cachedLabel ?: qualityLabel(text).also { cachedLabel = it }
    }
    private val textCache = ConcurrentHashMap<List<String?>, QualityFacts>()

    private fun re(pattern: String): Regex = regexCache.getOrPut(pattern) {
        runCatching { Regex(pattern) }.getOrElse { Regex(Regex.escape(pattern)) }
    }

    /// Whether `pattern` matches anywhere in `text`, via the compiled-pattern cache. Mirrors Apple
    /// `matches`.
    fun matches(text: String, pattern: String): Boolean = re(pattern).containsMatchIn(text)

    /// `pattern` matched only at delimiter boundaries (no alphanumeric on either side), so "ts" can't fire
    /// inside DTS or "hc" inside HEVC. Text is lowercase. Mirrors Apple `boundedMatch`.
    fun boundedMatch(text: String, pattern: String): Boolean {
        // Avoid a native matcher for absent short literal tags. Leave regex patterns and
        // every possible hit to the same delimiter check, including overlapping matches.
        if (pattern.length in 1..8 && pattern.all { it in 'a'..'z' || it in '0'..'9' } && pattern !in text) return false
        return matches(text, "(?<![a-z0-9])(?:$pattern)(?![a-z0-9])")
    }

    private fun firstMatch(text: String, pattern: String): String? = re(pattern).find(text)?.value

    /// The stream's quality text: name + description + quality + filename, lowercased, with the variation
    /// selector + container extensions stripped and add-on template blobs removed BEFORE any token is
    /// parsed. Mirrors Apple `qualityText` (name + description + behaviorHints.filename). Two installed
    /// add-ons can share a handle but disagree about the tracks, so cache only by the actual text.
    /// [StreamSource.filename] carries the real release tags many debrid/torrent add-ons put there.
    private fun qualityText(source: StreamSource): String = qualityFacts(source).text

    private fun qualityFacts(source: StreamSource): QualityFacts {
        val key = listOf(source.title, source.description, source.quality, source.filename)
        textCache[key]?.let { return it }
        val facts = QualityFacts(cleanedText(key))
        if (textCache.size > 32_768) textCache.clear()
        textCache[key] = facts
        return facts
    }

    // A line break inside a field may wrap a measurement. Separate fields cannot complete
    // one another, e.g. a description ending in "Seeders:" and a file named "2160.mkv".
    private val countTail = Regex("""(?:👤|(?<![a-z0-9])(?:seed(?:er)?s?|peers?|leechers?))[:\s\p{Zs}]*\z""")
    private val unitHead = Regex("""^[\s\p{Zs}]*(?:[gm]i?b|seed(?:er)?s|peers?|leechers?)(?![a-z0-9])""")
    private val explicitUncached = Regex("""\{\s*uncached\s*\}""")
    private val containerExtension = Regex("""\.(ts|m2ts|mkv|mp4|avi|webm|mov)(?![a-z0-9])""")

    private fun couldJoinMeasurement(left: String, right: String): Boolean {
        val first = right.firstOrNull { !it.isWhitespace() } ?: return false
        val last = left.lastOrNull { !it.isWhitespace() } ?: return false
        if (first.isDigit()) return !last.isDigit() && countTail.containsMatchIn(left)
        return last.isDigit() && unitHead.containsMatchIn(right)
    }

    /// Clean first so stripping an extension or template cannot reveal a new measurement
    /// across fields. Keep ordinary joined signatures intact for keyword and continuity checks.
    private fun cleanedText(fields: List<String?>): String = buildString {
        var previous: String? = null
        for (raw in fields) {
            if (raw == null) continue
            val lower = if ('\uFE0F' in raw) raw.lowercase().replace("\uFE0F", "") else raw.lowercase()
            // An explicit {uncached} warning overrides a direct-looking link. Other template
            // content, including {cached} or suggested quality, still grants nothing.
            val text = stripTemplateBlobs(if ('{' in lower && "uncached" in lower)
                explicitUncached.replace(lower, " uncached ") else lower)
            val field = if ('.' in text) containerExtension.replace(text, "") else text
            if (previous != null) append(if (couldJoinMeasurement(previous, field)) " | " else " ")
            append(field)
            if (previous == null || field.isNotBlank()) previous = field
        }
    }

    /// Remove add-on template blobs (any `{ … }` run) before classification. Bounded passes so a
    /// pathological input can't spin. Mirrors Apple `stripTemplateBlobs`.
    private fun stripTemplateBlobs(text: String): String {
        if (!text.contains("{")) return text
        val re = re("""\{[^{}]*\}""")
        var out = text
        repeat(4) {
            if (!out.contains("{")) return out
            val replaced = re.replace(out, " ")
            if (replaced == out) return out
            out = replaced
        }
        return out
    }

    /// The technical-tags substring (from the first year or resolution marker onward), where cache/audio
    /// language tags live. Mirrors Apple `technicalTags`.
    private fun technicalTags(text: String): String {
        val start = technicalTagsStart(text) ?: return text
        return text.substring(start)
    }

    /// Where the first year or resolution marker starts in [text], or null when it has none.
    private fun technicalTagsStart(text: String): Int? {
        val marker = firstMatch(text, """(?:19|20)\d{2}|2160p?|1080p?|720p?|480p?""") ?: return null
        return text.indexOf(marker).takeIf { it >= 0 }
    }

    /// The technical tags of a whole source: the one reading the audio language demotion, the "Only my audio
    /// language" filter and the row's language codes share. An add-on name often carries only the quality
    /// ("Lantern\n1080p") ahead of the release name, so when the rest (description, quality and file name)
    /// has its own year or resolution, the title words between the two are skipped too and
    /// "The.French.Harbor.2026" claims no French. Tags in the name after its quality still count. Otherwise
    /// it reads the whole text as [technicalTags] does. Matches Apple and the web, read by the shared vectors.
    private val episodeAudioMember = Regex("""(?i)(?<![a-z0-9])(?:s[0-9]{1,4}[ ._-]*ep?[ ._-]*[0-9]{1,4}|[0-9]{1,2}x[0-9]{1,3})(?![0-9])""")
    private fun streamTechnicalTags(source: StreamSource): String {
        val name = cleanedText(listOf(source.title))
        // An add-on may put a complete pack description before the file.
        // A second copy of the show name after the first quality tag would
        // otherwise turn Russian Doll, for example, into a Russian audio claim.
        val file = source.filename
        val marker = file?.let { episodeAudioMember.find(it) }
        val member = if (file == null || marker == null || marker.range.first == 0) file else {
            val tail = file.drop(marker.range.last + 1)
            val tags = technicalTags(tail)
            if (tags != tail && EpisodeAudioText.titleWords(tail.dropLast(tags.length))) tags
            else EpisodeAudioText.technicalLabels(file.drop(marker.range.first))
        }
        var echoed = false
        val description = if (file == null || member == null || !source.description.orEmpty().contains(file)) source.description
            else source.description?.lineSequence()?.joinToString("\n") { line ->
                val trimmed = line.trimEnd()
                if (!trimmed.endsWith(file)) line else {
                    echoed = true
                    trimmed.dropLast(file.length) + member
                }
            }
        val rest = cleanedText(listOf(description, source.quality, member.takeUnless { echoed }))
        val nameStart = technicalTagsStart(name)
        val restStart = technicalTagsStart(rest)
        if (nameStart == null || restStart == null) return technicalTags(
            if (!echoed && file == member) qualityText(source) else "$name $rest")
        return name.substring(nameStart) + " " + rest.substring(restStart)
    }

    // Consume width and height together so even a recognised width (720 × 576) is never
    // treated as a second height. Token boundaries still exclude embedded ids like x1080p.
    private val heightToken = Regex(
        """(?<![a-z0-9])(?:[0-9]{3,5}\s*[x×]\s*)?(2160|1440|1080|720|576|540|480)[pi]?(?![a-z0-9])""",
    ).toPattern()
    private val measurementSuffix = Regex(
        """(?:\.[0-9]+)?[\p{Zs}\s]*[gm]i?b(?![a-z0-9])""" +
            // An unsupported height still makes the first number a width. Keep '720 x264' intact.
            """|[\p{Zs}\s]*(?:×|x(?!26[45](?![a-z0-9])))[\p{Zs}\s]*[0-9]{3,5}""" +
            // A count followed by a size ("540 seeds 576 MB") contains no video height.
            """|[\p{Zs}\s]+(?:seed(?:er)?s|peers?|leechers?)[\p{Zs}\s]+[0-9]+(?:\.[0-9]+)?[\p{Zs}\s]*[gm]i?b(?![a-z0-9])""" +
            // Counts can precede both names ("2160 seeders 7 peers") or follow them
            // ("1080 Seeds 2160 | Peers 7" still starts with a bare height).
            """|[\p{Zs}\s]+seed(?:er)?s[\p{Zs}\s]+[0-9]+[\p{Zs}\s]+(?:peers?|leechers?)(?![a-z0-9]|[\p{Zs}\s]*[:0-9])""" +
            """|[\p{Zs}\s]+(?:seed(?:er)?s|peers?|leechers?)(?![a-z0-9]|[\p{Zs}\s]*[:0-9])""",
        RegexOption.IGNORE_CASE,
    ).toPattern()
    private val countLabel = Regex(
        """(?<![a-z0-9])(?:seed(?:er)?s?[\p{Zs}\s]*:[\p{Zs}\s]*|(?:peers?|leechers?)[:\p{Zs}\s]+)[0-9]+|""" +
            DISPLAY_SEEDERS, RegexOption.IGNORE_CASE,
    ).toPattern()

    /** Only inspect bare heights. Keep the original measurements intact for size and swarm scoring. */
    private fun measuredNumber(text: String, start: Int, end: Int): Boolean {
        if (end < text.length && measurementSuffix.matcher(text).region(end, text.length).lookingAt()) return true
        var before = start
        while (before > 0 && (text[before - 1] == ':' || text[before - 1].isWhitespace())) before--
        if (before > 0 && text[before - 1] == '\uFE0F') before--
        if (before >= 2 && text.startsWith("👤", before - 2)) return true
        var word = before
        while (word > 0 && text[word - 1].isLetter()) word--
        return before - word in 4..8 && countLabel.matcher(text).region(word, text.length).useTransparentBounds(true).lookingAt()
    }

    private inline fun highestHeight(text: String, accepts: (Int) -> Boolean): Int {
        var highest = 0
        val matcher = heightToken.matcher(text)
        while (matcher.find()) {
            if (matcher.start(1) == matcher.start() && matcher.end(1) == matcher.end() &&
                measuredNumber(text, matcher.start(), matcher.end())) continue
            val height = matcher.group(1)!!.toInt()
            if (!accepts(height)) continue
            if (height == 2160) return height
            highest = maxOf(highest, height)
        }
        return highest
    }

    /// The highest explicit height wins over marketing tokens, including a 1080p encode of a UHD disc.
    internal fun knownResolution(t: String): Int? = when (val height = highestHeight(t) { true }) {
        2160 -> 4000
        0 -> if (("4k" in t || "uhd" in t) && boundedMatch(t, "4k|uhd")) 4000 else null
        else -> height
    }

    private fun resolution(t: String): Int = knownResolution(t) ?: 100

    // Release tags may use underscores. A bare profile number is routing evidence only.
    private const val DISPLAY_DOLBY_VISION =
        """dolby[ ._-]?vision|dovi(?:hdr)?|dv(?:hdr|[ ._-]?p?[578])?|bl\+?rpu|p(?:rofile[ ._-]?)?7(?:\.[0-9])?[ ._-]?(?:fel|mel)"""
    private val deniedRange = Regex(
        """(?<![a-z0-9])(?:no|not|non|without)[ ._-]+(?:$DISPLAY_DOLBY_VISION|hdr(?:10(?:\+|p|plus)?)?|hlg)(?![a-z0-9])""",
    )

    // Remove just the negated marker. "No.DV.HDR10" still advertises an HDR10 fallback.
    private fun positiveRangeText(text: String): String =
        if ("no" in text || "without" in text) deniedRange.replace(text, " ") else text

    private fun isDolbyVisionText(text: String): Boolean =
        boundedMatch(positiveRangeText(text), """$DISPLAY_DOLBY_VISION|p(?:rofile[ ._-]?)?[578](?:\.[0-9])?""")

    private fun isDolbyVisionDisplayText(text: String): Boolean {
        if ("dv" !in text && "do" !in text && "rpu" !in text && "fel" !in text && "mel" !in text) return false
        return boundedMatch(positiveRangeText(text), DISPLAY_DOLBY_VISION)
    }

    internal enum class EpisodePicture(private val vision: Boolean, private val hdr: Boolean) {
        SDR(false, false), HDR(false, true), DV(true, false), DV_HDR(true, true);

        fun changesFrom(other: EpisodePicture) =
            (if (vision == other.vision) 0 else 1) + (if (hdr == other.hdr) 0 else 1)
    }

    // signature() places the actual filename last. Ignore the add-on heading and the show name.
    // An ordinary numbered release with a full technical suffix can identify SDR without an SDR tag.
    internal fun episodePicture(text: String?): EpisodePicture? {
        val marker = text?.let { episodeAudioMember.findAll(it).lastOrNull() } ?: return null
        val tags = text.substring(marker.range.last + 1).lowercase()
        val vision = isDolbyVisionDisplayText(tags)
        val hdr = hdrTag(tags) != null
        return when {
            vision && hdr -> EpisodePicture.DV_HDR
            vision -> EpisodePicture.DV
            hdr -> EpisodePicture.HDR
            boundedMatch(tags, "sdr") || knownResolution(tags) != null && sourceGrade(tags) != null &&
                codecTag(tags) != null -> EpisodePicture.SDR
            else -> null
        }
    }

    private fun rangeTag(text: String): String? = if (isDolbyVisionDisplayText(text)) "DV" else hdrTag(text)

    private fun hdrTag(text: String): String? {
        if ("hdr" !in text && "hlg" !in text) return null
        val positive = positiveRangeText(text)
        return when {
            boundedMatch(positive, """hdr10(?:\+|p|plus)""") -> "HDR10+"
            boundedMatch(positive, "hdr10") -> "HDR10"
            boundedMatch(positive, "(?:dv|dovi)?hdr|hlg") -> "HDR"
            else -> null
        }
    }

    private const val DISPLAY_SEEDERS =
        """(?<![a-z0-9])seed(?:s|ers)\s+([0-9]{1,7})(?=\s*[|,/]?\s*(?:peers?|leech(?:ers|es)?)(?![a-z]))"""

    /// File size in GB, folding "GiB"/"GB"; 0 when absent or only MB-sized. Clamped so adversarial text
    /// can't overflow. Mirrors Apple `sizeGB`.
    private fun sizeGB(t: String): Double {
        if ("gb" !in t && "gib" !in t) return 0.0
        val m = firstMatch(t, """(\d+(?:\.\d+)?)\s*g(i)?b""") ?: return 0.0
        val digits = m.lowercase().replace("gib", "").replace("gb", "").trim()
        return minOf(digits.toDoubleOrNull() ?: 0.0, 100_000.0)
    }

    private fun sizeMB(t: String): Double {
        if ("mb" !in t && "mib" !in t) return 0.0
        val m = firstMatch(t, """(\d+(?:\.\d+)?)\s*m(i)?b""") ?: return 0.0
        val digits = m.lowercase().replace("mib", "").replace("mb", "").trim()
        return digits.toDoubleOrNull() ?: 0.0
    }

    /// Seeder count where torrent add-ons print it ("👤 47" or "Seeders: 47"). Clamped at the parse
    /// boundary. Mirrors Apple `seederCount`.
    private fun seederCount(text: String): Int? {
        val patterns = listOf("""👤[:\s]*([0-9]+)""", """(?<![a-z0-9])seed(er)?s?\s*:\s*([0-9]+)""")
        for (pattern in patterns) {
            firstMatch(text, pattern)?.let { m ->
                val digits = m.filter { it.isDigit() }
                digits.toLongOrNull()?.let { return minOf(it, 1_000_000L).toInt() }
            }
        }
        return null
    }

    /// True when the stream advertises a resolution but its KNOWN file size is far too small to be real at
    /// that resolution. Conservative floors; false when size is unknown. Mirrors Apple
    /// `implausibleForResolution`.
    private fun implausibleForResolution(text: String, height: Int = resolution(text)): Boolean {
        if (height != 4000 && height != 1080) return false
        val gb = sizeGB(text)
        val mb = if (gb > 0) gb * 1024 else sizeMB(text)
        if (mb <= 0) return false
        val isEpisode = firstMatch(text, """s\d{1,2}[ ._-]?e\d{1,2}""") != null ||
            text.contains("season") || text.contains("episode")
        if (height == 4000) {
            return mb < (if (isEpisode) 700 else 1800)
        }
        if (height == 1080) {
            return mb < (if (isEpisode) 150 else 600)
        }
        return false
    }

    /// Theatrical-rip / fake-release class, null for anything legitimate. Mirrors Apple `junkClass`.
    internal fun junkClass(text: String): String? {
        if (("cam" in text || "print" in text) &&
            boundedMatch(text, """h[dq][ .\-_]?cam(rip)?|cam[ .\-_]?rip|s[ .\-]+print""")) return "CAM"
        if (("telesyn" in text || "ts" in text) &&
            boundedMatch(text, """telesynch?|hd[ .\-_]?ts(rip)?|ts[ .\-_]?rip""")) return "TS"
        if (("telecine" in text || "tc" in text) &&
            boundedMatch(text, """telecine|hd[ .\-_]?tc""")) return "TC"
        if (text.contains("screener") || ("scr" in text || "dvd" in text) &&
            boundedMatch(text, """(dvd|bd|br|web|hd)[ .\-_]?scr|p(re)?dvd(rip)?""")) return "SCR"
        if (text.contains("workprint")) return "Workprint"
        if (boundedMatch(text, "r5")) return "R5"
        if (("1xbet" in text || "note" in text || "up" in text || "enhanc" in text || "grad" in text) &&
            boundedMatch(text, """1xbet|read[ .\-_]?note|(?<!not[ .\-_])(?<!non[ .\-_])(upscaled?|up[ .\-_]?rez)|ai[ .\-_]?(upscaled?|enhanced?)|re[ .\-_]?graded?""")) return "Upscaled"
        if ("cam" !in text && "ts" !in text && "scr" !in text) return null
        val hasGoodSource = text.contains("remux") || text.contains("bluray") || text.contains("blu-ray") ||
            boundedMatch(text, """b[dr][ .\-_]?rip|web[ .\-_]?(dl|rip)?|hdtv|dvd[ .\-_]?rip""")
        if (hasGoodSource) return null
        if (boundedMatch(text, "cam")) return "CAM"
        if (boundedMatch(text, "ts")) return "TS"
        if (boundedMatch(text, "scr")) return "SCR"
        return null
    }

    /// The playable handle for de-duplication: the url/infoHash before the `#name#desc` suffix
    /// [com.vortx.android.engine.EngineState] encodes into [StreamSource.id].
    private fun handleOf(source: StreamSource): String = source.id.substringBefore('#')
}
