import { acceptsCatalog, admitsCatalogType, admitsPublicCatalog, detailMeta, type CatalogRef } from "./addon";
import { catalogueFacts, type CatalogueFacts } from "./catalogueIndex";
import { blankFilters, compileFilters, discoverFacts, originalFilters, type DiscoverFilters } from "./discoverFilters";
import { familySource, recommendationCard, recommendationFacts, recommendationIndex } from "./familyPicker";
import { publicResponse, releaseWithheld } from "./liveMultiviewPolicy";
import { hiddenRecommendations } from "./hiddenRecommendations";
import { catalogKey, openHomeChoices, pickKey } from "./homeChoices";
import { hiddenByLayout, layoutName, readLayout, recommendationVisible } from "./homeLayout";
import { catalogLayoutDigest } from "./nativeSyncProjection";
import { onProfilesChange } from "./profiles";
import { ownsCatalogueWatch } from "./store";
import type { MetaItem } from "./types";

type Shelf = { type: string; name: string; filters: DiscoverFilters };
type Draw = Shelf & { catalog: string };
const safe = (value: string) => layoutName(value) && !/(?:magnet|data|file):/iu.test(value);
const digest = (text: unknown) => typeof text === "string" && /^[a-f0-9]{64}$/.test(text);
const legacy = "vortx.web.hiddenRails.v1";

function validSet(row: Shelf, catalog?: string) {
  if (!row || !safe(row.name) || !["movie", "series"].includes(row.type)) return false;
  const { values, active } = compileFilters(row.filters, row.type);
  return active && JSON.stringify({ catalog, type: row.type, name: row.name, filters: values }) === JSON.stringify(row) &&
    [values.genre, values.all, values.any, values.exclude, values.likes, values.dislikes, values.keywordIn, values.keywordOut]
      .every(text => !text || text.split(", ").every(safe));
}

// Accept only the entire original filter shape. Partially missing constraints are corruption.
function upgrade(row: Draw): Draw {
  const keys = Object.keys(originalFilters());
  if (!row?.filters || JSON.stringify(Object.keys(row.filters)) !== JSON.stringify(keys)) return row;
  return { ...row, filters: { ...blankFilters(), ...row.filters } };
}

const validDraw = (row: Draw) => digest(row?.catalog) && validSet(row, row.catalog);
const validShelves = (rows: Shelf[]) => Array.isArray(rows) && rows.length <= 12 &&
  rows.every(row => validSet(row) && row.name.length <= 48) &&
  new Set(rows.map(row => row.name.normalize("NFKC").toLowerCase())).size === rows.length;

// Both lists share the profile's existing purgeable draw slot. Home saves no source, title or history.
export function discoveryLists(viewer: NonNullable<ReturnType<typeof hiddenRecommendations>>, current: () => boolean) {
  const { owner } = viewer;
  const key = viewer.key + ".draws";
  let raw: string | null = null;
  let rows: Draw[] = [], shelves: Shelf[] = [];
  let readable = true;
  try {
    raw = localStorage.getItem(key);
    if (raw !== null && raw !== "retired") {
      const value = raw.length <= 65536 && JSON.parse(raw);
      const sets = Array.isArray(value?.rows) && value.rows.length <= 50 && value.rows.map(upgrade);
      readable = digest(value?.owner) && !!sets && sets.every(validDraw) &&
        (value.shelves === undefined || validShelves(value.shelves)) &&
        JSON.stringify({ owner: value.owner, rows: value.rows, shelves: value.shelves }) === raw;
      if (readable && value.owner === owner) { rows = sets; shelves = value.shelves ?? []; }
    }
  } catch { readable = false; }
  const unchanged = () => {
    try { return readable && localStorage.getItem(key) === raw; } catch { return false; }
  };
  function update(next: Draw[], home: Shelf[]) {
    if (next.length > 50 || !next.every(validDraw) || !validShelves(home)) return false;
    const text = next.length || home.length ? JSON.stringify({ owner, rows: next, shelves: home.length ? home : undefined }) : null;
    try {
      if ((text && text.length > 65536) || !unchanged() || !current() || !viewer.current()) return false;
      if (text === null) localStorage.removeItem(key);
      else localStorage.setItem(key, text);
      if (localStorage.getItem(key) !== text || !current() || !viewer.current()) return false;
      raw = text;
      rows = next;
      shelves = home;
      return true;
    } catch { return false; }
  }
  return {
    readable, unchanged,
    get rows() { return rows; },
    get shelves() { return shelves; },
    add(row: Draw) { return update([row, ...rows], shelves); },
    remove(row: Draw) { return update(rows.filter(item => item !== row), shelves); },
    addShelf(row: Shelf) { return update(rows, [...shelves, row]); },
    editShelf(from: number, action: "up" | "down" | "remove") {
      const next = shelves.slice();
      if (!next[from]) return false;
      if (action === "remove") next.splice(from, 1);
      else {
        const to = from + (action === "up" ? -1 : 1);
        if (!next[to]) return false;
        [next[from], next[to]] = [next[to], next[from]];
      }
      return update(rows, next);
    },
  };
}

function filterSource({ addon, def }: CatalogRef) {
  return (def.type === "movie" || def.type === "series") && addon.manifest.catalogs?.includes(def) &&
    addon.manifest.catalogs.filter(row => row.type === def.type && row.id === def.id).length === 1 &&
    !releaseWithheld(addon.manifest) && !releaseWithheld(def) &&
    admitsCatalogType(addon, def.type) && admitsPublicCatalog(addon) && familySource(addon.manifest) && familySource(def);
}

// A configured path or query can address a personal feed even when its display name looks public.
// Keep ordinary local filters available there without exporting IDs or deriving shared Home rows.
export function discoverySource(ref: CatalogRef, genre?: string) {
  return filterSource(ref) && /^https:\/\/(?:[a-z0-9-]+\.)+[a-z]{2,63}(?::443)?\/manifest\.json$/i.test(ref.addon.transportUrl) &&
    !/\.(?:local|localdomain|lan|localhost|home|internal|arpa|onion)(?::443)?\//i.test(ref.addon.transportUrl) &&
    (!genre || familySource({ id: genre, name: genre }));
}

export function publicDiscoveryPage(envelope: unknown, headers: Headers, redirected: boolean) {
  return !redirected && !releaseWithheld(envelope) && publicResponse(headers) && !!recommendationFacts(envelope) &&
    !/(?:^|,)\s*private\b/i.test(headers.get("cache-control") ?? "") &&
    !/(?:^|,)\s*(?:authorization|cookie|\*)\s*(?:,|$)/i.test(headers.get("vary") ?? "");
}

/** Join raw pages before poster deduplication. A malformed, conflicting or withdrawn
 * copy can disqualify a title, but can never supply missing filter facts or a new route. */
export function drawCatalog(type: string, hidden: Set<string>, ownsWatch = false) {
  const index = recommendationIndex();
  const seen = new Map<string, { order: number; signature: string; browse: CatalogueFacts }>();
  // Compare repeats at the same instant even when a release date passes between pages.
  const at = Date.now();
  function observe(rows: readonly unknown[]) {
    const touched = new Set<string>();
    for (const row of rows) {
      const item = row as MetaItem;
      if (item?.type !== type || typeof item.id !== "string" || !item.id.trim() || item.id.length > 256) continue;
      let policy = null;
      if (!releaseWithheld(row) && recommendationCard(row, type)) {
        // Match the ordinary card's text projection. Retain original hints and links for vetoes.
        const facts = discoverFacts(row, at);
        policy = recommendationFacts(row, facts.stage === "Announced");
        // Mask before computing the signature so conflicting repeats cannot disclose a watch change.
        const browse = catalogueFacts(detailMeta(row, type, row.id)!, ownsWatch);
        const signature = JSON.stringify([policy?.age, facts, browse]);
        const prior = seen.get(row.id);
        if (!prior) seen.set(row.id, { order: seen.size, signature, browse });
        else if (prior.signature !== signature) policy = null;
      }
      for (const id of index.observe(item, policy)) touched.add(id);
    }
    return touched;
  }
  function allows(item: MetaItem) {
    if (item.type !== type) return false;
    const group = index.group(item.id), first = seen.get(item.id);
    if (!group || group.blocked || !first) return false;
    for (const id of group.ids) {
      if (hidden.size && hidden.has(pickKey({ type, id, name: item.name }))) return false;
      const other = seen.get(id);
      if (other && (other.order < first.order || other.signature !== first.signature)) return false;
    }
    return true;
  }
  return { observe, allows, group: index.group, facts: (id: string) => seen.get(id)?.browse, signature: (id: string) => seen.get(id)?.signature };
}

// The existing recommendation slot already binds this viewer to their account generation,
// maturity ceiling and parent. Saved draws have their own local record and no title history.
export function openDiscoverDraws(ref: CatalogRef, permitted: () => boolean, includeBrowse = false) {
  const { addon, def } = ref;
  const { type, id } = def;
  if ((type !== "movie" && type !== "series") || !permitted()) return;
  const viewer = hiddenRecommendations(), home = openHomeChoices();
  if (!viewer || !home) return;
  const catalog = catalogKey(ref);
  const { transportUrl, manifest } = addon;
  const manifestId = manifest.id;
  const ownsWatch = ownsCatalogueWatch(transportUrl);
  // A personal catalogue may be indexed locally, but never used for saved draws or group picks.
  const draws = familySource(manifest) && familySource(def);
  if (!draws && !includeBrowse) return;
  const purpose = draws ? "picks" : "index";
  const layoutKey = "vortx.web.catalog-layout.v1." + home.key.slice("vortx.web.home.v1.".length);
  const wire = catalogLayoutDigest([addon.transportUrl, type, id].join("|"));
  const sameCatalog = () => addon.transportUrl === transportUrl && addon.manifest === manifest && manifest.id === manifestId &&
    def.type === type && def.id === id && addon.manifest.catalogs?.includes(def) &&
    addon.manifest.catalogs.filter(row => row.type === type && row.id === id).length === 1 &&
    acceptsCatalog(def, "browse") && admitsCatalogType(addon, type) && admitsPublicCatalog(addon) &&
    !releaseWithheld(manifest) && !releaseWithheld(def) &&
    familySource(manifest, purpose) && familySource(def, purpose) && (!ownsWatch || ownsCatalogueWatch(transportUrl)) &&
    recommendationVisible(ref);
  try {
    const layoutText = localStorage.getItem(layoutKey);
    const layout = readLayout(layoutText);
    const hiddenText = localStorage.getItem(legacy);
    const rails = JSON.parse(hiddenText ?? "[]");
    if (!layout || hiddenByLayout(layout, catalog) || !Array.isArray(rails) || !rails.every(row => typeof row === "string") ||
        rails.includes([type, id, addon.manifest.id ?? ""].join(":"))) return;
    const rawPicks = localStorage.getItem(viewer.key);
    const picks = viewer.read();
    if (!picks) return;
    const hidden = new Set([...home.choices.dismissed, ...picks.entries.map(row => row.key)]);
    let retired = false;
    function current(): boolean {
      if (retired) return false;
      try {
        const live = home?.current();
        if (live && !live.catalogLayout?.hidden.includes(wire) && home?.ownsChoices() && sameCatalog() &&
            localStorage.getItem(layoutKey) === layoutText && localStorage.getItem(legacy) === hiddenText &&
            localStorage.getItem(viewer!.key) === rawPicks && viewer?.current() && permitted()) return true;
      } catch { /* A visibility setting may have been withdrawn. */ }
      retired = true;
      return false;
    }
    if (!current()) return;
    const lists = draws ? discoveryLists(viewer, current) : undefined;
    const saved = () => lists?.rows.filter(row => row.catalog === catalog && row.type === type) ?? [];
    return {
      current, saved, unchanged: lists?.unchanged ?? (() => false), readable: !!lists?.readable,
      draws, owner: viewer.owner, ownsWatch, catalogId: catalog,
      public: discoverySource(ref),
      shelf(name: string, filters: DiscoverFilters) {
        return !!lists && discoverySource(ref) && lists.addShelf({ type, name, filters });
      },
      interests() {
        return current() && discoverySource(ref) ? new Set(home.current()?.saves().filter(item => item.type === type).map(item => item.id)) : new Set<string>();
      },
      catalog: drawCatalog(type, hidden, ownsWatch),
      save(name: string, filters: DiscoverFilters) {
        if (!safe(name) || saved().some(row => row.name.toLowerCase() === name.toLowerCase())) return false;
        return !!lists && lists.add({ catalog, type, name, filters });
      },
      remove(row: Draw) { return !!lists && saved().includes(row) && lists.remove(row); },
      observe(check: () => void) {
        const stop = viewer.observe(check);
        const off = onProfilesChange(check);
        window.addEventListener("storage", check);
        window.addEventListener("vortx:library-changed", check);
        return () => {
          retired = true;
          stop();
          off();
          window.removeEventListener("storage", check);
          window.removeEventListener("vortx:library-changed", check);
        };
      },
    };
  } catch { return; }
}
