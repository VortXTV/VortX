package com.vortx.android.profile

import android.content.SharedPreferences
import com.vortx.android.engine.EngineState
import com.vortx.android.home.CatalogLayoutKey
import com.vortx.android.home.CatalogLayoutPolicy
import java.io.File
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The shared catalog key fixture (test-fixtures/catalog-key.json) is the single statement of how a Home
 * catalog is named on every platform. Apple reads the same file in app/Tests/CatalogKeyFixtureTests.swift.
 */
class CatalogKeyFixtureTest {
    private val fixture by lazy { JSONObject(fixtureFile().readText()) }

    @Test fun `fixture schema is version 1 with the shared separator`() {
        assertEquals(1, fixture.getInt("version"))
        assertEquals(CatalogLayoutKey.SEPARATOR, fixture.getString("separator"))
    }

    @Test fun `every key is built exactly as the fixture spells it`() {
        for (case in fixture.getJSONArray("keys").objects()) {
            assertEquals(case.getString("name"), case.getString("key"),
                CatalogLayoutKey.of(case.getString("base"), case.getString("type"), case.getString("id")))
        }
    }

    @Test fun `keys from different add-ons, types and letter case never collide`() {
        val keys = fixture.getJSONArray("keys").objects().map { it.getString("key") }
        assertEquals(keys.size, keys.toSet().size)
    }

    @Test fun `the engine board names its rows with the shared key`() {
        for (case in fixture.getJSONArray("keys").objects()) {
            val request = JSONObject().put("base", case.getString("base"))
                .put("path", JSONObject().put("resource", "catalog").put("type", case.getString("type")).put("id", case.getString("id")))
            val page = JSONObject().put("request", request).put("content", JSONObject().put("type", "Ready")
                .put("content", JSONArray().put(JSONObject().put("id", "tt0000001").put("type", "movie").put("name", "One"))))
            val board = JSONObject().put("catalogs", JSONArray().put(JSONArray().put(page)))
            val row = EngineState.parseCatalogs(board.toString()).single()
            assertEquals(case.getString("name"), case.getString("key"), row.id)
        }
    }

    @Test fun `the owning add-on is the longest base the separator follows`() {
        for (case in fixture.getJSONArray("owners").objects()) {
            val expected = if (case.isNull("owner")) null else case.getInt("owner")
            assertEquals(case.getString("name"), expected,
                CatalogLayoutKey.ownerIndex(case.getString("key"), case.getJSONArray("bases").strings()))
        }
    }

    @Test fun `Home applies hidden and order the way Apple's board does`() {
        for (case in fixture.getJSONArray("layouts").objects()) {
            assertEquals(case.getString("name"), case.getJSONArray("expected").strings(),
                CatalogLayoutPolicy.arrangeKeys(case.getJSONArray("rows").strings(),
                    case.getJSONArray("hidden").strings().toSet(), case.getJSONArray("order").strings()))
        }
    }

    @Test fun `group by add-on keeps each add-on together in add-on order`() {
        for (case in fixture.getJSONArray("groupByAddon").objects()) {
            assertEquals(case.getString("name"), case.getJSONArray("expected").strings(),
                CatalogLayoutPolicy.groupedByAddon(case.getJSONArray("keys").strings(), case.getJSONArray("bases").strings()))
        }
    }

    @Test fun `every fixture key survives the profile projection round trip`() {
        val keys = fixture.getJSONArray("keys").objects().map { it.getString("key") }
        val prefs = LayoutMemoryPreferences()
        val synced = ProfileDiscoveryPreferences(hiddenCatalogs = keys.sorted(), catalogOrder = keys.reversed())
        ProfileDiscoveryPreferencesStore.apply(synced, resetUnset = true, prefs = prefs)
        val captured = ProfileDiscoveryPreferencesStore.capture(prefs)
        assertEquals(keys.reversed(), captured.catalogOrder)
        assertEquals(keys.sorted(), captured.hiddenCatalogs)
    }

    @Test fun `an order saved by an earlier build in the comma form still reads`() {
        val prefs = LayoutMemoryPreferences()
        prefs.edit().putString(ProfileDiscoveryPreferencesStore.CATALOG_ORDER_KEY, "A|movie|1,B|series|2").apply()
        assertEquals(listOf("A|movie|1", "B|series|2"), ProfileDiscoveryPreferencesStore.catalogOrder(prefs))
        assertTrue(ProfileDiscoveryPreferencesStore.catalogOrder(LayoutMemoryPreferences()).isEmpty())
    }

    private fun JSONArray.objects(): List<JSONObject> = (0 until length()).map(::getJSONObject)
    private fun JSONArray.strings(): List<String> = (0 until length()).map(::getString)

    private fun fixtureFile(): File {
        val start = System.getProperty("user.dir") ?: "."
        var directory = File(start).canonicalFile
        repeat(6) {
            val candidate = File(directory, "test-fixtures/catalog-key.json")
            if (candidate.isFile) return candidate
            directory.parentFile?.let { directory = it }
        }
        error("test-fixtures/catalog-key.json was not found from $start")
    }
}

/** A plain in-memory SharedPreferences for JVM tests; it keeps every value type the projection writes. */
internal class LayoutMemoryPreferences(initial: Map<String, Any?> = emptyMap()) : SharedPreferences {
    private val values = initial.toMutableMap()
    private val listeners = mutableSetOf<SharedPreferences.OnSharedPreferenceChangeListener>()

    override fun getAll(): MutableMap<String, *> = values.toMutableMap()
    override fun getString(key: String, defValue: String?): String? = values[key] as? String ?: defValue
    @Suppress("UNCHECKED_CAST")
    override fun getStringSet(key: String, defValues: MutableSet<String>?): MutableSet<String>? =
        (values[key] as? Set<String>)?.toMutableSet() ?: defValues
    override fun getInt(key: String, defValue: Int): Int = values[key] as? Int ?: defValue
    override fun getLong(key: String, defValue: Long): Long = values[key] as? Long ?: defValue
    override fun getFloat(key: String, defValue: Float): Float = values[key] as? Float ?: defValue
    override fun getBoolean(key: String, defValue: Boolean): Boolean = values[key] as? Boolean ?: defValue
    override fun contains(key: String): Boolean = values.containsKey(key)
    override fun edit(): SharedPreferences.Editor = FixtureEditor()
    override fun registerOnSharedPreferenceChangeListener(listener: SharedPreferences.OnSharedPreferenceChangeListener) { listeners += listener }
    override fun unregisterOnSharedPreferenceChangeListener(listener: SharedPreferences.OnSharedPreferenceChangeListener) { listeners -= listener }

    private inner class FixtureEditor : SharedPreferences.Editor {
        private val writes = mutableMapOf<String, Any?>()
        private val removals = mutableSetOf<String>()
        private var clear = false
        override fun putString(key: String, value: String?) = apply { writes[key] = value }
        override fun putStringSet(key: String, values: MutableSet<String>?) = apply { writes[key] = values?.toSet() }
        override fun putInt(key: String, value: Int) = apply { writes[key] = value }
        override fun putLong(key: String, value: Long) = apply { writes[key] = value }
        override fun putFloat(key: String, value: Float) = apply { writes[key] = value }
        override fun putBoolean(key: String, value: Boolean) = apply { writes[key] = value }
        override fun remove(key: String) = apply { removals += key }
        override fun clear() = apply { clear = true }
        override fun commit(): Boolean { apply(); return true }
        override fun apply() {
            val changed = mutableSetOf<String>()
            if (clear) { changed += values.keys; values.clear() }
            removals.forEach { values.remove(it); changed += it }
            writes.forEach { (key, value) -> if (value == null) values.remove(key) else values[key] = value; changed += key }
            changed.forEach { key -> listeners.toList().forEach { it.onSharedPreferenceChanged(this@LayoutMemoryPreferences, key) } }
        }
    }
}
