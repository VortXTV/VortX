// Title lookups can suggest a manual action. Only the mounted file supplies chapter evidence.
import { matchingSkipEdges } from "./autoSkip";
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
  /** Only a response to this play's lookup may corroborate the mounted file. */
  estimates?: Map<SkipSegment, { exact: boolean; runtime: number }>;
  requestedFor?: (id: string, season?: number, episode?: number) => boolean;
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
  id: string, season?: number, episode?: number, current?: () => boolean, signal?: AbortSignal,
): Promise<SkipTimeline> {
  const empty = { candidates: [], stories: [] };
  const key = skipKey(id, season, episode);
  if (signal?.aborted || !key || !current || getSettings("permissions").onlineSkipSuggestions !== true) return empty;
  const controller = new AbortController();
  const abort = () => controller.abort();
  signal?.addEventListener("abort", abort, { once: true });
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
    return permitted() ? skipReply(data, key) : empty;
  } catch {
    return empty;
  } finally {
    clearTimeout(timer);
    signal?.removeEventListener("abort", abort);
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
  // Rounding a scene start up or its end down could put a seek or advance inside the scene.
  const span = kind === "story" ? { start, end } :
    { start: Math.round(start * 1000) / 1000, end: Math.round(end * 1000) / 1000 };
  if (!Number.isSafeInteger(Math.round(start * 1000)) || span.end <= span.start) return false;
  if (kind === "story") timing.stories.push(span);
  else if (Number.isSafeInteger(Math.round(end * 1000))) timing.candidates.push({ kind, ...span, manualOnly });
  else return false;
  return true;
}

// Some replies repeat the requested coordinates. Reject partial, foreign or contradictory echoes.
function addressedTo(row: Record<string, unknown>, key: string) {
  const [, id, season, episode] = key.split(":");
  if ("key" in row && row.key !== key || "imdb_id" in row && row.imdb_id !== id) return false;
  if (!("season" in row || "episode" in row)) return true;
  return season === undefined ? row.season == null && row.episode == null :
    row.season === Number(season) && row.episode === Number(episode);
}

// An absent echo is fine for manual suggestions. Confirmation needs the complete address
// in the validated response or the individual estimate, plus an independently reported runtime.
function confirmsAddress(row: Record<string, unknown>, key: string) {
  const [, id, season, episode] = key.split(":");
  return row.key === key || row.imdb_id === id && (season === undefined ||
    row.season === Number(season) && row.episode === Number(episode));
}

export function skipReply(data: unknown, key: string): SkipTimeline {
  if (data && typeof data === "object" && !Array.isArray(data)) {
    const response = data as Record<string, unknown>;
    if (addressedTo(response, key)) {
      const timing = normaliseSkipTimeline(response.segments, key, response);
      if (timing.candidates.length || timing.stories.length || timing.incompleteStory) {
        timing.requestedFor = (id, season, episode) => skipKey(id, season, episode) === key;
      }
      return timing;
    }
  }
  return { candidates: [], stories: [] };
}

/** Keyed provider timings are milliseconds. Older array-shaped replies carry seconds. */
export function normaliseSkipTimeline(raw: unknown, keyForPlay?: string, response?: Record<string, unknown>): SkipTimeline {
  const runtime = response?.duration_ms;
  const confirmed = response && keyForPlay && confirmsAddress(response, keyForPlay);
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
    if (s.match === "out-of-range" || (keyForPlay && !addressedTo(s, keyForPlay))) continue;
    if (kind !== "story" && ("match" in s && s.match !== "agnostic" && s.match !== "exact" && s.match !== "shifted" ||
        "confidence" in s && !(typeof s.confidence === "number" && s.confidence > 0 && s.confidence <= 1))) continue;
    const ms = "start_ms" in s || "end_ms" in s;
    if (ms && (!Number.isSafeInteger(s.start_ms) || s.end_ms != null && !Number.isSafeInteger(s.end_ms))) {
      if (kind === "story") timing.incompleteStory = true;
      continue;
    }
    const start = ms ? Number(s.start_ms) / 1000 : s.startTime ?? s.start;
    const end = ms && s.end_ms != null ? Number(s.end_ms) / 1000 : ms ? undefined : s.endTime ?? s.end;
    if (kind === "credits" && ms && s.end_ms === null && typeof start === "number" && start >= 0) {
      timing.candidates.push({ kind, start, end: Infinity, manualOnly: true });
    } else if (!add(timing, kind, start, kind === "story" && end == null ? Infinity : end, true)) {
      if (kind === "story") timing.incompleteStory = true;
    } else if (keyForPlay && kind !== "story") {
      const duration = "duration_ms" in s ? s.duration_ms : runtime;
      if (typeof duration === "number" && Number.isSafeInteger(duration) && duration > 0 &&
          (runtime === undefined || duration === runtime)) {
        const exact = ms && s.match === "exact" && (!key || kindFor(key) === kind) &&
          (confirmed || confirmsAddress(s, keyForPlay));
        (timing.estimates ??= new Map()).set(timing.candidates[timing.candidates.length - 1], { exact, runtime: duration });
      }
    }
  }
  return timing;
}

/** Read already loaded chapter tracks on this video. Never enable a track or fetch a chapter list. */
export function mountedSkipTimeline(timing: SkipTimeline, video?: { duration: number; textTracks?: TextTrackList }, inspect?: (spans: readonly Span[]) => void) {
  const { candidates, stories } = { candidates: [...timing.candidates], stories: [...timing.stories] };
  const duration = video?.duration;
  const known = typeof duration === "number" && Number.isFinite(duration) && duration > 0;
  // An open-ended or malformed protection hold need not establish a scene. Keep only
  // the last verified start per kind, never chapter text or its possible spoilers.
  const scenes: CreditScenes = {};
  let incompleteStory = !!timing.incompleteStory;
  const chapters = new Map<SkipSegment, TextTrack>();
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
        if (!add({ candidates, stories }, kind, cue.startTime, cue.endTime, false)) {
          if (kind === "story") incompleteStory = true;
        } else if (kind !== "story") {
          chapters.set(candidates[candidates.length - 1], track);
        } else {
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
    Math.max(last, known && Number.isFinite(s.end) ? Math.min(s.end, duration) : s.end), incompleteStory ? Infinity : 0);
  const order = { intro: 0, recap: 1, credits: 2, preview: 3 };
  const segments: SkipSegment[] = [];
  candidates.sort((a, b) => Number(!!a.manualOnly) - Number(!!b.manualOnly) ||
    a.start - b.start || a.end - b.end || order[a.kind] - order[b.kind]);
  const bounded = candidates.filter(cue => {
    const { start, end, kind } = cue;
    const runtime = timing.estimates?.get(cue)?.runtime;
    if (known && runtime !== undefined && Math.abs(runtime - duration * 1000) > 2000) return false;
    const bound = known && kind === "credits" && end === Infinity ? duration : end;
    return Number.isFinite(start) && start >= 0 && Number.isFinite(bound) && start < bound &&
      (!known || (bound <= duration && bound - start >= 5 &&
        (kind === "intro" || kind === "recap" ? bound <= duration * 0.6 && bound - start <= 1200 : start >= duration * 0.5)));
  });
  // Compare the original edges before clipping at a protected scene or discarding overlaps.
  // Repeated chapter tracks and duplicate online estimates are each one source, never two votes.
  function agreement(cue: SkipSegment): SkipSegment["agreement"] {
    if (!known || !chapters.has(cue) || cue.kind === "preview") return;
    let agreed = false;
    // Two estimates can both be close to the chapter yet disagree with one another.
    const min = { start: cue.start, end: cue.end }, max = { ...min };
    for (const other of bounded) {
      if (cue === other || !Number.isFinite(other.end)) continue;
      const overlaps = other.start < cue.end && other.end > cue.start;
      if (other.kind !== cue.kind) {
        if (overlaps) return "conflict";
        continue;
      }
      if (!overlaps && chapters.get(other) === chapters.get(cue)) continue; // split credits in one track
      min.start = Math.min(min.start, other.start);
      min.end = Math.min(min.end, other.end);
      max.start = Math.max(max.start, other.start);
      max.end = Math.max(max.end, other.end);
      if (!overlaps || !matchingSkipEdges(min, max.start, max.end)) return "conflict";
      if (timing.estimates?.get(other)?.exact) agreed = true;
    }
    return agreed ? "agreed" : undefined;
  }
  const mountedKinds = new Set<SkipSegment["kind"]>();
  for (const cue of bounded) {
    const { start, kind } = cue;
    const bound = known && kind === "credits" && cue.end === Infinity ? duration : cue.end;
    const end = protectedSpans.find(s => s.end > start && s.start < bound)?.start ?? bound;
    if (end <= start || segments.some(s => s.start < end && start < s.end)) continue;
    // Local cues sort before estimates. Once both opening boundaries are observed on this file,
    // a disjoint provider opening belongs to a different edit, not an extra skip inside dialogue.
    if (cue.manualOnly && (kind === "intro" || kind === "recap") &&
        mountedKinds.has("intro") && mountedKinds.has("recap")) continue;
    if (chapters.has(cue)) mountedKinds.add(kind);
    const evidence = agreement(cue);
    const hold = evidence === "conflict" || (incompleteStory && (kind === "credits" || kind === "preview"));
    const segment = { ...cue, end, manualOnly: hold ? true : cue.manualOnly };
    if (evidence) segment.agreement = evidence;
    if (kind === "intro") {
      // A prompt before the intro must not offer a jump over a protected scene.
      const floor = protectedSpans.reduce((last, s) => s.end <= start ? Math.max(last, s.end) : last, 0);
      if (incompleteStory || floor) segment.introLeadFloor = incompleteStory ? start : floor;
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
