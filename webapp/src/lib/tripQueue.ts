/** A projection for one admitted viewer. No address, stream, or playback command travels with a plan. */
export interface TripItem {
  key: string;
  label: string;
  durationMs?: number;
  positionMs?: number;
  bytes?: number;
}
export interface TripBudget {
  unit: "time" | "size";
  cap: number;
  next?: number;
  skip?: ReadonlySet<string>;
}

const positive = (value?: number): value is number => Number.isSafeInteger(value) && value! > 0;
const counts = () => ({ count: 0, durationMs: 0, remainingMs: 0, bytes: 0, unknownTime: 0, unknownSize: 0 });

function add(total: ReturnType<typeof counts>, duration?: number, left?: number, bytes?: number) {
  total.count++;
  if (duration && left && Number.isSafeInteger(total.durationMs + duration)) {
    total.durationMs += duration;
    total.remainingMs += left;
  } else total.unknownTime++;
  if (bytes && Number.isSafeInteger(total.bytes + bytes)) total.bytes += bytes;
  else total.unknownSize++;
}

/** Preserve the viewer's order. A time budget counts only what is left. A file always costs
 * its full byte count. Unknowns stay reviewable and never spend zero units of a missing measure. */
export function tripPlan(entries: readonly TripItem[], budget: TripBudget) {
  const total = counts(), selected = counts(), seen = new Set<string>();
  let places = 0, spent = 0;
  const rows = entries.flatMap((item, index) => {
    if (!item.key || seen.has(item.key)) return [];
    seen.add(item.key);
    const { durationMs, positionMs = 0 } = item;
    const left = positive(durationMs) && Number.isSafeInteger(positionMs) && positionMs >= 0 && positionMs < durationMs
      ? durationMs - positionMs : undefined;
    const bytes = positive(item.bytes) ? item.bytes : undefined;
    add(total, durationMs, left, bytes);
    const cost = budget.unit === "time" ? left : bytes;
    const reason: "skipped" | "later" | "unknown" | "over" | "fits" =
      budget.skip?.has(item.key) ? "skipped" : ++places > (budget.next ?? Infinity) ? "later" :
      !cost ? "unknown" : !positive(budget.cap) || cost > budget.cap - spent ? "over" : "fits";
    if (reason === "fits" && cost) {
      spent += cost;
      add(selected, durationMs, left, bytes);
    }
    return [{ item, index, left, bytes, reason }];
  });
  return { rows, selected, total, spent };
}

export function tripTime(ms: number) {
  const minutes = Math.ceil(ms / 60_000);
  const hours = Math.floor(minutes / 60);
  return (hours ? hours + " h" : "") + (minutes % 60 || !hours ? (hours ? " " : "") + minutes % 60 + " min" : "");
}

export function tripSize(bytes: number) {
  const unit = bytes >= 1e9 ? 3 : bytes >= 1e6 ? 2 : bytes >= 1e3 ? 1 : 0;
  return (bytes / 1000 ** unit).toLocaleString(undefined, { maximumFractionDigits: 2 }) + [" B", " KB", " MB", " GB"][unit];
}
