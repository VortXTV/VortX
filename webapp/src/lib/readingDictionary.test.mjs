import test from "node:test";
import assert from "node:assert/strict";
import { readWords, pronunciationList, secondTimeline } from "./readingDictionary.ts";

test("Mandarin phrase readings prefer the longest local word and never guess unresolved heteronyms", () => {
  const { line, words } = readWords("银行 行走 行 重新 重量 重 长大 长江 长 音樂 快樂 樂 龘 𠮷");
  assert.match(line, /yín háng xíng zǒu 行 chóng xīn zhòng liàng 重 zhǎng dà cháng jiāng 长 yīn yuè kuài lè 樂 龘 𠮷/);
  assert.ok(words.find(row => row.word === "行" && !row.pinyin));
  assert.equal(words.filter(row => row.word === "行").length, 1);
  const own = pronunciationList("你好\tni3 hao3\n你好呀\tni3 hao3 ya5\tgreeting");
  assert.deepEqual(readWords("你好呀", own).words, [{ word: "你好呀", pinyin: "nǐ hǎo ya", meaning: "greeting" }]);
  assert.equal(readWords("你好，世界！").line, "nǐ hǎo，shì jiè！");
  assert.equal(readWords("hello").line, "");
});

test("numbered, marked, neutral and umlaut pinyin use the right tone vowel", () => {
  const dictionary = pronunciationList("耳\ter3\n欧\tou1\n流\tliu2\n归\tgui1\n对\tdui4\n绿\tlu:4\n女\tnv3\n好\thǎo\n的\tde5");
  assert.equal(readWords("耳欧流归对绿女好的", dictionary).line, "ěr ōu liú guī duì lǜ nǚ hǎo de");
  for (const text of ["", "耳\te7", "嗯\tx1", "绿\tlun44", "的\tde5\tbad\u202e", "哈\tfoo2", "你\tni3 ni3", "我\two3\tme\textra",
    "啊\tà3", "啊\táá", "我\two3\n我\two3", "好\thao3\t" + "x".repeat(101)]) {
    assert.equal(pronunciationList(text), null, text);
  }
});

test("timeline handles overlap, gaps and backward seeks without changing cue objects", () => {
  const cues = Object.freeze([
    { startMs: 100, endMs: 3000, text: "A" },
    { startMs: 200, endMs: 300, text: "B" },
    { startMs: 300, endMs: 550, text: "C" },
    { startMs: 4000, endMs: 5000, text: "D" },
  ].map(Object.freeze));
  const at = secondTimeline(cues);
  assert.deepEqual(at(99), { text: "", next: 100 });
  assert.deepEqual(at(200), { text: "A\nB", next: 300 });
  assert.deepEqual(at(300), { text: "A\nC", next: 550 });
  assert.deepEqual(at(3000), { text: "", next: 4000 });
  assert.equal(at(5000).text, "");
  assert.equal(at(1800).text, "A");
});

test("large overlapping lines are bounded once, without cutting a supplementary character", () => {
  const text = "𠮷".repeat(300_000);
  const at = secondTimeline([{ startMs: 0, endMs: 9999, text },
    { startMs: 1, endMs: 2, text: "short" }]);
  assert.ok(at(1).text.length <= 1026);
  assert.match(at(1).text, /𠮷…\nshort$/);
});
