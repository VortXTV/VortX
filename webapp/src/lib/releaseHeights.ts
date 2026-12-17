export const LABELLED_SEEDERS = /(?<![a-z0-9])seed(er)?s?\s*:\s*([0-9]+)/;

// Consume a complete dimension before looking for standalone heights. The
// width of a 720 × 576 file is itself a familiar number, but is never its tier.
export const HEIGHT = /(?<![a-z0-9])(?:\d{3,5}\s*[x×]\s*)?(2160|1440|1080|720|576|540|480|360|240)[pi]?(?![a-z0-9])/g;
// An unsupported height still makes the preceding number a width. Keep
// separately labelled codecs such as "1080 x264" out of this check.
const WIDTH_SUFFIX = /\s*(?:×|x(?!26[45](?![a-z0-9])))\s*(\d{3,5})[pi]?(?![a-z0-9])/y;
// A non-standard height is still evidence in a file comparison, even without a ranking tier.
export const DIMENSION = new RegExp(String.raw`(?<![a-z0-9])\d{3,5}${WIDTH_SUFFIX.source}`, "g");
const MEASURE_SUFFIX = /(?:\.\d+)?\s*[kmgt]i?b(?![a-z0-9])|\s+seed(?:er)?s\s+\d+\s+(?:peers?|leechers?)(?![a-z0-9]|\s*[:0-9])|\s+(?:seed(?:er)?s|peers?|leechers?)(?![a-z0-9]|\s*[:0-9])/y;
const COUNT_PREFIX = new RegExp([
  LABELLED_SEEDERS.source, /(?<![a-z0-9])(?:seeds|seeders?|peers?|leechers?)[:\s]+\d+/.source,
].join("|"), "y");

// Check bare heights only. Keep "1080 Seeds 2160 | Peers 7" distinct from "2160 seeders 7 peers".
function measuredNumber(t: string, start: number, end: number, display: boolean): boolean {
  WIDTH_SUFFIX.lastIndex = end;
  if (WIDTH_SUFFIX.test(t)) return true;
  MEASURE_SUFFIX.lastIndex = end;
  if (MEASURE_SUFFIX.test(t)) return true;
  if (!display) return false;
  let before = start;
  while (before > 0 && /[:\s]/.test(t[before - 1])) before--;
  if (before >= 2 && t.startsWith("👤", before - 2)) return true;
  let word = before;
  while (word > 0 && before - word < 8 && /[a-z]/.test(t[word - 1])) word--;
  if (before - word < 4) return false;
  COUNT_PREFIX.lastIndex = word;
  return COUNT_PREFIX.test(t);
}

export function isHeight(t: string, match: RegExpExecArray, display = true): boolean {
  return match[0] !== match[1] || !measuredNumber(t, match.index, match.index + match[0].length, display);
}
