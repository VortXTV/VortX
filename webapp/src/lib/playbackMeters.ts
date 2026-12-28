import { measured, type InfoRows } from "./playbackInfo";

const windowMs = 30000;
const decimal = (n: number) => n > 0 && n < 0.01 ? "<0.01" : n.toFixed(2);
export function megabytes(n: unknown) {
  if (measured(n, Number.MAX_SAFE_INTEGER) && Number.isInteger(n)) return decimal(n / 1e6) + " MB";
}
export function inputSpeed(bytesPerSecond: unknown) {
  if (measured(bytesPerSecond, 1e11)) return decimal(bytesPerSecond / 125000) + " Mb/s";
}
export function transferSpeed(bytes: number, ms: number) {
  if (!Number.isSafeInteger(bytes) || bytes < 0 || !Number.isFinite(ms) || ms <= 0) return;
  return decimal(bytes / ms / 1000) + " MB/s";
}

/** Start one meter per transfer. Only completed byte counts enter the sample. */
export function transferMeter() {
  let started = performance.now(), before = 0;
  return (bytes: number) => {
    const now = performance.now();
    if (!Number.isSafeInteger(bytes) || bytes < 0) return;
    const elapsed = now - started;
    if (bytes >= before && elapsed >= 0 && elapsed < 500) return;
    const rate = transferSpeed(bytes - before, elapsed);
    started = now;
    before = bytes;
    return rate;
  };
}

/** Pass each chunk to the browser's blob store without keeping a second copy in JS. */
export async function readTransfer(response: Response, expected: number, signal: AbortSignal,
  report: (received: number, rate: string) => void) {
  if (!response.body || typeof TransformStream !== "function") return response.blob();
  const progress = transferMeter();
  let received = 0;
  const stream = response.body.pipeThrough(new TransformStream<Uint8Array, Uint8Array>({
    transform(bytes, out) {
      if (signal.aborted || bytes.byteLength > expected - received) throw new Error("Incomplete transfer");
      received += bytes.byteLength;
      const rate = progress(received);
      if (rate) report(received, rate);
      out.enqueue(bytes);
    },
  }), {signal});
  return new Response(stream, { headers: { "content-type": response.headers.get("content-type") ?? "" } }).blob();
}

export function timeRange(start: unknown, end: unknown) {
  if (measured(start, 604800) && measured(end, 604800, start)) {
    return Number(start.toFixed(1)) + " to " + Number(end.toFixed(1)) + " s";
  }
}

type Sample = { ahead?: number; dropped?: number; input?: number; video?: number; audio?: number };
/** No IDs or media references. Keep only the visible panel's last 30 seconds. */
export function meterHistory() {
  let points: (Sample & { wall: number })[] = [];
  return (wall: number, sample: Sample): InfoRows[number][1] => {
    const last = points[points.length - 1];
    // Optional counters may disappear between polls. A rewind past any recent
    // reading is a fresh baseline, even when the immediately prior poll missed it.
    if (last && (wall < last.wall || points.some(p =>
      (sample.dropped !== undefined && p.dropped !== undefined && sample.dropped < p.dropped) ||
      (sample.video !== undefined && p.video !== undefined && sample.video < p.video) ||
      (sample.audio !== undefined && p.audio !== undefined && sample.audio < p.audio)))) points = [];
    points = points.filter(p => p.wall >= wall - windowMs).slice(-30);
    points.push({ wall, ...sample });
    if (points.length < 2 || wall - points[0].wall < 350) return [];
    const ahead = points.map(p => p.ahead).filter(n => measured(n, 604800));
    const input = points.map(p => p.input).filter(n => measured(n, 1e11));
    const first = points.find(p => p.dropped !== undefined)?.dropped;
    const rows: InfoRows[number][1] = [];
    if (sample.ahead !== undefined && ahead.length > 1)
      rows.push(["Buffer low / high", timeRange(Math.min(...ahead), Math.max(...ahead)), ahead]);
    if (sample.input !== undefined && input.length > 1)
      rows.push(["Input low / high", decimal(Math.min(...input) / 125000) + " to " + inputSpeed(Math.max(...input)), input]);
    if (first !== undefined && sample.dropped !== undefined && points[points.length - 2].dropped !== undefined)
      rows.push(["Output drops", String(sample.dropped - first)]);
    for (const key of ["video", "audio"] as const) {
      const start = points.find(p => p[key] !== undefined)?.[key], end = sample[key];
      if (start !== undefined && end !== undefined && end > start)
        rows.push([key === "video" ? "Video decoded" : "Audio decoded", megabytes(end - start)]);
    }
    return rows;
  };
}
