package com.vortx.android.ui.tv

import java.io.File
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.nio.file.StandardCopyOption.ATOMIC_MOVE
import java.nio.file.StandardCopyOption.REPLACE_EXISTING

internal enum class TvAppEdit { ADD, REMOVE, UP, DOWN }

/** Only explicit TV component names are saved. A stale editor cannot overwrite another visit. */
internal class TvAppPins(file: () -> File, val current: () -> Boolean) {
    private val path by lazy { file().toPath() }

    fun read(): List<String>? = try {
        when {
            !current() -> null
            Files.notExists(path, NOFOLLOW_LINKS) -> emptyList()
            !Files.isRegularFile(path, NOFOLLOW_LINKS) || Files.size(path) !in 1..MAX_BYTES -> null
            else -> Files.newInputStream(path, NOFOLLOW_LINKS).bufferedReader().use { it.readLines() }
                .takeIf { it.size <= LIMIT && it.distinct() == it && it.all(::valid) && current() }
        }
    } catch (_: Exception) { null }

    fun admits(id: String, available: (String) -> Boolean) =
        read()?.contains(id) == true && available(id) && current()

    fun edit(before: List<String>, id: String, action: TvAppEdit, available: (String) -> Boolean = { false }): Boolean {
        if (!current() || !valid(id)) return false
        val index = before.indexOf(id)
        val next = before.toMutableList()
        when (action) {
            TvAppEdit.ADD -> if (index >= 0 || before.size >= LIMIT || !available(id)) return false else next.add(id)
            TvAppEdit.REMOVE -> if (!next.remove(id)) return false
            else -> {
                val to = index + if (action == TvAppEdit.UP) -1 else 1
                if (index < 0 || to !in before.indices) return false
                next.add(to, next.removeAt(index))
            }
        }
        return try {
            synchronized(lock) {
                if (read() != before || !current()) return false
                if (next.isEmpty()) return Files.deleteIfExists(path)
                val pending = Files.createTempFile(path.parent, "tv-apps-", ".part")
                try {
                    Files.write(pending, next.joinToString("\n").toByteArray())
                    if (!current()) return false
                    Files.move(pending, path, ATOMIC_MOVE, REPLACE_EXISTING)
                    true
                } finally { Files.deleteIfExists(pending) }
            }
        } catch (_: Exception) { false }
    }

    companion object {
        const val LIMIT = 24
        private const val MAX_BYTES = LIMIT * 513L
        private val lock = Any()
        private val component = Regex("[a-zA-Z][a-zA-Z0-9_.]*/[a-zA-Z_$][a-zA-Z0-9_.$]*")
        fun offered(id: String, self: String, enabled: Boolean, exported: Boolean, suspended: Boolean, permission: String?) =
            enabled && exported && !suspended && permission.isNullOrEmpty() && valid(id) && !id.startsWith("$self/")

        private fun valid(id: String) = id.length <= 512 && component.matches(id)
    }
}

/** In-memory only, scoped to one profile visit. A missing app cannot take focus on a later refresh. */
internal class TvAppReturn {
    private var target: String? = null
    fun launched(id: String) { target = id }
    fun consume(visible: List<String>): String? {
        val selected = target
        target = null
        return selected?.takeIf(visible::contains)
    }
}
