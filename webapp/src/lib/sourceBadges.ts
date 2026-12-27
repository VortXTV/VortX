// Only the drawing data from test/fixtures/source-badges-v1.json ships with the client.
// The fixture tests compare these definitions and replay the row, speech and colour vectors.
import data from "./sourceBadgeCatalogue.json" with { type: "json" };
import { escapeHtml } from "./dom";
import { accentById, type Settings } from "./settings";
import { STYLE, TINTS, readTints, type BadgeStyle } from "./sourceBadgeSettings";
import { palette, cachedPlate, type Plate } from "./sourceBadgeColours";
import type { SourceRowFacts } from "./streamRanking";
import { localBadgePack, type BadgePack, type BadgeCategory } from "./sourceBadgePack";
import { viewerLocal } from "./viewerLocal";

export { data as sourceBadgeData };

export function badgePackEditor(owner?: { id: string; nativeBinding?: string }) {
  const viewer = viewerLocal("source-badges");
  if (!viewer || (owner && (viewer.id !== owner.id || viewer.binding !== owner.nativeBinding))) return null;
  return localBadgePack(viewer);
}

export function packSettings(s: Settings, pack?: BadgePack | null): Settings {
  return pack ? { ...s, [STYLE]: pack.style, [TINTS]: JSON.stringify(pack.tints) } : s;
}

type Kind = "quality" | "pill" | "fact" | "cached";
type Part = { run: string; text: string } | { shape: string } | { group: Part[] };
type Definition = typeof data.badges[number];
type Fields = Record<string, string>;
interface Badge {
  badge: string; category: string; label: string; spoken: string; shortLabel: string | null;
  fields: Fields;
}
type Item = { badge: string; from: string } | { keep: string } | { capsule: "addon" | "torrent" };
const definitions = new Map(data.badges.map(item => [item.id, item]));
const lookup = data.lookup;

export function parsePath(d: string): [string, ...number[]][] | null {
  const tokens = d.split(" "), segments: [string, ...number[]][] = [];
  if (tokens[0] !== "M") return null;
  for (let i = 0; i < tokens.length; ) {
    const command = tokens[i++];
    const count = data.arity[command as keyof typeof data.arity];
    if (!Number.isInteger(count) || i + count > tokens.length) return null;
    const args = tokens.slice(i, i + count);
    if (!args.every(n => /^-?(?:0|[1-9]\d*)(?:\.\d+)?$/.test(n) && Number.isFinite(Number(n)))) return null;
    segments.push([command, ...args.map(Number)]);
    i += count;
  }
  return segments;
}

const shapes = new Map(Object.entries(data.shapes).map(([id, shape]) => {
  const [width, height] = data.layout.shapeSizes[shape.size as keyof typeof data.layout.shapeSizes];
  const paths = shape.paths.map(path => {
    const segments = parsePath(path.d);
    if (!segments) throw new Error("Invalid source badge path");
    const paint = "strokeWidth" in path
      ? `fill="none" stroke="currentColor" stroke-width="${path.strokeWidth}" stroke-linecap="${path.lineCap}" stroke-linejoin="${path.lineJoin}" stroke-miterlimit="${path.miterLimit}"`
      : 'fill="currentColor"';
    return `<path d="${segments.flat().join(" ")}" ${paint}></path>`;
  }).join("");
  return [id, `<svg aria-hidden="true" focusable="false" width="${width}em" height="${height}em" viewBox="0 0 ${shape.viewBox.join(" ")}">${paths}</svg>`];
}));

function match(table: Fields, key: string): string | undefined {
  return Object.prototype.hasOwnProperty.call(table, key) ? table[key] : undefined;
}
function substitute(text: string, fields: Fields): string {
  return text.replace(/\{(\w+)\}/g, (_, name) => fields[name] ?? "");
}

function resolved(def: Definition, fields: Fields): Badge {
  const suffix = fields.channels ? " " + fields.channels : "";
  return {
    badge: def.id, category: def.category, fields, label: substitute(def.label, fields) + suffix,
    shortLabel: def.shortLabel ? def.shortLabel + suffix : null, spoken: substitute(def.spoken, fields) + suffix,
  };
}

const patterns = Object.fromEntries(Object.entries(lookup.factPatterns).map(([id, pattern]) => [id, new RegExp("^" + pattern + "$")]));
export function resolveBadge(kind: Kind, from: string): Badge | null {
  let id: string | undefined;
  const fields: Fields = {};
  if (kind === "quality") {
    id = match(lookup.quality, from) ?? lookup.qualityFallback;
    fields.label = from;
  } else if (kind === "cached") {
    id = from === "showsCached on Android TV" ? "cached.instant" : "cached.cached";
  } else if (kind === "pill") {
    const channels = lookup.pillChannels.find(c => from.endsWith(" " + c));
    id = match(lookup.pills, channels ? from.slice(0, -channels.length - 1) : from);
    if (channels) {
      if (!id || !definitions.get(id)?.channels) return null;
      fields.channels = channels;
    }
  } else {
    id = match(lookup.facts, from);
    const size = from.match(patterns.size), seeders = from.match(patterns.seeders);
    if (size) {
      id = "size";
      fields.number = size[1];
      fields.unit = size[2];
      fields.unitWord = size[2] === "GB" ? "gigabytes" : "megabytes";
    } else if (seeders) {
      id = "seeders";
      fields.count = seeders[1];
      fields.word = seeders[2];
    } else if (!id && patterns.languages.test(from)) {
      id = "languages";
      fields.codes = from;
      const names = from.split(" ").map(code => match(data.languageNames, code.toLowerCase()) ?? code);
      fields.names = names.length > 1 ? names.slice(0, -1).join(", ") + " and " + names[names.length - 1] : names[0];
    }
  }
  const def = id ? definitions.get(id) : null;
  return def ? resolved(def, fields) : null;
}

export function classifyRow(facts: SourceRowFacts, torrent: boolean): { badges: Item[]; facts: Item[] } {
  const item = (kind: Kind, from: string): Item => {
    const value = resolveBadge(kind, from);
    return value ? { badge: value.badge, from } : { keep: from };
  };
  const badges: Item[] = [];
  if (facts.quality) badges.push(item("quality", facts.quality));
  badges.push({capsule: "addon"});
  if (torrent) badges.push({capsule: "torrent"});
  if (facts.showsCached) badges.push(item("cached", "showsCached"));
  badges.push(...facts.pills.map(pill => item("pill", pill)));
  return { badges, facts: facts.facts.map(fact => item("fact", fact)) };
}

function renderPart(part: Part, fields: Fields): string {
  if ("shape" in part) return shapes.get(part.shape) ?? "";
  if ("group" in part) return `<span class="sb-group">${part.group.map(p => renderPart(p, fields)).join("")}</span>`;
  const s = data.runStyles[part.run as keyof typeof data.runStyles];
  const style = `font-size:${s.size}em;font-weight:${s.weight};font-style:${s.italic ? "italic" : "normal"};` +
    `letter-spacing:${s.tracking / s.size}em;margin-inline:${s.leading / s.size}em ${s.trailing / s.size}em;top:${-s.rise / s.size}em`;
  return `<span class="sb-run sb-${part.run}" style="${style}">${escapeHtml(substitute(part.text, fields))}</span>`;
}

export function badgeMarkup(value: Badge, plate: Plate, hover?: Plate): string {
  const def = definitions.get(value.badge)!;
  const glyph = (parts: Part[]) => parts.map(part => renderPart(part, value.fields)).join("") +
    (value.fields.channels && def.channels ? renderPart(def.channels.part, value.fields) : "");
  const content = def.shortGlyph
    ? `<span class="sb-full">${glyph(def.glyph.parts)}</span><span class="sb-short">${glyph(def.shortGlyph.parts)}</span>`
    : glyph(def.glyph.parts);
  const style = `--sb-bg:${plate.plate};--sb-ink:${plate.ink};--sb-edge:${plate.edge}` +
    (hover ? `;--sb-hover:${hover.plate};--sb-hover-ink:${hover.ink}` : "");
  return `<span class="source-badge sb-${def.category}" data-badge="${def.id}" role="img" aria-label="${escapeHtml(value.spoken)}" style="${style}">${content}</span>`;
}

export function badgePainter(s: Settings, style: BadgeStyle = s[STYLE]) {
  const accent = accentById(s.accentID).base;
  const surfaces = s.background === "oled" ? data.surfaces.webOled : data.surfaces.warm;
  const colours = palette(style, accent, readTints(s[TINTS]), "dark", surfaces.webRest);
  const hover = cachedPlate(accent, surfaces.webHover);
  return (value: Badge) => badgeMarkup(value, colours[value.category], value.category === "cached" ? hover : undefined);
}

// Unknown text, warnings and cache evidence are outside the editable categories. Stable
// sorting preserves the source's order within each category (for example DV and HDR10).
function arrange<T>(values: T[], pack: BadgePack, category: (item: T) => string): T[] {
  const key = (item: T) => category(item) as BadgeCategory;
  return values.filter(item => !pack.hidden.includes(key(item)))
    .sort((a,b) => pack.order.indexOf(key(a)) - pack.order.indexOf(key(b)));
}

export function sourceBadgeRow(facts: SourceRowFacts, torrent: boolean, paint: ReturnType<typeof badgePainter> | undefined,
  addon: string, torrentCapsule: string, release: string, pack?: BadgePack | null) {
  const row = classifyRow(facts, torrent);
  const speech: string[] = [];
  function draw(item: Item, fact: boolean): string {
    if ("capsule" in item) return item.capsule === "addon" ? addon : torrentCapsule;
    if ("keep" in item) {
      speech.push(item.keep);
      return fact ? `<span>${escapeHtml(item.keep)}</span>` : `<span class="qtag">${escapeHtml(item.keep)}</span>`;
    }
    const kind = fact ? "fact" : item.badge.startsWith("quality.") ? "quality" : item.badge === "cached.cached" ? "cached" : "pill";
    const value = resolveBadge(kind, item.from)!;
    if (pack || kind === "fact" || kind === "pill") speech.push(value.spoken);
    if (paint) return paint(value);
    return `<span class="qtag${kind === "quality" ? " qtag-res" : ""}">${escapeHtml(kind === "cached" ? value.label : item.from)}</span>`;
  }
  if (pack) {
    const parts = row.badges.filter(item => !("capsule" in item)).map(item => ({ item, fact: false }));
    const items = arrange([...parts, ...row.facts.map(item => ({ item, fact: true }))], pack,
      ({ item }) => "badge" in item ? definitions.get(item.badge)!.category : "");
    const labels = items.map(({ item, fact }) => draw(item, fact)).join("");
    return { meta: addon + (torrent ? torrentCapsule : "") + release + labels, factsLine: "",
      quality: "", speech: speech.join(", "), detailsVisible: items.length > 0 };
  }
  const badges = row.badges.map(item => draw(item, false));
  badges.splice(badges.length - facts.pills.length, 0, release);
  const tail = row.facts.map(item => draw(item, true)).join("");
  return {
    meta: badges.join(""),
    factsLine: tail ? `<span class="stream-facts sb-facts">${tail}</span>` : "",
    quality: facts.quality ? resolveBadge("quality", facts.quality)!.spoken : "",
    speech: speech.join(", "),
  };
}

// Compact surfaces have no provider-owned slots. Ignore the free-form label fallback, factsLine,
// unmatched tokens and inferred cache state. Each glyph carries the same spoken name as the list.
export function sourceBadgeSummary(s: Settings, facts: SourceRowFacts, style: BadgeStyle = s[STYLE],
  pack?: BadgePack | null, prepared?: ReturnType<typeof badgePainter>): string {
  let values: { value: Badge; text: string }[] = [];
  if (facts.quality && match(lookup.quality, facts.quality)) {
    values.push({ value: resolveBadge("quality", facts.quality)!, text: facts.quality });
  }
  for (const pill of facts.pills) {
    const value = resolveBadge("pill", pill);
    if (value) values.push({ value, text: pill });
  }
  for (const fact of facts.facts) {
    const value = resolveBadge("fact", fact);
    if (!value) continue;
    if (value.badge === "languages" && !fact.split(" ").every(code => match(data.languageNames, code.toLowerCase()))) continue;
    if (value.badge === "size" && !(Number(value.fields.number) > 0 && value.fields.number.length <= 10)) continue;
    if (value.badge === "seeders" && !(Number(value.fields.count.replaceAll(",", "")) > 0)) continue;
    values.push({ value, text: fact });
  }
  if (!values.length) return '<span class="muted small">No source details reported</span>';
  if (pack) {
    style = pack.style;
    values = arrange(values, pack, entry => entry.value.category);
    if (!values.length) return '<span class="muted small">Source badges hidden</span>';
  }
  if (style === "classic") return values.map(({ value, text }) =>
    `<span class="qtag" role="img" aria-label="${escapeHtml(value.spoken)}">${escapeHtml(text)}</span>`).join("");
  const paint = prepared ?? badgePainter(packSettings(s, pack), style);
  return values.map(({ value }) => paint(value)).join("");
}
