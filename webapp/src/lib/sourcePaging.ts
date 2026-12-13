import type { RankedGroup } from "./streamRanking";
import type { Stream } from "./types";

/** Keep the original group and its ranked index: paging must never change what a click plays. */
export interface SourceRow {
  group: RankedGroup;
  stream: Stream;
  index: number;
}

export function sourceRows(groups: readonly RankedGroup[]): SourceRow[] {
  return groups.flatMap((group) => group.streams.map((stream, index) => ({ group, stream, index })));
}

/** Apply a list-only limit after sorting. Group identity is the actual installation response,
 *  since two installations may share a display name or even a transport base. */
export function firstPerAddon(rows: SourceRow[], count: number): SourceRow[] {
  const seen = new Map<RankedGroup, number>();
  return rows.filter(({ group }) => {
    const index = seen.get(group) ?? 0;
    seen.set(group, index + 1);
    return index < count;
  });
}

export function paginateSourceRows(rows: readonly SourceRow[], requestedPage: number, pageSize = 40) {
  const size = Number.isFinite(pageSize) ? Math.max(1, Math.floor(pageSize)) : 40;
  const total = rows.length;
  const pageCount = Math.max(1, Math.ceil(total / size));
  const page = Number.isFinite(requestedPage)
    ? Math.min(Math.max(0, Math.floor(requestedPage)), pageCount - 1) : 0;
  const start = page * size;
  const visible = rows.slice(start, start + size);
  return { rows: visible, page, pageCount, total,
    first: total === 0 ? 0 : start + 1, last: total === 0 ? 0 : start + visible.length };
}

const streamFields = new Set(["url", "infoHash", "fileIdx", "name", "title", "description", "behaviorHints"]);
const hintFields = new Set(["filename", "bingeGroup", "notWebReady"]);

/** A file inside one requested film or episode. Labels can veto a match, never establish it.
 *  Leave unknown fields (such as track selection, DRM or proxy settings) on separate rows. */
function fileEvidence(s: Stream) {
  const hints = s.behaviorHints;
  if (typeof s.infoHash !== "string" || !/^[a-f0-9]{40}$/i.test(s.infoHash) || /^0+$/.test(s.infoHash) ||
      typeof s.fileIdx !== "number" || !Number.isInteger(s.fileIdx) || s.fileIdx < 0 || s.fileIdx > 0xffff_ffff ||
      typeof s.url !== "string" || !/^https?:\/\//i.test(s.url) || Object.keys(s).some(key => !streamFields.has(key)) ||
      (hints !== undefined && (!hints || typeof hints !== "object" || Array.isArray(hints) ||
        Object.keys(hints).some(key => !hintFields.has(key)) ||
        (hints.notWebReady !== undefined && hints.notWebReady !== false)))) return null;
  const fields = [s.name, s.title, s.description, hints?.filename, hints?.bingeGroup];
  if (fields.some(value => value !== undefined && typeof value !== "string")) return null;
  let route: URL;
  try { route = new URL(s.url); } catch { return null; }
  // A query or fragment may select another cut or track. Do not parse or copy route options.
  if (route.search || route.hash || route.username || route.password || /\.(m3u8|mpd)$/i.test(route.pathname)) return null;
  return { key: JSON.stringify([s.infoHash.toLowerCase(), s.fileIdx, ...fields]), route: route.href };
}

/** Display only, after all limits and paging. Keep the first source in place and the
 *  original row objects for every route. No combined stream or shared availability. */
export function fileAlternatives(rows: readonly SourceRow[], eligible: (stream: Stream) => boolean) {
  const result: { first: SourceRow; position: number; alternatives: SourceRow[] }[] = [];
  const files = new Map<string, { alternatives: SourceRow[]; routes: Set<string> }>();
  rows.forEach((row, position) => {
    const evidence = fileEvidence(row.stream);
    const alternatives: SourceRow[] = [];
    if (evidence && eligible(row.stream)) {
      const { key, route } = evidence;
      const seen = files.get(key);
      if (!seen) files.set(key, { alternatives, routes: new Set([route]) });
      else if (!seen.routes.has(route)) {
        seen.routes.add(route);
        seen.alternatives.push(row);
        return;
      }
    }
    result.push({ first: row, position, alternatives });
  });
  return result;
}
