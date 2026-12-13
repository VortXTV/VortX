package com.vortx.android.player

import android.view.KeyEvent
import android.view.MotionEvent
import com.vortx.android.backup.SettingsBackup
import java.io.File
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The Android twin of the game controller action table, replayed against the shared fixture
 * scripts/fixtures/controller-actions-v1.json (the Apple runner scripts/test-controller-actions.sh and the web
 * gamepad.test.mjs replay the same file).
 */
class ControllerActionTableTest {
    private val fixture = JSONObject(fixtureFile().readText())

    @Test
    fun `the setting, buttons, actions and contexts are the shared ones`() {
        val setting = fixture.getJSONObject("setting")
        assertEquals(setting.getString("key"), ControllerActionTable.SETTING_KEY)
        assertEquals(setting.getBoolean("default"), ControllerActionTable.SETTING_DEFAULT)
        assertEquals(fixture.getJSONArray("buttons").strings(), ControllerButton.entries.map { it.id })
        assertEquals(fixture.getJSONObject("actions").keyNames(), ControllerAction.entries.map { it.id }.toSet())
        val contexts = fixture.getJSONObject("contexts")
        assertEquals(contexts.keyNames(), ControllerContext.entries.map { it.id }.toSet())
        for (context in ControllerContext.entries) {
            val map = contexts.getJSONObject(context.id)
            for (button in ControllerButton.entries) {
                assertEquals(
                    "${context.id}: ${button.id}",
                    map.optString(button.id).ifEmpty { null },
                    ControllerActionTable.action(button, context)?.id,
                )
            }
        }
        for (id in ControllerButton.entries.map { it.id }) assertEquals(id, ControllerButton.fromId(id)?.id)
        assertNull(ControllerButton.fromId("home"))
    }

    @Test
    fun `the switch stays on this device and never rides the account settings`() {
        val setting = fixture.getJSONObject("setting")
        assertEquals("device", setting.getString("scope"))
        val key = ControllerActionTable.SETTING_KEY
        assertTrue("$key is listed as device-local", key in SettingsBackup.DEVICE_LOCAL_KEYS)
        assertFalse("$key never syncs", SettingsBackup.isSyncable(key))
        assertFalse("$key is not a synced setting type", SettingsBackup.SYNCABLE_SETTING_TYPES.containsKey(key))
    }

    @Test
    fun `the gamepad key codes and trigger axes are the shared bindings`() {
        val android = fixture.getJSONObject("bindings").getJSONObject("android")
        val keys = android.getJSONObject("keys")
        val bound = mutableMapOf<Int, ControllerButton>()
        for (name in keys.keyNames()) {
            val code = requireNotNull(KEY_CODES[name]) { "the fixture names $name; add it to KEY_CODES" }
            val button = button(keys.getString(name))
            bound[code] = button
            assertEquals(name, button, playerGamepadButton(code, fromGamepad = true))
            assertNull("$name from a keyboard is not the controller map's", playerGamepadButton(code, fromGamepad = false))
        }
        for (code in 0..MAX_KEY_CODE) {
            assertEquals("key code $code", bound[code], playerGamepadButton(code, fromGamepad = true))
        }
        val owned = fixture.getJSONObject("systemOwned").getJSONArray("android").strings().toSet()
        for (button in ControllerButton.entries) {
            assertEquals(
                "${button.id} is either Android's own or bound to a key",
                button.id !in owned,
                button in bound.values,
            )
        }

        val triggers = android.getJSONObject("triggerAxes")
        val axes = mutableMapOf<Int, ControllerButton>()
        for (name in triggers.keyNames()) {
            val axis = requireNotNull(AXES[name]) { "the fixture names $name; add it to AXES" }
            axes[axis] = button(triggers.getString(name))
            assertEquals(name, axes[axis], playerGamepadTriggerAxis(axis))
        }
        for (axis in 0..MAX_AXIS) assertEquals("axis $axis", axes[axis], playerGamepadTriggerAxis(axis))
        assertEquals(setOf(ControllerButton.L2, ControllerButton.R2), axes.values.toSet())
    }

    @Test
    fun `each platform keeps the inputs it already handles`() {
        val owned = fixture.getJSONObject("systemOwned")
        for (platform in ControllerPlatform.entries) {
            val names = owned.getJSONArray(platform.id).strings().toSet()
            for (button in ControllerButton.entries) {
                assertEquals("${platform.id} ${button.id}", button.id in names, ControllerActionTable.systemOwns(button, platform))
            }
            assertEquals("${platform.id} stick", "stick" in names, ControllerActionTable.systemOwnsStick(platform))
        }
    }

    @Test
    fun `held triggers seek further the longer they are held`() {
        val seek = fixture.getJSONObject("seekAcceleration")
        assertEquals(seek.getLong("delayMs"), ControllerSeekAcceleration.schedule.delayMs)
        assertEquals(seek.getLong("intervalMs"), ControllerSeekAcceleration.schedule.intervalMs)
        assertEquals(
            seek.getJSONArray("tiers").objects().map { ControllerSeekAcceleration.Tier(it.getLong("heldMs"), it.getInt("multiplier")) },
            ControllerSeekAcceleration.tiers,
        )
        for (vector in seek.getJSONArray("multipliers").objects()) {
            assertEquals(vector.toString(), vector.getInt("multiplier"), ControllerSeekAcceleration.multiplier(vector.getLong("heldMs")))
        }
        for (vector in seek.getJSONArray("emissions").objects()) {
            assertEquals(
                vector.toString(),
                vector.getJSONArray("multipliers").ints(),
                ControllerSeekAcceleration.emissions(vector.getLong("afterMs"), vector.getLong("throughMs")),
            )
        }
        for (vector in seek.getJSONArray("seconds").objects()) {
            assertEquals(
                vector.toString(),
                vector.getDouble("seconds"),
                ControllerSeekAcceleration.seconds(vector.getDouble("stepSeconds"), vector.getLong("heldMs")),
                0.0,
            )
        }
        assertEquals(0.0, ControllerSeekAcceleration.seconds(Double.NaN, 0), 0.0)
        assertEquals(0.0, ControllerSeekAcceleration.seconds(-10.0, 0), 0.0)
        val repeat = fixture.getJSONObject("navigationRepeat")
        assertEquals(repeat.getLong("delayMs"), ControllerActionTable.navigationRepeat.delayMs)
        assertEquals(repeat.getLong("intervalMs"), ControllerActionTable.navigationRepeat.intervalMs)
    }

    @Test
    fun `analogue triggers press and release with a gap between the points`() {
        val gates = fixture.getJSONObject("analogGates")
        val trigger = gates.getJSONObject("trigger")
        val stick = gates.getJSONObject("stick")
        assertEquals(trigger.getDouble("pressAt"), ControllerAnalogGate.TRIGGER_PRESS_AT, 0.0)
        assertEquals(trigger.getDouble("releaseAt"), ControllerAnalogGate.TRIGGER_RELEASE_AT, 0.0)
        assertEquals(stick.getDouble("pressAt"), ControllerAnalogGate.STICK_PRESS_AT, 0.0)
        assertEquals(stick.getDouble("releaseAt"), ControllerAnalogGate.STICK_RELEASE_AT, 0.0)
        for (vector in gates.getJSONArray("triggerVectors").objects()) {
            val gate = ControllerAnalogGate.trigger()
            val edges = vector.getJSONArray("values").doubles().map { value ->
                when (gate.update(value)) {
                    ControllerAnalogGate.Edge.PRESS -> "press"
                    ControllerAnalogGate.Edge.RELEASE -> "release"
                    null -> ""
                }
            }
            assertEquals(vector.getString("name"), vector.getJSONArray("edges").strings(), edges)
        }
        val gate = ControllerAnalogGate.trigger()
        assertNull(gate.update(Double.NaN))
        assertFalse(gate.isPressed)
    }

    @Test
    fun `shoulders move by chapter, then by episode`() {
        val shoulders = fixture.getJSONObject("shoulders")
        assertEquals(shoulders.getDouble("restartAfterSeconds"), ControllerShoulder.RESTART_AFTER_SECONDS, 0.0)
        assertEquals(shoulders.getDouble("landingSlackSeconds"), ControllerShoulder.LANDING_SLACK_SECONDS, 0.0)
        for (vector in shoulders.getJSONArray("vectors").objects()) {
            val result = vector.getJSONObject("result")
            val expected = when (result.getString("kind")) {
                "chapter" -> ControllerShoulderTarget.Chapter(result.getDouble("seconds"))
                "episode" -> ControllerShoulderTarget.Episode
                else -> ControllerShoulderTarget.None
            }
            val actual = ControllerShoulder.resolve(
                direction = if (vector.getString("direction") == "next") ControllerShoulder.Direction.NEXT else ControllerShoulder.Direction.PREVIOUS,
                position = vector.getDouble("position"),
                chapters = vector.getJSONArray("chapters").doubles(),
                hasPreviousEpisode = vector.getBoolean("hasPreviousEpisode"),
                hasNextEpisode = vector.getBoolean("hasNextEpisode"),
                isLive = vector.getBoolean("live"),
            )
            assertEquals(vector.getString("name"), expected, actual)
        }
        assertEquals(
            ControllerShoulderTarget.Chapter(60.0),
            ControllerShoulder.resolve(
                ControllerShoulder.Direction.NEXT, 10.0, listOf(Double.NaN, 0.0, 60.0, Double.POSITIVE_INFINITY, -5.0),
                hasPreviousEpisode = false, hasNextEpisode = false, isLive = false,
            ),
        )
    }

    @Test
    fun `the shared input sequences give the same actions`() {
        for (sequence in fixture.getJSONObject("sequences").getJSONArray("cases").objects()) {
            val platform = ControllerPlatform.entries.single { it.id == sequence.getString("platform") }
            val context = ControllerContext.entries.single { it.id == sequence.getString("context") }
            val state = ControllerInputState(platform, context)
            val events = mutableListOf<ControllerInputEvent>()
            for (step in sequence.getJSONArray("steps").objects()) {
                val at = step.getLong("at")
                events += when {
                    step.has("press") -> state.press(button(step.getString("press")), at)
                    step.has("release") -> state.release(button(step.getString("release")), at)
                    step.has("analog") -> state.analog(button(step.getString("analog")), step.getDouble("value"), at)
                    step.has("stick") -> state.stick(step.getJSONArray("stick").getDouble(0), step.getJSONArray("stick").getDouble(1), at)
                    step.optBoolean("tick") -> state.tick(at)
                    else -> error("unknown step $step")
                }
            }
            val expected = sequence.getJSONArray("events").objects().map {
                ControllerInputEvent(
                    atMs = it.getLong("at"),
                    action = ControllerAction.entries.single { action -> action.id == it.getString("action") },
                    button = button(it.getString("button")),
                    multiplier = it.getInt("multiplier"),
                    isRepeat = it.getBoolean("repeat"),
                )
            }
            assertEquals(sequence.getString("name"), expected, events)
        }
    }

    @Test
    fun `the next repeat is scheduled from the soonest held button`() {
        val state = ControllerInputState(ControllerPlatform.WEB, ControllerContext.PLAYER)
        assertNull(state.nextRepeatMs)
        state.analog(ControllerButton.R2, 1.0, 0)
        assertEquals(400L, state.nextRepeatMs)
        state.tick(400)
        assertEquals(800L, state.nextRepeatMs)
        state.press(ControllerButton.DOWN, 500)
        assertEquals(800L, state.nextRepeatMs)
        state.tick(950)
        assertEquals(1050L, state.nextRepeatMs)
        state.setContext(ControllerContext.BROWSE)
        assertNull(state.nextRepeatMs)
        assertTrue(state.tick(5000).isEmpty())
        assertTrue("a trigger still held from the last screen does not start seeking", state.analog(ControllerButton.R2, 1.0, 5100).isEmpty())
    }

    @Test
    fun `glyphs follow the connected pad`() {
        val glyphs = fixture.getJSONObject("glyphs")
        val families = glyphs.getJSONObject("families")
        val directions = glyphs.getJSONObject("directions")
        assertEquals(families.keyNames(), ControllerGlyphFamily.entries.map { it.id }.toSet())
        for (family in ControllerGlyphFamily.entries) {
            val table = families.getJSONObject(family.id)
            for (button in ControllerButton.entries) {
                val entry = if (table.has(button.id)) table.getJSONObject(button.id) else directions.getJSONObject(button.id)
                assertEquals(
                    "${family.id} ${button.id}",
                    ControllerGlyph(entry.getString("label"), entry.getString("spoken")),
                    ControllerGlyphs.glyph(button, family),
                )
            }
        }
        for (device in glyphs.getJSONArray("usbDevices").objects()) {
            assertEquals(
                device.toString(),
                device.getString("family"),
                ControllerGlyphFamily.forUsbDevice(device.getInt("vendorId"), device.getInt("productId")).id,
            )
        }
    }

    private fun button(id: String) = requireNotNull(ControllerButton.fromId(id)) { "unknown button $id" }

    private fun JSONObject.keyNames(): Set<String> = keys().asSequence().toSet()
    private fun JSONArray.objects(): List<JSONObject> = (0 until length()).map(::getJSONObject)
    private fun JSONArray.strings(): List<String> = (0 until length()).map(::getString)
    private fun JSONArray.ints(): List<Int> = (0 until length()).map(::getInt)
    private fun JSONArray.doubles(): List<Double> = (0 until length()).map(::getDouble)

    companion object {
        /**
         * The fixture's KeyEvent and MotionEvent names. A literal table because KeyEvent.keyCodeFromString is a stub
         * that answers 0 in unit tests. The constants are compile-time values, so these are the real codes.
         */
        private val KEY_CODES = mapOf(
            "KEYCODE_BUTTON_A" to KeyEvent.KEYCODE_BUTTON_A,
            "KEYCODE_BUTTON_B" to KeyEvent.KEYCODE_BUTTON_B,
            "KEYCODE_BUTTON_C" to KeyEvent.KEYCODE_BUTTON_C,
            "KEYCODE_BUTTON_X" to KeyEvent.KEYCODE_BUTTON_X,
            "KEYCODE_BUTTON_Y" to KeyEvent.KEYCODE_BUTTON_Y,
            "KEYCODE_BUTTON_Z" to KeyEvent.KEYCODE_BUTTON_Z,
            "KEYCODE_BUTTON_L1" to KeyEvent.KEYCODE_BUTTON_L1,
            "KEYCODE_BUTTON_R1" to KeyEvent.KEYCODE_BUTTON_R1,
            "KEYCODE_BUTTON_L2" to KeyEvent.KEYCODE_BUTTON_L2,
            "KEYCODE_BUTTON_R2" to KeyEvent.KEYCODE_BUTTON_R2,
            "KEYCODE_BUTTON_THUMBL" to KeyEvent.KEYCODE_BUTTON_THUMBL,
            "KEYCODE_BUTTON_THUMBR" to KeyEvent.KEYCODE_BUTTON_THUMBR,
            "KEYCODE_BUTTON_START" to KeyEvent.KEYCODE_BUTTON_START,
            "KEYCODE_BUTTON_SELECT" to KeyEvent.KEYCODE_BUTTON_SELECT,
            "KEYCODE_BUTTON_MODE" to KeyEvent.KEYCODE_BUTTON_MODE,
        )
        private val AXES = mapOf(
            "AXIS_LTRIGGER" to MotionEvent.AXIS_LTRIGGER,
            "AXIS_RTRIGGER" to MotionEvent.AXIS_RTRIGGER,
            "AXIS_BRAKE" to MotionEvent.AXIS_BRAKE,
            "AXIS_GAS" to MotionEvent.AXIS_GAS,
        )

        /** Past every key code and axis Android defines today, so a stray extra mapping is caught. */
        private const val MAX_KEY_CODE = 1024
        private const val MAX_AXIS = 63

        /** The shared fixture lives at the repository root; Gradle runs unit tests from the module directory. */
        fun fixtureFile(): File {
            val start = File(requireNotNull(System.getProperty("user.dir"))).absoluteFile
            return generateSequence(start) { it.parentFile }
                .map { File(it, "scripts/fixtures/controller-actions-v1.json") }
                .firstOrNull(File::isFile) ?: error("The shared controller fixture is unavailable")
        }
    }
}
