import { canAdjustVolume } from "../lib/playerVolume";
import { nativeSoundAvailable } from "../lib/desktop";
import { soundCodecs, soundSettings, type SoundSettings } from "../lib/nightSound";
import type { viewerLocal } from "../lib/viewerLocal";

type Row = (name: string, control: string, description?: string) => string;
type Toggle = (action: string, checked: boolean, locked: boolean, label: string, category?: string) => string;

export function soundControls(viewer: ReturnType<typeof viewerLocal>, row: Row, toggle: Toggle) {
  let editor = soundSettings(viewer);
  if (!editor) return;
  const native = nativeSoundAvailable(), browser = canAdjustVolume();
  if (!native && !browser) return;
  // TV OK activates a focused button. A scripted click cannot open a native picker reliably.
  const tv = document.documentElement?.classList.contains("tv");
  const select = (key: string, label: string, count: number, step = 1) => tv ?
    `<div class="stepper" role="group" aria-label="${label}">
       <button type="button" class="stepper-btn" data-action="sound-${key}" data-dir="-1" data-sound-step aria-label="Decrease ${label}">−</button>
       <span class="stepper-value" data-sound-value="sound-${key}" aria-live="polite"></span>
       <button type="button" class="stepper-btn" data-action="sound-${key}" data-dir="1" data-sound-step aria-label="Increase ${label}">+</button>
     </div>` :
    `<select class="settings-select" data-select="sound-${key}" aria-label="${label}">` +
    Array.from({ length: count }, (_, i) => {
      const n = step === 1 ? i : (i + 1) * step;
      return `<option value="${n}">${step === 1 ? String(n).padStart(2, "0") : n + "%"}</option>`;
    }).join("") + "</select>";
  const time = (key: string, label: string) => row(label, select(key, label + " hour", 24) +
    '<span aria-hidden="true">:</span>' + select(key + "-minute", label + " minute", 60), "Local time · 24-hour clock");
  const html = row("Player volume limit", select("ceiling", "Player volume limit", 20, 5),
    (browser ? "Limits playback on this device." : "Only for native playback.") + " Device and receiver volume stay separate.") +
    row("Schedule night sound", toggle("toggle-night-sound", editor.value.enabled, false, "Schedule night sound"),
      "Limit the player to 50% or your lower limit. You can override the schedule for one video.") +
    time("start", "Night sound starts") + time("end", "Night sound ends") +
    '<p class="settings-footer" role="status" data-sound-status></p>' +
    (native ? soundCodecs.map((name, i) => {
      const title = name + " to receiver";
      return row(title, toggle("sound-codec", !!(editor!.value.codecs & (1 << i)), false, title, String(i)),
        i === 0 ? "Native player only. Enable formats your receiver supports. Encoded audio bypasses the player limit and night sound. Check Playback info for the current output." : undefined);
    }).join("") : "");
  function wire(host: HTMLElement) {
    const status = host.querySelector<HTMLElement>("[data-sound-status]")!;
    const buttons = host.querySelectorAll<HTMLButtonElement>('[data-action="toggle-night-sound"],[data-action="sound-codec"]');
    const selects = host.querySelectorAll<HTMLSelectElement>('select[data-select]');
    const fields = [...selects].filter(field => field.dataset.select?.startsWith("sound-"));
    const steps = host.querySelectorAll<HTMLButtonElement>("[data-sound-step]");
    const labels = host.querySelectorAll<HTMLElement>("[data-sound-value]");
    const values: Record<string, number> = {};
    function paint(error = "") {
      if (!editor?.current()) {
        for (const field of [...buttons, ...fields, ...steps]) field.disabled = true;
        status.textContent = "Reopen Settings to adjust this profile’s sound.";
        return;
      }
      const { enabled, start, end, ceiling, codecs } = editor.value;
      Object.assign(values, { "sound-ceiling": ceiling, "sound-start": Math.floor(start / 60),
        "sound-start-minute": start % 60, "sound-end": Math.floor(end / 60), "sound-end-minute": end % 60 });
      for (const field of fields) field.value = String(values[field.dataset.select!]);
      for (const label of labels) {
        const key = label.dataset.soundValue!;
        label.textContent = key === "sound-ceiling" ? ceiling + "%" : String(values[key]).padStart(2, "0");
      }
      for (const step of steps) if (step.dataset.action === "sound-ceiling")
        step.setAttribute("aria-disabled", String(ceiling === (step.dataset.dir === "1" ? 100 : 5)));
      for (const button of buttons) {
        const on = button.dataset.category === undefined ? enabled : !!(codecs & (1 << Number(button.dataset.category)));
        button.setAttribute("aria-checked", String(on));
        button.classList.toggle("on", on);
      }
      status.textContent = error || (!enabled ? "Schedule off." : start === end ? "Choose different times to activate the schedule." :
        start > end ? "Night sound continues past midnight." : "Night sound ends the same day.");
    }
    function save(next: SoundSettings) {
      const saved = editor?.save(next);
      editor = soundSettings(viewer);
      paint(saved ? "" : "Could not save sound settings. Check this profile and try again.");
    }
    function adjust(field: HTMLSelectElement | HTMLButtonElement, key: string, n: number) {
      if (!editor || !host.contains(field) || !field.isConnected || field.disabled || field.closest("[hidden]")) return;
      const next = { ...editor.value };
      if (key === "sound-ceiling") next.ceiling = n;
      else {
        const side = key.startsWith("sound-start") ? "start" : "end";
        const minutes = key.endsWith("-minute");
        if (!Number.isInteger(n) || n < 0 || n >= (minutes ? 60 : 24)) return paint();
        next[side] = minutes ? next[side] - next[side] % 60 + n : n * 60 + next[side] % 60;
      }
      save(next);
    }
    for (const field of fields) field.addEventListener("change", () =>
      adjust(field, field.dataset.select!, Number(field.value)));
    for (const step of steps) step.addEventListener("click", () => {
      if (step.getAttribute("aria-disabled") === "true") return;
      const key = step.dataset.action!, dir = Number(step.dataset.dir);
      const count = key.endsWith("-minute") ? 60 : 24;
      adjust(step, key, key === "sound-ceiling" ? values[key] + 5 * dir : (values[key] + dir + count) % count);
    });
    for (const button of buttons) button.addEventListener("click", () => {
      if (!editor || !button.isConnected || !host.contains(button) || button.disabled || button.closest("[hidden]")) return;
      const next = { ...editor.value };
      if (button.dataset.action === "toggle-night-sound") next.enabled = !next.enabled;
      else {
        const index = Number(button.dataset.category);
        if (!native || !nativeSoundAvailable() || !Number.isInteger(index) || !soundCodecs[index]) return;
        next.codecs ^= 1 << index;
      }
      save(next);
    });
    paint();
  }
  return { html, wire };
}
