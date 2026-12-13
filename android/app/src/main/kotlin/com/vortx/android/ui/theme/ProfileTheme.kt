package com.vortx.android.ui.theme

import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.VortXApplication
import com.vortx.android.engine.VortxNativeSession
import com.vortx.android.profile.AdmittedPickerRoster
import com.vortx.android.profile.ProfileStore
import com.vortx.android.profile.UserProfile
import com.vortx.android.sync.SessionOwnerSnapshot
import com.vortx.android.ui.profilepicker.isPickerRosterCurrent
import com.vortx.android.ui.profilepicker.rememberAdmittedPickerRoster
import java.io.File
import java.io.InputStream
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.StandardCopyOption
import java.security.MessageDigest
import kotlin.math.roundToInt
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.isActive
import kotlinx.coroutines.withContext

/** Neither a provider's length nor InputStream.available() supplies the size bound. */
internal fun readTheme(stream: InputStream, current: () -> Boolean): ThemeFileResult {
    val buffer = ByteArray(ThemeFile.MAX_FILE_BYTES + 1)
    var used = 0
    while (current() && used < buffer.size) {
        val read = stream.read(buffer, used, buffer.size - used)
        if (read < 0) break
        if (read == 0) return ThemeFileResult.Refused(ThemeFileRefusal.Unreadable)
        used += read
    }
    if (!current()) return ThemeFileResult.Refused(ThemeFileRefusal.Unreadable)
    return ThemeFile.validate(buffer.copyOf(used))
}

/** The preview and both shells use exactly this projection. No imported name, author, CSS or URL survives. */
internal class ProfilePalette private constructor(val colors: VortXColors, val encoded: String) {
    companion object {
        fun project(validated: ThemeFileResult.Accepted, notes: MutableList<ThemeFileNote>): ProfilePalette {
            val theme = validated.theme
            val c = theme.colors
            fun rgb(hex: String) = checkNotNull(ThemeFileColor.parse(hex))
            fun color(hex: String) = Color(0xff000000L or hex.drop(1).toLong(16))
            val ink = rgb(ThemeFile.INKS.getValue("inkDark"))
            val text = rgb(ThemeFile.INKS.getValue("textTertiary"))
            // Android uses tertiary labels on all panels and one ink on both Material button fills.
            fun readable(first: ThemeFileRgb, second: ThemeFileRgb) =
                ThemeFileColor.contrast(first, second) >= ThemeFile.TEXT_CONTRAST_FLOOR
            fun adjust(field: String, hex: String, lighter: Boolean, passes: (ThemeFileRgb) -> Boolean): String {
                val safe = ThemeFileColor.adjust(rgb(hex), lighter, passes)
                if (safe != rgb(hex)) notes.add(ThemeFileNote(if (lighter) "contrastLightened" else "contrastDarkened", field))
                return ThemeFileColor.hex(safe)
            }
            val panel = adjust("surface2", c.surface2, false) { readable(it, text) }
            val highlight = adjust("surface3", c.surface3, false) { readable(it, text) }
            val defaults = vortxColors(VortXAccents.default, oled = true)
            val surfaces = listOf(color(c.canvas), color(c.surface1), color(panel), color(highlight))
            val sheen = Color.White.copy(alpha = VortXGlass.sheenTopAlpha)
            val chipBases = surfaces.flatMap { surface ->
                val glass = VortXGlass.fill(VortXGlass.pillFillAlpha).compositeOver(surface)
                listOf(surface, glass, sheen.compositeOver(glass))
            }
            fun channels(value: Color) = ThemeFileRgb((255 * value.red).roundToInt(),
                (255 * value.green).roundToInt(), (255 * value.blue).roundToInt())
            fun backgrounds(tint: Color): List<ThemeFileRgb> {
                val soft = tint.copy(alpha = defaults.accentSoft.alpha)
                val selected = tint.copy(alpha = VortXGlass.chipSelectedAlpha)
                return listOf(ink) + surfaces.map(::channels) + surfaces.map { channels(soft.compositeOver(it)) } +
                    chipBases.map { channels(selected.compositeOver(it)) }
            }
            // The base colours both the label and its background. Solve that first, then use
            // the resulting tint for the bright label. Black bounds the darkest button backdrop.
            val accent = adjust("accent", c.accent, true) { candidate ->
                val tint = Color(candidate.r, candidate.g, candidate.b)
                val button = tint.copy(alpha = VortXGlass.prominentTintAlpha).compositeOver(Color.Black)
                readable(ink, channels(button)) && backgrounds(tint).all { readable(candidate, it) }
            }
            val fills = backgrounds(color(accent))
            val bright = adjust("accentBright", c.accentBright, true) { candidate ->
                fills.all { readable(candidate, it) }
            }
            val saved = ThemeFileTheme(
                ThemeFile.UNTITLED_NAME, null, theme.chrome,
                c.copy(accent = accent, accentBright = bright, onAccent = ThemeFileColor.hex(ink),
                    surface2 = panel, surface3 = highlight, focusRing = bright, playerAccent = accent),
                textScale = 1.0, cornerScale = 1.0, depth = ThemeFileDepth.Standard, webCss = null,
            )
            val colors = defaults.copy(
                accent = color(accent), accentBright = color(bright), onAccent = color(saved.colors.onAccent),
                accentSoft = color(accent).copy(alpha = defaults.accentSoft.alpha), canvas = color(c.canvas),
                surface1 = color(c.surface1), surface2 = color(panel), surface3 = color(highlight),
                hairline = color(c.hairline), oled = theme.chrome == ThemeFileChrome.Oled,
            )
            return ProfilePalette(colors, ThemeFile.encode(saved))
        }
    }
}

internal fun themeKey(account: SessionOwnerSnapshot?, roster: AdmittedPickerRoster?, profile: UserProfile?): String? {
    if (account !is SessionOwnerSnapshot.Account || account.id.isBlank() || roster?.account != account ||
        roster.needsSelection || profile == null || profile.id.isBlank() || profile.isKids ||
        profile.id != roster.activeID || roster.profiles.singleOrNull { it.id == profile.id } != profile) return null
    val binding = "theme.v1|" + account.id.length + "|" + account.id + "|" + profile.id
    return MessageDigest.getInstance("SHA-256").digest(binding.toByteArray()).joinToString("") { "%02x".format(it) }
}

/** A profile-local file outside Android backup and the synced settings. Only rename/delete crosses admission. */
internal class ProfileTheme(
    private val file: () -> File,
    val current: () -> Boolean,
    private val admit: (() -> Boolean) -> Boolean,
) {
    var palette by mutableStateOf<ProfilePalette?>(null)
        private set
    var loaded by mutableStateOf(false)
        private set

    suspend fun load() {
        val saved = withContext(Dispatchers.IO) {
            runCatching {
                val path = file().toPath()
                if (!current() || !Files.isRegularFile(path, LinkOption.NOFOLLOW_LINKS)) return@runCatching null
                val accepted = Files.newInputStream(path, LinkOption.NOFOLLOW_LINKS).use { readTheme(it, current) }
                    as? ThemeFileResult.Accepted ?: return@runCatching null
                ProfilePalette.project(accepted, mutableListOf())
            }.getOrNull()
        }
        if (current()) {
            palette = saved
            loaded = true
        }
    }

    suspend fun save(next: ProfilePalette?, visible: () -> Boolean): Boolean {
        if (!loaded || !current() || !visible()) return false
        var published = false
        try {
            withContext(Dispatchers.IO) {
                val job = currentCoroutineContext()
                if (!current() || !visible()) return@withContext
                val path = file().toPath()
                val pending = next?.let { Files.createTempFile(path.parent, "theme-", ".part") }
                try {
                    if (pending != null && next != null) Files.write(pending, next.encoded.toByteArray())
                    published = admit {
                        if (!job.isActive || !visible()) false else {
                            if (pending == null) Files.deleteIfExists(path)
                            else Files.move(pending, path, StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
                            true
                        }
                    }
                } finally {
                    if (pending != null) Files.deleteIfExists(pending)
                }
            }
        } catch (cancelled: kotlinx.coroutines.CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            return false
        } finally {
            // A screen can close between the rename and IO's return to the shell.
            if (published && current()) palette = next
        }
        return published && current()
    }
}

internal val LocalProfileTheme = compositionLocalOf<ProfileTheme?> { null }

@Composable
internal fun rememberProfileTheme(): ProfileTheme? {
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return null
    val manager = app.syncManager ?: return null
    val store = ProfileStore.sharedOrNull() ?: return null
    val owner = manager.sessionOwnerPresentation.collectAsStateWithLifecycle().value
    val session = manager.sessionUiState.collectAsStateWithLifecycle().value
    val profile = store.activeProfile.collectAsStateWithLifecycle().value
    val roster = rememberAdmittedPickerRoster(app, store, manager, session) ?: return null
    val access = store.preparedPlaybackAccess ?: return null
    val mount = roster.mount as? VortxNativeSession ?: return null
    val theme = remember(manager, owner, profile, roster, access) {
        val key = themeKey(owner, roster, profile) ?: return@remember null
        fun selected() = store.preparedPlaybackAccess === access && store.pickerRoster.value === roster &&
            store.active == profile && manager.sessionOwnerPresentation.value == owner
        fun current() = selected() && app.isPickerRosterCurrent(manager, roster)
        ProfileTheme({ File(app.noBackupFilesDir, "theme-$key.json") }, ::current) { publish ->
            val admission = manager.captureLocalLibraryMutationAdmission()
            admission != null && admission {
                current() && app.nativeStreamingAccounts().withCompletedPickerMount(mount, roster.account) {
                    selected() && publish()
                }
            }
        }
    } ?: return null
    LaunchedEffect(theme) { theme.load() }
    return theme.takeIf { it.current() }
}
