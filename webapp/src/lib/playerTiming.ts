import { escapeHtml } from "./dom";
import type { OwnSubtitleFile } from "./subtitleFile";
import { retimeCues, type Cue } from "./subtitleCues";
import {
  ALIGN_MAX_MEDIAN_RESIDUAL_MS,
  ANCHOR_MIN_GAP_S,
  FRAME_RATIOS,
  HAND_MAX_ABS_S,
  HAND_STEP_COARSE_S,
  HAND_STEP_FINE_S,
  LINE_LIST_MAX_CUES,
  LINE_REACTION_MS,
  TIMING_COPY,
  TIMING_COPY_DETAIL,
  frameRatioById,
  type FrameRatio,
  type TimingCopyId,
} from "./subtitleTimingContract";
import {
  copyText,
  earToolStep,
  linePick,
  lineSearch,
  lineSearches,
  lineToolStep,
  lineWindow,
  openEarTool,
  openLineTool,
  ratioFromAnchors,
  timingRows,
  toTenths,
  type EarToolEvent,
  type EarToolState,
  type EarToolStep,
  type LineToolEvent,
  type LineListing,
  type LineToolState,
  type RatioAnchor,
  type SearchLine,
  type TimingEvent,
  type TimingState,
} from "./subtitleTiming";

// The web player's subtitle timing surfaces (design S2, S3 and S5): the "Timing" group of the Subtitles menu,
// the frame rate list and the "Match a line I heard" picker shown inside that menu, and the "Sync a spoken line"
// bar, its own element at the top of the picture. The player owns the timing machine; these surfaces read
// its snapshot and ask for changes through one callback, so nothing here stores, sends or times anything.
// Every string reaches markup through escapeHtml: copy, ratio labels, cue text and anything a file named.

/** The timing changes the Timing menu and its tools ask the player for. */
export type TimingAction = Extract<
  TimingEvent,
  { readonly type: "step" | "toolDelta" | "toolRefused" | "chooseRatio" | "useOriginal" | "backToAutomatic" }
>;

/** What the player reports for the Timing menu: the machine, its status line, and the file the app times. */
export interface TimingSnapshot {
  readonly state: TimingState;
  readonly status: string;
  /** The app-attached file showing now and its parsed cues, or null (subtitles off, or a browser track). */
  readonly active: { readonly key: string; readonly cues: readonly Cue[]; readonly track?: TextTrack; readonly own?: OwnSubtitleFile } | null;
}

// ---- Markup ---------------------------------------------------------------------------------------------

export const TIMING_ROW_ACTION = "player-timing";
export const TIMING_RATIO_ACTION = "player-timing-ratio";
export const TIMING_LINE_ACTION = "player-timing-line";
export const TIMING_PAUSE_ACTION = "player-timing-pause";
export const TIMING_EAR_ACTION = "player-timing-ear";
/** The line picker's search box: a click into it is the picker's own and changes nothing. */
export const TIMING_SEARCH_ACTION = "player-timing-search";
export const TIMING_SEARCH_CLEAR_ACTION = "player-timing-search-clear";
const LINE_SEARCH_STATUS_ID = "pl-line-search-status";

export interface TimingRowView {
  readonly value: string;
  readonly label: string;
  readonly detail?: string;
  /** Set for a choice in a list (a radio row); left out for a plain action row. */
  readonly checked?: boolean;
}

export interface TimingGroupView {
  readonly title: string;
  readonly status: readonly string[];
  /** The first status line follows the machine (setTimingStatus); false for a fixed browser track. */
  readonly live: boolean;
  readonly rows: readonly TimingRowView[];
}

export interface LineRowView {
  readonly index: number;
  readonly time: string;
  readonly text: string;
  /** The line the picker marks: the viewer's own, or the match nearest to it under a search. */
  readonly best: boolean;
}

export interface LineSearchView {
  readonly label: string;
  readonly clear: string;
  readonly query: string;
  /** "No lines match your search" when a search lists nothing, else "". */
  readonly noMatch: string;
}

export interface LinePickerView {
  readonly title: string;
  /** While the tool waits for a pause: its prompt and its Pause control. Null once a pause anchors a list. */
  readonly waiting: { readonly prompt: string; readonly pause: string } | null;
  /** The search box over the listed lines; null while the tool waits for a pause. */
  readonly search: LineSearchView | null;
  readonly lines: readonly LineRowView[];
}

export interface EarBarView {
  readonly prompt: string;
  /** `pressed` is null for a control that is not a toggle. */
  readonly buttons: readonly { readonly value: string; readonly label: string; readonly pressed: boolean | null }[];
}

const text = (value: string | number): string => escapeHtml(String(value));

function rowMarkup(action: string, row: TimingRowView): string {
  const radio = row.checked !== undefined;
  const classes = `pl-menu-item${row.detail ? " pl-menu-two" : ""}${row.checked ? " is-active" : ""}`;
  const checked = radio ? ` aria-checked="${row.checked ? "true" : "false"}"` : "";
  const detail = row.detail ? `<small class="pl-menu-detail">${text(row.detail)}</small>` : "";
  return `<button class="${classes}" role="${radio ? "menuitemradio" : "menuitem"}"${checked} data-action="${text(action)}" data-value="${text(row.value)}"><span class="pl-menu-label">${text(row.label)}</span>${detail}</button>`;
}

/** The Timing group of the Subtitles menu: header, status lines, then rows. */
export function timingGroupMarkup(view: TimingGroupView): string {
  const status = view.status
    .map((line, index) => `<div class="pl-menu-status"${index === 0 && view.live ? ' id="pl-timing-status" role="status"' : ""}>${text(line)}</div>`)
    .join("");
  return `<div class="pl-menu-h">${text(view.title)}</div>${status}${view.rows.map((row) => rowMarkup(TIMING_ROW_ACTION, row)).join("")}`;
}

/** The frame rate list: "Off" and the table ratios, the one in effect checked. */
export function ratioListMarkup(title: string, rows: readonly TimingRowView[]): string {
  return `<div class="pl-menu-h">${text(title)}</div>${rows.map((row) => rowMarkup(TIMING_RATIO_ACTION, row)).join("")}`;
}

/** The listed lines, the marked one with aria-current. Redrawn on its own while the viewer types a search. */
export function lineRowsMarkup(lines: readonly LineRowView[]): string {
  return lines
    .map(
      (line) =>
        `<button class="pl-menu-item pl-line${line.best ? " is-best" : ""}" role="menuitem"${line.best ? ' aria-current="true"' : ""} data-action="${TIMING_LINE_ACTION}" data-value="${text(line.index)}"><span class="pl-line-time">${text(line.time)}</span><span class="pl-line-text" dir="auto">${text(line.text)}</span></button>`,
    )
    .join("");
}

/** The line picker: the prompt and Pause control while it waits, else a search box over the lines around the
 *  pause, with a status line that says when a search matches none of them. */
export function linePickerMarkup(view: LinePickerView): string {
  const head = `<div class="pl-menu-h">${text(view.title)}</div>`;
  if (view.waiting || !view.search) {
    const waiting = view.waiting ?? { prompt: "", pause: "" };
    return `${head}<div class="pl-menu-status" role="status">${text(waiting.prompt)}</div><button class="pl-menu-item" role="menuitem" data-action="${TIMING_PAUSE_ACTION}" data-value="pause">${text(waiting.pause)}</button>`;
  }
  const search = view.search;
  const empty = search.query === "" ? " hidden disabled" : "";
  const box =
    `<div class="pl-line-search"><input class="pl-line-search-input" type="search" data-action="${TIMING_SEARCH_ACTION}" data-value="query" aria-label="${text(search.label)}" placeholder="${text(search.label)}" value="${text(search.query)}" autocomplete="off" autocapitalize="off" autocorrect="off" spellcheck="false" enterkeyhint="search">` +
    `<button class="pl-line-search-clear" data-action="${TIMING_SEARCH_CLEAR_ACTION}" data-value="clear" aria-label="${text(search.clear)}" title="${text(search.clear)}"${empty}>\u00d7</button></div>`;
  const status = `<div class="pl-menu-status pl-line-search-status" id="${LINE_SEARCH_STATUS_ID}" role="status">${text(search.noMatch)}</div>`;
  return `${head}${box}${status}<div class="pl-line-list" role="group">${lineRowsMarkup(view.lines)}</div>`;
}

/** The ear bar's content: its prompt and its controls. */
export function earBarMarkup(view: EarBarView): string {
  const buttons = view.buttons
    .map(
      (button) =>
        `<button class="pl-earbar-btn" data-action="${TIMING_EAR_ACTION}" data-value="${text(button.value)}"${button.pressed === null ? "" : ` aria-pressed="${button.pressed ? "true" : "false"}"`}>${text(button.label)}</button>`,
    )
    .join("");
  return `<p class="pl-earbar-prompt" id="pl-earbar-prompt" role="status">${text(view.prompt)}</p><div class="pl-earbar-actions">${buttons}</div>`;
}

// ---- Views of the machine ------------------------------------------------------------------------------

const STEP_DELTAS: Readonly<Partial<Record<TimingCopyId, number>>> = Object.freeze({
  R_STEP_EARLIER_COARSE: -HAND_STEP_COARSE_S,
  R_STEP_LATER_COARSE: HAND_STEP_COARSE_S,
  R_STEP_EARLIER_FINE: -HAND_STEP_FINE_S,
  R_STEP_LATER_FINE: HAND_STEP_FINE_S,
});
const ROW_DETAIL: Readonly<Partial<Record<TimingCopyId, string>>> = TIMING_COPY_DETAIL;
const HAND_MAX_TENTHS = HAND_MAX_ABS_S * 10;
/** Lines added at a time when the viewer moves or scrolls past either end of the picker's list. */
const LINE_LIST_PAGE = 40;
/** How close to either end of the picker's list a scroll must come for lines to be added on that side. */
const LINE_SCROLL_EDGE_PX = 48;

function isCopyId(value: string): value is TimingCopyId {
  return Object.prototype.hasOwnProperty.call(TIMING_COPY, value);
}

/** The hand value in effect, in seconds (zero outside hand). */
function handOf(state: TimingState): number {
  return state.phase.kind === "hand" ? state.phase.handSeconds : 0;
}

/** The frame rate fix the mounted file is shown with, or null for its own times. */
function ratioOf(state: TimingState): FrameRatio | null {
  return state.phase.kind === "hand" && state.phase.ratioId !== null ? frameRatioById(state.phase.ratioId) : null;
}

function tenthsOf(seconds: number): number {
  return Math.round(seconds * 10);
}

/** m:ss, or h:mm:ss from an hour, for a line's start. */
function clock(ms: number): string {
  const total = Math.max(0, Math.floor(ms / 1000));
  const hours = Math.floor(total / 3600);
  const minutes = Math.floor(total / 60) % 60;
  const seconds = String(total % 60).padStart(2, "0");
  return hours ? `${hours}:${String(minutes).padStart(2, "0")}:${seconds}` : `${minutes}:${seconds}`;
}

/** The Timing group for the subtitle showing now, or null when none shows. A track the browser owns is
 *  fixed: the two fixed status lines and no rows. The line tool needs the file's lines. */
export function timingGroupView(snapshot: TimingSnapshot | null, subtitleShowing: boolean): TimingGroupView | null {
  if (!snapshot || !subtitleShowing) return null;
  const { state, active } = snapshot;
  const external = active !== null;
  const page = timingRows(state, {
    settingOn: state.context.settingOn,
    delayAvailable: external && state.context.delayAvailable,
    externalActive: external,
  });
  const rows = page.rows
    .filter((id) => id !== "R_LINE" || (active?.cues.length ?? 0) > 0)
    .map((id) => ({ value: id, label: TIMING_COPY[id], detail: ROW_DETAIL[id] }));
  const status = external ? [snapshot.status] : page.statusRows.map((id) => TIMING_COPY[id]);
  if (state.phase.kind === "original" && ["noReference", "notEligible", "playerCannot"].includes(state.phase.reason) &&
      rows.some(row => row.value === "R_TAP")) {
    status.push(`Choose “${TIMING_COPY.R_TAP}” to adjust timing manually.`);
  }
  return {
    title: TIMING_COPY.H_TIMING,
    status,
    live: external,
    rows,
  };
}

function earView(tool: EarToolState, paused: boolean): EarBarView {
  if (paused && (tool.form === "touch" || tool.marksMs.length < 2)) {
    return { prompt: TIMING_COPY.T_EAR_PROMPT_PAUSED, buttons: [{ value: "play", label: TIMING_COPY.T_EAR_PLAY, pressed: null }] };
  }
  if (tool.form === "touch") {
    return {
      prompt: tool.seenAtMs !== null ? TIMING_COPY.T_EAR_PROMPT_HEAR :
        tool.heardAtMs !== null ? TIMING_COPY.T_EAR_PROMPT_SEE : TIMING_COPY.T_EAR_PROMPT_TOUCH,
      buttons: [
        { value: "hear", label: TIMING_COPY.T_EAR_HEAR, pressed: tool.heardAtMs !== null },
        { value: "see", label: TIMING_COPY.T_EAR_SEE, pressed: tool.seenAtMs !== null },
      ],
    };
  }
  if (tool.marksMs.length < 2) {
    const again = tool.marksMs.length === 1;
    return {
      prompt: again ? TIMING_COPY.T_EAR_PROMPT_AGAIN : TIMING_COPY.T_EAR_PROMPT_REMOTE,
      buttons: [{ value: "mark", label: again ? TIMING_COPY.T_EAR_MARK_AGAIN : TIMING_COPY.T_EAR_MARK, pressed: null }],
    };
  }
  return {
    prompt: TIMING_COPY.T_EAR_QUESTION,
    buttons: [
      { value: "sound", label: TIMING_COPY.T_EAR_SOUND, pressed: null },
      { value: "subtitle", label: TIMING_COPY.T_EAR_SUBTITLE, pressed: null },
    ],
  };
}

// ---- Surfaces -------------------------------------------------------------------------------------------

export interface TimingSurfaceOptions {
  readonly video: HTMLVideoElement;
  /** The Subtitles menu: the Timing group, the frame rate list and the line picker are drawn in it. */
  readonly menu: HTMLElement;
  /** The ear bar, a separate element at the top of the picture. */
  readonly earBar: HTMLElement;
  readonly resume: () => void;
  readonly snapshot: () => TimingSnapshot | null;
  /** Ask the player for a timing change; false when nothing changed. */
  readonly act: (action: TimingAction, measured?: boolean) => boolean;
  /** Show a timing notice in the player's notice slot. */
  readonly notice: (text: string) => void;
  /** Redraw the Subtitles menu if it is open. */
  readonly renderMenu: () => void;
  readonly closeMenus: () => void;
  readonly back: () => boolean;
  readonly suspendMenu: () => () => void;
  /** Where focus goes when the ear bar closes. */
  readonly restoreFocus: () => void;
}

export type TimingMenuView = "main" | "line" | "ratio";

export interface TimingSurfaces {
  /** What the Subtitles menu shows: its main list or one of the Timing views drawn inside it. */
  view(): TimingMenuView;
  /** The Timing group for the main list ("" when there is none). */
  groupMarkup(subtitleShowing: boolean): string;
  /** The Timing view the menu shows instead of its main list. */
  viewMarkup(): string;
  /** Focus the control a view change asked for, after the menu was redrawn. False when none was asked. */
  afterRender(): boolean;
  /** A click on a timing control; false when the action is not one of these surfaces'. */
  click(action: string, value: string, byPointer: boolean): boolean;
  /** Escape: close the ear bar, or leave a Timing view for the menu's main list. False when neither is open. */
  escape(): boolean;
  /** Past either end of the line picker's list by keyboard. Past the last line: add later lines and move focus to
   *  the next one. Past the first: the search box, whose own Up adds earlier lines. A scroll near either end
   *  (pointer and touch) adds lines on that side without moving focus. */
  extendLines(direction: 1 | -1): boolean;
  earOpen(): boolean;
  moveEarFocus(direction: 1 | -1): boolean;
  closeEar(): void;
  /** The Subtitles menu closed: the menu's Timing views close with it. */
  menuClosed(): void;
  /** The showing subtitle may have changed: a tool opened for another subtitle closes with no change. True when
   *  the menu's view changed. */
  sync(): boolean;
  clearMatches(): void;
  setStatus(text: string): void;
  dispose(): void;
}

interface LineOrigin {
  readonly src: string;
  readonly currentSrc: string;
  readonly duration: number;
  readonly track?: TextTrack;
  readonly key: string;
  readonly cues: readonly Cue[];
}

interface LineSession {
  readonly origin: LineOrigin;
  /** The same cues as shown before the hand value (a frame rate fix applied). */
  readonly shown: readonly Cue[];
  readonly tool: LineToolState;
  readonly start: number;
  readonly end: number;
  readonly nearest: number | null;
  /** The words searched for ("" for none). */
  readonly query: string;
  /** The viewer's own line: the nearest at the pause, then the line the keyboard or remote last moved to. */
  readonly selected: number | null;
}

interface EarSession {
  readonly key: string;
  readonly back: () => void;
  readonly tool: EarToolState;
}

export function createTimingSurfaces(options: TimingSurfaceOptions): TimingSurfaces {
  const { video, menu, earBar } = options;
  let view: TimingMenuView = "main";
  let line: LineSession | null = null;
  let ear: EarSession | null = null;
  let earSignature = "";
  /** The last line the viewer matched in this subtitle: a second one far enough away measures a frame rate. */
  let lastAnchor: { origin: LineOrigin; anchor: RatioAnchor; report: string } | null = null;
  const sameFile = (origin: LineOrigin, active: TimingSnapshot["active"] | undefined) =>
    !!active && active.key === origin.key && active.track === origin.track && active.cues === origin.cues &&
    video.src === origin.src && video.currentSrc === origin.currentSrc && Object.is(video.duration, origin.duration);
  function clearMatches() {
    if (!lastAnchor && !line) return;
    lastAnchor = null;
    if (line) {
      line = null;
      view = "main";
      focusRequest = rowFocus("R_LINE");
    }
    options.renderMenu();
  }
  let focusRequest: (() => HTMLElement | null) | null = null;
  /** The tool's own Pause control asked for the pause that is pending. */
  let pausing = false;
  let seekedSincePause = false;

  const positionMs = () => video.currentTime * 1000;
  const menuButtons = () => Array.from(menu.querySelectorAll<HTMLElement>("button[data-action]"));
  const menuButton = (action: string, value: string) =>
    menuButtons().find((button) => button.dataset.action === action && button.dataset.value === value) ?? null;
  const rowFocus = (id: TimingCopyId) => () => menuButton(TIMING_ROW_ACTION, id);

  // ---- Line picker ----

  function placeLines(session: LineSession, state: TimingState): LineSession {
    if (session.tool.anchorMs === null) return { ...session, start: 0, end: 0, nearest: null, selected: null };
    const range = lineWindow(session.shown, session.tool.anchorMs, handOf(state));
    // No line within the window: the nearest line alone, so there is always something to pick.
    const lonely = range.start === range.end && range.nearest !== null;
    const start = lonely && range.nearest !== null ? range.nearest : range.start;
    const end = Math.min(lonely ? start + 1 : range.end, start + LINE_LIST_MAX_CUES);
    return { ...session, start, end, nearest: range.nearest, selected: range.nearest };
  }

  /** The listed lines the session's search keeps, and the one to mark. */
  function searchedLines(session: LineSession): LineListing {
    const listed: SearchLine[] = [];
    for (let index = session.start; index < session.end; index += 1) {
      const cue = session.shown[index];
      if (cue) listed.push({ index, text: cue.text });
    }
    return lineSearch(listed, session.query, session.selected);
  }

  const searchBox = () => menu.querySelector<HTMLInputElement>(`input[data-action="${TIMING_SEARCH_ACTION}"]`);

  /** The marked line's button, else the search box when a search lists nothing, else the Pause control. */
  const lineFocus = () => () => {
    const session = line;
    const best = session && session.tool.anchorMs !== null ? searchedLines(session).focus : null;
    const target = best === null ? null : menuButton(TIMING_LINE_ACTION, String(best));
    return target ?? searchBox() ?? menuButton(TIMING_PAUSE_ACTION, "pause") ?? menuButtons()[0] ?? null;
  };

  function openLine(): void {
    const snapshot = options.snapshot();
    const active = snapshot?.active;
    if (!snapshot || !active || active.cues.length === 0) return;
    const shown = retimeCues(active.cues, ratioOf(snapshot.state), 0) ?? active.cues;
    // Opened while paused with no seek since the pause, the paused position is the anchor; otherwise the
    // tool waits for a pause and never pauses on its own.
    const tool = openLineTool(video.paused && !seekedSincePause ? "paused" : "playing", positionMs());
    line = placeLines(
      { origin: { key: active.key, track: active.track, cues: active.cues, src: video.src,
        currentSrc: video.currentSrc, duration: video.duration }, shown, tool,
        start: 0, end: 0, nearest: null, query: "", selected: null },
      snapshot.state,
    );
    view = "line";
    focusRequest = lineFocus();
    options.renderMenu();
  }

  function stepLine(event: LineToolEvent): void {
    const snapshot = options.snapshot();
    if (!line || view !== "line" || !snapshot) return;
    line = placeLines({ ...line, tool: lineToolStep(line.tool, event) }, snapshot.state);
    focusRequest = lineFocus();
    options.renderMenu();
  }

  function lineView(): LinePickerView {
    const snapshot = options.snapshot();
    const session = line;
    if (!session || session.tool.anchorMs === null || !snapshot) {
      return {
        title: TIMING_COPY.T_LINE_TITLE,
        waiting: { prompt: TIMING_COPY.T_LINE_PROMPT, pause: TIMING_COPY.T_LINE_PAUSE },
        search: null,
        lines: [],
      };
    }
    const shiftMs = tenthsOf(handOf(snapshot.state)) * 100;
    const listing = searchedLines(session);
    const lines: LineRowView[] = [];
    for (const index of listing.lines) {
      const cue = session.shown[index];
      if (cue) lines.push({ index, time: clock(cue.startMs + shiftMs), text: cue.text, best: index === listing.focus });
    }
    const noMatch = lineSearches(session.query) && lines.length === 0 ? TIMING_COPY.T_LINE_NO_MATCH : "";
    const search = { label: TIMING_COPY.T_LINE_SEARCH, clear: TIMING_COPY.T_LINE_SEARCH_CLEAR, query: session.query, noMatch };
    return { title: TIMING_COPY.T_LINE_TITLE, waiting: null, search, lines };
  }

  /** The line picker's session while it lists lines, or null (another view, or still waiting for a pause). */
  function listedLines(): LineSession | null {
    return view === "line" && line !== null && line.tool.anchorMs !== null && options.snapshot() !== null ? line : null;
  }

  /** The session with LINE_LIST_PAGE more lines on one side, or null when that side is at the file's end. */
  function growLines(session: LineSession, direction: 1 | -1): LineSession | null {
    if (direction < 0 && session.start > 0) {
      const start = Math.max(0, session.start - LINE_LIST_PAGE);
      return { ...session, start, end: Math.min(session.end, start + LINE_LIST_MAX_CUES) };
    }
    if (direction > 0 && session.end < session.shown.length) {
      const end = Math.min(session.shown.length, session.end + LINE_LIST_PAGE);
      return { ...session, start: Math.max(session.start, end - LINE_LIST_MAX_CUES), end };
    }
    return null;
  }

  /** A scroll near either end of the listed lines adds lines on that side. Focus is left where it is (the menu's
   *  redraw restores it without scrolling), and lines added above move the reading place down by their height,
   *  so the list does not jump under the viewer's finger or pointer. */
  const onMenuScroll = () => {
    const session = listedLines();
    // Under a search the list stays as it is: no lines come in past its edges.
    if (!session || lineSearches(session.query)) return;
    const top = menu.scrollTop;
    const height = menu.scrollHeight;
    let grown = session;
    if (top + menu.clientHeight >= height - LINE_SCROLL_EDGE_PX) grown = growLines(grown, 1) ?? grown;
    if (top <= LINE_SCROLL_EDGE_PX) grown = growLines(grown, -1) ?? grown;
    if (grown === session) return;
    line = grown;
    focusRequest = null;
    options.renderMenu();
    if (grown.start < session.start) menu.scrollTop = top + (menu.scrollHeight - height);
  };
  menu.addEventListener("scroll", onMenuScroll);

  // ---- Line search ----

  const isSearchBox = (target: EventTarget | null): target is HTMLInputElement =>
    target instanceof HTMLElement && target.dataset.action === TIMING_SEARCH_ACTION;

  /** A new search redraws only the lines, the status line and the clear control: the box itself stays, with
   *  its caret, its undo and any composition in progress. */
  const onMenuInput = (event: Event) => {
    const session = listedLines();
    if (!session || !isSearchBox(event.target)) return;
    line = { ...session, query: String(event.target.value ?? "") };
    const next = lineView();
    const list = menu.querySelector<HTMLElement>(".pl-line-list");
    const status = menu.querySelector<HTMLElement>(`#${LINE_SEARCH_STATUS_ID}`);
    const clear = menu.querySelector<HTMLButtonElement>(`[data-action="${TIMING_SEARCH_CLEAR_ACTION}"]`);
    if (!list || !status || !clear || !next.search) {
      options.renderMenu();
      return;
    }
    list.innerHTML = lineRowsMarkup(next.lines);
    status.textContent = next.search.noMatch;
    clear.hidden = next.search.query === "";
    clear.disabled = next.search.query === "";
    menu.querySelector<HTMLElement>('[aria-current="true"]')?.scrollIntoView({ block: "nearest" });
  };
  menu.addEventListener("input", onMenuInput);

  /** The viewer's own line as listed now (the match nearest it under a search), else the first listed line. */
  const viewerLine = (session: LineSession): HTMLElement | null => {
    const best = searchedLines(session).focus;
    return (best === null ? null : menuButton(TIMING_LINE_ACTION, String(best))) ??
      menu.querySelector<HTMLElement>(`[data-action="${TIMING_LINE_ACTION}"]`);
  };

  /** A TV app (tvnav marks the page): there OK on a text box raises the TV's own keyboard, so it stays the TV's. */
  const onTv = () => document.documentElement?.classList.contains("tv") === true;

  function escape(): boolean {
    if (ear) {
      const { key, back } = ear;
      closeEar();
      if (options.snapshot()?.active?.key === key) back();
      else options.restoreFocus();
      return true;
    }
    if (view === "main") return false;
    if (clearSearch()) return true;
    focusRequest = rowFocus(view === "line" ? "R_LINE" : "R_RATIO");
    view = "main";
    line = null;
    options.renderMenu();
    return true;
  }

  /** The keys of the box and the lines, so a keyboard or remote is never far from the search:
   *  - Left on any line goes to the box (one press, wherever the line is).
   *  - Down in the box goes to the viewer's line; so does Enter after a search, except on a TV.
   *  - Up in the box adds earlier lines and moves on to the line before the first; never under a search. */
  const onMenuKeydown = (event: KeyboardEvent) => {
    if (event.defaultPrevented || event.isComposing || event.keyCode === 229 || event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return;
    const session = listedLines();
    if (!session) return;
    const target = event.target;
    if (event.key === "ArrowLeft" && target instanceof HTMLElement && target.dataset.action === TIMING_LINE_ACTION) {
      const box = searchBox();
      if (!box) return;
      event.preventDefault();
      box.focus();
      return;
    }
    if (!isSearchBox(target)) return;
    if (event.key === "Escape") {
      if (event.repeat || options.back()) event.preventDefault();
      return;
    }
    const searching = lineSearches(session.query);
    if (event.key === "ArrowDown" || (event.key === "Enter" && searching && !onTv())) {
      const goal = viewerLine(session);
      if (!goal) return;
      event.preventDefault();
      goal.focus();
      return;
    }
    if (event.key !== "ArrowUp" || searching) return;
    const grown = growLines(session, -1);
    if (!grown) return;
    event.preventDefault();
    line = grown;
    const next = session.start - 1;
    focusRequest = () => menuButton(TIMING_LINE_ACTION, String(next));
    options.renderMenu();
  };
  menu.addEventListener("keydown", onMenuKeydown);

  /** The line a keyboard or remote moves to becomes the viewer's own: a search keeps it while it matches. */
  const onMenuFocusIn = (event: Event) => {
    const session = listedLines();
    const target = event.target;
    if (!session || !(target instanceof HTMLElement) || target.dataset.action !== TIMING_LINE_ACTION) return;
    const index = Number(target.dataset.value);
    if (Number.isInteger(index) && index !== session.selected) line = { ...session, selected: index };
  };
  menu.addEventListener("focusin", onMenuFocusIn);

  /** Empties the search: the lines around the pause again, the viewer's line marked, and the box in focus. */
  function clearSearch(): boolean {
    const session = listedLines();
    if (!session || session.query === "") return false;
    line = { ...session, query: "" };
    focusRequest = searchBox;
    options.renderMenu();
    return true;
  }

  function pauseForLine(): void {
    if (!line || line.tool.anchorMs !== null || video.paused) return;
    pausing = true;
    video.pause();
  }

  /** Two matched lines far enough apart measure a frame rate. A table ratio other than the one in effect
   *  is applied with the hand value that lines this line up under it; otherwise only the delay changes. */
  function applyMeasuredRatio(ratio: FrameRatio, here: RatioAnchor, snapshot: TimingSnapshot, origin: LineOrigin): boolean {
    if (ratio.id === ratioOf(snapshot.state)?.id) return false;
    const scaled = retimeCues([{ startMs: here.cueMs, endMs: here.cueMs + 1, text: "" }], ratio, 0);
    if (!scaled) return false;
    const target = toTenths(here.videoMs - scaled[0].startMs);
    if (!(Math.abs(target) <= HAND_MAX_TENTHS)) return false;
    if (!options.act({ type: "chooseRatio", ratioId: ratio.id }, true)) return false;
    const next = options.snapshot();
    if (!next || !sameFile(origin, next.active)) return false;
    const kept = tenthsOf(handOf(next.state));
    if (!options.act({ type: "step", deltaSeconds: (target - kept) / 10 }, true)) return false;
    options.notice(copyText("N_RATIO", { label: ratio.label }));
    return true;
  }

  function pickLine(value: string): void {
    const snapshot = options.snapshot();
    const session = line;
    const index = Number(value);
    if (!session || !snapshot || document.hidden || !video.paused || video.seeking ||
        !sameFile(session.origin, snapshot.active)) return;
    if (!Number.isInteger(index) || index < session.start || index >= session.end) return;
    const anchorMs = session.tool.anchorMs;
    const cue = session.origin.cues[index];
    const shownCue = session.shown[index];
    if (anchorMs === null || !cue || !shownCue || positionMs() !== anchorMs) return;
    const hand = handOf(snapshot.state);
    const pick = linePick(session.tool, shownCue.startMs + tenthsOf(hand) * 100, hand);
    if (!pick) return;
    if ("refused" in pick) {
      options.act({ type: "toolRefused", reason: pick.refused });
      return;
    }
    const here: RatioAnchor = { videoMs: anchorMs - LINE_REACTION_MS, cueMs: cue.startMs };
    const previous = lastAnchor && sameFile(lastAnchor.origin, snapshot.active) ? lastAnchor.anchor : null;
    let report = `Match another line at least ${ANCHOR_MIN_GAP_S / 60} min away to measure drift.`;
    let ratio: FrameRatio | null = null;
    if (previous && Number.isFinite(video.duration) && video.duration > 0) {
      const elapsed = here.videoMs - previous.videoMs, interval = here.cueMs - previous.cueMs;
      if (Math.abs(elapsed) >= ANCHOR_MIN_GAP_S * 1000 && elapsed * interval > 0) {
        const change = Math.abs(elapsed) - Math.abs(interval);
        const direction = change > 0 ? "early" : "late";
        const amount = Math.abs(change) < 50 ? "under 0.05 s" : (Math.abs(change) / 1000).toFixed(1) + " s " + direction;
        report = `Original subtitle drift · ${amount} over ${clock(Math.abs(interval))}.`;
        ratio = ratioFromAnchors(previous, here);
        // A nearby nominal rate can still miss the earlier line by several seconds.
        if (ratio && Math.abs(elapsed - interval * ratio.numerator / ratio.denominator) > ALIGN_MAX_MEDIAN_RESIDUAL_MS) ratio = null;
        if (!ratio && Math.abs(change) > ALIGN_MAX_MEDIAN_RESIDUAL_MS) report += " No reliable frame rate match.";
      }
    }
    if (!ratio || !applyMeasuredRatio(ratio, here, snapshot, session.origin)) {
      if (!sameFile(session.origin, options.snapshot()?.active) ||
          !options.act({ type: "toolDelta", tool: "line", deltaSeconds: (tenthsOf(pick.handSeconds) - tenthsOf(hand)) / 10 }, true)) return;
    }
    if (!sameFile(session.origin, options.snapshot()?.active)) return;
    lastAnchor = { origin: session.origin, anchor: here, report };
    options.closeMenus();
    if (pick.resumes) void video.play().catch(() => undefined);
  }

  // ---- Frame rate list ----

  function ratioMarkup(): string {
    const snapshot = options.snapshot();
    const current = snapshot ? ratioOf(snapshot.state)?.id ?? null : null;
    const rows: TimingRowView[] = [
      { value: "off", label: TIMING_COPY.R_RATIO_OFF, checked: current === null },
      ...FRAME_RATIOS.map((ratio) => ({ value: ratio.id, label: ratio.label, checked: ratio.id === current })),
    ];
    return ratioListMarkup(TIMING_COPY.R_RATIO, rows);
  }

  function chooseRatio(value: string): void {
    const ratioId = value === "off" ? null : frameRatioById(value)?.id;
    if (ratioId === undefined || view !== "ratio") return;
    lastAnchor = null;
    view = "main";
    focusRequest = rowFocus("R_RATIO");
    options.act({ type: "chooseRatio", ratioId });
    options.renderMenu();
  }

  // ---- Ear bar ----

  function renderEar(): void {
    if (!ear) return;
    const next = earView(ear.tool, video.paused);
    const signature = next.buttons.map(button => button.value).join(",");
    const buttons = () => Array.from(earBar.querySelectorAll<HTMLElement>("button[data-action]"));
    if (signature === earSignature) {
      // Announce the next step without moving focus between marks.
      const prompt = earBar.querySelector<HTMLElement>("#pl-earbar-prompt");
      if (prompt && prompt.textContent !== next.prompt) prompt.textContent = next.prompt;
      for (const button of buttons()) {
        const item = next.buttons.find(candidate => candidate.value === button.dataset.value);
        if (!item) continue;
        if (button.textContent !== item.label) button.textContent = item.label;
        if (item.pressed !== null) button.setAttribute("aria-pressed", String(item.pressed));
      }
      return;
    }
    earSignature = signature;
    earBar.innerHTML = earBarMarkup(next);
    buttons()[0]?.focus();
  }

  function openEar(form: "touch" | "remote"): void {
    const active = options.snapshot()?.active;
    if (!active) return;
    ear = { key: active.key, tool: openEarTool(form), back: options.suspendMenu() };
    earSignature = "";
    earBar.hidden = false;
    renderEar();
  }

  function closeEar(): void {
    ear = null;
    earSignature = "";
    earBar.hidden = true;
    earBar.innerHTML = "";
  }

  function applyEarStep(step: EarToolStep, hand: number): void {
    if (!ear) return;
    ear = { ...ear, tool: step.state };
    const result = step.result;
    if (result && "refused" in result) {
      options.act({ type: "toolRefused", reason: result.refused });
      renderEar();
      return;
    }
    if (result) {
      options.act({ type: "toolDelta", tool: "ear", deltaSeconds: (tenthsOf(result.handSeconds) - tenthsOf(hand)) / 10 });
      closeEar();
      options.restoreFocus();
      return;
    }
    renderEar();
  }

  function stepEar(event: EarToolEvent): void {
    const snapshot = options.snapshot();
    if (!ear || !snapshot) return;
    const hand = handOf(snapshot.state);
    applyEarStep(earToolStep(ear.tool, event, hand), hand);
  }

  function pressEar(value: string): void {
    if (!ear) return;
    if (options.snapshot()?.active?.key !== ear.key) {
      closeEar();
      return;
    }
    if (document.hidden || video.seeking) return;
    if (value === "play" && video.paused) {
      options.resume();
    } else if (value === "sound" || value === "subtitle") {
      stepEar({ type: "answer", first: value });
    } else if (!video.paused && (value === "hear" || value === "see" || value === "mark")) {
      stepEar({ type: "press", control: value, atMs: positionMs() });
    }
  }

  // ---- Playback events ----

  const onPause = () => {
    const by = pausing ? "toolControl" : "viewer";
    pausing = false;
    seekedSincePause = false;
    stepLine({ type: "pause", positionMs: positionMs(), by });
    stepEar({ type: "pause", positionMs: positionMs() });
  };
  const onPlay = () => {
    pausing = false;
    stepLine({ type: "play" });
    renderEar();
  };
  const onSeeking = () => {
    seekedSincePause = true;
    stepLine({ type: "seek", positionMs: positionMs() });
    stepEar({ type: "seek", positionMs: positionMs() });
  };
  video.addEventListener("pause", onPause);
  video.addEventListener("play", onPlay);
  video.addEventListener("seeking", onSeeking);

  // ---- Rows of the Timing group ----

  function chooseRow(value: string, byPointer: boolean): void {
    if (!isCopyId(value)) return;
    if (value !== "R_LINE" && value !== "R_RATIO") lastAnchor = null;
    const delta = STEP_DELTAS[value];
    if (delta !== undefined) {
      options.act({ type: "step", deltaSeconds: delta });
      options.renderMenu();
      return;
    }
    switch (value) {
      case "R_BACK_AUTO":
      case "R_REMOVE_HAND":
        options.act({ type: "backToAutomatic" });
        options.renderMenu();
        return;
      case "R_USE_ORIGINAL":
        options.act({ type: "useOriginal" });
        options.renderMenu();
        return;
      case "R_LINE":
        openLine();
        return;
      case "R_TAP":
        // A pointer or touch gets the two buttons; a keyboard or a TV remote gets the single Mark control.
        openEar(byPointer ? "touch" : "remote");
        return;
      case "R_RATIO":
        if (!options.snapshot()?.active) return;
        view = "ratio";
        focusRequest = () => menu.querySelector<HTMLElement>('[aria-checked="true"]') ?? menuButtons()[0] ?? null;
        options.renderMenu();
        return;
      default:
        return;
    }
  }

  function sync(): boolean {
    const active = options.snapshot()?.active;
    const key = active?.key ?? null;
    if (lastAnchor && !sameFile(lastAnchor.origin, active)) lastAnchor = null;
    if (ear && ear.key !== key) {
      closeEar();
      options.restoreFocus();
    }
    if (view === "main" || (key !== null && (line === null || sameFile(line.origin, active)))) return false;
    view = "main";
    line = null;
    return true;
  }

  return {
    view: () => view,
    groupMarkup(subtitleShowing: boolean): string {
      const snapshot = options.snapshot();
      const group = timingGroupView(snapshot, subtitleShowing);
      if (!group) return "";
      if (!snapshot?.active?.cues.length || video.duration < ANCHOR_MIN_GAP_S || !Number.isFinite(video.duration)) {
        return timingGroupMarkup(group);
      }
      if (lastAnchor && !sameFile(lastAnchor.origin, snapshot.active)) lastAnchor = null;
      const detail = lastAnchor?.report ?? `For drift, match two lines at least ${ANCHOR_MIN_GAP_S / 60} min apart.`;
      return timingGroupMarkup({ ...group, status: [...group.status, detail + " Line matches apply to this video only."] });
    },
    viewMarkup(): string {
      return view === "line" ? linePickerMarkup(lineView()) : view === "ratio" ? ratioMarkup() : "";
    },
    afterRender(): boolean {
      const request = focusRequest;
      focusRequest = null;
      const target = request?.() ?? null;
      target?.focus();
      return target !== null;
    },
    click(action: string, value: string, byPointer: boolean): boolean {
      switch (action) {
        case TIMING_ROW_ACTION:
          chooseRow(value, byPointer);
          return true;
        case TIMING_RATIO_ACTION:
          chooseRatio(value);
          return true;
        case TIMING_LINE_ACTION:
          pickLine(value);
          return true;
        case TIMING_PAUSE_ACTION:
          pauseForLine();
          return true;
        case TIMING_EAR_ACTION:
          pressEar(value);
          return true;
        case TIMING_SEARCH_ACTION:
          return true;
        case TIMING_SEARCH_CLEAR_ACTION:
          clearSearch();
          return true;
        default:
          return false;
      }
    },
    escape,
    extendLines(direction: 1 | -1): boolean {
      const session = listedLines();
      if (!session) return false;
      // Up past the first line is always the search box, one press away however far into the file the list
      // starts; Up from the box adds the earlier lines (onMenuKeydown).
      if (direction < 0) {
        const box = searchBox();
        box?.focus();
        return box !== null;
      }
      // No lines come in under a search.
      const grown = lineSearches(session.query) ? null : growLines(session, direction);
      if (!grown) return false;
      line = grown;
      const next = session.end;
      focusRequest = () => menuButton(TIMING_LINE_ACTION, String(next));
      options.renderMenu();
      return true;
    },
    earOpen: () => ear !== null,
    moveEarFocus(direction: 1 | -1): boolean {
      if (!ear) return false;
      const buttons = Array.from(earBar.querySelectorAll<HTMLElement>("button[data-action]"));
      if (buttons.length === 0) return false;
      const at = buttons.findIndex((button) => button === document.activeElement);
      const next = at < 0 ? 0 : (at + direction + buttons.length) % buttons.length;
      buttons[next]?.focus();
      return true;
    },
    closeEar,
    menuClosed(): void {
      view = "main";
      line = null;
      focusRequest = null;
    },
    sync, clearMatches,
    setStatus(next: string): void {
      if (sync()) {
        options.renderMenu();
        return;
      }
      const status = menu.querySelector<HTMLElement>("#pl-timing-status");
      if (status) status.textContent = next;
    },
    dispose(): void {
      menu.removeEventListener("scroll", onMenuScroll);
      menu.removeEventListener("input", onMenuInput);
      menu.removeEventListener("keydown", onMenuKeydown);
      menu.removeEventListener("focusin", onMenuFocusIn);
      video.removeEventListener("pause", onPause);
      video.removeEventListener("play", onPlay);
      video.removeEventListener("seeking", onSeeking);
      closeEar();
    },
  };
}
