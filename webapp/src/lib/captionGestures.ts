// Preview only. Leave the picture's seek, zoom and accessibility gestures alone.
export function canGesture() {
  return typeof PointerEvent === "function" && typeof document !== "undefined" &&
    !document.documentElement.classList.contains("tv") &&
    typeof document.createElement("div").setPointerCapture === "function";
}

export function canPinch() {
  return typeof navigator !== "undefined" && navigator.maxTouchPoints >= 2;
}

type Point = { x: number; y: number };
type Place = "top" | "raised" | "bottom";

export function previewGestures(preview: HTMLElement, drag: boolean, pinch: boolean, placement: boolean,
  scale: number, clamp: (value: number) => number, apply: (position?: Place, scale?: number) => void) {
  pinch = pinch && canPinch();
  if (!canGesture() || (!pinch && !(drag && placement))) return;
  const points = new Map<number, Point>();
  const original = preview.getAttribute("data-position")!;
  const startCSS = preview.getAttribute("style")!;
  let origin: Point, distance = 0, position: Place | undefined, size: number | undefined;
  const separation = () => {
    const [a, b] = points.values();
    return Math.hypot(a.x - b.x, a.y - b.y);
  };
  function restore() {
    preview.setAttribute("data-position", original);
    preview.setAttribute("style", startCSS);
    position = size = undefined;
    distance = 0;
  }
  function cancel() {
    points.clear();
    restore();
  }
  preview.setAttribute("data-gestures", "on");
  preview.addEventListener("pointerdown", event => {
    if (event.button !== 0 || points.has(event.pointerId)) return;
    if (points.size >= 2 || (points.size && !pinch)) { cancel(); return; }
    try { preview.setPointerCapture(event.pointerId); } catch { cancel(); return; }
    event.preventDefault();
    event.stopPropagation();
    const point = { x: event.clientX, y: event.clientY };
    points.set(event.pointerId, point);
    if (points.size === 1) origin = point;
    else {
      restore();
      distance = separation();
      if (distance < 8) cancel();
    }
  });
  preview.addEventListener("pointermove", event => {
    if (!points.has(event.pointerId)) return;
    event.preventDefault();
    event.stopPropagation();
    points.set(event.pointerId, { x: event.clientX, y: event.clientY });
    if (points.size === 2 && pinch && distance) {
      size = clamp(scale * separation() / distance);
      preview.style.setProperty?.("--sub-scale", String(size));
    } else if (drag && placement && (position || Math.abs(event.clientY - origin.y) >= 6)) {
      const bounds = preview.getBoundingClientRect();
      if (!bounds.height) return;
      const fraction = (event.clientY - bounds.top) / bounds.height;
      position = fraction < 1/3 ? "top" : fraction > 2/3 ? "bottom" : "raised";
      preview.setAttribute("data-position", position);
    }
  });
  preview.addEventListener("pointerup", event => {
    if (!points.has(event.pointerId)) return;
    const change = position, zoom = size;
    cancel();
    if (preview.isConnected && !document.hidden && (change || (zoom && zoom !== scale))) apply(change, zoom);
  });
  for (const type of ["pointercancel", "lostpointercapture"] as const) {
    preview.addEventListener(type, event => { if (points.has(event.pointerId)) cancel(); });
  }
}
