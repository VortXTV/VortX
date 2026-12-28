import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { titleChoicesRetired } from "./profiles";
import { onSessionAuthority } from "./vault";
import { viewerLocal, viewerStorageChanged } from "./viewerLocal";

export const viewOptions = {
  gradient: ["off", "dusk", "ocean"],
  font: ["default", "rounded", "serif"],
  size: ["standard", "comfortable"],
  nav: ["bottom", "top"],
  margin: ["standard", "extra"],
} as const;
export type ViewField = keyof typeof viewOptions;
export type ViewLayout = { simple: boolean } & { [K in ViewField]: typeof viewOptions[K][number] };
const defaults: ViewLayout = { simple: false, gradient: "off", font: "default", size: "standard", nav: "bottom", margin: "standard" };
export { defaults as defaultViewLayout };
const fields = Object.keys(viewOptions) as ViewField[];

function valid(value: ViewLayout) {
  return !!value && typeof value.simple === "boolean" && Object.keys(value).length === fields.length + 1 &&
    fields.every(field => (viewOptions[field] as readonly string[]).includes(value[field]));
}

function decode(raw: string | null, owner: string): ViewLayout {
  if (raw && raw.length <= 512) {
    try {
      const record = JSON.parse(raw);
      if (record?.owner === owner && valid(record.value)) return record.value;
    } catch { /* Never hide settings because a device preference could not be read. */ }
  }
  return { ...defaults };
}

// Keep one navigation element. Its keyboard order follows its on-screen position.
function paint(value: ViewLayout) {
  const root = document.documentElement;
  for (const field of fields) {
    const attr = "data-view-" + field;
    if (value[field] === defaults[field]) root.removeAttribute(attr);
    else root.setAttribute(attr, value[field]);
  }
  const app = document.getElementById("app");
  const main = document.getElementById("main");
  const nav = app?.querySelector<HTMLElement>(".tabbar");
  if (!app || !main || !nav || main.parentNode !== app || nav.parentNode !== app) return;
  const children = Array.from(app.children);
  const top = value.nav === "top";
  if (top === (children.indexOf(nav) < children.indexOf(main))) return;
  const focused = document.activeElement;
  app.insertBefore(nav, top ? main : null);
  if (focused instanceof HTMLElement && nav.contains(focused)) focused.focus({ preventScroll: true });
}

/** The local slot follows an admitted viewer and a single account data generation.
 *  A legacy main viewer or a shared parent can change without changing the visible profile ID. */
export function viewLayoutEditor() {
  const viewer = viewerLocal("view-layout");
  if (!viewer) return;
  const { key } = viewer;
  const owner = canonicalJSONHashSync([key, viewer.slot], "view-layout-owner-v1");
  const live = () => viewer.current() && !titleChoicesRetired(key);
  let raw: string | null;
  try {
    if (!live()) return;
    raw = localStorage.getItem(key);
    if (!live()) return;
  } catch { return; }
  let value = decode(raw, owner);
  function current() {
    try { return live() && localStorage.getItem(key) === raw && live(); }
    catch { return false; }
  }
  return {
    id: viewer.id, binding: viewer.binding, owner, current,
    get value() { return value; },
    save(next: ViewLayout) {
      if (!valid(next) || !current()) return false;
      const data = !next.simple && fields.every(key => next[key] === defaults[key]) ? null : JSON.stringify({ owner, value: next });
      try {
        if (data === null) localStorage.removeItem(key);
        else localStorage.setItem(key, data);
      } catch { return false; }
      raw = data;
      if (!current()) return false;
      value = next;
      paint(value);
      return true;
    },
  };
}
export type ViewEditor = NonNullable<ReturnType<typeof viewLayoutEditor>>;

export function initViewLayout() {
  const refresh = () => {
    paint(viewLayoutEditor()?.value ?? defaults);
    window.dispatchEvent(new Event("vortx:view-refreshed"));
  };
  refresh();
  onSessionAuthority(refresh);
  window.addEventListener("vortx:profile-changed", refresh);
  window.addEventListener("vortx:addons-changed", refresh);
  window.addEventListener("pageshow", refresh);
  window.addEventListener("storage", event => {
    if (viewerStorageChanged(event) || event.key === "vortx.session.v1" ||
        event.key?.startsWith("vortx.web.view-layout.v1.")) refresh();
  });
}
