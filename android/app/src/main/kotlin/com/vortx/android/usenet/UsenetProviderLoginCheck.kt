package com.vortx.android.usenet

import java.io.InputStream
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.Socket
import java.net.SocketTimeoutException
import javax.net.ssl.SSLException
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLSocketFactory
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.InternalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.isActive
import kotlinx.coroutines.withContext
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.withTimeout

internal enum class UsenetLoginResult {
    SIGNED_IN, USER_ACCEPTED, REFUSED, TLS_REQUIRED, INVALID, TLS_FAILED, TIMEOUT, UNAVAILABLE, UNEXPECTED,
}

/** One explicit sign-in on one saved TLS endpoint. Never tries a backup or requests an article. */
internal class UsenetProviderLoginCheck(
    private val store: UsenetPlaybackProviders,
    private val connect: suspend (UsenetProviderCredentials, () -> Boolean) -> UsenetLoginResult? = ::secureLogin,
) {
    suspend fun run(read: UsenetProviderRead.Available, server: UsenetProviderServer,
        viewerCurrent: () -> Boolean): UsenetLoginResult? = withContext(Dispatchers.IO) {
        val context = currentCoroutineContext()
        fun current() = context.isActive && viewerCurrent() && store.isCurrent(read.owner, read.revision)
        fun saved() = try {
            current() && store.snapshot(read.owner) == read && current()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) { false }
        if (read.servers.servers.singleOrNull { it.id == server.id } !== server || !saved()) return@withContext null
        if (!server.useSSL) return@withContext UsenetLoginResult.TLS_REQUIRED
        val login = server.credentials
        if (!login.validForTest()) return@withContext UsenetLoginResult.INVALID
        val answer = try {
            withTimeout(10_000L) {
                val attempt = currentCoroutineContext()
                connect(login) { attempt.isActive && saved() && attempt.isActive }
            }
        } catch (_: TimeoutCancellationException) {
            context.ensureActive()
            UsenetLoginResult.TIMEOUT
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: SSLException) {
            UsenetLoginResult.TLS_FAILED
        } catch (_: SocketTimeoutException) {
            UsenetLoginResult.TIMEOUT
        } catch (_: Exception) {
            UsenetLoginResult.UNAVAILABLE
        }
        context.ensureActive()
        answer?.takeIf { saved() }
    }
}

private fun UsenetProviderCredentials.validForTest(): Boolean = isValid && listOf(username, password).all {
    it.isNotBlank() && it.length <= 1024 && it.none(Char::isISOControl) &&
        Charsets.UTF_8.newEncoder().canEncode(it) && it.toByteArray(Charsets.UTF_8).size <= 1024
}

@OptIn(InternalCoroutinesApi::class)
private suspend fun secureLogin(login: UsenetProviderCredentials, current: () -> Boolean): UsenetLoginResult? {
    if (!login.validForTest() || !current()) return null
    val host = login.host.trim()
    val raw = Socket(Proxy.NO_PROXY)
    val cancellation = currentCoroutineContext()[Job]?.invokeOnCompletion(onCancelling = true, invokeImmediately = true) {
        runCatching { raw.close() }
    }
    try {
        val address = InetSocketAddress(host, login.port)
        if (!current()) return null
        raw.soTimeout = 8_000
        raw.connect(address, 8_000)
        if (!current()) return null
        val factory = SSLSocketFactory.getDefault() as SSLSocketFactory
        (factory.createSocket(raw, host, login.port, true) as SSLSocket).use { tls ->
            tls.soTimeout = 8_000
            tls.sslParameters = tls.sslParameters.apply { endpointIdentificationAlgorithm = "HTTPS" }
            tls.startHandshake()
            if (!current()) return null
            return usenetLoginExchange(login, tls.inputStream, tls.outputStream, current)
        }
    } finally {
        cancellation?.dispose()
        runCatching { raw.close() }
    }
}

/** A 281 after USER needs no password. Only a 381 challenge authorises PASS. */
internal fun usenetLoginExchange(login: UsenetProviderCredentials, input: InputStream, output: OutputStream,
    current: () -> Boolean): UsenetLoginResult? {
    if (!login.validForTest() || !current()) return null
    // Only a complete CRLF-terminated status line may prompt a credential. Never keep its text.
    fun response(): String? {
        val code = StringBuilder(3)
        for (index in 0..510) {
            val byte = input.read()
            when {
                byte == 13 -> return code.toString().takeIf { index >= 3 && input.read() == 10 }
                byte < 32 || byte == 127 -> return null
                index < 3 -> code.append(byte.toChar())
                index == 3 && byte != 32 -> return null
            }
        }
        return null
    }
    fun send(command: String) {
        output.write((command + "\r\n").toByteArray(Charsets.UTF_8))
        output.flush()
    }
    if (response() !in setOf("200", "201")) return UsenetLoginResult.UNEXPECTED
    if (!current()) return null
    send("AUTHINFO USER ${login.username}")
    when (response()) {
        "281" -> return UsenetLoginResult.USER_ACCEPTED
        "481" -> return UsenetLoginResult.REFUSED
        "381" -> Unit
        else -> return UsenetLoginResult.UNEXPECTED
    }
    if (!current()) return null
    send("AUTHINFO PASS ${login.password}")
    return when (response()) {
        "281" -> UsenetLoginResult.SIGNED_IN
        "481" -> UsenetLoginResult.REFUSED
        else -> UsenetLoginResult.UNEXPECTED
    }
}
