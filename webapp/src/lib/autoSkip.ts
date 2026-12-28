// Automatic skip of intros, recaps, previews and credits: the web twin of AutoSkipSettings and
// AutoSkipCountdownPolicy (Apple, Player/SkipSegments.swift) and the same setting on Android
// (stremiox.autoSkipDelaySeconds). The countdown holds no timer and no clock: only real playback, measured as the
// change in position between samples, spends it. Pause, buffering and seeks never do. The functions are pure and
// return a new state, so the player controls keep one value and replace it on every sample.

import type { SkipSegment } from "./playerControls";

/** The choices Settings offers, in seconds (0 is Off). A stored value may be any whole second in 0...120. */
export const AUTO_SKIP_CHOICES: readonly number[] = [0, 5, 10, 15, 30];
export const DEFAULT_AUTO_SKIP_DELAY_SECONDS = 5;
const MAX_AUTO_SKIP_DELAY_SECONDS = 120;

/** A sample further than this from the one before is a seek or a stall report, not viewing time. */
const MAXIMUM_SAMPLE_DELTA_SECONDS = 2;

/** A stored delay rounded into 0...120 seconds; anything that is not a finite number reads as the default. */
export function parseAutoSkipDelay(raw: unknown): number {
  if (typeof raw !== "number" || !Number.isFinite(raw)) return DEFAULT_AUTO_SKIP_DELAY_SECONDS;
  return Math.min(Math.max(Math.round(raw), 0), MAX_AUTO_SKIP_DELAY_SECONDS);
}

export interface AutoSkipState {
  /** The title the memory below belongs to; a new title starts with none. */
  readonly mediaId: string | null;
  readonly lastPosition: number | null;
  /** The segment being counted down, by key. */
  readonly activeSegment: string | null;
  readonly accruedSeconds: number;
  /** Segments the viewer cancelled, or that were skipped, for this title. Neither fires again. */
  readonly cancelled: readonly string[];
  readonly completed: readonly string[];
}

export type AutoSkipDecision =
  | { kind: "idle" }
  | { kind: "prompt"; remainingSeconds: number }
  | { kind: "skip"; targetSeconds: number };

export interface AutoSkipKinds { intro: boolean; recap: boolean }

export interface AutoSkipSample {
  mediaId: string;
  /** The known segment playback is inside, or null. */
  segment: SkipSegment | null;
  position: number;
  duration?: number;
  /** Playing, not paused, seeking or buffering. */
  playbackActive: boolean;
  delaySeconds: number;
  kinds?: AutoSkipKinds;
}

export function autoSkipState(mediaId: string | null = null): AutoSkipState {
  return { mediaId, lastPosition: null, activeSegment: null, accruedSeconds: 0, cancelled: [], completed: [] };
}

/** One identity per span: its kind and its start and end in whole milliseconds. */
function segmentKey(segment: SkipSegment): string {
  return `${segment.kind}:${Math.round(segment.start * 1000)}:${Math.round(segment.end * 1000)}`;
}

/** The same two-second tolerance applies to confirmation and to a replacement file's clock. */
export function matchingSkipEdges(segment: Pick<SkipSegment, "start" | "end">, start: number, end: number) {
  return Math.abs(Math.round(segment.start * 1000) - Math.round(start * 1000)) <= 2000 &&
    Math.abs(Math.round(segment.end * 1000) - Math.round(end * 1000)) <= 2000;
}

export function isAutoSkipSuppressed(state: AutoSkipState, segment: SkipSegment): boolean {
  const same = (key: string) => {
    const [kind, start, end] = key.split(":");
    return segment.kind === kind && matchingSkipEdges(segment, Number(start) / 1000, Number(end) / 1000);
  };
  return state.cancelled.some(same) || state.completed.some(same);
}

export function effectiveAutoSkipDelay(segment: SkipSegment | null, configured: number, kinds?: AutoSkipKinds): number {
  if (!segment || !Number.isFinite(configured)) return 0;
  const kind = segment.kind;
  if ((kind === "intro" || kind === "recap") && kinds?.[kind] === false) return 0;
  return Math.max(0, configured);
}

/** Take one position sample and say what to show or do: nothing, a countdown, or a skip to `targetSeconds`. */
export function advanceAutoSkip(state: AutoSkipState, sample: AutoSkipSample): { state: AutoSkipState; decision: AutoSkipDecision } {
  const idle: AutoSkipDecision = { kind: "idle" };
  if (!Number.isFinite(sample.position)) return { state, decision: idle };
  const bound = state.mediaId === sample.mediaId ? state : autoSkipState(sample.mediaId);
  if (!sample.segment) {
    return { state: { ...bound, activeSegment: null, accruedSeconds: 0, lastPosition: sample.position }, decision: idle };
  }
  const key = segmentKey(sample.segment);
  const delay = effectiveAutoSkipDelay(sample.segment, sample.delaySeconds, sample.kinds);
  let accrued = bound.activeSegment === key ? bound.accruedSeconds : 0;
  if (bound.lastPosition !== null) {
    const delta = sample.position - bound.lastPosition;
    if (!Number.isFinite(delta) || delta < 0 || delta > MAXIMUM_SAMPLE_DELTA_SECONDS) accrued = 0;
    else if (sample.playbackActive && delta > 0 && delay > 0) accrued = Math.min(delay, accrued + delta);
  }
  const next: AutoSkipState = { ...bound, activeSegment: key, accruedSeconds: accrued, lastPosition: sample.position };
  if (delay <= 0 || isAutoSkipSuppressed(next, sample.segment)) return { state: next, decision: idle };
  if (accrued >= delay) {
    const target = clampedEnd(sample.segment, sample.duration);
    return { state: { ...next, completed: [...next.completed, key] }, decision: { kind: "skip", targetSeconds: target } };
  }
  return { state: next, decision: { kind: "prompt", remainingSeconds: Math.max(0, delay - accrued) } };
}

/** The viewer cancelled the countdown: this segment never fires automatically again for this title. */
export function cancelAutoSkip(state: AutoSkipState, segment: SkipSegment): AutoSkipState {
  const key = segmentKey(segment);
  return { ...state, cancelled: state.cancelled.includes(key) ? state.cancelled : [...state.cancelled, key], accruedSeconds: 0 };
}

/** The viewer pressed Skip: the segment is done, so it cannot fire again after a seek back. */
export function completeAutoSkip(state: AutoSkipState, segment: SkipSegment): AutoSkipState {
  const key = segmentKey(segment);
  return { ...state, completed: state.completed.includes(key) ? state.completed : [...state.completed, key], accruedSeconds: 0 };
}

/** A manual seek: drop a countdown in progress and keep what was cancelled or done. */
export function invalidatePendingAutoSkip(state: AutoSkipState, position: number | null): AutoSkipState {
  return { ...state, activeSegment: null, accruedSeconds: 0, lastPosition: position };
}

/** The skip target: the end of the segment, never before its start and never past the end of the title. */
function clampedEnd(segment: SkipSegment, duration: number | undefined): number {
  const lower = Math.max(0, segment.start);
  const end = Math.max(lower, segment.end);
  return duration !== undefined && Number.isFinite(duration) && duration > 0 ? Math.min(duration, end) : end;
}

export interface SkipButtonView {
  hidden: boolean;
  text: string;
  ariaLabel: string;
  /** Show the cancel button beside it (only while a countdown runs). */
  cancel: boolean;
}

/** What the Skip button shows for `segment`, named `label` ("Skip Intro"): hidden outside a segment or once it is
 *  cancelled or done, a countdown in whole seconds while one runs, else the plain label. */
export function skipButtonView(
  segment: SkipSegment | null,
  label: string,
  decision: AutoSkipDecision,
  suppressed: boolean,
): SkipButtonView {
  if (!segment || suppressed) return { hidden: true, text: "", ariaLabel: "", cancel: false };
  if (decision.kind === "prompt") {
    const seconds = Math.max(1, Math.ceil(decision.remainingSeconds));
    return { hidden: false, text: `${label} in ${seconds}s`, ariaLabel: `${label} now (S)`, cancel: true };
  }
  return { hidden: false, text: label, ariaLabel: `${label} (S)`, cancel: false };
}

/** The spoken name of the cancel button. */
export function cancelAutoSkipLabel(segment: SkipSegment): string {
  return `Cancel automatic skip for ${segment.kind}`;
}
