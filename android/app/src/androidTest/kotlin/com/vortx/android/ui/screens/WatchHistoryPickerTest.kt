package com.vortx.android.ui.screens

import android.content.Intent
import android.webkit.MimeTypeMap
import androidx.activity.result.contract.ActivityResultContracts
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class WatchHistoryPickerTest {
    @Test fun pickerAcceptsBothExportAndDownloadsTypes() {
        val intent = ActivityResultContracts.OpenDocument().createIntent(
            InstrumentationRegistry.getInstrumentation().targetContext, watchHistoryImportTypes(),
        )
        assertEquals(Intent.ACTION_OPEN_DOCUMENT, intent.action)
        val accepted = checkNotNull(intent.getStringArrayExtra(Intent.EXTRA_MIME_TYPES)).toSet()
        val required = setOf("application/json", "text/csv", "text/comma-separated-values", "application/csv")
        assertTrue(accepted.containsAll(required))
        for (extension in listOf("csv", "json")) {
            MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension)?.let {
                assertTrue("The system classifies .$extension as $it", it in accepted)
            }
        }
    }
}
