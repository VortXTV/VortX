package com.vortx.android.model

import android.content.Context
import android.content.res.Resources
import com.vortx.android.BuildConfig
import com.vortx.android.VortXApplication
import com.vortx.android.player.subtitles.SubtitleTimingContract
import com.vortx.android.profile.LastStreamStore
import com.vortx.android.profile.ProfileStore
import com.vortx.android.profile.UserProfile
import com.vortx.android.sources.trackViewerScope
import com.vortx.android.trickplay.PreviewSharing
import com.vortx.android.skip.AutoSkipKinds
import com.vortx.android.skip.IntroPromptTiming
import com.vortx.android.skip.TitleSkipChoices
import com.vortx.android.skip.TitleSkipKey
import com.vortx.android.sync.SessionOwnerSnapshot
import com.vortx.android.trailer.TrailerAutoplay
import java.security.MessageDigest

/**
 * Player audio/subtitle auto-selection preferences plus the video upscaling preset. The Android port of
 * Apple `app/Sources/Player/TrackPreferences.swift` (the `TrackPreferences` struct, its `ForcedPolicy`
 * enum, the `VideoUpscaling` preset enum, and the `PlaybackSettings.videoUpscaling` persistence).
 *
 * Persistence uses [android.content.SharedPreferences] (the direct analogue of Apple's `UserDefaults`,
 * and the pattern the sibling `SearchHistoryStore`/`AuthIdentityStore` ports already use). The stored keys
 * and value encoding (comma-joined language lists, the raw enum storage strings) MATCH Apple's keys so the
 * values ride the same cross-device settings-backup blob (`doc.settings`) once `SettingsBackup` is ported.
 */
data class TrackPreferences(
    /** Preferred languages in priority order, as ISO codes (e.g. ["en", "ja"]). */
    val audioLanguages: List<String>,
    val subtitleLanguages: List<String>,
    /** What subtitles to show when you DID get your preferred audio language. */
    val forcedPolicy: ForcedPolicy,
    /** Track titles to skip. Opting into tagged SDH captions exempts only the literal SDH term. */
    val rejectTerms: List<String>,
    val audioRole: AudioRole = AudioRole.ANY,
    val preferDefaultAudio: Boolean = false,
    val preferSdh: Boolean = false,
    val followPlayingAudio: Boolean = false,
    val regional: RegionalTrackPreferences = RegionalTrackPreferences(),
    /** One episode's opening request. It does not change the viewer's caption policy. */
    @Transient internal val episodeAudio: com.vortx.android.player.PlaybackAudioIntent? = null,
) {
    enum class AudioRole { ANY, DESCRIPTION, HEARING_IMPAIRED }

    /** Subtitle policy once the preferred audio language was obtained. Storage strings match Apple's rawValues. */
    enum class ForcedPolicy(val storageValue: String, val label: String) {
        OFF("off", "Off"),               // never auto-show subtitles once you have your audio language
        FORCED("forced", "Forced only"), // only forced subtitles (foreign-dialogue captions)
        ALWAYS("always", "Always on");   // always show full subtitles in your language

        companion object {
            /** Apple defaults to `.forced` when the stored value is absent/unknown. */
            fun fromStorage(raw: String?): ForcedPolicy =
                entries.firstOrNull { it.storageValue == raw } ?: FORCED
        }
    }

    companion object {
        /** Curated language choices for the settings UI (first = stored ISO code). Mirrors Apple `commonLanguages`. */
        val commonLanguages: List<Pair<String, String>> = listOf(
            "en" to "English", "es" to "Spanish", "fr" to "French", "de" to "German",
            "it" to "Italian", "pt" to "Portuguese", "hi" to "Hindi", "ja" to "Japanese",
            "ko" to "Korean", "zh" to "Chinese", "ar" to "Arabic", "ru" to "Russian",
            "tr" to "Turkish", "nl" to "Dutch", "pl" to "Polish", "sv" to "Swedish",
        )

        /** The device's preferred languages as ISO codes, deduplicated, used as the default. Mirrors Apple `deviceLanguages`. */
        val deviceLanguages: List<String>
            get() {
                val seen = LinkedHashSet<String>()
                val locales = Resources.getSystem().configuration.locales
                for (i in 0 until locales.size()) {
                    val code = locales[i].language.lowercase()
                    if (code.isNotEmpty()) seen.add(code)
                }
                return if (seen.isEmpty()) listOf("en") else seen.toList()
            }
    }
}

/**
 * Video upscaling / quality preset, mapped to libmpv (gpu-next / libplacebo) scaler + debanding options.
 * The Android port of Apple `VideoUpscaling`. Applied as a BASELINE during player setup; `.standard` is
 * intentionally a no-op (keeps VortX's existing sharp libplacebo default). Storage strings match Apple's
 * rawValues so a synced/backed-up value round-trips across platforms.
 */
enum class VideoUpscaling(val storageValue: String, val label: String, val detail: String) {
    PERFORMANCE("performance", "Performance", "Fastest. Best for a constrained device or to save battery."),
    STANDARD("standard", "Standard", "Sharp default with debanding. Recommended for most devices."),
    HIGH_QUALITY("highQuality", "High Quality", "Sharper upscaling for capable GPUs. Heavier; not for weak hardware."),
    ANIME4K("anime4k", "Anime4K", "Anime-tuned neural upscaling. Very GPU-heavy. Use on animation only.");

    /** mpv option (key, value) pairs for this preset, applied during player setup. `.standard` is empty (baseline untouched). */
    val mpvOptions: List<Pair<String, String>>
        get() = when (this) {
            STANDARD -> emptyList()
            PERFORMANCE -> listOf(
                "scale" to "bilinear", "cscale" to "bilinear", "dscale" to "bilinear",
                "deband" to "no", "dither-depth" to "no",
            )
            HIGH_QUALITY -> listOf(
                "scale" to "ewa_lanczossharp", "cscale" to "ewa_lanczossharp", "dscale" to "mitchell",
                "deband" to "yes", "deband-iterations" to "2", "dither-depth" to "auto",
            )
            ANIME4K -> listOf(
                "scale" to "bilinear", "cscale" to "bilinear", "dscale" to "bilinear", "deband" to "no",
            )
        }

    /**
     * File names for the Anime4K shader chain (Mode A: restore + upscale, Medium CNN variants), in chain
     * order. The full flavor bundles these under `assets/shaders/` and the libmpv engine extracts + applies
     * them via `glsl-shaders` ([com.vortx.android.player.mpv.Anime4KShaders]); the play flavor ships no libmpv,
     * so [ANIME4K] is not offered there (see [androidChoices]).
     */
    val glslShaderFileNames: List<String>
        get() = when (this) {
            ANIME4K -> listOf(
                "Anime4K_Clamp_Highlights.glsl",
                "Anime4K_Restore_CNN_M.glsl",
                "Anime4K_Upscale_CNN_x2_M.glsl",
                "Anime4K_AutoDownscalePre_x2.glsl",
                "Anime4K_AutoDownscalePre_x4.glsl",
                "Anime4K_Upscale_CNN_x2_S.glsl",
            )
            else -> emptyList()
        }

    companion object {
        fun fromStorage(raw: String?): VideoUpscaling? = entries.firstOrNull { it.storageValue == raw }

        /**
         * Implemented Android presets. Anime4K is offered ONLY on the full flavor, whose libmpv engine can
         * extract and apply the bundled GLSL chain; the play flavor (ExoPlayer only, no libmpv, no GLSL hook)
         * omits it rather than offering a dead control.
         */
        val androidChoices: List<VideoUpscaling> =
            if (BuildConfig.FLAVOR == "full") entries.toList() else entries.filterNot { it == ANIME4K }
    }
}

/**
 * SharedPreferences-backed accessor for [TrackPreferences] and [VideoUpscaling], the Android analogue of
 * Apple's `TrackPreferences.current`/`.save()` and `PlaybackSettings.videoUpscaling` (both on `UserDefaults`).
 *
 * [isConstrainedDevice] is Android's live `PerformanceMode.isConstrainedDevice` result. It controls the
 * default preset. Anime4K is effective on the full flavor and falls back to the default on the play flavor
 * (no libmpv); either way the stored value remains intact for cross-platform round trips.
 */
class TrackPreferencesStore internal constructor(
    context: Context,
    private val isConstrainedDevice: Boolean,
    private val currentViewer: () -> TrackPreferenceViewer?,
) {
    constructor(context: Context, isConstrainedDevice: Boolean = false) :
        this(context, isConstrainedDevice, trackViewerReader(context.applicationContext))

    private val prefs = context.applicationContext.getSharedPreferences(PREFS_FILE, Context.MODE_PRIVATE)
    private val viewer = currentViewer()
    private val priorities by lazy { context.applicationContext.getSharedPreferences(PRIORITIES_FILE, Context.MODE_PRIVATE) }
    internal val canEditPriorities: Boolean get() = viewer != null && viewer == currentViewer()

    /** Current preferences: device languages plus sensible defaults until the user customizes them. */
    val current: TrackPreferences
        get() {
            val saved = viewer?.takeIf { it == currentViewer() }?.let { priorities.getStringSet(it.key, null) }.orEmpty()
            return TrackPreferences(
                audioLanguages = list(prefs.getString(KEY_AUDIO, null)) ?: TrackPreferences.deviceLanguages,
                subtitleLanguages = list(prefs.getString(KEY_SUBTITLE, null)) ?: TrackPreferences.deviceLanguages,
                forcedPolicy = TrackPreferences.ForcedPolicy.fromStorage(prefs.getString(KEY_FORCED, null)),
                rejectTerms = list(prefs.getString(KEY_REJECT, null)) ?: listOf("commentary", "sdh"),
                audioRole = TrackPreferences.AudioRole.entries.singleOrNull { it.name in saved } ?: TrackPreferences.AudioRole.ANY,
                preferDefaultAudio = "defaultAudio" in saved,
                preferSdh = "sdh" in saved,
                followPlayingAudio = "followAudio" in saved,
                regional = RegionalTrackPreferences.read(saved),
            )
        }

    fun save(p: TrackPreferences) {
        if (viewer != currentViewer()) return
        prefs.edit()
            .putString(KEY_AUDIO, p.audioLanguages.joinToString(","))
            .putString(KEY_SUBTITLE, p.subtitleLanguages.joinToString(","))
            .putString(KEY_FORCED, p.forcedPolicy.storageValue)
            .putString(KEY_REJECT, p.rejectTerms.joinToString(","))
            .apply()
        savePriorities(p)
    }

    internal fun savePriorities(p: TrackPreferences) {
        if (viewer == null || viewer != currentViewer()) return
        val saved = buildSet {
            if (p.audioRole != TrackPreferences.AudioRole.ANY) add(p.audioRole.name)
            if (p.preferDefaultAudio) add("defaultAudio")
            if (p.preferSdh) add("sdh")
            if (p.followPlayingAudio) add("followAudio")
            p.regional.store(this)
        }
        priorities.edit().putStringSet(viewer.key, saved.takeIf { it.isNotEmpty() }).apply()
    }

    /**
     * Video upscaling preset. Default is hardware-aware: a constrained device gets [VideoUpscaling.PERFORMANCE],
     * everything else [VideoUpscaling.STANDARD]. Anime4K is effective on the full flavor (its libmpv engine
     * extracts + applies the bundled GLSL chain); on the play flavor, which has no libmpv, a stored/synced
     * Anime4K value falls back to the hardware-aware default while the STORED value stays intact for
     * cross-platform round trips. Mirrors Apple `PlaybackSettings.videoUpscaling`.
     */
    var videoUpscaling: VideoUpscaling
        get() {
            val stored = VideoUpscaling.fromStorage(prefs.getString(KEY_UPSCALING, null))
            if (stored != null) {
                if (stored == VideoUpscaling.ANIME4K && BuildConfig.FLAVOR != "full") {
                    return if (isConstrainedDevice) VideoUpscaling.PERFORMANCE else VideoUpscaling.STANDARD
                }
                return stored
            }
            return if (isConstrainedDevice) VideoUpscaling.PERFORMANCE else VideoUpscaling.STANDARD
        }
        set(value) {
            prefs.edit().putString(KEY_UPSCALING, value.storageValue).apply()
        }

    /** Whether external subtitle rows should be limited to the preferred subtitle language chain. */
    var subtitlesOnlyPreferred: Boolean
        get() = prefs.getBoolean(KEY_SUB_ONLY_PREFERRED, false)
        set(value) {
            prefs.edit().putBoolean(KEY_SUB_ONLY_PREFERRED, value).apply()
        }

    var prefersAddonSubtitles: Boolean
        get() = prefs.getBoolean(KEY_PREFER_ADDON_SUBTITLES, false)
        set(value) { prefs.edit().putBoolean(KEY_PREFER_ADDON_SUBTITLES, value).apply() }

    /**
     * Automatic subtitle timing (subtitle timing design S1 and 5.9). Off means VortX never changes subtitle
     * timing by itself: no reference attempt, no community shift, no candidate check; a saved hand timing is
     * still restored. The community shift also needs the remote `subtitleSync` gate. One account-wide bool on
     * Apple's key that rides the settings blob. Default on.
     */
    var autoSubtitleTiming: Boolean
        get() = prefs.getBoolean(KEY_AUTO_SUBTITLE_TIMING, SubtitleTimingContract.AUTO_TIMING_DEFAULT)
        set(value) { prefs.edit().putBoolean(KEY_AUTO_SUBTITLE_TIMING, value).apply() }

    /**
     * When ON, the auto-picked AUDIO track follows the preferred SUBTITLE language chain, so a viewer who
     * sets a subtitle language also gets audio in that language without maintaining two lists. Mirrors Apple
     * `matchAudioSub` (iOSSettingsView.swift:101, :351): stored as the exact "1"/"0" string Apple writes, so
     * the value round-trips across devices on the same key. Default OFF. Read by [TrackSelector.select].
     */
    var matchAudioSub: Boolean
        get() = prefs.getString(KEY_MATCH_AUDIO_SUB, "0") == "1"
        set(value) {
            prefs.edit().putString(KEY_MATCH_AUDIO_SUB, if (value) "1" else "0").apply()
        }

    internal val skipKindPrefs by lazy {
        context.applicationContext.getSharedPreferences(AUTO_SKIP_KINDS_FILE, Context.MODE_PRIVATE)
    }

    // Store only opt-outs, separately from the legacy delay, backups and synced settings.
    internal var autoSkipKinds: AutoSkipKinds
        get() {
            val key = viewer?.takeIf { it == currentViewer() }?.key ?: return AutoSkipKinds()
            val manual = runCatching { skipKindPrefs.getStringSet(key, null) }.getOrNull().orEmpty()
            return AutoSkipKinds(intro = "intro" !in manual, recap = "recap" !in manual)
        }
        set(value) {
            val key = viewer?.takeIf { it == currentViewer() }?.key ?: return
            val manual = buildSet {
                if (!value.intro) add("intro")
                if (!value.recap) add("recap")
            }
            skipKindPrefs.edit().putStringSet(key, manual.takeIf { it.isNotEmpty() }).apply()
        }

    // A separate key in the same local-only file keeps countdown opt-outs independent.
    internal var introPromptSeconds: Int
        get() {
            val key = viewer?.takeIf { it == currentViewer() }?.key ?: return 0
            return IntroPromptTiming.clamp(runCatching { skipKindPrefs.getInt("prompt.$key", 0) }.getOrDefault(0))
        }
        set(value) {
            val key = viewer?.takeIf { it == currentViewer() }?.key ?: return
            val edit = skipKindPrefs.edit()
            if (value == 0) edit.remove("prompt.$key") else edit.putInt("prompt.$key", IntroPromptTiming.clamp(value))
            edit.apply()
        }

    // Same local-only file and renewable access check as the intro offset. No catalogue ids in keys.
    internal fun titleSkips(title: TitleSkipKey): TitleSkipChoices? {
        val owner = viewer?.takeIf { it == currentViewer() } ?: return null
        val key = "title.${owner.keys.bound}.${title.digest}"
        val choices = runCatching {
            if (!skipKindPrefs.contains(key)) TitleSkipChoices()
            else skipKindPrefs.getString(key, null)?.let(TitleSkipChoices::decode)
        }.getOrNull() ?: TitleSkipChoices.Unreadable
        return choices.takeIf { owner == currentViewer() }
    }

    internal fun saveTitleSkips(title: TitleSkipKey, expected: TitleSkipChoices, next: TitleSkipChoices): Boolean {
        val owner = viewer ?: return false
        if (titleSkips(title) != expected) return false
        val key = "title.${owner.keys.bound}.${title.digest}"
        val edit = skipKindPrefs.edit()
        val replacement = next.copy(recovering = false)
        if (replacement == TitleSkipChoices()) edit.remove(key) else edit.putString(key, replacement.encode())
        if (owner != currentViewer()) return false
        edit.apply()
        return titleSkips(title) == replacement
    }

    // Keep sound choices and spoiler controls out of the device-wide backup. A retired screen must
    // neither read another viewer's preferences nor save its switches against a new mount.
    internal val trailerPrefs by lazy {
        context.applicationContext.getSharedPreferences(TRAILER_AUTOPLAY_FILE, Context.MODE_PRIVATE)
    }

    internal var trailerAutoplay: TrailerAutoplay
        get() {
            val key = viewer?.takeIf { it == currentViewer() }?.key ?: return TrailerAutoplay.DISABLED
            return TrailerAutoplay.decode(trailerPrefs.getString(key, null))
        }
        set(value) {
            val key = viewer?.takeIf { it == currentViewer() }?.key ?: return
            trailerPrefs.edit().putString(key, value.encode()).apply()
        }

    /**
     * Whether the TV hero trailer may autoplay over the still backdrop. Mirrors Apple
     * `stremiox.autoplayTrailers` (iOSSettingsView.swift:155), default ON. The ambient-trailer surface
     * (DET-5 / hero) is a separate Android item; this key persists on Apple's exact string so the choice
     * syncs and gates that surface once it lands.
     */
    var autoplayTrailers: Boolean
        get() = prefs.getBoolean(KEY_AUTOPLAY_TRAILERS, true)
        set(value) {
            prefs.edit().putBoolean(KEY_AUTOPLAY_TRAILERS, value).apply()
        }

    /**
     * Explicit trailer-language override, empty when following the app language. Mirrors Apple
     * `stremiox.trailerLanguage`: it is the highest-priority entry in [trailerAudioLanguages], and
     * [com.vortx.android.trailer.TrailerCoordinator] already reads it through that accessor. Stored as the
     * raw ISO code (or "" for App language) on Apple's exact key.
     */
    var trailerLanguage: String
        get() = prefs.getString(KEY_TRAILER_LANG, "") ?: ""
        set(value) {
            prefs.edit().putString(KEY_TRAILER_LANG, value).apply()
        }

    /**
     * Preferred trailer AUDIO languages (ISO-639-1 base codes, priority order) for selecting the matching
     * audio track when a trailer ships MULTIPLE audio languages: the explicit trailer-language override first
     * (when set), then the preferred audio languages, then the device languages. Deduped, lowercased, never
     * empty. Mirrors Apple `TrackPreferences.trailerAudioLanguages`.
     */
    val trailerAudioLanguages: List<String>
        get() {
            val seen = LinkedHashSet<String>()
            val out = ArrayList<String>()
            fun add(raw: String?) {
                if (raw.isNullOrEmpty()) return
                val code = raw.substringBefore('-').lowercase()
                if (code.isNotEmpty() && seen.add(code)) out.add(code)
            }
            add(prefs.getString(KEY_TRAILER_LANG, null)?.takeIf { it.isNotEmpty() })
            current.audioLanguages.forEach { add(it) }
            TrackPreferences.deviceLanguages.forEach { add(it) }
            return if (out.isEmpty()) listOf("en") else out
        }

    /** Split a comma list into trimmed, lowercased, non-empty codes; null when nothing usable. Mirrors Apple `list()`. */
    private fun list(s: String?): List<String>? {
        if (s.isNullOrEmpty()) return null
        val parts = s.split(",").map { it.trim().lowercase() }.filter { it.isNotEmpty() }
        return parts.ifEmpty { null }
    }

    companion object {
        const val PREFS_FILE = "vortx_settings"
        const val KEY_AUDIO = "stremiox.tracks.audioLangs"
        const val KEY_SUBTITLE = "stremiox.tracks.subLangs"
        const val KEY_FORCED = "stremiox.tracks.forced"
        const val KEY_REJECT = "stremiox.tracks.reject"
        // Separate from the flat settings projection, native sync and portable settings backup.
        internal const val PRIORITIES_FILE = "vortx_track_priorities"
        internal const val TRAILER_AUTOPLAY_FILE = "vortx_trailer_autoplay"
        internal const val AUTO_SKIP_KINDS_FILE = "vortx_auto_skip_kinds"

        internal fun forgetPriorities(context: Context, owner: String?, profile: String) {
            if (owner.isNullOrBlank() || profile.isBlank()) return
            val key = trackViewerKey(owner, profile).id
            context.getSharedPreferences(PRIORITIES_FILE, Context.MODE_PRIVATE).edit().remove(key).apply()
            context.getSharedPreferences(TRAILER_AUTOPLAY_FILE, Context.MODE_PRIVATE).edit().remove(key).apply()
            retireMediaChoices(context, owner, emptySet(), key)
            val skips = context.getSharedPreferences(AUTO_SKIP_KINDS_FILE, Context.MODE_PRIVATE)
            val edit = skips.edit().remove(key).remove("prompt.$key")
            edit.apply()
        }

        /** Only an authenticated roster is exhaustive. Never infer deletion from a missing player. */
        internal fun retainMediaChoices(context: Context, owner: String, slots: Map<String, String>) {
            if (owner.isBlank()) return
            val keep = slots.mapTo(hashSetOf()) { (id, slot) ->
                trackViewerKey(owner, id, trackViewerScope(owner, id, slot)).bound
            }
            retireMediaChoices(context, owner, keep)
        }

        private fun retireMediaChoices(context: Context, owner: String, keep: Set<String>, deleted: String? = null) {
            val prefix = trackAccountTag(owner) + "." + (deleted?.let { "$it." } ?: "")
            fun prune(file: String, family: String) {
                val preferences = context.getSharedPreferences(file, Context.MODE_PRIVATE)
                val obsolete = preferences.all.keys.filter {
                    it.startsWith(family + prefix) && it.removePrefix(family).substringBeforeLast('.') !in keep
                }
                if (obsolete.isNotEmpty()) preferences.edit().apply { obsolete.forEach(::remove) }.apply()
            }
            prune(AUTO_SKIP_KINDS_FILE, "title.")
            prune(PreviewSharing.FILE, "preview.v2.")
        }
        const val KEY_SUB_ONLY_PREFERRED = "stremiox.tracks.subOnlyPreferred"
        const val KEY_PREFER_ADDON_SUBTITLES = "stremiox.tracks.preferAddonSubtitles"
        const val KEY_AUTO_SUBTITLE_TIMING = "stremiox.tracks.autoSubtitleTiming"
        const val KEY_MATCH_AUDIO_SUB = "stremiox.matchAudioSub"
        const val KEY_AUTOPLAY_TRAILERS = "stremiox.autoplayTrailers"
        const val KEY_UPSCALING = "stremiox.videoUpscaling"
        const val KEY_TRAILER_LANG = "stremiox.trailerLanguage"
    }
}

/** A profile can reappear under the same account. Old controls must not edit the new mount. */
internal data class TrackPreferenceViewer(val keys: TrackViewerKeys, val generation: Long, val access: Any?) {
    val key get() = keys.id
}

internal data class TrackViewerKeys(val id: String, val bound: String)

private fun trackDigest(text: String) = MessageDigest.getInstance("SHA-256").digest(text.toByteArray()).toHexString()
private fun trackAccountTag(owner: String) = trackDigest("playback-owner-v1|$owner")

internal fun trackViewerKey(owner: String, profile: String, scope: String = ""): TrackViewerKeys {
    // Keep the original key for ordinary preferences. New grants are prunable by account and exact binding.
    val id = trackDigest("tracks|${owner.length}|$owner|$profile")
    return TrackViewerKeys(id, trackAccountTag(owner) + "." + id + "." + trackDigest(scope))
}

private fun trackViewerReader(app: Context): () -> TrackPreferenceViewer? = reader@{
    val owner = LastStreamStore.confirmedOwner() ?: return@reader null
    val session = (app as? VortXApplication)?.syncManager?.sessionOwnerPresentation?.value ?: return@reader null
    when (session) {
        is SessionOwnerSnapshot.Account -> {
            val store = ProfileStore.sharedOrNull() ?: return@reader null
            val roster = store.pickerRoster.value ?: return@reader null
            if (owner != session.id || roster.account != session) return@reader null
            val access = roster.comparisonAccess(store.profiles, store.active, store.needsPicker, roster.activeID)
                ?: return@reader null
            val scope = trackViewerScope(owner, roster.activeID, store.activeKeychainAccount)
            TrackPreferenceViewer(trackViewerKey(owner, roster.activeID, scope), session.generation, access)
        }
        is SessionOwnerSnapshot.SignedOutLocal -> if (owner == "signed-out")
            TrackPreferenceViewer(trackViewerKey(owner, UserProfile.OWNER_ID), session.generation, null) else null
        is SessionOwnerSnapshot.UnknownOrUnavailable -> null
    }
}
