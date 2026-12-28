package com.vortx.android.diagnostics

import java.io.File
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ServiceHealthWiringTest {
    private val sources = listOf("", "app/", "android/app/").map { File(it + "src/main/kotlin/com/vortx/android") }
        .first(File::isDirectory)

    @Test fun bothDiagnosticsRoutesOpenTheSamePassiveScreen() {
        for (path in listOf("ui/screens/DiagnosticsSettingsScreen.kt", "ui/tv/TvDiagnosticsScreen.kt")) {
            assertTrue(path, sources.resolve(path).readText().contains("ServiceHealthScreen("))
        }
        val screen = sources.resolve("ui/screens/ServiceHealthScreen.kt").readText()
        assertTrue(screen.contains("collectAsStateWithLifecycle"))
        assertTrue(screen.contains("history.clear("))
        for (forbidden in listOf("refresh(", "probe(", "IntegrationsHttp", "DebridKeys(", "DebridResolver(",
                "getSharedPreferences", "NativeProviderAccess.read", "validToken(", "connectionState")) {
            assertFalse(forbidden, screen.contains(forbidden))
        }
    }

    @Test fun onlyExistingResponseLanesFeedTheInMemoryReport() {
        for (path in listOf("ui/viewmodel/AddonsViewModel.kt", "integrations/IntegrationsHttp.kt",
                "integrations/TraktAuth.kt", "integrations/SIMKLAuth.kt", "imports/MdbListUserLists.kt",
                "debrid/DebridResolver.kt")) {
            assertTrue(path, sources.resolve(path).readText().contains("DeviceServiceHealth"))
        }
        val history = sources.resolve("diagnostics/ServiceHealth.kt").readText()
        for (forbidden in listOf("String", "SharedPreferences", "JSONObject", "File(", "println(", "Log.")) {
            assertFalse(forbidden, history.contains(forbidden))
        }
    }
}
