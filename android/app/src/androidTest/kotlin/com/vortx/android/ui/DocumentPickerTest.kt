package com.vortx.android.ui

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.ComponentName
import android.content.Intent
import android.net.Uri
import androidx.activity.result.contract.ActivityResultContract
import androidx.activity.result.contract.ActivityResultContracts
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class DocumentPickerTest {
    private val context get() = InstrumentationRegistry.getInstrumentation().targetContext

    @Test fun onlyTheSystemDocumentPlaceholderOrMissingActivityIsRejected() {
        val stub = "com.android.tv.frameworkpackagestubs"
        assertFalse((null as ComponentName?).isDocumentPicker())
        assertFalse(ComponentName(stub, "$stub.Stubs\$DocumentsStub").isDocumentPicker())
        assertTrue(ComponentName(stub, "$stub.FilePicker").isDocumentPicker())
        assertTrue(ComponentName("another.package", "$stub.Stubs\$DocumentsStub").isDocumentPicker())
        assertTrue(ComponentName("android", "com.android.internal.app.ResolverActivity").isDocumentPicker())
    }

    private fun <I> checkContract(plain: ActivityResultContract<I, Uri?>,
        checked: ActivityResultContract<I, Uri?>, input: I) {
        val intent = plain.createIntent(context, input)
        val resolved = intent.resolveActivity(context.packageManager)
        if (resolved.isDocumentPicker()) {
            val actual = checked.createIntent(context, input)
            assertTrue(intent.filterEquals(actual))
            assertEquals(intent.flags, actual.flags)
            assertArrayEquals(intent.getStringArrayExtra(Intent.EXTRA_MIME_TYPES),
                actual.getStringArrayExtra(Intent.EXTRA_MIME_TYPES))
            assertEquals(intent.getStringExtra(Intent.EXTRA_TITLE), actual.getStringExtra(Intent.EXTRA_TITLE))
        } else {
            val error = runCatching { checked.createIntent(context, input) }.exceptionOrNull()
            assertTrue(error is ActivityNotFoundException)
        }
        val uri = Uri.parse("content://fixture/document/one")
        assertEquals(uri, checked.parseResult(Activity.RESULT_OK, Intent().setData(uri)))
        assertNull(checked.parseResult(Activity.RESULT_CANCELED, Intent().setData(uri)))
    }

    @Test fun openChecksActualHandlerAndPreservesTypesAndPendingResults() {
        checkContract(ActivityResultContracts.OpenDocument(), CheckedOpenDocument(),
            arrayOf("application/json", "text/csv", "text/comma-separated-values"))
    }

    @Test fun folderChecksActualHandlerAndPreservesPendingResults() {
        checkContract(ActivityResultContracts.OpenDocumentTree(), CheckedOpenDocumentTree(), null)
    }

    @Test fun createChecksActualHandlerForEachTypeAndPreservesFilenameAndPendingResults() {
        for (type in listOf("application/json", "text/csv")) {
            checkContract(ActivityResultContracts.CreateDocument(type), CheckedCreateDocument(type), "history")
        }
    }
}
