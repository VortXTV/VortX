package com.vortx.android.ui.badges

import android.graphics.Canvas as AndroidCanvas
import android.graphics.Paint
import android.graphics.Path
import android.graphics.Typeface
import android.os.Build
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.size
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.nativeCanvas
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import com.vortx.android.R
import com.vortx.android.ui.components.Badge
import com.vortx.android.ui.components.BadgeStyle
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.theme.VortXTheme
import org.json.JSONArray
import org.json.JSONObject
import kotlin.math.ceil
import kotlin.math.min

private fun JSONObject.float(key: String, fallback: Double = 0.0) = optDouble(key, fallback).toFloat()
private fun Int.opaque() = this or 0xFF000000.toInt()

private fun path(d: String) = Path().apply {
    var x = 0f
    var y = 0f
    var startX = 0f
    var startY = 0f
    for ((cmd, args) in parseBadgePath(d)) {
        when (cmd) {
            "M" -> { x = args[0]; y = args[1]; startX = x; startY = y; moveTo(x, y) }
            "L" -> { x = args[0]; y = args[1]; lineTo(x, y) }
            "H" -> { x = args[0]; lineTo(x, y) }
            "V" -> { y = args[0]; lineTo(x, y) }
            "C" -> { x = args[4]; y = args[5]; cubicTo(args[0], args[1], args[2], args[3], x, y) }
            "Q" -> { x = args[2]; y = args[3]; quadTo(args[0], args[1], x, y) }
            "Z" -> { x = startX; y = startY; close() }
        }
    }
}

internal class BadgeArt(
    val catalog: BadgeCatalogue,
    val paths: Map<String, Path>,
    val palette: BadgePalette,
    val prefs: BadgePreferences,
    val tv: Boolean,
    val pack: BadgePack?,
) {
    val surface: Color
        @Composable get() = with(VortXTheme.colors) {
            if (tv) surface1 else Color(badgeMix(0xFFFFFF, .06, badgeMix(0x141110, .5, canvas.toArgb())).opaque())
        }
}

internal val LocalBadgeArt = compositionLocalOf<BadgeArt?> { null }

@Composable
internal fun rememberBadgeArt(prefs: BadgePreferences, tv: Boolean, pack: BadgePack? = null): BadgeArt {
    val context = LocalContext.current
    val catalog = remember(context) {
        val text = context.resources.openRawResource(R.raw.source_badges).bufferedReader().use { it.readText() }
        BadgeCatalogue(JSONObject(text))
    }
    val paths = remember(catalog) {
        buildMap {
            val shapes = catalog.data.getJSONObject("shapes")
            for (name in shapes.keys()) shapes.getJSONObject(name).getJSONArray("paths").objects {
                val d = it.getString("d")
                put(d, path(d))
            }
        }
    }
    val accent = VortXTheme.colors.accent.toArgb() and 0xFFFFFF
    val palette = remember(accent) { BadgePalette(accent) }
    return remember(catalog, palette, prefs, tv, pack) { BadgeArt(catalog, paths, palette, prefs, tv, pack) }
}

/** Null selects the original layout. An empty list is an intentional choice to show no optional facts. */
@Composable
internal fun BadgeArt.arranged(quality: String?, pills: List<String>, facts: List<String>): List<PresentedBadge>? {
    val custom = pack ?: return null
    return remember(catalog, custom, quality, pills, facts) { custom.arrange(catalog, quality, pills, facts) }
}

@Composable
internal fun PresentedSourceBadge(art: BadgeArt, item: PresentedBadge, spokenByRow: Boolean = true) {
    if (art.prefs.style == "classic") {
        Badge(item.raw, style = if (item.kind == "quality") BadgeStyle.Quality else BadgeStyle.Neutral)
    } else {
        SourceBadge(art, item.kind, item.raw, spokenByRow = spokenByRow) { Badge(item.raw) }
    }
}

@Composable
internal fun SourceBadge(art: BadgeArt, kind: String, raw: String, surface: Color = art.surface,
                         spokenByRow: Boolean = false,
                         fallback: @Composable () -> Unit = { Text(raw.displayLabel(), style = VortXTheme.type.label) }) {
    val badge = remember(art.catalog, kind, raw) { art.catalog.resolve(kind, raw) }
    if (badge == null) {
        fallback()
        return
    }
    val density = LocalDensity.current
    val drawing = remember(art, badge, surface, density) {
        BadgeDrawing(art, badge, surface.toArgb(), density.density, density.fontScale)
    }
    val width = with(density) { ceil(drawing.width).toDp() }
    val height = with(density) { ceil(drawing.height).toDp() }
    // Clickable rows already announce the facts and state. Standalone samples announce each badge.
    val speech = if (spokenByRow) Modifier else Modifier.semantics { contentDescription = badge.spoken }
    Canvas(Modifier.size(width, height).then(speech)) {
        drawing.draw(drawContext.canvas.nativeCanvas, size.width, size.height)
    }
}

/** Measure whole glyphs so a narrow phone can choose the short form before fitting the plate. */
private class BadgeDrawing(
    private val art: BadgeArt, private val badge: ResolvedBadge, surface: Int,
    private val dp: Float, fontScale: Float,
) {
    private val look = art.palette.look(badge.category, art.prefs, surface)
    private val layout = art.catalog.data.getJSONObject("layout")
    private val device = layout.getJSONObject("devices").getJSONObject(if (art.tv) "androidTv" else "androidPhone")
    private val bf = device.float("bf") * dp * fontScale
    val height = device.float("bh") * dp * fontScale
    private val warning = badge.category == "warning"
    private val pad = .62f * bf
    private val leading = if (warning) 1.05f * bf else pad
    private val brush = Paint(Paint.ANTI_ALIAS_FLAG)
    private val baseline = Paint(Paint.ANTI_ALIAS_FLAG).apply { textSize = bf }.let {
        (height - it.ascent() - it.descent()) / 2
    }
    private val normal = Glyph(badge.definition.getJSONObject("glyph"))
    private val short = if (art.tv) null else badge.definition.optJSONObject("shortGlyph")?.let { Glyph(it) }
    val width = normal.end + pad

    private inner class Glyph(glyph: JSONObject) {
        var end = leading
        val draws = mutableListOf<(AndroidCanvas) -> Unit>()

        init {
            append(glyph.getJSONArray("parts"), .36f * bf)
            if ("channels" in badge.values) {
                end += .36f * bf
                text(badge.definition.getJSONObject("channels").getJSONObject("part"))
            }
        }

        private fun append(parts: JSONArray, gap: Float) {
            for (i in 0 until parts.length()) {
                if (i != 0) end += gap
                val part = parts.getJSONObject(i)
                when {
                    part.has("group") -> append(part.getJSONArray("group"), 0f)
                    part.has("shape") -> shape(part.getString("shape"))
                    else -> text(part)
                }
            }
        }

        private fun shape(name: String) {
            val shape = art.catalog.data.getJSONObject("shapes").getJSONObject(name)
            val view = shape.getJSONArray("viewBox")
            val size = layout.getJSONObject("shapeSizes").getJSONArray(shape.getString("size"))
            val w = size.getDouble(0).toFloat() * bf
            val h = size.getDouble(1).toFloat() * bf
            val x = end
            val sx = w / view.getInt(0)
            val sy = h / view.getInt(1)
            shape.getJSONArray("paths").objects { rec ->
                val outline = art.paths.getValue(rec.getString("d"))
                val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                    color = look.ink.opaque()
                    if (rec.getString("paint") == "stroke") {
                        style = Paint.Style.STROKE
                        strokeWidth = rec.float("strokeWidth")
                        if (rec.optString("lineCap") == "round") strokeCap = Paint.Cap.ROUND
                        if (rec.optString("lineJoin") == "round") strokeJoin = Paint.Join.ROUND
                    }
                }
                draws += { canvas ->
                    canvas.save()
                    canvas.translate(x, (height - h) / 2)
                    canvas.scale(sx, sy)
                    canvas.drawPath(outline, paint)
                    canvas.restore()
                }
            }
            end += w
        }

        private fun text(part: JSONObject) {
            val word = badge.expand(part.getString("text"))
            val run = art.catalog.data.getJSONObject("runStyles").getJSONObject(part.getString("run"))
            val weight = run.getInt("weight")
            val italic = run.getBoolean("italic")
            val box = run.optJSONObject("box")
            val divider = run.optJSONObject("divider")
            val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                typeface = if (Build.VERSION.SDK_INT >= 28) Typeface.create(Typeface.DEFAULT, weight, italic)
                    else Typeface.create(Typeface.DEFAULT, (if (weight >= 600) Typeface.BOLD else 0) or (if (italic) Typeface.ITALIC else 0))
                textSize = run.float("size") * bf
                letterSpacing = run.float("tracking") / run.float("size")
                color = (if (box != null) look.plate else look.ink).opaque()
                fontFeatureSettings = "tnum"
            }
            val start = end + run.float("leading") * bf
            val padding = (box?.float("paddingHorizontal") ?: 0f) * bf
            val x = start + padding + if (divider != null) dp + divider.float("paddingLeading") * bf else 0f
            val right = x + paint.measureText(word) + padding
            val y = baseline - run.float("rise") * bf
            draws += { canvas ->
                if (box != null) {
                    val radius = box.float("radius") * bf
                    brush.color = look.ink.opaque()
                    val top = (height - paint.textSize - (box.float("paddingTop") + box.float("paddingBottom")) * bf) / 2
                    canvas.drawRoundRect(start, top, right, height - top, radius, radius, brush)
                }
                if (divider != null) {
                    val top = (height - divider.float("height") * bf) / 2
                    brush.color = look.ink.opaque()
                    canvas.drawRect(start, top, start + dp, height - top, brush)
                }
                canvas.drawText(word, x, y, paint)
            }
            end = right + run.float("trailing") * bf
        }
    }

    fun draw(canvas: AndroidCanvas, w: Float, h: Float) {
        val glyph = if (w + .5f < width) short ?: normal else normal
        val natural = glyph.end + pad
        val scale = min(1f, min(w / natural, h / height))
        if (scale <= 0f) return
        canvas.save()
        canvas.translate(0f, (h - height * scale) / 2)
        canvas.scale(scale, scale)
        val radius = height * .2f
        val edge = if (badge.category == "cached") device.float("cw") * dp else dp
        brush.color = look.plate.opaque()
        canvas.drawRoundRect(0f, 0f, natural, height, radius, radius, brush)
        brush.color = look.edge.opaque()
        if (warning) {
            canvas.save()
            canvas.clipRect(edge, edge, bf * .48f, height - edge)
            brush.strokeWidth = bf * .2f
            var y = -bf
            while (y < height + bf) {
                canvas.drawLine(0f, y + bf, bf, y, brush)
                y += bf * .44f
            }
            canvas.restore()
        }
        brush.style = Paint.Style.STROKE
        brush.strokeWidth = edge
        canvas.drawRoundRect(edge / 2, edge / 2, natural - edge / 2, height - edge / 2, radius, radius, brush)
        brush.style = Paint.Style.FILL
        glyph.draws.forEach { it(canvas) }
        canvas.restore()
    }
}
