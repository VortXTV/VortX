import test from "node:test";
import assert from "node:assert/strict";
import { displayText, displayReaderText } from "./displayText.ts";

test("two bounded passes decode plain labels, handle breaks and retain other Unicode", () => {
  assert.equal(displayText("S&atilde;o &amp;amp; Fran&#231;ois &ndash; &#x1F4FA;"), "São & François – 📺");
  assert.equal(displayText("A&amp;amp;amp;B &unknown; &amp &ampx;"), "A&amp;B &unknown; &amp &ampx;");
  assert.equal(displayText("👩🏽‍🚀\r\nX&#10;Y&lt;br /&gt;Z\u2028🎥"), "👩🏽‍🚀\nX\nY\nZ\n🎥");
  assert.equal(displayText("A\u0000B\tC&#x85;D\u200bE\ufeffF"), "AB CDEF");
  assert.equal(displayText("<b>literal</b><br onload=x>&lt;img src=x&gt;"), "<b>literal</b><br onload=x><img src=x>");
  assert.equal(displayText("&#xD800; &#1114112; &#x110000;"), "&#xD800; &#1114112; &#x110000;");
  assert.equal(displayText(null), "");
});

test("trusted per-line isolates keep RTL labels and episode numbers separate", () => {
  const value = displayText("\u202eمرحبا S02E10 03:45\u2069\nעברית &#x202D;1080p");
  assert.deepEqual(value.split("\n"), ["\u2068مرحبا \u2066S02E10\u2069 \u206603:45\u2069\u2069",
    "\u2068עברית \u20661080p\u2069\u2069"]);
  assert.equal(displayText("\u2066abc\u2069\u202e\u200f\u061c"), "abc");
  assert.equal(displayText("García 👨‍👩‍👧‍👦"), "García 👨‍👩‍👧‍👦");
  assert.equal(displayText("العربية Café Cafe\u0301"), "\u2068العربية \u2066Café\u2069 \u2066Cafe\u0301\u2069\u2069");
});

test("flags remain legible without emoji fonts and pathological inputs stay bounded at scalar boundaries", () => {
  const regions = new Intl.DisplayNames(undefined, { type: "region" });
  assert.equal(displayText("🇬🇧 🇺🇸"), "[" + regions.of("GB") + "] [" + regions.of("US") + "]");
  const large = displayText("🕊".repeat(8192) + "overflow");
  assert.equal(large, "🕊".repeat(8192) + "…");
  assert.equal(displayText("a".repeat(8191) + "🏁"), "a".repeat(8191) + "🏁");
  assert.ok(displayText("🇬🇧".repeat(5000)).length < 20000);
  assert.equal(displayText("\ud800bad\udfff"), "�bad�");
});

test("only the expanded reader processes every block and joins entity, script and Unicode boundaries first", () => {
  const part = "x".repeat(8189);
  for (const suffix of ["&amp;lt;br&amp;gt;🌙", "👨‍👩‍👧‍👦🇬🇧", "&#x26;amp;", "عربي Café 10:30", "xx\r\nx", "xx📺"]) {
    const value = part + suffix + "z".repeat(10000);
    assert.equal(displayText(value).includes("zzzzzzzz"), false);
    assert.equal(displayReaderText(value).endsWith("…"), false);
    if (!suffix.includes("ع")) assert.equal(displayReaderText(value), part + displayText(suffix) + "z".repeat(10000));
    else assert.match(displayReaderText(value), /\u2066Café\u2069 \u206610:30z+\u2069\u2069$/);
  }
});
