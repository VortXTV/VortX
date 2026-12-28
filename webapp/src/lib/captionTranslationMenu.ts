import { translateCaptions, verifiedCaptionFile, type CaptionTranslator } from "./captionTranslation";
import { escapeHtml } from "./dom";
import { secondTimeline } from "./readingDictionary";
import { retimeCues, type Cue } from "./subtitleCues";
import type { OwnSubtitleFile } from "./subtitleFile";
import type { FrameRatio } from "./subtitleTimingContract";

type Pick = { file: OwnSubtitleFile; track: TextTrack; source: string; ratio: FrameRatio | null; hand: number };
type Draft = { cues: readonly Cue[]; label: string };
type Page = "main" | "source" | "target";
type TranslationOptions = {
  pick(): Pick | undefined;
  available(): boolean;
  display(timeline?: (ms: number) => { text: string; next?: number }): void;
  refresh(): void;
  clearOriginal?: (track: TextTrack) => boolean;
  mask(text: string): string;
};

const languages = ("af am ar az be bg bn ca cs cy da de el en es et eu fa fi fil fr ga gl gu he hi hr hu hy id is it " +
  "ja ka kk km kn ko lo lt lv mk ml mn mr ms mt my ne nl no pa pl pt ro ru sk sl sq sr sv sw ta te th tr uk ur vi zh-Hans zh-Hant").split(" ");
function name(code: string) {
  try { return new Intl.DisplayNames(undefined, { type: "language" }).of(code) || code; }
  catch { return code; }
}
function button(key: string, label: string, selected?: boolean) {
  const role = selected === undefined ? 'role="menuitem"' : 'role="menuitemradio" aria-checked="' + selected + '"';
  return '<button type="button" class="pl-menu-item" data-action="player-translate" data-value="' + key +
    '" ' + role + '>' + escapeHtml(label) + '</button>';
}
const note = (text: string) => '<div class="pl-menu-empty" dir="auto">' + escapeHtml(text) + '</div>';

function localFile(file: File, signal: AbortSignal): Promise<readonly Cue[]> {
  return new Promise((resolve, reject) => {
    if (signal.aborted || !Number.isSafeInteger(file.size) || file.size < 1 || file.size > 1_048_576) return reject();
    const worker = new Worker(new URL("./captionTranslationFile.ts", import.meta.url), { type: "module" });
    const abort = () => { worker.terminate(); reject(); };
    signal.addEventListener("abort", abort, { once: true });
    worker.onerror = event => { event.preventDefault(); abort(); };
    worker.onmessage = ({ data }: MessageEvent<Cue[] | null>) => {
      worker.terminate();
      if (data?.length && !signal.aborted) resolve(data); else reject();
    };
    worker.postMessage(file);
  });
}

/** One ephemeral preview and a separately accepted rendering. The original track is never rewritten. */
export function mountCaptionTranslation(menu: HTMLElement, options: TranslationOptions) {
  const api = globalThis.isSecureContext ? (globalThis as { Translator?: CaptionTranslator }).Translator : undefined;
  const activation = globalThis.navigator?.userActivation;
  const native = activation && typeof api?.availability === "function" && typeof api?.create === "function" ? api : undefined;
  let source = "en", target = "es", ready = false, message = "";
  let owner: Pick | undefined, page: Page | undefined, active: Draft | undefined, draft: Draft | undefined;
  let operation: AbortController | undefined, input: HTMLInputElement | undefined;
  let index = 0;

  function current() {
    if (!owner) return;
    const pick = options.pick();
    return pick?.file === owner.file && pick.track === owner.track && pick.source === owner.source ? pick : undefined;
  }
  function stop() {
    operation?.abort();
    operation = undefined;
    input?.remove();
    input = undefined;
    message = "";
  }
  function close() {
    stop();
    if (page) menu.textContent = "";
    page = undefined;
    draft = undefined;
    ready = false;
    if (!active) owner = undefined;
  }
  function clear() {
    close();
    if (active) options.display(undefined);
    active = owner = undefined;
  }
  function render(draft: Draft, pick: Pick) {
    const adjusted = retimeCues(draft.cues, pick.ratio, pick.hand);
    if (!adjusted?.length || !options.available()) return false;
    active = draft;
    owner = pick;
    const at = secondTimeline(adjusted);
    options.display(ms => current() ? at(ms) : { text: "", next: undefined });
    return true;
  }
  function sync() {
    if (!owner) return;
    const pick = current();
    if (!pick) { clear(); return; }
    if (active && (pick.hand !== owner.hand || pick.ratio?.id !== owner.ratio?.id) && !render(active, pick)) clear();
  }
  function draw(focus: string) {
    options.refresh();
    const item = menu.querySelector<HTMLElement>('[data-action="player-translate"][data-value="' + focus + '"]');
    (item ?? menu.querySelector<HTMLElement>("button:not([disabled])"))?.focus();
  }
  function back() {
    if (!page) return false;
    const was = page;
    if (was === "main") close(); else page = "main";
    draw(was === "main" ? "open" : was);
    return true;
  }
  async function prepare(kind: "check" | "translate" | "file", file?: File) {
    const pick = current();
    if (!pick || operation || !page) return;
    const job = operation = new AbortController();
    const live = () => !job.signal.aborted && job === operation && !!current();
    const pair = { sourceLanguage: source, targetLanguage: target };
    message = kind === "check" ? "Checking installed languages…" :
      kind === "translate" ? "Translating on this device…" : "Reading the selected file…";
    draw("cancel");
    let focus = kind;
    try {
      if (kind === "check" && native) {
        const installed = source !== target && await native.availability(pair) === "available";
        if (!live()) return;
        ready = installed;
        message = ready ? "Installed on this device." : "This pair is unavailable offline. Choose a translated file.";
      } else {
        const cues = file ? await localFile(file, job.signal) : native && ready ?
          await translateCaptions(native, pick.file, pair, job.signal, live, activation) : null;
        if (!live()) return;
        if (!cues?.length) throw Error();
        draft = { cues, label: file ? "Translated file" : name(source) + " → " + name(target) };
        index = 0;
        message = "Preview ready. Your current captions are unchanged.";
      }
    } catch {
      if (!live()) return;
      if (!file) ready = false;
      focus = file ? "file" : "check";
      message = file ? "Choose a complete timed text file up to 1 MiB." :
        "Could not translate offline. Your current captions are unchanged.";
    } finally {
      if (job === operation) {
        operation = undefined;
        if (!current()) clear();
        draw(draft ? "show" : ready ? "translate" : focus);
      }
    }
  }
  function chooseFile() {
    const picker = input = document.createElement("input");
    picker.type = "file";
    picker.accept = ".srt,.vtt,.ass,.ssa";
    picker.hidden = true;
    menu.appendChild(picker);
    picker.addEventListener("cancel", () => { if (input === picker) { stop(); draw("file"); } }, { once: true });
    picker.addEventListener("change", () => {
      if (input !== picker) return;
      const file = picker.files?.[0];
      stop();
      if (file && current()) void prepare("file", file);
    }, { once: true });
    try { picker.click(); } catch { stop(); message = "File selection is unavailable."; draw("file"); }
  }
  function click(key: string) {
    sync();
    if (key === "open" && !page) {
      const pick = options.pick();
      if (!pick) return;
      owner = pick;
      page = "main";
      if (!verifiedCaptionFile(pick.file)) {
        message = "This file is too large or has invalid lines. Choose a shorter plain text subtitle.";
        return draw("back");
      }
      draft = active;
      index = 0;
      return draw(active ? "hide" : native ? "source" : "file");
    }
    if (!page || !current()) return;
    if (key === "back") return back();
    if (key === "cancel") { stop(); return draw("file"); }
    if (input || operation) return;
    if (page !== "main") {
      const code = key.slice(5);
      if (!key.startsWith("lang-") || !languages.includes(code)) return;
      if (page === "source") source = code; else target = code;
      ready = false;
      return back();
    }
    message = "";
    if (key === "source" || key === "target") {
      page = key;
      return draw("lang-" + (key === "source" ? source : target));
    }
    if (key === "file") return chooseFile();
    if (native && (key === "check" || key === "translate")) return void prepare(key);
    if (key === "show" && draft) {
      const pick = current();
      if (!pick || !render(draft, pick)) message = "Turn off second captions or pinyin before showing the translation.";
      else return draw("hide");
    }
    if (key === "hide" || key === "clear") {
      active = undefined;
      options.display(undefined);
      if (key === "clear") draft = undefined;
      return draw(draft ? "show" : "file");
    }
    if (key === "remove" && owner && options.available() && options.clearOriginal?.(owner.track)) {
      clear();
      return draw("open");
    }
    if (key === "previous" && index > 0) --index;
    if (key === "next" && draft && index + 1 < draft.cues.length) ++index;
    draw(key);
  }
  function panel() {
    sync();
    if (!page) return "";
    let html = button("back", page === "main" ? "‹ Subtitles" : "‹ Translation");
    if (page !== "main") {
      const selected = page === "source" ? source : target;
      return html + languages.map(code => button("lang-" + code, name(code), code === selected)).join("");
    }
    html += '<div class="pl-menu-h">Subtitle translation</div>' +
      note("For this play on this screen. Your original stays selected. No text is uploaded or language packs downloaded.") +
      '<div class="pl-menu-status" role="status">' + escapeHtml(message) + '</div>';
    if (operation) return html + button("cancel", "Cancel");
    if (owner && !verifiedCaptionFile(owner.file)) return html;
    if (native) html += button("source", "From · " + name(source)) + button("target", "To · " + name(target)) +
      (ready ? button("translate", "Translate on this device") : button("check", "Check installed languages"));
    html += button("file", "Choose a translated file") + note("Timed text up to 1 MiB. Uses the file’s own lines and times.");
    if (draft) {
      const cue = draft.cues[index];
      html += note(draft.label + " · " + (index + 1) + " / " + draft.cues.length) +
        note(options.mask(cue.text)) + button("previous", "Previous cue") + button("next", "Next cue");
      if (draft !== active) html += button("show", "Show alongside original");
      if (active) html += button("hide", "Show original only");
      if (!options.available()) html += note("Second captions and pinyin take priority. Turn them off to see the translation.");
      html += button("clear", "Clear translation");
      if (options.available() && options.clearOriginal) html += button("remove", "Turn off both captions");
    }
    return html;
  }
  return { sync, close, back, panel, click, clear,
    launcher: () => options.pick() ? button("open", active ? "Subtitle translation · On" : "Translate local subtitles") : "" };
}
