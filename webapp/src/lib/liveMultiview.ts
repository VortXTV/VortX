import { fetchStreams, manifestWallLimit, supportsResource } from "./addon";
import { eventLabel } from "./liveAgenda";
import { linearStation } from "./liveAlternatives";
import type { LiveGuideChannel } from "./liveGuide";
import { indirect, limit, object, wallHeaders } from "./liveMultiviewPolicy";
import type { Addon, AddonCatalogDef, Stream } from "./types";

/** A direct URL never authorises a second protocol, a local endpoint or a provider action. */
export function liveAddress(raw: string): URL | undefined {
  if (!/^https:\/\/[a-z0-9.-]+\//i.test(raw) || raw.length > 4096 || /[\s\\#]/.test(raw)) return;
  try {
    const url = new URL(raw);
    const host = url.hostname;
    if (url.port || url.username || url.password || host.length > 253 || !/\.[a-z]{2,63}$/.test(host) ||
        /\.(?:localhost|local|internal|lan|home|arpa|onion)$/.test(host) ||
        !host.split(".").every(label => /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label))) return;
    const path = decodeURIComponent(raw.slice(8));
    if (/[:][\\/]|[\p{Cc}\p{Cf}\\]|%[a-f0-9]{2}/iu.test(path) || indirect.test(path) ||
        /\/(?:catch[-_]?up|time[-_]?shift|vod|archive|replay)(?:[./?_-]|$)/i.test(path)) return;
    for (const key of url.searchParams.keys())
      if (/^(?:action|operation|op|url|file|cmd|command|redirect|destination|target|start|utc|timeshift|catchup)$/i.test(key)) return;
    return url;
  } catch { return; }
}

/** Accept only a direct HLS locator and display fields. In particular, unknown routes and
 *  file/download hints cannot hitch a ride on a seemingly playable URL. */
export function directLive(row: Stream): URL | undefined {
  if (!row || typeof row.url !== "string" || !limit(row, "direct")) return;
  const url = liveAddress(row.url);
  if (!url || !/\.m3u8$/i.test(url.pathname)) return;
  return url;
}

// Signatures and alternate percent spellings cannot create new rights or a second stream.
export function liveIdentity(url: URL): string {
  return url.origin + decodeURIComponent(url.pathname);
}

function envelopeLimit(data: Record<string, unknown>, type: string, id: string) {
  const fields = { ...data };
  delete fields.streams;
  if ("url" in fields) return 0;
  for (const [name, value] of Object.entries(fields)) {
    const key = name.replace(/[_-]/g, "").toLowerCase();
    if (/^(?:id|channelid|stationid|videoid)$/.test(key)) {
      if (value !== id) return 0;
    } else if (/^(?:type|channeltype)$/.test(key)) {
      if (value !== type) return 0;
    } else if (/^(?:cachemaxage|stalerevalidate|staleerror)$/.test(key)) {
      if (typeof value !== "number" || !Number.isSafeInteger(value) || value < 0) return 0;
    } else continue;
    delete fields[name];
  }
  return limit(fields, "direct");
}

export interface WallStation {
  channel: LiveGuideChannel;
  label: string;
  addon: Addon;
  provider: string;
  limit(): number;
  acceptsStation?: (transport: string) => boolean;
}

// A guide read may finish after the wall opens. A station object lives for one listing only.
const scheduleLimits = new WeakMap<LiveGuideChannel, number>();
export function observeWallSchedule(channel: LiveGuideChannel, headers: Headers, strict: boolean,
  data: unknown = {}, meta: unknown = {}) {
  const { allowed, capacity } = wallHeaders(headers);
  const ceiling = strict && allowed ? Math.min(capacity, limit(data), limit(meta)) : 0;
  if (ceiling < 4) scheduleLimits.set(channel, Math.min(scheduleLimits.get(channel) ?? 4, ceiling));
}

/** Keep only stricter bounds. Hidden channels and catalogue rows never turn into stream requests. */
export function wallSource(addon: Addon, def: AddonCatalogDef, unique: boolean) {
  const { manifest, transportUrl } = addon;
  const base = liveAddress(transportUrl);
  const restrictions = new Map<string, number>();
  let catalogue = 4, provider = 4;
  return {
    observe(rows: readonly unknown[], envelope: unknown, headers: Headers, strict: boolean, redirected: boolean) {
      const policy = wallHeaders(headers);
      if (!redirected) provider = Math.min(provider, policy.capacity, limit(envelope, "capacity"));
      catalogue = strict && !redirected && policy.allowed ? Math.min(catalogue, limit(envelope)) : 0;
      for (const row of rows) {
        if (!object(row) || typeof row.id !== "string") continue;
        const type = typeof row.type === "string" && row.type ? row.type : def.type;
        const key = JSON.stringify([type, row.id]);
        restrictions.set(key, Math.min(restrictions.get(key) ?? 4, limit(row)));
      }
    },
    addon,
    ceiling(channel: LiveGuideChannel): number {
      if (!unique || !base || base.search || addon.transportUrl !== transportUrl || addon.manifest !== manifest ||
          channel.addonBase !== transportUrl || !supportsResource(addon, "stream", channel.type, channel.id) ||
          indirect.test(manifest.id) || indirect.test(manifest.name)) return 0;
      const station = restrictions.get(JSON.stringify([channel.type, channel.id]));
      let cap = Math.min(provider, limit(addon), limit(manifest), manifestWallLimit(manifest));
      if (station !== undefined) cap = Math.min(cap, limit(def), catalogue, station);
      for (const item of manifest.resources ?? []) {
        if (typeof item !== "object" || (item.name !== "stream" && (item.name !== "catalog" || station === undefined))) continue;
        const stream = item.name === "stream";
        if (item.types?.length && !item.types.includes(stream ? channel.type : def.type)) continue;
        if (item.idPrefixes?.length && !item.idPrefixes.some(prefix => (stream ? channel.id : def.id).startsWith(prefix))) continue;
        cap = Math.min(cap, limit(item));
      }
      return cap;
    },
  };
}

export function wallStations(visible: LiveGuideChannel[], sources: ReturnType<typeof wallSource>[],
  installed: Set<string>, numbers: Map<string, number>, admitted?: (channel: LiveGuideChannel) => boolean): WallStation[] {
  const stations: WallStation[] = [];
  const byBase = new Map<string, typeof sources>();
  for (const source of sources) {
    const base = source.addon.transportUrl;
    if (!byBase.has(base)) byBase.set(base, []);
    byBase.get(base)!.push(source);
  }
  const sourceNumbers = new Map([...byBase.keys()].map((base, i) => [base, i + 1]));
  for (const channel of visible) {
    const { type, id, addonBase, stationKey } = channel;
    const candidates = byBase.get(addonBase);
    if (!candidates || !installed.has(addonBase) || !linearStation(type) || channel.ambiguousStation ||
        !id || id.trim() !== id || id.length > 512 || /[\p{Cc}\p{Cf}\uD800-\uDFFF/\\?#]|(?:token|api[_-]?key|password)=/iu.test(id) ||
        indirect.test(id) || id === "." || id === "..") continue;
    const ceiling = () => Math.min(scheduleLimits.get(channel) ?? 4, ...candidates.map(source => source.ceiling(channel)));
    if (!ceiling()) continue;
    const number = numbers.get(stationKey);
    const position = number ? "Channel " + number : "Position " + (stations.length + 1);
    const name = eventLabel(channel.name, "");
    stations.push({ channel, addon: candidates[0].addon, provider: new URL(addonBase).origin, limit: ceiling,
      acceptsStation: transport => transport === addonBase && channel.addonBase === addonBase &&
        channel.type === type && channel.id === id && channel.stationKey === stationKey && !!admitted?.(channel) && ceiling() > 0,
      label: [name, position, "Source " + sourceNumbers.get(addonBase)].filter(Boolean).join(" · ") });
  }
  return stations;
}

export async function resolveWallStation(station: WallStation, current: () => boolean, signal: AbortSignal,
  restrict: (cap: number) => void) {
  const { type, id } = station.channel;
  let ceiling = 0, answered = false;
  let policy = { capacity: 4, allowed: true };
  const withdrawn = new Set<string>();
  const groups = await fetchStreams([station.addon], type, id, {
    current, signal, privateCatalog: true, foreground: true, focusedTitle: true,
    acceptsStation: transport => current() && !!station.acceptsStation?.(transport),
    observeHeaders(headers) {
      policy = wallHeaders(headers);
      // Retiring this request too soon could discard a still lower limit in the body.
      if (!policy.capacity) restrict(0);
    },
    acceptResponse(data, _headers, strict) {
      if (!current() || !object(data)) return false;
      answered = true;
      // An unusable source can still report a lower account limit, even without a media URL.
      let capacity = Math.min(policy.capacity, limit(data, "capacity"));
      if (Array.isArray(data.streams)) for (const row of data.streams) {
        if (object(row)) capacity = Math.min(capacity, limit(row, "capacity"));
      }
      if (capacity < 4) restrict(capacity);
      if (!current() || !strict || !policy.allowed ||
          !Array.isArray(data.streams) || data.streams.length > 256) return false;
      ceiling = envelopeLimit(data, type, id);
      for (const row of data.streams) {
        if (typeof row?.url !== "string") continue;
        const address = liveAddress(row.url);
        if (address && /\.m3u8$/i.test(address.pathname) && !directLive(row)) withdrawn.add(liveIdentity(address));
      }
      return current() && ceiling > 0;
    },
  });
  if (!answered && current() && policy.capacity < 4) restrict(policy.capacity);
  if (!current() || groups.length !== 1 || groups[0].transportUrl !== station.channel.addonBase) return;
  if (!answered) throw new Error("Stream provider unavailable");
  for (const row of groups[0].streams) {
    const url = directLive(row);
    if (!url || withdrawn.has(liveIdentity(url))) continue;
    return { url, limit: Math.min(station.limit(), ceiling) };
  }
}

// There is no browser API for an exact free-decoder count. Reserve before reading a stream,
// back off on constrained devices/connections, and lower this further after an actual decode failure.
export function wallDevice() {
  const device = navigator as Navigator & { deviceMemory?: number; connection?: EventTarget & {
    effectiveType?: string; saveData?: boolean } };
  const link = device.connection;
  const cores = device.hardwareConcurrency || 4;
  const memory = device.deviceMemory ?? Infinity;
  const ceiling = device.onLine === false ? 0 :
    link?.saveData || /^(?:slow-)?2g$/.test(link?.effectiveType ?? "") || cores <= 2 || memory <= 2 ? 1 :
    link?.effectiveType === "3g" || cores <= 4 || memory <= 4 ? 2 : 4;
  return { link, ceiling };
}
