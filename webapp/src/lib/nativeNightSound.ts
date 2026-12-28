import { soundLimit, soundSession, type PlaybackSound } from "./nightSound";
import type { viewerLocal } from "./viewerLocal";

/** Only the desktop shell that negotiated sound can supply this session-bound writer. */
export function nativeNightSound(host: HTMLElement, viewer: NonNullable<ReturnType<typeof viewerLocal>>,
  launch: PlaybackSound, apply: (sound: PlaybackSound) => Promise<boolean>, owns: () => boolean) {
  const panel = host.querySelector<HTMLElement>("[data-native-sound]")!;
  panel.innerHTML = `<div class="pl-menu-h">Night sound</div>
    <div class="pl-menu-detail" role="status"></div>
    <button type="button" class="pl-menu-item" role="menuitemradio" data-native-night="auto">Follow schedule</button>
    <button type="button" class="pl-menu-item" role="menuitemradio" data-native-night="on">On for this video</button>
    <button type="button" class="pl-menu-item" role="menuitemradio" data-native-night="off">Off for this video</button>`;
  const status = panel.querySelector<HTMLElement>('[role="status"]')!;
  const buttons = panel.querySelectorAll<HTMLButtonElement>("[data-native-night]");
  let applied: PlaybackSound | undefined = launch, pending = false;
  let retry: ReturnType<typeof setTimeout> | undefined;
  const session = soundSession(viewer, () => void update());
  const current = () => owns() && session.current() && panel.isConnected;
  function paint(message: string) {
    for (const button of buttons) {
      const checked = button.dataset.nativeNight === session.choice();
      button.setAttribute("aria-checked", String(checked));
      button.classList.toggle("is-active", checked);
    }
    status.textContent = message;
  }
  async function update(attempt = 0) {
    clearTimeout(retry);
    if (!current() || pending) return;
    // A new codec list takes effect on the next file. Never reopen the receiver to change volume.
    const state = { ...session.state(), codecs: launch.codecs };
    if (!applied || applied.ceiling !== state.ceiling || applied.night !== state.night) {
      pending = true;
      paint("Updating player limit…");
      const accepted = await apply(state).catch(() => false);
      pending = false;
      if (!current()) return;
      // A missing reply can mean the mixer changed and readback failed.
      // Even a return to the last known value now needs a fresh receipt.
      applied = accepted ? state : undefined;
      const latest = session.state();
      if (latest.ceiling !== state.ceiling || latest.night !== state.night) { void update(); return; }
      if (!applied) {
        // A file may still be loading when a boundary falls. Never queue
        // multiple writes or wait a full minute to reapply a missed reduction.
        if (attempt >= 2) return paint("Could not confirm the player limit. Choose again to retry.");
        retry = setTimeout(() => void update(attempt + 1), 500 * (attempt + 1));
        return paint("Player limit unconfirmed. Retrying…");
      }
    }
    paint((applied.night ? "On" : "Off") + " · Player limit " + Math.round(soundLimit(applied) * 100) +
      "% for decoded audio. Encoded audio uses receiver volume. See Playback info for output details.");
  }
  for (const button of buttons) button.addEventListener("click", () => {
    if (current() && !document.hidden && !button.closest("[hidden]")) session.choose(button.dataset.nativeNight!);
  });
  panel.hidden = !current();
  void update();
  return { refresh: session.refresh, dispose() { clearTimeout(retry); session.dispose(); panel.hidden = true; } };
}
