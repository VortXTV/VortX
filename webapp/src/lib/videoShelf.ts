import { hiddenRecommendations } from "./hiddenRecommendations";
import { liveLocks } from "./liveLocks";
import { movieCountSlot, seriesLocalKey, titleChoicesRetired } from "./profiles";
import { libraryText } from "./store";
import { sessionOwner } from "./vault";

type Target = { kind: "video" | "channel" | "playlist"; id: string };
export type VideoEntry = Target & { label: string; pinned: boolean; queued: boolean };
const base = "https://www.youtube.com/";
const videoId = /^[A-Za-z0-9_-]{11}$/;
export function videoLink({ kind, id }: Target): string | undefined {
  if (typeof id !== "string") return;
  if (kind === "video" && videoId.test(id)) return base + "watch?v=" + id;
  if (kind === "channel" && /^UC[A-Za-z0-9_-]{22}$/.test(id)) return base + "channel/" + id;
  if (kind === "channel" && /^@[A-Za-z0-9_.-]{3,30}$/.test(id)) return base + id;
  if (kind === "playlist" && /^PL[A-Za-z0-9_-]{10,62}$/.test(id)) return base + "playlist?list=" + id;
}

// Parse the exact wire spelling before a URL implementation can normalise a host, path or query.
export function parseVideoLink(source: unknown): Target | undefined {
  if (typeof source !== "string" || source.length > 1024) return;
  if (videoId.test(source)) return { kind: "video", id: source };
  const match = /^https:\/\/(youtu\.be|(?:(?:www|m)\.)?youtube\.com)\/([A-Za-z0-9_@./-]+)(?:\?([A-Za-z0-9_=&.-]+))?$/.exec(source);
  if (!match) return;
  const [, host, path, query] = match;
  const short = host === "youtu.be";
  const target = short ? "" : path === "watch" ? "v" : path === "playlist" ? "list" : "";
  const params = new Map<string, string>();
  for (const pair of query?.split("&") ?? []) {
    const [name, value, extra] = pair.split("=");
    if (!name || !value || value.length > 256 || extra !== undefined || params.has(name) ||
        (name !== target && !/^(si|feature|t|start|pp|ab_channel|utm_(source|medium|campaign|term|content))$/.test(name))) return;
    params.set(name, value);
  }
  const ref: Target = { kind: "video", id: "" };
  if (short) ref.id = path;
  else if (target) {
    ref.kind = target === "v" ? "video" : "playlist";
    ref.id = params.get(target) ?? "";
  } else if (path.startsWith("shorts/") || path.startsWith("live/")) ref.id = path.slice(path.indexOf("/") + 1);
  else if (path.startsWith("channel/UC") || path.startsWith("@")) {
    ref.kind = "channel";
    ref.id = path.startsWith("@") ? path : path.slice(8);
  }
  if (videoLink(ref)) return ref;
}

export function videoLabel(value: unknown): string | undefined {
  if (typeof value !== "string" ||
      /[\p{Cc}\p{Cf}\u2028\u2029\/\\<>]|www\.|(?:data|file|magnet|javascript):|(?:token|password|key|auth)\s*=/iu.test(value)) return;
  const label = value.trim();
  if (label.length <= 80 && (!label || libraryText(label))) return label;
}
export const validVideoLabel = (value: unknown) => typeof value === "string" && videoLabel(value) === value;
export const videoIdentity = ({ id }: Target) => id.startsWith("@") ? id.toLowerCase() : id;
export const videoLimit = 100;
function validEntries(rows: VideoEntry[]): boolean {
  return Array.isArray(rows) && rows.length <= videoLimit && rows.every(row =>
    row && Object.keys(row).length === 5 && videoLink(row) && validVideoLabel(row.label) &&
    typeof row.pinned === "boolean" && typeof row.queued === "boolean" && (!row.queued || row.kind === "video")) &&
    new Set(rows.map(videoIdentity)).size === rows.length;
}

/** A device-only collection using the same viewer, generation and removal rules as the local queue. */
export function videoShelf() {
  const { mode, session } = sessionOwner();
  if (mode !== "guest" && mode !== "persisted") return;
  const viewer = hiddenRecommendations(), locks = liveLocks();
  if (!viewer || locks.restricted) return;
  const { id, binding, owner } = viewer;
  const slot = movieCountSlot(id);
  const key = seriesLocalKey("videos", session, id, binding);
  const current = () => slot !== null && viewer.current() && locks.current() && !titleChoicesRetired(key) &&
    movieCountSlot(id) === slot && viewer.current();
  if (!current()) return;
  function read() {
    try {
      if (!current()) return;
      let raw = localStorage.getItem(key);
      if (raw !== null && raw.length > 65536) return;
      const data = raw === null ? { owner, entries: [] } : JSON.parse(raw);
      // Only this writer's exact envelope can establish ownership. Parsing alone silently
      // accepts duplicate owner fields, which must never authorise a clear.
      if (raw !== null && JSON.stringify(data) !== raw) return;
      if (data?.owner !== owner || Object.keys(data).length !== 2 || !("entries" in data)) return;
      const damaged = !validEntries(data.entries);
      const entries: VideoEntry[] = damaged ? [] : data.entries;
      // Older queues carried pins. Preserve their insertion order without writing on read.
      for (const row of entries) if (row.queued) row.pinned = false;
      const matches = () => {
        try { return current() && localStorage.getItem(key) === raw && current(); }
        catch { return false; }
      };
      if (!matches()) return;
      return {
        entries, damaged, matches,
        save(entries: VideoEntry[]) {
          try {
            if ((damaged && entries.length) || !validEntries(entries)) return false;
            const text = entries.length ? JSON.stringify({ owner, entries }) : null;
            if (!matches()) return false;
            if (text === null) localStorage.removeItem(key);
            else localStorage.setItem(key, text);
            raw = text;
            return matches();
          } catch { return false; }
        },
      };
    } catch { return; }
  }
  return { key, current, read };
}
