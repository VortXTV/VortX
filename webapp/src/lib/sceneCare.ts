import { observeOutput } from "./playerReceiver";
import { sceneMenu, type SceneIdentity, type ScenePlan, type SceneRange } from "./sceneMenu";

const masks = new WeakMap<HTMLVideoElement, ReadonlySet<string>>();
export function sceneCaptionsMasked(video: HTMLVideoElement) { return masks.has(video); }
const temporaryMute = new WeakSet<HTMLVideoElement>();
export function sceneMuted(video: HTMLVideoElement) { return temporaryMute.has(video) && video.muted && video.volume !== 0; }

/** Preserve VTT tags, timestamps and entities. Treat the list as literal, complete
 *  words. A caption renderer may apply this again to its own local text. */
export function maskSceneText(video: HTMLVideoElement, text: string): string {
  const words = masks.get(video);
  if (!words?.size) return text;
  return text.replace(/<[^<>\n]*>|&(?:[a-zA-Z]+|#\d+|#x[\da-fA-F]+);|[\p{L}\p{M}\p{N}_]+(?:['’-][\p{L}\p{M}\p{N}_]+)*/gu,
    word => words.has(word.normalize().toLowerCase()) ? "•••" : word);
}

function maskCaptions(video: HTMLVideoElement) {
  const changed = new Map<VTTCue, { original: string; masked: string }>();
  let selected: TextTrack[] = [];
  let updating = false;
  function restore() {
    for (const [cue, { original, masked }] of changed) {
      try { if (cue.text === masked) cue.text = original; } catch { /* The browser withdrew this cue. */ }
    }
    changed.clear();
    for (const track of selected) track.removeEventListener?.("cuechange", active);
    selected = [];
  }
  function mask(cues: TextTrackCueList | null) {
    if (!cues) return;
    for (let i = 0; i < cues.length; i++) {
      const cue = cues[i] as VTTCue;
      try {
        const original = cue.text;
        if (typeof original !== "string" || changed.get(cue)?.masked === original) continue;
        const masked = maskSceneText(video, original);
        if (masked === original) continue;
        cue.text = masked;
        if (cue.text === masked) changed.set(cue, { original, masked });
      } catch { /* Some embedded cues are read-only. */ }
    }
  }
  function active() {
    if (updating) return;
    updating = true;
    try {
      for (const track of selected) if (track.mode === "showing") mask(track.activeCues);
    } catch { /* The track changed while reading. */ }
    finally { updating = false; }
  }
  function refresh() {
    if (updating) return;
    updating = true;
    try {
      restore();
      if (!masks.has(video)) return;
      selected = Array.from(video.textTracks).filter(track =>
        track.mode === "showing" && ["subtitles", "captions", "forced"].includes(track.kind));
      for (const track of selected) {
        track.addEventListener?.("cuechange", active);
        try { mask(track.cues); } catch { /* A track may expose active cues only. */ }
      }
    } finally { updating = false; }
    active();
  }
  function update(words: readonly string[]) {
    const current = masks.get(video);
    if (words.length === (current?.size ?? 0) && words.every(word => current?.has(word))) return;
    if (words.length) masks.set(video, new Set(words));
    else masks.delete(video);
    refresh();
    if (typeof window.CustomEvent === "function") video.dispatchEvent(new window.CustomEvent("vortx:scene-mask"));
  }
  return { update, refresh };
}

type Controls = {
  current(): boolean;
  automatic(): boolean;
  maySkip(start: number, end: number): boolean;
  beforeSkip?(): void;
  changed?(): void;
};

export function mountSceneCare(video: HTMLVideoElement, menu: HTMLElement, identity: SceneIdentity, controls: Controls) {
  const mask = maskCaptions(video);
  let plan: ScenePlan | undefined, duration = 0;
  let hadRanges = false;
  let entered: SceneRange | undefined, seeking = false;
  let disposed = false, retired = false;
  const message = document.createElement("div");
  message.setAttribute("role", "status");
  message.setAttribute("aria-live", "polite");
  message.hidden = true;
  message.style.pointerEvents = "none";
  menu.parentNode?.appendChild(message);
  const announce = (text: string) => {
    if (message.textContent === text) return;
    message.className = text ? "pl-flash" : "";
    message.hidden = !text;
    message.textContent = text;
  };
  function release() {
    if (!temporaryMute.delete(video)) return;
    try { if (video.muted && video.volume !== 0) video.muted = false; } catch { /* Media element retired. */ }
  }
  function leave() {
    entered = undefined;
    seeking = false;
    release();
    announce("");
  }
  const output = observeOutput(video, () => sync("output"));
  const local = () => !disposed && !retired && !document.hidden && video.isConnected &&
    !video.error && !video.ended && !video.mediaKeys && output.local() &&
    document.pictureInPictureElement !== video &&
    !(video as HTMLVideoElement & { webkitDisplayingFullscreen?: boolean }).webkitDisplayingFullscreen &&
    controls.current();
  const editor = sceneMenu(menu, identity, {
    captions: true, current: local,
    now: () => video.seeking ? undefined : Math.floor(video.currentTime * 1000),
    changed(next, ms) {
      // A duration correction reloads the editor even on a file with no
      // personal ranges. Leave the original sheet's duration check in charge
      // there. Edits, lost authority and either set of ranges still erase it.
      if (!ms || ms === duration || hadRanges || next.ranges.length) controls.changed?.();
      hadRanges = next.ranges.length > 0;
      const same = ms && ms === duration && next.enabled && entered && next.ranges.find(row =>
        row.kind === entered?.kind && row.startMs === entered.startMs && row.endMs === entered.endMs);
      if (same) entered = same;
      else leave();
      plan = ms && next.enabled ? next : undefined;
      duration = ms;
      if (!ms) retired = true;
      mask.update(plan?.words ?? []);
      if (ms) act("edit");
    },
  });
  if (!editor) { message.remove(); output.dispose(); return; }

  function act(event: string) {
    const time = video.currentTime;
    const row = plan?.ranges.find(r => time * 1000 >= r.startMs && time * 1000 < r.endMs);
    if (row !== entered) leave();
    if (!row || video.seeking || event === "seeking") return leave();
    if (temporaryMute.has(video) && (!video.muted || video.volume === 0)) {
      temporaryMute.delete(video);
      announce("");
    }
    if (entered === row) return;
    if (row.kind === "skip" && (event === "seeked" || event === "edit")) {
      entered = row;
      return;
    }
    if (row.kind === "skip" && (video.paused || video.readyState < 3 || !controls.automatic())) return;
    entered = row;
    if (row.kind === "warn") return announce("Personal warning · You marked this scene.");
    if (row.kind === "mute") {
      if (video.muted || video.volume === 0) return;
      try {
        temporaryMute.add(video);
        video.muted = true;
        if (video.muted) return announce("Personal scene · Muted. Unmute to listen.");
      } catch { /* Refused by the device. */ }
      temporaryMute.delete(video);
      return announce("Personal scene · This player could not mute.");
    }
    const start = row.startMs / 1000, end = row.endMs / 1000;
    try {
      if (end < video.duration * 0.95 && video.duration - end > 2 && controls.maySkip(start, end) && local() &&
          editor?.current() && !video.seeking && !video.paused && video.currentTime >= start && video.currentTime < end) {
        for (let i = 0; i < video.seekable.length; i++) {
          if (video.seekable.start(i) <= video.currentTime && video.seekable.end(i) >= end) {
            controls.beforeSkip?.();
            video.currentTime = end;
            if (video.seeking || Math.abs(video.currentTime - end) <= 0.25) return;
            break;
          }
        }
      }
    } catch { /* A rejected seek must not become a retry loop. */ }
    announce("Personal scene · Skip unavailable here.");
  }
  function suspend() {
    leave();
    mask.update([]);
    plan = undefined;
    duration = 0;
    editor?.hide();
  }
  function sync(event: string) {
    if (disposed || retired) return;
    if (event === "encrypted") { editor?.dispose(); return; }
    if (["emptied", "loadstart", "error", "ended"].includes(event)) return suspend();
    const ms = Math.floor(video.duration * 1000);
    // Do not read storage on ordinary position updates for an unconfigured file.
    if (event === "timeupdate" && duration === ms && !plan?.ranges.length && !plan?.words.length) return;
    if (!local() || !Number.isSafeInteger(ms) || ms <= 0) {
      if (duration) suspend();
      return;
    }
    if (duration !== ms) {
      if (duration) suspend();
      if (video.readyState < 2) return;
      if (!editor?.load(ms)) { editor?.dispose(); return; }
    }
    if (!plan) return;
    if (!editor?.current()) return suspend();
    if (event === "seeking" || video.seeking) {
      seeking = true;
      release();
      announce("");
      return;
    }
    if (event === "seeked" || seeking) {
      entered = undefined;
      seeking = false;
      event = "seeked";
    }
    act(event);
  }
  const listen = (event: Event) => sync(event.type);
  const events = ["loadeddata", "playing", "play", "timeupdate", "seeking", "seeked", "volumechange", "durationchange",
    "emptied", "loadstart", "ended", "error", "encrypted", "enterpictureinpicture", "leavepictureinpicture",
    "webkitbeginfullscreen", "webkitendfullscreen"];
  const tracks = ["addtrack", "change", "removetrack"];
  for (const event of events) video.addEventListener(event, listen);
  for (const event of tracks) video.textTracks?.addEventListener?.(event, mask.refresh);
  document.addEventListener("visibilitychange", listen);
  return {
    refresh: () => sync("menu"),
    mayPreview(start: number, end: number) {
      return duration > 0 && duration === Math.floor(video.duration * 1000) && editor.current() &&
        !plan?.ranges.some(row => start * 1000 < row.endMs && end * 1000 > row.startMs);
    },
    manualMute() {
      // Two quick taps may queue both volume changes before either event is delivered.
      if (temporaryMute.delete(video)) announce("");
    },
    dispose() {
      disposed = true;
      editor.dispose();
      message.remove();
      output.dispose();
      for (const event of events) video.removeEventListener(event, listen);
      for (const event of tracks) video.textTracks?.removeEventListener?.(event, mask.refresh);
      document.removeEventListener("visibilitychange", listen);
    },
  };
}
