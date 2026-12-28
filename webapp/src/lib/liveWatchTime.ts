// One device-only permission per viewer. Playback can only write to the data
// slot. It cannot recreate permission after an erase or a profile change.
export type LiveTimeSink = (at: number, elapsed: number) => boolean;
export type LiveTimeRange = 1 | 7 | 30 | 0;
export type LiveTimeAction = "enable" | "erase" | "disable";
type Bucket = [day: number, station: string, ms: number];
type Log = { grant: string; through: number; rows: Bucket[] };
const day = 86400000, limit = 1024, maxStep = 5000;
const stationKey = (key: string) => typeof key === "string" && /^station\.[a-f0-9]{64}\.[a-f0-9]{64}$/.test(key);
const nonce = /^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/i;
const revoked = new Set<string>();
let failed: string | undefined;

// The guide provides its current visible projection on demand. No names,
// programme details, locators or extra catalogue requests belong to Stats.
type ChannelReader = (wanted: ReadonlySet<string>) => Map<string, string> | undefined;
let channels: ChannelReader | undefined;
export function provideLiveChannels(read: ChannelReader) { channels = read; }

export function liveTimeKeys(base: string): [string, string] {
  return [base + ".watch-time", base + ".watch-time.data"];
}

function decode(raw: string | null, grant: string): Log | undefined {
  if (raw === null) return { grant, through: 0, rows: [] };
  if (raw.length > 170000) return;
  const data: Log = JSON.parse(raw);
  if (!data || data.grant !== grant || Object.keys(data).length !== 3 ||
      !Number.isSafeInteger(data.through) || data.through <= 0 || data.through > 8.64e15 ||
      !Array.isArray(data.rows) || !data.rows.length || data.rows.length > limit) return;
  const seen = new Set<string>();
  let last = -1, sum = 0;
  for (const row of data.rows) {
    if (!Array.isArray(row) || row.length !== 3) return;
    const [date, key, ms] = row;
    if (!Number.isSafeInteger(date) || date < 0 || date < last || date > Math.floor(data.through / day) ||
        !stationKey(key) || !Number.isSafeInteger(ms) || ms <= 0) return;
    if (date !== last) { seen.clear(); sum = 0; last = date; }
    sum += ms;
    if (seen.has(key) || sum > Math.min(day, data.through - date * day)) return;
    seen.add(key);
  }
  return data;
}

function append(data: Log, key: string, at: number, elapsed: number) {
  // Concurrent, overlapping observations count at most once. Split an actual
  // elapsed interval at UTC midnight without attributing a gap to either day.
  let start = Math.max(data.through, at - elapsed);
  while (start < at) {
    const date = Math.floor(start / day), end = Math.min(at, (date + 1) * day);
    const i = data.rows.findIndex(([d, station]) => d === date && station === key);
    const previous = i < 0 ? 0 : data.rows.splice(i, 1)[0][2];
    if (data.rows.length === limit) data.rows.shift();
    data.rows.push([date, key, previous + end - start]);
    start = end;
  }
  data.through = Math.max(data.through, at);
}

export function clearLiveTime([key, file]: [string, string]): boolean {
  revoked.add(key);
  try {
    localStorage.removeItem(key);
    localStorage.removeItem(file);
    if (localStorage.getItem(key) !== null || localStorage.getItem(file) !== null) return false;
    revoked.delete(key);
    return true;
  } catch {
    try { localStorage.setItem(key, "retired"); } catch { /* Remains revoked in this tab. */ }
    return false;
  }
}

export function openLiveTime(keys: [string, string], owner: string, current: () => boolean, random: () => string) {
  const [key, file] = keys;
  try {
    if (!current()) return;
    const permission = localStorage.getItem(key);
    if (!current()) return;
    const grant = permission?.startsWith(owner + ".") ? permission.slice(owner.length + 1) : "";
    const on = nonce.test(grant) && !revoked.has(key);
    const retryErase = !on && (permission === "retired" || revoked.has(key) ||
      (permission === null && localStorage.getItem(file) !== null));
    if (!current()) return;
    const admitted = () => current() && localStorage.getItem(key) === permission && current();
    const allowed = () => on && !revoked.has(key) && admitted();
    function change(action: LiveTimeAction) {
      try {
        if (!admitted() || (action === "enable" ? on || retryErase : !on && (action !== "disable" || !retryErase))) return false;
        if (!clearLiveTime(keys) || !current()) return false;
        if (action === "disable") return true;
        const next = owner + "." + random();
        if (localStorage.getItem(key) !== null || !current()) return false;
        localStorage.setItem(key, next);
        if (!current() || localStorage.getItem(key) !== next) {
          if (localStorage.getItem(key) === next) clearLiveTime(keys);
          return false;
        }
        return true;
      } catch { return false; }
    }
    function read(range: LiveTimeRange, at = Date.now()) {
      try {
        if (!allowed()) return;
        const raw = localStorage.getItem(file), data = decode(raw, grant);
        if (!data || data.through > at) return;
        const today = Math.floor(at / day);
        const totals = new Map<string, number>();
        for (const [date, key, ms] of data.rows) {
          if (range && today - date >= range) continue;
          totals.set(key, (totals.get(key) ?? 0) + ms);
        }
        const labels = totals.size ? channels?.(new Set(totals.keys())) : undefined;
        const shown = [...totals].flatMap(([id, ms]) => {
          const name = labels?.get(id);
          return name ? [{ id, name, ms }] : [];
        }).sort((a, b) => b.ms - a.ms || a.id.localeCompare(b.id));
        if (!allowed() || localStorage.getItem(file) !== raw) return;
        return { total: shown.reduce((sum, row) => sum + row.ms, 0), top: shown.slice(0, 8),
          partial: shown.length < totals.size, failed: failed === grant };
      } catch { return; }
    }
    function sink(station: string): LiveTimeSink | undefined {
      if (!stationKey(station) || !allowed()) return;
      let retired = false;
      return (at, elapsed) => {
        if (retired) return false;
        retired = true;
        try {
          if (!Number.isSafeInteger(at) || at <= elapsed || at > 8.64e15 ||
              !Number.isSafeInteger(elapsed) || elapsed < 1 || elapsed > maxStep || !allowed()) return false;
          const raw = localStorage.getItem(file), data = decode(raw, grant);
          if (!data) return false;
          append(data, station, at, elapsed);
          const next = JSON.stringify(data);
          if (!allowed() || localStorage.getItem(file) !== raw) return false;
          localStorage.setItem(file, next);
          if (!allowed()) {
            if (localStorage.getItem(file) === next) localStorage.removeItem(file);
            return false;
          }
          retired = localStorage.getItem(file) !== next;
          return !retired;
        } catch { failed = grant; return false; }
      };
    }
    return { on, retryErase, change, read, sink };
  } catch { return; }
}

// Media position is evidence of movement, never a duration. Reject discontinuities
// and long gaps instead of filling them in after a seek, stall or suspended tab.
export function measureLiveTime(video: HTMLVideoElement, signal: AbortSignal, current: () => boolean, save: LiveTimeSink) {
  let playing = false, retired = false;
  let previous: { clock: number; at: number; position: number; rate: number } | undefined;
  const reset = () => { previous = undefined; };
  const stop = () => { playing = false; reset(); };
  const retire = () => { retired = true; stop(); };
  function sample() {
    if (retired || signal.aborted || !playing) return;
    try {
      if (document.hidden || (document.visibilityState && document.visibilityState !== "visible") ||
          (document.hasFocus && !document.hasFocus()) || !video.isConnected || video.paused || video.seeking ||
          video.ended || video.error || video.readyState < 2 || !video.videoWidth || !video.videoHeight ||
          video.mediaKeys || (video.remote && video.remote.state !== "disconnected") ||
          (video as HTMLVideoElement & { webkitCurrentPlaybackTargetIsWireless?: boolean }).webkitCurrentPlaybackTargetIsWireless ||
          document.pictureInPictureElement === video || video.closest('[hidden], .hidden, [inert], [aria-hidden="true"]') || !current()) return reset();
      const now = { clock: Math.floor(performance.now()), at: Date.now(), position: video.currentTime, rate: video.playbackRate };
      if (![now.clock, now.position, now.rate].every(Number.isFinite) || now.rate <= 0 || now.position < 0) return reset();
      const last = previous;
      previous = now;
      if (!last || now.rate !== last.rate) return;
      const elapsed = now.clock - last.clock, wall = now.at - last.at;
      const moved = (now.position - last.position) * 1000 / now.rate;
      if (elapsed <= 0 || elapsed > maxStep || wall <= 0 || Math.abs(wall - elapsed) > 250 ||
          moved <= 0 || Math.abs(moved - elapsed) > 250) return;
      if (elapsed < 1000) { previous = last; return; }
      if (!save(now.at, elapsed)) retire();
    } catch { retire(); }
  }
  const options = { signal };
  video.addEventListener("playing", () => { playing = true; reset(); sample(); }, options);
  video.addEventListener("timeupdate", sample, options);
  for (const event of ["pause", "waiting", "seeking", "ended", "emptied", "error", "abort"]) {
    video.addEventListener(event, stop, options);
  }
  for (const event of ["stalled", "ratechange", "enterpictureinpicture", "leavepictureinpicture"]) {
    video.addEventListener(event, reset, options);
  }
  document.addEventListener("visibilitychange", reset, options);
  window.addEventListener("blur", reset, options);
  window.addEventListener("pagehide", retire, options);
}
