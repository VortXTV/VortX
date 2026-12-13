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
