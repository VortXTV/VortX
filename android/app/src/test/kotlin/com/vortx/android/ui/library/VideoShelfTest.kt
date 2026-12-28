package com.vortx.android.ui.library

import com.vortx.android.advisories.advisorySlot
import java.io.File
import org.junit.Assert.*
import org.junit.Test

class VideoShelfTest {
    private val id = "abcDE-12_34"
    private val channel = "UC" + "A_".repeat(11)
    private val playlist = "PL" + "a-".repeat(5)
    private val host = "https://www.youtube.com"
    private val watch = "$host/watch?v=$id"
    private val first get() = checkNotNull(SavedVideo.parse(id, "Walks"))
    private val empty get() = VideoShelf()

    @Test fun confirmedSignOutTargetsOnlyAccountShelfEntries() {
        val slot = checkNotNull(advisorySlot("account", 4, "profile", "parent"))
        val key = "$slot.videos.v1"
        assertTrue(VideoShelfAccess.isShelfKey(key))
        for (other in listOf(slot, "$slot.detail", "$slot.preshow", "other.videos.v1",
            "advisories.v1.anything.videos.v1", "$key.copy", "x$key")) {
            assertFalse(VideoShelfAccess.isShelfKey(other))
        }
        val app = File("src/main/kotlin/com/vortx/android/VortXApplication.kt").readText()
        val block = app.substringAfter("if (current is SessionOwnerSnapshot.SignedOutLocal) {")
            .substringBefore("val watchNextAccount")
        assertTrue("captureLocalLibraryMutationAdmission()" in block && "sessionOwnerSnapshot() == current" in block)
        assertTrue("VideoShelfAccess.isShelfKey(it)" in block)
    }

    @Test fun canonicalLinksRetainOnlyTheExplicitIdentifier() {
        for (raw in listOf(id, "$watch&si=discard&t=45s", "https://youtu.be/$id?feature=shared",
            "https://m.youtube.com/shorts/$id", "https://youtube.com/live/$id",
            "$host/watch?utm_source=share&v=$id")) {
            assertEquals(raw, watch, SavedVideo.parse(raw)?.url)
        }
        for (path in listOf("channel/$channel", "@Art._-7", "playlist?list=$playlist")) {
            assertEquals(path, "$host/$path", SavedVideo.parse("$host/$path" + if ('?' in path) "&si=discard" else "?si=discard")?.url)
        }
        val record = VideoShelf(listOf(checkNotNull(SavedVideo.parse("$watch&si=discard", "Поездка"))))
        assertFalse("discard" in record.encode() || "http" in record.encode())
        assertEquals(record, VideoShelf.decode(record.encode()))
    }

    @Test fun onlyExactHttpsRoutesAndCanonicalAsciiParametersEnterTheShelf() {
        for (bad in listOf("", id.drop(1), "${id}X", "\t$id", "$id\n", "$watch#", "$watch#t=3",
            "http://youtube.com/watch?v=$id", "https://music.youtube.com/watch?v=$id", "https://youtube.com.invalid/watch?v=$id",
            "https://www.youtube.com@invalid.example/watch?v=$id", "https://user@youtube.com/watch?v=$id",
            "https://youtube.com:443/watch?v=$id", "https://youtube.com\\@invalid.example/watch?v=$id",
            "https://youtu.be/$id/extra", "$host//watch?v=$id", "$host/embed/$id", "$host/live/../$id", "$host/watch?v=%41${id.drop(1)}",
            "$watch&v=$id", "$watch&V=$id", "$watch&list=$playlist", "$watch&%76=$id", "$watch&si=one&si=two",
            "$watch&si=abc=def", "$watch&", "$watch&odd=true", "$host/shorts/$id?v=$id", "$host/watch?list=$playlist",
            "$host/playlist?list=$playlist&list=$playlist", "$host/playlist?list=${playlist.dropLast(1)}", "$host/playlist?list=PL${"a".repeat(63)}",
            "$host/channel/${channel.dropLast(1)}", "$host/@ab", "$host/@${"z".repeat(31)}", "$host/@Сat", "$host/@abc/extra",
            "$host/watch?v=${id.dropLast(1)}４", "$watch&si=abc\rdef", "$watch&feature=shared%00", "$watch?x=1")) {
            assertNull(bad, SavedVideo.parse(bad))
        }
        for (label in listOf("x".repeat(81), "a\tb", "a\nb", "abc\u202e", "$watch", "www.example.invalid/path",
            "youtu.be/$id", "https://example.invalid", "x\ud800")) assertNull(label, SavedVideo.parse(id, label))
    }

    @Test fun queueReorderSearchAndRemovalKeepIndependentChannelsAndPlaylists() {
        val second = checkNotNull(SavedVideo.parse("abcDE-12_35", "Rivers"))
        val follow = checkNotNull(SavedVideo.parse("$host/@hills", "Walking club"))
        val list = checkNotNull(SavedVideo.parse("$host/playlist?list=$playlist"))
        val saved = VideoShelf(listOf(first, follow, second, list))
        assertEquals(listOf(first, follow), saved.search(" WALK "))
        assertEquals(listOf(follow), saved.search("hills"))
        assertEquals(listOf(second, follow, first, list), saved.move(first, 1).rows)
        assertEquals(saved, saved.move(second, 1))
        val queued = saved.queue(second)
        assertEquals(listOf(second.copy(queued = true)), queued.rows.filter { it.queued })
        assertEquals(saved.rows.toSet(), queued.queue(queued.rows.single { it.queued }).rows.toSet())
        val both = queued.queue(first)
        assertEquals(listOf(second.id, first.id), both.search("").filter { it.queued }.map { it.id })
        assertEquals(queued, queued.move(first, 1))
        assertEquals(saved, saved.queue(follow))
        assertEquals(VideoSection.CHANNELS, follow.section)
        assertEquals(VideoSection.PLAYLISTS, list.section)
        assertEquals(listOf(first, second, list), saved.remove(follow).rows)
        assertThrows(IllegalArgumentException::class.java) { VideoShelf(listOf(first, first.copy(label = "duplicate"))) }
    }

    @Test fun pinsStayInsideTheirSectionAndSurviveReload() {
        val second = first.copy(id = "abcDE-12_35", label = "River")
        val saved = VideoShelf(listOf(first, second))
        val pinned = saved.pin(second)
        assertEquals(listOf(second.id, first.id), pinned.search("").map { it.id })
        assertEquals(VideoSection.SAVED, pinned.search("").first().section)
        assertEquals(pinned, pinned.move(first, -1))
        assertEquals(saved, pinned.pin(pinned.rows.single { it.pinned }))
        assertEquals(pinned, VideoShelf.decode(pinned.encode()))
        assertNull(VideoShelf.decode(pinned.encode().replace("\t1\tRiver", "\t9\tRiver")))
    }

    @Test fun queuesIgnorePinsKeepArrivalOrderAndAllowExplicitMoves() {
        val second = first.copy(id = "abcDE-12_35")
        val saved = VideoShelf(listOf(first, second.copy(pinned = true)))
        val queue = saved.queue(first).queue(saved.rows[1])
        assertEquals(listOf(first.id, second.id), queue.search("").map { it.id })
        assertTrue(queue.rows.all { it.queued && !it.pinned })
        assertEquals(queue, queue.pin(queue.rows[1]))
        val legacy = queue.encode().replace("${second.id}\t1\t0", "${second.id}\t1\t1")
        assertNotEquals(queue.encode(), legacy)
        val restored = checkNotNull(VideoShelf.decode(legacy))
        assertEquals(queue, restored)
        val moved = restored.move(restored.rows[1], -1)
        assertEquals(listOf(second.id, first.id), moved.search("").map { it.id })
        assertEquals(queue, moved.move(moved.rows[0], 1))
    }

    @Test fun labelBoundariesAndSensitiveTextAreCheckedOnInputAndReload() {
        val encoded = VideoShelf(listOf(first)).encode()
        for (bad in listOf("toKEN=value", "PaSsWoRd   =anything", "Key\u00a0=x", "AUTH = value",
            "prefix<name", "name>", "File:one", "DATA:text", "javAScript:1", "Magnet:abc", "a/b", "a\\b",
            "wWw.domain", "a\u2028b", "a\u2029b", "name\t", "\nname", "a\uDB40\uDC01b", "🌱".repeat(41))) {
            assertNull(bad, SavedVideo.parse(id, bad))
            assertNull(bad, VideoShelf.decode(encoded.replace("Walks", bad)))
        }
        assertEquals("Walks", SavedVideo.parse(id, "  Walks  ")?.label)
        assertEquals("🌱".repeat(40), SavedVideo.parse(id, "🌱".repeat(40))?.label)
        assertEquals("The key to the garden", SavedVideo.parse(id, "The key to the garden")?.label)
    }

    @Test fun trackingAllowlistAndCasePolicyUseExactBoundaries() {
        for (key in listOf("si", "feature", "t", "start", "pp", "ab_channel", "utm_source", "utm_medium",
            "utm_campaign", "utm_term", "utm_content")) {
            val raw = "$watch&$key="
            assertEquals(watch, SavedVideo.parse(raw + "x")?.url)
            assertEquals(watch, SavedVideo.parse(raw + "A_-.".repeat(64))?.url)
            for (value in listOf("", "x".repeat(257), "ü", "x+", "x&$key=y")) assertNull(SavedVideo.parse(raw + value))
        }
        val base = "$watch&si=${"s".repeat(256)}&pp=${"p".repeat(256)}&feature=${"f".repeat(256)}&utm_term="
        val max = base.padEnd(1024, 'x')
        assertEquals(watch, SavedVideo.parse(max)?.url)
        assertNull(SavedVideo.parse(max + "x"))
        assertEquals(SavedVideo.parse("$host/@ABC")?.key, SavedVideo.parse("$host/@abc")?.key)
        assertNotEquals(SavedVideo.parse(id)?.key, SavedVideo.parse(id.lowercase())?.key)
        assertNotEquals(SavedVideo.parse("$host/channel/$channel")?.key, SavedVideo.parse("$host/channel/UC${"a_".repeat(11)}")?.key)
        assertNotEquals(SavedVideo.parse("$host/playlist?list=$playlist")?.key, SavedVideo.parse("$host/playlist?list=${playlist.uppercase()}")?.key)
    }

    @Test fun keyboardAndRemoteRetainSafeFocusAndRequireExplicitDeletion() {
        fun source(path: String) = File("src/main/kotlin/com/vortx/android/$path.kt").readText()
        val ui = source("ui/library/VideoShelfDialog")
        for (piece in listOf("if (!row.queued)", "show(VideoPage.Remove(null))", "show(VideoPage.Remove(it))",
            "is VideoPage.Remove ->", "playerSheetBackKeys(screen, ::back)", "InputMode.Keyboard",
            "trigger.requestFocus()", "focus.requestFocus()", "Modifier.focusRequester(trigger)")) assertTrue(piece, piece in ui)
        assertFalse("save(VideoShelf())" in ui.substringBefore("is VideoPage.Remove ->"))
        val form = source("ui/components/SingleLineFormField")
        for (key in listOf("DirectionUp", "DirectionDown", "DirectionCenter", "Enter")) assertTrue("Key.$key" in form)
        val actions = source("ui/library/SeriesMixDialog").substringAfter("internal fun MixAction(")
        assertTrue("TvFilterChip(" in actions && "else Chip(" in actions)
        assertTrue("Key.Escape" in source("player/PlayerSheetKeys"))
    }

    @Test fun badStorageCannotConvertAnArbitraryRowToAnOpenableLink() {
        val record = VideoShelf(listOf(checkNotNull(SavedVideo.parse("$host/@hills")))).encode()
        assertNull(VideoShelf.decode(record.replace("@hills", "@bad/route")))
        assertNull(VideoShelf.decode(record.replace("HANDLE", "VIDEO")))
        assertNull(VideoShelf.decode(record.replace("\t0\t", "\t1\t")))
        assertNull(VideoShelf.decode(record.replace("\t0\t", "\t9\t")))
        val full = VideoShelf((0 until VideoShelf.LIMIT).map { first.copy(id = it.toString().padStart(11, '0')) })
        assertEquals(full, VideoShelf.decode(full.encode()))
        assertNull(VideoShelf.decode(full.encode() + "\n" + VideoShelf(listOf(first)).encode()))
    }

    @Test fun invalidOrAmbiguousStoredRowsFailClosed() {
        val record = VideoShelf(listOf(first)).encode()
        for (bad in listOf("", "garbage", "$record\n$record", "$record\n", record.replace(id, "$id?evil"),
            record.replace("Walks", "$watch"), record.replace("Walks", "x".repeat(81)), record.replace("Walks", "a\tb"),
            record.replace("Walks", "x\u202e"), "q".repeat(65537))) assertNull(bad.take(30), VideoShelf.decode(bad))
        assertEquals(empty, VideoShelf.decode(null))
    }

    @Test fun viewerSwitchGenerationAndParentRebindingNeverReuseARowOrAnOpenAction() {
        val values = mutableMapOf<String, String>()
        var active = true
        var approved = true
        fun viewer(account: String = "a", generation: Long = 1, profile: String = "p", parent: String = "local") =
            VideoShelfAccess(checkNotNull(advisorySlot(account, generation, profile, parent)),
                { active }, { action -> approved && action() }, { values[it] }, { key, raw ->
                    if (raw == null) values.remove(key) else values[key] = raw
                })
        val own = viewer()
        val saved = VideoShelf(listOf(first))
        assertTrue(own.save(empty, saved))
        assertEquals(saved, viewer().read())
        assertEquals(watch, own.openLink(first))
        for (other in listOf(viewer("b"), viewer(generation = 2), viewer(profile = "q"), viewer(parent = "changed"))) {
            assertEquals(empty, other.read())
            assertNull(other.openLink(first))
            assertFalse(other.save(saved, empty))
        }
        assertFalse(own.save(empty, empty))
        approved = false
        assertNull(own.read())
        assertFalse(own.save(saved, empty))
        assertNull(own.openLink(first))
        approved = true
        active = false
        assertNull(own.read())
        assertNull(own.openLink(first))
        assertFalse(own.save(saved, empty))
        active = true
        assertEquals(1, values.size)
        values[values.keys.single()] = "corrupt"
        assertNull(own.read())
        assertNull(own.openLink(first))
        assertFalse(own.save(null, saved))
        assertTrue(own.save(null, empty))
        assertTrue(values.isEmpty())
    }

    @Test fun libraryHostsUseTheLocalAdultScopeAndTargetTheOfficialApplicationOnly() {
        fun source(path: String) = File("src/main/kotlin/com/vortx/android/ui/$path.kt").readText()
        for (path in listOf("screens/OtherScreens", "tv/TvLibraryScreen")) assertTrue(path, "VideoShelfButton(" in source(path))
        val ui = source("library/VideoShelfDialog")
        for (piece in listOf("rememberAdvisoryViewer()", "viewer.localScope", "captureLocalLibraryMutationAdmission()",
            "Intent.ACTION_VIEW", ".setPackage(", "com.google.android.youtube.tv", "openLink(", "TvAmbientBlocker()",
            "SingleLineFormField(", "SecureFlagPolicy.SecureOn")) assertTrue(piece, piece in ui)
        for (piece in listOf("rememberSaveable", "WebView", "loadUrl(", "resolvePlayback", "clipboardManager"))
            assertFalse(piece, piece in ui)
    }
}
