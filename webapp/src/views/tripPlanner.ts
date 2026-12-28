import { escapeHtml } from "../lib/dom";
import { tripPlan, tripSize, tripTime, type TripBudget, type TripItem } from "../lib/tripQueue";

const minutes = [30, 60, 120, 240, 480, 720].map(n => n * 60_000);
const sizes = [0.25, 0.5, 1, 2, 5, 10].map(n => n * 1e9);
const pageSize = 8;
const reasons = { fits: "In plan", unknown: "Needs review", over: "Over budget", later: "Later", skipped: "Skipped" };

export function tripChoices() {
  return { expanded: false, unit: "time" as TripBudget["unit"], time: minutes[2], size: sizes[2],
    skip: new Set<string>(), next: 0, page: 0 };
}
export type TripChoices = ReturnType<typeof tripChoices>;

export function tripButton(id: string, text: string, selected?: boolean, label = text) {
  return `<button class="chip${selected ? " selected" : ""}" type="button" data-trip="${id}"
    aria-label="${escapeHtml(label)}"${selected === undefined ? "" : ' aria-pressed="' + selected + '"'}>${escapeHtml(text)}</button>`;
}

function budgets(state: TripChoices, series: boolean) {
  const time = state.unit === "time", presets = time ? minutes : sizes;
  const format = time ? tripTime : tripSize;
  const limits = presets.map((limit, i) => tripButton("limit-" + i, format(limit), limit === state[state.unit]));
  return `<div class="trip-line" role="group" aria-label="Trip budget">
      ${tripButton("time", "Time", time)}${tripButton("size", "Size", !time)}
      ${limits.join("")}</div>` +
    (series ? `<div class="trip-line" role="group" aria-label="Unwatched episodes">
      ${[0, 1, 2, 3, 5, 10].map(n => tripButton("next-" + n, n ? "Next " + n : "All", state.next === n)).join("")}</div>` : "");
}

type Entry = TripItem & { openLabel?: string };
interface Common {
  current(): boolean;
  open(index: number, target: HTMLElement): void;
}
interface Local extends Common {
  entries: Entry[];
  verify(index: number, signal: AbortSignal): Promise<boolean>;
}
interface Review extends Common {
  state: TripChoices;
  label: string;
  series: boolean;
  read(): Entry[];
  details(): string;
  choose(action: string): void;
}

export function mountLocalTrip(root: HTMLElement, local: Local, choices = tripChoices()) {
  // Keep this visit's limits through playback but never reuse a verification result.
  choices.expanded = false;
  return mount(root, local, choices);
}
export function mountTripReview(root: HTMLElement, review: Review) {
  return mount(root, review, review.state);
}

/** Only saved files can contribute verified local hours. A separate manual checklist
 * re-reads the current viewer's authorised listing and never initiates a transfer. */
function mount(root: HTMLElement, model: Local | Review, state: TripChoices) {
  const review = "read" in model ? model : undefined;
  const local = "verify" in model ? model : undefined;
  const title = review?.label ?? "Plan a trip";
  let rows: Entry[] = [], indexes: number[] = [], failed = 0;
  let checking: AbortController | undefined;
  let disposed = false;
  const current = () => !disposed && root.isConnected && !document.hidden && model.current();
  const focus = (id: string) => (root.querySelector<HTMLElement>(`[data-trip="${id}"]`) ??
    root.querySelector<HTMLElement>('[data-trip="toggle"]'))?.focus({preventScroll:true});
  const at = () => root.contains(document.activeElement) ? (document.activeElement as HTMLElement).dataset.trip : undefined;

  function draw(keep?: string) {
    if (document.hidden && review) { root.textContent = ""; return; }
    if (!current()) return dispose();
    if (review && state.expanded) {
      const index = Number(keep?.split("-")[1]);
      const before = rows[index]?.key;
      rows = review.read();
      if (before && keep && /^(open|skip)-/.test(keep)) {
        const moved = rows.findIndex(item => item.key === before);
        keep = moved < 0 ? "toggle" : keep.split("-")[0] + "-" + moved;
      }
    }
    root.classList.toggle("trip-expanded", state.expanded);
    if (!current()) return dispose();
    const toggle = `<button class="chip" type="button" data-trip="toggle" aria-expanded="${state.expanded}">${
      checking ? "Cancel check" : state.expanded ? "Close · " + title : title}</button>`;
    if (!state.expanded || checking) {
      root.innerHTML = toggle + (checking ? '<p role="status">Checking saved files on this device…</p>' : "");
      if (keep) focus(keep);
      return;
    }
    const cap = state[state.unit], time = state.unit === "time";
    const plan = tripPlan(rows, {unit:state.unit, cap, skip:state.skip, next:state.next || undefined});
    const { total, selected } = plan;
    const pages = Math.max(1, Math.ceil(plan.rows.length / pageSize));
    state.page = Math.max(0, Math.min(pages - 1, state.page));
    const start = state.page * pageSize;
    const list = plan.rows.slice(start, start + pageSize).map(({item, index, reason, left, bytes}) => {
      const yes = reason !== "skipped";
      const name = escapeHtml(item.label);
      const action = rows[index].openLabel ?? (local ? "Play" : "Review");
      return `<li class="trip-line"><div><bdi>${name}</bdi>
        <small>${reasons[reason]} · ${left ? tripTime(left) + " left" : "Time unknown"} · ${bytes ? tripSize(bytes) : "Size unknown"}</small></div>
        ${tripButton("skip-" + index, "Include", yes, "Include " + item.label)}
        ${action ? tripButton("open-" + index, action, undefined, action + " " + item.label) : ""}</li>`;
    }).join("");
    const duration = total.durationMs ? `${tripTime(total.durationMs)} total · ${tripTime(total.remainingMs)} left` : "Time unknown";
    const summary = `${total.count} ${local ? "verified on this device" : "to review"} · ${duration} · ${total.bytes ? tripSize(total.bytes) : "Size unknown"}`;
    const unknown = `${total.unknownTime} unknown time${total.unknownTime === 1 ? "" : "s"} · ${total.unknownSize} unknown size${total.unknownSize === 1 ? "" : "s"}`;
    const used = plan.spent;
    const format = time ? tripTime : tripSize;
    const spare = time ? Math.floor((cap - used) / 60_000) * 60_000 : cap - used;
    root.innerHTML = toggle + `<p>${summary} · ${unknown}${failed ? " · " + failed + " unavailable" : ""}</p>
      ${review ? review.details() : tripButton("retry","Check again")}
      ${budgets(state, !!review?.series)}
      <p role="status" aria-live="polite">${selected.count} in plan · ${format(used)} of ${format(cap)} · ${format(spare)} free${
        time ? (selected.unknownSize ? " · Some sizes unknown" : " · " + tripSize(selected.bytes)) :
        (selected.unknownTime ? " · Some times unknown" : " · " + tripTime(selected.remainingMs) + " left")}</p>
      ${list ? '<ol class="trip-list">' + list + '</ol>' : '<p>No eligible items to plan.</p>'}
      ${pages > 1 ? `<div class="trip-line">${tripButton("prev","Previous")}Page ${state.page + 1} of ${pages}${tripButton("more","Next page")}</div>` : ""}
      ${state.skip.size ? tripButton("reset","Include all") : ""}`;
    if (keep) focus(keep);
  }

  async function checkFiles() {
    if (!local || !current()) return dispose();
    const task = checking = new AbortController();
    const live = () => checking === task && !task.signal.aborted && current();
    rows = []; indexes = []; failed = 0;
    draw("toggle");
    for (const [index, item] of local.entries.entries()) {
      if (!live()) break;
      let verified = false;
      try { verified = await local.verify(index, task.signal); } catch { /* A missing copy is never ready. */ }
      if (!live()) break;
      if (verified) { rows.push(item); indexes.push(index); } else failed++;
    }
    if (checking !== task) return;
    checking = undefined;
    draw(at());
  }

  function click(event: MouseEvent) {
    const node = (event.target as HTMLElement)?.closest<HTMLButtonElement>("button[data-trip]");
    if (!node || !root.contains(node) || node.disabled) return;
    event.stopPropagation();
    if (!current()) return dispose();
    const action = node.dataset.trip!;
    if (action === "toggle") {
      state.expanded = !state.expanded;
      checking?.abort();
      checking = undefined;
      if (state.expanded && local) return void checkFiles();
      return draw("toggle");
    }
    if (!state.expanded || checking) return;
    if (action === "retry" && local) return void checkFiles();
    const index = Number(action.split("-")[1]);
    const item = rows[index];
    if (action === "time" || action === "size") state.unit = action;
    else if (action.startsWith("limit-")) state[state.unit] = (state.unit === "time" ? minutes : sizes)[index];
    else if (action.startsWith("next-")) { state.next = index; state.page = 0; }
    else if (action === "prev") state.page--;
    else if (action === "more") state.page++;
    else if (action === "reset") state.skip.clear();
    else if (item && action.startsWith("skip-")) {
      if (state.skip.has(item.key)) state.skip.delete(item.key); else state.skip.add(item.key);
    } else if (item && action.startsWith("open-")) {
      if (review && review.read()[index]?.key !== item.key) return draw("toggle");
      if (!current()) return dispose();
      return model.open(local ? indexes[index] : index, node);
    } else review?.choose(action);
    draw(action);
  }
  function key(event: KeyboardEvent) {
    if (event.repeat && ["Enter"," ","Select"].includes(event.key)) event.preventDefault();
    if (event.key !== "Escape" || !state.expanded || event.defaultPrevented) return;
    event.preventDefault();
    event.stopPropagation();
    if (!event.repeat) root.querySelector<HTMLElement>('[data-trip="toggle"]')?.click();
  }
  function dispose() {
    if (disposed) return;
    disposed = true;
    checking?.abort();
    checking = undefined;
    root.removeEventListener("click", click);
    root.removeEventListener("keydown", key);
    root.textContent = "";
  }
  root.classList.add("trip-planner");
  root.addEventListener("click", click);
  root.addEventListener("keydown", key);
  draw();
  return { dispose, refresh() { draw(at()); } };
}
