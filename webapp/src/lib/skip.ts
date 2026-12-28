// Title lookups can suggest a manual action. Only the mounted file supplies chapter evidence.
import type { SkipSegment } from "./playerControls";
import { readProviderText } from "./responseBytes";
import { getSettings, onBrowserPermissionsChange } from "./settings";
import { onSessionAuthority } from "./vault";

const SKIP_HOST = "https://skip.vortx.tv";
const SKIP_TIMEOUT_MS = 3500;
interface Span { start: number; end: number }
type Scene = "mid" | "post" | "extra";
export type CreditScenes = Partial<Record<Scene, number>>;
export interface SkipTimeline {
  candidates: SkipSegment[];
  stories: Span[];
  incompleteStory?: boolean;
}

/** Never turn a partial or conflicting episode address into a film lookup. */
export function skipKey(id: string, season?: number, episode?: number): string | null {
  const m = /^(tt\d{7,8})(?::(\d+):(\d+))?$/.exec(id);
  if (!m) return null;
  const base = `imdb:${m[1]}`;
  if (season === undefined && episode === undefined) return !m[2] ? base : null;
  if (season === undefined || episode === undefined || !Number.isInteger(season) || !Number.isInteger(episode) ||
      season < 0 || season > 1000 || episode < 1 || episode > 10000 ||
      (m[2] && (m[2] !== String(season) || m[3] !== String(episode)))) return null;
  return `${base}:${season}:${episode}`;
}

/** A disabled, withdrawn or stale lookup supplies no provider cues. Mounted chapters remain independent. */
export async function fetchSkipSegments(
  id: string, season?: number, episode?: number, current?: () => boolean,
): Promise<SkipTimeline> {
  const empty = { candidates: [], stories: [] };
  const key = skipKey(id, season, episode);
  if (!key || !current || getSettings("permissions").onlineSkipSuggestions !== true) return empty;
  const controller = new AbortController();
  const abort = () => controller.abort();
  const permitted = () => !controller.signal.aborted && current() && getSettings("permissions").onlineSkipSuggestions === true;
  const offSettings = onBrowserPermissionsChange(next => { if (next.onlineSkipSuggestions !== true) abort(); });
  const offOwner = onSessionAuthority(abort);
  const timer = setTimeout(abort, SKIP_TIMEOUT_MS);
  try {
    if (!permitted()) return empty;
    const res = await fetch(`${SKIP_HOST}/skip?key=${encodeURIComponent(key)}`, {
      signal: controller.signal, credentials: "omit", redirect: "error", referrerPolicy: "no-referrer",
    });
    if (!res.ok || !permitted()) return empty;
    const data = JSON.parse(await readProviderText(res, controller.signal));
    return permitted() ? normaliseSkipTimeline(data?.segments) : empty;
  } catch {
    return empty;
  } finally {
    clearTimeout(timer);
    offSettings();
    offOwner();
  }
}

type Cue = SkipSegment["kind"] | "story";
const storyTitles = new Set([
  "post credits", "post credit", "postcredits", "post credit scene", "post credits scene",
  "mid credit", "mid credits", "mid credit scene", "mid credits scene", "after credits", "after credits scene",
  "stinger", "scène post générique", "escena post créditos", "エンドカード後", "彩蛋",
]);
function kindFor(label: string, chapter = false): Cue | null {
  const title = label.toLowerCase().replace(/[^\p{L}\p{N}]+/gu, " ").trim();
  if (chapter && storyTitles.has(title.replace(/ [1-9][0-9]?$/, ""))) return "story";
  switch (title) {
    case "intro": case "opening": case "op": case "opening credits": case "opening theme":
    case "vorspann": case "générique de début": case "apertura": case "オープニング": case "片头": case "片頭":
      return "intro";
    case "recap": case "previously": case "previously on": case "récapitulatif": case "resumen":
    case "前回まで": case "前情提要": return "recap";
    case "outro": case "credits": case "ending": case "closing": case "ed": case "closing credits":
    case "end credits": case "ending credits": case "ending theme": case "crédits": case "générique de fin":
    case "abspann": case "créditos": case "エンディング": case "片尾": return "credits";
    case "preview": case "next episode": case "next episode preview": case "vorschau": case "avance":
    case "次回予告": return "preview";
    case "post credit": return "story";
    default: return null;
  }
}

export function skipLabel(kind: SkipSegment["kind"]): string {
  return { intro: "Skip Intro", recap: "Skip Recap", credits: "Skip Credits", preview: "Skip Preview" }[kind];
}

function add(timing: SkipTimeline, kind: Cue | null, start: unknown, end: unknown, manualOnly: boolean): boolean {
  if (!kind || typeof start !== "number" || !Number.isFinite(start) || start < 0 ||
      typeof end !== "number" || end <= start || !(Number.isFinite(end) || (kind === "story" && end === Infinity))) return false;
  const span = { start: Math.round(start * 1000) / 1000, end: Math.round(end * 1000) / 1000 };
  if (!Number.isSafeInteger(Math.round(start * 1000)) || span.end <= span.start) return false;
  if (kind === "story") timing.stories.push(span);
  else if (Number.isSafeInteger(Math.round(end * 1000))) timing.candidates.push({ kind, ...span, manualOnly });
  else return false;
  return true;
}

/** Keyed provider timings are milliseconds. Older array-shaped replies carry seconds. */
export function normaliseSkipTimeline(raw: unknown): SkipTimeline {
  const timing: SkipTimeline = { candidates: [], stories: [] };
  if (!raw || typeof raw !== "object") return timing;
  const entries: Array<[string, unknown]> = Array.isArray(raw)
    ? raw.map(segment => ["", segment]) : Object.entries(raw);
  for (const [key, segment] of entries) {
    if (!segment || typeof segment !== "object" || Array.isArray(segment)) {
      if (segment != null && kindFor(key) === "story") timing.incompleteStory = true;
      continue;
    }
    const s = segment as Record<string, unknown>;
    const label = kindFor(key) === "story" ? key : s.type ?? s.category ?? key;
    const kind = typeof label === "string" ? kindFor(label) : null;
    if (kind === "story" && s.match === "out-of-range") continue;
    const ms = "start_ms" in s || "end_ms" in s;
    if (ms && (!Number.isSafeInteger(s.start_ms) || s.end_ms != null && !Number.isSafeInteger(s.end_ms))) {
      if (kind === "story") timing.incompleteStory = true;
      continue;
    }
    const start = ms ? Number(s.start_ms) / 1000 : s.startTime ?? s.start;
    const end = ms && s.end_ms != null ? Number(s.end_ms) / 1000 : ms ? undefined : s.endTime ?? s.end;
    if (kind === "credits" && ms && s.end_ms === null && typeof start === "number" && start >= 0) {
      timing.candidates.push({ kind, start, end: Infinity, manualOnly: true });
    } else if (!add(timing, kind, start, kind === "story" && end == null ? Infinity : end, true) && kind === "story") {
      timing.incompleteStory = true;
    }
  }
  return timing;
}

/** Read already loaded chapter tracks on this video. Never enable a track or fetch a chapter list. */
export function mountedSkipTimeline(timing: SkipTimeline, video?: HTMLVideoElement, inspect?: (spans: readonly Span[]) => void) {
  const { candidates, stories } = { candidates: [...timing.candidates], stories: [...timing.stories] };
  const duration = video?.duration;
  const known = typeof duration === "number" && Number.isFinite(duration) && duration > 0;
  // An open-ended or malformed protection hold need not establish a scene. Keep only
  // the last verified start per kind, never chapter text or its possible spoilers.
  const scenes: CreditScenes = {};
  const note = (kind: Scene, span: Span) => {
    if (known && span.start >= duration * 0.5 && span.start < duration && span.end > span.start)
      scenes[kind] = Math.max(scenes[kind] ?? 0, span.start);
  };
  for (const story of timing.stories) note("post", story);
  if (known) for (const track of Array.from(video?.textTracks ?? [])) {
    if (track.kind !== "chapters" || track.mode === "disabled") continue;
    try {
      for (const cue of Array.from(track.cues ?? []) as VTTCue[]) {
        if (typeof cue.text !== "string" || cue.text.length > 100) continue;
        const kind = kindFor(cue.text, true);
        if (add({ candidates, stories }, kind, cue.startTime, cue.endTime, false) && kind === "story") {
          const title = cue.text.trim().toLowerCase();
          note(title.startsWith("mid") ? "mid" : /^(post|after|scène post|escena post)/.test(title) ? "post" : "extra",
            stories[stories.length - 1]);
        }
      }
    } catch { /* a browser can withdraw a track while rebuilding the source */ }
  }
  const protectedSpans = stories.filter(s => !known || s.start < duration).sort((a, b) => a.start - b.start);
  inspect?.([...protectedSpans, ...candidates]);
  const protectedUntil = protectedSpans.reduce((last, s) =>
    Math.max(last, known && Number.isFinite(s.end) ? Math.min(s.end, duration) : s.end), timing.incompleteStory ? Infinity : 0);
  const order = { intro: 0, recap: 1, credits: 2, preview: 3 };
  const segments: SkipSegment[] = [];
  candidates.sort((a, b) => Number(!!a.manualOnly) - Number(!!b.manualOnly) ||
    a.start - b.start || a.end - b.end || order[a.kind] - order[b.kind]);
  for (const cue of candidates) {
    const { start, kind } = cue;
    const bound = known && kind === "credits" && cue.end === Infinity ? duration : cue.end;
    if (!Number.isFinite(bound)) continue;
    if (known && (bound > duration || bound - start < 5 ||
        (kind === "intro" || kind === "recap" ? bound > duration * 0.6 || bound - start > 1200 : start < duration * 0.5))) continue;
    const end = protectedSpans.find(s => s.end > start && s.start < bound)?.start ?? bound;
    if (end <= start || segments.some(s => s.start < end && start < s.end)) continue;
    // Local cues sort before estimates. Once both opening boundaries are observed on this file,
    // a disjoint provider opening belongs to a different edit, not an extra skip inside dialogue.
    if (cue.manualOnly && (kind === "intro" || kind === "recap") &&
        segments.some(s => s.manualOnly === false && s.kind === "intro") &&
        segments.some(s => s.manualOnly === false && s.kind === "recap")) continue;
    const hold = timing.incompleteStory && (kind === "credits" || kind === "preview");
    const segment = { ...cue, end, manualOnly: hold ? true : cue.manualOnly };
    if (kind === "intro") {
      // A prompt before the intro must not offer a jump over a protected scene.
      const floor = protectedSpans.reduce((last, s) => s.end <= start ? Math.max(last, s.end) : last, 0);
      if (timing.incompleteStory || floor) segment.introLeadFloor = timing.incompleteStory ? start : floor;
    }
    segments.push(segment);
  }
  return { segments: segments.sort((a, b) => a.start - b.start), protectedUntil,
    ...(Object.keys(scenes).length ? { scenes } : {}) };
}

export function creditSceneLabel(scenes: CreditScenes | undefined, seconds: number): string {
  if (!scenes || !Number.isFinite(seconds) || seconds < 0) return "";
  const mid = (scenes.mid ?? 0) > seconds, post = (scenes.post ?? 0) > seconds;
  return mid && post ? "Mid- and post-credits scenes" : mid ? "Mid-credits scene" :
    post ? "Post-credits scene" : (scenes.extra ?? 0) > seconds ? "Credits scene" : "";
}

/** The manual button has its own window. Never change a cue used by the automatic clock or seek. */
export function skipPromptAt(segments: SkipSegment[], time: number, seconds: number): SkipSegment | null {
  const current = segments.find(s => time >= s.start && time < s.end - 0.5);
  if (current) {
    // Keep a full second before the existing half-second end guard, or the whole shorter window.
    return current.kind === "intro" && time < Math.min(current.start + seconds, current.end - 1.5) ? null : current;
  }
  if (seconds >= 0 || time < 0) return null;
  const next = segments.find(s => s.kind === "intro" && s.end - s.start > 0.5 && time < s.start &&
    time >= Math.max(s.start + seconds, s.introLeadFloor ?? 0));
  // Respect the full earlier cue, including its end guard, even when its action was dismissed.
  return next && !segments.some(s => s.start < next.start && s.end > time) ? next : null;
}

export function normaliseSkipSegments(raw: unknown): SkipSegment[] {
  return mountedSkipTimeline(normaliseSkipTimeline(raw)).segments.map(({ kind, start, end }) => ({ kind, start, end }));
}
