import { acceptsCatalog, admitsCatalogType, admitsPublicCatalog, type CatalogRef } from "./addon";
import { compileFilters, discoverFacts, type DiscoverFilters } from "./discoverFilters";
import { familySource, recommendationCard, recommendationFacts, recommendationIndex } from "./familyPicker";
import { hiddenRecommendations } from "./hiddenRecommendations";
import { catalogKey, openHomeChoices, pickKey } from "./homeChoices";
import { hiddenByLayout, layoutName, readLayout, recommendationVisible } from "./homeLayout";
import { catalogLayoutDigest } from "./nativeSyncProjection";
import { onProfilesChange } from "./profiles";
import type { MetaItem } from "./types";

type Draw = { catalog: string; type: string; name: string; filters: DiscoverFilters };
const safe = (value: string) => layoutName(value) && !/(?:magnet|data|file):/iu.test(value);
const digest = (text: unknown) => typeof text === "string" && /^[a-f0-9]{64}$/.test(text);
const legacy = "vortx.web.hiddenRails.v1";

function validDraw(row: Draw) {
  if (!row || !digest(row.catalog) || !safe(row.name) || !["movie", "series"].includes(row.type)) return false;
  const { values, active } = compileFilters(row.filters, row.type);
  return active && JSON.stringify({ catalog: row.catalog, type: row.type, name: row.name, filters: values }) === JSON.stringify(row) &&
    [values.genre, values.all, values.any, values.exclude].every(text => !text || text.split(", ").every(safe));
}

/** Join raw pages before poster deduplication. A malformed, conflicting or withdrawn
 * copy can disqualify a title, but can never supply missing filter facts or a new route. */
function drawCatalog(type: string, hidden: Set<string>) {
  const index = recommendationIndex();
  const seen = new Map<string, { order: number; signature: string }>();
  // Compare repeats at the same instant even when a release date passes between pages.
  const at = Date.now();
  function observe(rows: readonly unknown[]) {
    const touched = new Set<string>();
    for (const row of rows) {
      const item = row as MetaItem;
      if (item?.type !== type || typeof item.id !== "string" || !item.id.trim() || item.id.length > 256) continue;
      let policy = null;
      if (recommendationCard(row, type)) {
        // Match the ordinary card's text projection. Retain original hints and links for vetoes.
        const facts = discoverFacts(row, at);
        policy = recommendationFacts(row, facts.stage === "Announced");
        const signature = JSON.stringify([policy?.age, facts]);
        const prior = seen.get(row.id);
        if (!prior) seen.set(row.id, { order: seen.size, signature });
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
  return { observe, allows };
}

// The existing recommendation slot already binds this viewer to their account generation,
// maturity ceiling and parent. Saved draws have their own local record and no title history.
export function openDiscoverDraws(ref: CatalogRef, permitted: () => boolean) {
  const { addon, def } = ref;
  const { type, id } = def;
  if ((type !== "movie" && type !== "series") || !permitted()) return;
  const viewer = hiddenRecommendations(), home = openHomeChoices();
  if (!viewer || !home) return;
  const { owner } = viewer;
  const catalog = catalogKey(ref);
  const { transportUrl, manifest } = addon;
  const manifestId = manifest.id;
  const key = viewer.key + ".draws";
  const layoutKey = "vortx.web.catalog-layout.v1." + home.key.slice("vortx.web.home.v1.".length);
  const wire = catalogLayoutDigest([addon.transportUrl, type, id].join("|"));
  const sameCatalog = () => addon.transportUrl === transportUrl && addon.manifest === manifest && manifest.id === manifestId &&
    def.type === type && def.id === id && addon.manifest.catalogs?.includes(def) &&
    addon.manifest.catalogs.filter(row => row.type === type && row.id === id).length === 1 &&
    acceptsCatalog(def, "browse") && admitsCatalogType(addon, type) && admitsPublicCatalog(addon) &&
    familySource(manifest) && familySource(def) && recommendationVisible(ref);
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
    let raw = localStorage.getItem(key);
    let rows: Draw[] = [];
    let readable = true;
    try {
      if (raw !== null && raw !== "retired") {
        const value = raw.length <= 65536 && JSON.parse(raw);
        readable = digest(value?.owner) && Array.isArray(value.rows) && value.rows.length <= 50 &&
          value.rows.every(validDraw) && JSON.stringify({ owner: value.owner, rows: value.rows }) === raw;
        if (readable && value.owner === owner) rows = value.rows;
      }
    } catch { readable = false; }
    const saved = () => rows.filter(row => row.catalog === catalog && row.type === type);
    const unchanged = () => {
      try { return readable && localStorage.getItem(key) === raw; } catch { return false; }
    };
    function update(next: Draw[]) {
      if (next.length > 50 || !next.every(validDraw)) return false;
      const text = next.length ? JSON.stringify({ owner, rows: next }) : null;
      try {
        if ((text && text.length > 65536) || !unchanged() || !current()) return false;
        if (text === null) localStorage.removeItem(key);
        else localStorage.setItem(key, text);
        if (localStorage.getItem(key) !== text || !current()) return false;
        raw = text;
        rows = next;
        return true;
      } catch { return false; }
    }
    return {
      current, saved, unchanged, readable,
      catalog: drawCatalog(type, hidden),
      save(name: string, filters: DiscoverFilters) {
        if (!safe(name) || saved().some(row => row.name.toLowerCase() === name.toLowerCase())) return false;
        return update([{ catalog, type, name, filters }, ...rows]);
      },
      remove(row: Draw) { return saved().includes(row) && update(rows.filter(item => item !== row)); },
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
