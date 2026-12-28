package com.vortx.android.player

import android.content.Context
import android.graphics.Typeface
import android.graphics.fonts.Font
import android.graphics.fonts.FontFamily
import android.os.Build
import androidx.annotation.RequiresApi
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.produceState
import androidx.compose.ui.platform.LocalContext
import java.io.File
import java.io.InputStream
import java.nio.ByteBuffer
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.isActive
import kotlinx.coroutines.withContext

/** One private, replaceable face. No document name, original URI, platform installation or account field. */
internal object CaptionFont {
    const val MAX_BYTES = 2 * 1024 * 1024
    private val providers = setOf("com.android.externalstorage.documents", "com.android.providers.downloads.documents")
    private val keyPattern = Regex("[a-f0-9]{64}")

    fun local(scheme: String?, authority: String?, path: List<String>) =
        scheme == "content" && authority in providers && path.size == 2 && path.first() == "document" && path.last().isNotBlank()

    fun validKey(key: String) = keyPattern.matches(key)

    fun file(root: File, key: String): File {
        require(validKey(key))
        return File(File(root.canonicalFile, "caption-faces"), key)
    }

    // Include an interrupted import. A profile key is always a digest, never a file name from the picker.
    fun remove(root: File, key: String) = removeCopies(root) { it == key }
    fun clearExcept(root: File, local: String) = removeCopies(root) { it != local }

    private fun removeCopies(root: File, matches: (String) -> Boolean) {
        val directory = File(root.canonicalFile, "caption-faces")
        if (!directory.isDirectory || directory.canonicalFile != directory.absoluteFile) return
        for (copy in directory.listFiles().orEmpty()) {
            val key = copy.name.substringBefore('.')
            if (validKey(key) && matches(key) && (copy.name == key || copy.name.endsWith(".part"))) copy.delete()
        }
    }

    fun read(input: InputStream, declared: Long, current: () -> Boolean, valid: (ByteArray) -> Boolean): ByteArray? {
        if (declared !in 12L..MAX_BYTES || !current()) return null
        val bytes = ByteArray(declared.toInt())
        var offset = 0
        while (offset < bytes.size) {
            if (!current()) return null
            val count = input.read(bytes, offset, minOf(8192, bytes.size - offset))
            if (count <= 0) return null
            offset += count
        }
        if (!current() || input.read() != -1) return null
        // TrueType or OpenType, then the native parser must accept the complete file.
        if (!hasFontDirectory(bytes)) return null
        return bytes.takeIf { valid(it) && current() }
    }

    private fun hasFontDirectory(bytes: ByteArray): Boolean {
        if (bytes.size !in 12..MAX_BYTES) return false
        val data = ByteBuffer.wrap(bytes)
        val sfnt = data.int
        if (sfnt != 0x00010000 && sfnt != 0x4F54544F) return false
        val tables = data.short.toInt()
        val end = 12 + 16 * tables
        if (tables !in 1..128 || end > bytes.size) return false
        var head = false
        for (i in 0 until tables) {
            val base = 12 + i * 16
            val offset = data.getInt(base + 8)
            val length = data.getInt(base + 12)
            if (offset !in end..bytes.size || length !in 0..bytes.size - offset) return false
            if (data.getInt(base) == 0x68656164) { // head
                if (head || length < 54 || data.getInt(offset + 12) != 0x5F0F3CF5) return false
                head = true
            }
        }
        return head
    }

    @RequiresApi(29)
    fun typeface(bytes: ByteArray): Typeface? = try {
        require(hasFontDirectory(bytes))
        val data = ByteBuffer.allocateDirect(bytes.size).apply { put(bytes); rewind() }
        val family = FontFamily.Builder(Font.Builder(data).build()).build()
        Typeface.CustomFallbackBuilder(family).setSystemFallback("sans-serif").build()
    } catch (_: Exception) { null }

    /** Stage privately on IO. Recheck the exact launch snapshot before the only visible rename. */
    suspend fun install(context: Context, settings: CaptionSettings, bytes: ByteArray, visible: () -> Boolean): Boolean {
        val viewer = settings.viewer?.takeIf { it.personal } ?: return false
        val target = file(context.noBackupFilesDir, viewer.key)
        var stage: File? = null
        return try {
            withContext(Dispatchers.IO) {
                val directory = checkNotNull(target.parentFile)
                check(directory.isDirectory || directory.mkdirs())
                check(directory.canonicalFile == directory.absoluteFile)
                val temp = File.createTempFile(viewer.key + ".", ".part", directory)
                stage = temp
                temp.writeBytes(bytes)
            }
            visible() && settings.changeFont(true) {
                val staged = stage ?: return@changeFont false
                staged.renameTo(target)
            }
        } catch (cancel: CancellationException) { throw cancel }
        catch (_: Exception) { false }
        finally { stage?.delete() }
    }
}

internal suspend fun captionFace(context: Context, viewer: CaptionViewer): Typeface? {
    if (Build.VERSION.SDK_INT < 29 || !viewer.personal || viewer != CaptionViewer.current(context)) return null
    val face = withContext(Dispatchers.IO) {
        val load = currentCoroutineContext()
        val file = CaptionFont.file(context.noBackupFilesDir, viewer.key)
        try {
            var prepared: Typeface? = null
            file.inputStream().use { input ->
                CaptionFont.read(input, file.length(), { load.isActive }) { bytes ->
                    prepared = CaptionFont.typeface(bytes)
                    prepared != null
                }
            }?.let { prepared }
        } catch (cancel: CancellationException) { throw cancel }
        catch (_: Exception) { null }
    }
    return face.takeIf { viewer == CaptionViewer.current(context) && captionFile(context).captionLooks(viewer).hasFont }
}

@Composable
internal fun rememberCaptionFace(style: SubtitleStyle): Typeface? {
    if (!style.adjustments.localFont || Build.VERSION.SDK_INT < 29) return null
    val context = LocalContext.current.applicationContext
    val viewer = CaptionViewer.current(context)?.takeIf { it.personal } ?: return null
    return key(viewer) {
        val face by produceState<Typeface?>(null, viewer) { value = captionFace(context, viewer) }
        face
    }
}
