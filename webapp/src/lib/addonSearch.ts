import type { Addon } from "./types";
import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { catalogRefs, searchType } from "./addon";

export const searchTypes = { movie: "Movies", series: "Series" };
type SearchType = keyof typeof searchTypes;
const prefix = "vortx.web.addon-search.";
const revisions = new Map<string, number>();
function changed(key: string) {
  revisions.set(key, (revisions.get(key) ?? 0) + 1);
}
const observers = new Set<(key: string | null) => void>();
export function searchStorageChanged(key: string | null): void {
  if (key !== null) {
    if (!key.startsWith(prefix)) return;
    changed(key);
  }
  for (const listener of [...observers]) listener(key);
}
export function onSearchStorageChanged(listener: (key: string | null) => void) {
  observers.add(listener);
  return () => observers.delete(listener);
}

/** Even an unrecognised configuration on the private service must not receive ordinary
 * text. Only its separately validated, explicitly submitted form can reach that host. */
export { admitsPublicCatalog as ordinarySearch } from "./addon";

export function supportsSearch(addon: Addon, type: string): boolean {
  return catalogRefs([addon], "search").some(ref => searchType(ref.def.type) === type);
}

function readDisabled(raw: string | null): Set<string> | null {
  if (raw === null) return new Set();
  if (raw.length > 65536) return null;
  try {
    const ids: unknown = JSON.parse(raw);
    if (Array.isArray(ids) && ids.every(id => typeof id === "string" && /^[a-f0-9]{64}$/.test(id)) &&
        new Set(ids).size === ids.length) return new Set(ids);
  } catch { /* An unreadable choice must never silently opt a provider back in. */ }
  return null;
}

/** Only exclusions are stored. A choice can narrow the admitted list, never add to it.
 * The address and type are hashed together so two configurations of one service stay distinct. */
export function searchChoices(binding: string, addons: Addon[], admitted: () => boolean) {
  const key = prefix + binding;
  const revision = revisions.get(key);
  const raw = localStorage.getItem(key);
  const disabled = readDisabled(raw);
  const installs = new Map(addons.map(row => [row, row.transportUrl]));
  const id = (row: Addon, type: SearchType) =>
    canonicalJSONHashSync([binding, installs.get(row), type], "addon-search-install-v1");
  let retired = false;
  function current() {
    if (retired) return false;
    try {
      if (admitted() && revision === revisions.get(key) && localStorage.getItem(key) === raw &&
          addons.every(row => row.transportUrl === installs.get(row))) return true;
    } catch { /* Retire delayed work even if the storage failure is transient. */ }
    retired = true;
    return false;
  }
  // Mixed replies may contain thousands of cards. Compute each exclusion once per installation.
  const blocked = (type: SearchType) => new Set(disabled?.size ? addons.filter(row => disabled.has(id(row, type))) : []);
  const excluded = { movie: blocked("movie"), series: blocked("series") };
  function allows(row: Addon, type: string) {
    if (!installs.has(row)) return false;
    const key = searchType(type);
    if (key !== "movie" && key !== "series") return true;
    return disabled !== null && !excluded[key].has(row);
  }
  function write(next: Set<string>): boolean {
    if (!current()) return false;
    try {
      const value = next.size ? JSON.stringify([...next]) : null;
      if (value === null) localStorage.removeItem(key);
      else if (value.length <= 65536) localStorage.setItem(key, value);
      else return false;
      changed(key);
      return localStorage.getItem(key) === value && admitted();
    } catch { return false; }
  }
  function toggle(row: Addon, type: SearchType) {
    if (!disabled || !installs.has(row) || !supportsSearch(row, type)) return false;
    const next = new Set(disabled);
    const digest = id(row, type);
    if (!next.delete(digest)) next.add(digest);
    return write(next);
  }
  return { key, valid: !!disabled, current, allows, toggle, reset: () => write(new Set()) };
}
