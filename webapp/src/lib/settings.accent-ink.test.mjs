import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { registerHooks } from "node:module";
import { fileURLToPath } from "node:url";

// The ink drawn on an accent fill. The BEST and Instant pills sit on the bright accent and the Pinned pill on
// the base accent, so the ink has to read at 4.5:1 or better on both, for every accent. The Apple
// (scripts/test-accent-ink.sh) and Android (AccentInkContrastTest) halves check the same rule.

registerHooks({
  resolve(specifier, context, next) {
    if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
      const candidate = new URL(specifier + ".ts", context.parentURL);
      if (existsSync(fileURLToPath(candidate))) return { url: candidate.href, shortCircuit: true };
    }
    return next(specifier, context);
  },
});

const store = new Map();
globalThis.localStorage = {
  getItem: (k) => (store.has(k) ? store.get(k) : null),
  setItem: (k, v) => store.set(k, String(v)),
  removeItem: (k) => store.delete(k),
  clear: () => store.clear(),
};

const { ACCENTS } = await import("./settings.ts");
const { contrastRatio, parseHexColor } = await import("./themeFile.ts");

const DARK_INK = "#1a1a1c";
const LIGHT_INK = "#f7f7f5";
const contrast = (a, b) => contrastRatio(parseHexColor(a), parseHexColor(b));

test("every accent ink reads at 4.5:1 or better on the base and the bright accent", () => {
  for (const accent of ACCENTS) {
    for (const fill of [accent.base, accent.bright]) {
      const ratio = contrast(accent.onAccent, fill);
      assert.ok(ratio >= 4.5, `${accent.label} ink ${accent.onAccent} on ${fill} reads ${ratio.toFixed(2)}:1`);
    }
  }
});

test("Crimson takes the dark ink", () => {
  assert.equal(ACCENTS.find((a) => a.id === "crimson")?.onAccent, DARK_INK);
});

test("an accent without a brand ink takes whichever neutral ink reads better, dark on a tie", () => {
  for (const accent of ACCENTS.filter((a) => a.id !== "vortx" && a.id !== "ember")) {
    const better = contrast(DARK_INK, accent.base) >= contrast(LIGHT_INK, accent.base) ? DARK_INK : LIGHT_INK;
    assert.equal(accent.onAccent, better, accent.label);
  }
  assert.equal(ACCENTS.find((a) => a.id === "vortx")?.onAccent, "#0f0d0a");
  assert.equal(ACCENTS.find((a) => a.id === "ember")?.onAccent, "#1b110b");
});

test("profile changes keep glass accents and legible ink over both extremes of moving footage", async (t) => {
  const { applyColours } = await import("./settings.ts");
  const previous = globalThis.document;
  t.after(() => { globalThis.document = previous; });
  const colours = new Map();
  globalThis.document = { documentElement: { style: {
    setProperty: (k, v) => colours.set(k, v),
    removeProperty: (k) => colours.delete(k),
  } } };
  const rgba = (name) => {
    const value = colours.get("--accent-" + name);
    assert.match(value, /^rgba\([\d., ]+\)$/, name);
    return value.slice(5, -1).split(",").map(Number);
  };
  const custom = ["#161933", "#80828b", "#ffffff"].map((base) => ({
    label: base, base, bright: base, onAccent: base === "#161933" ? "#ffffff" : "#000000",
  }));
  for (const accent of [...ACCENTS, ...custom, ACCENTS[0]]) {
    applyColours(accent);
    const profile = parseHexColor(accent.base);
    for (const canvas of [undefined, "#000000", "#23283d"]) {
      applyColours(accent, canvas && { bg: canvas, surface1: canvas, surface2: canvas, surface3: canvas, hairline: canvas });
      const bg = parseHexColor(canvas ?? "#15120e");
      assert.deepEqual(rgba("choice"), [...profile, 0.5]);
      const ink = parseHexColor(colours.get("--on-choice"));
      for (const round of [Math.floor, Math.ceil]) {
        const fill = profile.map((n, i) => round((n + bg[i]) / 2));
        assert.ok(contrastRatio(ink, fill) >= 4.5, accent.label + " on " + (canvas ?? "Warm"));
      }
    }
    for (const [role, alpha] of Object.entries({ glass: 0.10, navigation: 0.24, source: 0.24, tint: 0.22 })) {
      assert.deepEqual(rgba(role), [...profile, alpha], accent.label + " " + role);
    }
    for (const [role, alpha] of Object.entries({ primary: 0.94, selected: 0.84, segment: 0.90 })) {
      const fill = rgba(role);
      assert.equal(fill.pop(), alpha, role);
      const ink = parseHexColor(colours.get("--on-" + role));
      assert.ok(ink, "Adaptive foreground for " + role);
      for (const backdrop of [0, 255]) {
        const composite = fill.map((n) => n * alpha + backdrop * (1 - alpha));
        assert.ok(contrastRatio(ink, composite) >= 4.5, accent.label + " " + role + " over " + backdrop);
      }
      // Keep the original hue when changing just the ink is sufficient.
      if (contrastRatio([0, 0, 0], profile.map((n) => Math.floor(n * alpha))) >= 4.5 ||
          contrastRatio([255, 255, 255], profile.map((n) => Math.ceil(n * alpha + 255 * (1 - alpha)))) >= 4.5) {
        assert.deepEqual(fill, profile, accent.label + " " + role);
      }
    }
  }
});
