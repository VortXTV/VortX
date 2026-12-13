// OKLCH badge palette from the shared source-badges-v1 colour contract.
import data from "./sourceBadgeCatalogue.json" with { type: "json" };
import { contrastRatio, hexColor, parseHexColor } from "./themeFile";
import type { BadgeStyle } from "./sourceBadgeSettings";

export type Plate = { plate: string; ink: string; edge: string };
type Family = keyof typeof data.rule.families;
type Arc = [number, number];
const { rule, fixed, plain } = data;
const radians = Math.PI / 180;

function colour(hex: string) {
  const [r, g, b] = parseHexColor(hex)!.map(v => {
    const u = v / 255;
    return u <= 0.04045 ? u / 12.92 : ((u + 0.055) / 1.055) ** 2.4;
  });
  const l = Math.cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b);
  const m = Math.cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b);
  const s = Math.cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b);
  const a = 1.9779984951 * l - 2.428592205 * m + 0.4505937099 * s;
  const y = 0.0259040371 * l + 0.7827717662 * m - 0.808675766 * s;
  const c = Math.hypot(a, y);
  return c < rule.neutralChroma ? { c: 0, h: 0 } : { c, h: (Math.atan2(y, a) / radians + 360) % 360 };
}

function byte(linear: number): number {
  const v = Math.max(0, Math.min(1, linear));
  return Math.round(255 * (v <= 0.0031308 ? v * 12.92 : 1.055 * v ** (1 / 2.4) - 0.055));
}

function hex(light: number, chroma: number, hue: number): string {
  const { chromaStep, linearTolerance } = rule.gamut;
  for (let c = chroma; ; c = Math.max(0, c - chromaStep)) {
    const a = c * Math.cos(hue * radians), b = c * Math.sin(hue * radians);
    const l = (light + 0.3963377774 * a + 0.2158037573 * b) ** 3;
    const m = (light - 0.1055613458 * a - 0.0638541728 * b) ** 3;
    const s = (light - 0.0894841775 * a - 1.291485548 * b) ** 3;
    const red = 4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s;
    const green = -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s;
    const blue = -0.0041960863 * l - 0.7034186147 * m + 1.707614701 * s;
    if (c === 0 || [red, green, blue].every(v => v >= -linearTolerance && v <= 1 + linearTolerance)) {
      return hexColor([byte(red), byte(green), byte(blue)]);
    }
  }
}

const statuses = rule.statusColours.map(s => colour(s.hex).h);
const gap = (a: number, b: number) => Math.abs((a - b + 540) % 360 - 180);

export function colourNote(custom: string, accent: string): "status" | "vortxColour" | null {
  const { c, h } = colour(custom);
  if (c < rule.customNoteChroma) return null;
  if (statuses.some(status => gap(h, status) <= rule.statusBand)) return "status";
  return gap(h, colour(accent).h) <= rule.vortxColourBand ? "vortxColour" : null;
}

function usableArcs(h0: number): Arc[] {
  // Subtract each band from the wheel, including any portion across zero.
  let arcs: Arc[] = [[0, 360]];
  for (const h of [...statuses, h0]) {
    const band = statuses.includes(h) ? rule.statusBand : rule.vortxColourBand;
    for (const centre of [h - 360, h, h + 360]) {
      const lo = centre - band, hi = centre + band;
      arcs = arcs.flatMap(([start, end]): Arc[] => {
        if (end <= lo || start >= hi) return [[start, end]];
        const kept: Arc[] = [];
        if (start < lo) kept.push([start, lo]);
        if (end > hi) kept.push([hi, end]);
        return kept;
      });
    }
  }
  return arcs;
}

export function automaticHues(accent: string): Record<string, number> {
  const h0 = colour(accent).h, arcs = usableArcs(h0);
  const total = arcs.reduce((sum, [lo, hi]) => sum + hi - lo, 0);
  const n = rule.slotCategories.length;
  return Object.fromEntries(rule.slotCategories.map((category, i) => {
    let t = (h0 / 360 * total + (rule.slotStep * i % n + 0.5) * total / n) % total;
    for (const [lo, hi] of arcs) {
      if (t < hi - lo) return [category, lo + t];
      t -= hi - lo;
    }
    return [category, arcs[0][0]];
  }));
}

function readable(plate: string, inks: string[]): string {
  const background = parseHexColor(plate)!;
  const ink = inks.find(value => contrastRatio(background, parseHexColor(value)!) >= rule.ink.minimumRatio);
  if (!ink) throw new Error("No readable badge ink");
  return ink;
}

export function cachedPlate(accent: string, surface: string): Plate {
  const base = parseHexColor(surface)!, top = parseHexColor(accent)!;
  const mix = (i: number) => {
    const alpha = fixed.cachedFillAlpha;
    // Composite in normalised sRGB and round exact halfway values to the even byte.
    const v = (top[i] / 255 * alpha + base[i] / 255 * (1 - alpha)) * 255;
    return v % 1 === 0.5 ? Math.round(v / 2) * 2 : Math.round(v);
  };
  const plate = hexColor([mix(0), mix(1), mix(2)]);
  return { plate, ink: readable(plate, fixed.cachedInks), edge: accent };
}

function tinted(family: Family, hue: number, chroma: number, auto: Arc[] | null): Plate {
  const { plateL, plateC } = rule.families[family], c = Math.min(plateC, chroma);
  let plate = hex(plateL, c, hue);
  // Rounding to sRGB can push a safe colour back into a blocked band.
  if (auto) {
    for (let i = 0; i < 720; i++) {
      const actual = colour(plate).h;
      if (auto.some(([lo, hi]) => lo < actual && actual < hi)) break;
      const delta = (1 + Math.floor(i / 2)) * rule.gamut.hueStep * (i % 2 ? -1 : 1);
      plate = hex(plateL, c, hue + delta);
    }
  }
  const ink = readable(plate, [hex(rule.ink.L, Math.min(rule.ink.C, c), hue), ...rule.ink.fallbacks]);
  return { plate, ink, edge: hex(rule.edge.L, Math.min(rule.edge.C, chroma), hue) };
}

export function palette(style: BadgeStyle, accent: string, tints: Record<string, string>, family: Family = "dark",
  surface = data.surfaces.warm.webRest): Record<string, Plate> {
  const plates: Record<string, Plate> = { warning: fixed.warning, cached: cachedPlate(accent, surface) };
  const hues = automaticHues(accent), arcs = usableArcs(colour(accent).h);
  for (const { id, tintable } of data.categories) {
    if (!tintable) continue;
    const custom = /^#[0-9a-f]{6}$/i.test(tints[id]) ? colour(tints[id]) : null;
    if (style !== "tinted") {
      plates[id] = id === "quality" ? plain.quality : { plate: plain.plate, ink: plain.ink, edge: plain.edgeSolid };
    } else if (id === "quality") {
      const q = rule.quality.custom;
      const plate = custom ? hex(q.L, Math.min(q.C, custom.c), custom.h) : rule.quality.automatic.plate;
      plates[id] = { plate, edge: plate, ink: readable(plate, [q.ink, ...q.fallbacks]) };
    } else {
      plates[id] = custom ? tinted(family, custom.h, custom.c, null)
        : tinted(family, hues[id === "direct" ? "sourceType" : id], rule.edge.C, arcs);
    }
  }
  return plates;
}
