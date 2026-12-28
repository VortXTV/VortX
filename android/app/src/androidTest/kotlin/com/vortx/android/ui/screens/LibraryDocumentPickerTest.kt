package com.vortx.android.ui.screens

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import androidx.activity.result.ActivityResultRegistry
import androidx.activity.result.contract.ActivityResultContract
import androidx.core.app.ActivityOptionsCompat
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.vortx.android.ui.CheckedCreateDocument
import com.vortx.android.ui.CheckedOpenDocument
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class LibraryDocumentPickerTest {
    private class Registry : ActivityResultRegistry() {
        val codes = mutableListOf<Int>()
        var failure: RuntimeException? = null
        override fun <I, O> onLaunch(requestCode: Int, contract: ActivityResultContract<I, O>, input: I,
                                     options: ActivityOptionsCompat?) {
            if (input is String) assertTrue(contract is CheckedCreateDocument)
            else assertTrue(contract is CheckedOpenDocument)
            codes += requestCode
            failure?.let { throw it }
        }
    }

    @Test fun aCancelledOrRetiredPickerCannotCompleteItsSuccessor() {
        InstrumentationRegistry.getInstrumentation().runOnMainSync {
            runBlocking {
                val registry = Registry()
                val uri = Uri.parse("content://synthetic/library.json")
                val first = async(start = CoroutineStart.UNDISPATCHED) {
                    chooseLibraryDocument(registry, null) { true }
                }
                val oldCode = registry.codes.single()
                first.cancelAndJoin()
                var active = true
                val second = async(start = CoroutineStart.UNDISPATCHED) {
                    chooseLibraryDocument(registry, "library.json") { active }
                }
                val code = registry.codes.last()
                assertNotEquals(oldCode, code)
                registry.dispatchResult(oldCode, Activity.RESULT_OK, Intent().setData(uri))
                yield()
                assertFalse(second.isCompleted)
                active = false
                registry.dispatchResult(code, Activity.RESULT_OK, Intent().setData(uri))
                assertNull(withTimeout(2_000) { second.await() })
                val cancelled = async(start = CoroutineStart.UNDISPATCHED) {
                    chooseLibraryDocument(registry, null) { true }
                }
                registry.dispatchResult(registry.codes.last(), Activity.RESULT_CANCELED, null)
                assertNull(withTimeout(2_000) { cancelled.await() })
            }
        }
    }

    @Test fun missingOrDeniedPickerIsDistinctFromCancellationAndCanBeRetried() {
        InstrumentationRegistry.getInstrumentation().runOnMainSync {
            runBlocking {
                val registry = Registry()
                assertNull(chooseLibraryDocument(registry, null) { false })
                assertTrue(registry.codes.isEmpty())
                for (failure in listOf(ActivityNotFoundException(), SecurityException())) {
                    registry.failure = failure
                    val result = runCatching { chooseLibraryDocument(registry, "backup.json") { true } }
                    assertSame(failure, result.exceptionOrNull())
                }
                registry.failure = null
                val accepted = async(start = CoroutineStart.UNDISPATCHED) {
                    chooseLibraryDocument(registry, null) { true }
                }
                val uri = Uri.parse("content://synthetic/library.json")
                registry.dispatchResult(registry.codes.last(), Activity.RESULT_OK, Intent().setData(uri))
                assertEquals(uri, withTimeout(2_000) { accepted.await() })
            }
        }
    }
}
