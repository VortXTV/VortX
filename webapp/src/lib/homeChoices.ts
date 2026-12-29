import type { ContinueOptions } from "./continueView";
import type { CatalogRef } from "./addon";
import type { MetaItem } from "./types";
import { canonicalJSONHashSync, newProfileEditEventID } from "./nativeProfileEvents";
import { homeProfile, libraryText } from "./store";
import { canDisplaySavedPosters, sessionOwner } from "./vault";

export interface HomeWatchOptions {
  visibility: "show" | "dim" | "hide";
  split: boolean;
  recent: boolean;
  row?: ContinueOptions;
}

export interface HomeChoices {
  watch?: HomeWatchOptions;
  releases?: string[] | "all";
  freshDefaults?: true;
  featured: string[];
  dismissed: string[];
  tasteEnabled?: boolean;
  tasteGrant?: string;
}

// Preserve revocation in this tab even when the browser refuses a storage write.
const unsavedOptOuts = new Set<string>();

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

// Layout and choices occupy separate slots. Carry the fresh profile marker on
// the first edit of either, so editing one never resets the other on reload.
export function freshHomeDefaults(otherKey: string): boolean {
  try {
    const other = localStorage.getItem(otherKey);
    return other === null || (other.length <= 262144 && JSON.parse(other)?.freshDefaults === true);
  } catch { return false; }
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
      if (raw === null && !viewer?.catalogLayout && localStorage.getItem("vortx.web.hiddenRails.v1") === null &&
          freshHomeDefaults("vortx.web.catalog-layout.v1." + binding)) {
        value.freshDefaults = true;
        value.releases = "all";
      }
      if (!validList(value.featured, 3) || !validList(value.dismissed, 100)) return false;
      if (value.tasteEnabled !== undefined && typeof value.tasteEnabled !== "boolean") return false;
      if (value.tasteEnabled === true && (typeof value.tasteGrant !== "string" ||
          !/^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/i.test(value.tasteGrant))) return false;
      choices = unsavedOptOuts.has(key) ? { ...value, tasteEnabled: false, tasteGrant: undefined } : value;
      return true;
    } catch {
      return false;
    }
  }
  if (!reload()) return null;
  function ownsChoices(): boolean {
    try { return !!current() && localStorage.getItem(key) === raw; }
    catch { return false; }
  }
  return {
    key, current, reload, ownsChoices, get choices() { return choices; },
    get releaseSources(): string[] | "all" | null {
      const selected = choices.releases;
      if (selected === "all") return selected;
      return selected === undefined ? [] : validList(selected, 512) ? selected : null;
    },
    allowsTaste(): boolean {
      return choices.tasteEnabled === true && !unsavedOptOuts.has(key) && ownsChoices();
    },
    save(next: HomeChoices): boolean {
      try {
        if (!current()) return false;
        if (choices.tasteEnabled && !next.tasteEnabled) {
          choices = { ...choices, tasteEnabled: false, tasteGrant: undefined };
          unsavedOptOuts.add(key);
        }
        if (localStorage.getItem(key) !== raw) return false;
        // A rapid off/on in another tab must change the grant before its first storage event.
        next = { ...next, tasteGrant: next.tasteEnabled ? choices.tasteGrant ?? newProfileEditEventID() : undefined };
        const encoded = JSON.stringify(next);
        localStorage.setItem(key, encoded);
        if (localStorage.getItem(key) !== encoded || !current()) return false;
        unsavedOptOuts.delete(key);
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
