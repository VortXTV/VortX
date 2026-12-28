package com.vortx.android.engine

import com.vortx.android.sources.SourcePinOrigin
import java.security.MessageDigest
import org.json.JSONObject

/** Preparing the installed source list does not need provider data. Retain only installation
 * digests, ordinals and the ordinary pin provenance. URLs and manifests come from Detail's
 * newly admitted registry. Never cache a source, credential, filter result or playback choice. */
internal class MovieInstallationPlan private constructor(
    private val stamp: ByteArray,
    private val order: List<Pair<Int, String>>,
    private val origins: List<SourcePinOrigin?>,
) {
    class Projection(val addons: List<VortxResourceAddon>, val pins: Map<String, SourcePinOrigin>)

    fun restore(read: VortxNativeRead, descriptors: List<JSONObject>): Projection? {
        if (descriptors.size != origins.size || !stamp.contentEquals(signature(read, descriptors))) return null
        val addons = order.map { (index, id) ->
            val row = descriptors[index]
            VortxResourceAddon(id, row.getString("transportUrl"), row.getJSONObject("manifest").toString())
        }
        val pins = buildMap {
            origins.forEachIndexed { index, origin ->
                if (origin != null) put(descriptors[index].getString("transportUrl"), origin)
            }
        }
        return Projection(addons, pins)
    }

    companion object {
        private fun signature(read: VortxNativeRead, rows: List<JSONObject>): ByteArray {
            val digest = MessageDigest.getInstance("SHA-256")
            fun count(n: Int) {
                digest.update((n ushr 24).toByte())
                digest.update((n ushr 16).toByte())
                digest.update((n ushr 8).toByte())
                digest.update(n.toByte())
            }
            fun field(value: String) {
                val bytes = value.encodeToByteArray(throwOnInvalidSequence = true)
                count(bytes.size)
                digest.update(bytes)
            }
            field(read.owner.profileID)
            val disabled = NativeAddonPreferences.disabled(read)
            val ranked = NativeAddonPreferences.order(read)
            count(disabled.size)
            disabled.forEach(::field)
            count(ranked?.size ?: -1)
            ranked?.forEach(::field)
            for (row in rows) {
                field(row.getString("transportUrl"))
                field(row.getJSONObject("manifest").opt("name") as? String ?: "")
            }
            return digest.digest()
        }

        fun prepare(read: VortxNativeRead, descriptors: List<JSONObject>, enabled: List<VortxResourceAddon>): MovieInstallationPlan? {
            val viewer = read.owner.profileID
            if (descriptors.size !in 1..48 || viewer.length !in 1..128 || enabled.isEmpty()) return null
            val positions = mutableMapOf<String, Int>()
            for ((index, descriptor) in descriptors.withIndex()) {
                val url = descriptor.getString("transportUrl")
                val name = descriptor.getJSONObject("manifest").opt("name") as? String
                if (url.length > 4_096 || positions.put(url, index) != null ||
                    name != null && (name.length > 128 || name.any { it in "/@?=&:" })) return null
            }
            val order = enabled.map { (positions[it.transportUrl] ?: return null) to it.id }
            val origins = SourcePinOrigin.installed(viewer, descriptors)
            return MovieInstallationPlan(signature(read, descriptors), order,
                descriptors.map { origins[it.getString("transportUrl")] })
        }
    }
}
