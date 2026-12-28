import type Hls from "hls.js";
import { transferSpeed } from "./playbackMeters";
import type { LiveGuideProgramme } from "./liveGuide";
import { LiveReader, LiveRing, parseLive, recordingAddress, recordingLoader, replayPlaylist, type RecordingWindow } from "./liveRecording";
import { recordingId, type recordingOwner, RecordingStore, type Capture } from "./liveRecordingStore";
import { dueNow, matches, stationId, type RecordingRule } from "./liveRecordingRules";
import { onSessionAuthority } from "./vault";

export type RecordingStation = {
  station: string;
  owner: NonNullable<ReturnType<typeof recordingOwner>>;
  current(): boolean;
  permits?: RecordingWindow;
  programmes(approvedAt?: number): LiveGuideProgramme[];
};
export type RecordingSource = RecordingStation & { url: string; signal: AbortSignal; clear(): boolean };
type Saving = { capture: Capture; count: number; rule?: RecordingRule };
const button = (value: string, text: string) =>
  '<button type="button" class="pl-menu-item" role="menuitem" data-action="player-recording" data-value="' + value + '">' + text + '</button>';

/** One mounted player, one writer. The network reader replaces ordinary HLS
 * loading only after consent. The same player then reads just the rolling window. */
export function mountLiveRecorder(video: HTMLVideoElement, engine: Hls, source: RecordingSource,
  changed: (badge: string, message?: string) => void, showRate?: (label: string) => void) {
  const { url, station } = source;
  const owner = source.owner;
  const config = engine.config;
  const normal = config.loader, backBuffer = config.backBufferLength;
  const tv = document.documentElement.classList?.contains?.("tv");
  const cap = tv || ((navigator as Navigator & { deviceMemory?: number }).deviceMemory ?? 8) <= 4 ? 64 : 512;
  let disposed = false, denied = false, asking = false, restore = false;
  let session: ReturnType<typeof begin> | undefined;
  function begin() {
    return { gate: new AbortController(), approvedAt: Date.now(), ring: new LiveRing(1800, cap * 1024 * 1024),
      timer: 0, check: 0, lease: 0, starting: true, loadLabel: "", store: undefined as RecordingStore | undefined,
      saving: undefined as Saving | undefined, completed: new Set<string>(), conflict: false,
      loader: undefined as typeof config.loader | undefined, picture: video.src, previous: "", attachingUntil: 0, target: 0 };
  }

  function admitted() {
    try {
      return !disposed && !denied && !document.hidden && !source.signal.aborted && owner.current() && stationId(station) &&
        source.current() && source.url === url && source.station === station && video.isConnected &&
        engine.media === video && engine.url === url && !video.error && !video.ended && !video.mediaKeys && !video.srcObject &&
        !document.pictureInPictureElement && (!video.remote || video.remote.state === "disconnected") &&
        !(video as HTMLVideoElement & { webkitCurrentPlaybackTargetIsWireless?: boolean }).webkitCurrentPlaybackTargetIsWireless &&
        !config.emeEnabled && !config.fLoader && !config.pLoader;
    } catch { return false; }
  }

  function permitted(part: { start?: number; duration: number }): boolean {
    return !source.permits || source.permits(part.start, part.start === undefined ? undefined : part.start + part.duration * 1000);
  }

  function eligible() {
    try {
      const level = engine.latestLevelDetails;
      return admitted() && recordingAddress(url) && config.loader === normal && source.clear() && engine.levels.length === 1 &&
        !!level?.live && level.url === url && !level.playlistParsingError && !level.encryptedFragments?.length &&
        level.fragments.length > 0 && level.fragments.every(f => !f.encrypted && !f.levelkeys && !f.initSegment && !f.gap) &&
        permitted(parseLive(level.m3u8, url).segments.slice(-1)[0]) &&
        video.readyState >= 2 && video.videoWidth > 0 && video.videoHeight > 0 && !video.seeking;
    } catch { return false; }
  }

  function current(run: ReturnType<typeof begin>) {
    return session === run && !run.gate.signal.aborted && admitted() && config.loader === (run.loader ?? normal) &&
      (!source.permits || source.permits() || run.ring.parts.every(permitted)) &&
      run.picture === video.src && (!video.currentSrc || video.currentSrc === video.src ||
        (video.currentSrc === run.previous && performance.now() < run.attachingUntil));
  }

  function report(message?: string) {
    if (!disposed) changed(!session ? "" : session.starting ? "Starting…" : session.saving ? "● Recording" : "Time shift", message);
  }

  function resumeLive() {
    if (!restore || !admitted()) return;
    restore = false;
    config.loader = normal;
    config.backBufferLength = backBuffer;
    try { engine.loadSource(url); } catch { report("Reopen the channel to resume live playback."); }
  }

  function stop(message?: string, resume = true) {
    asking = false;
    const run = session;
    if (!run) return;
    session = undefined;
    run.gate.abort();
    window.clearTimeout(run.timer);
    clearInterval(run.check);
    clearInterval(run.lease);
    run.store?.close();
    run.ring.clear();
    if (restore && (!run.loader || config.loader === run.loader)) {
      engine.stopLoad();
      // Keep the local loader closed over this retired session until a new
      // manifest replaces it. No delayed retry can send a synthetic segment URL.
      if (resume && !document.hidden) resumeLive();
      if (restore) video.pause();
    }
    report(message);
  }

  async function start() {
    if (!owner || !asking || session || !eligible()) return;
    asking = false;
    const run = session = begin();
    const live = () => current(run);
    const fail = (message: string) => { if (run === session) stop(message); };
    report();
    run.check = window.setInterval(() => { if (!live()) fail("Time shift stopped."); }, 1000);
    try {
      const store = await RecordingStore.open(owner, live);
      if (!live()) return store.close();
      run.store = store;
      if (!await store.claim()) return fail("Another tab is using the recording slot.");
      let shelf = await store.list();
      if (!live() || !eligible()) return fail("The source changed. Reopen the channel.");
      for (const file of shelf.files) if (file.event) run.completed.add(file.event);
      run.lease = window.setInterval(() => {
        void store.claim().then(ok => { if (!ok) fail("Another tab is using the recording slot."); },
          () => fail("Recording storage became unavailable."));
      }, 5000);
      const reader = new LiveReader(url, run.gate.signal, live, source.permits);
      engine.stopLoad();
      restore = true;
      const poll = async () => {
        try {
          const target = await reader.poll(async (part, duration, loadMs) => {
            if (!live()) throw new Error("Playback changed");
            run.ring.push(part);
            const rate = transferSpeed(part.data.length, loadMs);
            run.loadLabel = rate ? "Last segment · " + rate : "";
            showRate?.(run.loadLabel);
            if (shelf.rules.length) shelf = await store.list();
            if (!live() || !permitted(part)) throw new Error("Playback changed");
            const list = source.programmes(run.approvedAt), now = Date.now();
            const prior = run.saving;
            if (prior?.rule && (!shelf.rules.some(rule => JSON.stringify(rule) === JSON.stringify(prior.rule)) ||
                !list.some(row => row.occurrence?.event === prior.capture.event && matches(prior.rule!, row, now)))) {
              run.saving = undefined;
              report("Scheduled recording finished.");
            }
            const due = shelf.rules.length ? dueNow(shelf.rules, list, now, run.completed) : undefined;
            if (due && !run.saving) {
              const event = due.show.occurrence!.event;
              run.completed.add(event);
              run.saving = { capture: { id: recordingId(), station, event, start: now, target: duration }, count: 0, rule: due.rule };
              report("Scheduled recording started.");
            }
            if (!run.conflict && (due?.conflict || (due && run.saving?.capture.event !== due.show.occurrence?.event))) {
              run.conflict = true;
              report("Recording conflict. The current recording continues.");
            }
            const save = run.saving;
            if (save) {
              try {
                await store.append(save.capture, part, save.count, save.rule);
                save.count++;
              } catch { return fail("Recording stopped. Check free space and the 2 GiB limit."); }
            }
          });
          if (!live()) return fail("Playback changed.");
          if (run.starting) {
            run.loader = recordingLoader(url, () => replayPlaylist(run.ring.parts, target, true),
              async seq => run.ring.read(seq), live);
            config.loader = run.loader;
            config.backBufferLength = 30;
            // currentSrc can still identify the previous attachment for one load task.
            // Only that exact element URL may overlap the loader handoff.
            run.previous = video.src;
            run.attachingUntil = performance.now() + 2000;
            run.target = target;
            engine.loadSource(url);
            run.picture = video.src;
            run.starting = false;
            report("Time shift on. Use Pause or rewind in the player.");
          }
          if (live()) run.timer = window.setTimeout(() => void poll(), target * 500);
          else fail("Playback changed.");
        } catch { fail("Time shift stopped. Missing, protected or unsupported live media."); }
      };
      await poll();
    } catch { fail("Time shift could not start. Check recording storage."); }
  }

  function menu(): string {
    const run = session;
    if (!admitted() || (!run && !eligible())) return "";
    if (!run) {
      return asking ?
        '<div class="pl-menu-h">Record on this device?</div><p class="pl-menu-detail">Only if you have permission. ' +
        'This also runs matching schedules for this channel while you watch. Leaving the player or app stops capture. ' +
        'Saved for 7 days, up to 2 GiB.</p>' +
        button("cancel", "Cancel") + button("approve", "I have permission · Enable time shift") :
        button("enable", "Time shift & recording…");
    }
    if (run.starting) return button("stop", "Cancel time shift");
    const span = run.ring.seconds < 60 ? Math.round(run.ring.seconds) + " sec" : Math.floor(run.ring.seconds / 60) + " min";
    return '<div class="pl-menu-h">Time shift · ' + span + ' buffered</div>' +
      '<div class="pl-menu-detail pl-segment-rate" aria-live="off">' + run.loadLabel + '</div>' +
      button("pause", video.paused ? "Resume" : "Pause live TV") + button("back", "Rewind 30 seconds") +
      button("forward", "Forward 30 seconds") + button("edge", "Return to live") +
      (run.saving ? button("save", "Stop recording") : button("record", "Record from now")) +
      button("stop", "End time shift and recording");
  }

  async function act(value: string) {
    const run = session;
    if (!admitted()) return stop();
    if (!run) {
      if (value === "approve") return start();
      asking = value === "enable" && eligible();
      return report();
    }
    if (value === "stop") return stop("Time shift off.");
    if (run.starting || !current(run)) return;
    if (value === "record" && !run.saving) {
      const target = run.target;
      run.saving = { capture: { id: recordingId(), station, start: Date.now(), target }, count: 0 };
      return report("Recording starts with the next segment.");
    }
    if (value === "save" && run.saving) {
      const saved = run.saving.count;
      run.saving = undefined;
      return report(saved ? "Saved to Recordings in Live." : "Stopped before a segment was saved.");
    }
    try {
      if (value === "pause") {
        if (video.paused) await video.play(); else video.pause();
      } else if (["back", "forward", "edge"].includes(value)) {
        const details = engine.latestLevelDetails, range = video.seekable;
        if (!details?.live || range.length !== 1 || video.seeking) return report("The live window is changing.");
        const first = Math.max(range.start(0), details.fragments[0]?.start);
        const edge = Math.min(range.end(0) - 0.1, engine.liveSyncPosition ?? details.edge - 1);
        if (!Number.isFinite(first) || !Number.isFinite(edge) || edge < first) return report("Waiting for more video.");
        video.currentTime = value === "edge" ? edge : Math.min(edge, Math.max(first, video.currentTime + (value === "back" ? -30 : 30)));
        if (value === "edge" && video.paused) await video.play();
      }
      if (current(run)) report();
    } catch { if (current(run)) report("This playback position is unavailable."); }
  }

  const check = () => { if (session && !current(session)) stop("Time shift stopped.", false); };
  const retire = () => { denied = true; stop(undefined, false); };
  const visibility = () => {
    if (document.hidden) stop(undefined, false);
    else resumeLive();
  };
  const off = onSessionAuthority(retire);
  const changes = ["storage", "vortx:addons-changed", "vortx:profile-changed"];
  const terminal = ["encrypted", "error", "ended", "enterpictureinpicture"];
  for (const name of changes) window.addEventListener(name, check);
  for (const name of terminal) video.addEventListener(name, retire);
  source.signal.addEventListener("abort", retire);
  window.addEventListener("pagehide", retire);
  window.addEventListener("hashchange", retire);
  document.addEventListener("visibilitychange", visibility);
  return { menu, act, dismiss() { asking = false; }, dispose() {
    disposed = true;
    stop(undefined, false);
    off();
    for (const name of changes) window.removeEventListener(name, check);
    for (const name of terminal) video.removeEventListener(name, retire);
    source.signal.removeEventListener("abort", retire);
    window.removeEventListener("pagehide", retire);
    window.removeEventListener("hashchange", retire);
    document.removeEventListener("visibilitychange", visibility);
  } };
}
