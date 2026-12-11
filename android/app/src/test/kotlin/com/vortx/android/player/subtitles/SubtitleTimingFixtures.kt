package com.vortx.android.player.subtitles

import java.io.File
import org.json.JSONObject

/** Reads the shared subtitle timing fixtures that the Apple and web tests replay too. */
internal object SubtitleTimingFixtures {
    val vectors: JSONObject by lazy { JSONObject(file("subtitle-timing-vectors.json").readText()) }

    /** The shared fixtures live at the repository root; Gradle runs unit tests from the module directory. */
    fun file(name: String): File {
        val start = File(requireNotNull(System.getProperty("user.dir"))).absoluteFile
        return generateSequence(start) { it.parentFile }
            .map { File(it, "scripts/tests/fixtures/$name") }
            .firstOrNull(File::isFile) ?: error("Shared subtitle timing fixture $name is unavailable")
    }

    /** Android's compile-time JSONObject has no keySet; read the key iterator instead. */
    fun JSONObject.keyNames(): Set<String> = keys().asSequence().toSet()

    /** A JSON null or a missing key reads as null. */
    fun JSONObject.optional(key: String): Any? = opt(key).takeUnless { it == null || it == JSONObject.NULL }
}
