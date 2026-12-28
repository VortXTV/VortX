import { captionEditor, paint, portraitBox } from "./captionStyle";
import type { captureNativeReplay } from "./desktop";
import { openSeasonFiles } from "./seasonFilesView";
import { seasonTrackAllowed, type SeasonSubtitles } from "./seasonSubtitles";
import { getSettings, onSettingsChange } from "./settings";

/** Use only the negotiated file's clock. The overlay never passes a path, file content
 *  or subtitle command to the shell. A slow sample expires without queuing more calls. */
export function nativeSeasonFiles(host: HTMLElement, scope: SeasonSubtitles, episode: number,
  driver: NonNullable<ReturnType<typeof captureNativeReplay>>, current: () => boolean, preferences = getSettings) {
  const menu = host.querySelector<HTMLElement>(".pa-native")!;
  const launch = document.createElement("button");
  launch.className = "pl-menu-item";
  launch.type = "button";
  launch.textContent = "Season " + scope.season + " subtitles";
  launch.setAttribute("data-native-season-files", "");
  launch.setAttribute("aria-haspopup", "dialog");
  launch.setAttribute("role", "menuitem");
  menu.appendChild(launch);
  const cue = host.appendChild(document.createElement("div"));
  cue.className = "season-native-cue";
  const text = cue.appendChild(document.createElement("span"));
  text.setAttribute("dir", "auto");
  const style = captionEditor().look();
  for (const [name, value] of Object.entries(paint(style))) cue.style.setProperty?.(name, value);
  const place = () => cue.setAttribute("data-position", portraitBox(host) ? style.portrait : style.position);
  place();
  const size = typeof ResizeObserver === "function" ? new ResizeObserver(place) : null;
  size?.observe(host);
  window.addEventListener("resize", place);
  let file = scope.read(episode);
  let manual: boolean | undefined;
  let dialog: ReturnType<typeof openSeasonFiles>;
  let timer: ReturnType<typeof setInterval> | undefined;
  let clock: { positionMs: number; paused: boolean; time: number } | undefined;
  let pending = false, disposed = false, seeking = false, revision = 0;
  let sampledAt = -Infinity;
  const live = () => !disposed && host.isConnected && current();
  const active = () => !!file && (manual ?? seasonTrackAllowed(file, preferences()));
  function clear() {
    revision++;
    clock = undefined;
    text.textContent = "";
  }
  function render() {
    if (!live()) return dispose();
    if (!active() || document.hidden || !file || !clock || performance.now() - clock.time > 1250) {
      text.textContent = "";
      return;
    }
    const ms = clock.positionMs + (clock.paused ? 0 : performance.now() - clock.time);
    const lines: string[] = [];
    for (const cue of file.cues) {
      if (cue.startMs > ms || lines.length === 4) break;
      if (cue.endMs > ms) lines.push(cue.text.slice(0, 2048));
    }
    const next = lines.join("\n");
    if (text.textContent !== next) text.textContent = next;
  }
  async function sample() {
    if (pending || performance.now() - sampledAt < 750) return render();
    if (!live()) return dispose();
    if (!active() || document.hidden || seeking) return clear();
    const token = revision, started = performance.now();
    sampledAt = started;
    pending = true;
    const position = await driver.position().catch(() => null);
    pending = false;
    if (token !== revision || disposed) return;
    clock = position && performance.now() - started < 500 ? { ...position, time: performance.now() } : undefined;
    render();
  }
  function refresh() {
    clear();
    clearInterval(timer);
    sampledAt = -Infinity;
    if (!seeking && !document.hidden && active() && live()) {
      timer = setInterval(sample, 100);
      void sample();
    }
  }
  function dispose() {
    if (disposed) return;
    disposed = true;
    clear();
    clearInterval(timer);
    off();
    offSettings();
    size?.disconnect();
    window.removeEventListener("resize", place);
    document.removeEventListener("visibilitychange", refresh);
    dialog?.dispose();
    launch.remove();
    cue.remove();
    file = undefined;
  }
  const off = scope.watch(dispose);
  let previous = preferences();
  const offSettings = onSettingsChange(() => {
    const settings = preferences();
    if (previous.subtitlesMode === settings.subtitlesMode && previous.subtitleLang === settings.subtitleLang &&
        previous.subtitleFallbackLang === settings.subtitleFallbackLang) return;
    if (settings.subtitlesMode === "off") manual = undefined;
    previous = settings;
    refresh();
  });
  launch.addEventListener("click", () => {
    if (menu.hidden || dialog || !live()) return;
    dialog = openSeasonFiles(host, scope, {
      current: live,
      playback: { episode, active, toggle() { manual = !active(); refresh(); } },
      changed(episodes) {
        if (!episodes.includes(episode)) return;
        file = scope.read(episode);
        refresh();
      },
      closed(restore) {
        dialog = undefined;
        if (restore && live()) launch.focus();
      },
    });
  });
  document.addEventListener("visibilitychange", refresh);
  refresh();
  return { dispose, refresh, setSeeking(value: boolean) { seeking = value; refresh(); }, dialog: () => dialog };
}
