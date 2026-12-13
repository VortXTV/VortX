import { escapeHtml } from "./dom";
import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { captionStyleProfile } from "./store";
import { canDisplaySavedPosters, captureSessionOwnership, sessionOwner } from "./vault";
import { getSettings, updateSettings, canonSubScale, canonSubFont, canonSubEdge, canonSubBrightness, canonSubColor,
  subtitlePaint, type SubtitleLook } from "./settings";

// These additions and the two snapshots belong to this viewer on this device. Neither the account
// settings nor the portable backup knows this vocabulary.
const choices = {
  position: { auto: "Original", top: "Top", raised: "Raised", bottom: "Bottom" },
  bold: { off: "Regular", on: "Bold" },
  outline: { auto: "Auto", none: "None", thin: "Thin", thick: "Thick" },
  opacity: { "50": "50%", "75": "75%", "100": "100%" },
  backing: { auto: "Auto", "0": "0%", "25": "25%", "50": "50%", "75": "75%", "100": "100%" },
} as const;
type Extra = { -readonly [K in keyof typeof choices]: keyof typeof choices[K] };
const defaults: Extra = { position: "auto", bold: "off", outline: "auto", opacity: "100", backing: "auto" };
const titles = { position: "Caption position", bold: "Bold text", outline: "Outline", opacity: "Text opacity", backing: "Background opacity" };
type Local = Extra & Partial<SubtitleLook>;
export type CaptionLook = Extra & SubtitleLook;
type RecordV1 = { current: Local; slots: [CaptionLook | null, CaptionLook | null] };
const empty = (): RecordV1 => ({ current: { ...defaults }, slots: [null, null] });

const has = (o: object, key: string) => Object.prototype.hasOwnProperty.call(o, key);
const validBase = { subtitleFont: canonSubFont, subtitleEdge: canonSubEdge, subBrightness: canonSubBrightness,
  subtitleColor: canonSubColor, subtitleScale: (n: unknown) => typeof n === "number" && Number.isFinite(n) ? canonSubScale(n) : undefined };
function valid(value: unknown, full: boolean): boolean {
  if (!value || typeof value !== "object" || Array.isArray(value)) return false;
  const item = value as Record<string, unknown>;
  return Object.keys(item).every(k => has(defaults, k) || has(validBase, k)) &&
    Object.entries(choices).every(([k, options]) => typeof item[k] === "string" && has(options, item[k])) &&
    Object.entries(validBase).every(([k, check]) => (!full && !has(item, k)) || (item[k] !== undefined && check(item[k]) === item[k]));
}

function read(key: string): RecordV1 | null {
  try {
    const raw = localStorage.getItem(key);
    if (raw === null) return empty();
    if (raw.length > 4096) return null;
    const record = JSON.parse(raw);
    return valid(record?.current, false) && Array.isArray(record.slots) && record.slots.length === 2 &&
      record.slots.every((s: unknown) => s === null || valid(s, true)) ? record : null;
  } catch { return null; }
}

let profileGeneration = 0;
if (typeof window !== "undefined") window.addEventListener("vortx:profile-changed", () => { profileGeneration++; });

function owner() {
  const { session, revision, mode } = sessionOwner();
  if (mode === "blocked") return null;
  const accountId = session?.account.id;
  const generation = profileGeneration;
  // A guest also needs an empty storage pair. Another tab can sign in before its event arrives.
  const owns = session ? captureSessionOwnership(session) : () => mode === "guest" && canDisplaySavedPosters(revision);
  function selection() {
    try {
      const profile = captionStyleProfile(accountId);
      if (!profile || !owns()) return null;
      const live = sessionOwner();
      return live.revision === revision && live.mode === mode && live.session?.account.id === accountId &&
        profileGeneration === generation ? profile : null;
    } catch { return null; }
  }
  const profile = selection();
  if (!profile) return null;
  let retired = false;
  const hash = canonicalJSONHashSync([accountId ?? null, profile.id, profile.binding ?? null, profile.slot], "caption-style-v1");
  return {
    key: "vortx.web.caption-style." + hash,
    current() {
      if (retired) return false;
      const active = selection();
      retired = !active || active.id !== profile.id || active.binding !== profile.binding || active.slot !== profile.slot;
      return !retired;
    },
  };
}

export function captionEditor() {
  const viewer = owner();
  let record = viewer ? read(viewer.key) : null;
  let message = "";
  const current = () => !!viewer?.current();
  const look = (): CaptionLook => {
    const { subtitleScale, subtitleFont, subtitleColor, subtitleEdge, subBrightness } = getSettings();
    return { subtitleScale, subtitleFont, subtitleColor, subtitleEdge, subBrightness, ...defaults,
      ...(current() ? record?.current : {}) };
  };
  function write(next: RecordV1, success = ""): boolean {
    message = "Could not save this style on this device.";
    if (!viewer?.current()) return false;
    try {
      const text = JSON.stringify(next);
      localStorage.setItem(viewer.key, text);
      if (localStorage.getItem(viewer.key) !== text) return false;
      record = next;
      message = success;
      return true;
    } catch { return false; }
  }
  function edit(value: string): void {
    if (!viewer?.current()) return;
    const next = read(viewer.key);
    if (!next) { message = "Could not save this style on this device."; return; }
    if (value === "reset") {
      next.current = { ...defaults };
      write(next, "Using your usual subtitle settings.");
    } else if (/^(save|load):[12]$/.test(value)) {
      const index = value.endsWith("1") ? 0 : 1;
      if (value.startsWith("save:")) {
        next.slots[index] = look();
        write(next, `Style ${index + 1} saved.`);
      } else if (next.slots[index]) {
        next.current = { ...next.slots[index] };
        write(next, `Style ${index + 1} applied on this device.`);
      }
    } else {
      const [key, option, ...other] = value.split(":");
      if (other.length || !has(choices, key) || !has(choices[key as keyof Extra], option)) return;
      next.current = { ...next.current, [key]: option };
      write(next);
    }
  }
  // An explicit change to an existing setting still follows its normal sync path. Release only that
  // part of a recalled look. The existing background presets also determine the outline and backing.
  function individual(patch: Partial<SubtitleLook>): void {
    if (!viewer?.current()) return;
    const next = read(viewer.key);
    if (next) {
      const prior = JSON.stringify(next.current);
      for (const key of Object.keys(patch) as (keyof SubtitleLook)[]) delete next.current[key];
      if (patch.subtitleEdge) { next.current.outline = "auto"; next.current.backing = "auto"; }
      if (prior !== JSON.stringify(next.current) && !write(next)) return;
    }
    if (!viewer.current()) return;
    message = "";
    updateSettings(patch);
  }
  function refresh() {
    record = viewer?.current() ? read(viewer.key) : null;
  }
  return { current, look, edit, individual, refresh, saved: (slot: number) => current() && !!record?.slots[slot], message: () => message };
}

export function paint(look: CaptionLook) {
  const vars = { ...subtitlePaint(look), "--sub-weight": look.bold === "on" ? "700" : "400" };
  if (look.opacity !== "100") {
    const rgb = parseInt(vars["--sub-color"].slice(1), 16);
    vars["--sub-color"] = `rgba(${rgb >> 16}, ${(rgb >> 8) & 255}, ${rgb & 255}, ${Number(look.opacity) / 100})`;
  }
  if (look.backing !== "auto") vars["--sub-bg"] = `rgba(0, 0, 0, ${Number(look.backing) / 100})`;
  if (look.outline !== "auto") {
    const w = look.outline === "thick" ? 2 : 1;
    vars["--sub-shadow"] = look.outline === "none" ? "none" :
      [[-w,-w],[-w,w],[w,-w],[w,w],[0,w],[0,-w],[-w,0],[w,0]].map(([x,y]) => `${x}px ${y}px 0 #000`).join(", ");
  }
  return vars;
}

type Editor = ReturnType<typeof captionEditor>;
export function sample(look: CaptionLook): string {
  const css = Object.entries(paint(look)).map(([key,value]) => `${key}:${value}`).join(";");
  return `<div class="caption-sample" data-position="${look.position}" style="${escapeHtml(css)}" aria-label="Subtitle preview">
    <div><span>Look up.<br>Stars!</span></div></div>`;
}

type Row = (label: string, buttons: string) => string;
export function captionRows(editor: Editor, row: Row, placement = true): string {
  const look = editor.look();
  const available = editor.current();
  const button = (value: string, label: string, active?: boolean, disabled = false) =>
    `<button class="chip${active ? " selected" : ""}" data-action="caption-style" data-value="${value}"${active === undefined ? "" : ` aria-pressed="${active}"`}${disabled || !available ? " disabled" : ""}>${label}</button>`;
  const group = (label: string, body: string) => row(label, `<div class="caption-choices" role="group" aria-label="${label}">${body}</div>`);
  const fields = (Object.keys(choices) as (keyof Extra)[]).map(key => group(titles[key],
    Object.entries(choices[key]).map(([id, label]) => button(`${key}:${id}`, label, look[key] === id,
      key === "position" && id !== "auto" && !placement)).join(""))).join("");
  return fields + [1,2].map(slot => group(`Style ${slot}`,
    button(`load:${slot}`, `Apply ${slot}`, undefined, !editor.saved(slot-1)) +
    button(`save:${slot}`, editor.saved(slot-1) ? `Replace ${slot}` : `Save ${slot}`))).join("") +
    group("Reset style", button("reset", "Reset")) +
    `<p class="caption-note" role="status">${available ? editor.message() : "Profile unavailable. Reopen to edit styles."}</p>`;
}
