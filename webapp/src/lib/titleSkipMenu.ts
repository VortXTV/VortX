import { setText } from "./domText";
import type { SkipSegment } from "./playerControls";
import { formatMediaTime } from "./playerTimeLabel";
import { onProfilesChange } from "./profiles";
import { skipLabel } from "./skip";
import { inheritedSkips, skipKinds, skipModes, titleSkipStore, type TitleSkips, type TitleSkipTarget } from "./titleSkip";
import { onSessionAuthority } from "./vault";
import { viewerStorageChanged } from "./viewerLocal";

const names = { intro: "Intro", recap: "Recap", credits: "Credits" };
const modes = { inherit: "Inherit", auto: "Auto", ask: "Ask", never: "Never" };
type Timing = {
  segments(): readonly SkipSegment[];
  active(): SkipSegment | null;
  skip(pressed: SkipSegment): void;
  changed(): void;
  closed?(): void;
};

function preview(segment: SkipSegment | undefined, strict: boolean) {
  if (!segment) return "No timing on this file.";
  const range = formatMediaTime(segment.start) + "–" + formatMediaTime(segment.end) + " · ";
  if (segment.agreement === "conflict") return range + "Timings disagree. Manual only.";
  if (segment.manualOnly) return range + "Manual only.";
  if (segment.agreement === "agreed") return range + "Chapter and estimate agree.";
  return range + (strict ? "Needs a second matching source. Manual only." : "File chapter.");
}

/** A player without verified timing can edit the same title policy but cannot authorise a seek. */
export function mountTitleSkips(menu: HTMLElement, target: TitleSkipTarget, current: () => boolean, timing?: Timing) {
  let disposed = false;
  const store = titleSkipStore(target, () => !disposed && menu.isConnected && current());
  if (!store) return;
  const root = document.createElement("div");
  root.className = "pl-title-skips";
  root.hidden = true;
  const label = "Skip settings for this " + (target.type === "series" ? "series" : "film");
  const button = (id: string, text: string, role = "menuitem", attrs = "") =>
    `<button type="button" class="pl-menu-item" role="${role}" data-title-skip="${id}" ${attrs}>${text}</button>`;
  const expander = (id: string, text: string, description?: string) =>
    button(id, text, "menuitem", `aria-controls="skip-${id}" aria-expanded="false"` +
      (description ? ` aria-describedby="${description}"` : ""));
  root.innerHTML = expander("open", label) +
    `<div id="skip-open" role="group" aria-label="${label}" hidden>
      ${button("now", "", "menuitem", "hidden")}
      <div class="pl-menu-empty">On this device for your profile. Inherit follows Playback. Auto uses its countdown, or 5 seconds if off. Ask shows a button. Never leaves only manual skipping here.</div>
      <div data-title-skip="choices">
        ${skipKinds.map(kind => expander(kind, names[kind], "skip-note-" + kind) +
          `<div id="skip-${kind}" role="group" aria-label="${names[kind]}" hidden>
            ${skipModes.map(mode => button(kind + "-" + mode, modes[mode], "menuitemradio")).join("")}
          </div>
          <div class="pl-menu-empty" id="skip-note-${kind}" data-title-skip="${kind}-note"></div>` +
          button(kind + "-prompt", "Show " + kind + " prompt", "menuitemcheckbox")).join("")}
        ${button("agreement", "Require agreement", "menuitemcheckbox", 'aria-describedby="skip-agreement-help"')}
        <div class="pl-menu-empty" id="skip-agreement-help">Auto needs a file chapter. Require agreement also needs an estimate for this edition within 2 seconds at both ends. A conflict always keeps the skip manual. Hiding a prompt keeps the countdown and Cancel.</div>
        ${button("reset", "Reset this " + (target.type === "series" ? "series" : "film"))}
      </div>
      ${expander("forget", "Forget all title skip settings…")}
      <div id="skip-forget" role="group" aria-label="Forget title skip settings" hidden>
        <div class="pl-menu-empty">Remove every film and series skip setting for this profile on this device?</div>
        ${button("cancel", "Keep settings")}${button("confirm", "Forget all title skip settings")}
      </div>
      <div class="pl-menu-empty" data-title-skip="status" role="status" aria-live="polite"></div>
    </div>`;
  menu.insertBefore(root, menu.querySelector("#pl-menu-choices"));
  const get = (key: string) => root.querySelector<HTMLElement>(`[data-title-skip="${key}"]`)!;
  const body = root.querySelector<HTMLElement>("#skip-open")!;
  const note = (message: string) => setText(get("status"), message);
  let choice: TitleSkips | null = null, previous = "", expanded = "";
  let pressed: SkipSegment | null = null, held: SkipSegment | null = null;
  const now = get("now");
  now.addEventListener("pointerdown", event => {
    held = event.isPrimary && event.button === 0 && !now.closest("[hidden], [inert]") ? pressed : null;
  });
  now.addEventListener("pointercancel", () => { held = null; });
  function expand(id: string, open: boolean) {
    root.querySelector<HTMLElement>("#skip-" + id)!.hidden = !open;
    get(id).setAttribute("aria-expanded", String(open));
  }
  function collapse(focus = false) {
    if (expanded) {
      expand(expanded, false);
      if (focus) get(expanded).focus();
      expanded = "";
    }
  }
  function close() {
    if (!body.hidden) timing?.closed?.();
    held = pressed = null;
    collapse();
    expand("open", false);
    note("");
    previous = "";
  }
  function back() {
    if (menu.hidden || root.hidden || body.hidden) return false;
    if (expanded) collapse(true);
    else { close(); get("open").focus(); }
    return true;
  }
  function refresh() {
    if (disposed) return null;
    const snapshot = store!.read();
    root.hidden = !snapshot;
    choice = snapshot?.policy ?? null;
    if (!snapshot) { close(); return null; }
    if (body.hidden || menu.hidden) return choice;
    const active = timing?.active();
    pressed = active && active.kind !== "preview" ? active : null;
    if (pressed !== held) held = null;
    const spans = timing?.segments();
    const notes = skipKinds.map(kind => spans ? preview(pressed?.kind === kind ? pressed :
      spans.find(segment => segment.kind === kind), !!choice?.agreement) : "Timing unavailable in this player.");
    const shown = JSON.stringify([snapshot, notes, pressed?.kind]);
    if (shown === previous) return choice;
    previous = shown;
    if (!pressed && document.activeElement === now) get("open").focus();
    now.hidden = !pressed;
    setText(now, pressed ? skipLabel(pressed.kind) + " now" : "");
    get("forget").hidden = !snapshot.any;
    get("choices").hidden = !choice;
    if (!choice) {
      note("These settings could not be read. Forget them to start again.");
      return null;
    }
    for (const [i, kind] of skipKinds.entries()) {
      setText(get(kind), names[kind] + " · " + modes[choice[kind]]);
      setText(get(kind + "-note"), notes[i]);
      for (const mode of skipModes) get(kind + "-" + mode).setAttribute("aria-checked", String(choice[kind] === mode));
      const prompt = get(kind + "-prompt");
      prompt.setAttribute("aria-checked", String(choice.prompts[kind]));
      setText(prompt, names[kind] + " prompt · " + (choice.prompts[kind] ? "On" : "Off"));
      prompt.hidden = choice[kind] === "never";
    }
    get("reset").hidden = !snapshot.saved;
    get("agreement").setAttribute("aria-checked", String(choice.agreement));
    setText(get("agreement"), "Require agreement · " + (choice.agreement ? "On" : "Off"));
    return choice;
  }
  function save(next: TitleSkips | "forget", message: string) {
    const saved = store!.save(next);
    collapse(true);
    refresh();
    if (!root.hidden) {
      note(saved ? message : "Could not save. Check storage or reopen settings if they changed elsewhere.");
      if (document.activeElement?.closest("[hidden]") || !root.contains(document.activeElement)) get("open").focus();
    }
    if (saved) timing?.changed();
  }
  function click(event: Event) {
    const target = (event.target as HTMLElement).closest<HTMLElement>("button[data-title-skip]");
    if (disposed || document.hidden || !target || !root.contains(target) || target.closest("[hidden]")) return;
    const action = target.dataset.titleSkip!;
    if (action === "open") {
      if (!body.hidden) close();
      else { expand("open", true); refresh(); }
      return;
    }
    if (action === "now") {
      // Keyboard, controller and assistive clicks have no pointer press.
      const allowed = !(event as MouseEvent).detail || held === pressed;
      held = null;
      if (allowed && pressed) timing?.skip(pressed);
      return;
    }
    if (action === "cancel") { collapse(true); return; }
    if (action === "confirm" && expanded === "forget") return save("forget", "Title skip settings forgotten.");
    if (action === "forget" || skipKinds.some(k => k === action)) {
      if (expanded === action) { collapse(true); return; }
      collapse();
      expanded = action;
      expand(action, true);
      const selected = root.querySelector<HTMLElement>("#skip-" + action + ' [aria-checked="true"]');
      (selected ?? get("cancel")).focus();
      return;
    }
    if (!choice) return;
    if (action === "reset") return save(inheritedSkips, "Playback defaults restored.");
    if (action === "agreement") return save({ ...choice, agreement: !choice.agreement }, "Agreement setting saved.");
    for (const kind of skipKinds) {
      if (action === kind + "-prompt") {
        return save({ ...choice, prompts: { ...choice.prompts, [kind]: !choice.prompts[kind] } }, names[kind] + " prompt saved.");
      }
      const mode = skipModes.find(mode => action === kind + "-" + mode);
      if (mode && expanded === kind) return save({ ...choice, [kind]: mode }, names[kind] + " · " + modes[mode]);
    }
  }
  function changed() {
    close();
    refresh();
    timing?.changed();
  }
  function storage(event: StorageEvent) {
    if (event.key === store!.key || viewerStorageChanged(event)) changed();
  }
  const offSession = onSessionAuthority(changed);
  const offProfile = onProfilesChange(changed);
  window.addEventListener("storage", storage);
  root.addEventListener("click", click);
  return { refresh, back, close, authorised: () => !!store.read(), dispose() {
    if (disposed) return;
    disposed = true;
    offSession();
    offProfile();
    window.removeEventListener("storage", storage);
    root.removeEventListener("click", click);
    root.remove();
  } };
}
