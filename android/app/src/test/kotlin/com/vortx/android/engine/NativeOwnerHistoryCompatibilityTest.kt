package com.vortx.android.engine

import org.junit.Assert.*
import org.junit.Test

/** Authored, UNRUN. Protocol fixture tests exercise the production coordinator, not a native substitute proof. */
class NativeOwnerHistoryCompatibilityTest {
    private val scope = VortxAccountScope("account-test", "11111111-1111-4111-8111-111111111111")
    private val target get() = NativeOwnerHistoryCoordinator.Target(scope.ownerProfileID, "owner-uid")
    private fun b(s: String) = s.toByteArray(Charsets.UTF_8)
    private fun fails(block: () -> Unit) { try { block(); fail("Expected refusal") } catch (failure: AssertionError) { throw failure } catch (_: Exception) { } }
    private class Authority : NativeOwnerHistoryAuthority {
        var active = true; var checks = 0
        override fun <T> withActive(block: () -> T): T { check(active); checks++; val result = block(); check(active); return result }
    }

    @Test fun rawUnknownNumbersAndNegativeZeroSurviveOwnedReplacement() {
        val source = b("{\"future\":{\"wide\":18446744073709551615,\"zero\":-0.0},\"nativeSync\":{\"schemaVersion\":5}}")
        val account = NativeOwnerHistoryAccount(source)
        val replaced = account.replacingOwned(mapOf("nativeProviderCredentials" to b("{}")))
        assertArrayEquals(account.raw("future"), replaced.raw("future"))
        fails { account.replacingOwned(mapOf("future" to b("{}"))) }
    }
    @Test fun strictRawAdmissionRejectsDuplicateUnicodeAndMalformedNumbers() {
        fails { OHJson.Obj(b("{\"a\":1,\"\\u0061\":2}")) }
        fails { OHJson.Obj(b("{\"é\":1,\"é\":2}")) }
        fails { OHJson.Obj(b("{\"n\":01}")) }
        fails { OHJson.Obj(byteArrayOf(123, 34, -1, 34, 58, 48, 125)) }
        assertFalse(OHJson.equal(b("-0.0"), b("0.0")))
    }
    @Test fun schemaFivePendingCarrierIsLocalOnly() {
        val local = NativeOwnerHistorySources.empty(scope).local()
        val carrier = NativeOwnerHistorySources.carrier(local, scope, "owner-uid")
        val account = NativeOwnerHistoryAccount(OHJson.Obj().set("nativeSync", b("{\"schemaVersion\":5}"))
            .set(NativeOwnerHistoryAccount.ARCHIVE, carrier).set("future", b("-0")).encoded())
        assertNotNull(account.raw(NativeOwnerHistoryAccount.ARCHIVE))
        assertNull(NativeOwnerHistoryAccount(account.cloudPlaintext(true)).raw(NativeOwnerHistoryAccount.ARCHIVE))
        assertArrayEquals(b("-0"), NativeOwnerHistoryAccount(account.cloudPlaintext(true)).raw("future"))
        fails { NativeOwnerHistoryAccount(b("{\"nativeSync\":{\"schemaVersion\":6,\"ownerHistory\":{}}}")).cloudPlaintext(true) }
    }
    @Test fun presentationNeverExposesOrNormalizesUnknownRoots() {
        val initial = snapshot().set("future", b("{\"n\":18446744073709551615,\"z\":-0.0}"))
            .set("hostDocument", b("{\"future\":-0.0}"))
        val state = OHState(initial.encoded(), fence("one"))
        val view = OHJson.Obj(state.presentation()); assertNull(view["future"]); assertNull(view["hostDocument"])
        val changed = state.localState(view.set("hostProfileSyncPending", b("true")).encoded())
        assertArrayEquals(initial.raw("future"), OHJson.Obj(changed.bytes()).raw("future"))
        assertArrayEquals(initial.raw("hostDocument"), OHJson.Obj(changed.bytes()).raw("hostDocument"))
        fails { state.localState(OHJson.Obj(state.presentation()).set("future", b("0")).encoded()) }
        fails { state.localState(OHJson.Obj(state.presentation()).set("hostDocument", b("{\"future\":0.0}")).encoded()) }
    }
    @Test fun witnessBoundDeltaRetainsExactSourceAndUnknowns() {
        val initial = snapshot(); val n = initial.obj("nativeSync").set("future", b("18446744073709551615")).set("ownerHistory", b("{\"z\":-0.0}"))
        initial.set("nativeSync", n.encoded()); val parent = fence("one")
        val state = OHState(initial.encoded(), parent)
        val delta = OHJson.Obj().set("kind", OHJson.quote("checkpoint_delta")).set("durableAck", b("false"))
            .set("requiresCompleteArchiveEnvelope", b("true")).set("preparedAgainst", parent).set("fence", parent)
            .set("reuseExactOwnerHistoryFromWitness", OHJson.quote("witness")).set("delta", b("{\"nativeSync\":{\"schemaVersion\":6}}"))
        val next = OHJson.Obj(state.delta(delta.encoded(), parent).native())
        assertArrayEquals(n.raw("ownerHistory"), next.raw("ownerHistory")); assertArrayEquals(n.raw("future"), next.raw("future"))
        fails { state.delta(delta.set("reuseExactOwnerHistoryFromWitness", OHJson.quote("other")).encoded(), parent) }
    }
    @Test fun coldNativeNormalizationRetainsOmittedUnknownsAndRejectsKnownOrSourceDrift() {
        checkGenreDropLocations()
        checkGenreOpenCallbacks()
        val original = snapshot(); val raw = original.obj("nativeSync")
            .set("future", b("{\"wide\":18446744073709551615,\"zero\":-0.0}"))
            .set("ownerHistory", b("{\"retainedProof\":-0.0}"))
        original.set("nativeSync", raw.encoded())
        val normalized = snapshot(); val native = normalized.obj("nativeSync").set("ownerHistory", raw.raw("ownerHistory"))
        normalized.set("nativeSync", native.encoded())
        OHState.requireColdNativeConservation(raw.encoded(), native.encoded())
        val complete = OHState(original.encoded(), fence("one")).full(normalized.encoded(), fence("one"))
        assertArrayEquals(raw.raw("future"), OHJson.Obj(complete.native()).raw("future"))
        assertArrayEquals(raw.raw("ownerHistory"), OHJson.Obj(complete.native()).raw("ownerHistory"))
        fails { OHState.requireColdNativeConservation(raw.encoded(), native.copy().set("schemaVersion", b("6")).encoded()) }
        fails { OHState.requireColdNativeConservation(raw.encoded(), native.copy().set("ownerHistory", b("{\"retainedProof\":0.0}")).encoded()) }
        fails { OHState.requireColdNativeConservation(raw.encoded(), native.copy().set("future", b("{}")).encoded()) }
    }
    @Test fun warmPeerUnknownSiblingsSurviveNormalizationAndCollisionsRefuseBeforeFork() {
        checkGenreMergeAndCheckpoint()
        val localUnknown = b("{\"localOnly\":-0.0,\"sharedFuture\":18446744073709551615}")
        val fixture = Fixture(localUnknown)
        val incoming = snapshot().obj("nativeSync").set("peerOnly", b("{\"zero\":-0,\"wide\":18446744073709551615}"))
            .set("sharedFuture", b("18446744073709551615"))
        val peer = NativeOwnerHistoryAccount(OHJson.Obj().set("nativeSync", incoming.encoded()).encoded())
        val capture = fixture.owner.capture(target, fixture.authority)
        val candidate = fixture.owner.peerCandidate(peer, capture,
            NativeOwnerHistoryCoordinator.Transaction(peer, fixture.authority) { })
        val accepted = fixture.owner.commit(candidate, b("{}"))
        val retained = NativeOwnerHistoryAccount(accepted.accountBase).raw("nativeSync")!!
        val after = OHJson.Obj(retained)
        assertArrayEquals(b("-0.0"), after.raw("localOnly"))
        assertArrayEquals(incoming.raw("peerOnly"), after.raw("peerOnly"))
        assertArrayEquals(incoming.raw("sharedFuture"), after.raw("sharedFuture"))
        val nextCapture = fixture.owner.capture(target, fixture.authority)
        val beforeFork = fixture.native.next
        val conflict = NativeOwnerHistoryAccount(OHJson.Obj().set("nativeSync",
            incoming.copy().set("sharedFuture", b("18446744073709551614")).encoded()).encoded())
        fails { fixture.owner.peerCandidate(conflict, nextCapture, fixture.transaction) }
        assertEquals(beforeFork, fixture.native.next)
        assertArrayEquals(retained, NativeOwnerHistoryAccount(fixture.owner.checkpoint(nextCapture).accountBase).raw("nativeSync"))
        assertTrue(fixture.owner.close())
    }
    private val itemPath = "/libraries/${scope.ownerProfileID}/records/movie:a~1~0/value"
    private fun paths(vararg values: String) = OHJson.array(values.map(OHJson::quote))
    private fun item(extra: String = "") = """{"kind":"standard","id":"a/~","name":"T","type":"movie"$extra}"""
    private fun nativeWithItem(item: String) = snapshot().obj("nativeSync").set("libraries",
        b("""{"${scope.ownerProfileID}":{"records":{"movie:a/~":{"value":$item,"addedAt":5}}}}"""))

    private fun checkGenreDropLocations() {
        val p = scope.ownerProfileID
        val digest = "a".repeat(64)
        val all = paths(itemPath, "/accountSlots/$p/slots/shared/library/records/movie:a~1~0/value",
            "/accountSlots/$p/slots/own:$digest/sourceBaseline/library/items/0",
            "/legacyImport/baseline/libraries/$p/items/1", "/ownerHistory/sources/sources/$digest/library/items/0")
        fun document(item: String): ByteArray {
            val native = nativeWithItem(item)
            val bucket = OHJson.utf8(native.obj("libraries").raw(p))
            return native.set("accountSlots", b("""{"$p":{"slots":{"shared":{"library":$bucket},
                "own:$digest":{"sourceBaseline":{"library":{"items":[$item]}}}}}}"""))
                .set("legacyImport", b("""{"baseline":{"libraries":{"$p":{"items":[{},$item]}}}}"""))
                .set("ownerHistory", b("""{"sources":{"sources":{"$digest":{"library":{"items":[$item]}}}},
                    "attestations":{"$digest":{"receipt":18446744073709551615}}}""")).encoded()
        }
        val raw = document(item(""","genres":["Drama"],"vortxGenreFact":{"observedAt":0,"value":["Drama"]}"""))
        val typed = document(item())
        OHState.requireColdNativeConservation(raw, typed, all)
        OHState.requirePeerNativeConservation(raw, typed, all)
        fails { OHState.requirePeerNativeConservation(raw, typed, paths(itemPath)) }
        fails { OHState.requireColdNativeConservation(raw, b(OHJson.utf8(typed).replace("615", "614")), all) }
        fails { OHState.requirePeerNativeConservation(raw, document(item(""","genres":["Other"]""")), all) }
        val single = nativeWithItem(item(""","genres":["Drama"],"vortxGenreFact":false""")).encoded()
        val plain = nativeWithItem(item()).encoded()
        for (bad in listOf(null, b("null"), b("[]"), b("{}"), b("[1]"), paths(itemPath, itemPath),
            paths(""), paths(itemPath.substring(1)), paths("$itemPath/genres"), paths("/nativeSync$itemPath"),
            paths(itemPath.replace("~1", "~2")), paths(itemPath.replace("~0", "~")),
            paths("/legacyImport/baseline/libraries/$p/items/00"), paths("/legacyImport/baseline/libraries/$p/items/2"),
            paths("/ownerHistory/attestations/$digest/library/items/0"), paths("/watches/$p/records/movie:a~1~0/value"),
            paths("/accountSlots/$p/slots/shared/sourceBaseline/library/items/0"), paths("x".repeat(4097)),
            OHJson.array(List(4097) { OHJson.quote(itemPath) }), b("[" + " ".repeat(1024 * 1024) + "]"))) {
            fails { OHState.requirePeerNativeConservation(single, plain, bad) }
        }
        for (other in listOf(item().replace("standard", "native_magnet"), item().replace("\"T\"", "\"Changed\""),
            item(""","future":-0.0"""), item(""","genres":["Drama"]"""), item(""","vortxGenreFact":false"""))) {
            fails { OHState.requirePeerNativeConservation(single, nativeWithItem(other).encoded(), paths(itemPath)) }
        }
        fails { OHState.requirePeerNativeConservation(single, single, paths(itemPath)) }
        fails { OHState.requirePeerNativeConservation(plain, single, paths(itemPath)) }
        fails { OHState.requirePeerNativeConservation(single, b(OHJson.utf8(plain).replace("addedAt\":5", "addedAt\":6")), paths(itemPath)) }
        val wrong = item().replace("standard", "native_magnet")
        fails { OHState.requirePeerNativeConservation(nativeWithItem(wrong.replace("}", ""","genres":null}""")).encoded(),
            nativeWithItem(wrong).encoded(), paths(itemPath)) }
        val unexpected = """{"future":{"kind":"standard","id":"a/~","name":"T","type":"movie","genres":[]}}"""
        fails { OHState.requirePeerNativeConservation(b(unexpected), b("""{"future":${item()}}"""), paths("/future")) }
    }

    private fun checkGenreOpenCallbacks() {
        val raw = nativeWithItem(item(""","genres":["Drama"],"vortxGenreFact":null""")).set("unknown", b("-0.0"))
        val typed = nativeWithItem(item())
        val unstamped = nativeWithItem(item(""","genres":["Drama"]"""))
        fun opening(original: ByteArray?) = NativeOwnerHistoryCoordinator.Verify(scope, target, "owner-uid",
            Authority(), ProtocolFixture(), NativeOwnerHistorySources.empty(scope), NativeOwnerHistoryCoordinator.Mode.OPEN,
            openingNative = original)
        fun check(purpose: String, declaration: ByteArray?, native: OHJson.Obj = typed): ByteArray {
            val check = OHJson.Obj().set("contract", OHJson.quote("vortx.owner-history-complete-archive/1"))
                .set("purpose", OHJson.quote(purpose)).set("candidateState", snapshot().set("nativeSync", native.encoded()).encoded())
            declaration?.let { check.set("droppedGenreFacts", it) }
            return OHJson.Obj().set("kind", OHJson.quote("full")).set("check", check.encoded()).encoded()
        }
        val input = "session_open_input"; val normalized = "session_open_normalized"
        val declared = paths(itemPath)
        val verifier = opening(raw.encoded())
        assertFalse(verifier.callback.verify(check(input, declared, unstamped)))
        assertTrue(opening(unstamped.encoded()).callback.verify(check(input, null, unstamped)))
        OHState.requirePeerNativeConservation(unstamped.encoded(), unstamped.encoded(), null)
        OHState.requirePeerNativeConservation(unstamped.encoded(), unstamped.encoded(), b("[]"))
        fails { OHState.requirePeerNativeConservation(raw.encoded(), unstamped.set("unknown", b("-0.0")).encoded(), declared) }
        assertTrue(verifier.callback.verify(check(input, declared)))
        assertFalse(verifier.callback.verify(check(normalized, null)))
        assertFalse(verifier.callback.verify(check(normalized, declared, typed.copy().set("unknown", b("0.0")))))
        assertTrue(verifier.callback.verify(check(normalized, declared)))
        val original = snapshot().set("nativeSync", raw.encoded()).encoded()
        val complete = OHState(original, fence("one")).full(requireNotNull(verifier.full), fence("one"))
        assertTrue(OHJson.equal(typed.copy().set("unknown", b("-0.0")).encoded(), complete.native()))
        assertTrue("vortxGenreFact" in OHJson.utf8(original))
        assertFalse("vortxGenreFact" in OHJson.utf8(complete.native()))
        assertFalse("genres" in OHJson.utf8(complete.native()))
        assertFalse(opening(raw.encoded()).callback.verify(check(input, null)))
        assertFalse(opening(null).callback.verify(check(input, declared))) // installed checkpoint stays exact
        assertTrue(opening(null).callback.verify(check(input, b("[]"))))
    }

    private fun checkGenreMergeAndCheckpoint() {
        val fixture = Fixture()
        val fact = ""","genres":["Drama"],"vortxGenreFact":{"observedAt":50,"value":["Drama"]}"""
        val extra = fact.dropLast(1) + ""","source":"fixture"}"""
        val original = nativeWithItem(item(extra)).encoded()
        val typed = nativeWithItem(item(fact)).encoded()
        val peer = NativeOwnerHistoryAccount(OHJson.Obj().set("nativeSync", original).set("future", b("-0.0")).encoded())
        val tx = NativeOwnerHistoryCoordinator.Transaction(peer, fixture.authority) { }
        val capture = fixture.owner.capture(target, fixture.authority)
        fixture.native.typedIncoming = typed
        fails { fixture.owner.peerCandidate(peer, capture, tx) } // old pins cannot authorize a drop
        fixture.native.drops = paths(itemPath)
        for (sequence in listOf(listOf("session_merge_peer"), listOf("session_merge"),
            listOf("session_source_transition"), listOf("session_merge", "session_merge_peer"),
            listOf("session_merge_peer", "session_merge_peer"))) {
            fixture.native.mergePurposes = sequence
            fails { fixture.owner.peerCandidate(peer, capture, tx) }
        }
        fixture.native.mergePurposes = listOf("session_merge_peer", "session_merge")
        fixture.native.changedUnion = true
        fails { fixture.owner.peerCandidate(peer, capture, tx) }
        fixture.native.changedUnion = false
        for (bad in listOf(fact.replace("50", "51"), fact.replace("Drama", "Other"), fact + ""","future":1""")) {
            fixture.native.typedIncoming = nativeWithItem(item(bad)).encoded()
            fails { fixture.owner.peerCandidate(peer, capture, tx) }
        }
        assertTrue(fixture.native.order.isEmpty())
        fixture.native.typedIncoming = typed
        val accepted = fixture.owner.commit(fixture.owner.peerCandidate(peer, capture, tx), b("{}"))
        assertEquals(listOf("persist", "accept"), fixture.native.order)
        assertArrayEquals(original, peer.raw("nativeSync"))
        val stored = NativeOwnerHistoryCoordinator.decodeEnvelope(accepted.envelope(), scope)
        assertTrue(OHJson.equal(typed, OHJson.Obj(stored.snapshot).raw("nativeSync")))
        assertTrue(OHJson.equal(typed, OHJson.Obj(stored.accountBase).raw("nativeSync")))
        assertArrayEquals(b("-0.0"), OHJson.Obj(stored.accountBase).raw("future"))
        assertTrue(fixture.owner.close())
    }

    @Test fun fullAccountUnknownCarrierDoesNotInheritOverlayNodeBudget() {
        val large = "[" + List(100_001) { "0" }.joinToString(",") + "]"
        val raw = b("{\"future\":$large,\"number\":18446744073709551615,\"vortx\":{\"byProfile\":{}}}")
        val parsed = NativeProfileOverlayWitness.parseAccountDocument(raw)
        assertEquals(100_001, parsed.getJSONArray("future").length())
        assertEquals("18446744073709551615", parsed.get("number").toString())
        fails { NativeProfileOverlayWitness.parseDocument(raw) }
        fails { NativeProfileOverlayWitness.parseAccountDocument(b("{\"vortx\":{\"byProfile\":{\"${scope.ownerProfileID}\":{\"future\":$large}}}}")) }
    }
    @Test fun sourceReplayDerivesMovieMembershipAndProgressFromOriginalBytes() {
        val raw = source("[{\"_id\":\"opaque\",\"type\":\"movie\",\"name\":\"Film\",\"state\":{\"timeOffset\":1234,\"duration\":5000,\"lastWatched\":\"2026-01-01T00:00:00.125Z\",\"flaggedWatched\":1}}]")
        val archive = archive(raw); val authority = Authority()
        val evidence = OHJson.Obj(NativeOwnerHistorySources.replay(archive, scope, scope.ownerProfileID, "owner-uid", authority))
        assertEquals(OHJson.sha(raw), evidence.text("sourceDocumentSha256")); assertEquals(OHJson.sha(archive), evidence.text("sourceArchiveSha256"))
        val watch = OHJson.Obj(OHJson.array(evidence.raw("watches")).single())
        assertEquals("opaque", watch.text("metaId")); assertEquals(1234L, OHJson.integer(watch.raw("positionMs")))
        assertEquals("true", OHJson.utf8(watch.raw("watched"))); assertTrue(authority.checks > 2)
        for (title in listOf("Interstellar", "[REC] 2")) {
            val named = source("""[{"_id":"opaque","type":"movie","name":"$title"}]""")
            val replayed = OHJson.Obj(NativeOwnerHistorySources.replay(archive(named), scope, scope.ownerProfileID, "owner-uid", Authority()))
            assertEquals(OHJson.sha(named), replayed.text("sourceDocumentSha256"))
            assertEquals(title, OHJson.Obj(OHJson.array(replayed.obj("library").raw("items")).single()).text("name"))
        }
    }
    @Test fun removedSourceDoesNotInventMembershipTombstone() {
        val evidence = OHJson.Obj(NativeOwnerHistorySources.replay(archive(source("[{\"_id\":\"saved\",\"type\":\"movie\",\"removed\":true}]")), scope, scope.ownerProfileID, "owner-uid", Authority()))
        assertTrue(OHJson.array(evidence.obj("library").raw("items")).isEmpty())
        assertTrue(OHJson.array(evidence.obj("library").raw("intents")).isEmpty())
    }
    @Test fun sourcePrivacyAndRetirementCannotBecomeReceipt() {
        for (extra in listOf("\"secretKey\":\"x\"", "\"futureCredentials\":{}", "\"nativeProviderCredentials\":{}", "\"nested\":\"{bad\"")) {
            fails { NativeOwnerHistorySources.replay(archive(source("[{\"_id\":\"x\",\"type\":\"movie\",$extra}]")), scope, scope.ownerProfileID, "owner-uid", Authority()) }
        }
        val authority = Authority().also { it.active = false }
        fails { NativeOwnerHistorySources.replay(archive(source("[]")), scope, scope.ownerProfileID, "owner-uid", authority) }
        val fixture = Fixture()
        val candidate = fixture.owner.candidate(fixture.owner.capture(target, fixture.authority), fixture.transaction)
        try {
            val host = b("""{"vortx":{"roster":[{"id":"${scope.ownerProfileID}","name":"Independent","isOwner":true}],"library":[{"id":"tt0816692","type":"movie","name":"Interstellar"}]}}""")
            candidate.replaceHostArchive(mapOf("hostDocument" to host, "excludedCredentialPaths" to b("[]")))
            candidate.replaceHostArchive(mapOf("hostDocument" to host, "excludedCredentialPaths" to b("""["/token","held:/settings/key"]""")))
            fails { candidate.replaceHostArchive(mapOf("excludedCredentialPaths" to b("""[{"token":"fixture"}]"""))) }
            fails { candidate.replaceHostArchive(mapOf("excludedCredentialPaths" to b("""["token"]"""))) }
            fails { candidate.replaceHostArchive(mapOf("hostDocument" to b("""{"token":"fixture"}"""))) }
            fails { candidate.replaceHostArchive(mapOf("hostDocument" to host, "legacyImportMaterial" to b("""{"token":"fixture"}"""))) }
        } finally { assertTrue(candidate.close()); assertTrue(fixture.owner.close()) }
    }
    @Test fun pendingRecordCannotAcquireNewBindingOnUnion() {
        fun local(binding: Int): ByteArray {
            val pending = OHJson.Obj().set("schemaVersion", b("1")).set("kind", OHJson.quote("vortx.owner-history.pending/1"))
                .set("sourceDocumentBase64", OHJson.quote(OHJson.b64(source("[]")))).set("metadataEvidenceBase64", b("[]"))
                .set("metadataPendingBase64", b("[]")).set("heldProjectionKinds", b("[]")).encoded()
            val record = OHJson.Obj().set("archiveBase64", OHJson.quote(OHJson.b64(pending))).set("capturedBinding", b("{\"revision\":$binding}")).encoded()
            return OHJson.Obj(NativeOwnerHistorySources.empty(scope).local()).set("pending", OHJson.Obj().set(OHJson.sha(pending), record).encoded()).encoded()
        }
        val first = NativeOwnerHistorySources.fromLocal(scope, local(1)); val second = NativeOwnerHistorySources.fromLocal(scope, local(2))
        fails { first.joining(second) }
        assertArrayEquals(first.local(), first.joining(NativeOwnerHistorySources.empty(scope)).local())
    }
    @Test fun exactDurableReadbackPrecedesNativeAcceptance() {
        val fixture = Fixture(); val c = fixture.owner.capture(target, fixture.authority)
        val candidate = fixture.owner.candidate(c, fixture.transaction)
        fixture.owner.commit(candidate, b("{}"))
        assertEquals(listOf("persist", "accept"), fixture.native.order)
        assertFalse(fixture.owner.requiresAuthenticatedReopen); assertTrue(fixture.owner.close())
    }
    @Test fun persistenceFailureHasNoNativeAcceptAndPoisonsOwner() {
        val fixture = Fixture(); fixture.failPersist = true
        val c = fixture.owner.capture(target, fixture.authority); val candidate = fixture.owner.candidate(c, fixture.transaction)
        fails { fixture.owner.commit(candidate, b("{}")) }
        assertEquals(listOf("persist"), fixture.native.order); assertTrue(fixture.owner.requiresAuthenticatedReopen)
        candidate.close(); fixture.owner.close()
    }
    @Test fun staleOriginalReadRefusesBeforePersistence() {
        val fixture = Fixture(); val capture = fixture.owner.capture(target, fixture.authority)
        fixture.authority.active = false
        fails { fixture.owner.candidate(capture, fixture.transaction) }
        assertTrue(fixture.native.order.isEmpty()); fixture.owner.close()
    }
    @Test fun explicitActionRejectionDoesNotCheckpointOrAcknowledge() {
        val fixture = Fixture(); val c = fixture.owner.capture(target, fixture.authority); val candidate = fixture.owner.candidate(c, fixture.transaction)
        assertEquals("false", OHJson.utf8(OHJson.Obj(candidate.dispatch(b("{\"type\":\"invalid\"}"), 1)).raw("ok")))
        assertTrue(fixture.native.order.isEmpty()); assertTrue(candidate.close()); assertTrue(fixture.owner.close())
    }
    @Test fun failedForkRetirementRemainsStickyAfterCurrentCloseSucceeds() {
        val fixture = Fixture(); val c = fixture.owner.capture(target, fixture.authority); val candidate = fixture.owner.candidate(c, fixture.transaction)
        fixture.native.failCloseHandle = 2
        assertFalse(candidate.close()); assertTrue(fixture.owner.requiresAuthenticatedReopen)
        assertFalse(fixture.owner.close()) // Current handle success cannot erase orphaned child.
    }
    @Test fun stagedPlaybackProofIsSameTargetAndNeverPublished() {
        val fixture = Fixture(); val c = fixture.owner.capture(target, fixture.authority)
        val candidate = fixture.owner.candidate(c, fixture.transaction)
        val query = OHJson.Obj().set("kind", OHJson.quote("profile_playback")).set("profileId", OHJson.quote(scope.ownerProfileID))
        assertEquals(scope.ownerProfileID, OHJson.Obj(candidate.resolve(query.encoded())).text("profileId"))
        fails { candidate.resolve(query.set("profileId", OHJson.quote("22222222-2222-4222-8222-222222222222")).encoded()) }
        assertTrue(fixture.native.order.isEmpty()); assertTrue(candidate.close()); assertTrue(fixture.owner.close())
    }

    @Test fun keyedCapabilityArmsBeforeMutationAndKeepsOriginalDurableOrder() {
        val fixture = Fixture(formats = b("[\"keyed_rows/1\"]"), acceptsDispatch = true)
        val capture = fixture.owner.capture(target, fixture.authority)
        val candidate = fixture.owner.candidate(capture, fixture.transaction)
        assertEquals(listOf("keyed_rows/1"), fixture.native.requests.filter { it.first == "checkpoint_delta" }.map { it.second })
        candidate.dispatch(b("{\"type\":\"get_state\"}"), 1)
        assertEquals("checkpoint_delta", fixture.native.requests.last().first)
        assertTrue(fixture.native.requests.indexOfFirst { it.first == "checkpoint_delta" } <
            fixture.native.requests.indexOfFirst { it.first == "dispatch" })
        assertTrue(fixture.native.requests.filter { it.first == "checkpoint_delta" }.all { it.second == "keyed_rows/1" })
        fixture.owner.commit(candidate, b("{}"))
        assertEquals(listOf("persist", "accept"), fixture.native.order)
        assertFalse(fixture.owner.requiresAuthenticatedReopen); assertTrue(fixture.owner.close())
    }
    @Test fun olderRuntimeGetsNoFormatAndNegotiatedRuntimeMayFallBackToCoarse() {
        for (formats in listOf(null, b("[\"future/2\"]"), b("[\"keyed_rows/1\"]"))) {
            val fixture = Fixture(formats = formats, acceptsDispatch = true)
            val capture = fixture.owner.capture(target, fixture.authority)
            val candidate = fixture.owner.candidate(capture, fixture.transaction)
            fixture.native.forceCoarse = true
            candidate.dispatch(b("{\"type\":\"get_state\"}"), 1)
            val requested = fixture.native.requests.filter { it.first == "checkpoint_delta" }
            if (formats == null || OHJson.utf8(formats).contains("future")) assertTrue(requested.all { it.second == null })
            else assertTrue(requested.all { it.second == "keyed_rows/1" })
            fixture.owner.commit(candidate, b("{}")); assertEquals(listOf("persist", "accept"), fixture.native.order)
            assertTrue(fixture.owner.close())
        }
    }
    @Test fun malformedRuntimeCapabilitiesAreRejectedAndFailedPersistCannotAcceptKeyed() {
        for (formats in listOf(b("null"), b("[1]"), b("[\"keyed_rows/1\",\"keyed_rows/1\"]"),
            OHJson.array(List(17) { OHJson.quote("format-$it") }))) {
            fails { Fixture(formats = formats) }
        }
        val fixture = Fixture(formats = b("[\"keyed_rows/1\"]"), acceptsDispatch = true)
        val capture = fixture.owner.capture(target, fixture.authority); val candidate = fixture.owner.candidate(capture, fixture.transaction)
        candidate.dispatch(b("{\"type\":\"get_state\"}"), 1); fixture.failPersist = true
        fails { fixture.owner.commit(candidate, b("{}")) }
        assertEquals(listOf("persist"), fixture.native.order); assertTrue(fixture.owner.requiresAuthenticatedReopen)
        candidate.close(); fixture.owner.close()
    }

    @Test fun preparedAccountAdmissionSeesActualCandidateAndCannotRewriteItsOwnedBytes() {
        val fixture = Fixture(); val capture = fixture.owner.capture(target, fixture.authority)
        val candidate = fixture.owner.candidate(capture, fixture.transaction)
        var observed: ByteArray? = null
        val accepted = fixture.owner.commitPrepared(candidate, b("{}"), NativePreparedAccountAdmission { raw, persist ->
            assertTrue(fixture.native.order.isEmpty())
            val account = NativeOwnerHistoryAccount(raw)
            assertArrayEquals(b("-0.0"), account.raw("future"))
            assertArrayEquals(b("{}"), account.raw("nativeHostPreferences"))
            observed = raw
            raw.fill(0) // The callback sees a copy, not the actual candidate's account/checkpoint.
            persist()
        })
        assertTrue(observed!!.all { it == 0.toByte() })
        assertArrayEquals(b("-0.0"), NativeOwnerHistoryAccount(accepted.accountBase).raw("future"))
        assertEquals(listOf("persist", "accept"), fixture.native.order)
        assertTrue(fixture.owner.close())
    }
    @Test fun preparedAccountRejectionAndLateCallbackNeverPersistOrAccept() {
        for (throwDuringAdmission in listOf(false, true)) {
        val fixture = Fixture(); val capture = fixture.owner.capture(target, fixture.authority)
        val candidate = fixture.owner.candidate(capture, fixture.transaction)
        var late: (() -> Unit)? = null
        fails { fixture.owner.commitPrepared(candidate, b("{}"), NativePreparedAccountAdmission { _, persist ->
            late = persist
            if (throwDuringAdmission) error("Synthetic precommit budget refusal")
        }) }
        fails { late!!() }
        assertTrue(fixture.native.order.isEmpty())
        assertFalse(fixture.owner.requiresAuthenticatedReopen)
        assertTrue(candidate.close()); assertTrue(fixture.owner.close())
        }
    }
    @Test fun preparedAccountCallbackCannotMoveToAnotherThreadOrReusePersistence() {
        val fixture = Fixture(); val capture = fixture.owner.capture(target, fixture.authority)
        val candidate = fixture.owner.candidate(capture, fixture.transaction)
        var crossThread: Throwable? = null
        var worker: Thread? = null
        try {
            fixture.owner.commitPrepared(candidate, b("{}"), NativePreparedAccountAdmission { _, persist ->
                val thread = Thread { try { persist() } catch (error: Throwable) { crossThread = error } }
                thread.isDaemon = true; worker = thread
                thread.start(); thread.join(2_000)
                assertFalse("Synthetic cross-thread refusal did not finish within two seconds", thread.isAlive)
                assertNotNull(crossThread)
                assertTrue(fixture.native.order.isEmpty())
                persist()
                fails { persist() }
            })
            assertEquals(listOf("persist", "accept"), fixture.native.order)
        } finally {
            worker?.takeIf { it.isAlive }?.let { thread -> thread.interrupt(); thread.join(1_000) }
            val candidateClosed = runCatching { candidate.accepted || candidate.close() }
            val ownerClosed = runCatching { fixture.owner.close() }
            assertTrue("Synthetic candidate cleanup failed", candidateClosed.getOrDefault(false))
            assertTrue("Synthetic owner cleanup failed", ownerClosed.getOrDefault(false))
            assertFalse("Synthetic callback worker survived bounded cleanup", worker?.isAlive == true)
        }
    }
    @Test fun preparedAccountRetainsOriginalFileAndAuthorityThroughAdmission() {
        for (failure in listOf("authority", "file", "budget")) for (swallow in listOf(false, true)) {
            val fixture = Fixture(); val capture = fixture.owner.capture(target, fixture.authority)
            var budgetCurrent = true
            val transaction = NativeOwnerHistoryCoordinator.Transaction(fixture.account, fixture.authority) {
                check(budgetCurrent) { "Synthetic changed precommit budget witness" }
                NativeOwnerHistoryAccount(it).validateBudget(true)
            }
            val candidate = fixture.owner.candidate(capture, transaction)
            fails { fixture.owner.commitPrepared(candidate, b("{}"), NativePreparedAccountAdmission { _, persist ->
                when (failure) {
                    "file" -> fixture.read = NativeCheckpointRead(fixture.read.plaintext, fixture.issuer, scope, 0, byteArrayOf(2))
                    "authority" -> fixture.authority.active = false
                    "budget" -> budgetCurrent = false
                }
                // Swallowing a failed callback must never make the coordinator return a false
                // accepted checkpoint merely because the callback was invoked.
                if (swallow) try { persist() } catch (_: Exception) { } else persist()
            }) }
            assertTrue(fixture.native.order.isEmpty())
            assertFalse(fixture.owner.requiresAuthenticatedReopen)
            fixture.authority.active = true
            candidate.close(); fixture.owner.close()
        }
    }

    private fun snapshot() = OHJson.Obj().set("roster", OHJson.Obj().set("profiles", OHJson.Obj().set(scope.ownerProfileID,
        b("{\"id\":\"${scope.ownerProfileID}\",\"owner\":true,\"deleted\":false,\"account\":{\"kind\":\"shared\"}}")).encoded()).encoded())
        .set("libraries", b("{}")).set("activeProfileId", OHJson.quote(scope.ownerProfileID))
        .set("nativeSync", b("{\"schemaVersion\":5,\"scope\":\"${scope.accountID}\",\"ownerProfileId\":\"${scope.ownerProfileID}\",\"profiles\":{},\"addons\":{},\"libraries\":{},\"watches\":{}}"))
    private fun fence(instance: String) = OHJson.Obj().set("scope", OHJson.quote(scope.accountID)).set("ownerProfileId", OHJson.quote(scope.ownerProfileID))
        .set("profileId", OHJson.quote(scope.ownerProfileID)).set("verifiedStreamingUid", OHJson.quote("owner-uid"))
        .set("binding", b("{\"account\":{\"kind\":\"shared\"},\"revision\":0,\"transactionId\":null}"))
        .set("instanceId", OHJson.quote(instance)).set("mutationGeneration", OHJson.quote("0")).set("sourceSetWitnessId", OHJson.quote("witness")).encoded()
    private fun source(rows: String) = OHJson.Obj().set("schemaVersion", b("1")).set("kind", OHJson.quote("vortx.owner-history.source/1"))
        .set("scope", OHJson.quote(scope.accountID)).set("ownerProfileId", OHJson.quote(scope.ownerProfileID)).set("profileId", OHJson.quote(scope.ownerProfileID))
        .set("verifiedStreamingUid", OHJson.quote("owner-uid")).set("libraryResponseBase64", OHJson.quote(OHJson.b64(b("{\"result\":$rows}"))))
        .set("addonsResponseBase64", OHJson.quote(OHJson.b64(b("{\"result\":{\"addons\":[]}}")))).encoded()
    private fun archive(source: ByteArray) = OHJson.Obj().set("schemaVersion", b("1")).set("kind", OHJson.quote("vortx.owner-history.archive/1"))
        .set("sourceDocumentBase64", OHJson.quote(OHJson.b64(source))).set("metadataEvidenceBase64", b("[]")).encoded()

    private inner class Fixture(unknownNative: ByteArray? = null, formats: ByteArray? = null, acceptsDispatch: Boolean = false) {
        private val initial = snapshot().also { root -> unknownNative?.let { raw ->
            val native = root.obj("nativeSync"); val unknown = OHJson.Obj(raw)
            unknown.keys.forEach { native.setFrom(unknown, it) }; root.set("nativeSync", native.encoded())
        } }
        val authority = Authority(); val issuer = Any(); val native = ProtocolFixture(formats, acceptsDispatch); var failPersist = false
        var read = NativeCheckpointRead(OHJson.utf8(initial.encoded()), issuer, scope, 0, byteArrayOf(0))
        val account = NativeOwnerHistoryAccount(OHJson.Obj().set("nativeSync", initial.raw("nativeSync")).set("future", b("-0.0")).encoded())
        val transaction = NativeOwnerHistoryCoordinator.Transaction(account, authority) { NativeOwnerHistoryAccount(it).validateBudget(true) }
        val owner = NativeOwnerHistoryCoordinator.open(scope, target,
            NativeOwnerHistoryCoordinator.Checkpoint(scope, initial.encoded(), b("{}"), NativeOwnerHistorySources.empty(scope).local(), account.encoded(), "owner-uid"),
            read, native, authority, { require(it === read) }, { expected, bytes ->
                require(expected === read); native.order += "persist"; check(!failPersist)
                NativeCheckpointRead(OHJson.utf8(bytes), issuer, scope, 1, byteArrayOf(1)).also { read = it }
            }, { NativeOwnerHistoryCoordinator.HostProjection(b("{}"), b("{}")) })
    }
    /** Scripted protocol receipts only; no copied kernel reducer or archive interpretation. */
    private inner class ProtocolFixture(private val formats: ByteArray? = null, private val acceptsDispatch: Boolean = false) : NativeOwnerHistoryBindings {
        val requests = mutableListOf<Pair<String, String?>>()
        private val generations = mutableMapOf<Long, Long>()
        private val journals = mutableMapOf<Long, MutableList<ByteArray>>()
        var forceCoarse = false
        var typedIncoming: ByteArray? = null
        var drops: ByteArray? = null
        var mergePurposes = listOf("session_merge_peer", "session_merge")
        var changedUnion = false
        private fun merged() = snapshot().also { state -> typedIncoming?.let { state.set("nativeSync", it) } }.encoded()
        var next = 1L; var failCloseHandle = -1L; val parents = mutableMapOf<Long, ByteArray?>(); val order = mutableListOf<String>()
        override fun canonicalize(evidence: ByteArray): ByteArray? = error("Unexpected canonicalizer in source-free fixture")
        override fun open(snapshot: ByteArray, verifier: NativeOwnerHistoryVerifier): Long {
            for (purpose in listOf("session_open_input", "session_open_normalized")) check(verifier.verify(OHJson.Obj().set("kind", OHJson.quote("full"))
                .set("check", OHJson.Obj().set("contract", OHJson.quote("vortx.owner-history-complete-archive/1")).set("purpose", OHJson.quote(purpose)).set("candidateState", snapshot).encoded()).encoded()))
            val handle = next++; parents[handle] = null; generations[handle] = 0; return handle
        }
        private fun lease(handle: Long, f: ByteArray, purpose: String) = OHJson.Obj().set("kind", OHJson.quote("lease"))
            .set("check", OHJson.Obj().set("contract", OHJson.quote("vortx.owner-history-session-lease/1")).set("purpose", OHJson.quote(purpose))
                .set("fence", f).set("preparedAgainst", parents[handle] ?: b("null")).encoded()).encoded()
        override fun fork(handle: Long, fence: ByteArray, verifier: NativeOwnerHistoryVerifier): Long {
            check(verifier.verify(lease(handle, fence, "fork")))
            val child = next++; parents[child] = fence.copyOf(); generations[child] = OHJson.Obj(fence).text("mutationGeneration").toLong(); return child
        }
        override fun request(handle: Long, json: ByteArray, now: Long, verifier: NativeOwnerHistoryVerifier): ByteArray {
            val r = OHJson.Obj(json); val kind = r.text("kind")
            val f = OHJson.Obj(fence(handle.toString())).set("mutationGeneration", OHJson.quote(generations.getValue(handle).toString())).encoded()
            requests += kind to r["format"]?.let(OHJson::text)
            check(verifier.verify(lease(handle, f, if (kind == "accept") "checkpoint_accepted" else kind)))
            return when (kind) {
                "merge" -> {
                    for (purpose in mergePurposes) {
                        val receipt = OHJson.Obj().set("contract", OHJson.quote("vortx.owner-history-complete-archive/1"))
                            .set("purpose", OHJson.quote(purpose)).set("candidateState", merged())
                        if (purpose == "session_merge_peer") {
                            receipt.set("peer", r.raw("peer")).set("incomingNative", typedIncoming ?: r.raw("document"))
                            drops?.let { receipt.set("droppedGenreFacts", it) }
                        } else if (changedUnion) receipt.set("candidateState", snapshot().encoded())
                        check(verifier.verify(OHJson.Obj().set("kind", OHJson.quote("full")).set("check", receipt.encoded()).encoded()))
                    }
                    OHJson.Obj().set("kind", OHJson.quote("source_candidate")).set("instanceId", OHJson.quote(handle.toString()))
                        .set("mutationGeneration", OHJson.quote("0")).set("sourceSetWitnessId", OHJson.quote("witness"))
                        .set("activeTarget", OHJson.Obj().set("profileId", OHJson.quote(scope.ownerProfileID))
                            .set("binding", OHJson.Obj(f).raw("binding")).encoded()).encoded()
                }
                "checkpoint" -> OHJson.Obj().set("kind", OHJson.quote("checkpoint")).set("fence", f)
                    .set("state", merged()).set("durableAck", b("false"))
                    .set("requiresCompleteArchiveEnvelope", b("true")).encoded()
                "capture" -> OHJson.Obj().set("kind", OHJson.quote("capture")).set("fence", f).set("advertise", b("false")).also { reply ->
                    formats?.let { reply.set("checkpointDeltaFormats", it) }
                }.encoded()
                "checkpoint_delta" -> {
                    val reply = OHJson.Obj().set("kind", OHJson.quote(kind)).set("fence", f).set("preparedAgainst", requireNotNull(parents[handle]))
                        .set("reuseExactOwnerHistoryFromWitness", OHJson.quote("witness"))
                        .set("durableAck", b("false")).set("requiresCompleteArchiveEnvelope", b("true"))
                    if (r["format"] != null && !forceCoarse) {
                        require(r.text("format") == "keyed_rows/1")
                        reply.set("deltaEncoding", OHJson.quote("keyed_rows/1"))
                            .set("keyedStateSteps", OHJson.array(journals.getOrPut(handle) { mutableListOf() }))
                    } else reply.set("delta", b("{}"))
                    reply.encoded()
                }
                "accept" -> { order += "accept"; parents[handle] = null; OHJson.Obj().set("kind", OHJson.quote("accepted")).set("fence", f).set("durableAck", b("false")).encoded() }
                "dispatch" -> if (!acceptsDispatch) OHJson.Obj().set("kind", OHJson.quote("action_rejected")).set("fence", f).set("preparedAgainst", requireNotNull(parents[handle]))
                    .set("reason", OHJson.quote("native_action_rejected")).set("durableAck", b("false")).set("advertise", b("false")).encoded()
                else {
                    val previous = generations.getValue(handle); generations[handle] = previous + 1
                    journals[handle]?.add(OHJson.Obj().set("baseGeneration", OHJson.quote(previous.toString()))
                        .set("revision", OHJson.quote((previous + 1).toString())).set("edits", b("{\"libraries\":{},\"nativeWatches\":{},\"slotWatches\":{}}")).encoded())
                    OHJson.Obj().set("kind", OHJson.quote("dispatched")).set("instanceId", OHJson.quote(handle.toString()))
                        .set("mutationGeneration", OHJson.quote((previous + 1).toString())).set("sourceSetWitnessId", OHJson.quote("witness"))
                        .set("events", b("[]")).set("durableAck", b("false"))
                        .set("activeTarget", OHJson.Obj().set("profileId", OHJson.quote(scope.ownerProfileID))
                            .set("binding", OHJson.Obj(f).raw("binding")).encoded()).encoded()
                }
                "resolve_candidate" -> OHJson.Obj().set("kind", OHJson.quote("resolved_candidate")).set("fence", f)
                    .set("result", r.raw("request")).set("durableAck", b("false")).set("advertise", b("false")).encoded()
                else -> error("Unexpected scripted request")
            }
        }
        override fun close(handle: Long) = handle != failCloseHandle
    }
}
