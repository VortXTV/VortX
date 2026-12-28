import { displayText } from "../lib/displayText";
import { supportsResource, type CatalogRef } from "../lib/addon";
import { escapeHtml } from "../lib/dom";
import { readProviderText } from "../lib/responseBytes";
import { metaUrl, programmes, type LiveGuideProgramme } from "../lib/liveGuide";
import type { MetaItem } from "../lib/types";

export function guideAddress({ addon, def }: CatalogRef, item: MetaItem): string | null {
  if (item.type !== def.type || !def.id.trim() || !item.id.trim() || typeof item.name !== "string" || !item.name.trim() ||
      !supportsResource(addon, "catalog", def.type) || !supportsResource(addon, "meta", item.type, item.id)) return null;
  try {
    const url = new URL(addon.transportUrl);
    if (url.protocol !== "https:" || url.username || url.password || url.search || url.hash) return null;
    return metaUrl({ ...item, addonBase: addon.transportUrl });
  } catch { return null; }
}

// The global Live cache and reminder keys are type + channel ID. A different installation may
// publish the same key. Keep this single-catalogue schedule in its own panel, with no writes.
export function mountGuide(dialog: HTMLElement, url: string, item: MetaItem, current: () => boolean, back: () => void): () => void {
  const body = dialog.querySelector<HTMLElement>(".discover-guide")!;
  const days = [...dialog.querySelectorAll<HTMLButtonElement>("[data-day]")];
  let selected = 0;
  let list: LiveGuideProgramme[] = [];
  let request: AbortController | undefined;

  function showDay(): void {
    if (!current()) return back();
    days.forEach((button, index) => {
      button.classList.toggle("selected", selected === index);
      button.setAttribute("aria-pressed", String(selected === index));
    });
    if (!list.length) return;
    // Local calendar days, including 23 and 25 hour days. Show only supplied start times.
    const start = new Date();
    start.setHours(0, 0, 0, 0);
    start.setDate(start.getDate() + selected);
    const end = new Date(start);
    end.setDate(end.getDate() + 1);
    // Carry only a previous-day start followed by an actual start on this day.
    // Sparse schedules and the grid's last-hour placeholder cannot fill a missing day.
    const previous = new Date(start);
    previous.setDate(previous.getDate() - 1);
    const lastStart = list[list.length - 1].start;
    const rows = list.filter(p => p.start < end.getTime() && (p.start >= start.getTime() ||
      (p.start >= previous.getTime() && p.start < lastStart && p.end > start.getTime() && p.end < end.getTime())));
    const times = new Intl.DateTimeFormat([], { hour: "numeric", minute: "2-digit" });
    body.innerHTML = rows.length ? `<ol>${rows.map(p => `<li tabindex="0">
      <time datetime="${new Date(p.start).toISOString()}">${p.start < start.getTime() ? "Previous day " : ""}${escapeHtml(times.format(p.start))}</time>
      <span>${escapeHtml(displayText(p.title))}</span></li>`).join("")}</ol>` : "Nothing listed for this day.";
  }
  days.forEach((button, index) => button.addEventListener("click", () => { selected = index; showDay(); }));

  async function load(): Promise<void> {
    if (!current()) return back();
    if (request) return;
    const controller = request = new AbortController();
    const timer = setTimeout(() => controller.abort(), 15_000);
    body.textContent = "Loading TV guide…";
    try {
      const response = await fetch(url, { signal: controller.signal, credentials: "omit", redirect: "error", cache: "no-store",
        referrerPolicy: "no-referrer", headers: { Accept: "application/json" } });
      if (!current()) return back();
      const meta: MetaItem | undefined = response.ok ? JSON.parse(await readProviderText(response, controller.signal))?.meta : undefined;
      if (!current()) return back();
      if (!controller.signal.aborted && meta?.type === item.type && meta.id === item.id && Array.isArray(meta.videos)) {
        list = programmes(meta.videos.flatMap(v => {
          if (typeof v?.released !== "string" || !/[T ]\d\d:\d\d/i.test(v.released)) return [];
          const title = [v.title, v.name].find(text => typeof text === "string" && text.trim());
          return title ? [{ id: v.id, title, released: v.released }] : [];
        }));
      }
    } catch { /* No schedule is better than a listing from another provider. */ }
    finally { clearTimeout(timer); request = undefined; }
    if (!current()) return back();
    if (list.length) return showDay();
    body.innerHTML = '<p>No schedule available.</p><button type="button" class="chip" data-guide-retry>Try again</button>';
    body.querySelector("button")!.addEventListener("click", () => {
      if (!current()) return back();
      days[selected].focus();
      void load();
    }, { once: true });
  }

  // Browser Back consumes only this panel. No channel, catalogue or configured URL goes into history.
  const page = location.href;
  let pushed = false;
  const pop = () => { pushed = false; back(); };
  try {
    history.pushState({ discoverGuide: true }, "", page);
    pushed = true;
    window.addEventListener("popstate", pop);
  } catch { /* Embedded TV browsers can disable history. The remote and Back button still work. */ }
  void load();
  return () => {
    request?.abort();
    window.removeEventListener("popstate", pop);
    if (pushed && history.state?.discoverGuide && location.href === page) history.back();
  };
}
