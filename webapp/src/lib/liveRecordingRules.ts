import { guideText, type LiveGuideProgramme } from "./liveGuide";
import { canonicalJSONHashSync } from "./nativeProfileEvents";

export const PADDING = [0, 2, 5, 10];
export const KINDS = { once: "One programme", series: "Series", days: "Weekly or daily", keyword: "Title keyword" };
type Options = { kind: keyof typeof KINDS; days: number[]; keyword: string; skipReruns: boolean; before: number; after: number };
export type RecordingRule = Omit<Options, "keyword"> & {
  station: string; event: string; start: number; end: number; match: string;
};

export const stationId = (key: unknown): key is string => typeof key === "string" && /^station\.[a-f0-9]{64}$/.test(key);
export const digest = (key: unknown): key is string => typeof key === "string" && /^[a-f0-9]{64}$/.test(key);
const validTime = (value: number) => Number.isSafeInteger(value) && value > 0 && value <= 8.64e15;

export function validRule(row: RecordingRule): boolean {
  return !!row && Object.keys(row).length === 10 && Object.prototype.hasOwnProperty.call(KINDS, row.kind) &&
    stationId(row.station) && digest(row.event) && digest(row.match) && validTime(row.start) && validTime(row.end) &&
    row.end > row.start && row.end - row.start <= 24 * 3600000 && PADDING.includes(row.before) && PADDING.includes(row.after) &&
    typeof row.skipReruns === "boolean" && Array.isArray(row.days) && row.days.length <= 7 &&
    (row.kind === "days" ? row.days.length > 0 : row.days.length === 0) &&
    new Set(row.days).size === row.days.length && row.days.every(day => Number.isInteger(day) && day >= 0 && day <= 6);
}

const word = (token: string) => canonicalJSONHashSync(token, "recording-keyword-v1");
const actual = (show: LiveGuideProgramme) => !show.recordingDenied && !show.estimatedEnd && !show.ambiguousStart && !!show.occurrence &&
  validTime(show.start) && validTime(show.end) && show.end > show.start && show.end - show.start <= 86400000;

/** Only station-bound provider IDs can create a schedule. Match a whole folded
 * title word without writing the viewer's query or programme title to disk. */
export function ruleFor(show: LiveGuideProgramme, options: Options): RecordingRule | undefined {
  if (!actual(show) || !show.occurrence) return;
  const { kind, before, after, skipReruns } = options;
  const { stationKey: station, event } = show.occurrence;
  let match = event;
  if (kind === "series") {
    if (!show.seriesKey) return;
    match = show.seriesKey;
  } else if (kind === "keyword") {
    const token = guideText(options.keyword);
    if (!/^[\p{L}\p{N}\p{M}]{1,48}$/u.test(token)) return;
    match = word(token);
  }
  const row = { station, event, match, kind, start: show.start, end: show.end, before, after, skipReruns,
    days: kind === "days" ? [...options.days] : [] };
  return validRule(row) ? row : undefined;
}

const begin = (rule: RecordingRule, row: { start: number } = rule) => row.start - rule.before * 60000;
export const finish = (rule: RecordingRule, row: { end: number } = rule) => row.end + rule.after * 60000;

export function overlaps(a: RecordingRule, b: RecordingRule): boolean {
  return begin(a) < finish(b) && begin(b) < finish(a);
}

export function matches(rule: RecordingRule, show: LiveGuideProgramme, now: number): boolean {
  if (!actual(show) || show.occurrence?.stationKey !== rule.station || (rule.skipReruns && show.repeat) ||
      now < begin(rule, show) || now >= finish(rule, show) || show.start < rule.start) return false;
  switch (rule.kind) {
    case "once": return show.occurrence.event === rule.event && show.start === rule.start && show.end === rule.end;
    case "series": return show.seriesKey === rule.match;
    case "keyword": return !!guideText(show.title.slice(0, 512)).match(/[\p{L}\p{N}\p{M}]+/gu)?.some(token => word(token) === rule.match);
    case "days": {
      const selected = new Date(rule.start), date = new Date(show.start);
      return rule.days.includes(date.getDay()) && selected.getHours() === date.getHours() &&
        selected.getMinutes() === date.getMinutes() && selected.getSeconds() === date.getSeconds();
    }
  }
}

export function dueNow(rules: RecordingRule[], list: LiveGuideProgramme[], now: number, completed: Set<string>) {
  let result: { rule: RecordingRule; show: LiveGuideProgramme; conflict: boolean } | undefined;
  for (const rule of rules) for (const show of list) {
    if (!show.occurrence || completed.has(show.occurrence.event) || !matches(rule, show, now)) continue;
    if (!result) result = { rule, show, conflict: false };
    else if (result.show.occurrence?.event !== show.occurrence.event) result.conflict = true;
  }
  return result;
}
