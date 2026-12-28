import { escapeHtml } from "./dom";
import { observeOutput } from "./playerReceiver";
import { onProfilesChange } from "./profiles";
import { entry, pronunciationList, readWords, secondTimeline, type Dictionary, type Word } from "./readingDictionary";
import { baseLanguage } from "./subtitleLanguageFilter";
import { decodeSubtitleBytes, parseSubtitle, plainCueText } from "./subtitleCues";
import { HAND_MAX_ABS_S, VIEWER_FILE_MAX_BYTES } from "./subtitleTimingContract";
import { onSessionAuthority } from "./vault";
import { viewerLocal, viewerStorageChanged } from "./viewerLocal";

const MAX_WORDS = 100;
const MAX_LIST_BYTES = 1_048_576;
const MAX_LINE = 512;
type View = "options" | "review" | "glossary";
type Pick = "dictionary" | "second";
type ReadingOptions = {
  privatePlayback?: boolean;
  current(): boolean;
  mask?(text: string): string;
  look(): { subtitleScale: number; position: string };
  redraw(): void;
};

function glossary(key: string): Word[] | null {
  try {
    const raw = localStorage.getItem(key);
    if (raw === null) return [];
    if (raw.length > 65536) return null;
    const rows = JSON.parse(raw);
    if (!Array.isArray(rows) || rows.length > MAX_WORDS) return null;
    const words = new Map<string, Word>();
    for (const row of rows) {
      const item = entry(row?.word, row?.pinyin, row?.meaning);
      if (!item || Object.keys(row).length !== 3 || words.has(item.word)) return null;
      words.set(item.word, item);
    }
    return [...words.values()];
  } catch { return null; }
}

function wordLabel(item: Word) {
  const pinyin = item.pinyin ? `<span lang="zh-Latn-pinyin">${escapeHtml(item.pinyin)}</span>` : "Unknown or ambiguous";
  return `<span><span lang="zh">${escapeHtml(item.word)}</span> · ${pinyin}</span>`;
}
function button(value: string, label: string | Word, detail = "", checked?: boolean, disabled = false) {
  const role = checked === undefined ? 'role="menuitem"' : `role="menuitemcheckbox" aria-checked="${checked}"`;
  return `<button class="pl-menu-item pl-menu-two" type="button" data-action="player-reading"
    data-value="${value}" ${role}${disabled ? " disabled" : ""}>${typeof label === "string" ? escapeHtml(label) : wordLabel(label)}${detail ?
    `<span class="pl-menu-detail">${escapeHtml(detail)}</span>` : ""}</button>`;
}
const note = (text: string) => `<div class="pl-menu-empty">${escapeHtml(text)}</div>`;
const heading = (text: string) => `<div class="pl-menu-h">${escapeHtml(text)}</div>`;

/** A companion to the browser's existing cues. Never attach another selectable track,
 *  change playback, or edit the cue times, cue text or position of the original. */
export function mountReading(video: HTMLVideoElement, stage: HTMLElement, menu: HTMLElement, options: ReadingOptions) {
  const viewer = viewerLocal("caption-reading");
  if (!viewer) return;
  const local = !options.privatePlayback;
  const storageKey = viewer.key;
  const mask = (text: string) => options.mask?.(text) ?? text;
  const allowed = (item: Word) => [item.word, item.pinyin, item.meaning].every(value => !value || mask(value) === value);
  const output = observeOutput(video, refresh);
  const layer = document.createElement("div");
  layer.className = "pl-reading";
  layer.setAttribute("aria-live", "off");
  layer.hidden = true;
  const roman = layer.appendChild(document.createElement("div"));
  roman.setAttribute("lang", "zh-Latn-pinyin");
  const second = layer.appendChild(document.createElement("div"));
  second.setAttribute("dir", "auto");
  stage.appendChild(layer);

  let view: View | undefined, disposed = false, pinyin = false, protectedVideo = !!video.mediaKeys;
  let track: TextTrack | undefined, position = "auto";
  let dictionary: Dictionary | undefined, timeline: ReturnType<typeof secondTimeline> | undefined;
  let translation: ((ms: number) => { text: string; next?: number }) | undefined;
  let picker: HTMLInputElement | undefined, request = 0, busy = false;
  let timer = 0, delay = 0, message = "";
  let review: Word[] = [], saved: Word[] | null = null;
  const current = () => !disposed && viewer.current() && options.current();
  const visible = () => !document.hidden && !video.ended && !video.error && !video.seeking && !protectedVideo &&
    !video.mediaKeys && output.local() && document.pictureInPictureElement !== video &&
    !(video as HTMLVideoElement & { webkitDisplayingFullscreen?: boolean }).webkitDisplayingFullscreen;
  const selected = () => {
    const showing = Array.from(video.textTracks).filter(row => row.mode === "showing" &&
      ["subtitles", "captions", "forced"].includes(row.kind));
    return showing.length === 1 ? showing[0] : undefined;
  };
  const chinese = (row: TextTrack) => ["zh", "cmn", "yue", "chs", "cht", "zhs", "zht", "mandarin", "中文", "und", "unknown", ""].includes(baseLanguage(row.language));
  function primary() {
    if (!visible() || !track || !chinese(track)) return "";
    try {
      const active = track.activeCues;
      if (!active?.length || active.length > 4) return "";
      const lines: string[] = [];
      for (const cue of Array.from(active)) {
        const text = (cue as VTTCue).text;
        if (typeof text !== "string" || text.length > MAX_LINE * 2 ||
            !(cue.startTime <= video.currentTime && video.currentTime < cue.endTime)) continue;
        lines.push(plainCueText(text.split("\n")));
      }
      const text = lines.join("\n");
      if (text.length > MAX_LINE || /[\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}]/u.test(text)) return "";
      return mask(text);
    } catch { return ""; } // Some native and image tracks have no readable text.
  }
  function paint(line: string, translation: string) {
    if (roman.textContent !== line) roman.textContent = line;
    if (second.textContent !== translation) second.textContent = translation;
    layer.hidden = !line && !translation;
  }
  function place() {
    let low = position === "top";
    try {
      const cue = track?.activeCues?.[0] as VTTCue | undefined;
      if (position === "auto" && typeof cue?.line === "number" && cue.line >= 0) {
        low = cue.snapToLines ? cue.line < 4 : cue.line < 40;
      }
    } catch { /* Some native tracks withhold their cue layout. */ }
    layer.classList.toggle("pl-reading-low", low);
  }
  function style() {
    if (disposed || (!view && !pinyin && !timeline && !translation)) return;
    const look = options.look();
    layer.style.setProperty?.("--reading-scale", String(look.subtitleScale));
    position = look.position;
    place();
  }

  // The primary is cue-driven. Schedule only the next second-file transition against
  // the media clock. A stall, seek or playback rate change cannot advance a wall clock.
  let rangeStart = Infinity, rangeEnd = -Infinity;
  function cancelTimer() {
    window.clearTimeout(timer);
    timer = 0;
    rangeStart = Infinity;
    rangeEnd = -Infinity;
  }
  function secondLine() {
    cancelTimer();
    const at = timeline ?? (pinyin ? undefined : translation);
    if (!at || !visible() || !Number.isFinite(video.currentTime)) return "";
    const now = video.currentTime * 1000 - delay;
    const { text, next } = at(now);
    rangeStart = now;
    rangeEnd = next ?? Infinity;
    if (next !== undefined && !video.paused && video.playbackRate > 0 && video.readyState >= 3) {
      const start = video.currentTime;
      timer = window.setTimeout(() => {
        // If the picture stalled, playing or the next timeupdate will pick up the boundary.
        if (video.currentTime !== start) clock();
      }, Math.max(10, Math.ceil((next - now) / video.playbackRate)));
    }
    return mask(text);
  }
  function clock() {
    if ((!timeline && !translation) || disposed) return;
    if (!current()) return retire();
    if (!visible()) { cancelTimer(); paint("", ""); return; }
    paint(roman.textContent ?? "", secondLine());
  }
  function timeChanged() {
    if (!timeline && !translation) return;
    const now = video.currentTime * 1000 - delay;
    if (now < rangeStart || now >= rangeEnd) clock();
  }
  function cueChanged() {
    if ((!pinyin && !timeline && !translation) || disposed) return;
    if (!current()) return retire();
    if (!visible() || track !== selected()) return refresh();
    place();
    if (pinyin) paint(mask(readWords(primary(), dictionary).line), second.textContent ?? "");
  }
  function refresh() {
    if (disposed || (!view && !pinyin && !timeline && !translation && !track)) return;
    if (!current()) return retire();
    const next = selected();
    if (track !== next) {
      track?.removeEventListener?.("cuechange", cueChanged);
      track = next;
      track?.addEventListener?.("cuechange", cueChanged);
      review = [];
    }
    if (!visible()) { cancelTimer(); paint("", ""); return; }
    style();
    paint(pinyin ? mask(readWords(primary(), dictionary).line) : "", secondLine());
  }

  function cancelRead() {
    request++;
    picker?.remove();
    picker = undefined;
    busy = false;
  }
  function close() {
    cancelRead();
    if (view) menu.textContent = "";
    view = undefined;
    saved = null;
    review = [];
    message = "";
    if (!pinyin && !timeline && !translation) {
      track?.removeEventListener?.("cuechange", cueChanged);
      track = undefined;
    }
  }
  function reset() {
    const open = !!view;
    close();
    dictionary = timeline = translation = undefined;
    delay = 0;
    pinyin = false;
    track?.removeEventListener?.("cuechange", cueChanged);
    track = undefined;
    cancelTimer();
    paint("", "");
    if (open && !disposed) redraw("open");
  }
  function protect() { protectedVideo = true; reset(); }
  function retire() {
    if (disposed) return;
    const open = !!view;
    disposed = true;
    reset();
    output.dispose();
    offAccount();
    offProfiles();
    for (const [target, event, fn] of events) target.removeEventListener?.(event, fn);
    layer.remove();
    if (open) options.redraw();
  }
  function admission() {
    if (!current()) retire();
  }
  function storage(change: StorageEvent) {
    if (viewerStorageChanged(change) || change.key === "vortx.session.v1") admission();
    if (local && view && change.key === storageKey && current()) {
      saved = glossary(storageKey);
      redraw(view === "glossary" ? "back" : undefined);
    }
  }
  const events: [EventTarget, string, () => void][] = [];
  function listen(target: EventTarget, names: string[], fn: () => void) {
    for (const event of names) {
      target.addEventListener?.(event, fn);
      events.push([target, event, fn]);
    }
  }
  listen(video.textTracks, ["change", "addtrack", "removetrack"], refresh);
  listen(video, ["emptied", "error"], reset);
  listen(video, ["encrypted", "waitingforkey", "webkitneedkey"], protect);
  listen(video, ["seeking", "seeked", "ended", "enterpictureinpicture", "leavepictureinpicture",
    "webkitbeginfullscreen", "webkitendfullscreen", "loadedmetadata"], refresh);
  listen(video, ["playing", "pause", "ratechange", "waiting"], clock);
  listen(video, ["timeupdate"], timeChanged);
  listen(document, ["visibilitychange"], refresh);
  listen(video, ["vortx:scene-mask"], () => {
    refresh();
    if (view === "review") review = readWords(primary(), dictionary).words;
    if (view === "review" || view === "glossary") redraw("back");
  });
  const offProfiles = onProfilesChange(admission), offAccount = onSessionAuthority(retire);

  function redraw(focus?: string) {
    options.redraw();
    if (focus) {
      const button = menu.querySelector<HTMLButtonElement>(`[data-action="player-reading"][data-value="${focus}"]`);
      if (button && !button.disabled) button.focus();
      else menu.querySelector<HTMLButtonElement>("button:not([disabled])")?.focus();
    }
  }
  function back() {
    if (!view) return false;
    const from = view;
    cancelRead();
    message = "";
    review = [];
    if (from === "options") close();
    else view = "options";
    redraw(from === "options" ? "open" : from);
    return true;
  }
  function store(item: Word, remove: boolean) {
    if (!local || !saved || !current()) return;
    message = "Could not update your glossary on this device.";
    const old = glossary(storageKey);
    if (!old || JSON.stringify(old) !== JSON.stringify(saved) || !current()) {
      saved = old;
      return;
    }
    const next = old.filter(row => row.word !== item.word);
    if (!remove) next.unshift(item);
    if (next.length > MAX_WORDS) { message = "Glossary full. Remove a word before saving another."; return; }
    try {
      if (next.length) localStorage.setItem(storageKey, JSON.stringify(next));
      else localStorage.removeItem(storageKey);
      if (!current() || JSON.stringify(glossary(storageKey)) !== JSON.stringify(next)) return;
      saved = next;
      message = remove ? "Removed from your glossary." : "Saved on this device.";
    } catch { /* Leave the prior words usable. */ }
  }

  function pick(kind: Pick) {
    cancelRead();
    const ticket = request;
    const input = document.createElement("input");
    picker = input;
    input.className = "pl-reading-file";
    input.type = "file";
    input.accept = kind === "dictionary" ? ".tsv,.txt" : ".vtt,.srt,.ass,.ssa";
    input.hidden = true;
    stage.appendChild(input);
    const live = () => ticket === request && view === "options" && current();
    input.addEventListener("cancel", () => { if (live()) cancelRead(); }, { once: true });
    input.addEventListener("change", async () => {
      if (!live()) return;
      const file = input.files?.[0];
      input.remove();
      picker = undefined;
      if (!file) return;
      busy = true;
      message = "Reading local file…";
      redraw(kind);
      const max = kind === "dictionary" ? MAX_LIST_BYTES : VIEWER_FILE_MAX_BYTES;
      try {
        if (!Number.isSafeInteger(file.size) || file.size <= 0) throw Error();
        const bytes = file.size <= max ? new Uint8Array(await file.arrayBuffer()) : null;
        if (!live()) return;
        if (!bytes || bytes.length > max) message = "This file exceeds the size limit.";
        else if (kind === "dictionary") {
          const parsed = pronunciationList(new TextDecoder("utf-8", { fatal: true }).decode(bytes));
          if (!parsed) throw Error();
          dictionary = parsed;
          message = `Loaded ${dictionary.size} local entries for this play.`;
        } else {
          const text = decodeSubtitleBytes(bytes);
          const cues = text && parseSubtitle(text, file.name)?.cues;
          if (!cues) throw Error();
          timeline = secondTimeline(cues);
          delay = 0;
          message = "Second captions loaded for this play.";
        }
      } catch {
        if (!live()) return;
        message = kind === "dictionary" ? "Could not read this list. Check the spelling and columns." :
          "Could not open these captions. Choose a timed text file.";
      }
      if (!live()) return;
      busy = false;
      refresh();
      redraw(kind);
    }, { once: true });
    try { input.click(); } catch {
      cancelRead();
      message = "File selection is unavailable on this device.";
      redraw(kind);
    }
  }

  function click(value: string) {
    if (!current()) { retire(); return; }
    if (document.hidden || protectedVideo || video.mediaKeys) return;
    message = "";
    if (value === "open" && !view) {
      view = "options";
      refresh();
      if (!disposed) redraw("pinyin");
      return;
    }
    if (!view) return;
    if (value === "back") { back(); return; }
    if (view === "options") {
      if (value === "dictionary" || value === "second") return pick(value);
      if (value === "review" || (value === "glossary" && local)) {
        cancelRead();
        refresh();
        review = value === "review" ? readWords(primary(), dictionary).words : [];
        if (!current()) return retire();
        saved = local ? glossary(storageKey) : null;
        if (!current()) return retire();
        view = value;
        return redraw("back");
      }
      if (value === "pinyin") pinyin = !pinyin;
      if (value === "cancel") cancelRead();
      if (value === "forget-dictionary") { cancelRead(); dictionary = undefined; }
      if (value === "remove-second") { cancelRead(); timeline = undefined; delay = 0; }
      if (timeline && value === "earlier") delay = Math.max(-HAND_MAX_ABS_S * 1000, delay - 500);
      if (timeline && value === "later") delay = Math.min(HAND_MAX_ABS_S * 1000, delay + 500);
      if (value === "reset") delay = 0;
      refresh();
      return redraw(value === "remove-second" ? "second" : value === "forget-dictionary" ? "dictionary" : value);
    }
    if (value === "update" && view === "review") {
      refresh();
      review = readWords(primary(), dictionary).words;
      return redraw("update");
    }
    const match = /^(save|remove):(\d+)$/.exec(value);
    if (!match || !local || !saved || (view === "review") !== (match[1] === "save")) return;
    const item = (view === "review" ? review : saved)[Number(match[2])];
    if (item?.pinyin && allowed(item)) store(item, view === "glossary");
    redraw(view === "glossary" ? "back" : value);
  }

  function panel() {
    if (!view || !current()) return "";
    const status = `<div class="pl-menu-status" role="status">${escapeHtml(message)}</div>`;
    let body = button("back", view === "options" ? "‹ Subtitles" : "‹ Chinese reading");
    if (view === "options") {
      body += heading("Chinese reading") + button("pinyin", "Mandarin pinyin · " + (pinyin ? "On" : "Off"),
        "For this play. The original subtitles stay in place.", pinyin) +
        button("review", "Review current line", "Look up the words on screen.") +
        (local ? button("glossary", "My glossary", "Saved words stay on this device for this profile.") : "") +
        note(!track || !chinese(track) ? "Choose Chinese text subtitles or an untagged Chinese file for pinyin." :
          "Uses common dictionary tones. Unknown or ambiguous characters stay in Chinese. Image captions have no readable text.") +
        note("Reading is available on this screen only. File selection depends on your device.") + status +
        (busy ? button("cancel", "Cancel file import") : "") +
        heading("Second captions") +
        button("second", timeline ? "Replace second captions" : "Choose a local timed file",
          "SRT, VTT, ASS or SSA · up to 8 MiB. Uses its own times. No translation.") +
        (timeline ? note(`Second caption delay ${delay > 0 ? "+" : ""}${(delay / 1000).toFixed(1)} s`) +
          button("earlier", "Show 0.5 s earlier") + button("later", "Show 0.5 s later") +
          button("reset", "Reset delay") + button("remove-second", "Remove second captions") : "") +
        heading("Pronunciations") +
        button("dictionary", dictionary ? "Replace local dictionary" : "Import a local dictionary",
          "UTF-8 TSV · up to 1 MiB or 20,000 entries. For this play only.") +
        note("One word per row, up to 12 characters. Separate Chinese, pinyin and an optional meaning with tabs. Use one syllable per character, with marks or tone numbers.") +
        note("Example · 你好 ⇥ ni3 hao3 ⇥ hello") +
        (dictionary ? button("forget-dictionary", `Remove dictionary · ${dictionary.size} entries`) : "");
    } else {
      const lookup = view === "review";
      const rows = lookup ? review : saved ?? [];
      body += heading(lookup ? "Line review" : "My glossary") +
        (lookup ? button("update", "Use current line", "This review stays put while the subtitles change.") : "") +
        (!local ? note("Private playback · words cannot be saved.") :
          !saved ? note("Your glossary is unavailable on this device.") : "") + status;
      if (!rows.some(allowed)) body += note(lookup ? "No readable Chinese text. Try a line of Chinese subtitles." :
        "Use Review current line to save words.");
      for (const [index, item] of rows.entries()) {
        if (!allowed(item)) continue;
        if (!saved || !item.pinyin) {
          body += `<div class="pl-menu-empty">${wordLabel(item)}${item.meaning ? " · " + escapeHtml(item.meaning) : ""}</div>`;
        } else {
          const exists = lookup && saved.some(row => row.word === item.word);
          const detail = [item.meaning, lookup ? exists ? "Saved" : "Save word" : "Remove word"].filter(Boolean).join(" · ");
          body += button((lookup ? "save:" : "remove:") + index, item, detail, undefined, exists);
        }
      }
    }
    return `<div class="pl-reading-menu">${body}</div>`;
  }
  return { refresh, style, storage, admission, back, close, click, panel, dispose: retire,
    localOutput: () => current() && local && output.local() && !protectedVideo && !video.mediaKeys &&
      document.pictureInPictureElement !== video && !(video as HTMLVideoElement & { webkitDisplayingFullscreen?: boolean }).webkitDisplayingFullscreen,
    translationAvailable: () => !timeline && !pinyin,
    displayTranslation(value?: typeof translation) {
      translation = value;
      refresh();
    },
    launcher: () => current() && !protectedVideo && !video.mediaKeys ?
      button("open", "Chinese reading & second captions", [pinyin && "Pinyin on", timeline && "Second captions on"].filter(Boolean).join(" · ")) : "" };
}
