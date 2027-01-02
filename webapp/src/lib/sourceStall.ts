// When the web player leaves a source that has stopped loading, and which source it may hand over to.
//
// A source that sits buffering with no progress for STALL_HOP_SECONDS moves to another source of the same play, at
// the same place. Never in the first LOAD_GRACE_SECONDS of a load (a seek loads afresh, so it gets the grace too),
// never while the browser is offline (a dropped connection says nothing about the source, and a reconnect gets the
// grace afresh). Ordinary hops avoid the final END_HOLD_SECONDS of a known length and run once per play (the player keeps that
// count), and only to a later source in the play's chain that is not a P2P torrent and whose label proves it is at
// or above the picture playing. With nothing known about the picture playing there is no hop. Kept free of imports
// so the player and its tests load it as it is.

/** Seconds a source may make no progress while buffering before it is left. Conservative: a slow debrid or CDN edge
 *  usually recovers well inside it, and the Apple and Android players wait as long before they act. */
export const STALL_HOP_SECONDS = 30;

/** Seconds from the start of a load (or a seek) during which a source is never left, however long it has waited. */
export const LOAD_GRACE_SECONDS = 45;

/** Hold ordinary source changes near the end. An admitted repair can still seek to the exact interruption. */
export const END_HOLD_SECONDS = 10;

/** How often the player samples its source while watching for a stall. */
export const STALL_POLL_MS = 1_000;

/** HTMLMediaElement.HAVE_FUTURE_DATA: below it the element is waiting for data (buffering). */
const HAVE_FUTURE_DATA = 3;

/** Less movement than this between two samples is no progress. */
const PROGRESS_EPSILON_SECONDS = 0.01;

/** The lines of a resolution: a 4K label (4000) is 2160, and no resolution is none (0). */
export function lines(resolution: number | null | undefined): number {
  if (resolution === null || resolution === undefined || !Number.isFinite(resolution)) return 0;
  return resolution === 4000 ? 2160 : resolution;
}

/** A DVD can be labelled 480p and decode at 576 lines. Keep the actual
 *  measurement for display and use the common SD class for matching. */
export function pictureClass(resolution: number | null | undefined): number {
  const height = lines(resolution);
  return height >= 480 && height <= 576 ? 480 : height;
}

/** The decoded picture's width class: 3200 and wider is 2160, 1800 and wider 1080, 1200 and wider 720. There is no
 *  1440 width bucket, so an ultrawide 2560x1080 file stays 1080. */
export function widthClass(width: number): number {
  if (width >= 3200) return 2160;
  if (width >= 1800) return 1080;
  if (width >= 1200) return 720;
  return 0;
}

/** The rungs a decoded picture is read on, highest first, including separate 576p and 540p labels. */
const RUNGS: readonly number[] = [2160, 1440, 1080, 720, 576, 540, 480, 360, 240];

/** The resolution a decoded picture is: the larger of its width class and its height, with five percent of room so a
 *  lightly cropped file keeps its class (the Apple app's decodedFloor). Null when there is no picture yet. */
export function decodedFloor(width: number, height: number): number | null {
  if (!(width > 0) || !(height > 0)) return null;
  const decoded = Math.max(widthClass(width), height);
  const adjusted = decoded + Math.floor(decoded / 20);
  return RUNGS.find((rung) => adjusted >= rung) ?? null;
}

/** The picture a source is playing: the higher of its label and its decoded picture (an adaptive stream on a lower
 *  rung keeps its label). Null when neither is known. */
export function playingFloor(label: number | null, width: number, height: number): number | null {
  const decoded = decodedFloor(width, height);
  if (label === null && decoded === null) return null;
  return Math.max(lines(label), lines(decoded));
}

/** What the player knows about one source of its chain. */
export interface HopFacts {
  /** The source's labelled resolution (2160, 1080, ...), or null when it names none. */
  readonly resolution: number | null;
  /** Whether it is a raw P2P torrent. */
  readonly p2p: boolean;
}

/** The index in `chain` of the source a stalled one at `index` may hand over to: the first later source that is not
 *  P2P and whose label is at or above `floor`. -1 when none qualifies, or when `floor` is unknown. */
export function hopTargetIndex(
  chain: readonly string[],
  index: number,
  floor: number | null,
  factsOf: (url: string) => HopFacts | undefined,
): number {
  if (floor === null) return -1;
  for (let at = index + 1; at < chain.length; at += 1) {
    const facts = factsOf(chain[at]);
    if (!facts || facts.p2p || facts.resolution === null) continue;
    if (pictureClass(facts.resolution) >= pictureClass(floor)) return at;
  }
  return -1;
}

/** One sample of the playing source. `now` is in milliseconds. */
export interface StallSample {
  readonly now: number;
  readonly currentTime: number;
  /** The source's length in seconds; NaN or Infinity when it has none known (a live stream). */
  readonly duration: number;
  readonly paused: boolean;
  readonly ended: boolean;
  readonly readyState: number;
  /** False only when the browser says it is offline. */
  readonly online: boolean;
}

/** The watch over one load: when it began, the last position seen, and the last time the source was seen
 *  doing fine (moving, paused, ended or holding data), which is the load's start until a sample shows it. */
export interface StallClock {
  readonly loadAt: number;
  readonly lastTime: number | null;
  readonly fineAt: number;
}

/** A new load (or a seek, which loads afresh) starting at `now`. */
export function startStallClock(now: number): StallClock {
  return { loadAt: now, lastTime: null, fineAt: now };
}

/** Whether `position` is in the last END_HOLD_SECONDS of a known `duration`. */
function inEndHold(position: number, duration: number): boolean {
  return Number.isFinite(duration) && duration > 0 && position >= duration - END_HOLD_SECONDS;
}

/** Read one sample. Progress, a pause, the end or data in hand marks the source as fine; a stall is the time since
 *  it last was, so it is measured from the last progress seen rather than from the first sample that saw none.
 *  Once the waiting and load grace have elapsed, only a same-file resume or a verified episode repair can
 *  recover its exact position in the closing seconds.
 *  Offline, the watch starts again as for a new load, so nothing is due until the grace after reconnecting. */
export function observeStall(clock: StallClock, sample: StallSample, exactResume = false): { readonly clock: StallClock; readonly due: boolean } {
  const position = Number.isFinite(sample.currentTime) ? sample.currentTime : 0;
  if (!sample.online) return { clock: { ...startStallClock(sample.now), lastTime: position }, due: false };
  const moved = clock.lastTime !== null && Math.abs(position - clock.lastTime) > PROGRESS_EPSILON_SECONDS;
  const waiting = !sample.paused && !sample.ended && sample.readyState < HAVE_FUTURE_DATA;
  const fineAt = moved || !waiting ? sample.now : clock.fineAt;
  const next: StallClock = { loadAt: clock.loadAt, lastTime: position, fineAt };
  const due = waiting && !moved &&
    sample.now - fineAt >= STALL_HOP_SECONDS * 1000 &&
    sample.now - clock.loadAt >= LOAD_GRACE_SECONDS * 1000 &&
    (exactResume || !inEndHold(position, sample.duration));
  return { clock: next, due };
}

/** Two six-second interruptions within two minutes, separated by actual playback.
 *  Count each wait only once. A seek gets a fresh observer with the normal load grace. */
export function repeatedStalls() {
  let last: StallSample | undefined;
  let moving = false;
  let since: number | null = null;
  let first = -Infinity;
  return (sample: StallSample): boolean => {
    const previous = last;
    last = sample;
    const { now, currentTime, duration, readyState } = sample;
    if (!previous || now < previous.now || now - previous.now > STALL_POLL_MS * 2 ||
        !Number.isFinite(duration) || !Number.isFinite(currentTime) || currentTime <= 0 ||
        inEndHold(currentTime, duration) || duration <= 0 ||
        sample.paused || sample.ended || !sample.online || currentTime < previous.currentTime) {
      moving = false;
      since = null;
      first = -Infinity;
      return false;
    }
    if (currentTime > previous.currentTime + PROGRESS_EPSILON_SECONDS || readyState >= HAVE_FUTURE_DATA) {
      if (readyState >= HAVE_FUTURE_DATA && currentTime > previous.currentTime + PROGRESS_EPSILON_SECONDS) moving = true;
      since = null;
      return false;
    }
    if (!moving) return false;
    since ??= now;
    if (now - since < 6_000) return false;
    moving = false;
    since = null;
    const repeated = now - first <= 120_000;
    first = now;
    return repeated;
  };
}

/** Detect very little net playback across many buffering samples. A fully frozen file
 * already has the consecutive stall clock. Samples never cross a seek or a rate change. */
export function persistentBuffering() {
  const samples: StallSample[] = [];
  let rate = 1;
  return (sample: StallSample, speed: number): boolean => {
    const { currentTime, duration, now, readyState } = sample;
    const previous = samples[samples.length - 1];
    if (sample.paused || sample.ended || !sample.online || !Number.isFinite(now) ||
        !(speed > 0) || !Number.isFinite(speed) || !(currentTime > 0) ||
        !Number.isFinite(duration) || !(duration > currentTime + END_HOLD_SECONDS)) {
      samples.length = 0;
      return false;
    }
    if (previous && (speed !== rate || now <= previous.now || now - previous.now > STALL_POLL_MS * 1.75 ||
        currentTime < previous.currentTime || currentTime - previous.currentTime > (now - previous.now) * speed / 1000 + 2)) {
      samples.length = 0;
    }
    rate = speed;
    samples.push(sample);
    if (samples.length > 37) samples.shift();
    if (samples.length < 37 || readyState >= HAVE_FUTURE_DATA || now - samples[0].now < 35_000 ||
        currentTime - samples[0].currentTime >= (now - samples[0].now) * speed / 3000) return false;
    const waiting = samples.filter(s => s.readyState < HAVE_FUTURE_DATA);
    return waiting.length >= 19 && currentTime - waiting[0].currentTime >= 0.25;
  };
}
