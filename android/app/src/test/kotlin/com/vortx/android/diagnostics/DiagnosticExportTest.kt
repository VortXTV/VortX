package com.vortx.android.diagnostics

import java.io.File
import java.net.HttpURLConnection
import java.net.InetAddress
import java.net.URL
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class DiagnosticExportTest {
    @Test fun `export re-scrubs every line and keeps only distinct always-on lines`() {
        val probe = "2026-10-13 10:00:00.000 [usenet] route=saved outcome=failed\n" +
            "2026-10-13 10:00:01.000 [legacy] old build wrote tt0903747 raw\n"
        val always = "2026-10-13 10:00:00.000 [usenet] route=saved outcome=failed\n" +
            "2026-10-13 09:00:00.000 [app] launch version=0.5.2\n"
        val body = DiagnosticsLog.exportBody("HEADER", probe, always)
        assertTrue(body.startsWith("HEADER\n"))
        assertFalse(body.contains("0903747"))
        assertEquals(1, body.split("route=saved outcome=failed").size - 1)
        assertTrue(body.contains("[app] launch version=0.5.2"))
        assertTrue(body.contains("===== always-on application diagnostics ====="))
    }

    @Test fun `an empty probe log says how to capture one`() {
        val body = DiagnosticsLog.exportBody("H", "", "")
        assertTrue(body.contains("turn on Diagnostic logging"))
        assertTrue(body.contains("always-on diagnostics log is empty"))
    }

    @Test fun `recovery export uses mapped event codes without copying retained details`() {
        val always = "account-secret [native-profiles] restore result=failed stage=legacy_preparation detail=profile_secret\n" +
            "timestamp [native-account] restore result=failed stage=checkpoint_open\n" +
            "timestamp [native-account] restore result=failed stage=backup_read path=key\n" +
            "timestamp [playback] media=family-private-token\n"
        val recovery = DiagnosticsLog.accountRecoveryExportBody("device and build", always)
        assertEquals(
            "Account recovery diagnostics\ndevice and build\n" +
                "This limited report excludes detailed activity even when diagnostic logging is on.\n" +
                "Legacy profile restore failed during preparation\n" +
                "The local account checkpoint could not be opened\n",
            recovery,
        )
    }

    @Test fun `failed native sync stages map to constants without their exception class`() {
        val always = "t [native-account] sync result=failed stage=account_apply error=IllegalStateException\n" +
            "t [native-account] sync result=failed stage=sync_up error=IllegalArgumentException\n" +
            "t [native-account] sync result=failed stage=sync_down error=IllegalStateException\n" +
            "t [native-account] restore result=failed stage=backup_admission\n" +
            "t [native-account] restore result=failed stage=account_create\n" +
            "t [native-account] sync result=failed stage=unknown_stage error=IllegalStateException\n"
        val recovery = DiagnosticsLog.accountRecoveryExportBody("H", always)
        assertEquals(
            "Account recovery diagnostics\nH\n" +
                "This limited report excludes detailed activity even when diagnostic logging is on.\n" +
                "Synced account data could not be applied on this device\n" +
                "Account sync upload stopped on an error\n" +
                "Account sync download stopped on an error\n" +
                "The account backup could not be admitted on this device\n" +
                "A new account backup could not be created\n",
            recovery,
        )
        assertFalse(recovery.contains("Exception") || recovery.contains("MetadataRequired"))
    }

    @Test fun `recovery distinguishes account limits without exposing retained details`() {
        val event = "private timestamp [native-account] sync result=failed stage="
        val cases = listOf(
            "account_apply error=NativeAccountLimitExceeded" to "The account backup exceeded this device's restore limits",
            "sync_up error=NativeAccountLimitExceeded" to "The account backup exceeded this device's restore limits",
            "sync_down error=NativeAccountLimitExceeded" to "The account backup exceeded this device's restore limits",
            "account_apply error=NativeAccountDocumentRejected" to "The backup did not provide a usable profile roster",
            "account_apply error=UnreadablePreference" to "A saved preference could not be read",
            "account_apply error=LegacyReconciliationRequired" to "Some older account data needs reconciliation",
            "sync_up error=MetadataRequired" to "The original episode information is required to restore watch history",
            "sync_down error=MetadataRequired" to "The original episode information is required to restore watch history",
            "account_apply error=JSONException" to "The backup contains an unreadable account field",
            "account_apply error=IllegalArgumentException" to "The backup failed account data validation",
            "account_apply error=NativeAccountLimitExceeded secret=value" to "Synced account data could not be applied on this device",
        )
        for (logging in listOf("on", "off")) {
            val header = "Diagnostic logging: $logging"
            val recovery = DiagnosticsLog.accountRecoveryExportBody(header, cases.joinToString("\n") { event + it.first })
            assertEquals("Account recovery diagnostics\n$header\n" +
                "This limited report excludes detailed activity even when diagnostic logging is on.\n" +
                cases.joinToString("\n", postfix = "\n") { it.second }, recovery)
        }
    }

    @Test fun `stored crash reports become readable scrubbed lines`() {
        val crash = JSONObject().put("timestampMs", 0).put("thread", "main").put("type", "java.lang.IllegalStateException")
            .put("message", "failed for https://user:hunter2@host.example/tt0903747")
            .put("stack", JSONArray(List(40) { "com.vortx.Frame.method$it(Frame.kt:$it)" }))
            .put("breadcrumbs", JSONArray(listOf("player: opened")))
            .toString()
        val body = DiagnosticsLog.exportBody("H", "", "", listOf(crash))
        assertTrue(body.contains("===== crash reports (1) ====="))
        assertTrue(body.contains("type=java.lang.IllegalStateException"))
        assertTrue(body.contains("at com.vortx.Frame.method39"))
        assertTrue(body.contains("before: player: opened"))
        assertFalse(body.contains("hunter2") || body.contains("0903747"))
    }

    @Test fun `the export link serves once, only on its capability path`() {
        val server = DiagnosticExportServer(body = { "scrubbed body" }, bindAddress = { InetAddress.getLoopbackAddress() })
        val url = requireNotNull(server.start())
        try {
            assertTrue(url.matches(Regex("""http://127\.0\.0\.1:\d+/diag/[A-Za-z0-9_-]{32}""")))
            val base = url.substringBeforeLast("/")
            assertEquals(404, get("$base/guess").first) // a wrong path neither serves nor spends the link
            val ok = get(url)
            assertEquals(200, ok.first)
            assertEquals("scrubbed body", ok.second)
            Thread.sleep(200)
            assertTrue(server.wasServed)
            assertTrue(runCatching { get(url) }.isFailure || get(url).first != 200) // spent
        } finally { server.stop() }
    }

    @Test fun `a client trickling bytes cannot hold the link past its request deadline`() {
        val server = DiagnosticExportServer(body = { "scrubbed body" }, bindAddress = { InetAddress.getLoopbackAddress() },
            requestDeadlineMs = 500)
        val url = requireNotNull(server.start())
        val port = url.substringAfter("127.0.0.1:").substringBefore("/").toInt()
        java.net.Socket(InetAddress.getLoopbackAddress(), port).use { slow ->
            val out = slow.getOutputStream()
            val trickle = Thread {
                runCatching { repeat(20) { out.write('G'.code); out.flush(); Thread.sleep(100) } }
            }.apply { start() }
            try {
                val started = System.nanoTime()
                val ok = get(url, timeoutMs = 5_000)
                assertEquals(200, ok.first)
                assertTrue((System.nanoTime() - started) / 1_000_000 < 3_000)
            } finally {
                trickle.join(3_000)
                server.stop()
            }
        }
    }

    @Test fun `each start mints a fresh capability`() {
        val server = DiagnosticExportServer(body = { "b" }, bindAddress = { InetAddress.getLoopbackAddress() })
        try {
            val first = requireNotNull(server.start())
            val second = requireNotNull(server.start())
            assertFalse(first.substringAfter("/diag/") == second.substringAfter("/diag/"))
        } finally { server.stop() }
    }

    @Test fun `the file provider shares only the update and export staging folders`() {
        val xml = listOf(
            File("src/main/res/xml/update_file_paths.xml"),
            File("app/src/main/res/xml/update_file_paths.xml"),
        ).first(File::isFile).readText()
        val paths = Regex("""path="([^"]*)"""").findAll(xml).map { it.groupValues[1] }.toList()
        assertEquals(listOf("update/", "diagnostics-export/"), paths)
        assertFalse(xml.contains("<files-path") || xml.contains("<external") || xml.contains("<root-path"))
    }

    private fun get(url: String, timeoutMs: Int = 2_000): Pair<Int, String> {
        val connection = URL(url).openConnection() as HttpURLConnection
        connection.connectTimeout = timeoutMs
        connection.readTimeout = timeoutMs
        return try {
            val code = connection.responseCode
            code to (if (code == 200) connection.inputStream.bufferedReader().readText() else "")
        } finally { connection.disconnect() }
    }
}
