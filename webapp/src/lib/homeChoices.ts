import type { CatalogRef } from "./addon";
import type { MetaItem } from "./types";
import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { homeProfile, libraryText } from "./store";
import { canDisplaySavedPosters, sessionOwner } from "./vault";

export interface HomeChoices {
  featured: string[];
  dismissed: string[];
  tasteEnabled?: boolean;
}

// A manifest id alone cannot distinguish two installations of the same add-on.
// Neither configured URLs nor the viewer's title list belong in another local document.
export function catalogKey(ref: CatalogRef): string {
  return canonicalJSONHashSync([ref.addon.transportUrl, ref.addon.manifest.id ?? "", ref.def.type, ref.def.id], "home-catalog-v1");
}

export function pickKey(item: MetaItem): string {
  return canonicalJSONHashSync([item.type, item.id], "home-pick-v1");
}

function validList(value: unknown, limit: number): value is string[] {
  return Array.isArray(value) && value.length <= limit && new Set(value).size === value.length &&
    value.every(key => typeof key === "string" && /^[a-f0-9]{64}$/.test(key));
}

export function openHomeViewer() {
  const { session, revision } = sessionOwner();
  const accountId = session?.account.id;
  const viewer = () => canDisplaySavedPosters(revision) ? homeProfile(accountId) : null;
  const initial = viewer();
  if (!initial || initial.identity.some(part => part !== null && !libraryText(part))) return null;
  const identity = JSON.stringify(initial.identity);
  const binding = canonicalJSONHashSync(initial.identity, "home-viewer-v1");
  const current = () => {
    const active = viewer();
    return active && JSON.stringify(active.identity) === identity ? active : null;
  };
  return { binding, current, catalogLayout: initial.catalogLayout };
}

export function openHomeChoices() {
  const viewer = openHomeViewer();
  if (!viewer) return null;
  const { current, binding } = viewer;
  const key = "vortx.web.home.v1." + binding;
  let raw: string | null;
  let choices: HomeChoices;
  function reload(): boolean {
    try {
      raw = localStorage.getItem(key);
      const value = raw === null ? { featured: [], dismissed: [] } : JSON.parse(raw);
      if (!validList(value.featured, 3) || !validList(value.dismissed, 100)) return false;
      if (value.tasteEnabled !== undefined && typeof value.tasteEnabled !== "boolean") return false;
      choices = value;
      return true;
    } catch {
      return false;
    }
  }
  if (!reload()) return null;
  return {
    key, current, reload, get choices() { return choices; },
    allowsTaste(): boolean {
      try { return choices.tasteEnabled === true && !!current() && localStorage.getItem(key) === raw; }
      catch { return false; }
    },
    save(next: HomeChoices): boolean {
      try {
        if (!current() || localStorage.getItem(key) !== raw) return false;
        const encoded = JSON.stringify(next);
        localStorage.setItem(key, encoded);
        if (localStorage.getItem(key) !== encoded || !current()) return false;
        raw = encoded;
        choices = next;
        return true;
      } catch {
        return false;
      }
    },
  };
}

/** Take one item per selected catalogue before filling any remaining spaces. */
export function featuredPool(lists: MetaItem[][]): MetaItem[] {
  const pool: MetaItem[] = [];
  const seen = new Set<string>();
  for (let rank = 0; rank < 5; rank++) {
    for (const list of lists) {
      const item = list[rank];
      if (!item) continue;
      const key = JSON.stringify([item.type, item.id]);
      if (seen.has(key)) continue;
      seen.add(key);
      pool.push(item);
      if (pool.length === 5) return pool;
    }
  }
  return pool;
}
