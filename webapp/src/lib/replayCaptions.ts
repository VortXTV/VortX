/** Temporary display never goes through the viewer's selection or subtitle timing machine.
 *  Own only the mode we changed. A real selection, even Off or the very same track, wins. */
export function replayCaptions(video: HTMLVideoElement, candidate: (preferLast?: boolean) => TextTrack | undefined, current: (track: TextTrack) => boolean) {
  let borrowed: { track: TextTrack; mode: TextTrackMode } | undefined;
  let until: number | undefined;
  let manual: { track: TextTrack; until: number } | undefined;
  let revision = 0;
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
    revision++;
    onMute = false;
    manual = undefined;
    until = undefined;
    release();
  };
  const interrupted = () => borrowed && (borrowed.track.mode !== "showing" || !tracks().includes(borrowed.track) ||
    showing() || !current(borrowed.track));
  const sync = (settled = true) => {
    if (interrupted()) { cancel(); return false; }
    if (settled && until !== undefined && video.currentTime >= until) until = undefined;
    if (manual && ((settled && video.currentTime >= manual.until) || (!borrowed && showing()))) manual = undefined;
    if (!manual && until === undefined && !(onMute && muted())) { release(); return true; }
    if (borrowed || showing()) return true;
    try {
      const track = manual?.track ?? candidate();
      if (manual && !current(manual.track)) { cancel(); return false; }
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
    active: () => onMute || !!manual || until !== undefined,
    canBorrow: () => !!candidate(true),
    // Capture a specific track at the gesture. A later choice, including Off, retires the receipt.
    prepare() {
      if (showing() || interrupted()) return;
      const track = candidate(true);
      const token = revision;
      if (!track || (borrowed && borrowed.track !== track)) return;
      return (position: number) => {
        if (revision !== token || showing() || interrupted() || candidate(true) !== track ||
            (borrowed && borrowed.track !== track)) return false;
        manual = { track, until: Math.max(position, manual?.until ?? 0) };
        return sync(false);
      };
    },
    stopManual() { manual = undefined; sync(); },
    borrowedTrack: () => borrowed?.track,
    automatic: () => onMute,
    rewind(position: number) {
      if (!showing()) until = Math.max(position, until ?? 0);
      return sync(false);
    },
    stopRewind() { manual = undefined; until = undefined; sync(); },
    toggle() { onMute = !onMute; return sync(false); },
    // Policy must see the original state, or it could adopt our temporary track as a browser default.
    beforePolicy() { if (interrupted()) cancel(); else release(); },
    sync, cancel,
  };
}
