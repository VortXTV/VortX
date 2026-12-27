import type { StreamGroup } from "./addon";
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

const PAGE_SIZE = 40;

export function paginateSourceRows(rows: readonly SourceRow[], requestedPage: number, pageSize = PAGE_SIZE) {
  const size = Number.isFinite(pageSize) ? Math.max(1, Math.floor(pageSize)) : PAGE_SIZE;
  const total = rows.length;
  const pageCount = Math.max(1, Math.ceil(total / size));
  const page = Number.isFinite(requestedPage)
    ? Math.min(Math.max(0, Math.floor(requestedPage)), pageCount - 1) : 0;
  const start = page * size;
  const visible = rows.slice(start, start + size);
  return { rows: visible, page, pageCount, total,
    first: total === 0 ? 0 : start + 1, last: total === 0 ? 0 : start + visible.length };
}

function focusedPosition(rows: readonly SourceRow[], sections: SourceRow[][], focused: Stream): number {
  const position = rows.findIndex(row => row.stream === focused);
  if (position >= 0) return position;
  // With Top 3, a revealed match travels with its installation's last numbered row
  // in this section. A split list can also have three entries from it in the other section.
  for (const section of sections) {
    const match = section.find(row => row.stream === focused);
    if (!match) continue;
    for (let i = rows.length - 1; i >= 0; i--) {
      if (rows[i].group === match.group && section.includes(rows[i])) return i;
    }
  }
  return -1;
}

export interface AddonWindow {
  group: RankedGroup;
  shown: number;
  total: number;
  more?: () => SourceRow;
  earlier?: () => SourceRow;
  fewer?: () => SourceRow;
}

/** Each visible installation can reveal its next matches without changing the numbered page.
 *  The two split sections have independent cursors, even on the same page. */
export class SourcePage {
  private index: number;
  private readonly offsets = [new WeakMap<StreamGroup, number>(), new WeakMap<StreamGroup, number>()];

  constructor(index = 0) { this.index = index; }

  /** Follow a focused file only after a provider update, in the new filtered and sorted order.
   *  An expanded installation may already show that file outside the numbered page. */
  project(rows: readonly SourceRow[], visible: readonly RankedGroup[], installs: readonly StreamGroup[],
    sections: [SourceRow[], SourceRow[]], focused?: Stream) {
    const page = paginateSourceRows(rows, this.index);
    const expanded = this.expand(visible, installs, sections, page.rows);
    if (focused && page.pageCount > 1 && !expanded.rows.some(row => row.stream === focused)) {
      const position = focusedPosition(rows, sections, focused);
      if (position >= 0) {
        const next = paginateSourceRows(rows, Math.floor(position / PAGE_SIZE));
        const matches = this.expand(visible, installs, sections, next.rows);
        if (matches.rows.some(row => row.stream === focused)) {
          this.index = next.page;
          return { page: next, expanded: matches };
        }
      }
    }
    return { page, expanded };
  }

  expand(visible: readonly RankedGroup[], installs: readonly StreamGroup[],
    sections: [SourceRow[], SourceRow[]], base: readonly SourceRow[]) {
    const controls = new Map<SourceRow, AddonWindow>();
    if (base.length === sections[0].length + sections[1].length) {
      return { rows: base, boundary: sections[0].length, controls, added: 0 };
    }
    // Ranking and filtering rebuild the group wrappers, but preserve installation order and
    // the original Stream objects. Deferred add-ons may shift every displayed group number.
    const owners = new Map<RankedGroup, StreamGroup>();
    let slot = 0;
    for (const group of visible) {
      if (!group.streams.length) continue;
      while (slot < installs.length) {
        const install = installs[slot++];
        if (!install.streams.includes(group.streams[0])) continue;
        owners.set(group, install);
        break;
      }
    }

    const keep = new Set(base);
    const targets = sections.flatMap((rows, section) => {
      const buckets = new Map<RankedGroup, { group: RankedGroup; rows: SourceRow[]; end: number; section: number }>();
      for (const row of rows) {
        let bucket = buckets.get(row.group);
        if (!bucket) {
          bucket = { group: row.group, rows: [], end: 0, section };
          buckets.set(row.group, bucket);
        }
        bucket.rows.push(row);
        if (keep.has(row)) bucket.end = bucket.rows.length;
      }
      return [...buckets.values()].filter(b => b.end > 0 && b.end < b.rows.length);
    });

    // At most three extra pages across all controls. After that, page the additional rows,
    // preserving the original 40 and providing an explicit way back to earlier results.
    const cap = Math.floor(120 / Math.max(1, targets.length));
    const step = Math.min(40, cap);
    for (const { group, rows, end, section } of targets) {
      const install = owners.get(group);
      if (!install) continue;
      const offsets = this.offsets[section];
      const through = Math.min(rows.length, end + (offsets.get(install) ?? 0));
      const start = Math.max(end, through - cap);
      for (let i = start; i < through; i++) keep.add(rows[i]);
      const move = (offset: number, focus: number) => () => {
        offsets.set(install, Math.min(offset, rows.length - end));
        return rows[focus];
      };
      const previous = Math.floor((through - end - 1) / step) * step;
      const button: AddonWindow = { group, shown: 0, total: rows.length };
      if (through < rows.length) button.more = move(through - end + step, through);
      if (start > end) button.earlier = move(previous, Math.max(end, end + previous - cap));
      if (through > end) button.fewer = move(0, end - 1);
      for (const row of rows) if (keep.has(row)) {
        button.shown++;
        controls.set(row, button);
      }
    }
    const [first, second] = sections.map(section => section.filter(row => keep.has(row)));
    return { rows: first.concat(second), boundary: first.length, controls, added: keep.size - base.length };
  }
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

/** Preserve the numbered page and any expanded add-ons. Index only files on this page,
 *  then attach verified routes from the same filtered, limited list. Keep the actual rows
 *  so two providers never inherit each other's availability, badges or playback options. */
export function fileAlternatives(rows: readonly SourceRow[], eligible: (stream: Stream) => boolean,
  listing: readonly SourceRow[] = rows) {
  const result: { first: SourceRow; position: number; alternatives: SourceRow[]; otherPages: SourceRow[] }[] = [];
  const files = new Map<string, { alternatives: SourceRow[]; otherPages: SourceRow[]; routes: Set<string> }>();
  rows.forEach((row, position) => {
    const evidence = fileEvidence(row.stream);
    const alternatives: SourceRow[] = [], otherPages: SourceRow[] = [];
    if (evidence && eligible(row.stream)) {
      const { key, route } = evidence;
      const seen = files.get(key);
      if (!seen) files.set(key, { alternatives, otherPages, routes: new Set([route]) });
      else if (!seen.routes.has(route)) {
        seen.routes.add(route);
        seen.alternatives.push(row);
        return;
      }
    }
    result.push({ first: row, position, alternatives, otherPages });
  });
  if (files.size && listing !== rows) {
    const onPage = new Set(rows);
    for (const row of listing) {
      if (onPage.has(row)) continue;
      const evidence = fileEvidence(row.stream);
      if (!evidence) continue;
      const file = files.get(evidence.key);
      if (!file || file.routes.has(evidence.route) || !eligible(row.stream)) continue;
      file.routes.add(evidence.route);
      file.otherPages.push(row);
    }
  }
  return result;
}
