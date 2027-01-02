import { plainDisplayText, isolateDisplayText } from "./displayText";
import { acceptsCatalog, admitsPublicCatalog, catalogRefs, supportsCatalogGenre, type CatalogRef } from "./addon";
import type { Addon } from "./types";
import { catalogKey, openHomeViewer } from "./homeChoices";
import { activeProfile, selectedStorageProfile } from "./profiles";
import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { communityExclusions, isRailHidden, libraryText } from "./store";
import { catalogLayoutDigest } from "./nativeSyncProjection";
import { readStrictJson, type JsonValue } from "./themeJson";

export interface HomeFolder { id: string; name: string; rows: string[] }
export interface RowStyle {
  order?: "latest" | "earliest";
  artwork?: "landscape" | "portrait";
}
export interface HomeLayout {
  order: string[];
  names: Record<string, string>;
  folders: HomeFolder[];
  pinned: string[];
  hidden: string[];
  genres?: Record<string, string>;
  rowStyles?: Record<string, RowStyle>;
  hideRepeats?: boolean;
  freshDefaults?: true;
}

export const blankLayout = (): HomeLayout => ({ order: [], names: {}, folders: [], pinned: [], hidden: [] });
export const folderID = (parts: string[]) => "folder-" + canonicalJSONHashSync(parts, "home-folder-v1");
const rowID = (key: unknown): key is string => typeof key === "string" && /^[a-f0-9]{64}$/.test(key);
const privateText = /:\/\/|www\.|\/manifest\.json|(?:auth(?:orization)?|access|session|cookie|token|password|secret|api[_-]?key|key|credentials?)\s*[:=]|bearer\s+|[a-z0-9_-]{32,}/i;
export function layoutName(value: unknown): value is string {
  return libraryText(value) && value.length <= 60 && value === value.trim() &&
    !/[\u0000-\u001f\u007f-\u009f\u202a-\u202e\u2066-\u2069]/.test(value) && !privateText.test(value);
}

/** Validate both forms before adding our own direction controls. */
export function catalogueLabel(raw: unknown, fallback: string, safe?: (name: string) => boolean): string {
  if (!layoutName(raw) || (safe && !safe(raw))) return fallback;
  const label = plainDisplayText(raw);
  return layoutName(label) && (!safe || safe(label)) ? isolateDisplayText(label) : fallback;
}

/** Installed names can be longer than portable catalogue names. */
export function providerName(raw: unknown): string {
  if (typeof raw !== "string" || raw.length > 16384 || privateText.test(raw)) return "";
  const name = plainDisplayText(raw).trim();
  return privateText.test(name) ? "" : name;
}

/** Provider options and typed values use the same privacy rules as portable sources. */
export function layoutGenre(value: string, publishable: (value: string) => boolean): boolean {
  return layoutName(value) && !/[?#=\\]|[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}/i.test(value) && publishable(value);
}

function unique(list: unknown, valid: (key: string) => boolean, limit = 512): list is string[] {
  return Array.isArray(list) && list.length <= limit && new Set(list).size === list.length && list.every(valid);
}

/** Keep the existing profile slot and admit only the old two-field shape or the complete layout. */
export function readLayout(raw: string | null): HomeLayout | null {
  if (raw === null) return blankLayout();
  if (raw.length > 262144) return null;
  let value: HomeLayout;
  try { value = JSON.parse(raw); } catch { return null; }
  if (!value || !value.names || typeof value.names !== "object" || Array.isArray(value.names) ||
      Object.keys(value.names).length > 512 || !Object.keys(value.names).every(rowID)) return null;
  if (Object.keys(value).length === 2 && unique(value.order, rowID)) {
    const names = Object.fromEntries(Object.entries(value.names).filter(([, name]) => layoutName(name)));
    return { ...blankLayout(), order: value.order, names };
  }
  if (!Object.values(value.names).every(layoutName)) return null;
  const genres = value.genres;
  if (genres !== undefined && (!genres || typeof genres !== "object" || Array.isArray(genres) ||
      Object.keys(genres).length > 512 || !Object.entries(genres).every(([id, genre]) => rowID(id) && layoutName(genre)))) return null;
  const styles = value.rowStyles;
  if (styles !== undefined && (!styles || typeof styles !== "object" || Array.isArray(styles) ||
      Object.keys(styles).length > 512 || !Object.entries(styles).every(([id, style]) =>
        rowID(id) && style && typeof style === "object" && !Array.isArray(style) &&
        Object.keys(style).every(key => key === "order" || key === "artwork") &&
        (style.order === "latest" || style.order === "earliest" || style.order === undefined) &&
        (style.artwork === "portrait" || style.artwork === "landscape" || style.artwork === undefined)))) return null;
  if (value.hideRepeats !== undefined && typeof value.hideRepeats !== "boolean") return null;
  if (value.freshDefaults !== undefined && value.freshDefaults !== true) return null;
  const fields = 5 + Number(!!genres) + Number(!!styles) + Number(value.hideRepeats !== undefined) + Number(!!value.freshDefaults);
  if (Object.keys(value).length !== fields || !Array.isArray(value.folders) || value.folders.length > 128) return null;
  const ids = new Set<string>(), rows = new Set<string>();
  for (const folder of value.folders) {
    if (!folder || Object.keys(folder).length !== 3 || !layoutName(folder.name) ||
        typeof folder.id !== "string" || !/^folder-[a-f0-9]{64}$/.test(folder.id) || ids.has(folder.id) ||
        !unique(folder.rows, rowID)) return null;
    ids.add(folder.id);
    for (const row of folder.rows) {
      if (rows.has(row)) return null;
      rows.add(row);
    }
  }
  const known = (id: string) => rowID(id) || ids.has(id);
  return rows.size <= 512 && unique(value.order, known, 640) && unique(value.pinned, known, 640) &&
    unique(value.hidden, known, 640) ? value : null;
}

export function hiddenByLayout(saved: HomeLayout, key: string): boolean {
  return saved.hidden.includes(key) || saved.folders.some(group => saved.hidden.includes(group.id) && group.rows.includes(key));
}

function unrestricted(value: unknown): boolean {
  if (!value || typeof value !== "object" || Array.isArray(value)) return false;
  const row = value as Record<string, unknown>;
  return !row.kids && !row.isKids && !row.restricted && !row.locked && !row.pending && !row.pinHash &&
    row.maturityCeiling == null;
}

function viewerAllowed(value: unknown): boolean {
  if (!unrestricted(value)) return false;
  const row = value as Record<string, unknown>;
  return [row.parental, row.settings, row.look].every(field => field == null || unrestricted(field));
}

/** Background calendar observations must not initialise or cache a local roster. */
export function recommendationViewerAllowed(observedId?: string): boolean {
  try {
    const selected = selectedStorageProfile();
    if (!selected || selected.kids || (observedId !== undefined && observedId !== selected.id)) return false;
    if (selected.nativeScope || observedId === undefined) {
      const profile = activeProfile();
      if (profile.id !== selected.id || !viewerAllowed(profile)) return false;
      if (selected.nativeScope) return !!profile.nativeBinding;
    }
    const roster = JSON.parse(localStorage.getItem("vortx.web.profiles.v1") ?? "null");
    return Array.isArray(roster) && viewerAllowed(roster.find(row => row?.id === selected.id));
  } catch { return false; }
}

/** Recheck the current viewer's synced, local-folder and legacy catalogue exclusions on use. */
export function recommendationVisible(ref: CatalogRef, viewer = openHomeViewer()): boolean {
  try {
    const home = viewer?.current();
    if (!viewer || !home || !recommendationViewerAllowed()) return false;
    const { addon, def } = ref;
    const digest = catalogLayoutDigest([addon.transportUrl, def.type, def.id].join("|"));
    const rail = [def.type, def.id, addon.manifest.id ?? ""].join(":");
    const saved = readLayout(localStorage.getItem("vortx.web.catalog-layout.v1." + viewer.binding));
    const legacy = JSON.parse(localStorage.getItem("vortx.web.hiddenRails.v1") ?? "[]");
    return !home.catalogLayout?.hidden.includes(digest) && !!saved && !hiddenByLayout(saved, catalogKey(ref)) &&
      Array.isArray(legacy) && !legacy.includes(rail);
  } catch { return false; }
}

/** Recognition is local. A display name or a lookalike domain is never authority for a catalogue. */
export function isBingeCat(transport: string): boolean {
  // Match the literal authority and path before URL parsing could repair aliases.
  const path = /^https:\/\/bingecat\.com(?::443)?(\/[^\s?#%\\]+)$/i.exec(transport)?.[1];
  const id = path && /^\/stremio\/([A-Za-z0-9_~-][A-Za-z0-9_.~-]*={0,2})(?:\/manifest\.json|\/)?$/.exec(path)?.[1];
  return !!id && !/^(?:configure|manifest\.json)$/i.test(id);
}

/** Search-only definitions have no Home rail but still obey declared resources and profile exclusions. */
export function visibleBingeSearch(addons: Addon[], saved: HomeLayout, synced?: string[]): CatalogRef[] {
  const hidden = new Set(synced);
  const seen = new Set<string>();
  return catalogRefs(addons.filter(addon => isBingeCat(addon.transportUrl)), "search").filter(ref => {
    const { addon, def } = ref;
    if (!libraryText(def.type) || !libraryText(def.id) ||
        isRailHidden([def.type, def.id, addon.manifest.id ?? ""].join(":")) ||
        hidden.has(catalogLayoutDigest([addon.transportUrl, def.type, def.id].join("|")))) return false;
    const key = catalogKey(ref);
    if (seen.has(key) || hiddenByLayout(saved, key)) return false;
    seen.add(key);
    return true;
  });
}

export const importLimit = 512 * 1024;
export type ImportGroup = HomeFolder & { pin: boolean };
export interface LayoutPreview { groups: ImportGroup[]; skipped: number; genres: Record<string, string> }

function invalid(): never { throw new Error("Invalid Xperience layout"); }
function identity(value: JsonValue | undefined): string {
  if (!libraryText(value) || value.length > 512) invalid();
  return value;
}

/** Only project layout onto installed Home rows. No URL, artwork, prompt, account setting or
 *  external identifier from the file is retained or used to make a request. */
export function importXperience(text: string, refs: CatalogRef[], saved?: HomeLayout, addons = refs.map(ref => ref.addon)): LayoutPreview {
  if (!text || text.length > importLimit || new TextEncoder().encode(text).length > importLimit) invalid();
  let collections = readStrictJson(text, 32);
  if (collections instanceof Map) {
    const config = collections.get("config");
    if (collections.get("exportType") !== "xperienceProfile" || collections.get("exportVersion") !== 1 ||
        !libraryText(collections.get("name")) || !(config instanceof Map)) invalid();
    collections = config.get("collections");
  }
  if (!Array.isArray(collections) || !collections.length || collections.length > 100) invalid();
  const installed = new Map<string, CatalogRef | null>();
  const genres: Record<string, string> = {};
  const safeGenre = exportGuard(addons);
  for (const ref of refs) {
    const identity = JSON.stringify([ref.addon.manifest.id, ref.def.type, ref.def.id]);
    installed.set(identity, installed.has(identity) ? null : ref);
  }
  const groups: ImportGroup[] = [];
  const used = new Set<string>(), seen = new Set<string>();
  let skipped = 0, sourceCount = 0, folderCount = 0;
  for (const collection of collections) {
    if (!(collection instanceof Map)) invalid();
    const cid = identity(collection.get("id"));
    const title = collection.get("title"), pin = collection.get("pinToTop"), folders = collection.get("folders");
    if (seen.has(cid) || !layoutName(title) || (pin !== undefined && typeof pin !== "boolean") ||
        !Array.isArray(folders) || (folderCount += folders.length) > 1000) invalid();
    seen.add(cid);
    const folderIDs = new Set<string>();
    for (const folder of folders) {
      if (!(folder instanceof Map)) invalid();
      const fid = identity(folder.get("id")), label = folder.get("title");
      if (folderIDs.has(fid) || !layoutName(label)) invalid();
      folderIDs.add(fid);
      const modern = folder.get("sources") ?? [], legacy = folder.get("catalogSources") ?? [];
      if (!Array.isArray(modern) || !Array.isArray(legacy) || (sourceCount += modern.length + legacy.length) > 5000) invalid();
      const rows: string[] = [], sources = new Set<string>();
      for (const source of modern.length ? modern : legacy) {
        if (!(source instanceof Map)) invalid();
        const provider = source.get("provider") ?? "addon";
        if (typeof provider !== "string") invalid();
        if (provider.toLowerCase() !== "addon") { skipped++; continue; }
        const tuple = ["addonId", "type", "catalogId"].map(name => identity(source.get(name)));
        const genre = source.get("genre") ?? undefined;
        if (genre !== undefined && typeof genre !== "string") invalid();
        const unique = JSON.stringify([...tuple, genre]);
        if (sources.has(unique)) invalid();
        sources.add(unique);
        const ref = installed.get(JSON.stringify(tuple));
        // An unadvertised or unsupported genre cannot silently become a general catalogue.
        if (!ref || !(genre === undefined ? acceptsCatalog(ref.def, "browse") :
            layoutGenre(genre, safeGenre) && supportsCatalogGenre(ref, genre))) { skipped++; continue; }
        const key = catalogKey(ref);
        // Resolve ambiguity first. A hidden installation must never redirect the import to its visible twin.
        if (used.has(key) || (saved && hiddenByLayout(saved, key))) { skipped++; continue; }
        if (genre) genres[key] = genre;
        used.add(key);
        rows.push(key);
      }
      if (!rows.length) continue;
      const qualified = title + " · " + label;
      const id = cid === fid && /^folder-[a-f0-9]{64}$/.test(fid) ? fid : folderID(["xperience", cid, fid]);
      groups.push({ id, rows, pin: pin === true,
        name: title !== label && layoutName(qualified) ? qualified : label });
    }
  }
  if (!groups.length || groups.length > 128) invalid();
  return { groups, skipped, genres };
}

/** Screen every exported field against all installed configuration values, even when a
 *  different add-on reflects a value in its catalogue ID or a folder name. */
export function exportGuard(addons: Addon[]): (text: string) => boolean {
  const fragments = new Set<string>();
  function remember(raw: string) {
    let value = raw;
    for (let depth = 0; depth < 3; depth++) {
      if (!value.includes("%")) break;
      value = decodeURIComponent(value);
    }
    if (value.includes("%")) throw new Error();
    for (const part of value.split(/[/?#&=;:]/)) {
      if (part) fragments.add(part.normalize("NFKC").toLowerCase());
      if (fragments.size > 4096) throw new Error();
    }
  }
  try {
    // Configuration stays private even when a manifest failed to load or is disabled for this viewer.
    // These addresses only screen text. They never contribute a catalogue or authorise a request.
    const locations = new Set(addons.map(addon => addon.transportUrl));
    for (const url of communityExclusions()) locations.add(url.replace(/^stremio:\/\//i, "https://"));
    for (const raw of locations) {
      if (raw.length > 8192 || /[\s\\]/.test(raw)) return () => false;
      const url = new URL(raw);
      if (url.protocol !== "https:" || url.username || url.password || url.hash) return () => false;
      const parts = raw.split(/[?#]/, 1)[0].split("/").slice(3);
      if (parts[parts.length - 1]?.toLowerCase() === "manifest.json") parts.pop();
      if (isBingeCat(raw) && parts[0] === "stremio") parts.shift();
      parts.forEach(remember);
      for (const [name, value] of url.searchParams) remember(value || name);
    }
  } catch { return () => false; }
  return text => {
    const normal = text.normalize("NFKC").toLowerCase();
    if (/[\p{Cc}\p{Cf}%@]|:\/\/|www\.|\/manifest\.json/u.test(normal) ||
        /(?:^|[^\p{L}\p{N}])(?:auth(?:orization)?|access|session|cookie|token|password|pwd|passcode|signature|secret|api[ _-]?key|key|credentials?|bearer)(?:\s*[:=]|\s+\S)/iu.test(normal)) return false;
    for (const part of fragments) if (normal.includes(part)) return false;
    return true;
  };
}

/** A portable folder carries public manifest coordinates only. Installation hashes, configuration,
 *  aliases, hidden catalogues, ambiguous installations and unrelated profile fields stay local. */
export function exportFolders(refs: CatalogRef[], folders: HomeFolder[], pinned: string[], installed = refs.map(ref => ref.addon),
  genres: Record<string, string> = {}) {
  const publishable = exportGuard(installed);
  const byKey = new Map(refs.map(ref => [catalogKey(ref), ref]));
  const coordinates = (ref: CatalogRef) => [ref.addon.manifest.id, ref.def.type, ref.def.id];
  const counts = new Map<string, number>();
  for (const ref of refs) {
    const id = JSON.stringify(coordinates(ref));
    counts.set(id, (counts.get(id) ?? 0) + 1);
  }
  const safe = (part: unknown): part is string => typeof part === "string" && /^[a-z0-9][a-z0-9._:-]{0,95}$/i.test(part) &&
    !/token|secret|password|api[-_]?key|bearer|[a-z0-9]{24,}|[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}/i.test(part);
  let included = 0;
  const collections = [];
  for (const folder of folders) {
    if (!layoutName(folder.name) || !publishable(folder.name) || !/^folder-[a-f0-9]{64}$/.test(folder.id) ||
        !publishable(folder.id) || collections.length >= 100) continue;
    const sources = [];
    for (const key of folder.rows) {
      const ref = byKey.get(key);
      if (!ref || !admitsPublicCatalog(ref.addon)) continue;
      const parts = coordinates(ref);
      if (!parts.every(safe) || !parts.every(publishable) || counts.get(JSON.stringify(parts)) !== 1) continue;
      const [addonId, type, catalogId] = parts;
      const genre = genres[key];
      if (!(genre === undefined ? acceptsCatalog(ref.def, "browse") :
          layoutGenre(genre, publishable) && supportsCatalogGenre(ref, genre))) continue;
      sources.push({ provider: "addon", addonId, type, catalogId, ...(genre ? { genre } : {}) });
      included++;
    }
    if (!sources.length) continue;
    collections.push({ id: folder.id, title: folder.name, pinToTop: pinned.includes(folder.id), viewMode: "ROWS",
      folders: [{ id: folder.id, title: folder.name, sources }] });
  }
  const json = JSON.stringify(collections);
  return { json: included && new TextEncoder().encode(json).length <= importLimit ? json : "", omitted: refs.length - included };
}
