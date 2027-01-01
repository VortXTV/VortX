package com.vortx.android.player

import android.content.Context
import android.content.SharedPreferences
import com.vortx.android.VortXApplication
import com.vortx.android.profile.AdmittedPickerRoster
import com.vortx.android.profile.LastStreamStore
import com.vortx.android.profile.ProfileStore
import com.vortx.android.profile.UserProfile
import com.vortx.android.sync.SessionOwnerSnapshot
import com.vortx.android.ui.badges.badgeProfileId
import java.io.File
import java.security.MessageDigest
import java.text.BreakIterator
import java.text.Normalizer
import java.util.Locale
import org.json.JSONArray
import org.json.JSONObject

enum class CaptionPosition(val mpv: String) { BOTTOM("100"), RAISED("65"), TOP("0") }
enum class CaptionEdge { DEFAULT, STRONG, SHADOW, OFF }
enum class CaptionInk(val hex: String?) {
    ORIGINAL(null), CYAN("#83EBFF"), MINT("#A0F1C2"), PEACH("#FFD7A8"), ROSE("#FFBDDA"),
}
enum class CaptionBox(val rgb: Int) {
    BLACK(0), NAVY(0x10213D), CHARCOAL(0x30343B), PLUM(0x412844),
}

data class CaptionAdjustments(
    val position: CaptionPosition = CaptionPosition.BOTTOM,
    val bold: Boolean = false,
    val edge: CaptionEdge = CaptionEdge.DEFAULT,
    val opacity: Int = 100,
    val fill: Int = 0,
    val portrait: CaptionPosition? = null,
    val ink: CaptionInk = CaptionInk.ORIGINAL,
    val box: CaptionBox = CaptionBox.BLACK,
    val localFont: Boolean = false,
) {
    // A missing portrait value is an old shared preference. Freeze both values on the first edit.
    internal fun positionFor(vertical: Boolean) = if (vertical) portrait ?: position else position

    internal fun withPosition(vertical: Boolean, next: CaptionPosition): CaptionAdjustments =
        if (positionFor(vertical) == next) this
        else if (vertical) copy(portrait = next) else copy(position = next, portrait = portrait ?: position)

    internal fun json() = JSONObject().put("position", position.name).put("bold", bold)
        .put("edge", edge.name).put("opacity", opacity).put("fill", fill)
        .put("portrait", portrait?.name).put("ink", ink.name).put("box", box.name).put("localFont", localFont)

    companion object {
        internal val opacityLevels = listOf(100, 80, 60)
        internal val fillLevels = listOf(0, 25, 50, 75, 100)
        internal fun read(obj: JSONObject) = CaptionAdjustments(
            position = CaptionPosition.valueOf(obj.getString("position")),
            bold = obj.get("bold") as Boolean,
            edge = CaptionEdge.valueOf(obj.getString("edge")),
            opacity = (obj.get("opacity") as Int).also { require(it in opacityLevels) },
            fill = (obj.get("fill") as Int).also { require(it in fillLevels) },
            portrait = CaptionPosition.entries.find { it.name == obj.opt("portrait") },
            ink = CaptionInk.entries.find { it.name == obj.opt("ink") } ?: CaptionInk.ORIGINAL,
            box = CaptionBox.entries.find { it.name == obj.opt("box") } ?: CaptionBox.BLACK,
            localFont = obj.opt("localFont") == true,
        )
    }
}

internal const val CAPTION_PRESET_LIMIT = 12
internal data class CaptionPreset(val name: String, val style: SubtitleStyle)

internal fun captionName(input: String): String? {
    if (input.length > 256 || input.any {
        it.isISOControl() || it in '\u2028'..'\u2029' ||
            it.category == CharCategory.FORMAT && it != '\u200C' && it != '\u200D'
    }) return null
    val value = Normalizer.normalize(input.trim(), Normalizer.Form.NFC)
    if (value.isBlank() || value.toByteArray().toString(Charsets.UTF_8) != value) return null
    // Permit joiners within emoji, but never an invisible or directional label.
    if (value.all { it.isWhitespace() || it.category == CharCategory.FORMAT || it.category == CharCategory.NON_SPACING_MARK }) return null
    val iterator = BreakIterator.getCharacterInstance(Locale.ROOT).apply { setText(value) }
    repeat(40) { if (iterator.next() == BreakIterator.DONE) return value }
    return value.takeIf { iterator.next() == BreakIterator.DONE }
}

internal fun List<CaptionPreset>.availableName(input: String, except: Int? = null): String? =
    captionName(input)?.takeIf { name -> indices.none { it != except && this[it].name.equals(name, ignoreCase = true) } }

/** The two quick slots and named looks stay local. The six original keys stay canonical. */
internal data class CaptionLooks(
    val adjustments: CaptionAdjustments = CaptionAdjustments(),
    val first: SubtitleStyle? = null,
    val second: SubtitleStyle? = null,
    val named: List<CaptionPreset> = emptyList(),
    val lockPosition: Boolean = false,
    val lockSize: Boolean = false,
    val hasFont: Boolean = false,
    val captionsOnRewind: Boolean = false,
) {
    fun withoutFont(): CaptionLooks {
        fun SubtitleStyle.clearFont() = copy(adjustments = adjustments.copy(localFont = false))
        return copy(hasFont = false, adjustments = adjustments.copy(localFont = false),
            first = first?.clearFont(), second = second?.clearFont(), named = named.map { it.copy(style = it.style.clearFont()) })
    }

    fun encode(): String {
        // Older profiles may contain unbounded, unknown labels. Save their rendered equivalents
        // only in the local slot. Never rewrite the user's original synced strings on save.
        fun encodeLook(style: SubtitleStyle) = style.adjustments.json()
            .put("font", if (style.isModern) SubtitleStyle.MODERN else "classic")
            .put("size", SubtitleStyle.sizes.firstOrNull { it.first == style.sizeId }?.first ?: SubtitleStyle.DEFAULT_SIZE)
            .put("scale", style.sizeScale.takeIf { it.isFinite() }?.coerceIn(SubtitleStyle.SIZE_SCALE_RANGE) ?: 1.0)
            .put("color", SubtitleStyle.colors.firstOrNull { it.first == style.colorId }?.first ?: SubtitleStyle.DEFAULT_COLOR)
            .put("brightness", SubtitleStyle.brightnessLevels.firstOrNull { it.id == style.brightnessId }?.id
                ?: SubtitleStyle.DEFAULT_BRIGHTNESS)
            .put("background", SubtitleStyle.backgrounds.firstOrNull { it.first == style.backgroundId }?.first
                ?: SubtitleStyle.DEFAULT_BACKGROUND)
        return JSONObject().put("active", adjustments.json()).apply {
            first?.let { put("first", encodeLook(it)) }
            second?.let { put("second", encodeLook(it)) }
            put("named", JSONArray().apply {
                named.take(CAPTION_PRESET_LIMIT).forEach { put(JSONObject().put("name", it.name).put("style", encodeLook(it.style))) }
            })
            put("captionsOnRewind", captionsOnRewind)
            put("lockPosition", lockPosition).put("lockSize", lockSize).put("hasFont", hasFont)
        }.toString()
    }

    companion object {
        fun read(raw: String?): CaptionLooks {
            val obj = raw?.takeIf { it.length <= 32 * 1024 }?.let { runCatching { JSONObject(it) }.getOrNull() }
                ?: return CaptionLooks()
            fun slot(saved: JSONObject?) = runCatching {
                requireNotNull(saved)
                fun id(name: String, choices: List<Pair<String, String>>) =
                    choices.first { it.first == saved.getString(name) }.first
                SubtitleStyle(
                    id("font", SubtitleStyle.fonts), id("size", SubtitleStyle.sizes),
                    (saved.get("scale") as Number).toDouble().also { require(it in SubtitleStyle.SIZE_SCALE_RANGE) },
                    id("color", SubtitleStyle.colors),
                    SubtitleStyle.brightnessLevels.first { it.id == saved.getString("brightness") }.id,
                    id("background", SubtitleStyle.backgrounds), CaptionAdjustments.read(saved),
                )
            }.getOrNull()
            val active = runCatching { CaptionAdjustments.read(obj.getJSONObject("active")) }.getOrDefault(CaptionAdjustments())
            val named = mutableListOf<CaptionPreset>()
            obj.optJSONArray("named")?.let { rows ->
                for (index in 0 until minOf(rows.length(), CAPTION_PRESET_LIMIT)) {
                    val row = rows.optJSONObject(index) ?: continue
                    val name = named.availableName(row.opt("name") as? String ?: continue) ?: continue
                    named.add(CaptionPreset(name, slot(row.optJSONObject("style")) ?: continue))
                }
            }
            val result = CaptionLooks(active, slot(obj.optJSONObject("first")), slot(obj.optJSONObject("second")), named,
                obj.opt("lockPosition") == true, obj.opt("lockSize") == true, obj.opt("hasFont") == true,
                obj.opt("captionsOnRewind") == true)
            return if (result.hasFont) result else result.withoutFont()
        }
    }
}

internal data class CaptionViewer(
    val key: String, val generation: Long, val mount: Any?, val selection: Any?,
    val personal: Boolean = true, val binding: String? = null,
) {
    companion object {
        fun key(owner: String?, profile: String): String? {
            if (owner.isNullOrBlank() || profile.isBlank()) return null
            val scope = "captions.v1|${owner.length}|$owner|$profile"
            return MessageDigest.getInstance("SHA-256").digest(scope.toByteArray()).joinToString("") { "%02x".format(it) }
        }

        fun current(context: Context): CaptionViewer? = selected(context, editing = true)

        // A delay follows the selected viewer even when the add-on receipt is being
        // renewed. This read never confers permission to edit any preference.
        fun delayListener(context: Context): CaptionViewer? = selected(context, editing = false)

        private fun selected(context: Context, editing: Boolean): CaptionViewer? {
            val manager = (context.applicationContext as? VortXApplication)?.syncManager ?: return null
            val current = manager.sessionOwnerPresentation.value
            val store = ProfileStore.sharedOrNull()
            if (store?.needsPicker == true) return null
            val roster = store?.pickerRoster?.value
            val viewer = resolve(LastStreamStore.confirmedOwner(), current, roster,
                store?.activeProfile?.value, store?.preparedPlaybackAccess) ?: return null
            return if (roster == null) viewer.copy(personal = editing && viewer.personal) else viewer.copy(
                personal = editing && viewer.personal && store.isUnrestrictedAdult(roster),
                binding = captionScopeDigest(store.activeKeychainAccount),
            )
        }

        // The persisted key survives a return visit. The selection token and account generation do not.
        fun resolve(owner: String?, current: SessionOwnerSnapshot, roster: AdmittedPickerRoster?,
                    profile: UserProfile?, selection: Any?): CaptionViewer? {
            if (current is SessionOwnerSnapshot.Account && selection == null) return null
            if (current is SessionOwnerSnapshot.SignedOutLocal &&
                (roster != null || (profile != null && profile.id != UserProfile.OWNER_ID))) return null
            val id = badgeProfileId(owner, current, roster, profile) ?: return null
            return CaptionViewer(key(owner, id) ?: return null, current.generation, roster?.mount, selection,
                personal = profile?.isKids != true && profile?.hasPin != true)
        }
    }
}

internal fun captionFile(context: Context): SharedPreferences =
    context.applicationContext.getSharedPreferences("vortx_caption_looks", Context.MODE_PRIVATE)

internal fun SharedPreferences.captionLooks(viewer: CaptionViewer?): CaptionLooks {
    if (viewer == null) return CaptionLooks()
    // Legacy saves omitted false. Only apply the new default when the viewer has no record.
    if (!contains(viewer.key)) return CaptionLooks(captionsOnRewind = viewer.personal)
    val saved = CaptionLooks.read(runCatching { getString(viewer.key, null) }.getOrNull())
    if (!saved.hasFont && saved.named.isEmpty() && !saved.captionsOnRewind) return saved
    val marker = runCatching { getString(SCOPE_PREFIX + viewer.key, null) }.getOrNull()
    return if (viewer.personal && (viewer.binding == null || marker?.substringAfter('.') == viewer.binding)) saved
        else saved.withoutFont().copy(named = emptyList(), captionsOnRewind = false)
}

// The legacy profile digest cannot be reversed on a cold roster refresh. Record an opaque account
// digest in the same editor as each new save, so disappeared viewers can be retired without names.
private const val SCOPE_PREFIX = "caption.scope.v1."
internal fun captionScopeDigest(value: String) = MessageDigest.getInstance("SHA-256").digest(value.toByteArray()).toHexString()

internal fun SharedPreferences.saveCaptionLooks(viewer: CaptionViewer, owner: String, record: CaptionLooks) {
    val marker = captionScopeDigest(owner) + "." + viewer.binding.orEmpty()
    edit().putString(viewer.key, record.encode()).putString(SCOPE_PREFIX + viewer.key, marker).apply()
}

private fun forgetLookKey(file: SharedPreferences, key: String, root: File?, personalOnly: Boolean) {
    if (!CaptionFont.validKey(key)) return
    if (root != null) CaptionFont.remove(root, key)
    if (!personalOnly) {
        file.edit().remove(key).remove(episodeEndKey(key)).remove(SCOPE_PREFIX + key).apply()
    } else {
        val saved = CaptionLooks.read(runCatching { file.getString(key, null) }.getOrNull())
        if (saved.hasFont || saved.named.isNotEmpty() || saved.captionsOnRewind) {
            file.edit().putString(key, saved.withoutFont().copy(named = emptyList(), captionsOnRewind = false).encode()).apply()
        }
    }
}

internal fun forgetCaptionLooks(
    file: SharedPreferences, profile: String, owner: String? = LastStreamStore.confirmedOwner(),
    root: File? = null, personalOnly: Boolean = false,
) {
    forgetLookKey(file, CaptionViewer.key(owner, profile) ?: return, root, personalOnly)
}

internal fun retainCaptionLooks(
    file: SharedPreferences, root: File, owner: String, roster: Set<String>, adultSlots: Map<String, String>,
) {
    if (owner.isBlank()) return
    val scope = captionScopeDigest(owner) + "."
    val viewers = roster.mapNotNullTo(hashSetOf()) { CaptionViewer.key(owner, it) }
    val allowed = adultSlots.mapNotNull { (id, slot) ->
        CaptionViewer.key(owner, id)?.let { it to scope + captionScopeDigest(slot) }
    }.toMap()
    file.all.forEach { (name, value) ->
        if (name.startsWith(SCOPE_PREFIX) && value is String && value.startsWith(scope)) {
            val key = name.removePrefix(SCOPE_PREFIX)
            if (allowed[key] != value) forgetLookKey(file, key, root, personalOnly = key in viewers)
        }
    }
}

internal fun clearAccountCaptionLooks(file: SharedPreferences, root: File) {
    val local = CaptionViewer.key("signed-out", UserProfile.OWNER_ID) ?: return
    file.all.keys.filter { it.startsWith(SCOPE_PREFIX) }.forEach { name ->
        val key = name.removePrefix(SCOPE_PREFIX)
        if (key != local) forgetLookKey(file, key, null, personalOnly = true)
    }
    CaptionFont.clearExcept(root, local)
}

// Unpositioned text cues use bottom padding. Authored cue lines and bitmap coordinates stay intact.
internal data class CaptionPlacement(val textFraction: Float, val bottomPadding: Float)

internal fun SubtitleStyle.placement(
    width: Int, height: Int, hostHeight: Int, videoAspect: Float, fit: Boolean,
    transportHeight: Int = 0, hostWidth: Int = width,
): CaptionPlacement {
    if (height <= 0 || width <= 0) return CaptionPlacement(exoTextSizeFraction, 0.08f)
    val visible = minOf(height, hostHeight.takeIf { it > 0 } ?: height).toFloat()
    val picture = if (fit && videoAspect.isFinite() && videoAspect > 0) minOf(visible, width / videoAspect) else visible
    val bar = (height - picture) / 2f
    val text = minOf(exoTextSizeFraction * picture, width / 9f)
    val position = adjustments.positionFor(hostHeight > hostWidth)
    val gap = when (position) {
        CaptionPosition.BOTTOM -> 0.08f * picture
        CaptionPosition.RAISED -> 0.35f * picture
        CaptionPosition.TOP -> 0.92f * picture - text * 2.8f
    }
    val saved = bar + gap
    if (transportHeight <= 0 || position == CaptionPosition.TOP) {
        return CaptionPlacement(text / height, saved / height)
    }
    // A centered subtitle surface can already end above the bottom of the player. Count that
    // letterbox space once, leave room for two lines, and never move a raised preference down.
    val host = hostHeight.takeIf { it > 0 } ?: height
    val needed = transportHeight + (height - host) / 2f + text * 0.2f
    val limit = minOf(0.48f, (height - bar - text * 2.8f) / height)
    return CaptionPlacement(text / height, maxOf(saved / height, minOf(needed / height, limit)))
}

internal fun captionPreviewSize(fraction: Float, width: Float, height: Float): Float =
    minOf((fraction * 320).coerceAtLeast(11f), (width - 8).coerceAtLeast(1f) / 8, height / 3.4f)
