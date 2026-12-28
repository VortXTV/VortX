package com.vortx.android.player

import android.graphics.Bitmap
import android.os.Handler
import android.view.PixelCopy
import android.view.SurfaceHolder
import android.view.SurfaceView
import java.io.ByteArrayOutputStream
import kotlin.coroutines.resume
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext

/** Copy the video buffer only. Never copy the window, captions or the composited player controls. */
internal suspend fun SurfaceView.copyVideoPreview(
    size: Pair<Int, Int>, handler: Handler, stillCurrent: () -> Boolean,
): ByteArray? {
    val original = holder.surface
    if (!isAttachedToWindow || !original.isValid || !stillCurrent()) return null
    var replaced = false
    val observer = object : SurfaceHolder.Callback {
        override fun surfaceCreated(holder: SurfaceHolder) { replaced = true }
        override fun surfaceDestroyed(holder: SurfaceHolder) { replaced = true }
        override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) { replaced = true }
    }
    fun valid() = !replaced && isAttachedToWindow && original.isValid && holder.surface === original && stillCurrent()
    holder.addCallback(observer)
    try {
        val bitmap = Bitmap.createBitmap(size.first, size.second, Bitmap.Config.ARGB_8888)
        // PixelCopy retains the target until its callback, even after coroutine cancellation.
        val copied = suspendCancellableCoroutine { continuation ->
            try {
                PixelCopy.request(original, bitmap, { result ->
                    if (continuation.isActive) continuation.resume(result == PixelCopy.SUCCESS)
                    else bitmap.recycle()
                }, handler)
            } catch (_: IllegalArgumentException) {
                continuation.resume(false)
            }
        }
        try {
            if (!copied || !valid()) return null
            val jpeg = withContext(Dispatchers.Default) {
                currentCoroutineContext().ensureActive()
                val bytes = ByteArrayOutputStream()
                if (bitmap.compress(Bitmap.CompressFormat.JPEG, 72, bytes)) bytes.toByteArray() else null
            }
            return jpeg?.takeIf { valid() }
        } finally {
            bitmap.recycle()
        }
    } finally {
        holder.removeCallback(observer)
    }
}
