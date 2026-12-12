// Subtitle timing for the web player (design sections 5.3, 5.4, 5.10, S2 and S3): the timing math (delay
// text, the line and ear tools, a frame rate from two anchors, the line picker window) and the timing state
// machine as a pure reducer. The machine is the one every app runs and replays the shared vectors in
// scripts/tests/fixtures/subtitle-timing-vectors.json. The web player gives it a context in which it cannot
// check timing against the video and has no community pool, so in practice it moves between original, hand
// and the frame rate fix. No DOM, so Node tests import it directly.

import type { Cue } from "./subtitleCues";
import type { FrameRatio, FrameRatioId, TimingCopyId } from "./subtitleTimingContract";
import {
  ANCHOR_MIN_GAP_S,
  AUTO_LARGE_SHIFT_MS,
  FRAME_RATIOS,
  HAND_MAX_ABS_S,
  LINE_REACTION_MS,
  LINE_WINDOW_S,
  NO_FIT_MIN_REFERENCE_CUES,
  NOTICE_MIN_SHIFT_MS,
  RATE_NEGLIGIBLE_PPM,
  RATIO_SNAP_PPM,
  TIMING_COPY,
  TWO_TAP_MAX_GAP_S,
  frameRatioById,
} from "./subtitleTimingContract";

const HAND_MAX_TENTHS = HAND_MAX_ABS_S * 10;

// ---- Delay values and copy ----------------------------------------------------------------------------

/** Milliseconds to tenths of a second, rounding half up with a mathematical floor: -150 ms is -0.1 s and
 *  -151 ms is -0.2 s (truncating division would be wrong for negatives). */
export function toTenths(ms: number): number {
  return Math.floor((ms + 50) / 100);
}

/** The {d} text of a tenths value: a sign ("+" from zero up, never "-0.0"), whole seconds, one digit. */
export function formatTenths(tenths: number): string {
  const size = Math.abs(tenths);
  return `${tenths < 0 ? "-" : "+"}${Math.floor(size / 10)}.${size % 10}`;
}

/** A hand value in seconds on the 0.1 s grid, as whole tenths. */
function handTenths(seconds: number): number {
  return Math.round(seconds * 10);
}

/** Tenths back to seconds, never -0. */
function secondsOf(tenths: number): number {
  return tenths === 0 ? 0 : tenths / 10;
}

/** Viewer copy by contract id with {d} and {label} filled where given. */
export function copyText(id: TimingCopyId, fill: { readonly d?: string; readonly label?: string } = {}): string {
  let text: string = TIMING_COPY[id];
  if (fill.d !== undefined) text = text.replaceAll("{d}", fill.d);
  if (fill.label !== undefined) text = text.replaceAll("{label}", fill.label);
  return text;
}

// ---- Hand tools (S3) ----------------------------------------------------------------------------------

export type ToolRefusal = "N_TOO_FAR" | "N_TAPS_APART";
/** A tool's new hand value in seconds, or the notice that refused it. */
export type ToolResult = { readonly handSeconds: number } | { readonly refused: ToolRefusal };

function boundedHand(tenths: number): { readonly handSeconds: number } | { readonly refused: "N_TOO_FAR" } {
  // Written so a value that is not a number is refused too.
  return Math.abs(tenths) <= HAND_MAX_TENTHS ? { handSeconds: secondsOf(tenths) } : { refused: "N_TOO_FAR" };
}

/** "Match a line I heard": the viewer paused at `pausedAtMs` as the line whose shown start is
 *  `cueShownStartMs` began. A key press lags the sound by a reaction time, hence LINE_REACTION_MS. */
export function lineAnchorHand(
  pausedAtMs: number,
  cueShownStartMs: number,
  currentHandSeconds: number,
): { readonly handSeconds: number } | { readonly refused: "N_TOO_FAR" } {
  return boundedHand(handTenths(currentHandSeconds) + toTenths(pausedAtMs - LINE_REACTION_MS - cueShownStartMs));
}

/** "Time it by ear": heard and seen moments of one line. Reaction time is in both presses and cancels. */
export function earHand(heardAtMs: number, seenAtMs: number, currentHandSeconds: number): ToolResult {
  if (!(Math.abs(heardAtMs - seenAtMs) <= TWO_TAP_MAX_GAP_S * 1000)) return { refused: "N_TAPS_APART" };
  return boundedHand(handTenths(currentHandSeconds) + toTenths(heardAtMs - seenAtMs));
}

/** The line tool's anchor: a position the viewer paused at, or null while it waits for a pause. */
export type LineToolState = { readonly anchorMs: number | null; readonly pausedByTool: boolean };
/** `by: "toolControl"` is the tool's own Pause control, or the play and pause key while the tool waits. */
export type LineToolEvent =
  | { readonly type: "pause"; readonly positionMs: number; readonly by: "toolControl" | "viewer" }
  | { readonly type: "play" }
  | { readonly type: "seek"; readonly positionMs: number };
export type LinePick = { readonly handSeconds: number; readonly resumes: boolean } | { readonly refused: "N_TOO_FAR" };

const LINE_TOOL_WAITING: LineToolState = Object.freeze({ anchorMs: null, pausedByTool: false });

/** Opened while paused, the paused position is the anchor. Opened while playing, nothing is computed from
 *  the open moment: the tool waits for a pause and never pauses on its own. */
export function openLineTool(playback: "paused" | "playing", positionMs: number): LineToolState {
  return playback === "paused" && Number.isFinite(positionMs) ? { anchorMs: positionMs, pausedByTool: false } : LINE_TOOL_WAITING;
}

/** A pause anchors; playing again or a seek drops the anchor and the tool waits for a new pause. */
export function lineToolStep(_state: LineToolState, event: LineToolEvent): LineToolState {
  if (event.type === "pause" && Number.isFinite(event.positionMs)) {
    return { anchorMs: event.positionMs, pausedByTool: event.by === "toolControl" };
  }
  return LINE_TOOL_WAITING;
}

/** The new hand value for a picked line, or null (no change) when there is no anchor. Playback resumes
 *  only when the tool's own control made the pause. */
export function linePick(state: LineToolState, cueShownStartMs: number, currentHandSeconds: number): LinePick | null {
  if (state.anchorMs === null) return null;
  const result = lineAnchorHand(state.anchorMs, cueShownStartMs, currentHandSeconds);
  return "refused" in result ? result : { handSeconds: result.handSeconds, resumes: state.pausedByTool };
}

/** Touch and pointer: "I hear it" and "I see it", once each in either order. Remote and keyboard: one Mark
 *  control pressed twice, then "Which came first?". */
export type EarToolState =
  | { readonly form: "touch"; readonly heardAtMs: number | null; readonly seenAtMs: number | null }
  | { readonly form: "remote"; readonly marksMs: readonly number[] };
export type EarToolEvent =
  | { readonly type: "press"; readonly control: "hear" | "see" | "mark"; readonly atMs: number }
  | { readonly type: "answer"; readonly first: "sound" | "subtitle" }
  | { readonly type: "seek"; readonly positionMs?: number }
  | { readonly type: "pause"; readonly positionMs?: number };
export type EarToolStep = { readonly state: EarToolState; readonly result: ToolResult | null };

export function openEarTool(form: "touch" | "remote"): EarToolState {
  return form === "remote" ? { form, marksMs: [] } : { form: "touch", heardAtMs: null, seenAtMs: null };
}

/** One ear tool event. A result (accepted or refused) starts the tool over. A seek or a pause between the
 *  two presses refuses with N_TAPS_APART; once both moments are marked they no longer matter. */
export function earToolStep(state: EarToolState, event: EarToolEvent, currentHandSeconds: number): EarToolStep {
  const fresh = openEarTool(state.form);
  const finish = (result: ToolResult): EarToolStep => ({ state: fresh, result });
  const same: EarToolStep = { state, result: null };
  const halfway = state.form === "touch" ? (state.heardAtMs === null) !== (state.seenAtMs === null) : state.marksMs.length === 1;
  if (event.type === "seek" || event.type === "pause") return halfway ? finish({ refused: "N_TAPS_APART" }) : same;
  if (state.form === "touch") {
    if (event.type !== "press" || event.control === "mark" || !Number.isFinite(event.atMs)) return same;
    const next = event.control === "hear" ? { ...state, heardAtMs: event.atMs } : { ...state, seenAtMs: event.atMs };
    if (next.heardAtMs === null || next.seenAtMs === null) return { state: next, result: null };
    return finish(earHand(next.heardAtMs, next.seenAtMs, currentHandSeconds));
  }
  const marks = state.marksMs;
  if (event.type === "press") {
    if (event.control !== "mark" || marks.length >= 2 || !Number.isFinite(event.atMs)) return same;
    if (marks.length === 1 && !(Math.abs(event.atMs - marks[0]) <= TWO_TAP_MAX_GAP_S * 1000)) {
      return finish({ refused: "N_TAPS_APART" });
    }
    return { state: { form: "remote", marksMs: [...marks, event.atMs] }, result: null };
  }
  if (marks.length !== 2) return same;
  const [firstMs, secondMs] = marks;
  return event.first === "sound"
    ? finish(earHand(firstMs, secondMs, currentHandSeconds))
    : finish(earHand(secondMs, firstMs, currentHandSeconds));
}

/** A line the viewer matched: when it started in the video, and its start in the original file. */
export type RatioAnchor = { readonly videoMs: number; readonly cueMs: number };

/** The frame rate fix two anchors point to, or null. Candidates are no ratio and the table ratios; the
 *  nearest wins, no ratio wins a tie, and a table ratio counts only within RATIO_SNAP_PPM. Anchors closer
 *  than ANCHOR_MIN_GAP_S, or cue times that do not move the same way as the video, give null. */
export function ratioFromAnchors(first: RatioAnchor, second: RatioAnchor): FrameRatio | null {
  const videoGap = second.videoMs - first.videoMs;
  const cueGap = second.cueMs - first.cueMs;
  if (!(Math.abs(videoGap) >= ANCHOR_MIN_GAP_S * 1000) || cueGap === 0 || Math.sign(cueGap) !== Math.sign(videoGap)) {
    return null;
  }
  const measuredPpm = (videoGap / cueGap - 1) * 1e6;
  let nearest: FrameRatio | null = null;
  let nearestDistance = Math.abs(measuredPpm);
  for (const ratio of FRAME_RATIOS) {
    const distance = Math.abs(measuredPpm - (ratio.numerator / ratio.denominator - 1) * 1e6);
    if (distance < nearestDistance) {
      nearest = ratio;
      nearestDistance = distance;
    }
  }
  return nearestDistance <= RATIO_SNAP_PPM ? nearest : null;
}

export type LineWindow = { readonly start: number; readonly end: number; readonly nearest: number | null };

// ---- Line search (design S3) ----------------------------------------------------------------------------

/** A line the picker lists: its index in the file, and its text. */
export interface SearchLine {
  readonly index: number;
  readonly text: string;
}

/** The matching lines in order, by their index in the file, and the one to focus. */
export interface LineListing {
  readonly lines: readonly number[];
  readonly focus: number | null;
}

/** Dropped before anything else, so "don't", "don\u2019t" and "dont" are the same word. */
const SEARCH_APOSTROPHES = /['\u2018\u2019\u02BC`\u00B4\uFF07]/gu;

/** The text a line search compares: no apostrophes, lower case, compatibility decomposed with every combining
 *  mark removed, final sigma as sigma, and each run of anything that is neither a letter nor a number as one
 *  space, trimmed. Every app follows the same rules (the shared lineSearchKey vectors). */
export function lineSearchKey(text: string): string {
  return text
    .replace(SEARCH_APOSTROPHES, "")
    .toLowerCase()
    .normalize("NFKD")
    .replace(/\p{M}+/gu, "")
    .replace(/\u03C2/gu, "\u03C3")
    .replace(/[^\p{L}\p{N}]+/gu, " ")
    .trim();
}

/** Whether `query` searches at all: one with no letter or number lists every line. */
export function lineSearches(query: string): boolean {
  return lineSearchKey(query) !== "";
}

/** The lines whose key holds the key of `query`, in order, and the line to focus: `selected` while it is listed,
 *  else the listed line nearest to it (the earlier on a tie), else the first. Every line, and `selected` as it
 *  is, for a query that does not search. Keys of whole strings compare the same by UTF-16 unit as by code point. */
export function lineSearch(lines: readonly SearchLine[], query: string, selected: number | null): LineListing {
  const wanted = lineSearchKey(query);
  if (wanted === "") return { lines: lines.map((line) => line.index), focus: selected };
  const matches = lines.filter((line) => lineSearchKey(line.text).includes(wanted)).map((line) => line.index);
  if (selected === null) return { lines: matches, focus: matches[0] ?? null };
  let focus: number | null = null;
  for (const index of matches) {
    if (focus === null || Math.abs(index - selected) < Math.abs(focus - selected)) focus = index;
  }
  return { lines: matches, focus };
}

/** The line picker's list around a pause: the index range [start, end) of cues whose shown start
 *  (start plus the hand value) is within LINE_WINDOW_S of `aroundShownMs`, and the cue to focus, whose shown
 *  start is nearest to the pause less LINE_REACTION_MS (the earlier one on a tie). Cues are in time order. */
export function lineWindow(cues: readonly Cue[], aroundShownMs: number, handSeconds: number): LineWindow {
  const shiftMs = handTenths(handSeconds) * 100;
  const reachMs = LINE_WINDOW_S * 1000;
  const targetMs = aroundShownMs - LINE_REACTION_MS;
  let start = -1;
  let end = 0;
  let nearest: number | null = null;
  let nearestDistance = Number.POSITIVE_INFINITY;
  for (let index = 0; index < cues.length; index += 1) {
    const shownMs = cues[index].startMs + shiftMs;
    if (Math.abs(shownMs - aroundShownMs) <= reachMs) {
      if (start < 0) start = index;
      end = index + 1;
    }
    const distance = Math.abs(shownMs - targetMs);
    if (distance < nearestDistance) {
      nearest = index;
      nearestDistance = distance;
    }
  }
  return start < 0 ? { start: 0, end: 0, nearest } : { start, end, nearest };
}

// ---- State machine (5.2 to 5.4) -----------------------------------------------------------------------

export type SubtitleKind = "addon" | "pool" | "file" | "embedded";
export type OriginalReason =
  | "none" | "settingOff" | "noReference" | "playerCannot" | "engineUnavailable" | "notEligible" | "restoreFailed";
export type HandBaseKind = "none" | "ratio" | "automatic";

/** A saved hand timing, without its clock field (the store adds that). */
export interface TimingRecord {
  readonly handSeconds: number;
  readonly baseKind: HandBaseKind;
  readonly ratioId: FrameRatioId | null;
  readonly baseShiftMs: number;
  readonly folded: boolean;
}

/** The timing in effect for the mounted subtitle, as the shared vectors write it. */
export type TimingPhase =
  | { readonly kind: "original"; readonly reason: OriginalReason }
  | { readonly kind: "checking" }
  | { readonly kind: "corrected"; readonly source: "reference"; readonly shiftMs: number; readonly foldable: boolean }
  | { readonly kind: "corrected"; readonly source: "community"; readonly shiftMs: number }
  | { readonly kind: "correctedRate"; readonly shiftMs: number }
  | ({ readonly kind: "hand" } & TimingRecord)
  | { readonly kind: "noFit" };

/** What the player and the session allow. The web player: playerCanCheck, communityGate and
 *  postsCommunity false; settingOn from the device setting. */
export interface TimingContext {
  readonly settingOn: boolean;
  readonly communityGate: boolean;
  readonly playerCanCheck: boolean;
  readonly delayAvailable: boolean;
  readonly postsCommunity: boolean;
}

/** The correction the app measured by comparing the cues it sent with the cues that came back. When the two
 *  lists cannot be paired nothing is measured: `measured` is false and the summary carries no number. */
export interface CorrectionSummary {
  readonly shiftMs: number;
  readonly ratePpm: number;
  readonly spreadMs: number;
  readonly foldable: boolean;
  readonly confidence: number;
  readonly measured?: boolean;
}

export type TimingEvent =
  | { readonly type: "load" }
  | { readonly type: "subtitleOff" }
  | {
      readonly type: "mount";
      readonly subtitleKey: string;
      readonly kind: SubtitleKind;
      readonly eligible: boolean;
      readonly record: TimingRecord | null;
    }
  | { readonly type: "verdict"; readonly attempt: number; readonly verdict: "corrected"; readonly referenceCues?: number; readonly summary: CorrectionSummary }
  | {
      readonly type: "verdict";
      readonly attempt: number;
      readonly verdict: "rejected" | "noReference" | "playerCannot" | "engineUnavailable" | "notEligible";
      readonly referenceCues?: number;
    }
  | { readonly type: "delayResetFailed" }
  | { readonly type: "communityShift"; readonly ms: number }
  | { readonly type: "step"; readonly deltaSeconds: number }
  | { readonly type: "toolDelta"; readonly tool: "line" | "ear"; readonly deltaSeconds: number }
  | { readonly type: "toolRefused"; readonly reason: ToolRefusal }
  | { readonly type: "chooseRatio"; readonly ratioId: string | null }
  | { readonly type: "useOriginal" }
  | { readonly type: "backToAutomatic" };

export type TimingNoticeId = Extract<TimingCopyId, `N_${string}`>;
export type PreparedBase = "engineCorrected" | `ratio:${FrameRatioId}`;

/** Ordered effects: each starts only after the one before it completed. */
export type TimingEffect =
  | { readonly effect: "cancelAttempt" }
  | { readonly effect: "resetDelay" }
  | { readonly effect: "applyDelay"; readonly seconds: number }
  | { readonly effect: "mountRaw"; readonly subtitleKey: string }
  | { readonly effect: "mountPrepared"; readonly subtitleKey: string; readonly base: PreparedBase }
  | { readonly effect: "reselect"; readonly subtitleKey: string; readonly base: "original" }
  | { readonly effect: "startAttempt"; readonly subtitleKey: string; readonly attempt: number }
  | { readonly effect: "showNotice"; readonly id: TimingNoticeId; readonly d?: string; readonly text: string }
  | { readonly effect: "save"; readonly subtitleKey: string; readonly record: TimingRecord }
  | { readonly effect: "forget"; readonly subtitleKey: string }
  | { readonly effect: "postCommunity"; readonly seconds: number };

type MountedSubtitle = { readonly key: string; readonly kind: SubtitleKind; readonly eligible: boolean };

/** The list a reset failure answers (rule 1b): what followed its resetDelay, the timing before it when it was
 *  "Use original timing", and whether it was "Back to automatic timing". */
type OpenReset = { readonly rest: readonly TimingEffect[]; readonly undo: TimingPhase | null; readonly fromBack: boolean };

/** The machine for one load. Attempt ids count from 1 per machine, across loads. */
export interface TimingState {
  readonly context: TimingContext;
  readonly phase: TimingPhase;
  readonly subtitle: MountedSubtitle | null;
  readonly attemptsStarted: number;
  readonly liveAttempt: number | null;
  /** The live attempt came from "Back to automatic timing": an original result then shows N_NO_AUTO. */
  readonly liveAttemptIsBack: boolean;
  /** A community shift remembered for this load, and whether it was shown. */
  readonly communityMs: number | null;
  readonly communityShown: boolean;
  /** The last list that reset the delay, while a failure of that reset may still be reported. */
  readonly openReset: OpenReset | null;
}

export type TimingResult = { readonly state: TimingState; readonly effects: readonly TimingEffect[] };

const CHECKING: TimingPhase = Object.freeze({ kind: "checking" });
const NO_FIT: TimingPhase = Object.freeze({ kind: "noFit" });
const CANCEL_ATTEMPT: TimingEffect = Object.freeze({ effect: "cancelAttempt" });
const RESET_DELAY: TimingEffect = Object.freeze({ effect: "resetDelay" });
/** The three original reasons a community shift may be shown from (rule 3). */
const COMMUNITY_REASONS: ReadonlySet<OriginalReason> = new Set(["noReference", "playerCannot", "engineUnavailable"]);

function original(reason: OriginalReason): TimingPhase {
  return { kind: "original", reason };
}

export function initialTiming(context: TimingContext): TimingState {
  return {
    context: {
      settingOn: context.settingOn === true,
      communityGate: context.communityGate === true,
      playerCanCheck: context.playerCanCheck === true,
      delayAvailable: context.delayAvailable === true,
      postsCommunity: context.postsCommunity === true,
    },
    phase: original("none"),
    subtitle: null,
    attemptsStarted: 0,
    liveAttempt: null,
    liveAttemptIsBack: false,
    communityMs: null,
    communityShown: false,
    openReset: null,
  };
}

/** Apply one event. Returns the next state and the effects to run, in order; the input is never changed. */
export function reduceTiming(state: TimingState, event: TimingEvent): TimingResult {
  if (event.type === "delayResetFailed") return delayResetFailed(state);
  // A community shift, or a verdict that is not accepted, may arrive while the zero write waits; any other
  // event starts a new list, and a later reset failure no longer belongs to the old one.
  const base = keepsOpenReset(state, event) || state.openReset === null ? state : { ...state, openReset: null };
  const result = dispatch(base, event);
  const reset = result.effects.findIndex((effect) => effect.effect === "resetDelay");
  if (reset < 0) return result;
  const openReset: OpenReset = {
    rest: result.effects.slice(reset + 1),
    undo: event.type === "useOriginal" ? state.phase : null,
    fromBack: event.type === "backToAutomatic",
  };
  return { state: { ...result.state, openReset }, effects: result.effects };
}

function keepsOpenReset(state: TimingState, event: TimingEvent): boolean {
  if (event.type === "communityShift") return true;
  return event.type === "verdict" && !verdictAccepted(state, event.attempt);
}

function verdictAccepted(state: TimingState, attempt: number): boolean {
  return state.phase.kind === "checking" && state.subtitle !== null && state.liveAttempt !== null && attempt === state.liveAttempt;
}

function dispatch(state: TimingState, event: Exclude<TimingEvent, { type: "delayResetFailed" }>): TimingResult {
  switch (event.type) {
    case "load":
      return { state: { ...initialTiming(state.context), attemptsStarted: state.attemptsStarted }, effects: [CANCEL_ATTEMPT] };
    case "subtitleOff":
      return { state: { ...settled(state), phase: original("none"), subtitle: null }, effects: [CANCEL_ATTEMPT] };
    case "mount":
      return mount(state, event);
    case "verdict":
      return verdict(state, event);
    case "communityShift":
      return communityShift(state, event.ms);
    case "step":
      return viewerChange(state, event.deltaSeconds, false);
    case "toolDelta":
      return viewerChange(state, event.deltaSeconds, true);
    case "toolRefused":
      return { state, effects: [notice(event.reason)] };
    case "chooseRatio":
      return chooseRatio(state, event.ratioId);
    case "useOriginal":
      return useOriginal(state);
    case "backToAutomatic":
      return backToAutomatic(state);
  }
  return unchanged(state);
}

function unchanged(state: TimingState): TimingResult {
  return { state, effects: [] };
}

function settled(state: TimingState): TimingState {
  return { ...state, liveAttempt: null, liveAttemptIsBack: false };
}

function notice(id: TimingNoticeId, d?: string): TimingEffect {
  const text = copyText(id, d === undefined ? {} : { d });
  return d === undefined ? { effect: "showNotice", id, text } : { effect: "showNotice", id, d, text };
}

function applyDelay(seconds: number): TimingEffect {
  return { effect: "applyDelay", seconds };
}

function reselectOriginal(subtitle: MountedSubtitle): TimingEffect[] {
  return subtitle.kind === "embedded" ? [] : [{ effect: "reselect", subtitleKey: subtitle.key, base: "original" }];
}

/** Rule 1: a mount restores a saved hand record as written, or resets the delay, mounts the raw file and
 *  starts an attempt when one can run. */
function mount(state: TimingState, event: Extract<TimingEvent, { type: "mount" }>): TimingResult {
  const subtitle: MountedSubtitle = { key: event.subtitleKey, kind: event.kind, eligible: event.eligible === true };
  const next: TimingState = { ...settled(state), subtitle };
  const effects: TimingEffect[] = [CANCEL_ATTEMPT];
  const record = event.record;
  const restored = record ? restorableRecord(record, subtitle) : null;
  if (restored) {
    // Written even when it equals the current value; no reset and no attempt (H1).
    effects.push(...restoreMount(restored, subtitle), applyDelay(restored.handSeconds));
    return { state: { ...next, phase: { kind: "hand", ...restored } }, effects };
  }
  effects.push(RESET_DELAY, ...rawMount(subtitle));
  if (record) {
    // Base automatic, or a record this wave cannot rebuild as written: never applied (H3).
    effects.push(notice("N_RESTORE_FAILED"));
    return { state: { ...next, phase: original("restoreFailed") }, effects };
  }
  return startOrOriginal(next, effects, false);
}

/** An embedded track is selected by the viewer, so the app mounts nothing for it. */
function rawMount(subtitle: MountedSubtitle): TimingEffect[] {
  return subtitle.kind === "embedded" ? [] : [{ effect: "mountRaw", subtitleKey: subtitle.key }];
}

function restoreMount(record: TimingRecord, subtitle: MountedSubtitle): TimingEffect[] {
  if (record.baseKind === "ratio" && record.ratioId !== null) {
    return [{ effect: "mountPrepared", subtitleKey: subtitle.key, base: `ratio:${record.ratioId}` }];
  }
  return rawMount(subtitle);
}

/** A saved base none or ratio record, rebuilt from its own fields only, or null when it is base automatic or
 *  not something this app can apply as written (a value past the hand bound, an unknown ratio, a ratio on a
 *  track the app does not own). */
function restorableRecord(record: TimingRecord, subtitle: MountedSubtitle): TimingRecord | null {
  const tenths = handTenths(record.handSeconds);
  if (!(Math.abs(tenths) <= HAND_MAX_TENTHS)) return null;
  const baseShiftMs = Number.isFinite(record.baseShiftMs) ? record.baseShiftMs : 0;
  const folded = record.folded === true;
  if (record.baseKind === "none") {
    return { handSeconds: secondsOf(tenths), baseKind: "none", ratioId: null, baseShiftMs, folded };
  }
  const ratio = record.baseKind === "ratio" && record.ratioId !== null ? frameRatioById(record.ratioId) : null;
  if (!ratio || subtitle.kind === "embedded") return null;
  return { handSeconds: secondsOf(tenths), baseKind: "ratio", ratioId: ratio.id, baseShiftMs, folded };
}

function blockedReason(state: TimingState, subtitle: MountedSubtitle): OriginalReason | null {
  if (!state.context.settingOn) return "settingOff";
  if (!state.context.playerCanCheck) return "playerCannot";
  if (!subtitle.eligible || subtitle.kind === "embedded") return "notEligible";
  return null;
}

function startOrOriginal(state: TimingState, effects: TimingEffect[], fromBack: boolean): TimingResult {
  const subtitle = state.subtitle;
  if (!subtitle) return { state, effects };
  const reason = blockedReason(state, subtitle);
  if (reason !== null) return enterOriginal(state, effects, reason, fromBack);
  const attempt = state.attemptsStarted + 1;
  effects.push({ effect: "startAttempt", subtitleKey: subtitle.key, attempt });
  return {
    state: { ...state, phase: CHECKING, attemptsStarted: attempt, liveAttempt: attempt, liveAttemptIsBack: fromBack },
    effects,
  };
}

function communityApplies(state: TimingState): state is TimingState & { readonly communityMs: number } {
  return state.context.settingOn && state.context.communityGate && state.communityMs !== null && !state.communityShown;
}

/** Enter original(reason). From the three reasons of rule 3 a remembered community shift is shown instead;
 *  otherwise an attempt started by "Back to automatic timing" says that automatic timing is not available. */
function enterOriginal(state: TimingState, effects: TimingEffect[], reason: OriginalReason, fromBack: boolean): TimingResult {
  if (COMMUNITY_REASONS.has(reason) && communityApplies(state)) {
    const ms = state.communityMs;
    effects.push(applyDelay(ms / 1000), notice("N_COMMUNITY", formatTenths(toTenths(ms))));
    return { state: { ...state, phase: { kind: "corrected", source: "community", shiftMs: ms }, communityShown: true }, effects };
  }
  if (fromBack && state.context.settingOn) effects.push(notice("N_NO_AUTO"));
  return { state: { ...state, phase: original(reason) }, effects };
}

/** Rule 2: only the live attempt's verdict, while checking, changes anything. */
function verdict(state: TimingState, event: Extract<TimingEvent, { type: "verdict" }>): TimingResult {
  const subtitle = state.subtitle;
  if (!subtitle || !verdictAccepted(state, event.attempt)) return unchanged(state);
  const fromBack = state.liveAttemptIsBack;
  const next = settled(state);
  const referenceCues = event.referenceCues ?? 0;
  if (event.verdict === "corrected") {
    const { shiftMs, ratePpm, foldable } = event.summary;
    // A correction nobody could measure is never known to be small, and never shown with a number or as in time.
    const measured = event.summary.measured !== false;
    if ((!measured || Math.abs(shiftMs) > AUTO_LARGE_SHIFT_MS) && referenceCues < NO_FIT_MIN_REFERENCE_CUES) {
      // Thin-reference bar: a large shift against a thin reference is dropped.
      return enterOriginal(next, reselectOriginal(subtitle), "noReference", fromBack);
    }
    if (measured && Math.abs(ratePpm) < RATE_NEGLIGIBLE_PPM) {
      const effects = Math.abs(shiftMs) >= NOTICE_MIN_SHIFT_MS ? [notice("N_CORRECTED", formatTenths(toTenths(shiftMs)))] : [];
      return { state: { ...next, phase: { kind: "corrected", source: "reference", shiftMs, foldable: foldable === true } }, effects };
    }
    return { state: { ...next, phase: { kind: "correctedRate", shiftMs } }, effects: [notice("N_CORRECTED_RATE")] };
  }
  if (event.verdict === "rejected") {
    if (referenceCues >= NO_FIT_MIN_REFERENCE_CUES) return { state: { ...next, phase: NO_FIT }, effects: [] };
    return enterOriginal(next, [], "noReference", fromBack);
  }
  return enterOriginal(next, [], event.verdict, fromBack);
}

/** Rule 1b: the zero write of the open list was not confirmed. The answer replaces what followed the reset:
 *  no attempt runs and nothing queued behind the reset writes or saves a timing; the subtitle is still
 *  mounted. "Use original timing" is undone (nothing ran, the corrected file stays). A failed restore keeps
 *  its rows (H1), and a state that already says this player cannot check, or a community shift that wrote a
 *  known value over the unknown one, runs the rest as listed. Anything else ends in original(playerCannot). */
function delayResetFailed(state: TimingState): TimingResult {
  const open = state.openReset;
  if (open === null) return unchanged(state);
  const closed: TimingState = { ...state, openReset: null };
  if (open.undo !== null) return { state: { ...closed, phase: open.undo }, effects: [] };
  const phase = state.phase;
  const listed = (phase.kind === "original" && (phase.reason === "playerCannot" || phase.reason === "restoreFailed"))
    || (phase.kind === "corrected" && phase.source === "community");
  if (listed) return { state: closed, effects: [...open.rest] };
  const mounts = open.rest.filter((effect) => effect.effect === "mountRaw" || effect.effect === "reselect");
  return enterOriginal(settled(closed), mounts, "playerCannot", open.fromBack);
}

/** Rule 3: remembered for the load, shown at most once, and only from the three original reasons. */
function communityShift(state: TimingState, ms: number): TimingResult {
  if (!Number.isFinite(ms) || !(Math.abs(ms) <= HAND_MAX_ABS_S * 1000) || state.communityShown) return unchanged(state);
  const remembered: TimingState = { ...state, communityMs: ms };
  const phase = state.phase;
  if (phase.kind === "original" && COMMUNITY_REASONS.has(phase.reason) && communityApplies(remembered)) {
    return enterOriginal(remembered, [], phase.reason, false);
  }
  return unchanged(remembered);
}

/** Where a viewer change starts from (rule 4): the hand value it adds to, the base it keeps, and the mount
 *  that must come first. */
type HandStart = {
  readonly tenths: number;
  readonly baseKind: HandBaseKind;
  readonly ratioId: FrameRatioId | null;
  readonly baseShiftMs: number;
  readonly folded: boolean;
  readonly mount: readonly TimingEffect[];
};

function handStart(phase: TimingPhase, subtitle: MountedSubtitle): HandStart {
  switch (phase.kind) {
    case "hand":
      return { tenths: handTenths(phase.handSeconds), baseKind: phase.baseKind, ratioId: phase.ratioId, baseShiftMs: phase.baseShiftMs, folded: phase.folded, mount: [] };
    case "corrected":
      if (phase.source === "community") {
        return { tenths: toTenths(phase.shiftMs), baseKind: "none", ratioId: null, baseShiftMs: phase.shiftMs, folded: true, mount: [] };
      }
      if (phase.foldable) {
        return { tenths: toTenths(phase.shiftMs), baseKind: "none", ratioId: null, baseShiftMs: phase.shiftMs, folded: true, mount: reselectOriginal(subtitle) };
      }
      return engineCorrectedStart(phase.shiftMs, subtitle);
    case "correctedRate":
      return engineCorrectedStart(phase.shiftMs, subtitle);
    default:
      // original (restoreFailed included: the old record is replaced), checking and noFit: the original file.
      return { tenths: 0, baseKind: "none", ratioId: null, baseShiftMs: 0, folded: false, mount: [] };
  }
}

function engineCorrectedStart(shiftMs: number, subtitle: MountedSubtitle): HandStart {
  return {
    tenths: 0,
    baseKind: "automatic",
    ratioId: null,
    baseShiftMs: shiftMs,
    folded: false,
    mount: [{ effect: "mountPrepared", subtitleKey: subtitle.key, base: "engineCorrected" }],
  };
}

/** Save the new hand value and enter hand. Only a plain value the viewer set against the original file is
 *  posted, never a folded one and never an own file's (H2). */
function commitHand(
  state: TimingState,
  subtitle: MountedSubtitle,
  effects: TimingEffect[],
  record: TimingRecord,
  options: { readonly mayPost: boolean; readonly toolNotice: boolean },
): TimingResult {
  effects.push({ effect: "save", subtitleKey: subtitle.key, record });
  if (options.mayPost && state.context.postsCommunity && record.baseKind === "none" && !record.folded && subtitle.kind !== "file") {
    effects.push({ effect: "postCommunity", seconds: record.handSeconds });
  }
  if (options.toolNotice) effects.push(notice("N_HAND", formatTenths(handTenths(record.handSeconds))));
  return { state: { ...settled(state), phase: { kind: "hand", ...record } }, effects };
}

/** Rule 4: a step or a tool result. A result past the hand bound is refused (a tool says so). */
function viewerChange(state: TimingState, deltaSeconds: number, fromTool: boolean): TimingResult {
  const subtitle = state.subtitle;
  if (!subtitle || !Number.isFinite(deltaSeconds)) return unchanged(state);
  const start = handStart(state.phase, subtitle);
  const tenths = start.tenths + handTenths(deltaSeconds);
  if (!(Math.abs(tenths) <= HAND_MAX_TENTHS)) return fromTool ? { state, effects: [notice("N_TOO_FAR")] } : unchanged(state);
  const record: TimingRecord = {
    handSeconds: secondsOf(tenths),
    baseKind: start.baseKind,
    ratioId: start.ratioId,
    baseShiftMs: start.baseShiftMs,
    folded: start.folded,
  };
  const effects: TimingEffect[] = state.phase.kind === "checking" ? [CANCEL_ATTEMPT] : [];
  effects.push(...start.mount, applyDelay(record.handSeconds));
  return commitHand(state, subtitle, effects, record, { mayPost: true, toolNotice: fromTool });
}

/** "Frame rate fix": a table ratio mounts the retimed original file and keeps the hand value; Off (null)
 *  returns to the original file with the same value. A ratio choice is saved but never posted. */
function chooseRatio(state: TimingState, ratioId: string | null): TimingResult {
  const subtitle = state.subtitle;
  const phase = state.phase;
  if (!subtitle || subtitle.kind === "embedded") return unchanged(state);
  if (ratioId === null) {
    if (phase.kind !== "hand" || phase.baseKind !== "ratio") return unchanged(state);
    const record: TimingRecord = { handSeconds: phase.handSeconds, baseKind: "none", ratioId: null, baseShiftMs: phase.baseShiftMs, folded: phase.folded };
    return commitHand(state, subtitle, [...reselectOriginal(subtitle), applyDelay(record.handSeconds)], record, { mayPost: false, toolNotice: false });
  }
  const ratio = frameRatioById(ratioId);
  if (!ratio) return unchanged(state);
  const start = handStart(phase, subtitle);
  if (!(Math.abs(start.tenths) <= HAND_MAX_TENTHS)) return unchanged(state);
  const record: TimingRecord = {
    handSeconds: secondsOf(start.tenths),
    baseKind: "ratio",
    ratioId: ratio.id,
    baseShiftMs: start.baseKind === "automatic" ? 0 : start.baseShiftMs,
    folded: start.folded,
  };
  const effects: TimingEffect[] = phase.kind === "checking" ? [CANCEL_ATTEMPT] : [];
  effects.push({ effect: "mountPrepared", subtitleKey: subtitle.key, base: `ratio:${ratio.id}` }, applyDelay(record.handSeconds));
  return commitHand(state, subtitle, effects, record, { mayPost: false, toolNotice: false });
}

/** "Use original timing" from an automatic state: an explicit zero, protected like any hand value. */
function useOriginal(state: TimingState): TimingResult {
  const subtitle = state.subtitle;
  const kind = state.phase.kind;
  if (!subtitle || (kind !== "corrected" && kind !== "correctedRate")) return unchanged(state);
  const record: TimingRecord = { handSeconds: 0, baseKind: "none", ratioId: null, baseShiftMs: 0, folded: false };
  return commitHand(state, subtitle, [RESET_DELAY, ...reselectOriginal(subtitle)], record, { mayPost: true, toolNotice: false });
}

/** Rule 5: forget the saved record and start over as a fresh mount would; with the setting off this is
 *  "Remove my timing" and ends in original(settingOff). */
function backToAutomatic(state: TimingState): TimingResult {
  const subtitle = state.subtitle;
  const phase = state.phase;
  if (!subtitle || !(phase.kind === "hand" || (phase.kind === "original" && phase.reason === "restoreFailed"))) {
    return unchanged(state);
  }
  const effects: TimingEffect[] = [{ effect: "forget", subtitleKey: subtitle.key }, RESET_DELAY, ...reselectOriginal(subtitle)];
  return startOrOriginal(settled(state), effects, true);
}

// ---- Timing page (5.10) -------------------------------------------------------------------------------

const ORIGINAL_STATUS: Readonly<Record<OriginalReason, TimingCopyId>> = Object.freeze({
  none: "ST_ORIGINAL",
  settingOff: "ST_ORIGINAL_OFF",
  noReference: "ST_ORIGINAL_NOREF",
  notEligible: "ST_ORIGINAL_NOREF",
  playerCannot: "ST_ORIGINAL_PLAYER",
  engineUnavailable: "ST_ORIGINAL_UNCHECKED",
  restoreFailed: "ST_RESTORE_FAILED",
});

/** The status line id of the timing in effect. */
export function statusId(state: { readonly phase: TimingPhase }): TimingCopyId {
  const phase = state.phase;
  switch (phase.kind) {
    case "original":
      return ORIGINAL_STATUS[phase.reason];
    case "checking":
      return "ST_CHECKING";
    case "noFit":
      return "ST_ORIGINAL_NOMATCH";
    case "correctedRate":
      return "ST_CORRECTED_RATE";
    case "corrected":
      if (phase.source === "community") return "ST_COMMUNITY";
      return Math.abs(phase.shiftMs) < NOTICE_MIN_SHIFT_MS ? "ST_IN_TIME" : "ST_CORRECTED";
    case "hand":
      if (phase.baseKind === "ratio") return "ST_HAND_RATIO";
      if (phase.baseKind === "automatic") return "ST_HAND_ON_AUTO";
      return handTenths(phase.handSeconds) === 0 ? "ST_HAND_ORIGINAL" : "ST_HAND";
  }
}

/** The status line, filled. */
export function statusText(state: { readonly phase: TimingPhase }): string {
  const phase = state.phase;
  if (phase.kind === "hand") {
    const label = phase.ratioId === null ? undefined : frameRatioById(phase.ratioId)?.label;
    return copyText(statusId(state), { d: formatTenths(handTenths(phase.handSeconds)), label });
  }
  if (phase.kind === "corrected") return copyText(statusId(state), { d: formatTenths(toTenths(phase.shiftMs)) });
  return copyText(statusId(state));
}

export interface TimingPageFlags {
  readonly settingOn: boolean;
  /** A hand delay can be applied to the active subtitle. */
  readonly delayAvailable: boolean;
  /** The active subtitle is a file the app attached (add-on, community or own file). */
  readonly externalActive: boolean;
}

export type TimingPage = { readonly statusRows: readonly TimingCopyId[]; readonly rows: readonly TimingCopyId[] };

const STEP_ROWS: readonly TimingCopyId[] = Object.freeze([
  "R_STEP_EARLIER_COARSE",
  "R_STEP_LATER_COARSE",
  "R_STEP_EARLIER_FINE",
  "R_STEP_LATER_FINE",
] as const);

/** The Timing page: status rows, then rows, in order. A track with no hand delay that the app did not
 *  attach is fixed: two status rows and nothing else. */
export function timingRows(state: { readonly phase: TimingPhase }, flags: TimingPageFlags): TimingPage {
  if (!flags.externalActive && !flags.delayAvailable) return { statusRows: ["ST_FIXED", "ST_FIXED_HINT"], rows: [] };
  const phase = state.phase;
  const rows: TimingCopyId[] = [];
  if (phase.kind === "hand" || (phase.kind === "original" && phase.reason === "restoreFailed")) {
    rows.push(flags.settingOn ? "R_BACK_AUTO" : "R_REMOVE_HAND");
  }
  if (phase.kind === "corrected" || phase.kind === "correctedRate") rows.push("R_USE_ORIGINAL");
  if (flags.delayAvailable) rows.push(...STEP_ROWS);
  if (flags.delayAvailable && flags.externalActive) rows.push("R_LINE");
  if (flags.delayAvailable) rows.push("R_TAP");
  if (flags.externalActive) rows.push("R_RATIO");
  return { statusRows: [statusId(state)], rows };
}
