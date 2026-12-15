package com.vortx.android.player

import android.net.Uri
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.StreamKey
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.BaseDataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.exoplayer.dash.DashMediaSource
import androidx.media3.exoplayer.dash.manifest.DashManifest
import androidx.media3.exoplayer.dash.manifest.DashManifestParser
import androidx.media3.exoplayer.drm.DefaultDrmSessionManager
import androidx.media3.exoplayer.drm.ExoMediaDrm
import androidx.media3.exoplayer.drm.FrameworkMediaDrm
import androidx.media3.exoplayer.drm.MediaDrmCallback
import androidx.media3.exoplayer.drm.MediaDrmCallbackException
import androidx.media3.exoplayer.upstream.DefaultLoadErrorHandlingPolicy
import com.vortx.android.engine.buildAddonManifestClient
import java.io.IOException
import java.io.InputStream
import java.util.UUID
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response

/** Single-use player transport. No inherited cookies, headers, credentials, caches or redirects.
 * The client builder supplies bounded public DNS, direct TLS connections and a call deadline. */
@UnstableApi
internal class ReferenceMedia3(private val run: ReferenceRun) {
    private val http = buildAddonManifestClient(12_000).newBuilder()
        .retryOnConnectionFailure(false)
        .addInterceptor { chain ->
            if (!run.canRequest()) throw IOException("Reference retired")
            chain.proceed(chain.request())
        }
        .addNetworkInterceptor { chain ->
            if (!run.canRequest()) throw IOException("Reference retired")
            val response = chain.proceed(chain.request())
            // Reject inside OkHttp before even a Retry-After: 0 response can trigger a replay.
            if (response.code != 200 || !run.live()) {
                response.close()
                throw IOException("Reference request refused")
            }
            response
        }.build()

    private fun requireLive() {
        if (!run.live()) throw IOException("Reference retired")
    }

    fun close() {
        http.dispatcher.cancelAll()
    }

    fun source(): DashMediaSource {
        requireLive()
        val item = MediaItem.Builder().setUri(REFERENCE_MPD).setMimeType(MimeTypes.APPLICATION_MPD)
            .setDrmConfiguration(MediaItem.DrmConfiguration.Builder(C.CLEARKEY_UUID)
                .setLicenseUri(REFERENCE_LICENCE).setForceDefaultLicenseUri(true).build()).build()
        val noRetry = DefaultLoadErrorHandlingPolicy(0)
        val manager = DefaultDrmSessionManager.Builder()
            .setUuidAndExoMediaDrmProvider(C.CLEARKEY_UUID, FrameworkMediaDrm.DEFAULT_PROVIDER)
            .setPlayClearSamplesWithoutKeys(false)
            .setSessionKeepaliveMs(C.TIME_UNSET)
            .setLoadErrorHandlingPolicy(noRetry)
            .build(licence)
        return DashMediaSource.Factory { MediaReader() }
            .setManifestParser(::manifest)
            .setLoadErrorHandlingPolicy(noRetry)
            .setDrmSessionManagerProvider { manager }
            .createMediaSource(item)
    }

    // The published single-key reference has encrypted audio and video and clear text tracks.
    // Only the checked AVC/AAC pair is presented. Never open an unclassified or replacement period.
    private fun manifest(uri: Uri, input: InputStream): DashManifest {
        requireLive()
        val parsed = runCatching {
            require(uri.toString() == REFERENCE_MPD)
            val mpd = DashManifestParser().parse(uri, input)
            require(!mpd.dynamic && mpd.periodCount == 1 && mpd.location == null && mpd.utcTiming == null)
            val selected = mutableListOf<StreamKey>()
            val types = mutableSetOf<Int>()
            mpd.getPeriod(0).adaptationSets.forEachIndexed { group, set ->
                if (set.type != C.TRACK_TYPE_VIDEO && set.type != C.TRACK_TYPE_AUDIO) return@forEachIndexed
                set.representations.forEachIndexed { index, representation ->
                    val format = representation.format
                    val drm = requireNotNull(format.drmInitData)
                    require(drm.schemeType == C.CENC_TYPE_cenc && drm.schemeDataCount > 0)
                    require((0 until drm.schemeDataCount).all {
                        val data = drm[it]
                        data.uuid == C.CLEARKEY_UUID || data.uuid == C.COMMON_PSSH_UUID
                    })
                    val expected = if (set.type == C.TRACK_TYPE_VIDEO) MimeTypes.VIDEO_H264 else MimeTypes.AUDIO_AAC
                    if (format.sampleMimeType == expected) {
                        types.add(set.type)
                        selected.add(StreamKey(0, group, index))
                    }
                }
            }
            require(types.size == 2)
            mpd.copy(selected)
        }.getOrNull() ?: throw IOException("Unsupported reference")
        requireLive()
        return parsed
    }

    // Pass the platform challenge and opaque reply directly between MediaDrm and Axinom. No
    // provisioning, licence URLs supplied by the stream, offline storage or user inputs.
    private val licence = object : MediaDrmCallback {
        private fun refused(): Nothing = throw MediaDrmCallbackException(
            DataSpec(Uri.EMPTY), Uri.EMPTY, emptyMap(), 0, IOException("Reference licence unavailable"),
        )

        override fun executeProvisionRequest(uuid: UUID, request: ExoMediaDrm.ProvisionRequest): MediaDrmCallback.Response =
            refused()

        override fun executeKeyRequest(uuid: UUID, request: ExoMediaDrm.KeyRequest): MediaDrmCallback.Response {
            if (uuid != C.CLEARKEY_UUID || request.data.size !in 1..65_536 || !run.beginLicence()) refused()
            return runCatching {
                val post = Request.Builder().url(REFERENCE_LICENCE)
                    .post(request.data.toRequestBody("application/json".toMediaType())).build()
                requireLive()
                http.newCall(post).execute().use { response ->
                    require(response.code == 200 && !response.body.source().request(65_537L))
                    val bytes = response.body.bytes()
                    require(bytes.isNotEmpty())
                    requireLive()
                    MediaDrmCallback.Response(bytes)
                }
            }.getOrElse { refused() }
        }
    }

    private inner class MediaReader : BaseDataSource(true) {
        private var uri: Uri? = null
        private var response: Response? = null
        private var remaining = 0L

        override fun open(dataSpec: DataSpec): Long {
            requireLive()
            val url = dataSpec.uri.toString()
            if (!referenceMedia(url) || dataSpec.httpMethod != DataSpec.HTTP_METHOD_GET || dataSpec.httpBody != null ||
                dataSpec.position != 0L || dataSpec.length != C.LENGTH_UNSET.toLong()) throw IOException("Unsupported resource")
            transferInitializing(dataSpec)
            val next = try {
                http.newCall(Request.Builder().url(url).header("Accept-Encoding", "identity").build()).execute()
            } catch (_: IOException) { throw IOException("Reference unavailable") }
            val limit = if (url == REFERENCE_MPD) 1_048_576L else 16_777_216L
            remaining = next.body.contentLength()
            if (next.header("Content-Encoding")?.equals("identity", ignoreCase = true) == false ||
                next.header("Content-Range") != null || remaining !in 1L..limit || !run.live()) {
                next.close()
                throw IOException("Unsupported response")
            }
            uri = dataSpec.uri
            response = next
            transferStarted(dataSpec)
            return remaining
        }

        override fun getUri(): Uri? = uri

        override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
            requireLive()
            if (length == 0) return 0
            if (remaining == 0L) return C.RESULT_END_OF_INPUT
            val count: Int
            try {
                count = checkNotNull(response).body.byteStream().read(buffer, offset, minOf(length, remaining.toInt()))
            } catch (_: IOException) { throw IOException("Reference read failed") }
            if (count <= 0) throw IOException("Incomplete reference")
            requireLive()
            remaining -= count
            bytesTransferred(count)
            return count
        }

        override fun close() {
            response?.close()
            response = null
            if (uri != null) { uri = null; transferEnded() }
        }
    }
}
