package com.vortx.android.sources

import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.StreamSource

/**
 * The parsed facts a row adds to its searched words: the ranker's quality label (Other adds nothing) and its
 * tags, the same readings Apple's list index adds. Kept apart from the pure matcher in [SourceSearch] so the
 * matcher and the list policy stay free of the ranker.
 */
internal fun sourceSearchFacts(source: StreamSource): List<String> =
    listOfNotNull(StreamRanking.qualityLabel(source).takeIf { it != "Other" }) + StreamRanking.flavorTags(source)
