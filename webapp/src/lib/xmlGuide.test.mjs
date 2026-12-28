import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";

registerHooks({ resolve(specifier, context, next) {
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL)
    return { url: new URL(specifier + ".ts", context.parentURL).href, shortCircuit: true };
  return next(specifier, context);
} });
const { parseXmlGuide, preferredText, readGuideFile } = await import("./xmlGuide.ts");
const header = '<?xml version="1.0" encoding="UTF-8"?><tv generator-info-url="https://unused.invalid/">';
const channel = '<channel id="private.1"><display-name>Channel A</display-name><icon src="https://unused.invalid/art.png"/></channel>';
const slot = `<programme channel="private.1" start="20261025013000 +0100" stop="20261025013000 +0000">
  <title lang="en">Day &amp; night</title><title lang="pt">Dia</title><title lang="pt-BR">Amanhã</title>
  <desc lang="en"><![CDATA[<Strong> Light]]> &#38; dark</desc>
  <episode-num system="xmltv_ns">0.1.</episode-num>
</programme>`;
const xml = inner => header + channel + inner + "</tv>";

test("local XMLTV uses absolute instants over the clock change, keeps all languages, drops links and raw identifiers", async () => {
  const bytes = new TextEncoder().encode(xml(slot));
  const [listing] = await readGuideFile({ size: bytes.length, arrayBuffer: async () => bytes.buffer });
  assert.match(listing.key, /^xml\.[0-9a-f]{64}$/);
  assert.equal(preferredText(listing.names, ""), "Channel A");
  const [show] = listing.shows;
  assert.equal(show.start, Date.parse("2026-10-25T00:30:00Z"));
  assert.equal(show.end - show.start, 3600000);
  assert.equal(preferredText(show.titles, "pt-br"), "Amanhã");
  assert.equal(preferredText(show.titles, "pt-PT"), "Dia");
  assert.equal(preferredText(show.titles, "fr"), "Day & night");
  assert.equal(preferredText(show.descriptions, ""), "<Strong> Light & dark");
  assert.doesNotMatch(JSON.stringify(listing), /unused|private\.1|\.png|xmltv_ns/);
});

test("XMLTV collapses exact copies alone, preserving ambiguous slots and independently timed repeats", () => {
  const [listing] = parseXmlGuide(xml(slot + slot + slot.replace("0.1.", "0.2.") +
    slot.replace("Day", "Sun") + slot.replace("013000 +0000", "023000 +0000")));
  assert.equal(listing.shows.length, 4);
  assert.equal(listing.shows[3].end - listing.shows[0].end, 3600000);
});

test("local import refuses external declarations, unbounded, unzoned, missing, malformed or conflicting data", async () => {
  let read = false;
  await assert.rejects(readGuideFile({ size: 1048577, arrayBuffer() { read = true; } }));
  assert.equal(read, false);
  await assert.rejects(readGuideFile({ size: 2, arrayBuffer: async () => new Uint8Array([0xff, 0xff]).buffer }));
  for (const bad of [
    "", "<tv/>", xml(slot).slice(0, -1), xml(slot) + "<tv/>", xml(channel + slot),
    '<!DOCTYPE tv SYSTEM "https://unused.invalid/">' + xml(slot),
    xml('<!ENTITY x "remote">' + slot), xml('<?xml-stylesheet href="https://unused.invalid/"?>' + slot),
    xml(slot.replace("Day", "&external;")), xml(slot.replace("Day", "&#0;")), xml(slot.replace("Day", "&")),
    xml(slot.replace("private.1", "missing")), xml(slot.replace("channel=", 'channel="other" channel=')),
    xml(slot.replace(" +0100", "")), xml(slot.replace(" +0100", " +1460")),
    xml(slot.replace("20261025", "20260230")), xml(slot.replace(" +0100", " -0100")),
    xml(slot.replace("</title>", "</desc>")), xml(slot.replace("Day", "data:text/plain,private")),
    xml(slot.replace("Day", "https://unused.invalid/")), xml(slot.replace("Day", "x".repeat(1025))),
    xml(slot.replace("Day", "<nested>".repeat(32) + "join" + "</nested>".repeat(32))),
    xml(slot.replace("Day", "<x " + 'a="1" '.repeat(100) + "/>")), xml(slot.repeat(5000)),
    xml(" ".repeat(1048577) + slot),
  ]) assert.throws(() => parseXmlGuide(bad), bad.slice(0, 64));
});

test("XMLTV retains the category decision only and an explicit news category still vetoes a sports tag", () => {
  const classify = categories => parseXmlGuide(xml(slot.replace("</programme>",
    categories.map(name => "<category>" + name + "</category>").join("") + "</programme>")))[0].shows[0];
  const sport = classify(["Sports"]);
  assert.equal(sport.event, true);
  assert.doesNotMatch(JSON.stringify(sport), /Sports/);
  assert.equal(classify(["Sports", "News"]).event, false);
  assert.equal(classify(["News", "Sports"]).event, false);
  assert.equal(classify(["Entertainment"]).event, undefined);
});
