import { setText } from "./domText";
import { formatMediaTime } from "./playerTimeLabel";

type ReplayAction = "a" | "b" | "clear" | "captions" | "mute" | "rewind" | "frame";

export interface ReplayState {
  a?: number;
  b?: number;
  marks: boolean;
  frame: boolean;
  captions?: boolean;
  onMute?: boolean;
  onRewind?: boolean;
  busy?: boolean;
}

/** One disclosure within More. Keep the buttons mounted so the remote and screen reader
 *  can stay on the same row while the media clock or track availability changes. */
export function replayMenu(menu: HTMLElement, current: () => boolean, act: (action: ReplayAction) => void) {
  const root = document.createElement("div");
  root.hidden = true;
  const row = (key: ReplayAction, label: string, detail = "") =>
    `<button type="button" class="pl-menu-item pl-menu-two" data-replay="${key}" role="${key === "mute" || key === "rewind" ? "menuitemcheckbox" : "menuitem"}">${label}` +
    (detail ? `<span class="pl-menu-detail">${detail}</span>` : "") + "</button>";
  root.innerHTML = `<button type="button" class="pl-menu-item pl-menu-two" role="menuitem" data-replay="tools"
      aria-controls="pl-replay-options" aria-expanded="false">Replay tools<span class="pl-menu-detail" aria-live="polite" aria-atomic="true"></span></button>
    <div id="pl-replay-options" role="group" aria-label="Replay tools" hidden>
      ${row("a", "Set A · Start")}
      ${row("b", "Set B · Repeat from A", "Choose a point at least 2 seconds after A.")}
      ${row("clear", "Clear A–B")}
      ${row("captions", "Replay with subtitles", "Go back 10 seconds with temporary subtitles.")}
      ${row("rewind", "Subtitles on rewind", "Go back 1–30 seconds to show subtitles until you catch up. Saved for you on this device.")}
      ${row("mute", "Subtitles when muted", "For this viewing only.")}
      ${row("frame", "Next frame")}
      <div class="pl-menu-empty" role="status" data-replay-status hidden></div>
    </div>`;
  menu.insertBefore(root, menu.querySelector("#pl-menu-choices"));
  const button = (key: string) => root.querySelector<HTMLButtonElement>(`[data-replay="${key}"]`)!;
  const tools = button("tools"), detail = tools.querySelector<HTMLElement>("span")!;
  const options = root.querySelector<HTMLElement>("#pl-replay-options")!;
  const status = root.querySelector<HTMLElement>("[data-replay-status]")!;
  const buttons = { a: button("a"), b: button("b"), clear: button("clear"), captions: button("captions"),
    mute: button("mute"), rewind: button("rewind"), frame: button("frame") };
  const notice = (message: string) => {
    status.hidden = !message;
    setText(status, message);
  };
  const click = (event: Event) => {
    const target = (event.target as HTMLElement).closest<HTMLButtonElement>("button");
    if (!target || !root.contains(target) || !root.isConnected || target.closest("[hidden]") ||
        target.disabled || target.getAttribute("aria-disabled") === "true" || document.hidden || !current()) return;
    notice("");
    if (target === tools) {
      options.hidden = !options.hidden;
      tools.setAttribute("aria-expanded", String(!options.hidden));
      return;
    }
    const action = target.dataset.replay as ReplayAction;
    if (buttons[action] === target) act(action);
  };
  root.addEventListener("click", click);
  let last = "";
  const render = (state: ReplayState | null) => {
    const key = JSON.stringify(state);
    if (key === last) return;
    last = key;
    const focused = document.activeElement;
    const inside = !!focused && root.contains(focused);
    root.hidden = !state;
    if (!state) {
      if (inside && !menu.hidden) Array.from(menu.querySelectorAll<HTMLButtonElement>("button:not([disabled])"))
        .find(button => !button.closest("[hidden]"))?.focus();
      return;
    }
    const { a, b } = state;
    setText(detail, a === undefined ? "" : "A " + formatMediaTime(a) + (b === undefined ? "" : " · B " + formatMediaTime(b)));
    buttons.a.hidden = !state.marks;
    buttons.b.hidden = !state.marks || a === undefined;
    buttons.clear.hidden = a === undefined;
    buttons.captions.hidden = !state.captions;
    buttons.mute.hidden = state.onMute === undefined;
    buttons.mute.setAttribute("aria-checked", String(!!state.onMute));
    buttons.rewind.hidden = state.onRewind === undefined;
    buttons.rewind.setAttribute("aria-checked", String(!!state.onRewind));
    buttons.rewind.classList.toggle("is-active", !!state.onRewind);
    buttons.frame.hidden = !state.frame;
    for (const button of Object.values(buttons)) {
      if (state.busy && button !== buttons.clear) button.setAttribute("aria-disabled", "true");
      else button.removeAttribute("aria-disabled");
    }
    if (inside && !menu.hidden && focused.closest("[hidden]")) tools.focus();
  };
  return { render, notice, dispose() { root.removeEventListener("click", click); root.remove(); } };
}
