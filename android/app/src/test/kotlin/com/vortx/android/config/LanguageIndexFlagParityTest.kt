package com.vortx.android.config

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The language index flags read the same remote keys with the same baked defaults on Android as on Apple, so one
 * remote switch pauses the read, or only the contribution, on every device. Reads Apple's own sources
 * (`app/SourcesShared/RemoteConfig.swift`, `LanguageIndexClient.swift`) rather than a copy of them.
 */
class LanguageIndexFlagParityTest {
    @Test fun `feature names match Apple`() {
        val config = appleSource("RemoteConfig.swift")
        assertEquals("languageIndex", RemoteConfigDefaults.FEATURE_LANGUAGE_INDEX_KEY)
        assertEquals("languageIndexContribute", RemoteConfigDefaults.FEATURE_LANGUAGE_INDEX_CONTRIBUTE_KEY)
        assertTrue(config.contains("let ${RemoteConfigDefaults.FEATURE_LANGUAGE_INDEX_KEY}: Bool?"))
        assertTrue(config.contains("let ${RemoteConfigDefaults.FEATURE_LANGUAGE_INDEX_CONTRIBUTE_KEY}: Bool?"))
        assertTrue(config.contains("put(\"languageIndex\", f.languageIndex)"))
        assertTrue(config.contains("put(\"languageIndexContribute\", f.languageIndexContribute)"))
    }

    @Test fun `baked defaults match Apple`() {
        val config = appleSource("RemoteConfig.swift")
        val client = appleSource("LanguageIndexClient.swift")
        assertTrue(config.contains("static let featureLanguageIndex = ${RemoteConfigDefaults.FEATURE_LANGUAGE_INDEX}"))
        assertTrue(
            client.contains(
                "isFeatureOn(\"languageIndex\", default: RemoteConfigDefaults.featureLanguageIndex)",
            ),
        )
        assertTrue(
            client.contains(
                "isFeatureOn(\"languageIndexContribute\", default: ${RemoteConfigDefaults.FEATURE_LANGUAGE_INDEX_CONTRIBUTE})",
            ),
        )
        assertTrue(config.contains("static let langIndexMinSeen = ${RemoteConfigDefaults.LANG_INDEX_MIN_SEEN} "))
        assertTrue(config.contains("clamp(data.langIndex?.minSeen, RemoteConfigDefaults.langIndexMinSeen, 1, 50)"))
        assertTrue(
            androidSource().contains(
                "clampInt(optInt(root.optJSONObject(\"langIndex\"), \"minSeen\"), RemoteConfigDefaults.LANG_INDEX_MIN_SEEN, 1, 50)",
            ),
        )
        assertTrue(config.contains("static let endpointSubtitles = \"${RemoteConfigDefaults.ENDPOINT_SUBTITLES}\""))
    }

    private fun appleSource(name: String): String {
        val start = File(requireNotNull(System.getProperty("user.dir"))).absoluteFile
        return generateSequence(start) { it.parentFile }
            .map { File(it, "app/SourcesShared/$name") }
            .firstOrNull(File::isFile)?.readText()
            ?: error("Apple source $name is unavailable from $start")
    }

    private fun androidSource(): String = listOf(
        File("src/main/kotlin/com/vortx/android/config/RemoteConfig.kt"),
        File("app/src/main/kotlin/com/vortx/android/config/RemoteConfig.kt"),
        File("android/app/src/main/kotlin/com/vortx/android/config/RemoteConfig.kt"),
    ).firstOrNull(File::isFile)?.readText() ?: error("RemoteConfig.kt is unavailable")
}
