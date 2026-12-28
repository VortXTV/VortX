import { autoSkipKindSetting } from "./autoSkipKinds";
import type { captureNativeReplay, NativeProgress } from "./desktop";
import { bounded } from "./nativeReplay";
import type { PlayerBrowse } from "./playerBrowse";
import type { SkipSegment } from "./playerControls";
import { getSettings, onBrowserPermissionsChange } from "./settings";
import { fetchSkipSegments, mountedSkipTimeline, skipLabel, skipPromptAt, type SkipTimeline } from "./skip";
import { showSkipPrompt } from "./titleSkip";
import type { mountTitleSkips } from "./titleSkipMenu";
import { viewerLocal, viewerStorageChanged } from "./viewerLocal";

type Sample = NativeProgress & { paused: boolean; startMs?: number };
type Controls = {
  current(): boolean;
  ready(): boolean;
  panel(): boolean;
  restore(): void;
  seek(seconds: number): Promise<boolean> | undefined;
};

/** The native shell has no chapter track. A consented estimate can offer a manual action only.
 *  Progress reports drive the presentation. Every press needs a fresh position for this exact file. */
export function nativeIntro(host: HTMLElement, browse: PlayerBrowse,
  driver: NonNullable<ReturnType<typeof captureNativeReplay>>, controls: Controls) {
  const viewer = viewerLocal("auto-skip-kinds");
  const { id } = browse.item, { season, episode } = browse.episode ?? {};
  const lifetime = new AbortController();
  let menu: ReturnType<typeof mountTitleSkips>;
  let timeline: SkipTimeline | undefined;
  let segments: SkipSegment[] = [], active: SkipSegment | null = null, prompt: SkipSegment | null = null;
  let held: SkipSegment | null = null;
  let duration = 0, offset = 0, revision = 0;
  let checking: false | "menu" | "prompt" = false;
  let boundary: ReturnType<typeof setTimeout> | undefined, notice: typeof boundary;
  const root = document.createElement("div");
  root.className = "native-intro";
  root.innerHTML = '<button type="button" class="pl-skipseg" data-native-action="skip-intro" aria-keyshortcuts="S" hidden></button>' +
    '<span role="status"></span>';
  const button = root.querySelector<HTMLButtonElement>("button")!;
  button.textContent = skipLabel("intro");
  button.title = button.textContent + " (S)";
  const status = root.querySelector("span")!;
  const current = () => !lifetime.signal.aborted && controls.current() && !!viewer?.current() &&
    !!menu?.authorised() && getSettings("permissions").onlineSkipSuggestions;
  const ready = () => !document.hidden && controls.ready() && current();
  const manual = () => {
    const now = host.querySelector<HTMLElement>('[data-title-skip="now"]');
    return controls.panel() && !!now && !now.closest("[hidden], [inert]");
  };
  function note(text: string) {
    clearTimeout(notice);
    status.textContent = text;
    if (text) notice = setTimeout(() => { status.textContent = ""; }, 4500);
  }
  const visible = () => !button.hidden && !root.inert && !controls.panel() && ready();
  function paint(next: SkipSegment | null) {
    const focused = document.activeElement === button;
    if (prompt !== next) held = null;
    prompt = next;
    button.hidden = !next;
    if (focused && !next && !document.hidden && !controls.panel() && controls.current()) controls.restore();
  }
  function clear() {
    revision++;
    checking = false;
    clearTimeout(boundary);
    active = null;
    paint(null);
    note("");
    menu?.refresh();
  }
  const off = onBrowserPermissionsChange(settings => { if (!settings.onlineSkipSuggestions) dispose(); });
  function dispose() {
    if (lifetime.signal.aborted) return;
    lifetime.abort();
    off();
    segments = [];
    timeline = undefined;
    clear();
    root.remove();
  }
  const read = () => bounded(driver.position(), 500);
  async function sample(wokeAt?: number) {
    if (!timeline || !ready() || checking) return;
    const token = ++revision;
    const value = await read();
    if (token === revision) display(value, wokeAt);
  }
  function display(value: Sample | null, wokeAt?: number) {
    if (!timeline) return;
    if (!current()) return dispose();
    if (document.hidden || !controls.ready() || !value || value.startMs !== undefined) return clear();
    if (duration !== value.durationMs) {
      duration = value.durationMs;
      // The transport seeks relatively. Never target a protected scene boundary, even
      // when a browser with an absolute clock could safely clip an estimate there.
      const { stories } = timeline;
      segments = mountedSkipTimeline(timeline, { duration: duration / 1000 }).segments
        .filter(cue => cue.kind !== "intro" || !stories.some(story => story.start === cue.end));
    }
    const setting = autoSkipKindSetting(viewer);
    if (!setting) return dispose();
    offset = setting.introPromptSeconds;
    const time = value.positionMs / 1000;
    const inCue = skipPromptAt(segments, time, 0);
    active = inCue?.kind === "intro" ? inCue : null;
    const policy = menu?.refresh();
    const cue = skipPromptAt(segments, time, offset);
    paint(cue?.kind === "intro" && policy && showSkipPrompt(cue, policy) ? cue : null);
    clearTimeout(boundary);
    if (value.paused) return;
    // A five-second progress interval may miss a short prompt. Wake only at a possible
    // transition, then ask the shell. Elapsed wall time never establishes eligibility.
    const next = segments.find(s => s.kind === "intro" && s.end - 0.5 > time);
    if (!next) return;
    const floor = segments.reduce((last, s) => s.end <= next.start ? Math.max(last, s.end) : last, next.introLeadFloor ?? 0);
    const start = Math.max(floor, Math.min(next.start + offset, next.end - 1.5));
    const change = Math.min(...[start, next.start, next.end - 0.5].filter(at => at > time));
    // A stalled boundary gets one check until the next real report, never a polling loop.
    if (change === wokeAt) return;
    boundary = setTimeout(() => {
      if (change === next.end - 0.5) clear();
      void sample(change);
    }, Math.max(100, Math.ceil((change - time) * 1000)));
  }
  async function press(pressed: SkipSegment, fromMenu = false) {
    const allowed = fromMenu ? () => manual() && ready() : visible;
    if (checking || !allowed()) return;
    const token = ++revision, expected = duration, seconds = offset;
    checking = fromMenu ? "menu" : "prompt";
    const value = await read();
    if (token !== revision) return;
    checking = false;
    if (!allowed()) return clear();
    display(value);
    if (!value) return note("Playback position unavailable. Try again.");
    if (value.startMs !== undefined || expected !== value.durationMs || offset !== seconds ||
        (fromMenu ? active : prompt) !== pressed || !ready()) return;
    const moved = await controls.seek((Math.round(pressed.end * 1000) - value.positionMs) / 1000);
    if (!moved && ready()) note("Could not skip the intro. Try again.");
  }
  function activate() {
    if (!prompt || !visible()) return false;
    void press(prompt);
    return true;
  }
  // A pointer can stay down across a seek or a change of cue. Keyboard and assistive
  // activation have no pointer press and still go through the same position check.
  button.addEventListener("pointerdown", event => {
    held = event.isPrimary && event.button === 0 && visible() ? prompt : null;
  });
  button.addEventListener("pointercancel", () => { held = null; });
  button.addEventListener("click", event => {
    if (!event.detail || held === prompt) activate();
    held = null;
  });
  async function start(policy: typeof menu) {
    menu = policy;
    if (!current()) return dispose();
    host.appendChild(root);
    const reply = await fetchSkipSegments(id, season, episode, current, lifetime.signal);
    if (!current() || !reply.requestedFor?.(id, season, episode) || reply.incompleteStory ||
        !reply.candidates.some(cue => cue.kind === "intro")) return dispose();
    timeline = reply;
    void sample();
  }
  function navigate(action: string, repeat: boolean, target: Element | null) {
    if (!visible()) return false;
    if (action === "moveUp" && target?.closest(".native-transport")) button.focus();
    else if (target !== button) return false;
    else if (action === "moveDown") controls.restore();
    else if (action === "select") { if (!repeat) activate(); }
    else return false;
    return true;
  }
  function refresh(event?: Event) {
    if (event?.type === "storage" && (event as StorageEvent).key !== viewer?.key && !viewerStorageChanged(event as StorageEvent)) return;
    if (!current()) return dispose();
    clear();
    void sample();
  }
  return {
    start, clear, dispose, activate, navigate, sample, refresh,
    progress(value: Sample) {
      if (!timeline) return;
      revision++;
      checking = false;
      clearTimeout(boundary);
      if (status.textContent) note("");
      // Past the last intro, invalidate late samples but leave viewer storage alone until a rewind.
      if (!prompt && !active && duration === value.durationMs &&
          !segments.some(s => s.kind === "intro" && s.end * 1000 > value.positionMs)) return;
      display(value);
    },
    timing: {
      segments: () => segments.filter(s => s.kind === "intro"), active: () => active,
      skip: (cue: SkipSegment) => { void press(cue, true); },
      changed: refresh,
      closed() {
        if (checking !== "menu") return;
        revision++;
        checking = false;
      },
    },
  };
}
