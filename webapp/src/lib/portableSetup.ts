import type { ViewLayout } from "./viewLayout";

// VX1 plain text files double as short TV codes. Explicit value order is shared with the native editors.
export const setupGroups = ["gradient", "font", "size", "simple", "nav", "margin"] as const;
export type SetupGroup = typeof setupGroups[number];
const spec = {
  gradient: { tag: "G", options: ["off", "dusk", "ocean"] },
  font: { tag: "F", options: ["default", "serif", "rounded", "sans"] },
  size: { tag: "C", options: ["standard", "comfortable"] },
  simple: { tag: "S", options: [false, true] },
  nav: { tag: "N", options: ["bottom", "top", "auto", "side"] },
  margin: { tag: "M", options: ["standard", "extra"] },
} as const;
export type SetupPreview = { choices: Partial<ViewLayout>; skipped: SetupGroup[] };
export const setupLimit = 32;

export function setupCode(value: ViewLayout, selected: Set<SetupGroup>, tv: boolean) {
  const tokens: string[] = [];
  for (const group of setupGroups) {
    if (!selected.has(group) || (group === "margin" && !tv)) continue;
    const { tag, options } = spec[group];
    const index = options.findIndex(option => value[group] === option);
    if (index < 0) return null;
    tokens.push(tag + index);
  }
  return tokens.length ? "VX1-" + tokens.join("-") : null;
}

export function parseSetup(raw: string, tv: boolean): SetupPreview | null {
  if (raw.length > setupLimit || /[^A-Za-z0-9\- \t\r\n]/.test(raw)) return null;
  const [version, ...tokens] = raw.trim().toUpperCase().split("-");
  if (version !== "VX1" || !tokens.length) return null;
  const choices: Partial<ViewLayout> = {}, skipped: SetupGroup[] = [];
  let last = -1;
  for (const token of tokens) {
    if (!/^[A-Z][0-9]$/.test(token)) return null;
    const index = setupGroups.findIndex(group => spec[group].tag === token[0]);
    if (index <= last) return null;
    last = index;
    const group = setupGroups[index];
    const option = spec[group].options[Number(token[1])];
    if (option === undefined) return null;
    if (option === "sans" || option === "auto" || option === "side" || group === "margin" && !tv) skipped.push(group);
    else Object.assign(choices, { [group]: option });
  }
  return { choices, skipped };
}

export function mergeSetup(original: ViewLayout, preview: SetupPreview, selected: Set<SetupGroup>): ViewLayout {
  const next = { ...original };
  for (const group of setupGroups) {
    const value = preview.choices[group];
    if (selected.has(group) && value !== undefined) Object.assign(next, { [group]: value });
  }
  return next;
}
