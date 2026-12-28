package com.vortx.android.downloads

import com.vortx.android.engine.DeadlinePublicDns
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.net.Proxy
import java.nio.ByteBuffer
import java.nio.channels.FileChannel
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.nio.file.StandardOpenOption.CREATE_NEW
import java.nio.file.StandardOpenOption.WRITE
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import okhttp3.Call
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Request

internal enum class OfflineSaveResult { SAVED, BUSY, EXISTS, SPACE, FAILED, CANCELLED }

/** One foreground GET, with a second authority check after DNS/TLS. Never retry, follow or resolve a source. */
internal class OfflineTransfer(val source: OfflineSource, private val factory: Call.Factory? = null) {
    private val used = AtomicBoolean()
    private val stopped = AtomicBoolean()
    private val active = AtomicReference<Call?>()
    val cancelled get() = stopped.get()

    fun cancel() {
        stopped.set(true)
        active.get()?.cancel()
    }

    private class Permission(val current: () -> Boolean) {
        val sent = AtomicBoolean()
    }

    fun receive(current: () -> Boolean, accept: (Long, InputStream) -> Boolean): Boolean {
        if (!used.compareAndSet(false, true) || cancelled || !current()) return false
        val request = Request.Builder().url(source.url).header("Accept-Encoding", "identity")
            .tag(Permission::class.java, Permission { !cancelled && current() }).build()
        val call = (factory ?: client).newCall(request)
        active.set(call)
        return try {
            if (cancelled || !current()) return false
            call.execute().use { response ->
                val size = source.length(response) ?: return false
                !cancelled && current() && accept(size, response.body.byteStream())
            }
        } catch (_: IOException) { false }
        finally { active.set(null) }
    }

    companion object {
        private val client by lazy {
            OkHttpClient.Builder().proxy(Proxy.NO_PROXY).dns(DeadlinePublicDns(8_000))
                .followRedirects(false).followSslRedirects(false).retryOnConnectionFailure(false)
                .protocols(listOf(Protocol.HTTP_1_1)).connectTimeout(10, TimeUnit.SECONDS)
                .readTimeout(25, TimeUnit.SECONDS).callTimeout(2, TimeUnit.HOURS)
                .addNetworkInterceptor { chain ->
                    val request = chain.request()
                    val permission = request.tag(Permission::class.java)
                    if (permission == null || !permission.sent.compareAndSet(false, true) || !permission.current() ||
                        request.header("Authorization") != null || request.header("Cookie") != null) throw IOException()
                    chain.proceed(request)
                }.build()
        }
    }
}

/** Stage one private file. A failed write, replaced path or revoked owner cannot publish or erase a replacement. */
internal object OfflineStaging {
    fun write(
        file: File, length: Long, current: () -> Boolean,
        transfer: ((ByteArray, Int, Int) -> Unit) -> Boolean,
        publish: (() -> Boolean) -> Boolean,
    ): Boolean {
        if (!current()) return false
        return try {
            FileChannel.open(file.toPath(), CREATE_NEW, WRITE, NOFOLLOW_LINKS).use { channel ->
                val key = RecoveryStaging.fileKey(file) ?: return false
                fun owned() = RecoveryStaging.fileKey(file) == key
                try {
                    var written = 0L
                    val complete = transfer { bytes, start, count ->
                        if (count <= 0 || count > length - written || !current()) throw IOException()
                        val input = ByteBuffer.wrap(bytes, start, count)
                        while (input.hasRemaining()) if (channel.write(input) <= 0) throw IOException()
                        written += count
                    }
                    if (!complete || written != length || channel.size() != length || !current()) return false
                    channel.force(true)
                    owned() && current() && publish { current() && owned() }
                } finally {
                    if (owned()) Files.deleteIfExists(file.toPath())
                }
            }
        } catch (_: IOException) { false }
    }
}
