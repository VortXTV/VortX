package com.vortx.android.engine

import com.vortx.android.model.StreamSource
import java.text.Normalizer
import kotlin.coroutines.AbstractCoroutineContextElement
import kotlin.coroutines.CoroutineContext
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeoutOrNull

/** Positional entries from one admitted /create response. Never retain the path or infer a largest file. */
internal class MovieTorrentFile private constructor(
    val index: Int,
    val name: String,
    val bytes: Long,
    val quality: String,
    private val needsChoice: Boolean,
) {
    override fun toString(): String = "MovieTorrentFile(<redacted>)"

    /** A sibling cannot inherit a different file's hash or track claims. */
    fun playbackMetadata(source: StreamSource) = source.copy(
        title = name, description = null, quality = quality, filename = name, videoHash = null, videoSize = bytes,
    )

    companion object {
        private val media = Regex("""(?i)\.(?:mp4|m4v|mkv|avi|mov|webm|mpg|mpeg|m2ts|ts|wmv|ogv)$""")
        private val extra = Regex("""(?i)(?:^|[^\p{L}\p{N}])(?:samples?|trailers?|previews?|featurettes?|extras?|bonus)\d*(?![\p{L}\p{N}])""")
        private val episode = Regex("""(?i)(?:^|[^a-z0-9])(?:s(?:eason)?[ ._/-]*\d{1,3}[ ._/-]*e(?:p(?:isode)?)?[ ._/-]*\d{1,4}|\d{1,2}x\d{1,3})(?!\d)""")
        private val unsafe = Regex("""[\\\p{Cc}\u202a-\u202e\u2066-\u2069]|(?:^|/)[A-Za-z]:""")
        private val height = Regex("""(?:^|[^a-z0-9])(4k|uhd|(?:\d{3,5}[x×])?(?:2160|1440|1080|720|576|540|480|360|240)[pi]?)(?![a-z0-9]|\s*(?:kb|mb|gb|tb|seeders?)\b)""")
        // A count such as 2x4K indicates a presentation, not episode 2x04.
        private val presentationCount = Regex("""(?:^|[^a-z0-9])\d{1,2}[x×](?=(?:[23]d|4k|(?:2160|1440|1080|720|576|540|480|360|240)[pi])(?![a-z0-9]))""")
        private fun tags(text: String) = Normalizer.normalize(text, Normalizer.Form.NFKC).lowercase().replace(presentationCount, " ")
        private fun heights(text: String): Set<String> = height.findAll(text).map { match ->
            when (val value = match.groupValues[1]) {
                "4k", "uhd" -> "2160"
                else -> value.substringAfter('x').substringAfter('×').trimEnd('p', 'i')
            }
        }.toSet()

        fun checked(bytes: ByteArray, hash: String, source: StreamSource, magnet: Boolean = false): List<MovieTorrentFile> = try {
            require(bytes.size in 1..1024 * 1024 && Regex("[a-f0-9]{40}").matches(hash))
            val root = OHJson.Obj(bytes)
            require(root.text("infoHash").equals(hash, ignoreCase = true))
            val rows = OHJson.array(root.raw("files"))
            require(rows.size <= 4096)
            val declared = source.filename?.takeIf { it.isNotEmpty() }
            val hints = heights(tags(listOfNotNull(declared, source.title, source.description, source.quality).joinToString("\n")))
            buildList {
                rows.forEachIndexed { index, raw ->
                    val file = OHJson.Obj(raw)
                    for (key in listOf("index", "fileIdx")) file[key]?.let { require(OHJson.integer(it) == index.toLong()) }
                    val length = OHJson.integer(file.raw("length"))
                    file["offset"]?.let { require(OHJson.integer(it) <= Long.MAX_VALUE - length) }
                    val name = file.text("name")
                    val path = file["path"]?.let(OHJson::text) ?: name
                    require(path.length <= 4096 && !unsafe.containsMatchIn(path) && path.substringAfterLast('/') == name &&
                        path.split('/').none { it.isBlank() || it == "." || it == ".." })
                    val normalized = tags(path)
                    if (length == 0L || !media.containsMatchIn(name) || extra.containsMatchIn(normalized) ||
                        (!magnet && episode.containsMatchIn(normalized))) return@forEachIndexed
                    require(size < 64)
                    val actual = heights(normalized)
                    val different = declared != null && declared.replace('\\', '/') != path && declared != name
                    add(MovieTorrentFile(index, name, length, actual.joinToString(" / ") { "${it}p" },
                        different || (hints + actual).size > 1))
                }
            }
        } catch (_: Exception) { emptyList() }

        fun automatic(files: List<MovieTorrentFile>) = files.singleOrNull()?.takeUnless { it.needsChoice }
    }
}

/** Only a mounted movie or magnet Play may present a choice. No process-wide or saved file grant. */
internal class MovieFileChooser(val magnet: Boolean = false) : AbstractCoroutineContextElement(Key) {
    companion object Key : CoroutineContext.Key<MovieFileChooser>
    class Prompt(val files: List<MovieTorrentFile>) {
        internal val result = CompletableDeferred<MovieTorrentFile?>()
    }
    private val pending = MutableStateFlow<Prompt?>(null)
    val shown = pending.asStateFlow()

    fun answer(prompt: Prompt, file: MovieTorrentFile?) {
        if (file != null && prompt.files.none { it === file }) return
        if (pending.compareAndSet(prompt, null)) prompt.result.complete(file)
    }

    suspend fun choose(files: List<MovieTorrentFile>, retained: () -> Boolean): MovieTorrentFile {
        currentCoroutineContext().ensureActive()
        if (!retained()) throw CancellationException("Movie selection expired")
        check(files.isNotEmpty()) { "No verified movie file. Choose another source." }
        MovieTorrentFile.automatic(files)?.let { return it }
        val prompt = Prompt(files)
        check(pending.compareAndSet(null, prompt)) { "Finish choosing the current movie file first." }
        try {
            while (!prompt.result.isCompleted) {
                withTimeoutOrNull(300L) { prompt.result.join() }
                if (!retained()) throw CancellationException("Movie selection expired")
            }
            return checkNotNull(prompt.result.await()) { "No movie file selected. Select the source to retry." }
        } finally {
            pending.compareAndSet(prompt, null)
        }
    }
}

/** Embedded listener generation and drain lock, never an add-on URL or a reusable stats receipt. */
internal class LocalMovieServer(
    val origin: String,
    private val lifecycle: Mutex,
    val retained: () -> Boolean,
    val admitted: () -> Boolean = retained,
) {
    init {
        val port = origin.removePrefix("http://127.0.0.1:").toIntOrNull()
        require(port != null && port in 1..65535 && origin == "http://127.0.0.1:$port")
    }

    suspend fun <T> read(operation: suspend () -> T): T = lifecycle.withLock {
        if (!retained() || !admitted()) throw CancellationException("Movie listener changed")
        val response = operation()
        if (!admitted() || !retained()) throw CancellationException("Movie listener changed")
        response
    }
}

/** One consumed Play, one manifest and an exact answer. Never carry the resolver Job into playback. */
internal suspend fun resolveMovieFile(
    source: StreamSource, hash: String, chooser: MovieFileChooser,
    retained: () -> Boolean, admitted: () -> Boolean, manifest: suspend () -> ByteArray,
): MovieTorrentFile {
    suspend fun checkCurrent() {
        currentCoroutineContext().ensureActive()
        check(retained() && admitted() && retained()) { "Movie selection changed. Choose the source again." }
    }
    checkCurrent()
    val files = MovieTorrentFile.checked(manifest(), hash, source, chooser.magnet)
    checkCurrent()
    val chosen = chooser.choose(files) { retained() && admitted() && retained() }
    checkCurrent()
    return chosen
}
