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
import java.security.MessageDigest
import org.json.JSONObject

enum class CaptionPosition(val mpv: String) { BOTTOM("100"), RAISED("65"), TOP("0") }
enum class CaptionEdge { DEFAULT, STRONG, OFF }

data class CaptionAdjustments(
    val position: CaptionPosition = CaptionPosition.BOTTOM,
    val bold: Boolean = false,
    val edge: CaptionEdge = CaptionEdge.DEFAULT,
    val opacity: Int = 100,
    val fill: Int = 0,
) {
    internal fun json() = JSONObject().put("position", position.name).put("bold", bold)
        .put("edge", edge.name).put("opacity", opacity).put("fill", fill)

    companion object {
        internal val opacityLevels = listOf(100, 80, 60)
        internal val fillLevels = listOf(0, 25, 50, 75, 100)
        internal fun read(obj: JSONObject) = CaptionAdjustments(
            position = CaptionPosition.valueOf(obj.getString("position")),
            bold = obj.get("bold") as Boolean,
            edge = CaptionEdge.valueOf(obj.getString("edge")),
            opacity = (obj.get("opacity") as Int).also { require(it in opacityLevels) },
            fill = (obj.get("fill") as Int).also { require(it in fillLevels) },
        )
    }
}

/** Keep only the extra controls and two saved looks on this device. The six original keys stay canonical. */
internal data class CaptionLooks(
    val adjustments: CaptionAdjustments = CaptionAdjustments(),
    val first: SubtitleStyle? = null,
    val second: SubtitleStyle? = null,
) {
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
        }.toString()
    }

    companion object {
        fun read(raw: String?): CaptionLooks {
            val obj = raw?.takeIf { it.length <= 4096 }?.let { runCatching { JSONObject(it) }.getOrNull() }
                ?: return CaptionLooks()
            fun slot(key: String) = runCatching {
                val saved = obj.getJSONObject(key)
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
            return CaptionLooks(active, slot("first"), slot("second"))
        }
    }
}

internal data class CaptionViewer(val key: String, val generation: Long, val mount: Any?, val selection: Any?) {
    companion object {
        fun key(owner: String?, profile: String): String? {
            if (owner.isNullOrBlank() || profile.isBlank()) return null
            val scope = "captions.v1|${owner.length}|$owner|$profile"
            return MessageDigest.getInstance("SHA-256").digest(scope.toByteArray()).joinToString("") { "%02x".format(it) }
        }

        fun current(context: Context): CaptionViewer? {
            val manager = (context.applicationContext as? VortXApplication)?.syncManager ?: return null
            val current = manager.sessionOwnerPresentation.value
            val store = ProfileStore.sharedOrNull()
            if (store?.needsPicker == true) return null
            return resolve(LastStreamStore.confirmedOwner(), current, store?.pickerRoster?.value,
                store?.activeProfile?.value, store?.preparedPlaybackAccess)
        }

        // The persisted key survives a return visit. The selection token and account generation do not.
        fun resolve(owner: String?, current: SessionOwnerSnapshot, roster: AdmittedPickerRoster?,
                    profile: UserProfile?, selection: Any?): CaptionViewer? {
            if (current is SessionOwnerSnapshot.Account && selection == null) return null
            if (current is SessionOwnerSnapshot.SignedOutLocal &&
                (roster != null || (profile != null && profile.id != UserProfile.OWNER_ID))) return null
            val id = badgeProfileId(owner, current, roster, profile) ?: return null
            return CaptionViewer(key(owner, id) ?: return null, current.generation, roster?.mount, selection)
        }
    }
}

internal fun captionFile(context: Context): SharedPreferences =
    context.applicationContext.getSharedPreferences("vortx_caption_looks", Context.MODE_PRIVATE)

internal fun SharedPreferences.captionLooks(viewer: CaptionViewer?): CaptionLooks =
    if (viewer == null) CaptionLooks() else CaptionLooks.read(runCatching { getString(viewer.key, null) }.getOrNull())

internal fun forgetCaptionLooks(file: SharedPreferences, profile: String, owner: String? = LastStreamStore.confirmedOwner()) {
    val key = CaptionViewer.key(owner, profile) ?: return
    file.edit().remove(key).remove(episodeEndKey(key)).apply()
}

// Unpositioned text cues use bottom padding. Authored cue lines and bitmap coordinates stay intact.
internal data class CaptionPlacement(val textFraction: Float, val bottomPadding: Float)

internal fun SubtitleStyle.placement(
    width: Int, height: Int, hostHeight: Int, videoAspect: Float, fit: Boolean,
    transportHeight: Int = 0,
): CaptionPlacement {
    if (height <= 0 || width <= 0) return CaptionPlacement(exoTextSizeFraction, 0.08f)
    val visible = minOf(height, hostHeight.takeIf { it > 0 } ?: height).toFloat()
    val picture = if (fit && videoAspect.isFinite() && videoAspect > 0) minOf(visible, width / videoAspect) else visible
    val bar = (height - picture) / 2f
    val text = minOf(exoTextSizeFraction * picture, width / 9f)
    val gap = when (adjustments.position) {
        CaptionPosition.BOTTOM -> 0.08f * picture
        CaptionPosition.RAISED -> 0.35f * picture
        CaptionPosition.TOP -> 0.92f * picture - text * 2.8f
    }
    val saved = bar + gap
    if (transportHeight <= 0 || adjustments.position == CaptionPosition.TOP) {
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
