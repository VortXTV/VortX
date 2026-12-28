// One foreground recording. Only relative times, numeric changes and closed categories enter the report.
const LIMIT = 30 * 60_000;
const MAX_ROWS = 480;
export const MARK_LIMIT = 32;
const states = ["Starting", "Transport ready", "Position received", "Playing", "Paused", "Seeking",
  "Waiting", "Ended", "Failed", "Unavailable"] as const;
export type PlaybackReading = {
  state: typeof states[number];
  seconds?: number;
  decoder?: "Hardware" | "Software";
  route?: "Remote playback" | "Selected device" | "System default";
};

export function elapsedLabel(ms: number, precise = false) {
  const whole = Math.floor(ms / 1000);
  return Math.floor(whole / 60) + ":" + String(whole % 60).padStart(2, "0") +
    (precise ? "." + String(ms % 1000).padStart(3, "0") : "");
}

export function problemTimeline(desktop: boolean, live: boolean) {
  const start = performance.now();
  let elapsed = 0, omitted = 0, marks = 0, waits = 0;
  let previous: PlaybackReading["state"] | undefined;
  let decoder: PlaybackReading["decoder"], route: PlaybackReading["route"];
  let origin: number | undefined, firstPlay: number | undefined, firstTransport: number | undefined;
  const rows: { at: number; text: string; mark: boolean }[] = [];

  const expired = () => {
    const now = Math.floor(performance.now() - start);
    elapsed = Number.isFinite(now) ? Math.min(LIMIT, Math.max(elapsed, now)) : LIMIT;
    return elapsed === LIMIT;
  };

  const observe = (sample: PlaybackReading, mark: boolean, force: boolean) => {
    if (expired()) return { elapsed, marks, full: true };
    const state = states.includes(sample.state) ? sample.state : "Unavailable";
    const value = sample.seconds;
    const position = typeof value === "number" && Number.isFinite(value) && value >= 0 && value <= 604800
      ? Math.round(value * 1000) : undefined;
    if (position !== undefined) origin ??= position;
    const nextDecoder = sample.decoder === "Hardware" || sample.decoder === "Software" ? sample.decoder : undefined;
    const nextRoute = sample.route === "Remote playback" || sample.route === "Selected device" ||
      sample.route === "System default" ? sample.route : undefined;
    const bookmark = mark && marks < MARK_LIMIT;
    const last = rows[rows.length - 1];
    if (!last || state !== previous || nextDecoder !== decoder || nextRoute !== route || bookmark ||
        (force && elapsed > last.at) || elapsed - last.at >= 5000) {
      if (desktop && state !== "Starting" && state !== "Failed" && state !== "Unavailable") firstTransport ??= elapsed;
      if (state === "Playing") firstPlay ??= elapsed;
      if (state === "Waiting" && previous !== state) waits++;
      const recovered = (previous === "Waiting" || previous === "Failed" || previous === "Unavailable") && state === "Playing";
      const delta = position === undefined || origin === undefined ? undefined : position - origin;
      let text = (bookmark ? "Mark " + ++marks + " · " : "") + (recovered ? "Recovered · " : "") + state;
      if (delta !== undefined) text += " · " + (delta >= 0 ? "+" : "") + delta + " ms";
      if (nextDecoder) text += " · " + nextDecoder;
      if (nextRoute) text += " · " + nextRoute;
      if (rows.length === MAX_ROWS) {
        // Preserve the initial state and every viewer mark even during an event storm.
        rows.splice(rows.findIndex((row, index) => index > 0 && !row.mark), 1);
        omitted++;
      }
      rows.push({ at: elapsed, text, mark: bookmark });
      previous = state;
      decoder = nextDecoder;
      route = nextRoute;
    }
    return { elapsed, marks, full: false };
  };

  const report = () => [
    (desktop ? "Desktop" : "Browser") + (live ? " · Live" : "") + " · " + elapsedLabel(elapsed, true),
    ...(desktop ? [
      firstTransport === undefined ? "No transport signal" : "First transport signal at " + elapsedLabel(firstTransport, true),
      firstPlay === undefined ? "No measured progress" : "First measured progress at " + elapsedLabel(firstPlay, true),
    ] : [firstPlay === undefined ? "No playing signal" : "First playing signal at " + elapsedLabel(firstPlay, true)]),
    "Waits " + waits + " · Marks " + marks,
    "Times since recording began. Position changes from the first measured position.",
    ...(omitted ? [omitted + " earlier samples omitted. All marks retained."] : []),
    ...rows.map(row => elapsedLabel(row.at, true) + "  " + row.text),
  ].join("\n");
  return { observe, report, expired };
}
