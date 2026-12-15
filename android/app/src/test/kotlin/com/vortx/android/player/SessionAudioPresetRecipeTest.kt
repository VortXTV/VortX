package com.vortx.android.player

import java.io.File
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Pins Android's copies of the session audio presets to the shared recipe table
 * (scripts/tests/fixtures/audio-recipes-v1.json): the Kotlin enum and its JNI numbers, the graphs the mpv seam
 * runs, and the menu labels. Kotlin never carries graph text; it sends the number and the seam owns the graph.
 */
class SessionAudioPresetRecipeTest {
    private val recipes = JSONObject(sharedFixture("audio-recipes-v1.json").readText())
    private val presets = recipes.getJSONArray("presets").let { list -> List(list.length()) { list.getJSONObject(it) } }
    private val filterLabel = recipes.getString("filterLabel")

    private fun graph(id: String): String = presets.single { it.getString("id") == id }.getString("graph")
    private fun commandArgument(id: String) = "@$filterLabel:${recipes.getString("filterName")}=[${graph(id)}]"

    @Test fun `kotlin presets follow the table in menu order with the same jni numbers`() {
        assertEquals("vortx.audio-recipes", recipes.getString("schema"))
        assertEquals(1, recipes.getInt("version"))
        assertEquals(presets.map { it.getString("id") }, SessionAudioPreset.entries.map { it.name.lowercase() })
        presets.zip(SessionAudioPreset.entries).forEach { (recipe, preset) ->
            assertEquals(recipe.getString("id"), recipe.getInt("native"), preset.nativeValue)
            assertEquals(preset, SessionAudioPreset.fromNative(recipe.getInt("native")))
        }
        assertNull("a number outside the table is no preset", SessionAudioPreset.fromNative(presets.size))
        assertTrue("Normal never adds a filter", presets.first().isNull("graph"))
    }

    @Test fun `the mpv seam runs exactly the table's graphs under the table's label`() {
        val seam = androidSource("mpv-seam/src/main/cpp/audio_preset.cpp")
        val strings = cStrings(seam)
        assertEquals(filterLabel, strings["LABEL"])
        assertEquals("@$filterLabel", strings["COMMAND_LABEL"])
        assertEquals(graph("dialogue"), strings["DIALOGUE_GRAPH"])
        assertEquals(graph("night"), strings["NIGHT_GRAPH"])
        assertEquals(commandArgument("dialogue"), strings["DIALOGUE_FILTER"])
        assertEquals(commandArgument("night"), strings["NIGHT_FILTER"])
        val numbers = Regex("""enum Preset : int \{([^}]*)}""").find(seam)?.groupValues?.get(1)
            ?.let { body -> Regex("""(\w+) = (\d+)""").findAll(body).associate { it.groupValues[1].lowercase() to it.groupValues[2].toInt() } }
        assertEquals(presets.associate { it.getString("id") to it.getInt("native") }, numbers)
    }

    @Test fun `no graph touches volume, channel mixing or delay`() {
        val forbidden = recipes.getJSONArray("forbiddenGraphFilters").let { list -> List(list.length()) { list.getString(it) } }
        presets.filterNot { it.isNull("graph") }.forEach { recipe ->
            val names = recipe.getString("graph").split(',').map { it.substringBefore('=') }
            assertTrue("${recipe.getString("id")} uses $names", names.none { it in forbidden })
        }
    }

    @Test fun `menu labels and the Media3 note use the table's names`() {
        val strings = Regex("""<string name="([\w.]+)">([^<]*)</string>""")
            .findAll(androidSource("app/src/main/res/values/strings.xml"))
            .associate { it.groupValues[1] to it.groupValues[2] }
        presets.forEach { recipe ->
            assertEquals(recipe.getString("label"), strings["player_audio_preset_${recipe.getString("id")}"])
        }
        val media3 = recipes.getJSONObject("players").getJSONObject("android").getString("media3")
        assertTrue(strings.getValue("player_audio_preset_media3_unavailable").contains("the $media3 player"))
    }

    /** C++ string constants with adjacent literals joined, as the compiler joins them. */
    private fun cStrings(source: String): Map<String, String> =
        Regex("""constexpr char (\w+)\[] =\s*((?:"[^"\\]*"\s*)+);""").findAll(source).associate { match ->
            match.groupValues[1] to Regex(""""([^"\\]*)"""").findAll(match.groupValues[2]).joinToString("") { it.groupValues[1] }
        }

    private fun androidSource(path: String): String = listOf(File(path), File("../$path"), File("android/$path"))
        .firstOrNull { it.isFile }?.readText() ?: error("Required Android source is missing: $path")

    private companion object {
        fun sharedFixture(name: String): File {
            val start = File(requireNotNull(System.getProperty("user.dir"))).absoluteFile
            return generateSequence(start) { it.parentFile }
                .map { File(it, "scripts/tests/fixtures/$name") }
                .firstOrNull(File::isFile) ?: error("Shared audio recipe table $name is unavailable")
        }
    }
}
