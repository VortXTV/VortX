package com.vortx.android.usenet

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * The release memory belongs to the account that wrote it, like the last played source. Another account on the
 * same device neither reads what the first one remembered (its played marks are viewing history, its dead
 * verdicts were found on providers the next account may not share) nor keeps it once it remembers something of
 * its own. Mirrors the Apple purge at every account boundary.
 */
class UsenetVerdictAccountScopeTest {
    private val hashA = "a1".repeat(32)
    private val start = 1_800_000_000_000L
    private val missing = listOf("https://indexer.example/api?t=get&id=1&apikey=KEY")
    private val watched = listOf("https://indexer.example/api?t=get&id=2&apikey=KEY")
    private val other = listOf("https://indexer.example/api?t=get&id=3&apikey=KEY")

    private class Saved : UsenetReleaseMemory.Storage {
        var value: String? = null
        override fun read(): String? = value
        override fun write(value: String?) { this.value = value }
        var forgetOwed: String? = null
        override fun readForgetOwed(): String? = forgetOwed
        override fun writeForgetOwed(token: String?) { forgetOwed = token }
        var bookOwner: String? = null
        override fun readBookOwner(): String? = bookOwner
        override fun writeBookOwner(owner: String) { bookOwner = owner }
    }

    @After fun signOut() {
        UsenetReleaseMemory.relaunchForTests()
    }

    @Test fun `another account reads nothing the first account remembered`() {
        var owner = "account-a"
        val memory = UsenetReleaseMemory(Saved(), owner = { owner }) { start }
        memory.recordDead(missing, hashA)
        memory.recordPlayed(watched, null)
        assertEquals(2, memory.recordCount)

        owner = "account-b"
        assertNull(memory.verdict(missing))
        assertNull("a played mark is the first account's viewing history", memory.verdict(watched))
        assertEquals(0, memory.recordCount)
        assertTrue(memory.snapshot().isEmpty)

        owner = "account-a"
        assertEquals("nothing was written meanwhile, so the owner reads its own again",
            UsenetReleaseMemory.Verdict.DEAD, memory.verdict(missing))
    }

    @Test fun `the next account's first outcome replaces what the previous account remembered`() {
        var owner = "account-a"
        val saved = Saved()
        val memory = UsenetReleaseMemory(saved, owner = { owner }) { start }
        memory.recordDead(missing, hashA)
        owner = "account-b"
        memory.clearDead()
        memory.forgetAll()
        assertEquals("a change that changes nothing for this account leaves the other one alone",
            UsenetReleaseMemory.Verdict.DEAD, UsenetReleaseMemory(saved, owner = { "account-a" }) { start }.verdict(missing))

        memory.recordPlayed(other, null)
        assertEquals(UsenetReleaseMemory.Verdict.PLAYED, memory.verdict(other))
        assertFalse("the first account's post is no longer saved", saved.value.orEmpty().contains(hashA.take(32)))
        owner = "account-a"
        assertNull(memory.verdict(missing))
        assertNull(memory.verdict(other))
    }

    @Test fun `a restart reads the memory back only for the owner that saved it`() {
        val saved = Saved()
        UsenetReleaseMemory(saved, owner = { "account-a" }) { start }.recordDead(missing, hashA)
        assertEquals(UsenetReleaseMemory.Verdict.DEAD, UsenetReleaseMemory(saved, owner = { "account-a" }) { start }.verdict(missing))
        assertNull(UsenetReleaseMemory(saved, owner = { "account-b" }) { start }.verdict(missing))
        assertFalse("the account id is not written in the clear", saved.value.orEmpty().contains("account-a"))

        val legacy = Saved().apply { value = """{"links":{},"releases":{"lx":{"verdict":"dead","at":$start}}}""" }
        assertEquals("a memory saved before owners were recorded is read by nobody",
            0, UsenetReleaseMemory(legacy, owner = { "account-a" }) { start }.recordCount)
    }

    @Test fun `a signed-out device and an account keep separate memories`() {
        UsenetReleaseMemory.activateAccount(null)
        val saved = Saved()
        val memory = UsenetReleaseMemory(saved) { start }
        memory.recordPlayed(watched, null)
        assertEquals(UsenetReleaseMemory.Verdict.PLAYED, memory.verdict(watched))
        UsenetReleaseMemory.activateAccount("account-a")
        assertNull(memory.verdict(watched))
        UsenetReleaseMemory.activateAccount("  ")
        assertEquals("a blank account is no account", UsenetReleaseMemory.Verdict.PLAYED, memory.verdict(watched))
    }

    @Test fun `an account boundary re-ranks open source lists with the new owner's memory`() {
        UsenetReleaseMemory.activateAccount("account-a")
        val memory = UsenetReleaseMemory(Saved()) { start }
        UsenetReleaseMemory.install(memory)
        memory.recordDead(missing, hashA)
        val before = memory.snapshot()
        val revision = memory.changesFlow.value
        assertSame(before, memory.snapshot())

        UsenetReleaseMemory.activateAccount("account-b")
        assertTrue("open lists rebuild", memory.changesFlow.value > revision)
        val after = memory.snapshot()
        assertNotSame("a list state ranked with the old owner's memory is no longer equal", before, after)
        assertTrue(after.isEmpty)
        assertNull(after.verdict(missing))

        val settled = memory.changesFlow.value
        UsenetReleaseMemory.activateAccount("account-b")
        assertEquals("a renewal of the same account changes nothing", settled, memory.changesFlow.value)
    }

    private fun read(relative: String): String = listOf(File(relative), File("app/$relative"), File("android/app/$relative"))
        .first(File::isFile).readText()

    @Test fun `the session manager binds the memory wherever it binds the last played source`() {
        val sync = read("src/main/kotlin/com/vortx/android/sync/VortXSyncManager.kt")
        val bound = Regex(
            """LastStreamStore\.activateAccount\(([^\n]*)\)\n\s*com\.vortx\.android\.usenet\.UsenetReleaseMemory\.activateAccount\(([^\n]*)\)\n""",
        ).findAll(sync).toList()
        assertEquals(6, bound.size)
        // The launch binds the last played source only to a confirmed owner; the memory takes the same account.
        val confirmedAtLaunch = ", confirmed = initialSessionLoad is SessionLoad.Available"
        assertTrue(bound.all { it.groupValues[1].removeSuffix(confirmedAtLaunch) == it.groupValues[2] })
        assertEquals(1, bound.count { it.groupValues[1].endsWith(confirmedAtLaunch) })
        assertEquals(bound.size, Regex("""UsenetReleaseMemory\.activateAccount\(""").findAll(sync).count())
    }
}
