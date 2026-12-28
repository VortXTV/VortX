package com.vortx.android.ui

import com.vortx.android.pairing.AddonPairingProtocol
import java.util.Locale
import org.junit.Assert.*
import org.junit.Test

class AddonDisplayLabelTest {
    @Test fun boundedEntitiesArePlainText() {
        assertEquals("Tom & Jerry’s Café… <b>➕</b> © ™ \"A\"",
            "Tom &amp;amp; Jerry&rsquo;s Caf&eacute;&hellip; &lt;b&gt;&#10133;&lt;/b&gt; &copy; &trade; &quot;A&quot;".displayLabel())
        assertEquals("&amp;", "&amp;amp;amp;".displayLabel())
        assertEquals("&link; &theory &#xD800; &#1114112; &#-1; &amp",
            "&link; &theory &#xD800; &#1114112; &#-1; &amp".displayLabel())
        assertEquals("<img src=x onerror=run()>", "&lt;img src=x onerror=run()&gt;".displayLabel())
        assertEquals("👩🏽‍🚀 e\u0301 年", "👩🏽‍🚀 e\u0301 &#x5E74;".displayLabel())
    }

    @Test fun controlsDoNotReorderTextOrSplitOneLineLabels() {
        val input = "\u202eA\u202c&#x2066;B\u2069\u0000\u0007\u008d\u200E\u061C\r\nC<br />D&amp;lt;br&amp;gt;E\tF"
        assertEquals("AB C D E F", input.displayLabel())
        assertEquals("AB\nC\nD\nE F", input.displayLabel(multiline = true))
        assertEquals("آب\u200cپ".let { "\u2068$it\u2069" }, "آب\u200cپ".displayLabel())
        val mixed = "الموسم 12 · S02E03: 4K\nפרק ٣:٤٠".displayLabel(multiline = true)
        assertTrue(mixed, "\u2066S02E03: 4K\u2069" in mixed || "\u206612 · S02E03: 4K\u2069" in mixed)
        assertTrue(mixed, "\u2066٣:٤٠\u2069" in mixed)
        assertTrue(mixed.lines().all { it.startsWith('\u2068') && it.endsWith('\u2069') })
        assertEquals(mixed.count { it == '\u2069' }, mixed.count { it == '\u2066' || it == '\u2068' })
        assertEquals("الموسم 12 · S02E03: 4K\nפרק ٣:٤٠", mixed.forSpeech())
    }

    @Test fun fullReaderKeepsTheEndInSeparateBalancedBlocks() {
        val prefix = "א".repeat(8190)
        for (edge in listOf("&amp;#39;" to "'", "👩🏽‍🚀" to "👩🏽‍🚀", "\r\n" to "\n", "🇨🇦" to "🇨🇦")) {
            val suffix = " Episode 12 ".repeat(1000) + "الختام"
            val blocks = (prefix + edge.first + suffix).readingBlocks()
            assertTrue(blocks.size > 1)
            assertTrue(blocks.all { it.length <= 8192 })
            val text = blocks.joinToString("") {
                val line = it.displayLabel(multiline = true, hasFlag = { true })
                assertEquals(line.count { c -> c == '\u2069' }, line.count { c -> c == '\u2068' || c == '\u2066' })
                line.forSpeech()
            }
            assertEquals(prefix + edge.second + suffix, text)
        }
    }

    @Test fun aBlockBoundaryNeverSplitsABreakOrDropsCharactersAfterRegionExpansion() {
        for (marker in listOf("<br />", "&amp;lt;br /&amp;gt;", "\r\n", "🇳🇱")) {
            for (cut in 1..marker.length) {
                val head = "L".repeat(8192 - cut)
                val tail = "Z".repeat(9000) + " نهاية"
                val shown = (head + marker + tail).readingBlocks().joinToString("") {
                    it.displayLabel(multiline = true, fullReader = true, locale = Locale.ENGLISH, hasFlag = { false }).forSpeech()
                }
                val expected = if (marker == "🇳🇱") "[Netherlands]" else "\n"
                assertEquals("$marker / $cut", head + expected + tail, shown)
            }
        }
    }

    @Test fun onlyUnsupportedRegionalPairsNeedFallback() {
        val text = "🇨🇦 🇫🇷 🇽🇽 ☕️"
        assertEquals("🇨🇦 [France] [XX] ☕️", text.displayLabel(locale = Locale.ENGLISH, hasFlag = { it == "🇨🇦" }))
        assertEquals(text, text.displayLabel(hasFlag = { true }))
        assertEquals("[Canada]", "&#x1f1e8;&#x1f1e6;".displayLabel(locale = Locale.ENGLISH, hasFlag = { false }))
    }

    @Test fun textBoundIsOnScalarsAndTheCommonPathReusesTheOriginal() {
        val plain = "A quiet title 2026"
        assertSame(plain, plain.displayLabel())
        val long = "🍂".repeat(8192) + "hidden"
        assertEquals("🍂".repeat(8192) + "…", long.displayLabel())
        assertEquals("&".repeat(8192) + "…", "&".repeat(1_000_000).displayLabel())
        assertEquals("Café", "Café".displayLabel())
        assertEquals("A\uFFFDB", "A\uD800B".displayLabel())
    }

    @Test fun identifiersAreNeverUsedAsDecodedActions() {
        val url = "https://content.invalid/personal/path?x=one&amp;token=hidden"
        assertEquals(url, url.displayLabel())
        assertEquals("film&amp;credits.mkv", "film&amp;credits.mkv".displayLabel())
        assertEquals("https&#58;//content.invalid", "https&#58;//content.invalid".displayLabel())
        assertTrue(isAddonWebPage(url))
        assertFalse(isAddonWebPage("intent://content.invalid/"))
        assertFalse(isAddonWebPage("https://user@host.invalid/"))
        assertFalse(isAddonWebPage("https:///untrusted"))
        assertFalse(storeRowKey(url).contains("token"))
        assertNotEquals(storeRowKey(url), storeRowKey(url.replace("&amp;", "&")))
        assertEquals("content.invalid", safeAddonHost(url))
        assertNull(safeAddonHost("bad host/secret"))
        assertEquals("content.invalid", safeAddonName(url, url))
        assertEquals("content.invalid", safeAddonName("https&#58;//sample.invalid/path", url))
        assertEquals("R&D $url", "R&amp;D $url".displayLabel())
        assertEquals("R&D https&#58;//sample.invalid/path", "R&amp;D https&#58;//sample.invalid/path".displayLabel())
        assertEquals("R&D sample&amp;credits.mkv", "R&amp;D sample&amp;credits.mkv".displayLabel())
        assertEquals("Safe & Sound", safeAddonName("Safe &amp; Sound", url))
        assertNull(safeAddonName("bad host/secret", "bad host/secret"))
    }

    @Test fun decodedValuesMustPassTheSameDisplayPolicy() {
        val safe: (String) -> Boolean = { "token=" !in it && "://" !in it }
        assertEquals("", "token&#61;demo".displayLabel(allowed = safe))
        assertEquals("", "https&#58;//private.invalid".displayLabel(allowed = safe))
        assertEquals("", "to\u202eken=demo".displayLabel(allowed = safe))
        assertEquals("A & B", "A &amp; B".displayLabel(allowed = safe))
    }

    @Test fun onlyACanonicalActiveRelayCanBeOfferedForOpen() {
        val host = AddonPairingProtocol.RELAY_BASE_URL
        val fake = "x".repeat(24)
        assertTrue(isPairingPage("$host/p#$fake"))
        assertTrue(isPairingPage("$host/p#$fake", fake))
        assertFalse(isPairingPage("$host/p#$fake", "b".repeat(24)))
        val now = 1_850_000_000_000L
        assertTrue(pairingExpired(now, now))
        assertTrue(pairingExpired(now / 1000, now))
        assertFalse(pairingExpired(now + 1, now))
        assertFalse(pairingExpired(now / 1000 + 1, now))
        assertFalse(pairingExpired(null, now))
        listOf("$host/p#short", "$host/p/$fake", "$host/p?key=x#$fake", "$host.invalid/p#$fake",
            "$host/p#%2f$fake", "$host/p#$fake\n", "$host@other.invalid/p#$fake",
            "http://add.vortx.tv/p#$fake", "https://other.invalid/p#$fake").forEach {
            assertFalse(isPairingPage(it))
        }
    }
}
