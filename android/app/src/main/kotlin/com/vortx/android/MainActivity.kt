package com.vortx.android

import android.animation.Animator
import android.animation.AnimatorListenerAdapter
import android.animation.ObjectAnimator
import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import android.graphics.Color
import android.os.Build
import android.os.Bundle
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.animation.AnticipateInterpolator
import androidx.activity.ComponentActivity
import kotlinx.coroutines.flow.MutableSharedFlow
import androidx.activity.SystemBarStyle
import androidx.activity.compose.setContent
import androidx.compose.runtime.getValue
import androidx.activity.enableEdgeToEdge
import androidx.core.splashscreen.SplashScreen.Companion.installSplashScreen
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.deeplink.ActivityDeepLinkDelivery
import com.vortx.android.player.PlayerPipBridge
import com.vortx.android.trailer.PreviewWake
import com.vortx.android.ui.components.AccountStartupLoading
import com.vortx.android.ui.VortXApp
import com.vortx.android.ui.prefs.AppLanguage
import com.vortx.android.ui.theme.isAnimatorScaleZero
import java.util.Locale

/// Android + Android TV entry point. The five-tab Compose shell in [VortXApp] matches the iOS and
/// Apple TV structure. It now runs on the shared stremio-core engine (over JNI, the same engine the
/// iOS/tvOS apps use) via [com.vortx.android.engine.NativeCatalogRepository]; the libmpv player
/// drops in behind the same seam. The repository itself is owned by [VortXApplication] (constructed
/// once per process, not per Activity instance) -- see that class's doc comment for why that matters
/// (engine double-init / event-listener orphaning safety across Activity recreation).
class MainActivity : ComponentActivity() {
    internal val previewInput = MutableSharedFlow<Unit>(extraBufferCapacity = 1)

    internal val previewWake = PreviewWake()

    override fun dispatchKeyEvent(event: KeyEvent): Boolean =
        previewWake.consume(event.keyCode, event.downTime, event.action == KeyEvent.ACTION_DOWN) ||
            super.dispatchKeyEvent(event)

    override fun onUserInteraction() {
        super.onUserInteraction()
        previewInput.tryEmit(Unit)
    }

    // Observe trigger axes only while a player owns them. Android still handles the stick and D-pad.
    internal var playerGamepadMotion: ((MotionEvent) -> Unit)? = null

    override fun dispatchGenericMotionEvent(event: MotionEvent): Boolean {
        playerGamepadMotion?.invoke(event)
        return super.dispatchGenericMotionEvent(event)
    }

    override fun attachBaseContext(base: Context) {
        val wrapped = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) base else {
            // WHY audit row 09: API 26-32 stored the override but did not apply it before Activity creation.
            val locale = AppLanguage.current(base)
                ?.takeIf { tag -> AppLanguage.supported.any { (supported, _) -> supported == tag } }
                ?.let(Locale::forLanguageTag)
            if (locale == null) base else base.createConfigurationContext(
                Configuration(base.resources.configuration).apply {
                    setLocale(locale)
                    setLayoutDirection(locale)
                },
            )
        }
        super.attachBaseContext(wrapped)
    }

    private val deepLinks = ActivityDeepLinkDelivery()

    override fun onCreate(savedInstanceState: Bundle?) {
        // installSplashScreen() must run before super.onCreate(): it installs the AndroidX
        // SplashScreen (Theme.VortX.Splash -- brand gold mark on warm obsidian, see themes.xml) for
        // the cold-start gap before Compose draws its first frame. Framework-owned on API 31+; the
        // compat library paints the same background+icon itself on 26-30, so minSdk 26 gets it
        // uniformly.
        val splashScreen = installSplashScreen()
        super.onCreate(savedInstanceState)
        deepLinks.restore(savedInstanceState)
        deepLinks.route(intent)

        // Edge-to-edge is enforced app-wide (DESIGN-SYSTEM.md chrome
        // recedes behind content). VortXTheme forces the dark scheme regardless of the system
        // setting (ui/theme/Theme.kt), so both system bars get light icons unconditionally instead of
        // the OS's light/dark auto-resolution, which would otherwise mismatch a light system theme.
        // The Compose shell consumes the resulting insets via Scaffold's contentPadding (VortXApp).
        enableEdgeToEdge(
            statusBarStyle = SystemBarStyle.dark(Color.TRANSPARENT),
            navigationBarStyle = SystemBarStyle.dark(Color.TRANSPARENT),
        )

        // Reduced motion (Settings.Global.ANIMATOR_DURATION_SCALE == 0, the same system signal the
        // Android translation table in CONTRIBUTING.md calls out, now the one shared
        // ui/theme/Motion.kt utility every reduced-motion check in the app reads): skip the custom
        // fade-out and let the splash view disappear immediately instead of animating it off.
        if (!isAnimatorScaleZero()) {
            splashScreen.setOnExitAnimationListener { view ->
                ObjectAnimator.ofFloat(view.view, "alpha", 1f, 0f).apply {
                    duration = 220L
                    interpolator = AnticipateInterpolator()
                    addListener(object : AnimatorListenerAdapter() {
                        override fun onAnimationEnd(animation: Animator) = view.remove()
                    })
                    start()
                }
            }
        }

        // The engine repository lives on VortXApplication (constructed once per process), NOT built
        // here -- see VortXApplication's doc comment for why an Activity-scoped instance is unsafe.
        val app = application as VortXApplication
        setContent {
            val startup by app.accountSyncStartup.collectAsStateWithLifecycle()
            if (startup === VortXApplication.AccountSyncStartup.Preparing) {
                AccountStartupLoading()
            } else {
                VortXApp(
                    repo = app.catalogRepository,
                    auth = app.authRepository,
                    syncManager = (startup as? VortXApplication.AccountSyncStartup.Ready)?.manager,
                    deepLinkEvent = deepLinks.pendingEvent,
                    onDeepLinkHandled = deepLinks::acknowledge,
                )
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        deepLinks.route(intent, forceNewDelivery = true)
        setIntent(intent)
    }

    override fun onSaveInstanceState(outState: Bundle) {
        deepLinks.save(outState)
        super.onSaveInstanceState(outState)
    }

    /// Home press during playback -> Picture-in-Picture, on API 26-30 where the params-based
    /// auto-enter (S+) does not exist. The bridge holds the live player's "am I actually playing"
    /// probe and entry action ONLY while a player is composed, so this is inert on every other
    /// screen; on S+ it is a no-op entirely (auto-enter owns the transition there). This override
    /// is the one piece of PiP that must live on the Activity, because onUserLeaveHint has no
    /// listener API to reach it from a composable.
    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        PlayerPipBridge.onUserLeaveHint()
    }

}
