package com.vortx.android.ui.tv

import androidx.compose.animation.Crossfade
import androidx.compose.animation.core.FiniteAnimationSpec
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.snap
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.remember
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.util.lerp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import coil3.compose.AsyncImage
import com.vortx.android.VortXApplication
import com.vortx.android.config.RemoteConfig
import com.vortx.android.config.RemoteConfigDefaults
import com.vortx.android.model.MetaItem
import com.vortx.android.model.TrackPreferencesStore
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.player.PlayerVolumeSettings
import com.vortx.android.player.CaptionViewer
import com.vortx.android.player.rememberSoundSettings
import com.vortx.android.profile.ProfileStore
import com.vortx.android.trailer.TrailerAutoplay
import com.vortx.android.trailer.mayAutoplayTrailer
import com.vortx.android.ui.components.leadingScrim
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.prefs.VisualEffects
import com.vortx.android.ui.prefs.currentVisualEffects
import com.vortx.android.ui.theme.VortXMotion
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.rememberReducedMotion

/// The TV Home cinematic "living backdrop" hero -- the Android parity twin of Apple
/// `SourcesTV/SharedUI.swift`'s `BrowseHeroBackdrop` plus the #44 ambient in-hero trailer. It is the
/// single presentation change over the focus-first Home: the focused catalog item fills the band with its
/// full-bleed backdrop, a metadata overlay (clearlogo or title, year, rating, genre, synopsis) reads on the
/// lower-left band, the art + text CROSS-FADE together as focus moves between tiles, and the band is AMBIENT
/// -- a slow Ken Burns pan/zoom on the still art, upgraded to a looping trailer once one is readily
/// available (via the existing [rememberHeroTrailerPlayable] -> [TrailerCoordinator] path).
///
/// PARITY + ISOLATION:
///   * Only a moving preview offers an explicit expansion control. It never requests focus.
///   * Crossfade animates ALPHA only (compositor-friendly), Ken Burns animates scale/translation only -- no
///     layout animation, matching DESIGN-SYSTEM.md.
///   * Ambient motion is gated on the Apple-parity "Autoplay trailers" setting
///     ([TrackPreferencesStore.autoplayTrailers], key `stremiox.autoplayTrailers`), the RemoteConfig fleet
///     kill-switch (`features.trailers`, Apple ANDs the same in HomeView/FeaturedHeroView), AND the Android
///     reduced-motion signal ([rememberReducedMotion]): reduced motion pins a still frame, no pan, no clip.
///   * The TV layout shares just the ambient player and its lifecycle with the phone billboard.
@Composable
internal fun TvAmbientHero(
    item: MetaItem?,
    previewFocus: TvPreviewFocus,
    modifier: Modifier = Modifier,
    trailerVisible: Boolean = true,
    fadesPage: Boolean = false,
) {
    val colors = VortXTheme.colors
    val reducedMotion = rememberReducedMotion()
    // Settings > Effects and performance: animated, still (no crossfade, no pan) or no focus art.
    val effects = currentVisualEffects()
    val backdrop = effects.backdrop
    val stillBackdrop = reducedMotion || !effects.ambientMotion || backdrop != VisualEffects.Backdrop.ANIMATED

    // A crossfade for both the backdrop and the overlay, keyed on the focused item so art and text swap in
    // lockstep. Instant under reduced motion or a still backdrop; the standard hero cross-fade otherwise.
    val heroSpec: FiniteAnimationSpec<Float> =
        if (stillBackdrop) snap() else tween(VortXMotion.HERO_MS, easing = VortXMotion.easing)

    val chrome = remember(previewFocus, item?.type, item?.id, fadesPage) { HeroTrailerChrome(fadesPage) }
    Box(modifier = modifier.background(colors.canvas).clipToBounds()) {
        // 1) Backdrop layer: the still art (with Ken Burns) plus the base legibility scrims, crossfaded.
        if (backdrop != VisualEffects.Backdrop.OFF) {
            Crossfade(targetState = item, animationSpec = heroSpec, label = "tvHeroBackdrop") { current ->
                TvHeroBackdropLayer(current, stillBackdrop || chrome.playing)
            }
        }

        if (trailerVisible && backdrop == VisualEffects.Backdrop.ANIMATED && previewFocus.owns(item)) {
            HeroTrailerLayer(item, reducedMotion, chrome, phone = false, modifier = Modifier.fillMaxSize(),
                focused = { previewFocus.owns(item) })
        }

        // 3) Metadata overlay: logo/title, year, rating, genre, synopsis on the lower-left band, crossfaded
        //    in lockstep with the backdrop so it always reads over whichever layer (still or clip) is behind.
        Crossfade(targetState = item, modifier = Modifier.trailerOverlay(chrome), animationSpec = heroSpec, label = "tvHeroOverlay") { current ->
            if (current != null) TvHeroOverlay(current)
        }
        if (item != null && chrome.playing) {
            ExpandPreview(chrome, tv = true, modifier = Modifier.align(Alignment.TopEnd)
                .padding(TvDimens.edge).previewFocus(previewFocus, item))
        }
    }
}

/** The detail backdrop shares Home's owner, dwell, audio, motion and data-use policy. */
@Composable
internal fun DetailTrailerLayer(item: MetaItem?, phone: Boolean, visible: () -> Boolean) {
    if (item == null || !visible()) return
    val effects = currentVisualEffects()
    if (!effects.ambientMotion || effects.backdrop != VisualEffects.Backdrop.ANIMATED) return
    val chrome = remember(item.type, item.id) { HeroTrailerChrome(fadesPage = false) }
    HeroTrailerLayer(item, rememberReducedMotion(), chrome, phone, Modifier.fillMaxSize(), focused = visible)
}

/** Dispose the entire resolver and player while the hero is covered or its owner is changing. */
@Composable
internal fun HeroTrailerLayer(
    item: MetaItem?,
    reducedMotion: Boolean,
    chrome: HeroTrailerChrome,
    phone: Boolean,
    modifier: Modifier,
    focused: () -> Boolean = { true },
) {
    if (item == null || !item.mayAutoplayTrailer() || reducedMotion) return
    if (LocalTvHeroCovered.current || !LocalWindowInfo.current.isWindowFocused) return
    val window = LocalWindowInfo.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val lifecycle by lifecycleOwner.lifecycle.currentStateFlow.collectAsState()
    if (!lifecycle.isAtLeast(Lifecycle.State.RESUMED)) return
    if (!RemoteConfig.isFeatureOn("trailers", RemoteConfigDefaults.FEATURE_TRAILERS)) return
    val app = LocalContext.current.applicationContext
    val viewer = (app as? VortXApplication)?.syncManager?.sessionOwnerPresentation?.collectAsStateWithLifecycle()?.value
    val profiles = ProfileStore.sharedOrNull() ?: return
    val profile = profiles.activeProfile.collectAsStateWithLifecycle().value
    if (profiles.needsPicker || profile?.isKids != false) return
    val roster = profiles.pickerRoster.collectAsStateWithLifecycle().value
    val epoch = remember(app, viewer, roster, profile) { PlaybackOwnerEpoch.capture() } ?: return
    val trackStore = remember(app, viewer, roster, profile) { TrackPreferencesStore(app) }
    if (!trackStore.canEditPriorities) return
    val settings = rememberAutoplayTrailers(app, trackStore)
    val viewerSound = rememberSoundSettings(remember(trackStore, profile) { CaptionViewer.current(app) })
    val autoplay = settings.options
    if (!(if (phone) autoplay.phoneEnabled else settings.tvEnabled)) return
    val network = (app as? VortXApplication)?.networkUse?.state ?: return
    if (!network.collectAsStateWithLifecycle().value.allowsAutomaticTrailers) return
    // A new owner, focus or filter gets fresh state immediately, including if a cancelled lookup returns late.
    val admitted: () -> Boolean = {
        network.value.allowsAutomaticTrailers && focused() && window.isWindowFocused && lifecycleOwner.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) &&
            PlaybackOwnerEpoch.isCurrent(epoch) && trackStore.canEditPriorities &&
            profiles.active == profile && !profiles.needsPicker &&
            RemoteConfig.isFeatureOn("trailers", RemoteConfigDefaults.FEATURE_TRAILERS)
    }
    if (!admitted()) return
    key(trackStore, chrome, item.type, item.id, item.trailerYouTubeId, autoplay.order,
        autoplay.teasersOnly, autoplay.delay, settings.language) {
        val trailer = rememberHeroTrailerPlayable(item, autoplay, settings.language, chrome, admitted)
        if (trailer != null) {
            TvHeroAmbientTrailer(
                playable = trailer,
                sound = autoplay.sound,
                framing = autoplay.framing,
                focal = autoplay.focal,
                admitted = admitted,
                muted = settings.muted,
                volume = viewerSound?.rules?.limit(settings.volume) ?: 0.0,
                chrome = chrome,
                reducedMotion = reducedMotion,
                modifier = modifier,
            )
        }
    }
}

private data class HeroTrailerSettings(
    val tvEnabled: Boolean,
    val options: TrailerAutoplay,
    val language: String,
    val muted: Boolean,
    val volume: Double,
)

@Composable
private fun rememberAutoplayTrailers(
    context: android.content.Context,
    trackStore: TrackPreferencesStore,
): HeroTrailerSettings {
    val preferences = remember(context) {
        context.getSharedPreferences(TrackPreferencesStore.PREFS_FILE, android.content.Context.MODE_PRIVATE)
    }
    fun read() = HeroTrailerSettings(
        trackStore.autoplayTrailers, trackStore.trailerAutoplay, trackStore.trailerAudioLanguages.first(),
        PlayerVolumeSettings.muted(context), PlayerVolumeSettings.volume(context),
    )
    var settings by remember(trackStore) { mutableStateOf(read()) }
    DisposableEffect(preferences, trackStore) {
        val listener = android.content.SharedPreferences.OnSharedPreferenceChangeListener { prefs, key ->
            if (prefs === trackStore.trailerPrefs || key == null || key == TrackPreferencesStore.KEY_AUTOPLAY_TRAILERS ||
                key == TrackPreferencesStore.KEY_TRAILER_LANG || key == TrackPreferencesStore.KEY_AUDIO ||
                key == PlayerVolumeSettings.MUTED_KEY || key == PlayerVolumeSettings.VOLUME_KEY
            ) settings = read()
        }
        preferences.registerOnSharedPreferenceChangeListener(listener)
        trackStore.trailerPrefs.registerOnSharedPreferenceChangeListener(listener)
        settings = read()
        onDispose {
            preferences.unregisterOnSharedPreferenceChangeListener(listener)
            trackStore.trailerPrefs.unregisterOnSharedPreferenceChangeListener(listener)
        }
    }
    return settings
}

/// The still-art layer: the focused item's backdrop at full bleed under a slow Ken Burns transform, with a
/// left fade (text legibility) and a bottom fade to canvas (so the rows sit on solid). Mirrors Apple
/// `FullBleedBackdrop` + the browse-page scrims.
@Composable
private fun TvHeroBackdropLayer(item: MetaItem?, reducedMotion: Boolean) {
    val colors = VortXTheme.colors
    Box(Modifier.fillMaxSize()) {
        val kenBurns = kenBurnsTransform(reducedMotion)
        TvBackdrop(
            url = item?.background,
            seed = item?.id ?: "vortx",
            fallbackUrls = listOf(item?.poster),
            modifier = Modifier
                .fillMaxSize()
                .graphicsLayer {
                    scaleX = kenBurns.scale
                    scaleY = kenBurns.scale
                    translationX = kenBurns.translateX
                },
        )
        Box(
            Modifier
                .fillMaxSize()
                .background(leadingScrim(colors.canvas, 0.6f)),
        )
        Box(
            Modifier
                .fillMaxSize()
                .background(Brush.verticalGradient(0.35f to Color.Transparent, 1f to colors.canvas)),
        )
    }
}

/// The metadata overlay: the clearlogo (in place of the title, matching Apple's hero) or an eyebrow + serif
/// title, then a "year · ★ rating · genre" meta line and a short synopsis. Pinned bottom-left within the band.
@Composable
private fun TvHeroOverlay(item: MetaItem) {
    val colors = VortXTheme.colors
    Box(Modifier.fillMaxSize()) {
        Column(
            modifier = Modifier
                .align(Alignment.BottomStart)
                .fillMaxWidth(0.6f)
                .padding(start = TvDimens.edge, end = TvDimens.edge, bottom = TvDimens.edge),
        ) {
            val logo = item.logo
            if (!logo.isNullOrBlank()) {
                // The clearlogo IS the title in image form; expose the name for accessibility, not the art.
                AsyncImage(
                    model = logo,
                    contentDescription = item.name.displayLabel(),
                    contentScale = ContentScale.Fit,
                    alignment = Alignment.BottomStart,
                    modifier = Modifier.heightIn(max = 132.dp).widthIn(max = 420.dp),
                )
            } else {
                Text(text = item.type.label.uppercase(), style = VortXTheme.type.eyebrow)
                Text(
                    text = item.name.displayLabel(),
                    style = VortXTheme.type.hero,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.padding(top = VortXTheme.spacing.xs),
                )
            }
            val meta = listOfNotNull(
                item.caption ?: item.year,
                item.imdbRating?.let { "★ $it" },
                item.genres.firstOrNull(),
            ).joinToString("   ·   ")
            if (meta.isNotBlank()) {
                Text(
                    text = meta.displayLabel(),
                    style = VortXTheme.type.label.copy(color = colors.textSecondary),
                    modifier = Modifier.padding(top = VortXTheme.spacing.sm),
                )
            }
            item.description?.takeIf { it.isNotBlank() }?.let {
                Text(
                    text = it.displayLabel(multiline = true),
                    style = VortXTheme.type.body.copy(color = colors.textSecondary),
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.padding(top = VortXTheme.spacing.sm),
                )
            }
        }
    }
}

/// A slow, continuously-oscillating zoom + drift for the still backdrop (the ambient fallback when no trailer
/// plays). Pinned to a still frame under reduced motion. Restarts per focused item because it lives inside the
/// backdrop crossfade content, so each item pans from rest.
private data class KenBurns(val scale: Float, val translateX: Float)

@Composable
private fun kenBurnsTransform(reducedMotion: Boolean): KenBurns {
    if (reducedMotion) return KenBurns(scale = 1f, translateX = 0f)
    val transition = rememberInfiniteTransition(label = "tvHeroKenBurns")
    val progress by transition.animateFloat(
        initialValue = 0f,
        targetValue = 1f,
        animationSpec = infiniteRepeatable(
            animation = tween(durationMillis = HERO_KEN_BURNS_MS, easing = LinearEasing),
            repeatMode = RepeatMode.Reverse,
        ),
        label = "tvHeroKenBurnsProgress",
    )
    return KenBurns(
        scale = lerp(1f, HERO_KEN_BURNS_MAX_SCALE, progress),
        translateX = lerp(0f, HERO_KEN_BURNS_MAX_DRIFT_PX, progress),
    )
}

/// Full Ken Burns sweep duration (one direction), long enough that the motion reads as ambient, not busy.
private const val HERO_KEN_BURNS_MS = 20_000

/// Peak zoom for the Ken Burns pan; small so the art never softens noticeably.
private const val HERO_KEN_BURNS_MAX_SCALE = 1.06f

/// Peak horizontal drift (px) paired with the zoom so the pan has direction, not just a breathing zoom.
private const val HERO_KEN_BURNS_MAX_DRIFT_PX = 24f
