package com.vortx.android.player.mpv

import com.vortx.android.model.Playable
import com.vortx.android.player.MountedAudioVerdict
import com.vortx.android.player.PlayerMountAdmission
import com.vortx.android.player.PlayerState
import com.vortx.android.player.PlaybackStartupEvidence
import com.vortx.android.player.inheritedAudioDecision
import com.vortx.android.player.DolbyVisionInput
import com.vortx.android.player.PlaybackAudioIntent
import org.junit.Assert.*
import org.junit.Test

class MpvTrackSnapshotTest {
    @Test fun onlyExplicitlyInternalAudioIsSelectableBeforePlayback() {
        val tracks = requireNotNull(parseMpvTrackSnapshot("""[
          {"id":1,"type":"audio","lang":"ja","selected":true,"external":false},
          {"id":2,"type":"audio","lang":"en","selected":true,"external":true},
          {"id":3,"type":"audio","lang":"de","selected":true},
          {"id":4,"type":"audio","lang":"es","selected":true,"external":"false"},
          {"id":5,"type":"audio","lang":"fr","selected":false,"external":false},
          {"id":6,"type":"sub","lang":"it","selected":true,"external":false}
        ]"""))
        assertEquals(listOf(true, false, false, false, true), tracks.audio.map { it.fileAudio })
        assertFalse(tracks.subtitles.single().fileAudio)
    }

    @Test fun aHandoffCanChooseAnotherInternalMpvTrackBeforeConfirmingItAsPlayed() {
        val hdmi = com.vortx.android.player.audio.AudioRoute(com.vortx.android.player.audio.AudioRouteKind.HDMI, 8)
        fun row(id: Int, language: String, flags: String = "", external: Boolean = false): String {
            val selected = id == 1
            return """{"type":"audio","id":$id,"lang":"$language","external":$external,"selected":$selected$flags}"""
        }
        fun tracks(vararg rows: String) = requireNotNull(parseMpvTrackSnapshot(rows.joinToString(",", "[", "]"))).audio
        val english = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN, requireDecodedMain = true)
        for (only in listOf(true, false)) {
            fun choose(intent: PlaybackAudioIntent, vararg rows: String): Int? {
                val all = tracks(*rows)
                val decision = inheritedAudioDecision(intent.copy(allowOtherMain = !only), all)
                val target = com.vortx.android.player.audio.AudioTrackFidelity.refine(decision.matches,
                    decision.matches.firstOrNull()?.id, emptyList(), hdmi)
                if (target != null) {
                    val selected = all.map { it.copy(selected = it.id == target) }
                    assertEquals(MountedAudioVerdict.ACCEPTED,
                        inheritedAudioDecision(intent.copy(allowOtherMain = !only), selected).verdict)
                }
                return target
            }
            assertEquals(3, choose(english, row(1, "jpn"), row(2, "eng", external = true), row(3, "eng")))
            assertEquals(2, choose(english, row(1, "eng", ""","commentary":true"""), row(2, "eng")))
            assertEquals(2, choose(english, row(1, "eng", ""","demux-channel-count":2"""),
                row(2, "eng", ""","demux-channel-count":6""")))
            assertEquals(3, choose(english.copy(language = "pt", variant = "pt-BR"),
                row(1, "eng"), row(2, "pt-PT"), row(3, "pt-BR")))
            assertEquals(if (only) null else 1, choose(english, row(1, "ja"), row(2, "en", external = true)))
        }
        val pending = tracks(row(1, "ja"), row(2, "en"))
        assertEquals(MountedAudioVerdict.WRONG, inheritedAudioDecision(english, pending).verdict)
        assertFalse(tracks(row(1, "en").replace("\"selected\":true", "\"selected\":\"true\"")).single().selected)
    }

    @Test fun aSelectedInternalMainTrackWithoutALanguageCanOpenAVerifiedEpisode() {
        fun audio(fields: String) = requireNotNull(parseMpvTrackSnapshot(
            """[{"id":1,"type":"audio","selected":true,"external":false$fields}]""")).audio
        val intent = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN, requireDecodedMain = true)
        val clip = Playable("https://media.invalid/episode", "Example", watchPartyVideoId = "series:1:2",
            mountIdentity = Any(), inheritedAudioIntent = intent, bingeMeasuredHeight = 1080)
        for (fields in listOf("", ",\"lang\":null", ",\"lang\":\"\"", ",\"lang\":\"und\"")) {
            val tracks = audio(fields)
            assertTrue(tracks.single().fileAudio)
            val decision = inheritedAudioDecision(intent, tracks)
            assertEquals(MountedAudioVerdict.ACCEPTED, decision.verdict)
            val frame = PlayerState(audioTracks = tracks, startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)
            val admission = PlayerMountAdmission(clip, false, androidx.compose.runtime.mutableStateOf(null))
            val engine = Any()
            assertTrue(admission.initialMute(false))
            admission.pendingPicture = false
            admission.audio = decision.verdict
            admission.checkedAudio(engine, tracks)
            assertTrue(admission.decoded(frame))
            assertTrue(admission.reveal(engine, frame, false, false) { assertFalse(it) })
            assertFalse(admission.pending.value)
        }
        assertFalse(audio(""","lang":42""").single().fileAudio)
        assertEquals(MountedAudioVerdict.WRONG, inheritedAudioDecision(intent, audio(""","lang":"fr"""")).verdict)
        assertEquals(MountedAudioVerdict.UNVERIFIED, inheritedAudioDecision(intent, audio(""","commentary":true""")).verdict)
    }

    @Test fun onlyUniqueSelectedVideoCanReportThePublicDolbyVisionProfileAndLevel() {
        val active = """{"id":7,"type":"video","selected":true,"dolby-vision-profile":7,"dolby-vision-level":6}"""
        val other = """{"id":8,"type":"video","selected":false,"dolby-vision-profile":8,"dolby-vision-level":9}"""
        val audio = """{"id":7,"type":"audio","selected":true}"""
        fun declaration(rows: String, vid: Int? = 7) =
            requireNotNull(parseMpvTrackSnapshot("[$rows]", vid)).dolbyVision
        assertEquals(DolbyVisionInput(7, 6), declaration("$other,$active,$audio"))
        assertEquals(DolbyVisionInput(7, 6), declaration("$audio,$active,$other"))
        assertNull(declaration(active, null))
        assertNull(declaration(active, 8))
        assertNull(declaration("$active,$active"))
        assertNull(declaration("$active," + other.replace("\"id\":8", "\"id\":7")))
        assertNull(declaration("$active," + other.replace("false", "true")))
        assertNull(declaration(active.replace("true", "false")))
        assertNull(declaration(active.replace("true", "\"true\"")))
        assertNull(declaration(active.replace("\"id\":7", "\"id\":7.1")))
        assertNull(declaration(active.replace("profile\":7", "profile\":\"7\"")))
        assertNull(declaration(active.replace("level\":6", "level\":6.1")))
        assertNull(declaration(active.replace("level\":6", "level\":0")))
        assertNull(declaration(active.replace("profile\":7", "profile\":99")))
        assertNull(declaration(active.replace("true", "true,\"albumart\":true")))
        assertNull(declaration(active.replace("true", "true,\"image\":true")))
        assertNull(declaration("""{"type":"video","id":7,"selected":true,"title":"DV 7.6 FEL","codec":"dvhe.07.06"}"""))
    }

    @Test fun declarationLimitDoesNotRemoveAnExistingAudioOrSubtitleChoice() {
        val video = """{"id":7,"type":"video","selected":true,"dolby-vision-profile":7,"dolby-vision-level":6}"""
        val caption = """{"id":1,"type":"sub","selected":true}"""
        val other = """{"id":1,"type":"audio","selected":true}"""
        val rows = requireNotNull(parseMpvTrackSnapshot("[$video,$caption,$other]" + " ".repeat(1024 * 1024), 7))
        assertNull(rows.dolbyVision)
        assertTrue(rows.audio.single().selected)
        assertTrue(rows.subtitles.single().selected)
    }

    @Test fun explicitDescriptionCarriesAcrossReorderedIdsWithoutGuessingFromTheLabel() {
        val tracks = requireNotNull(parseMpvTrackSnapshot("""[
          {"id":1,"type":"audio","title":"English","lang":"en","visual-impaired":true},
          {"id":2,"type":"audio","title":"English","lang":"en","selected":true},
          {"id":3,"type":"audio","title":"English","lang":"en","visual-impaired":"true"}
        ]""")).audio
        val choice = PlaybackAudioIntent.fromTrack(tracks.first())
        assertEquals(PlaybackAudioIntent.Role.DESCRIPTION, choice.role)
        val next = tracks.reversed().map { it.copy(id = it.id + 20) }
        assertEquals(listOf(21), choice.matchingTracks(next).map { it.id })
    }

    @Test fun onlyExplicitFlagsIdentifyTheAudioAndCaptionRoles() {
        val rows = requireNotNull(parseMpvTrackSnapshot("""[
          {"id":1,"type":"audio","hearing-impaired":true,"default":true},
          {"id":2,"type":"sub","hearing-impaired":true,"visual-impaired":true},
          {"id":3,"type":"audio","selected":true,"title":"SDH","commentary":true},
          {"id":4,"type":"audio","default":1,"hearing-impaired":"true"}
        ]"""))
        val audio = rows.audio.first().disposition
        assertTrue(audio.hearingImpaired && audio.containerDefault)
        assertFalse(audio.sdh || audio.described)
        val sub = rows.subtitles.single().disposition
        assertTrue(sub.sdh)
        assertFalse(sub.hearingImpaired || sub.described)
        assertTrue(rows.audio[1].disposition.commentary)
        assertFalse(rows.audio[1].disposition.containerDefault)
        assertFalse(rows.audio[2].disposition.hearingImpaired || rows.audio[2].disposition.containerDefault)
    }

    @Test fun `invalid reads remain unknown rather than publishing empty tracks`() {
        for (json in listOf(null, "", "null", "{}", "[", "[null]", "[1]")) {
            assertNull("Unexpected authoritative snapshot for $json", parseMpvTrackSnapshot(json))
        }
        assertEquals(MpvTrackSnapshot(emptyList(), emptyList()), parseMpvTrackSnapshot("[]"))
    }

    @Test fun `malformed trailing entry never publishes a partial snapshot`() {
        assertNull(parseMpvTrackSnapshot("""[{"id":1,"type":"audio"},null]"""))
    }

    @Test fun `track metadata and forced subtitle disposition are retained`() {
        val result = requireNotNull(parseMpvTrackSnapshot("""[
          {"id":1,"type":"video"},
          {"id":2,"type":"audio","lang":"eng","selected":true,"demux-channel-count":6},
          {"id":3,"type":"sub","title":"Signs","forced":true}
        ]"""))
        assertEquals(1, result.audio.size)
        assertEquals("eng", result.audio.single().title)
        assertEquals(6, result.audio.single().channels)
        assertTrue(result.audio.single().selected)
        assertEquals("Signs", result.subtitles.single().title)
        assertTrue(result.subtitles.single().forced)
    }
}

class MpvSubtitleVariantListTest {
    @Test fun `timing variants add no row and keep the subtitle's own name`() {
        val ledger = com.vortx.android.player.subtitles.SubtitleMountLedger()
        ledger.record("addon:A", com.vortx.android.player.subtitles.SubtitleMountBase.Original, 3, 10)
        ledger.record("addon:A", com.vortx.android.player.subtitles.SubtitleMountBase.EngineCorrected, 4, 10)
        val snapshot = requireNotNull(parseMpvTrackSnapshot("""[
          {"id":1,"type":"sub","lang":"eng","title":"English"},
          {"id":3,"type":"sub","external":true,"title":"Addon English","lang":"eng"},
          {"id":4,"type":"sub","external":true,"selected":true}
        ]""")).hidingMountedVariants(ledger)
        assertEquals(listOf(1, 4), snapshot.subtitles.map { it.id })
        assertEquals("Addon English", snapshot.subtitles[1].title)
        assertTrue(snapshot.subtitles[1].selected)
        assertFalse(snapshot.subtitles.any { it.title == "sub 4" })
    }

    @Test fun `reference facts come from the reference track and unknown values stay unknown`() {
        val list = """[{"id":1,"type":"audio","lang":"eng"},{"id":2,"type":"sub","lang":"jpn","forced":false},
          {"id":3,"type":"sub","forced":true},{"id":4,"type":"sub","lang":"","forced":"yes"},{"id":5,"type":"sub"}]"""
        assertEquals("jpn" to false, mpvReferenceTrackFacts(list, 2))
        assertEquals(null to true, mpvReferenceTrackFacts(list, 3))
        assertEquals(null to null, mpvReferenceTrackFacts(list, 4))
        assertEquals(null to null, mpvReferenceTrackFacts(list, 5))
        assertEquals(null to null, mpvReferenceTrackFacts(list, 1))
        assertEquals(null to null, mpvReferenceTrackFacts(list, 9))
        assertEquals(null to null, mpvReferenceTrackFacts("not json", 2))
        assertEquals(null to null, mpvReferenceTrackFacts(null, 2))
    }
}

class MpvPrimarySubtitleVisibilityTest {
    // Writing `sid` mid-play makes mpv run a demuxer refresh-seek that discards the forward cache. Off and
    // turning the held track back on must be visibility-only writes.
    @Test fun `Off writes sub-visibility and never sid`() {
        assertEquals(listOf("sub-visibility" to "no"), mpvPrimarySubtitleWrites(currentSid = 3, track = null, visible = false))
    }

    @Test fun `On of the held track writes sub-visibility and never sid`() {
        assertEquals(listOf("sub-visibility" to "yes"), mpvPrimarySubtitleWrites(currentSid = 3, track = 3, visible = true))
    }

    @Test fun `a different embedded track is the only sid write`() {
        assertEquals(listOf("sid" to "5", "sub-visibility" to "yes"),
            mpvPrimarySubtitleWrites(currentSid = 3, track = 5, visible = true))
        assertEquals(listOf("sid" to "5", "sub-visibility" to "no"),
            mpvPrimarySubtitleWrites(currentSid = null, track = 5, visible = false))
    }

    @Test fun `a hidden primary is presented as Off while the secondary keeps its mark`() {
        val snapshot = MpvTrackSnapshot(emptyList(), listOf(
            com.vortx.android.player.PlayerTrack(1, "English", "eng", selected = true),
            com.vortx.android.player.PlayerTrack(2, "French", "fre", selected = true)))
        val hidden = snapshot.presentingPrimarySubtitle(primarySid = 1, visible = false)
        assertFalse(hidden.subtitles.first { it.id == 1 }.selected)
        assertTrue(hidden.subtitles.first { it.id == 2 }.selected)
        assertEquals(snapshot, snapshot.presentingPrimarySubtitle(primarySid = 1, visible = true))
    }
}
