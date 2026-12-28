package com.vortx.android.diagnostics

import java.io.IOException
import com.vortx.android.profile.UserProfile
import com.vortx.android.ui.profilepicker.pickerDiagnosticExportAllowed
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.job
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class DiagnosticShareOperationTest {
    @Test fun preProfileAccountDiagnosticsKeepCurrentRosterPinAndFailurePolicyThroughStaging() = runBlocking {
        val open = UserProfile(id = UserProfile.OWNER_ID, name = "Main", avatar = "M", isOwner = true)
        val locked = open.copy(pin = UserProfile.pinHash("1234", open.id))
        var roster: List<UserProfile>? = listOf(locked)
        var staged = 0; var presented = 0
        fun allowed() = pickerDiagnosticExportAllowed(roster)
        assertEquals(DiagnosticShareOutcome.BLOCKED, performDiagnosticShare(
            stage = { staged++; Any() }, present = { presented++; true }, mayShare = ::allowed))
        assertEquals(0, staged); assertEquals(0, presented)
        roster = listOf(open)
        assertEquals(DiagnosticShareOutcome.SHARED, performDiagnosticShare(
            stage = { staged++; Any() }, present = { presented++; true }, mayShare = ::allowed))
        assertEquals(1, presented)
        assertEquals(DiagnosticShareOutcome.BLOCKED, performDiagnosticShare(
            stage = { roster = listOf(locked); Any() }, present = { presented++; true }, mayShare = ::allowed))
        assertEquals(1, presented)
        roster = null
        assertFalse(allowed())
        roster = emptyList()
        assertFalse(allowed())
    }
    @Test fun `locked admission never stages or shares`() = runBlocking {
        var staged = false
        var presented = false
        val outcome = performDiagnosticShare(stage = { staged = true; Any() },
            present = { presented = true; true }, mayShare = { false })
        assertEquals(DiagnosticShareOutcome.BLOCKED, outcome)
        assertFalse(staged || presented)
    }

    @Test fun `profile replacement during staging prevents the chooser`() = runBlocking {
        var allowed = true
        var presented = false
        val outcome = performDiagnosticShare(stage = { allowed = false; Any() },
            present = { presented = true; true }, mayShare = { allowed })
        assertEquals(DiagnosticShareOutcome.BLOCKED, outcome)
        assertFalse(presented)
    }

    @Test fun `staged export is shared once without an account or probe dependency`() = runBlocking {
        val staged = Any()
        var presentations = 0
        val result = performDiagnosticShare(stage = { staged }, present = {
            assertSame(staged, it)
            presentations++
            true
        })
        assertEquals(DiagnosticShareOutcome.SHARED, result)
        assertEquals(null, result.message)
        assertEquals(1, presentations)
    }

    @Test fun `staging failure never reaches share presentation or displays exception details`() = runBlocking {
        var presented = false
        val result = performDiagnosticShare<Any>(
            stage = { throw IOException("fixture-private-path-and-token") },
            present = { presented = true; true },
        )
        assertFalse(presented)
        assertEquals(DiagnosticShareOutcome.FAILED, result)
        assertFalse(result.message.orEmpty().contains("fixture-private"))
    }

    @Test fun `missing receiver produces a fixed useful notice`() = runBlocking {
        assertEquals(DiagnosticShareOutcome.NO_RECEIVER,
            performDiagnosticShare(stage = { Any() }, present = { false }))
    }

    @Test fun `provider or presentation failure is recoverable without exposing details`() = runBlocking {
        val result = performDiagnosticShare(stage = { Any() }, present = {
            throw SecurityException("fixture-private-uri")
        })
        assertEquals(DiagnosticShareOutcome.FAILED, result)
        assertFalse(result.message.orEmpty().contains("fixture-private"))
    }

    @Test fun signInBindsTheRenderedViewerAndNeverPromotesRecoveryToFullLogs() = runBlocking {
        var viewer: Any? = Any()
        var unlocked = true
        var staged = 0
        var shared = 0
        fun capture(): SignInDiagnosticAccess {
            val original = viewer
            return SignInDiagnosticAccess({ original === viewer }, { unlocked })
        }
        suspend fun export(access: SignInDiagnosticAccess, duringStage: () -> Unit = {}) =
            performDiagnosticShare(
                stage = { staged++; duringStage(); if (access.recoveryOnly) "recovery" else "full" },
                present = { shared++; assertEquals(if (access.recoveryOnly) "recovery" else "full", it); true },
                mayShare = access::mayShare,
            )
        val first = capture()
        assertFalse(first.recoveryOnly)
        assertEquals(DiagnosticShareOutcome.BLOCKED, export(first) { viewer = Any() })
        assertEquals(DiagnosticShareOutcome.BLOCKED, export(first))
        assertEquals(1, staged)
        assertEquals(0, shared)
        assertEquals(DiagnosticShareOutcome.BLOCKED, export(capture()) { unlocked = false })
        val limited = capture()
        assertTrue(limited.recoveryOnly)
        assertEquals(DiagnosticShareOutcome.SHARED, export(limited) { unlocked = true })
        assertTrue(limited.recoveryOnly)
        assertEquals(DiagnosticShareOutcome.BLOCKED, export(limited) { viewer = null })
        assertEquals(DiagnosticShareOutcome.SHARED, export(capture()))
        assertEquals(2, shared)
    }

    @Test fun aNonCooperativeStageCannotOpenTheChooserAfterDismissal() = runBlocking {
        var presented = false
        val export = launch {
            performDiagnosticShare(stage = {
                currentCoroutineContext().job.cancel()
                Any()
            }, present = { presented = true; true })
        }
        export.join()
        assertTrue(export.isCancelled)
        assertFalse(presented)
    }

    @Test fun unifiedSignInRequiresAnExplicitCheckForBothExportKinds() {
        fun source(name: String) = java.io.File("src/main/kotlin/com/vortx/android/ui/$name.kt").readText()
        val form = source("screens/UnifiedSignInScreen")
        val host = source("VortXApp").substringAfter("UnifiedSignInScreen(").substringBefore("return@VortXTheme")
        assertFalse("DiagnosticLogAction()" in form)
        assertTrue("mayShare = diagnosticAdmission" in form && "recoveryOnly = diagnosticRecoveryOnly" in form)
        assertTrue("diagnosticAdmission =" in host && "diagnosticRecoveryOnly =" in host)
    }

    @Test fun `cancellation is rethrown before presenting`() = runBlocking {
        val cancel = CancellationException("fixture cancellation")
        var presented = false
        try {
            performDiagnosticShare<Any>(stage = { throw cancel }, present = { presented = true; true })
            error("Cancellation was swallowed")
        } catch (actual: CancellationException) { assertSame(cancel, actual) }
        assertFalse(presented)
    }

    @Test fun `fatal errors are not turned into share notices`() = runBlocking {
        val fatal = AssertionError("fixture fatal")
        try {
            performDiagnosticShare<Any>(stage = { throw fatal }, present = { true })
            error("Fatal error was swallowed")
        } catch (actual: AssertionError) { assertSame(fatal, actual) }
        assertTrue(DiagnosticShareOutcome.FAILED.message.orEmpty().isNotBlank())
    }
}
