package com.vortx.android.trickplay

import java.io.OutputStream
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/** Revokes every contribution admission made before an opt-out. */
internal class TrickplayConsentGate {
    private val generation = AtomicLong(0L)

    fun admit(): Long = generation.get()

    fun permits(admission: Long): Boolean = generation.get() == admission

    fun revoke() {
        generation.incrementAndGet()
    }
}

/** A grant is sampled on player mount. Later opt-in must never release older captures or requests. */
internal class TrickplayPermissions(
    val local: () -> Boolean,
    private val read: () -> Boolean,
    private val upload: () -> Boolean,
) {
    private val reads = AtomicBoolean(local() && read())
    private val uploads = AtomicBoolean(local() && upload())

    fun canRead(): Boolean = current(reads, read)
    fun canUpload(): Boolean = current(uploads, upload)
    fun canResolve(): Boolean = canRead() || canUpload()
    fun revokeRead() = reads.set(false)
    fun revokeUpload() = uploads.set(false)

    private fun current(admitted: AtomicBoolean, allowed: () -> Boolean): Boolean {
        if (!admitted.get()) return false
        if (!local() || !allowed()) admitted.set(false)
        return admitted.get()
    }
}

/** Bound the amount of work between withdrawal checks, including the final write. */
internal fun writeTrickplayBody(output: OutputStream, body: ByteArray, allowed: () -> Boolean): Boolean {
    var offset = 0
    while (offset < body.size) {
        if (!allowed()) return false
        val count = minOf(body.size - offset, 16 * 1024)
        output.write(body, offset, count)
        offset += count
    }
    return allowed()
}
