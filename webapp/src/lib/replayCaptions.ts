/** Temporary display never goes through the viewer's selection or subtitle timing machine.
 *  Own only the mode we changed. A real selection, even Off or the very same track, wins. */
export function replayCaptions(video: HTMLVideoElement, candidate: () => TextTrack | undefined, current: (track: TextTrack) => boolean) {
  let borrowed: { track: TextTrack; mode: TextTrackMode } | undefined;
  let until: number | undefined;
  let onMute = false;
  const muted = () => video.muted || video.volume === 0;
  const tracks = () => Array.from(video.textTracks).filter(t => ["subtitles", "captions", "forced"].includes(t.kind));
  const showing = () => tracks().some(t => t.mode === "showing" && t !== borrowed?.track);
  const release = () => {
    const old = borrowed;
    borrowed = undefined;
    try {
      if (old && old.track.mode === "showing" && tracks().includes(old.track)) old.track.mode = old.mode;
    } catch { /* The track has been withdrawn. */ }
  };
  const cancel = () => {
    onMute = false;
    until = undefined;
    release();
  };
  const interrupted = () => borrowed && (borrowed.track.mode !== "showing" || !tracks().includes(borrowed.track) ||
    showing() || !current(borrowed.track));
  const sync = (settled = true) => {
    if (interrupted()) { cancel(); return false; }
    if (settled && until !== undefined && video.currentTime >= until) until = undefined;
    if (until === undefined && !(onMute && muted())) { release(); return true; }
    if (borrowed || showing()) return true;
    try {
      const track = candidate();
      if (track && tracks().includes(track)) {
        borrowed = { track, mode: track.mode };
        track.mode = "showing";
        if (track.mode === "showing") return true;
      }
    } catch { /* Some embedded tracks reject the change. */ }
    cancel();
    return false;
  };
  return {
    available: () => !!borrowed || showing() || !!candidate(),
    active: () => onMute || until !== undefined,
    borrowedTrack: () => borrowed?.track,
    automatic: () => onMute,
    rewind(position: number) {
      if (!showing()) until = Math.max(position, until ?? 0);
      return sync(false);
    },
    stopRewind() { until = undefined; sync(); },
    toggle() { onMute = !onMute; return sync(false); },
    // Policy must see the original state, or it could adopt our temporary track as a browser default.
    beforePolicy() { if (interrupted()) cancel(); else release(); },
    sync, cancel,
  };
}
