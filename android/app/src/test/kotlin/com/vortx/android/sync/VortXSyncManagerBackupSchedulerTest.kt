package com.vortx.android.sync

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.resetMain
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotSame
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class VortXSyncManagerBackupSchedulerTest {
    @Test fun `a fixture that cannot be built leaves no test Main behind for later classes`() {
        try {
            val failure = runCatching { buildBackupFixtureOnTestMain<Unit> { error("No native runtime") } }.exceptionOrNull()
            assertEquals("No native runtime", failure?.message)
            // A test Main left in place hands its scheduler to every new test dispatcher, which is how a later
            // runTest class inherited this class's clock.
            assertNotSame(UnconfinedTestDispatcher().scheduler, UnconfinedTestDispatcher().scheduler)
        } finally { Dispatchers.resetMain() }
    }
}
