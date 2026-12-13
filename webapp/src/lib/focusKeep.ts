// Keep the viewer's place when a screen rebuilds its markup. Settings repaints its whole page after every change,
// which drops focus to the page body, so with a game controller, a TV remote or a keyboard the next press started
// again from the tab bar. A control is found again by its tag and data attributes (data-action plus the value it
// carries, such as data-accent or data-dir), because the repaint makes new elements for the same controls.

/** A focused control, described so the same control can be found again after a repaint. */
export interface FocusMark {
  readonly tag: string;
  readonly data: ReadonlyArray<readonly [string, string]>;
}

const ENABLED_CONTROL = "button:not([disabled]), input:not([disabled]), select:not([disabled]), a[href]";

/** The focused control inside `root` when it is one that acts (it carries data-action); null otherwise, and null
 *  outside a page, where nothing has focus. */
export function markFocus(root: HTMLElement): FocusMark | null {
  if (typeof document === "undefined") return null;
  const focused = document.activeElement;
  if (!(focused instanceof HTMLElement) || !root.contains(focused) || !focused.dataset.action) return null;
  const data = Object.entries(focused.dataset).filter((entry): entry is [string, string] => typeof entry[1] === "string");
  return { tag: focused.tagName, data };
}

/** Focus the control `mark` describes inside `root` again, without scrolling the page. When that control is now
 *  disabled (a stepper at its limit, a source moved to the end of the list), the nearest enabled control beside it
 *  takes focus instead. A control that is gone is not replaced by a guess. */
export function restoreFocus(root: HTMLElement, mark: FocusMark | null): void {
  if (!mark) return;
  const same = Array.from(root.querySelectorAll<HTMLElement>(mark.tag.toLowerCase())).find((node) =>
    mark.data.every(([key, value]) => node.dataset[key] === value),
  );
  if (!same) return;
  const target = same.hasAttribute("disabled") ? enabledNeighbour(root, same) : same;
  target?.focus({ preventScroll: true });
}

/** The first enabled control in the closest group around `node` that has one, staying inside `root`. */
function enabledNeighbour(root: HTMLElement, node: HTMLElement): HTMLElement | null {
  for (let group = node.parentNode; group instanceof HTMLElement && root.contains(group); group = group.parentNode) {
    const found = group.querySelector<HTMLElement>(ENABLED_CONTROL);
    if (found) return found;
    if (group === root) break;
  }
  return null;
}
