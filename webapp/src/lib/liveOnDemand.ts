import { admitsCatalogType, admitsPublicCatalog, catalogPages, catalogRefs, onDemandPermitted, supportsResource, type CatalogRef } from "./addon";
import { familySource, recommendationCard, recommendationFacts } from "./familyPicker";
import { isolateDisplayText } from "./displayText";
import { providerName } from "./homeLayout";
import { liveLocks } from "./liveLocks";
import { liveLineupPrefix } from "./liveGuide";
import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { hiddenRecommendations } from "./hiddenRecommendations";
import { liveLineupRetired } from "./profiles";
import { object, onDemandAllowed, onDemandHeaders } from "./liveMultiviewPolicy";
import { isSchedule } from "./series";
import type { Addon, MetaItem } from "./types";

const titleId = (value: string) => /^[\p{L}\p{N}_.:-]{1,256}$/u.test(value) && value !== "." && value !== "..";
const titleType = (value: string) => value === "movie" || value === "series";

export function onDemandRefs(addons: Addon[], installed: Addon[]) {
  const counts = new Map<string, number>();
  for (const addon of installed) counts.set(addon.transportUrl, (counts.get(addon.transportUrl) ?? 0) + 1);
  return catalogRefs(addons).filter(({ addon, def }) => {
    const { type, id } = def;
    if (!titleType(type) || !titleId(id) || !admitsCatalogType(addon, type) ||
        !supportsResource(addon, "meta", type) || !supportsResource(addon, "stream", type) ||
        !familySource(def) || !familySource(addon.manifest) || !admitsPublicCatalog(addon) ||
        !onDemandAllowed(addon) || !onDemandAllowed(addon.manifest) || !onDemandAllowed(def) ||
        counts.get(addon.transportUrl) !== 1 || addon.transportUrl.includes("?")) return false;
    return addon.manifest.catalogs?.filter(row => row.id === id && row.type === type).length === 1;
  });
}

export function providerLabel(addon: Addon, index: number) {
  const raw = addon.manifest.name;
  const name = providerName(raw);
  const safe = (value: string) => value.length <= 80 &&
    !/[\p{Cc}\p{Cf}\ud800-\udfff]|[:/@?=\\]|(?:token|password|secret|api[_-]?key|auth)\b/iu.test(value);
  return "Source " + (index + 1) + (name && safe(raw) && safe(name) ? " · " + isolateDisplayText(name) : "");
}

/** Only present fields reported by this installation. Keep no account record
 * or transport address in the display model. Ignore conflicting declarations. */
export function providerDetails(manifest: unknown) {
  const values = new Map<string, Set<string>>();
  const note = (key: string, value?: string) => {
    const set = values.get(key) ?? new Set<string>();
    set.add(value ?? "");
    values.set(key, set);
  };
  function observe(data: unknown, headers?: Headers) {
    if (!object(data)) return;
    const fields: Record<string, string> = Object.create(null);
    headers?.forEach((raw, name) => {
      if (name.startsWith("x-")) fields[name.slice(2)] = raw;
    });
    for (const source of [data, data.user_info, data.userInfo, data.limits, fields]) {
      if (!object(source)) continue;
      for (const [name, raw] of Object.entries(source)) {
        const key = name.toLowerCase().replace(/[_-]/g, "");
        if (key === "allowedoutputformats" || key === "supportedtransports") {
          const types = new Set<string>();
          if (Array.isArray(raw)) for (const value of raw) {
            if (typeof value !== "string") continue;
            if (/^(m3u8|hls)$/i.test(value)) types.add("HLS");
            if (/^(ts|mpeg[-_]?ts)$/i.test(value)) types.add("MPEG-TS");
            if (/^(mpd|dash)$/i.test(value)) types.add("DASH");
            if (/^(mp4|rtmp|rtsp)$/i.test(value)) types.add(value.toUpperCase());
          }
          note("formats", [...types].sort().join(", "));
        } else if (key === "status") {
          const status = typeof raw === "string" && /^(active|inactive|disabled|expired|banned|suspended)$/i.test(raw)
            ? raw[0].toUpperCase() + raw.slice(1).toLowerCase() : undefined;
          note("status", status);
        } else if (key === "expdate" || key === "expiresat") {
          const date = key === "expdate" && (typeof raw === "string" || typeof raw === "number") &&
            /^[1-9]\d{8,9}$/.test(String(raw)) ? Number(raw) * 1000 :
            key === "expiresat" && typeof raw === "string" && /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,3})?Z$/.test(raw) &&
            new Date(raw).toJSON()?.slice(0, 10) === raw.slice(0, 10) ? Date.parse(raw) : NaN;
          note("expiry", Number.isFinite(date) ? new Date(date).toISOString() : undefined);
        } else if (/^(?:activecons|(?:active|max|reserved)connections)$/.test(key)) {
          const count = typeof raw === "string" && /^\d{1,9}$/.test(raw) ? Number(raw) : raw;
          note(key === "activecons" ? "activeconnections" : key, typeof count === "number" && Number.isSafeInteger(count) && count >= 0
            ? String(count) : undefined);
        }
      }
    }
  }
  observe(manifest);
  function facts() {
    const value = (key: string) => values.get(key)?.size === 1 ? [...values.get(key)!][0] : "";
    const expiry = value("expiry");
    return [value("status"), value("formats"), ...["active", "reserved", "max"].map(kind => {
      const count = value(kind + "connections");
      return count && count + " " + kind;
    }), expiry && "Expires " + new Date(expiry).toLocaleString(undefined,
      { dateStyle: "medium", timeStyle: "short", timeZone: "UTC" }) + " UTC"].filter(Boolean);
  }
  return { observe, facts };
}

type Facts = NonNullable<ReturnType<typeof recommendationFacts>>;
export type OnDemandRow = {
  addon: Addon; item: MetaItem; facts: Facts; label: string; visible(value: unknown): boolean;
};
export type OnDemandGroup = { rows: OnDemandRow[]; association?: string; separate?: boolean };

function factsFor(value: unknown, type: string) {
  if (!recommendationCard(value, type) || !titleId(value.id) || !providerName(value.name) || isSchedule(value) || !onDemandAllowed(value) ||
      value.videos != null && (!Array.isArray(value.videos) || value.videos.some(item => !object(item) || isSchedule({ type, ...item })))) return;
  return recommendationFacts(value) ?? undefined;
}

function compatible(a: Facts, b: Facts) {
  return (["year", "day", "age"] as const).every(key => a[key] === null || b[key] === null || a[key] === b[key]);
}

const title = (item: MetaItem) => item.name.trim().normalize().toLowerCase();

export function acceptsOnDemand(row: OnDemandRow, item: MetaItem) {
  const facts = factsFor(item, row.item.type);
  return !!facts && row.item.id === item.id && title(row.item) === title(item) &&
    compatible(row.facts, facts) && row.visible(item) && liveLocks().forSource(row.addon)(item);
}

// Opaque catalogue IDs are local to an installation. Only a matching typed
// public identifier with no contradictory evidence can join alternatives.
function exactKey(item: MetaItem) {
  const { id, type } = item;
  if (/^(?:tt(?!0+$)\d{7,10}|tmdb:[1-9]\d{0,9})$/.test(id)) return type + ":" + id;
}

export function onDemandGroups(rows: OnDemandRow[], separate?: ReadonlySet<string>): OnDemandGroup[] {
  const candidates = new Map<string, OnDemandRow[]>();
  const result: OnDemandGroup[] = [];
  for (const row of rows) {
    const key = exactKey(row.item);
    if (!key) { result.push({ rows: [row] }); continue; }
    const matched = candidates.get(key);
    if (matched) matched.push(row);
    else {
      const list = [row];
      candidates.set(key, list);
      result.push({ rows: list, association: key });
    }
  }
  return result.flatMap(({ rows, association }): OnDemandGroup[] => {
    if (!association || !separate || rows.length < 2 || new Set(rows.map(row => row.addon)).size !== rows.length ||
        new Set(rows.map(row => title(row.item))).size > 1 || new Set(rows.map(row => row.facts.year)).size > 1 ||
        (["day", "age"] as const).some(key => new Set(rows.flatMap(row => row.facts[key] ?? [])).size > 1))
      return rows.map(row => ({ rows: [row] }));
    const members = rows.map(({ addon, item }) => canonicalJSONHashSync(
      [addon.manifest.id, addon.transportUrl, item.type, item.id], "live-vod-member-v1")).sort();
    const key = canonicalJSONHashSync([association, title(rows[0].item), rows[0].facts.year, members], "live-vod-split-v1");
    return separate.has(key) ? rows.map(row => ({ rows: [row], association: key, separate: true })) : [{ rows, association: key }];
  });
}

/** A correction belongs to this viewer and the exact evidence reviewed. If
 * storage cannot be verified, show the alternatives separately and read-only. */
export function onDemandCorrections() {
  const grant = hiddenRecommendations();
  if (!grant?.current()) return;
  const key = liveLineupPrefix(grant.id) + "ondemand." +
    canonicalJSONHashSync([grant.key, grant.owner], "live-vod-viewer-v1");
  try {
    let raw = localStorage.getItem(key);
    if (raw && raw.length > 65536) return;
    const data: unknown = raw === null ? [] : JSON.parse(raw);
    if (!Array.isArray(data) || !data.every(id => typeof id === "string" && /^[a-f0-9]{64}$/.test(id)) ||
        new Set(data).size !== data.length) return;
    let separate = new Set<string>(data);
    const current = () => {
      try { return grant.current() && !liveLineupRetired(key) && localStorage.getItem(key) === raw && grant.current(); }
      catch { return false; }
    };
    if (!current()) return;
    return { key, current, get separate() { return separate; }, save(id: string, split: boolean) {
      if (!current() || !/^[a-f0-9]{64}$/.test(id)) return false;
      const next = new Set(separate);
      if (split) next.add(id); else next.delete(id);
      const value = next.size ? JSON.stringify([...next]) : null;
      if ((value?.length ?? 0) > 65536) return false;
      try {
        if (value === null) localStorage.removeItem(key);
        else localStorage.setItem(key, value);
        if (!grant.current() || localStorage.getItem(key) !== value || !grant.current()) return false;
        raw = value;
        separate = next;
        return true;
      } catch { return false; }
    } };
  } catch { return; }
}

export function onDemandCatalogue(refs: CatalogRef[], addons: Addon[], reports: Map<Addon, ReturnType<typeof providerDetails>>,
    visibility: ReadonlyMap<string, (value: unknown) => boolean>) {
  const targets = new Map<string, OnDemandRow | null>();
  const rank = new Map<OnDemandRow, number>();
  const locks = liveLocks();
  const rails = refs.map(({ addon, def }, index) => {
    const { transportUrl, manifest } = addon;
    const { type, id } = def;
    const position = manifest.catalogs!.indexOf(def);
    const stamp = JSON.stringify([manifest.id, manifest.version, manifest.resources, manifest.types, manifest.idPrefixes, def]);
    const source = addons.indexOf(addon);
    const label = providerLabel(addon, source);
    const permitted = locks.forSource(addon);
    const visible = visibility.get(transportUrl) ?? (() => true);
    let blocked = false;
    const current = () => addon.transportUrl === transportUrl && addon.manifest === manifest &&
      manifest.catalogs?.[position] === def && def.type === type && def.id === id &&
      manifest.catalogs.filter(row => row.id === id && row.type === type).length === 1 &&
      onDemandAllowed(addon) && onDemandAllowed(manifest) && familySource(manifest) &&
      JSON.stringify([manifest.id, manifest.version, manifest.resources, manifest.types, manifest.idPrefixes, def]) === stamp;
    const cursor = catalogPages({ addon, def }, undefined, {
      privateCatalog: true, strictPage: true, reported: reports.get(addon)?.observe,
      observePage(rows, envelope, headers, strict, redirected) {
        if (!strict || redirected || !onDemandHeaders(headers) || !onDemandAllowed(envelope) || !recommendationFacts(envelope)) blocked = true;
        if (blocked || !object(envelope) || !Array.isArray(envelope.metas)) return;
        for (const row of rows) {
          if (!object(row) || typeof row.id !== "string" || !titleId(row.id) || row.type !== type) continue;
          const key = JSON.stringify([source, type, row.id]);
          const previous = targets.get(key);
          const facts = factsFor(row, type);
          if (!facts || !visible(row) || !permitted(row) || !onDemandPermitted(addon, type, row.id, def) ||
              !supportsResource(addon, "meta", type, row.id) ||
              !supportsResource(addon, "stream", type, type === "movie" ? row.id : undefined) ||
              previous === null || previous && (previous.item.name !== row.name || !compatible(previous.facts, facts))) {
            targets.set(key, null);
          } else if (!previous) {
            const result = { addon, item: { id: row.id, type, name: String(row.name) }, facts, label, visible };
            targets.set(key, result);
            rank.set(result, index);
          } else {
            rank.set(previous, Math.min(index, rank.get(previous)!));
            for (const field of ["age", "year"] as const) previous.facts[field] ??= facts[field];
            previous.facts.day ??= facts.day;
          }
        }
      },
    });
    return { addon, cursor, current, label, type, blocked: () => blocked };
  });
  return {
    rails,
    current: () => locks.available && locks.current() && rails.every(rail => rail.current()),
    rows: () => {
      const blocked = new Set(rails.filter(rail => rail.blocked()).map(rail => rail.addon));
      return [...targets.values()].filter((row): row is OnDemandRow => !!row && !blocked.has(row.addon))
        .sort((a, b) => rank.get(a)! - rank.get(b)!);
    },
  };
}
