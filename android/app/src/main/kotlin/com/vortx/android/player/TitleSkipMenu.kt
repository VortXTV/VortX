package com.vortx.android.player

import android.content.SharedPreferences
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.model.Playable
import com.vortx.android.model.TrackPreferencesStore
import com.vortx.android.profile.UserProfile
import com.vortx.android.skip.AutoSkipCountdownPolicy
import com.vortx.android.skip.AutoSkipKinds
import com.vortx.android.skip.CueEvidence
import com.vortx.android.skip.MountedSkipIdentity
import com.vortx.android.skip.SegmentCandidate
import com.vortx.android.skip.SegmentChoice
import com.vortx.android.skip.SkipMode
import com.vortx.android.skip.SkipSegment.Kind
import com.vortx.android.skip.TitleSkipChoices
import com.vortx.android.skip.TitleSkipKey
import com.vortx.android.skip.TitleSkipPlan
import com.vortx.android.sources.TrackViewer
import kotlin.math.roundToLong

internal class TitleSkipSettings(
    val series: Boolean, val choices: TitleSkipChoices, val failed: Boolean,
    val current: () -> Boolean, val save: (TitleSkipChoices) -> Boolean,
)

// A signed-out owner can still have a prepared selection. Only an account has a roster mount.
internal fun CaptionViewer.isLocalSkipViewer() = mount == null && key == CaptionViewer.key("signed-out", UserProfile.OWNER_ID)

/** Bind once to a verified selection. A new profile cannot adopt a previous player's callbacks. */
@Composable
internal fun rememberTitleSkipSettings(
    store: TrackPreferencesStore, title: MountedSkipIdentity?, playable: Playable,
    viewer: TrackViewer?, caption: CaptionViewer?,
): TitleSkipSettings? {
    if (title == null || caption == null || playable.privateSession != null) return null
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return null
    if (viewer == null && !remember(caption) { caption.isLocalSkipViewer() }) return null
    val profile = viewer?.profileId ?: UserProfile.OWNER_ID
    if (playable.playbackContext?.owner?.profileId?.let { it != profile } == true) return null
    val key = remember(store, caption, title, viewer) { TitleSkipKey.forViewer(viewer?.scope ?: caption.key, title) }
    fun admitted() = store.canEditPriorities && caption == CaptionViewer.current(app) &&
        (viewer == null || viewer.retainedBy(TrackViewer.current(app)))
    fun read() = if (admitted()) store.titleSkips(key) else null
    var saved by remember(key) { mutableStateOf(read()) }
    var failed by remember(key) { mutableStateOf(false) }
    DisposableEffect(key) {
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, changed ->
            if (changed == null || changed.endsWith(".${key.digest}")) saved = read()
        }
        store.skipKindPrefs.registerOnSharedPreferenceChangeListener(listener)
        saved = read()
        onDispose { store.skipKindPrefs.unregisterOnSharedPreferenceChangeListener(listener) }
    }
    val choices = saved ?: return null
    fun current() = admitted() && saved == choices
    return TitleSkipSettings(key.series, choices, failed, ::current) { next ->
        val accepted = current() && store.saveTitleSkips(key, choices, next)
        if (accepted) saved = next.copy(recovering = false)
        failed = !accepted
        accepted
    }
}

internal fun PlayerState.acceptsTitleSkipEdit(live: PlayerState, current: Boolean) =
    current && durationMs > 0 && durationMs == live.durationMs && seekLoad == live.seekLoad &&
        !seekPending && !live.seekPending && seekRevision == live.seekRevision &&
        !live.hasEnded && !live.hasError && live.engineFallbackReason == null

internal fun titleSkipPage(kind: Kind) = when (kind) {
    Kind.INTRO -> ControlSheet.TITLE_INTRO
    Kind.RECAP -> ControlSheet.TITLE_RECAP
    Kind.CREDITS -> ControlSheet.TITLE_CREDITS
    Kind.PREVIEW -> error("No preview preference")
}

internal val ControlSheet.titleSkipKind get() = when (this) {
    ControlSheet.TITLE_INTRO -> Kind.INTRO
    ControlSheet.TITLE_RECAP -> Kind.RECAP
    ControlSheet.TITLE_CREDITS -> Kind.CREDITS
    else -> null
}

internal val ControlSheet.editingTitleSkips get() = this == ControlSheet.TITLE_SKIPS || titleSkipKind != null

private fun Kind.titleId() = when (this) {
    Kind.INTRO -> R.string.title_skip_intro
    Kind.RECAP -> R.string.title_skip_recap
    Kind.CREDITS -> R.string.title_skip_credits
    Kind.PREVIEW -> error("No preview preference")
}

private fun SkipMode.label() = when (this) {
    SkipMode.INHERIT -> R.string.title_skip_inherit
    SkipMode.AUTO -> R.string.title_skip_auto
    SkipMode.ASK -> R.string.title_skip_ask
    SkipMode.NEVER -> R.string.title_skip_never
}

internal class TitleSkipMenu(
    private val series: Boolean, private val choices: TitleSkipChoices, private val plan: TitleSkipPlan,
    private val delay: Int, private val kinds: AutoSkipKinds, private val active: Kind?,
    private val failed: Boolean = false, private val save: (TitleSkipChoices) -> Unit, private val skip: () -> Unit,
) {
    fun heading(page: ControlSheet) = page.titleSkipKind?.titleId() ?:
        if (series) R.string.title_skip_series else R.string.title_skip_movie

    fun options(page: ControlSheet, text: (Int, Array<out Any>) -> String): List<SheetOption> = buildList {
        fun words(id: Int, vararg args: Any) = text(id, args)
        fun onOff(enabled: Boolean) = words(if (enabled) R.string.title_skip_on else R.string.title_skip_off)
        fun status(label: String, detail: String = "") {
            add(SheetOption(label, false, detail, enabled = false, isStatus = true))
        }
        if (failed || choices.recovering) {
            val message = if (failed) R.string.title_skip_failed else R.string.title_skip_recover
            add(SheetOption(words(message), false, enabled = false, isFailure = true, isStatus = true))
        }
        val kind = page.titleSkipKind
        if (kind == null) {
            status(words(R.string.title_skip_local))
            for (type in listOf(Kind.INTRO, Kind.RECAP, Kind.CREDITS)) {
                val choice = choices[type]
                val mode = words(choice.mode.label())
                val detail = if (!choice.prompt && choice.mode != SkipMode.NEVER)
                    words(R.string.title_skip_hidden, mode) else mode
                add(SheetOption(words(type.titleId()), false, detail, dismissOnPick = false,
                    showChevron = true, opens = titleSkipPage(type)))
            }
            add(SheetOption(words(R.string.title_skip_strict), choices.requireAgreement, onOff(choices.requireAgreement),
                dismissOnPick = false) { save(choices.copy(requireAgreement = !choices.requireAgreement)) })
            status(words(R.string.title_skip_strict_hint))
            if (active != null) add(SheetOption(words(playerSkipWords(active).manual), false, onPick = skip))
            add(SheetOption(words(if (series) R.string.title_skip_forget_series else R.string.title_skip_forget_movie),
                false, enabled = choices != TitleSkipChoices(), dismissOnPick = false) { save(TitleSkipChoices()) })
            return@buildList
        }
        val selected = choices[kind]
        val markers = plan.timeline.segments.filter { it.kind == kind }
        if (markers.isEmpty()) status(words(R.string.title_skip_missing))
        for (marker in markers) {
            val reason = when (plan.evidence[marker]) {
                CueEvidence.PENDING -> R.string.title_skip_waiting
                CueEvidence.CONFLICT -> R.string.title_skip_conflict
                CueEvidence.AGREED -> R.string.title_skip_agreed
                CueEvidence.SINGLE -> if (choices.requireAgreement) R.string.title_skip_unconfirmed else R.string.title_skip_single
                else -> R.string.title_skip_manual
            }
            val seconds = marker.automaticDelaySeconds(delay, kinds).toInt()
            val result = when {
                seconds > 0 -> words(R.string.title_skip_delay, seconds)
                marker.promptVisible -> words(R.string.title_skip_button)
                else -> words(R.string.title_skip_menu_only)
            }
            status(words(R.string.title_skip_range, formatTime((marker.start * 1000).roundToLong()),
                formatTime((marker.end * 1000).roundToLong()), result), words(reason))
        }
        // These are observations only. The skip action always lands at the protected boundary above.
        val observed = plan.observations.asSequence().filter { it.kind == kind }.map { cue ->
            val source = when {
                cue.source == SegmentCandidate.Source.CHAPTER -> R.string.title_skip_chapter
                cue.source == SegmentCandidate.Source.SERVER -> R.string.title_skip_server
                cue.releaseMatched && cue.identityMatched -> R.string.title_skip_verified
                else -> R.string.title_skip_estimate
            }
            words(source, formatTime((cue.start * 1000).roundToLong()), formatTime((cue.end * 1000).roundToLong()))
        }.distinct().take(4).toList()
        if (observed.size > 1) observed.forEach { status(it) }
        for (mode in SkipMode.entries) {
            val detail = when (mode) {
                SkipMode.AUTO -> words(R.string.title_skip_delay, delay.takeIf { it > 0 } ?: AutoSkipCountdownPolicy.DEFAULT_DELAY_SECONDS)
                SkipMode.ASK -> words(R.string.title_skip_ask_hint)
                SkipMode.NEVER -> words(R.string.title_skip_never_hint)
                SkipMode.INHERIT -> ""
            }
            add(SheetOption(words(mode.label()), selected.mode == mode, detail, isChoice = true, dismissOnPick = false) {
                save(choices.with(kind, selected.copy(mode = mode)))
            })
        }
        val visible = selected.prompt && selected.mode != SkipMode.NEVER
        add(SheetOption(words(R.string.title_skip_prompt), visible, onOff(visible), enabled = selected.mode != SkipMode.NEVER,
            dismissOnPick = false) { save(choices.with(kind, selected.copy(prompt = !selected.prompt))) })
        status(words(R.string.title_skip_cancel_hint))
        add(SheetOption(words(R.string.title_skip_reset), false, enabled = selected != SegmentChoice(),
            dismissOnPick = false) { save(choices.with(kind, SegmentChoice())) })
    }
}
