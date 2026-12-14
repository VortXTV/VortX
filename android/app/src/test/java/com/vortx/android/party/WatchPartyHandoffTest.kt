package com.vortx.android.party

import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

/** Independent sender uses the URL fragment only, never the TV's private read token. */
internal object PhoneFixture {
    val boxId = "B".repeat(32)
    val readToken = "D".repeat(32)
    fun box() = JSONObject().put("box", boxId).put("read", readToken).put("expiresIn", 120)
    fun frame(qr: String, invite: String, box: String = boxId): JSONObject {
        val nonce = ByteArray(12) { it.toByte() }
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        val key = Base64.getUrlDecoder().decode(qr.substringAfter("&key="))
        check(key.size == 32)
        cipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(128, nonce))
        key.fill(0)
        cipher.updateAAD(("vortx/watch-party/handoff/v1\n" + box).toByteArray())
        val encoded = Base64.getUrlEncoder().withoutPadding()
        return JSONObject().put("nonce", encoded.encodeToString(nonce))
            .put("data", encoded.encodeToString(cipher.doFinal(invite.toByteArray())))
    }
}

class WatchPartyHandoffTest {
    @Test fun onlyTheRightBoxAuthenticatedCiphertextAndFullInviteCanBeAccepted() {
        val invite = WatchPartyInvite.make(SessionValues.roomId, SessionValues.invite, SessionValues.key).link()
        val handoff = WatchPartyHandoff()
        val code = handoff.begin(PhoneFixture.box())
        assertFalse(code.contains(PhoneFixture.readToken))
        assertFalse(handoff.toString().contains(code.substringAfter("&key=")))
        val good = PhoneFixture.frame(code, invite)
        for (bad in listOf(PhoneFixture.frame(code, invite, "A".repeat(32)),
            PhoneFixture.frame(code, "https://example.invalid/bad"),
            JSONObject(good.toString()).put("data", good.getString("data") + "="),
            JSONObject(good.toString()).put("data", "A".repeat(1500)),
            JSONObject(good.toString()).put("nonce", "A".repeat(13)),
            JSONObject(good.toString()).put("extra", true))) {
            assertTrue(runCatching { handoff.open(bad) }.isFailure)
        }
        val parsed = handoff.open(good)
        assertEquals(invite, parsed.link())
        parsed.erase()
        handoff.close()
        assertTrue(runCatching { handoff.open(good) }.isFailure)
        assertTrue(runCatching { handoff.readBody() }.isFailure)
    }

    @Test fun malformedOrReusedReadTokensAndOverlongTtlNeverGenerateAQr() {
        for (bad in listOf(PhoneFixture.box().put("box", "a".repeat(31)),
            PhoneFixture.box().put("read", PhoneFixture.boxId),
            PhoneFixture.box().put("read", "a".repeat(33)),
            PhoneFixture.box().put("expiresIn", "120"),
            PhoneFixture.box().put("expiresIn", 121))) {
            assertTrue(runCatching { WatchPartyHandoff().begin(bad) }.isFailure)
        }
    }
}
