import type { CaptionLook } from "./captionStyle";

type Owner = { key: string; localOwner?: string; current(): boolean };
type Preset = { name: string; look: CaptionLook };
type Draft = { action: "new" | "rename" | "delete"; index: number; name: string };
export const presetLimit = 12;
const failed = "Could not save this preset on this device.";
const invalid = "Could not read the saved presets on this device.";
const changed = "Saved presets changed. Check the list and try again.";

function nameFor(value: unknown) {
  if (typeof value !== "string" || value.length > 512 ||
      /[\p{Cc}\p{Cs}\p{Zl}\p{Zp}\u061c\u200b\u200e\u200f\u202a-\u202e\u2060-\u206f\ufeff]/u.test(value)) return;
  const name = value.trim().normalize("NFC");
  if (!/[^\s\p{Cf}]/u.test(name) || name.length > 512) return;
  // Older TV browsers count code points conservatively when grapheme segmentation is absent.
  const Segmenter = (Intl as { Segmenter?: new () => { segment(text: string): Iterable<unknown> } }).Segmenter;
  return Array.from(Segmenter ? new Segmenter().segment(name) : name).length <= 40 ? name : undefined;
}

// Never address a mutable list by index after another tab has reordered or replaced it.
export function captionPresets(owner: Owner | null, valid: (look: unknown, full: boolean) => boolean) {
  let raw: string | null = null;
  let rows: Preset[] = [];
  let draft: Draft | undefined;
  let problem = "";
  const live = () => !!owner?.current();
  function refresh() {
    rows = [];
    if (!owner || !live()) { draft = undefined; return; }
    try {
      const next = localStorage.getItem(owner.key);
      if (!live()) { draft = undefined; return; }
      if (draft && raw !== next) { problem = changed; draft = undefined; }
      raw = next;
      if (raw === null) return;
      if (raw.length > 32768) throw Error();
      const record = JSON.parse(raw);
      if (owner.localOwner && record?.owner !== owner.localOwner) {
        draft = undefined;
        problem = "";
        return;
      }
      const saved = owner.localOwner ? record.rows : record;
      if (!Array.isArray(saved) || saved.length > presetLimit) throw Error();
      const names = new Set<string>();
      for (const item of saved) {
        const name = nameFor(item?.name);
        if (!name || name !== item.name || names.has(name.toLowerCase()) || Object.keys(item).length !== 2 ||
            !valid(item.look, true)) throw Error();
        names.add(name.toLowerCase());
      }
      rows = saved;
      if (problem === invalid) problem = "";
    } catch { problem = invalid; draft = undefined; }
  }
  refresh();

  function edit(command: string, typed: string, capture: () => CaptionLook, apply: (look: CaptionLook) => boolean) {
    if (!owner || !live() || problem === invalid) return;
    problem = "";
    const [, op, token] = command.split(":");
    const index = Number(token);
    const item = rows[index];
    const focus = (action: string, i: number) => `preset:${action}:${i}`;
    try {
      if (localStorage.getItem(owner.key) !== raw) {
        draft = undefined;
        refresh();
        problem ||= changed;
        return "preset:new";
      }
      if (!live()) return;
      if (op === "new" && rows.length < presetLimit) {
        draft = { action: "new", index: rows.length, name: "" };
        return "name";
      }
      if (item && (op === "rename" || op === "delete")) {
        draft = { action: op, index, name: item.name };
        return op === "rename" ? "name" : "preset:cancel";
      }
      if (draft && op === "cancel") {
        const previous = draft;
        draft = undefined;
        return previous.action === "new" ? "preset:new" : focus(previous.action, previous.index);
      }
      if (op === "apply" && item) {
        draft = undefined;
        apply(item.look);
        return focus("apply", index);
      }
      const next = rows.slice();
      let after: string, success: string;
      if (op === "confirm" && draft && draft.action !== "delete") {
        draft.name = typed.slice(0, 512);
        const name = nameFor(typed);
        if (!name || rows.some((row,i) => i !== draft!.index && row.name.toLowerCase() === name.toLowerCase())) {
          problem = name ? "That name is already in use." : "Use 1–40 characters without control characters.";
          return "name";
        }
        next[draft.index] = { name, look: draft.action === "new" ? capture() : rows[draft.index].look };
        after = focus("apply", draft.index);
        success = draft.action === "new" ? "Preset saved." : "Preset renamed.";
      } else if (op === "remove" && draft?.action === "delete") {
        next.splice(draft.index, 1);
        after = next.length ? focus("apply", Math.min(next.length - 1, draft.index)) : "preset:new";
        success = "Preset deleted.";
      } else if (item && (op === "up" || op === "down")) {
        const to = index + (op === "up" ? -1 : 1);
        if (!next[to]) return;
        [next[index], next[to]] = [next[to], item];
        after = focus(to === 0 ? "down" : to === next.length - 1 ? "up" : op, to);
        success = `Preset moved to ${to + 1} of ${next.length}.`;
      } else return;
      const text = JSON.stringify(owner.localOwner ? { owner: owner.localOwner, rows: next } : next);
      if (text.length > 32768 || localStorage.getItem(owner.key) !== raw || !live()) throw Error();
      if (next.length) localStorage.setItem(owner.key, text);
      else localStorage.removeItem(owner.key);
      if (localStorage.getItem(owner.key) !== (next.length ? text : null) || !live()) throw Error();
      rows = next;
      raw = next.length ? text : null;
      draft = undefined;
      problem = success;
      return after;
    } catch { problem = failed; }
  }
  return {
    edit, refresh, clear() { draft = undefined; if (problem !== invalid) problem = ""; },
    state: () => live() ? { rows, draft, problem, disabled: problem === invalid } : undefined,
  };
}
