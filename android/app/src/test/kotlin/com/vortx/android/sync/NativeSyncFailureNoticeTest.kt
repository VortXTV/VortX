package com.vortx.android.sync

import java.io.IOException
import kotlinx.coroutines.CancellationException
import org.json.JSONException
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Actual classifier; synthetic exceptions only. No JNI, account or checkpoint. */
class NativeSyncFailureNoticeTest {
    private val stages = listOf("sync_up", "account_apply", "sync_down")

    @Test fun `a refused account document is a genuine failure at every stage`() {
        // The class the reconcile diagnosis found: at account_apply for every reconcile choice, and
        // through the upload's outer catch for an emptied dashboard document.
        for (stage in stages) {
            assertTrue(stage, NativeSyncFailureNotice.isGenuine(stage, NativeAccountDocumentRejected("fixture refused document")))
            assertTrue(stage, NativeSyncFailureNotice.isGenuine(stage, com.vortx.android.engine.NativeAccountLimitExceeded("limit")))
        }
    }

    @Test fun `a pulled document that fails validation is a genuine apply failure`() {
        assertTrue(NativeSyncFailureNotice.isGenuine("account_apply", IllegalArgumentException("fixture invalid document")))
        assertTrue(NativeSyncFailureNotice.isGenuine("account_apply", JSONException("fixture malformed document")))
    }

    @Test fun `lost races superseded generations and busy writers stay silent at every stage`() {
        val routine = listOf<Exception>(
            IllegalStateException("Native account changed"),
            IllegalStateException("Native request superseded"),
            IllegalStateException("Original upload authentication retired"),
            NativeSettingsFence.RestoreFlatSettingsBusy(),
            ConcurrentModificationException(),
            NullPointerException(),
        )
        for (stage in stages) for (error in routine) {
            assertFalse("$stage ${error.javaClass.simpleName}", NativeSyncFailureNotice.isGenuine(stage, error))
        }
    }

    @Test fun `cancellation and connectivity stay silent at every stage`() {
        val quiet = listOf<Exception>(
            CancellationException("fixture cancelled"),
            java.util.concurrent.CancellationException("fixture cancelled"),
            IOException("fixture offline"),
            java.net.SocketTimeoutException("fixture timeout"),
            java.io.InterruptedIOException("fixture interrupted"),
        )
        for (stage in stages) for (error in quiet) {
            assertFalse("$stage ${error.javaClass.simpleName}", NativeSyncFailureNotice.isGenuine(stage, error))
        }
    }

    @Test fun `validation outside the apply of a pulled document stays silent`() {
        // A routine upload or download can refuse local state (a pending setting that cannot be
        // exported, for example). That is not this account's data failing to open on this device.
        for (stage in listOf("sync_up", "sync_down", "unknown_stage")) {
            assertFalse(stage, NativeSyncFailureNotice.isGenuine(stage, IllegalArgumentException("fixture local refusal")))
            assertFalse(stage, NativeSyncFailureNotice.isGenuine(stage, JSONException("fixture local parse")))
        }
    }
}
