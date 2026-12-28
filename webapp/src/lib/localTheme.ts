import { observeBrowsePower } from "./browsePresentation";
import { applyColours, applySettings, onSettingsChange } from "./settings";
import {
  adjustUntil, contrastRatio, hexColor, parseHexColor, TEXT_CONTRAST_FLOOR, THEME_FORMAT, THEME_INKS,
  THEME_LIMITS, THEME_VERSION, validateTheme, validateThemeBytes, type Rgb, type ThemeColors,
} from "./themeFile";
import { onSessionAuthority } from "./vault";
import { viewerLocal, viewerStorageChanged } from "./viewerLocal";

// Web uses both accent fills for small text and the same ink on both kinds of button.
// Retain only the seven supported hex colours. Never persist a file, name, author or style sheet.
function webPalette(colors: ThemeColors) {
  const text = parseHexColor(THEME_INKS.textTertiary)!;
  const grounds = [colors.canvas, colors.surface1, colors.surface2, colors.surface3].map(hex =>
    adjustUntil(parseHexColor(hex)!, false, rgb => contrastRatio(text, rgb) >= TEXT_CONTRAST_FLOOR));
  const targets: Rgb[] = [...grounds, parseHexColor(THEME_INKS.inkDark)!];
  const fill = (hex: string) => adjustUntil(parseHexColor(hex)!, true, rgb =>
    targets.every(bg => contrastRatio(rgb, bg) >= TEXT_CONTRAST_FLOOR));
  const base = fill(colors.accent);
  // Selected chips draw the bright text on --accent-soft, an 18% base overlay.
  for (const bg of grounds) {
    const channel = (i: number) => Math.ceil(.82 * bg[i] + .18 * base[i]);
    targets.push([channel(0), channel(1), channel(2)]);
  }
  const [canvas, surface1, surface2, surface3] = grounds.map(hexColor);
  return { accent: hexColor(base), accentBright: hexColor(fill(colors.accentBright)),
    canvas, surface1, surface2, surface3, hairline: colors.hairline };
}
export type WebPalette = ReturnType<typeof webPalette>;

export function encodeLocalTheme(colors: WebPalette): string {
  return JSON.stringify({ format: THEME_FORMAT, version: THEME_VERSION, colors });
}

function decode(raw: string | null): WebPalette | null {
  if (!raw || raw.length > 512) return null;
  const result = validateTheme(raw);
  if (!result.ok) return null;
  const colors = webPalette(result.theme.colors);
  return encodeLocalTheme(colors) === raw ? colors : null;
}

function show(colors: WebPalette) {
  applyColours({ base: colors.accent, bright: colors.accentBright, onAccent: THEME_INKS.inkDark },
    { bg: colors.canvas, surface1: colors.surface1, surface2: colors.surface2, surface3: colors.surface3, hairline: colors.hairline });
}

export async function readLocalTheme(file: File) {
  if (file.size > THEME_LIMITS.maxFileBytes) return { ok: false, refusal: "tooLarge" } as const;
  if (!file.size) return { ok: false, refusal: "unreadable" } as const;
  try {
    const result = validateThemeBytes(new Uint8Array(await file.arrayBuffer()));
    if (!result.ok) return result;
    return { ok: true, colors: webPalette(result.theme.colors) } as const;
  } catch { return { ok: false, refusal: "unreadable" } as const; }
}

export function localThemeEditor() {
  const owner = viewerLocal("theme-colours");
  if (!owner) return null;
  let raw: string | null;
  try { raw = localStorage.getItem(owner.key); } catch { return null; }
  if (!owner.current()) return null;
  let colors = decode(raw);
  let retired = false;
  function current(changedKey?: string): boolean {
    // A second tab may have applied and reset before either event arrived.
    if (changedKey === owner?.key) retired = true;
    try {
      if (!retired && owner?.current() && localStorage.getItem(owner.key) === raw && owner.current()) return true;
    } catch { /* Retire controls if storage became unavailable. */ }
    retired = true;
    return false;
  }
  return {
    id: owner.id, binding: owner.binding, current,
    saved: () => current() ? colors : null,
    save(next: WebPalette | null): boolean {
      const value = next && encodeLocalTheme(next);
      if ((value && !decode(value)) || !current()) return false;
      try {
        if (value === null) localStorage.removeItem(owner.key);
        else localStorage.setItem(owner.key, value);
      } catch { return false; }
      raw = value;
      if (!current()) return false;
      colors = next;
      if (colors) show(colors);
      else applySettings();
      return true;
    },
  };
}

/** Overlay device-only colours after boot, profile hydration and ordinary settings writes.
 *  Never send an imported palette through the settings listeners or profile look sync. */
export function initLocalTheme(): void {
  observeBrowsePower(document.documentElement);
  const overlay = () => {
    const colors = localThemeEditor()?.saved();
    if (colors) show(colors);
  };
  const refresh = () => {
    applySettings();
    overlay();
    window.dispatchEvent(new Event("vortx:theme-refreshed"));
  };
  refresh();
  onSettingsChange(overlay);
  onSessionAuthority(refresh);
  window.addEventListener("vortx:profile-changed", refresh);
  window.addEventListener("vortx:addons-changed", refresh);
  window.addEventListener("storage", event => {
    if (viewerStorageChanged(event) || event.key === "vortx.session.v1" || event.key?.startsWith("vortx.web.theme-colours.")) refresh();
  });
}
