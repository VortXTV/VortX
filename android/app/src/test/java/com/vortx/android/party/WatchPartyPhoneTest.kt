package com.vortx.android.party

import androidx.compose.ui.graphics.Color
import com.vortx.android.sync.VortXCrypto
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class WatchPartyPhoneTest {
    private class Fixture(val host: Boolean = true) {
        var time = 100L
        var grant: Any? = Any()
        var result = true
        var failSend = false
        val commands = mutableListOf<String>()
        val sent = mutableListOf<JSONObject>()
        var view: WatchPartyPhone.View? = null
        val phone = "p".repeat(24)
        val ticket = "t".repeat(32)
        lateinit var pair: String
        lateinit var key: ByteArray
        val subject = WatchPartyPhone(SessionValues.roomId, SessionValues.generation, SessionValues.key, host,
            now = { time }, access = { grant }, send = { check(!failSend); sent += it },
            control = { commands += it; result }, show = { view = it })
        init { subject.update() }

        fun request() {
            val first = checkNotNull(view)
            assertEquals(WatchPartyPhone.Phase.AVAILABLE, first.phase)
            assertTrue(subject.open(first.ticket))
            assertFalse(subject.open(first.ticket))
            val frame = sent.last()
            pair = frame.getString("pair")
            assertEquals(18, WatchPartyWire.decodeUrl(pair)?.size)
            assertEquals(setOf("kind", "pair"), frame.keys().asSequence().toSet())
            assertEquals("chat.phone.open", frame.getString("kind"))
            assertEquals(WatchPartyPhone.Phase.OPENING, view?.phase)
        }
        fun frame(kind: String) = JSONObject().put("kind", "chat.phone.$kind").put("pair", pair)
        fun scan() {
            request()
            subject.receive(frame("ticket").put("ticket", ticket).put("expiresIn", 120))
            val link = checkNotNull(view?.qr)
            val prefix = "https://party.vortx.tv/chat#v=1&room=${SessionValues.roomId}&ticket=$ticket&key="
            assertTrue(link.startsWith(prefix))
            key = requireNotNull(WatchPartyWire.decodeUrl(link.removePrefix(prefix)))
            assertEquals(32, key.size)
            assertFalse(key.contentEquals(SessionValues.key))
            assertFalse(link.contains(SessionValues.invite))
            assertFalse(view.toString().contains(ticket))
        }
        fun requestApproval(ttl: Int = 120) = frame("pending").put("code", "001122").put("phone", phone).put("expiresIn", ttl)
        fun awaiting(remote: Boolean): JSONObject {
            scan()
            subject.receive(requestApproval())
            val pending = checkNotNull(view)
            assertNull(pending.qr)
            assertEquals("001122", pending.code)
            assertFalse(pending.toString().contains("001122"))
            assertTrue(subject.approve(pending.ticket, remote))
            assertFalse(subject.approve(pending.ticket, remote))
            assertNull(view?.code)
            assertEquals(WatchPartyPhone.Phase.APPROVING, view?.phase)
            return sent.last()
        }
        fun linked(remote: Boolean = true) {
            awaiting(remote)
            subject.receive(frame("on").put("phone", phone).put("remote", remote))
            assertEquals(WatchPartyPhone.Phase.LINKED, view?.phase)
            assertEquals(remote, view?.remote)
        }
        fun command(seq: Long, action: String, secret: ByteArray = key) = frame("control").put("seq", seq).put("phone", phone)
            .put("box", WatchPartyWire.encodeUrl(checkNotNull(VortXCrypto.aesGcmSealCombined(secret, action.toByteArray(),
                "vortx/watch-party/phone/control/v1\n${SessionValues.generation}\n$phone\n$seq".toByteArray()))))
    }

    @Test fun aNewAttachmentDropsPendingConsentAndPreservesOnlyApprovedPermissions() {
        val pending = Fixture()
        pending.awaiting(remote = true)
        pending.subject.dismissSetup()
        pending.subject.receive(pending.frame("on").put("phone", pending.phone).put("remote", true))
        assertEquals(WatchPartyPhone.Phase.AVAILABLE, pending.view?.phase)
        val remote = Fixture()
        remote.linked()
        val command = remote.command(1, "play")
        remote.subject.dismissSetup()
        remote.subject.receive(command)
        assertEquals(listOf("play"), remote.commands)
        assertEquals(WatchPartyPhone.Phase.LINKED, remote.view?.phase)
        assertTrue(remote.view!!.remote)
        remote.subject.receive(command)
        assertEquals(listOf("play"), remote.commands)
        remote.grant = null
        remote.subject.update()
        assertNull(remote.view)
        val chat = Fixture()
        chat.linked(remote = false)
        chat.subject.dismissSetup()
        assertEquals(WatchPartyPhone.Phase.LINKED, chat.view?.phase)
        assertFalse(chat.view!!.remote)
    }

    @Test fun opensOnlyTheChatKeyWithAnIndependentNonceAndPermissionBoundAad() {
        for (remote in listOf(true, false)) {
            val f = Fixture()
            val response = f.awaiting(remote)
            assertEquals(setOf("kind", "pair", "phone", "code", "remote", "box"), response.keys().asSequence().toSet())
            assertEquals("chat.phone.approve", response.getString("kind"))
            assertEquals("001122", response.getString("code"))
            assertEquals(remote, response.get("remote"))
            assertEquals(80, response.getString("box").length)
            val combined = requireNotNull(WatchPartyWire.decodeUrl(response.getString("box")))
            val generation = SessionValues.generation
            fun unwrap(binding: Boolean): ByteArray {
                val cipher = Cipher.getInstance("AES/GCM/NoPadding")
                cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(f.key, "AES"), GCMParameterSpec(128, combined, 0, 12))
                cipher.updateAAD("vortx/watch-party/phone/open/v1\n$generation\n${f.phone}\n${if (binding) '1' else '0'}".toByteArray())
                return cipher.doFinal(combined, 12, combined.size - 12)
            }
            val mac = Mac.getInstance("HmacSHA256")
            mac.init(SecretKeySpec(generation.toByteArray(), "HmacSHA256"))
            mac.init(SecretKeySpec(mac.doFinal(SessionValues.key), "HmacSHA256"))
            val derived = mac.doFinal("vortx/watch-party/chat/key/v1\u0001".toByteArray())
            assertArrayEquals(derived, unwrap(remote))
            assertFalse(SessionValues.key.contentEquals(derived))
            assertTrue(runCatching { unwrap(!remote) }.isFailure)
            assertFalse(f.sent.any { it.toString().contains(WatchPartyWire.encodeUrl(f.key)) })
        }
    }

    @Test fun onlyPairedHostCanMovePlaybackAndResultsContainNoPlayerData() {
        val f = Fixture()
        f.linked()
        for ((i, action) in listOf("play", "pause", "back10", "forward10").withIndex()) {
            f.result = i != 2
            f.time += 750
            f.subject.receive(f.command(i + 1L, action))
            assertEquals(action, f.commands.last())
            val result = f.sent.last()
            assertEquals(setOf("kind", "pair", "phone", "seq", "ok"), result.keys().asSequence().toSet())
            assertEquals("chat.phone.result", result.getString("kind"))
            assertEquals(i + 1L, result.getLong("seq"))
            assertEquals(f.result, result.get("ok"))
        }
        assertEquals(4, f.commands.size)
        f.subject.receive(f.command(5, "play"))
        assertEquals(4, f.commands.size)
        assertFalse(f.sent.last().getBoolean("ok"))
        f.time += 750
        f.subject.receive(f.command(6, "pause"))
        assertEquals(5, f.commands.size)
        f.subject.dismissSetup()
        assertEquals(WatchPartyPhone.Phase.LINKED, f.view?.phase)
        assertTrue(f.subject.disconnect(checkNotNull(f.view).ticket))
        assertEquals("chat.phone.cancel", f.sent.last().getString("kind"))
        f.subject.receive(f.command(7, "play"))
        assertEquals(5, f.commands.size)
    }

    @Test fun noReplayOrGapNoSubstitutionOfPhoneContextOrCommand() {
        for (why in listOf("replay", "gap", "key", "bad", "invalid", "suffix", "phone", "noncanonical")) {
            val f = Fixture()
            f.linked()
            val initial = f.command(1, "play")
            f.subject.receive(initial)
            f.time += 750
            val forged = when (why) {
                "replay" -> initial
                "gap" -> f.command(3, "play")
                "key" -> f.command(2, "pause", SessionValues.key)
                "bad" -> f.command(2, "seek")
                "invalid" -> f.command(2, "pause").put("seq", "2")
                "suffix" -> f.command(2, "pause").put("positionMs", 3)
                "phone" -> f.command(2, "pause").put("phone", "c".repeat(24))
                else -> f.command(2, "pause").also { it.put("box", it.getString("box") + "=") }
            }
            f.subject.receive(forged)
            assertEquals(listOf("play"), f.commands)
            assertEquals(1, f.sent.count { it.optString("kind") == "chat.phone.result" })
        }
    }

    @Test fun guestAndChatOnlyHostCannotApproveOrAcquireRemoteCommands() {
        val guest = Fixture(false)
        guest.scan()
        guest.subject.receive(guest.requestApproval())
        val prompt = checkNotNull(guest.view)
        assertFalse(prompt.host)
        assertFalse(guest.subject.approve(prompt.ticket, true))
        assertFalse(guest.sent.any { it.optString("kind") == "chat.phone.approve" })
        for (host in listOf(true, false)) {
            val f = Fixture(host)
            f.linked(remote = false)
            f.subject.receive(f.command(1, "play"))
            assertTrue(f.commands.isEmpty())
            val fake = Fixture(host)
            fake.awaiting(false)
            fake.subject.receive(fake.frame("on").put("phone", fake.phone).put("remote", true))
            fake.subject.receive(fake.command(1, "pause"))
            assertTrue(fake.commands.isEmpty())
            assertNotEquals(WatchPartyPhone.Phase.LINKED, fake.view?.phase)
        }
    }

    @Test fun setupDeadlineStartsAtOpenCanShortenAndNeverExtendsOnReceipts() {
        val f = Fixture()
        f.scan()
        f.time += 119_050
        f.subject.receive(f.requestApproval())
        assertEquals(1, f.view?.secondsLeft)
        val approval = checkNotNull(f.view).ticket
        f.time += 950
        assertFalse(f.subject.approve(approval, true))
        assertEquals(WatchPartyPhone.Phase.AVAILABLE, f.view?.phase)
        assertNull(f.view?.qr)
        assertNull(f.view?.code)
        val shorter = Fixture()
        shorter.scan()
        shorter.subject.receive(shorter.requestApproval(2))
        assertTrue(shorter.subject.approve(checkNotNull(shorter.view).ticket, false))
        shorter.time += 2_000
        shorter.subject.receive(shorter.frame("on").put("phone", shorter.phone).put("remote", false))
        assertEquals(WatchPartyPhone.Phase.AVAILABLE, shorter.view?.phase)
        val active = Fixture()
        active.linked()
        active.time += 120_001
        active.subject.update()
        assertEquals(WatchPartyPhone.Phase.LINKED, active.view?.phase)
    }

    @Test fun staleWrongOrMalformedSetupIsNeverAnApprovalAndOnlyATicketForThisAttemptWorks() {
        val f = Fixture()
        f.scan()
        val qr = f.view?.qr
        val first = f.pair
        f.subject.dismissSetup()
        assertEquals("chat.phone.cancel", f.sent.last().getString("kind"))
        f.scan()
        assertNotEquals(first, f.pair)
        assertNotEquals(qr, f.view?.qr)
        for (bad in listOf(f.requestApproval().put("code", 111222), f.requestApproval().put("code", "００１１２２"),
            f.requestApproval().put("pair", first), f.requestApproval().put("phone", "a".repeat(23)), f.requestApproval(121),
            f.requestApproval(0), f.requestApproval().put("extra", true), f.frame("on").put("phone", f.phone).put("remote", true))) {
            f.subject.receive(bad)
            assertNotEquals(WatchPartyPhone.Phase.APPROVE, f.view?.phase)
            assertNotEquals(WatchPartyPhone.Phase.LINKED, f.view?.phase)
        }
        assertFalse(f.sent.any { it.optString("kind") == "chat.phone.approve" })
    }

    @Test fun optOutRevokesDuringApprovalAndDisconnectCanNeverRestoreAnEarlierEpoch() {
        for (step in listOf("decision", "approval", "linked", "off", "fail")) {
            val f = Fixture()
            when (step) {
                "decision" -> { f.scan(); f.subject.receive(f.requestApproval()) }
                "approval" -> f.awaiting(true)
                else -> f.linked()
            }
            val old = checkNotNull(f.view).ticket
            f.failSend = step == "fail"
            if (step == "off") f.subject.receive(f.frame("off")) else {
                f.grant = null
                f.subject.update()
                assertNull(f.view)
                f.grant = Any()
            }
            assertFalse(f.subject.approve(old, true))
            f.subject.receive(f.frame("on").put("phone", f.phone).put("remote", true))
            f.subject.receive(f.command(1, "pause"))
            assertTrue(f.commands.isEmpty())
            assertEquals(WatchPartyPhone.Phase.AVAILABLE, f.view?.phase)
        }
    }

    @Test fun phoneSeekStopsAtPlayableBoundsAndNeverAcceptsAbsolutePosition() {
        assertEquals(0L, phoneSeekTarget("back10", 500L, 90_000L))
        assertEquals(11_000L, phoneSeekTarget("forward10", 1_000L, 90_000L))
        assertEquals(89_999L, phoneSeekTarget("forward10", 89_999L, 90_000L))
        assertEquals(86_400_000L, phoneSeekTarget("forward10", 86_399_999L, Long.MAX_VALUE))
        assertNull(phoneSeekTarget("seek", 3L, 100L))
        assertNull(phoneSeekTarget("back10", 100L, 100L))
        assertNull(phoneSeekTarget("forward10", -1L, 100L))
        assertNull(phoneSeekTarget("forward10", 0L, 0L))
    }

    @Test fun onlyTheDisplayedChatQrIncludesTheResolvedRgbFragment() {
        val fixture = Fixture()
        fixture.scan()
        val original = checkNotNull(fixture.view?.qr)
        val accent = Color(0x400AB5EC)
        val displayed = original.withChatAccent(accent)
        assertTrue(displayed == original + "&accent=0AB5EC")
        assertTrue(original == fixture.view?.qr)
        assertTrue(displayed == displayed.withChatAccent(Color.White))
        assertNull(null.withChatAccent(accent))
        for (other in listOf("/invite#", "/join#")) {
            val link = original.replace("/chat#", other)
            assertTrue(link == link.withChatAccent(accent))
        }
        assertFalse(fixture.sent.any { it.has("accent") })
    }

    @Test fun actualPhoneButtonsAndAuthenticatedCommandsReachTheSameBoundPlayerPaths() {
        fun source(relative: String): String {
            val path = "src/main/kotlin/com/vortx/android/$relative.kt"
            return listOf(path, "app/$path", "android/app/$path").map { java.io.File(it) }.first { it.isFile }.readText()
        }
        val panel = source("party/WatchPartyPanel").substringAfter("private fun PartyChatPhone(").substringBefore("private fun PartyQrDialog(")
        for (fragment in listOf("session.openPhone(view.ticket)", "session.approvePhone(view.ticket, controls = false)",
            "if (view.host)", "session.approvePhone(view.ticket, controls = true)", "session.disconnectPhone(view.ticket)",
            "PartyQrDialog(view.qr.withChatAccent(VortXTheme.colors.accent)", "properties = secureDialog", "Chat only", "Allow chat", "Deny")) assertTrue(panel.contains(fragment))
        assertFalse(panel.contains("ClipboardManager"))
        assertFalse(panel.contains("rememberSaveable"))
        val player = source("player/PlayerScreen").substringAfter("val applyPhoneCommand by").substringBefore("val currentSleepParty by")
        for (fragment in listOf("currentPartyOwner() == original", "currentChatAccess(original) != null", "!stillWatchingPrompt",
            "!controlsLocked", "!partyPanelOpen", "controlSheet.value == ControlSheet.NONE", "intent.blockers.isNotEmpty()",
            "engineHolder.get() !== engine", "original.titleToken != partyTitleToken", "phoneSeekTarget(command",
            "userSeekLocalTo(target)", "userSetPlaying(command", "applyPhoneCommand(original, command)")) assertTrue(player.contains(fragment))
    }
}
