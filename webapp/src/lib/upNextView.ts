import { setText } from "./domText";
import { nearCredits } from "./nextEpisodeTiming";
import type { UpNext } from "./upNext";

interface Clock {
  position: number;
  duration: number;
  paused: boolean;
  rate?: number;
  credits?: boolean;
  ended?: boolean;
  interrupted?: boolean;
  failureSeconds?: number;
}

interface Actions {
  clock(confirm: boolean): Clock | null;
  hold(keepWarm?: boolean): void;
  restore(): void;
  advance(choose: boolean): void;
  retry?(): boolean;
  cancelFailureTimer?(): void;
  sourcesOnly?: boolean;
  desktop?: boolean;
}

/** Presentation only. The player owns all automatic navigation. */
export function mountUpNext(host: HTMLElement, model: UpNext, actions: Actions) {
  const root = document.createElement("section");
  root.id = "up-next";
  root.className = "up-next-card";
  root.hidden = true;
  root.setAttribute("aria-label", "Up next");
  root.innerHTML = `
    <div class="up-next-preview">
      <img id="up-next-art" alt="" referrerpolicy="no-referrer" hidden>
      <div class="up-next-copy">
        <div class="up-next-line"><strong id="up-next-code"></strong>
          <span id="up-next-status" role="status"></span>
          <span id="up-next-time" role="timer" aria-live="off" hidden></span></div>
        <strong id="up-next-title" hidden></strong>
        <span id="up-next-description" hidden></span>
      </div>
    </div>
    <div class="up-next-actions">
      <button type="button" id="up-next-stay" aria-keyshortcuts="Escape">Watch credits</button>
      <button type="button" id="up-next-source">Choose source</button>
      <button type="button" id="up-next-play" aria-keyshortcuts="N">Play next</button>
      <button type="button" id="up-next-cancel" hidden>Stay here</button>
    </div>`;
  host.appendChild(root);
  const el = (name: string) => root.querySelector<HTMLElement>("#up-next-" + name)!;
  const art = el("art"), code = el("code"), title = el("title"), description = el("description");
  const status = el("status"), time = el("time"), stay = el("stay"), source = el("source"), play = el("play");
  const cancel = el("cancel");
  const buttons = [stay, source, play, cancel];
  let held = false, dismissed = false, disposed = false, retry = false;

  function clear() {
    if (root.hidden) return false;
    const focused = root.contains(document.activeElement);
    root.hidden = true;
    art.removeAttribute("src");
    art.hidden = true;
    for (const node of [code, title, description, status, time]) setText(node, "");
    if (!disposed && focused) actions.restore();
    return false;
  }
  art.addEventListener("error", () => { art.hidden = true; });

  function refresh(confirm = false): boolean {
    const clock = !disposed && !dismissed && root.isConnected && actions.clock(confirm);
    if (!clock || !Number.isFinite(clock.position) || !Number.isFinite(clock.duration) || clock.duration <= 0 ||
        clock.position < 0 || (!clock.interrupted && clock.position === 0) || clock.position > clock.duration + 0.25 ||
        (!clock.interrupted && !clock.ended && !clock.credits && !nearCredits(clock.position, clock.duration))) return clear();
    const early = clock.interrupted || (clock.ended && clock.position + 0.25 < clock.duration);
    const next = model.read();
    // This clock already belongs to the mounted file. Losing the next episode
    // can withdraw its artwork and actions without taking away this file's Retry.
    if (!next && !(clock.interrupted && actions.retry && !actions.sourcesOnly)) return clear();
    const card = next ?? { code: "", compact: true, autoplay: false, countdown: false };
    if (clock.ended && !early && card.autoplay && !held) return clear();
    if (!next && (document.activeElement === source || document.activeElement === play)) stay.focus();
    source.hidden = play.hidden = !next;
    const auto = card.autoplay && !held && !early;
    const rate = clock.rate && Number.isFinite(clock.rate) && clock.rate > 0 ? clock.rate : 1;
    const remaining = Math.ceil((clock.duration - clock.position) / rate);
    root.classList.toggle("compact", card.compact);
    setText(code, next ? "Up next · " + card.code : "Playback stopped");
    setText(title, card.title ?? "");
    title.hidden = !card.title;
    setText(description, card.description ?? "");
    description.hidden = !card.description;
    if (art.getAttribute("src") !== (card.artwork ?? null)) {
      art.hidden = !card.artwork;
      if (card.artwork) art.setAttribute("src", card.artwork);
      else art.removeAttribute("src");
    }
    retry = !!early && !!actions.retry;
    const retryLabel = actions.sourcesOnly ? "Sources" : "Retry this episode";
    setText(stay, retry ? retryLabel : clock.ended ? "Dismiss" : "Watch credits");
    if (retry) stay.removeAttribute("aria-keyshortcuts");
    else if (!stay.hasAttribute("aria-keyshortcuts")) stay.setAttribute("aria-keyshortcuts", "Escape");
    setText(source, early ? "Next sources" : "Choose source");
    const countdown = early && card.autoplay && card.countdown && !held && clock.failureSeconds;
    if (!countdown && document.activeElement === cancel) stay.focus();
    cancel.hidden = !countdown;
    setText(time, countdown ? countdown + "s" : auto && card.countdown && remaining > 0 ? remaining + "s" : "");
    time.hidden = !time.textContent;
    root.hidden = false;
    setText(status, countdown ? "Source ended early. Next in" : early ? "Source ended early" :
      !auto ? "Autoplay off" : clock.paused ? "Autoplay paused" :
      actions.desktop ? "Sources open at end" : "Autoplay at end");
    return true;
  }

  function dismiss() {
    if (root.hidden || !refresh(true)) return false;
    dismissed = true;
    actions.hold();
    clear();
    return true;
  }
  // A press can straddle EOF. Lock out automatic navigation immediately, but
  // a cancelled pointer gesture must never start a lookup or play anything.
  function hold(keepWarm: boolean) {
    if (held || root.hidden || !refresh(true)) return;
    held = true;
    actions.hold(keepWarm);
    refresh();
  }
  function activate(button: HTMLElement) {
    if (button.hidden) return false;
    if (button === cancel) { actions.cancelFailureTimer?.(); return true; }
    if (button === stay && !retry) return dismiss();
    if (root.hidden || !refresh(true) || button.hidden) return false;
    if (button === stay) {
      if (!retry) return false;
      if (actions.retry?.()) {
        dismissed = true;
        clear();
      }
      return true;
    }
    dismissed = true;
    actions.advance(button === source);
    clear();
    return true;
  }
  for (const button of buttons) {
    button.addEventListener("pointerdown", event => {
      if (button === cancel || !event.isPrimary || event.button !== 0) return;
      if (button !== stay) hold(button === play);
      else if (!retry && dismiss()) event.preventDefault();
    });
    button.addEventListener("click", () => activate(button));
  }

  function key(event: KeyboardEvent, enter: boolean) {
    if (root.hidden || event.isComposing || event.ctrlKey || event.metaKey || event.altKey || event.shiftKey) return false;
    const button = event.target instanceof HTMLElement ? event.target : null;
    const index = button ? buttons.indexOf(button) : -1;
    if (enter && event.key === "ArrowUp") stay.focus();
    else if (index < 0 || !button) return false;
    else if (event.key === "ArrowDown") actions.restore();
    else if (event.key === "ArrowLeft" || event.key === "ArrowRight") buttons[index + (event.key === "ArrowRight" ? 1 : -1)]?.focus();
    else if (event.key === "Enter" || event.key === "Select" || event.key === " ") {
      if (!event.repeat) activate(button);
    } else return false;
    return true;
  }
  return {
    root, buttons, refresh, dismiss, key, clear,
    retryFailed() { if (retry) dismissed = false; },
    held: () => held && !dismissed,
    visible: () => !root.hidden,
    dispose() { disposed = true; clear(); },
  };
}
