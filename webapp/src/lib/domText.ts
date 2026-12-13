// Writes that leave an unchanged node alone. The player's time, time label and clock are redrawn several times a
// second, and a screen reader may read a focused control out again whenever its text or name is rewritten.

/** Set an element's text only when it changed. */
export function setText(node: HTMLElement, text: string): void {
  if (node.textContent !== text) node.textContent = text;
}

/** Set (or, for null, remove) an element's accessible name only when it changed. */
export function setLabel(node: HTMLElement, label: string | null): void {
  if (node.getAttribute("aria-label") === label) return;
  if (label === null) node.removeAttribute("aria-label");
  else node.setAttribute("aria-label", label);
}
