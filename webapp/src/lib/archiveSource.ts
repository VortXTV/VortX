import type { Stream } from "./types";

const formats = { rarUrls: "RAR", zipUrls: "ZIP", "7zipUrls": "7z", tgzUrls: "TGZ", tarUrls: "TAR" };
const keys = Object.keys(formats) as (keyof typeof formats)[];
const marker = Symbol("unavailable archive");
interface Notice {
  ordinal: number;
  kind: keyof typeof formats;
  name: string;
  description: string;
  member?: number;
  lengths: (number | null)[];
}
type Row = Stream & Record<string, unknown> & { [marker]?: Notice };
const owns = (row: object, key: PropertyKey) => Object.prototype.hasOwnProperty.call(row, key);

/** Presence is decisive, including null. Check raw rows as well as the inert display projection. */
export function hasArchive(value: unknown): boolean {
  return !!value && typeof value === "object" && (owns(value, marker) || keys.some(key => owns(value, key)));
}

// No locator, pattern, provider label or playback hint escapes this check. Preserve the
// original order and distinguish a missing length or member from an explicit file zero.
function volumes(value: unknown): Notice["lengths"] | null {
  if (!Array.isArray(value) || value.length < 1 || value.length > 128) return null;
  const encoder = new TextEncoder(), seen = new Set<string>(), lengths: Notice["lengths"] = [];
  let budget = 65536, total = 0;
  for (const part of value) {
    if (!Array.isArray(part) || (part.length !== 1 && part.length !== 2)) return null;
    const [handle, size] = part;
    if (typeof handle !== "string" || !handle || handle.length > 8192 || handle.trim() !== handle ||
        /\p{Cc}/u.test(handle) || seen.has(handle)) return null;
    const bytes = encoder.encode(handle).length;
    if (bytes > 8192 || (budget -= bytes) < 0) return null;
    seen.add(handle);
    if (size != null && (!Number.isSafeInteger(size) || size <= 0 || !Number.isSafeInteger(total += size))) return null;
    lengths.push(size ?? null);
  }
  return lengths;
}

export function archiveNotice(value: unknown, ordinal = 0): Notice | undefined {
  if (!hasArchive(value)) return;
  const row = value as Row;
  if (row[marker]) return row[marker];
  const kinds = keys.filter(key => owns(row, key));
  const name = formats[kinds[0]] + " archive";
  const member = typeof row.fileIdx === "number" && Number.isInteger(row.fileIdx) && row.fileIdx >= 0 &&
    row.fileIdx <= 65535 ? row.fileIdx : undefined;
  const hinted = (row.behaviorHints as { vortx?: { fileIdx?: unknown } } | undefined)?.vortx?.fileIdx;
  const lengths = volumes(row[kinds[0]]);
  let reason: string;
  if (kinds.length !== 1 || (hinted != null && hinted !== member) ||
      ["url", "ytId", "infoHash", "externalUrl", "nzbUrl", "nzbUrls"].some(key => row[key] != null)) {
    reason = "The source gives conflicting archive details.";
  } else if (!lengths) {
    reason = "The archive parts are missing or invalid.";
  } else if ((row.fileIdx != null && member === undefined) ||
      (row.fileMustInclude != null && (!Array.isArray(row.fileMustInclude) || row.fileMustInclude.length))) {
    reason = "The requested archive filter or file number is unsupported.";
  } else {
    reason = kinds[0] === "rarUrls" || kinds[0] === "7zipUrls"
      ? "This player cannot open archive members." : "This archive format is unsupported.";
  }
  return { ordinal, kind: kinds[0], name, description: "Unavailable · " + reason, member, lengths: lengths ?? [] };
}

export function displayStream(row: Stream, ordinal: number): Stream {
  const notice = archiveNotice(row, ordinal);
  if (!notice) return row;
  const display: Row = { name: notice.name, description: notice.description, [notice.kind]: [], [marker]: notice };
  return display;
}
