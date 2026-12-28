import { plainDisplayText, isolateDisplayText } from "./displayText";
import { pickKey } from "./homeChoices";
import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { localRecommendationSlot } from "./profiles";
import { libraryText } from "./store";
import type { MetaItem } from "./types";
import { onSessionAuthority, sessionOwner } from "./vault";
import { viewerLocal, viewerStorageChanged } from "./viewerLocal";

type Hidden = { key: string; label: string; type: "movie" | "series" };
const limit = 100;
const digest = (key: unknown) => typeof key === "string" && /^[a-f0-9]{64}$/.test(key);
const validLabel = (label: unknown) => libraryText(label) && label.length <= 180 &&
  !/[\u0000-\u001f\u007f\u202a-\u202e\u2066-\u2069]|:\/\/|(?:magnet|data|file):|(?:auth|token|password|key)=/iu.test(label);

export function pickLabel(item: MetaItem): string {
  const name = typeof item.name === "string" ? item.name.trim() : "";
  const title = validLabel(name) && name !== item.id.trim() ? name : item.type === "movie" ? "Untitled movie" : "Untitled series";
  const year = /^(?:18|19|20)\d\d\b/.exec(item.releaseInfo ?? "")?.[0];
  return year && !title.includes(year) && title.length <= 173 ? title + " (" + year + ")" : title;
}

export function displayPick(label: string): string {
  const text = plainDisplayText(label);
  return validLabel(text) ? isolateDisplayText(text) : "Hidden title";
}

export const pickFailure = "Couldn’t save this change. Check this profile and try again.";
export interface PickList {
  entries: readonly Hidden[];
  keyOf: typeof pickKey;
  label: typeof pickLabel;
  failure: string;
  has(item: MetaItem): boolean;
  hide(item: MetaItem): boolean;
  undo(key: string): boolean;
  restore(key: string): boolean;
}

/** A reset can retain both the account ID and the local profile ID. Bind the device record
 *  to this vault generation too. Only the digest, display label and kind are persisted. */
export function hiddenRecommendations() {
  const viewer = viewerLocal("home.hidden");
  if (!viewer) return null;
  const { id, binding } = viewer;
  const selection = () => localRecommendationSlot(id);
  const slot = selection();
  if (slot === null) return null;
  const key = binding ? slot : viewer.key;
  let retired = false;
  // Only the immediate Undo can put back an evicted row. Settings restores a single title.
  let eviction: { snapshot: string; row: Hidden } | undefined;
  function current(): boolean {
    if (!retired && viewer?.current() && selection() === slot) return true;
    retired = true;
    return false;
  }
  const { session } = sessionOwner();
  if (session && (!(session.dataKey instanceof Uint8Array) || session.dataKey.length !== 32)) return null;
  const owner = canonicalJSONHashSync([key, slot, session ? Array.from(session.dataKey) : null], "hidden-viewer-v1");
  function read(): PickList | null {
    try {
      if (!current()) return null;
      const raw = localStorage.getItem(key);
      if (eviction && raw !== eviction.snapshot) eviction = undefined;
      if (!current() || (raw && raw.length > 65536)) return null;
      const value = raw === null || (binding && raw === "retired") ? { owner, entries: [] } : JSON.parse(raw);
      if (!digest(value?.owner) || Object.keys(value).length !== 2 || !Array.isArray(value.entries) ||
          value.entries.length > limit || !value.entries.every((entry: Hidden) =>
            digest(entry?.key) && validLabel(entry.label) && Object.keys(entry).length === 3 &&
            (entry.type === "movie" || entry.type === "series"))) return null;
      const entries: Hidden[] = value.owner === owner ? value.entries : [];
      const keys = new Set(entries.map(entry => entry.key));
      if (keys.size !== entries.length) return null;
      function save(next: Hidden[], dropped?: Hidden): boolean {
        try {
          const text = next.length ? JSON.stringify({ owner, entries: next }) : null;
          if (!current() || localStorage.getItem(key) !== raw || !current()) return false;
          if (text === null) localStorage.removeItem(key);
          else if (text.length <= 65536) localStorage.setItem(key, text);
          else return false;
          if (localStorage.getItem(key) !== text || !current()) return false;
          eviction = dropped && text ? { snapshot: text, row: dropped } : undefined;
          window.dispatchEvent(new Event("vortx:recommendations-changed"));
          return true;
        } catch { return false; }
      }
      return {
        entries, keyOf: pickKey, label: pickLabel, failure: pickFailure,
        has: (item: MetaItem) => keys.has(pickKey(item)),
        hide(item: MetaItem): boolean {
          if (!libraryText(item.id) || (item.type !== "movie" && item.type !== "series")) return false;
          const key = pickKey(item);
          return !keys.has(key) && save([{ key, type: item.type, label: pickLabel(item) }, ...entries.slice(0, limit - 1)], entries[limit - 1]);
        },
        undo(key: string) {
          const next = entries.filter(entry => entry.key !== key);
          if (eviction?.snapshot === raw && entries[0]?.key === key) next.push(eviction.row);
          return keys.has(key) && save(next);
        },
        restore(key: string) {
          return keys.has(key) && save(entries.filter(entry => entry.key !== key));
        },
      };
    } catch { return null; }
  }

  function observe(check: () => void) {
    if (typeof window === "undefined" || !window.addEventListener) return () => {};
    const storage = (event: StorageEvent) => {
      if (viewerStorageChanged(event) || event.key === key || event.key === "vortx.session.v1") check();
    };
    const off = onSessionAuthority(check);
    window.addEventListener("storage", storage);
    window.addEventListener("vortx:recommendations-changed", check);
    window.addEventListener("vortx:profile-changed", check);
    window.addEventListener("vortx:addons-changed", check);
    return () => {
      off();
      window.removeEventListener("storage", storage);
      window.removeEventListener("vortx:recommendations-changed", check);
      window.removeEventListener("vortx:profile-changed", check);
      window.removeEventListener("vortx:addons-changed", check);
    };
  }
  return { key, read, observe, current, id, binding, owner };
}
