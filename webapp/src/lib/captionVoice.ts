import { escapeHtml } from "./dom";
import { observeOutput } from "./playerReceiver";
import { plainCueText } from "./subtitleCues";
import type { OwnSubtitleFile } from "./subtitleFile";
import { languageRank, trackLanguage } from "./subtitleLanguageFilter";

type Selection = { file: OwnSubtitleFile; track: TextTrack };
const music = /[♩♪♫♬🎵🎶]|\b(?:lyrics?|karaoke|singing|sings|song|music)\b/i;
const action = "player-caption-voice";
const remote = /https?:|(?:^|[^a-z])(?:online|network|cloud|remote)(?:[^a-z]|$)/i;

function installed(synth: SpeechSynthesis, selection: Selection) {
  const language = trackLanguage(selection.file.lang || selection.track.language);
  const voices = synth.getVoices();
  const counts = new Map<string, number>();
  for (const v of voices) counts.set(v.voiceURI, (counts.get(v.voiceURI) ?? 0) + 1);
  return voices.filter(v => v.localService === true && !!v.voiceURI?.trim() && !!v.name?.trim() &&
    v.name.length <= 128 && !remote.test(v.name) && !remote.test(v.voiceURI) &&
    !!trackLanguage(v.lang) && trackLanguage(v.lang) !== "und" &&
    (!language || language === "und" || languageRank(trackLanguage(v.lang), language) >= 0) &&
    counts.get(v.voiceURI) === 1)
    .sort((a, b) => a.lang.localeCompare(b.lang) || a.name.localeCompare(b.name));
}

function service() {
  try {
    const synth = window.speechSynthesis;
    if (typeof window.SpeechSynthesisUtterance === "function" && typeof synth?.speak === "function" &&
      typeof synth.cancel === "function" && typeof synth.getVoices === "function") return synth;
  } catch { /* Unavailable on some TV browsers. */ }
}

/** The precise local track supplies the clock (including timing corrections). Only
 * text from the viewer's original file is eligible. Never enqueue behind other speech. */
export function mountCaptionVoice(video: HTMLVideoElement, menu: HTMLElement,
  source: () => Selection | undefined, mask: (text: string) => string, redraw: () => void,
  notice: (text: string) => void) {
  const engine = service();
  if (!engine) return;
  const synth: SpeechSynthesis = engine;
  const output = observeOutput(video, refresh);
  let owner: (Selection & { src: string }) | undefined;
  let chosen: SpeechSynthesisVoice | undefined;
  let choices: SpeechSynthesisVoice[] = [];
  let lines = new Set<string>();
  let seen = new WeakSet<TextTrackCue>();
  let lastCue: TextTrackCue | undefined;
  let active: { cue: TextTrackCue; utterance: SpeechSynthesisUtterance } | undefined;
  let disposed = false, waiting = false, timer = 0;

  function selection() {
    try {
      const selected = source();
      if (disposed || !selected || !output.local() || document.hidden || document.pictureInPictureElement === video ||
        !video.src || video.src !== video.currentSrc || !(Number.isFinite(video.duration) && video.duration > 0) ||
        (video as HTMLVideoElement & { webkitCurrentPlaybackTargetIsWireless?: boolean }).webkitCurrentPlaybackTargetIsWireless ||
        music.test(selected.file.label) || selected.track.mode !== "showing" ||
        !selected.track.cues?.length || !selected.track.activeCues ||
        owner && (owner.track !== selected.track || owner.file !== selected.file || owner.src !== video.src)) return;
      return selected;
    } catch { return; }
  }
  function voices(current: Selection) {
    try { return installed(synth, current); } catch { return []; }
  }
  function match(current: Selection, voice: SpeechSynthesisVoice) {
    return voices(current).find(v => v.voiceURI === voice.voiceURI && v.lang === voice.lang && v.name === voice.name);
  }
  function cancel() {
    window.clearTimeout(timer);
    if (!active) return;
    active = undefined;
    try { synth.cancel(); } catch { /* The browser withdrew the service. */ }
  }
  function clear() {
    cancel();
    owner?.track.removeEventListener?.("cuechange", refresh);
    owner = chosen = undefined;
    choices = [];
    lines.clear();
    lastCue = undefined;
    seen = new WeakSet();
  }
  function stop() {
    if (!owner) return;
    clear();
    redraw();
  }
  function unavailable() {
    stop();
    notice("This voice is unavailable. Subtitles will continue on screen.");
  }
  function refresh() {
    if (!owner) return;
    const current = selection();
    if (!current) return stop();
    if (!chosen) return;
    if (waiting || video.paused || video.seeking || video.muted || !(video.volume > 0) ||
        video.readyState < 3 || !(video.playbackRate > 0 && video.playbackRate <= 4)) return cancel();
    try {
      const cues = current.track.activeCues;
      const cue = cues?.length === 1 ? cues[0] as VTTCue : undefined;
      if (!cue || !(cue.startTime <= video.currentTime && video.currentTime < cue.endTime) ||
          !Number.isFinite(cue.endTime) || typeof cue.text !== "string" || cue.text.length > 1024) return cancel();
      lastCue = cue;
      if (cue === active?.cue) return;
      cancel();
      if (seen.has(cue)) return;
      seen.add(cue);
      const text = plainCueText(cue.text.split("\n"));
      if (!lines.has(text) || mask(text) !== text || music.test(text) || !/[\p{L}\p{N}]/u.test(text) ||
          text.length > 512 || synth.speaking || synth.pending || synth.paused) return;
      const voice = match(current, chosen);
      if (!voice) return unavailable();
      const line = new window.SpeechSynthesisUtterance(text);
      line.voice = voice;
      if (line.voice?.localService !== true || line.voice.voiceURI !== voice.voiceURI) return unavailable();
      line.lang = voice.lang;
      line.volume = video.volume;
      line.rate = video.playbackRate;
      line.onend = () => { if (active?.utterance === line) active = undefined; };
      line.onerror = () => { if (active?.utterance === line) unavailable(); };
      active = { cue, utterance: line };
      // A delayed cuechange must never allow speech beyond the visible interval.
      timer = window.setTimeout(() => {
        if (active?.utterance === line) cancel();
      }, Math.ceil((cue.endTime - video.currentTime) * 1000 / video.playbackRate));
      synth.speak(line);
    } catch { unavailable(); }
  }
  const media = (event: Event) => {
    if (event.type === "playing") waiting = false;
    if (event.type === "waiting") waiting = true;
    if (event.type === "seeking") seen = new WeakSet(lastCue ? [lastCue] : []);
    if (["pause", "waiting", "seeking", "ratechange", "volumechange", "vortx:scene-mask"].includes(event.type)) cancel();
    else refresh();
  };
  const changed = () => {
    const current = selection();
    if (owner && (!current || (chosen && !match(current, chosen)))) return stop();
    redraw();
  };
  const events = ["timeupdate", "seeked", "playing", "pause", "waiting", "seeking", "ratechange",
    "volumechange", "vortx:scene-mask", "webkitcurrentplaybacktargetiswirelesschanged"];
  const end = ["loadstart", "emptied", "ended", "error", "encrypted", "waitingforkey", "webkitneedkey", "enterpictureinpicture"];
  for (const name of events) video.addEventListener(name, media);
  for (const name of end) video.addEventListener(name, stop);
  document.addEventListener("visibilitychange", refresh);
  window.addEventListener("pagehide", stop);
  window.addEventListener("vortx:profile-changed", stop);
  synth.addEventListener?.("voiceschanged", changed);

  function button(value: string, title: string, detail: string) {
    return '<button class="pl-menu-item pl-menu-two" type="button" role="menuitem" data-action="' + action +
      '" data-value="' + value + '">' + escapeHtml(title) + '<span class="pl-menu-detail">' +
      escapeHtml(detail) + '</span></button>';
  }
  function focus(value: string) {
    menu.querySelector<HTMLElement>('[data-action="' + action + '"][data-value="' + value + '"]')?.focus();
  }
  return {
    refresh,
    markup() {
      const current = selection();
      if (!current) { if (owner) clear(); return ""; }
      if (chosen) return button("off", "Stop reading aloud", chosen.name + " · " + chosen.lang);
      choices = voices(current);
      if (!choices.length) return "";
      if (!owner) return button("open", "Read subtitles aloud", "Off · On this device for this playback");
      return button("back", "Cancel", "Choose a voice for the subtitle language") +
        choices.map((voice, index) => button(String(index), voice.name, voice.lang)).join("");
    },
    click(value: string) {
      const current = selection();
      if (!current || value === "off" || value === "back") { stop(); focus("open"); return; }
      if (value === "open" && !owner) {
        owner = { ...current, src: video.src };
        redraw();
        focus("0");
        return;
      }
      const voice = choices[Number(value)];
      if (!owner || chosen || !voice || !match(current, voice)) return unavailable();
      chosen = voice;
      lines = new Set(current.file.cues.map(cue => cue.text));
      owner.track.addEventListener?.("cuechange", refresh);
      refresh();
      redraw();
      focus("off");
    },
    close() { if (!chosen) clear(); },
    back() {
      if (!owner || chosen) return false;
      stop(); focus("open"); return true;
    },
    dispose() {
      disposed = true;
      clear();
      output.dispose();
      for (const name of events) video.removeEventListener(name, media);
      for (const name of end) video.removeEventListener(name, stop);
      document.removeEventListener("visibilitychange", refresh);
      window.removeEventListener("pagehide", stop);
      window.removeEventListener("vortx:profile-changed", stop);
      synth.removeEventListener?.("voiceschanged", changed);
    },
  };
}
