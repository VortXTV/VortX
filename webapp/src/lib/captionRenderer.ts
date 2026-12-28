import { observeOutput } from "./playerReceiver";
import { paint, portraitBox, type CaptionLook, type captionEditor } from "./captionStyle";
import { onSessionAuthority } from "./vault";
import { onProfilesChange } from "./profiles";

type Placement = Pick<VTTCue, "line" | "snapToLines" | "lineAlign">;

function horizontal(cue: TextTrackCue): cue is VTTCue {
  return typeof (cue as VTTCue).text === "string" && "snapToLines" in cue && "line" in cue && !(cue as VTTCue).vertical && !(cue as VTTCue).region;
}

function automaticLine(cue: TextTrackCue | Placement): boolean {
  return "line" in cue && cue.line === "auto" && cue.snapToLines && (cue.lineAlign ?? "start") === "start";
}

// Percentage lines are measured in the visible video. Leave room for two lines and both bars,
// including when the picture is letterboxed. The browser lays out and wraps the actual text.
function lineFor(video: HTMLVideoElement, stage: HTMLElement, style: CaptionLook): number {
  const box = video.clientHeight || video.videoHeight || 720;
  const picture = video.videoWidth && video.videoHeight && video.clientWidth && video.style.objectFit !== "fill" &&
    video.style.objectFit !== "cover" ? Math.min(box, video.clientWidth * video.videoHeight / video.videoWidth) : box;
  const inset = (box - picture) / 2;
  const safe = (selector: string, fallback: number) =>
    Math.max(5, 100 * ((stage.querySelector<HTMLElement>(selector)?.offsetHeight || fallback) + 8 - inset) / picture);
  const top = Math.min(36, Math.ceil(safe(".pl-top", 70)));
  const bottom = Math.max(top, Math.floor(100 - safe(".pl-bottom", 110) - 14 * style.subtitleScale));
  return style.position === "top" ? top : style.position === "raised" ? Math.max(top, bottom - 17) : bottom;
}

/** Explicit positioning can move horizontal text. Automatic positioning only borrows a
 *  default cue while the controls are visible. Preserve authored placement and timing. */
export function mountCaptions(video: HTMLVideoElement, stage: HTMLElement, editor: ReturnType<typeof captionEditor>,
  capabilityChanged: () => void) {
  let borrowed: { cue: VTTCue; old: Placement } | null = null;
  let disposed = false, updating = false, style = editor.look(), status = "";
  let available = editor.current(), portrait = portraitBox(video);
  editor.orient(portrait);
  function look() {
    const full = editor.look();
    return portrait ? { ...full, position: full.portrait } : full;
  }
  let track: TextTrack | undefined;
  const output = observeOutput(video, refresh);
  const external = () => !output.local() || document.pictureInPictureElement === video ||
    (video as HTMLVideoElement & { webkitDisplayingFullscreen?: boolean }).webkitDisplayingFullscreen;
  function restore() {
    if (!borrowed) return;
    const { cue, old } = borrowed;
    borrowed = null;
    // Negative line numbers require snap-to-lines. Roll back every writable field even if another
    // is read-only or the browser has already detached this cue.
    for (const key of ["snapToLines", "line", "lineAlign"] as const) {
      try {
        if (cue[key] !== old[key]) Reflect.set(cue, key, old[key]);
      } catch { /* A retired cue may reject the write. */ }
    }
  }
  function position() {
    if (disposed || updating) return;
    updating = true;
    let note = "";
    try {
      const active = track?.activeCues;
      const candidate = active?.[0] ?? track?.cues?.[0];
      if (!track || external()) note = "Preview only. Position is unavailable without a local text track.";
      else if (active && active.length > 1) note = "Position is unavailable for simultaneous cues. Their original layout is kept.";
      else if (!candidate || !horizontal(candidate)) note = "Position is available only for horizontal text cues.";
      const visible = !note && available ? active?.[0] : null;
      const original = borrowed && borrowed.cue === visible ? borrowed.old : visible;
      const lift = style.position === "auto" && (track?.kind === "captions" || track?.kind === "subtitles") &&
        visible && horizontal(visible) && typeof visible.text === "string" &&
        original && automaticLine(original) && (visible.position ?? "auto") === "auto" &&
        (visible.positionAlign ?? "auto") === "auto" && (visible.align ?? "center") === "center" &&
        (visible.size ?? 100) === 100 && !stage.classList.contains("pl-hidden");
      const cue = style.position !== "auto" || lift ? visible : null;
      if (borrowed && borrowed.cue !== cue) restore();
      if (cue && horizontal(cue)) {
        const line = lineFor(video, stage, style);
        borrowed ??= { cue, old: { line: cue.line, snapToLines: cue.snapToLines, lineAlign: cue.lineAlign } };
        if (cue.snapToLines) cue.snapToLines = false;
        if (cue.lineAlign && cue.lineAlign !== "start") cue.lineAlign = "start";
        if (cue.line !== line) cue.line = line;
        if (cue.line !== line || cue.snapToLines) throw Error();
      }
    } catch {
      // A refused automatic adjustment leaves the browser in charge. An explicit
      // position request also needs to explain the limitation in the menu.
      if (style.position !== "auto") note = "Position is unavailable for this track.";
      restore();
    } finally { updating = false; }
    if (status !== note) { status = note; capabilityChanged(); }
  }
  function positionIfCurrent() {
    if (disposed || updating) return;
    if (available && !editor.current()) refresh();
    else position();
  }
  function refresh() {
    if (disposed) return;
    const wasAvailable = available;
    available = editor.current();
    const rotated = portrait !== portraitBox(video);
    if (rotated) { portrait = !portrait; editor.orient(portrait); }
    style = look();
    for (const [key, value] of Object.entries(paint(style))) video.style?.setProperty?.(key, value);
    const showing = Array.from(video.textTracks).filter(t => t.mode === "showing" && ["subtitles", "captions", "forced"].includes(t.kind));
    const selected = showing.length === 1 ? showing[0] : undefined;
    if (track !== selected) {
      track?.removeEventListener?.("cuechange", positionIfCurrent);
      track = selected;
      track?.addEventListener?.("cuechange", positionIfCurrent);
    }
    position();
    if (available !== wasAvailable || rotated) capabilityChanged();
  }
  const listeners: [EventTarget, string][] = [
    // A malformed account update blocks the roster and announces only the add-on change.
    [window, "vortx:profile-changed"], [window, "vortx:addons-changed"], [window, "resize"],
    [video.textTracks, "change"], [video.textTracks, "addtrack"], [video.textTracks, "removetrack"],
    [video, "loadedmetadata"], [video, "resize"], [video, "enterpictureinpicture"], [video, "leavepictureinpicture"],
    [video, "webkitbeginfullscreen"], [video, "webkitendfullscreen"],
  ];
  for (const [target, event] of listeners) target.addEventListener?.(event, refresh);
  const size = typeof ResizeObserver === "function" ? new ResizeObserver(refresh) : null;
  size?.observe(video);
  const offProfile = onProfilesChange(refresh), offAccount = onSessionAuthority(refresh);
  refresh();
  return {
    refresh, look, controlsChanged: positionIfCurrent, status: () => status,
    dispose() {
      disposed = true;
      size?.disconnect();
      offProfile();
      offAccount();
      output.dispose();
      track?.removeEventListener?.("cuechange", positionIfCurrent);
      for (const [target, event] of listeners) target.removeEventListener?.(event, refresh);
      restore();
    },
  };
}
