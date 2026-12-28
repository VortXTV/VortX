// A tab-local FontFace is an override for this viewer only. No path, name or encoded font
// is persisted. Pass bytes, never a CSS source string, to the browser's font validator.
let active: { face: FontFace; current: () => boolean; detach: () => void } | undefined;
let request = 0;

export function canChooseCaptionFont() {
  return typeof FontFace === "function" && typeof File === "function" && typeof File.prototype.arrayBuffer === "function" &&
    typeof document !== "undefined" && !document.documentElement.classList.contains("tv") &&
    typeof document.fonts?.add === "function" && typeof document.fonts.delete === "function";
}

export function clearCaptionFont() {
  request++;
  const previous = active;
  active = undefined;
  if (!previous) return;
  previous.detach();
  try { document.fonts.delete(previous.face); } catch { /* The document may already be gone. */ }
}

export function captionFont() {
  if (active && !active.current()) clearCaptionFont();
  return active?.face.family;
}

// Accept individual SFNT fonts only. Reject collections, web wrappers and SVG tables
// before the native decoder sees the file. The decoder validates the actual typeface.
function plausible(bytes: ArrayBuffer) {
  const data = new DataView(bytes);
  const tag = data.getUint32(0);
  const tables = data.getUint16(4);
  if ((tag !== 0x00010000 && tag !== 0x4f54544f) || !tables || tables > 128 || 12 + 16 * tables > bytes.byteLength) return false;
  for (let i = 0; i < tables; i++) {
    const base = 12 + 16 * i;
    const start = data.getUint32(base + 8);
    if (data.getUint32(base) === 0x53564720 || start < 12 + 16 * tables ||
        start + data.getUint32(base + 12) > bytes.byteLength) return false;
  }
  return true;
}

export async function chooseCaptionFont(file: File, current: () => boolean, mounted: () => boolean,
  observe: (changed: () => void) => () => void): Promise<string | undefined> {
  const token = ++request;
  const live = () => request === token && mounted() && current();
  try {
    if (!live()) return;
    if (!canChooseCaptionFont() || !(file instanceof File) || !/\.(ttf|otf)$/i.test(file.name) ||
        file.size < 28 || file.size > 4 * 1024 * 1024) return "Choose a local TTF or OTF file up to 4 MB.";
    const bytes = await file.arrayBuffer();
    if (!live()) return;
    if (bytes.byteLength !== file.size || !plausible(bytes)) return "Could not load this font. Try another TTF or OTF file.";
    const face = new FontFace("CaptionFont" + token, bytes);
    await face.load();
    if (!live()) return;
    if (face.status !== "loaded") throw Error();
    document.fonts.add(face);
    clearCaptionFont();
    const check = () => { if (!current()) clearCaptionFont(); };
    const off = observe(check);
    window.addEventListener("vortx:profile-changed", check);
    window.addEventListener("vortx:addons-changed", check);
    window.addEventListener("storage", check);
    window.addEventListener("pagehide", clearCaptionFont);
    active = { face, current, detach() {
      off();
      window.removeEventListener("vortx:profile-changed", check);
      window.removeEventListener("vortx:addons-changed", check);
      window.removeEventListener("storage", check);
      window.removeEventListener("pagehide", clearCaptionFont);
    } };
    return "Local font applied for this tab.";
  } catch {
    if (live()) return "Could not load this font. Try another TTF or OTF file.";
  }
}
