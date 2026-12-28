package com.vortx.android.player

/** Attach a reason to its intended row only. The player can still be confirming a different choice. */
internal data class TrackChoice(val id: Int, val reason: Int)

/**
 * Per-loaded-engine admission for the initial automatic track choices.
 *
 * Engines are allowed to publish the audio and subtitle inventories at different times.  A single
 * "tracks selected" bit therefore makes the first audio-only snapshot decide that subtitles are Off
 * forever.  Keep the two inventories independent, while making a viewer's explicit choice terminal for
 * that track type until this engine is replaced.
 *
 * This deliberately models *selectable* inventory, rather than a guessed media-ready event.  An empty
 * subtitle list is a valid final result, so add-on fallback is allowed once audio is settled instead of
 * waiting indefinitely for an embedded subtitle that does not exist.
 */
internal data class TrackSelectionPhases(
    val audio: DefaultTrackPhase = DefaultTrackPhase.WAITING_FOR_INVENTORY,
    val subtitle: DefaultTrackPhase = DefaultTrackPhase.WAITING_FOR_INVENTORY,
    val addonAttempted: Boolean = false,
    val poolAttempted: Boolean = false,
    val audioChoice: TrackChoice? = null,
    val subtitleChoice: TrackChoice? = null,
    val audioMatch: Boolean? = null,
    val automaticAddon: Boolean = false,
    private val audioInventory: List<PlayerTrack> = emptyList(),
    private val subtitleInventory: List<PlayerTrack> = emptyList(),
) {
    /** Ignore selection echoes and display details. A late variant or reused ID can change defaults. */
    fun observing(audioTracks: List<PlayerTrack>, subtitleTracks: List<PlayerTrack>): TrackSelectionPhases {
        val voices = audioTracks.map { it.copy(selected = false, fileAudio = false) }
        val captions = subtitleTracks.map { it.copy(selected = false, inspection = null) }
        if (voices == audioInventory && captions == subtitleInventory) return this
        val retryAudio = voices != audioInventory && audio == DefaultTrackPhase.DEFAULT_APPLIED
        val retryCaption = !poolAttempted && subtitle == DefaultTrackPhase.DEFAULT_APPLIED
        return copy(
            audioInventory = voices, subtitleInventory = captions,
            audio = if (retryAudio) DefaultTrackPhase.WAITING_FOR_INVENTORY else audio,
            subtitle = if (retryCaption) DefaultTrackPhase.WAITING_FOR_INVENTORY else subtitle,
            audioChoice = if (retryAudio) null else audioChoice,
            subtitleChoice = if (retryCaption) null else subtitleChoice,
        )
    }

    fun automaticDefaults(
        hasSelectableAudio: Boolean,
        hasSelectableSubtitle: Boolean,
    ): AutomaticTrackDefaults = AutomaticTrackDefaults(
        selectAudio = audio == DefaultTrackPhase.WAITING_FOR_INVENTORY && hasSelectableAudio,
        selectSubtitle = !poolAttempted && subtitle == DefaultTrackPhase.WAITING_FOR_INVENTORY && hasSelectableSubtitle,
    )

    fun apply(defaults: AutomaticTrackDefaults): TrackSelectionPhases = copy(
        audio = if (defaults.selectAudio) DefaultTrackPhase.DEFAULT_APPLIED else audio,
        subtitle = if (defaults.selectSubtitle) DefaultTrackPhase.DEFAULT_APPLIED else subtitle,
    )

    fun holdAudio(): TrackSelectionPhases = copy(audio = DefaultTrackPhase.HELD_BY_EXPLICIT_SELECTION)

    fun holdSubtitle(): TrackSelectionPhases = copy(subtitle = DefaultTrackPhase.HELD_BY_EXPLICIT_SELECTION,
        automaticAddon = false, subtitleChoice = null)

    /** Only a confirmed audio-language change may reopen automatic subtitles. Never reopen manual Off. */
    fun followAudio(matches: Boolean?): TrackSelectionPhases {
        if (matches == null || matches == audioMatch ||
            (subtitle == DefaultTrackPhase.HELD_BY_EXPLICIT_SELECTION && !automaticAddon)) return this
        return copy(audioMatch = matches, subtitle = DefaultTrackPhase.WAITING_FOR_INVENTORY,
            addonAttempted = false, poolAttempted = false, automaticAddon = false, subtitleChoice = null)
    }

    /**
     * The automatic add-on fallback may proceed after audio's default is settled.  It must not replace a
     * manual Off, an embedded manual pick, or a user-selected external track.  If the embedded inventory
     * is already selectable, its default has to run first; if it is empty, there is nothing to wait for.
     */
    fun mayAttemptAddon(hasSelectableSubtitle: Boolean): Boolean =
        !poolAttempted && !addonAttempted &&
            audio != DefaultTrackPhase.WAITING_FOR_INVENTORY &&
            subtitle != DefaultTrackPhase.HELD_BY_EXPLICIT_SELECTION &&
            (subtitle != DefaultTrackPhase.WAITING_FOR_INVENTORY || !hasSelectableSubtitle)

    /**
     * Pool fallback is last: wait for the add-on lookup to settle and preserve any matching add-on.
     * The existing audio/embedded/manual admission remains authoritative.
     */
    fun mayAttemptPool(
        hasSelectableSubtitle: Boolean,
        addonLookupSettled: Boolean,
        hasPreferredAddon: Boolean,
    ): Boolean = !poolAttempted && addonLookupSettled && !hasPreferredAddon &&
        mayAttemptAddon(hasSelectableSubtitle)

    /**
     * Reserve once per loaded engine without changing the subtitle phase observed by the effect
     * that owns the download. A phase change here would cancel that same in-flight effect.
     */
    fun recordPoolSelection(): TrackSelectionPhases = copy(poolAttempted = true)

    fun recordAddonAttempt(): TrackSelectionPhases = copy(addonAttempted = true)

    /** An automatic add-on was selected to fulfil the profile preference, so preserve it like a user pick. */
    fun recordAddonSelection(): TrackSelectionPhases = holdSubtitle().copy(addonAttempted = true, automaticAddon = true)
}

internal enum class DefaultTrackPhase {
    WAITING_FOR_INVENTORY,
    DEFAULT_APPLIED,
    HELD_BY_EXPLICIT_SELECTION,
}

internal data class AutomaticTrackDefaults(
    val selectAudio: Boolean,
    val selectSubtitle: Boolean,
) {
    val isEmpty: Boolean get() = !selectAudio && !selectSubtitle
}
