package com.vortx.android.trailer

import com.vortx.android.engine.nativeDirectPlayable
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.singularity.LanguageIndexClient
import java.net.URI
import java.util.Locale
import org.json.JSONObject

/** Only the selected detail may offer these files, and only on an explicit Trailer tap. */
class DirectTrailer private constructor(
    private val owner: PlaybackOwnerToken,
    private val id: String,
    private val type: MediaType,
    private val youtube: String?,
    @Transient private val files: List<File>,
) {
    private class File(val url: String, val key: String, val language: String?)

    override fun toString() = "DirectTrailer"

    internal fun accepts(detail: MetaDetail) = detail.id == id && detail.type == type &&
        detail.directTrailer === this && detail.trailerYouTubeId == youtube && PlaybackOwnerEpoch.isCurrent(owner)

    internal fun contains(url: String) = files.any { it.url == url }

    internal fun retains(other: DirectTrailer, url: String): Boolean =
        owner === other.owner && PlaybackOwnerEpoch.isCurrent(owner) && id == other.id && type == other.type &&
            youtube == other.youtube && files.any { file ->
                file.url == url && other.files.any { it.url == url && it.language == file.language }
            }

    internal fun playable(detail: MetaDetail, languages: List<String>): Playable? {
        if (youtube != null || !accepts(detail)) return null
        val selected = languages.firstNotNullOfOrNull { code ->
            files.firstOrNull { it.language == languageCode(code) }
        } ?: files.first()
        return native(detail, selected)
    }

    /** When both sources exist, preserve the first requested language. An explicit dub
     * cannot silently switch clips or be replaced by an unlabelled provider file. */
    internal fun preferred(detail: MetaDetail, language: String?, explicit: Boolean): Playable? {
        if (youtube == null || !accepts(detail)) return null
        val code = language?.let(::languageCode)
        val selected = files.firstOrNull { code != null && it.language == code }
            ?: files.firstOrNull { !explicit && it.language == null } ?: return null
        return native(detail, selected)
    }

    /** Only a confirmed refusal permits the next preferred language or an unlabelled file. */
    internal fun afterRefusal(detail: MetaDetail, languages: List<String>): Playable? {
        if (youtube == null || !accepts(detail)) return null
        val file = languages.firstNotNullOfOrNull { language ->
            files.firstOrNull { it.language == languageCode(language) }
        } ?: files.firstOrNull { it.language == null } ?: return null
        return native(detail, file)
    }

    private fun native(detail: MetaDetail, selected: File): Playable? {
        val title = detail.name.takeUnless { it.isBlank() || "://" in it } ?: "Trailer"
        val source = StreamSource(id = "trailer", addon = "", title = title, url = selected.url)
        return nativeDirectPlayable(source)?.copy(isTrailer = true)
    }

    internal companion object {
        private val languageNames by lazy {
            Locale.getISOLanguages().associateBy { Locale.forLanguageTag(it).getDisplayLanguage(Locale.ENGLISH).lowercase() }
        }

        private fun languageCode(raw: String): String {
            val value = raw.trim().lowercase()
            return LanguageIndexClient.foldLanguage(value) ?: languageNames[value] ?: value
        }

        private val restricted = setOf("ytId", "infoHash", "fileIdx", "nzbUrl", "nzbUrls", "servers",
            "externalUrl", "vortxProvider", "headers", "requestHeaders", "proxyHeaders",
            "drm", "drmInfo", "license", "licenseUrl")
        private val label = Regex("[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?")
        private val nonPublic = setOf("local", "localdomain", "lan", "localhost", "internal", "home", "arpa", "onion", "corp")
        private val formats = setOf("mp4", "m4v", "mov", "webm")

        // The same narrow progressive-file syntax as Apple's manual Trailer action.
        private fun fileKey(raw: String): String? {
            if (raw.length > 2048 || !raw.startsWith("https://") || raw.any { it.code !in 33..126 } ||
                '@' in raw || '\\' in raw || '%' in raw.replace("%20", "") ||
                raw.contains(".m3u8", true) || raw.contains(".mpd", true)) return null
            val uri = runCatching { URI(raw) }.getOrNull() ?: return null
            val host = uri.host?.lowercase() ?: return null
            if (host.length > 253 || uri.rawUserInfo != null || uri.rawQuery != null || uri.rawFragment != null ||
                uri.rawAuthority.lowercase() !in listOf(host, "$host:443") ||
                uri.path.substringAfterLast('.', "").lowercase() !in formats ||
                uri.path.split('/').any { it == "." || it == ".." }) return null
            val labels = host.split('.')
            val suffix = labels.last()
            if (labels.size < 2 || labels.any { !label.matches(it) } || suffix.length < 2 ||
                suffix.any { it !in 'a'..'z' } || suffix in nonPublic) return null
            return host + uri.path
        }

        fun from(meta: JSONObject, type: MediaType, archives: Set<String>, youtube: String? = null): DirectTrailer? {
            val owner = PlaybackOwnerEpoch.capture() ?: return null
            val id = (meta.opt("id") as? String)?.takeIf { it.isNotBlank() } ?: return null
            if (meta.opt("type") != type.id || (type != MediaType.MOVIE && type != MediaType.SERIES)) return null
            val blocked = mutableSetOf<String>()
            val candidates = mutableListOf<File>()
            for (field in listOf("trailerStreams", "links")) {
                val rows = meta.optJSONArray(field) ?: continue
                for (i in 0 until rows.length()) {
                    val row = rows.optJSONObject(i) ?: continue
                    if (field == "links" && !"Trailer".equals(row.opt("category") as? String, true)) continue
                    val url = row.opt("url") as? String ?: continue
                    val key = fileKey(url) ?: continue
                    val hints = row.optJSONObject("behaviorHints")
                    // A second copy cannot strip a provider requirement from the same file.
                    if (row.has("behaviorHints") && hints == null || archives.any(row::has) ||
                        restricted.any { row.has(it) || hints?.has(it) == true }) {
                        blocked.add(key)
                        continue
                    }
                    val language = (row.opt("language") as? String ?: row.opt("lang") as? String)
                        ?.let(::languageCode)
                    candidates.add(File(url, key, language))
                }
            }
            val files = candidates.filterNot { it.key in blocked }
            return if (files.isEmpty()) null else DirectTrailer(owner, id, type, youtube, files)
        }
    }
}
