package com.vortx.android.engine

import java.util.concurrent.CancellationException
import org.json.JSONObject

/** Isolated, stateless queries. Callers keep the authority to act on a result. */
internal object SourcePolicy {
    private const val LIMIT = 256 * 1024

    fun resolve(request: JSONObject): OHJson.Obj? = try {
        val text = request.toString()
        require(text.length <= LIMIT && text.toByteArray().size <= LIMIT)
        val reply = VortxNativeRuntime.create(VortxJniBindings, "policy", "Policy").use { it.resolve(text) }
        require(reply.length <= LIMIT)
        val bytes = reply.toByteArray()
        require(bytes.size <= LIMIT)
        OHJson.Obj(bytes).takeIf { it["error"] == null && it.text("kind") != "error" }
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (_: Exception) {
        null
    } catch (_: LinkageError) {
        null
    }

    fun resolve(action: String, input: JSONObject): OHJson.Obj? {
        val request = JSONObject().put("kind", "source_policy").put("version", 1)
            .put("action", action).put("input", input)
        val reply = resolve(request) ?: return null
        return reply.takeIf {
            it.keys == setOf("kind", "version", "action", "result") && it.text("kind") == "source_policy" &&
                it.raw("version").contentEquals(OHJson.literal("1")) &&
                runCatching { it.text("action") }.getOrNull() == action
        }
    }
}
