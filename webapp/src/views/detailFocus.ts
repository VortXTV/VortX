// The TV remote's place on the Detail overlay (the LG and Samsung TV builds). The overlay rebuilds its markup on
// every press and whenever sources arrive, so the focused button is replaced and tvnav would seat focus on the
// overlay's first button. Detail captures the focused control before it draws and puts focus back after: on a
// control the press asked for (an opened menu's chosen choice), else the same control, else the one in the same
// place among its kind. Nothing here runs off the TV layer, so the browser build is unchanged.

/** A control's data-* values as its dataset holds them (`action`, `menu`, `facet`, ...). */
export type ControlData = Readonly<Record<string, string>>;

/** The focused control before a redraw: its data, and its place among the controls with the same action. */
export interface FocusedControl {
  readonly data: ControlData;
  readonly ordinal: number;
}

/** Whether the TV remote layer is on (tvnav marks <html> with the tv class). */
export function tvFocusOn(): boolean {
  if (typeof document === "undefined") return false;
  return document.documentElement?.classList?.contains("tv") === true;
}

function controlsIn(host: HTMLElement): HTMLElement[] {
  return Array.from(host.querySelectorAll<HTMLElement>("[data-action]"));
}

const isEnabled = (control: HTMLElement): boolean => !control.hasAttribute("disabled");

/** Whether `control` carries every value in `data`. */
function carries(control: HTMLElement, data: ControlData): boolean {
  return Object.entries(data).every(([key, value]) => control.dataset[key] === value);
}

/** The focused control inside `host`, or null when focus is elsewhere. */
export function focusedControl(host: HTMLElement): FocusedControl | null {
  const active = document.activeElement;
  if (!(active instanceof HTMLElement) || !host.contains(active)) return null;
  const control = active.closest<HTMLElement>("[data-action]");
  if (!control || !host.contains(control)) return null;
  const data: Record<string, string> = {};
  for (const [key, value] of Object.entries(control.dataset)) if (value !== undefined) data[key] = value;
  const ordinal = controlsIn(host).filter((c) => c.dataset.action === data.action).indexOf(control);
  return { data, ordinal };
}

function focusControl(control: HTMLElement): true {
  control.focus({ preventScroll: true });
  control.scrollIntoView({ block: "nearest", inline: "nearest" });
  return true;
}

/** The enabled control of `kind` (the controls of one action, disabled ones included) nearest `ordinal`. */
function nearest(kind: readonly HTMLElement[], ordinal: number, accept: (control: HTMLElement) => boolean): HTMLElement | null {
  let found: HTMLElement | null = null;
  let distance = Infinity;
  for (const [index, control] of kind.entries()) {
    const away = Math.abs(index - ordinal);
    if (accept(control) && isEnabled(control) && away < distance) {
      found = control;
      distance = away;
    }
  }
  return found;
}

/** After a redraw, focus the first of `wishes` found enabled in `host`; else the control `before` names, the
 *  same one by its data, else the one nearest its place among its kind. Returns whether it focused one; when it
 *  did not, tvnav seats focus as before. */
export function restoreControlFocus(host: HTMLElement, before: FocusedControl | null, wishes: readonly ControlData[] = []): boolean {
  const controls = controlsIn(host);
  for (const wish of wishes) {
    const wished = controls.find((control) => isEnabled(control) && carries(control, wish));
    if (wished) return focusControl(wished);
  }
  if (!before) return false;
  const kind = controls.filter((control) => control.dataset.action === before.data.action);
  const size = Object.keys(before.data).length;
  const same = nearest(kind, before.ordinal, (control) => carries(control, before.data) && Object.keys(control.dataset).length === size);
  const target = same ?? nearest(kind, before.ordinal, () => true);
  return target ? focusControl(target) : false;
}
