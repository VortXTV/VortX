import {
  MDBLIST_ITEM_CAP, MDBLIST_MAX_SHOWN_LISTS, MDBLIST_NO_LISTS_MESSAGE, MDBLIST_SHOWN_LISTS_KEY,
  decodeShownLists, effectiveShownLists, encodeShownLists, fetchListItems, fetchMyLists, listPosterItems,
  mdblistFailureMessage, mdblistItemCountText, mdblistQuotaText,
  type MdblistFailure, type MdblistPosterItem, type MdblistQuota, type MdblistUserList,
} from "../lib/mdblist";
import { escapeHtml } from "../lib/dom";
import { getSettings } from "../lib/settings";
import { healthGeneration } from "../lib/serviceHealth";
import { profileLocalKey } from "../lib/store";
import { posterCard } from "./board";

// Your MDBList lists in the Library: the viewer's own MDBList lists, read with the key saved for ratings, shown as
// rails they choose. The web twin of the apps' My MDBList lists. Read only: a toggle keeps a list id in this
// browser (per profile) and paints a rail; nothing here can change a list on MDBList. No request at all without a
// key, one request for the lists when the Library opens (at most every half hour), and one paged read per shown
// list. A Library re-render while that load runs reuses it and paints the new section when it lands. Kids and
// locked profiles never see the section and never send a request.

const REFRESH_MS = 30 * 60 * 1000;
const STOPS_ALL: ReadonlySet<MdblistFailure> = new Set(["dailyLimit", "rateLimited", "invalidKey", "forbidden"]);

interface Snapshot {
  at: number;
  lists: MdblistUserList[];
  quota: MdblistQuota | null;
  failure: MdblistFailure | null;
  rows: Map<number, MdblistPosterItem[]>;
  rowFailure: MdblistFailure | null;
}

/** Memory only, never stored: keyed by profile scope and key, so another profile or key never sees these rows. */
let cache: { identity: string; snapshot: Snapshot } | null = null;
let generation = 0;
/** The identity whose lists are loading now, if any. */
let inflight: string | null = null;
/** The section the Library shows now: a load paints here when it lands, whichever render started it. */
let mounted: HTMLElement | null = null;

/** The placeholder the Library renders; empty on a Kids or locked profile so nothing is ever fetched there. */
export function mdblistSectionHtml(): string {
  if (profileLocalKey(MDBLIST_SHOWN_LISTS_KEY) === null) return "";
  return `<section class="rail-section mdblist-lists" id="mdblist-lists" aria-labelledby="mdblist-lists-title"></section>`;
}

function storedIds(storageKey: string): number[] {
  try { return decodeShownLists(localStorage.getItem(storageKey)); } catch { return []; }
}

function saveIds(storageKey: string, ids: number[]): void {
  try { localStorage.setItem(storageKey, encodeShownLists(ids)); } catch { /* storage full or blocked: the choice lasts this visit */ }
}

/** Fill the section, reading from MDBList only when needed. Safe to call on every Library render. */
export function mountMdblistLists(host: HTMLElement): void {
  // Optional call: a host without DOM queries (a bare test double) simply gets no section.
  const section = host.querySelector?.<HTMLElement>("#mdblist-lists") ?? null;
  const storageKey = profileLocalKey(MDBLIST_SHOWN_LISTS_KEY);
  mounted = section && storageKey !== null ? section : null;
  // A Kids or locked profile: stop a load still running for the profile before it, so no further request goes out.
  if (storageKey === null) {
    abandonLoad();
    cache = null;
    return;
  }
  if (!section) return;
  const key = getSettings().mdblistKey.trim();
  const identity = key ? `${storageKey}\n${key}` : null;
  const previous = inflight ?? cache?.identity;
  if (previous?.startsWith(`${storageKey}\n`) && previous !== identity && storedIds(storageKey).length) {
    saveIds(storageKey, []);
  }
  // Another profile or key: a load still running for the old one must never paint here.
  if ((inflight !== null && inflight !== identity) || (cache && cache.identity !== identity)) abandonLoad();
  if (!key) {
    cache = null;
    paint(section, storageKey, null, mdblistFailureMessage("missingKey") ?? "");
    return;
  }
  if (cache?.identity !== identity) cache = null;
  if (inflight === identity) paint(section, storageKey, cache?.snapshot ?? null, "Loading your lists");
  else if (cache && Date.now() >= cache.snapshot.at && Date.now() - cache.snapshot.at < REFRESH_MS) paint(section, storageKey, cache.snapshot);
  else void load(storageKey, key, `${storageKey}\n${key}`);
}

function abandonLoad(): void {
  generation += 1;
  inflight = null;
}

function ownsLists(storageKey: string, identity: string): boolean {
  return profileLocalKey(MDBLIST_SHOWN_LISTS_KEY) === storageKey && `${storageKey}\n${getSettings().mdblistKey.trim()}` === identity;
}

/** Paints the section on screen now, if it still belongs to the identity that asked. */
function paintMounted(identity: string, storageKey: string, snapshot: Snapshot | null, status = ""): void {
  if (mounted?.isConnected && ownsLists(storageKey, identity)) {
    paint(mounted, storageKey, snapshot, status);
  }
}

async function load(storageKey: string, key: string, identity: string): Promise<void> {
  const ticket = ++generation;
  // The index, selected rows and their pages share one refresh, including across Clear.
  const health = healthGeneration("mdblist");
  inflight = identity;
  paintMounted(identity, storageKey, cache?.snapshot ?? null, "Loading your lists");
  const isCurrent = () => ticket === generation && ownsLists(storageKey, identity);
  const mine = await fetchMyLists(key, undefined, isCurrent, health);
  if (!isCurrent()) {
    if (ticket === generation) abandonLoad();
    return;
  }
  const previous = cache?.identity === identity ? cache.snapshot : null;
  const snapshot: Snapshot = { at: Date.now(), lists: [], quota: null, failure: null, rows: new Map(), rowFailure: null };
  if (!mine.ok) {
    if (mine.failure === "invalidKey" || mine.failure === "forbidden") {
      saveIds(storageKey, []);
    } else if (previous) {
      snapshot.lists = previous.lists;
      snapshot.rows = new Map(previous.rows);
      snapshot.quota = previous.quota;
    }
    snapshot.failure = mine.failure;
    if (mine.failure === "dailyLimit") snapshot.quota = { limit: null, remaining: 0, resetEpochSeconds: null };
  } else {
    snapshot.lists = mine.value.lists;
    snapshot.quota = mine.value.quota;
    const chosen = storedIds(storageKey);
    const shown = effectiveShownLists(chosen, snapshot.lists.map((list) => list.id));
    if (chosen.length !== shown.length) saveIds(storageKey, shown);
    for (const id of shown) {
      const prior = previous?.rows.get(id);
      if (prior) snapshot.rows.set(id, prior);
    }
    for (const id of shown) {
      const stop = await readRow(snapshot, storageKey, id, key, isCurrent, health);
      if (!isCurrent()) {
        if (ticket === generation) abandonLoad();
        return;
      }
      if (stop) break;
    }
  }
  inflight = null;
  cache = { identity, snapshot };
  paintMounted(identity, storageKey, snapshot);
}

/** Reads one list into the snapshot. True when the failure means no more requests should go out now. */
async function readRow(snapshot: Snapshot, storageKey: string, id: number, key: string,
  isCurrent: () => boolean, health?: symbol): Promise<boolean> {
  const stopped = () => snapshot.rowFailure !== null && STOPS_ALL.has(snapshot.rowFailure);
  if (!isCurrent() || stopped()) return true;
  if (snapshot.quota?.remaining === 0) {
    snapshot.rowFailure = "dailyLimit";
    return true;
  }
  const selected = () => storedIds(storageKey).includes(id);
  const result = await fetchListItems(id, key, MDBLIST_ITEM_CAP, undefined, () => isCurrent() && selected() && !stopped(), health);
  if (!isCurrent()) return true;
  // Another toggle can stop the entire snapshot while this request is in flight. A late
  // authorisation refusal must still clear private rows, even if the quota ran out first.
  const refused = !result.ok && (result.failure === "invalidKey" || result.failure === "forbidden");
  if (stopped() && !refused) return true;
  if (result.ok) {
    if (selected() && (!result.value.partialFailure || !snapshot.rows.has(id))) {
      snapshot.rows.set(id, listPosterItems(result.value.entries));
    }
    snapshot.quota = result.value.quota ?? snapshot.quota;
  }
  const failure = !result.ok ? result.failure : snapshot.quota?.remaining === 0 ? "dailyLimit" : result.value.partialFailure;
  if (!failure || (!selected() && !STOPS_ALL.has(failure))) return false;
  snapshot.rowFailure = failure;
  if (refused) {
    snapshot.lists = [];
    snapshot.rows.clear();
    snapshot.failure = failure;
    saveIds(storageKey, []);
  }
  if (failure === "dailyLimit") snapshot.quota = { limit: snapshot.quota?.limit ?? null, remaining: 0, resetEpochSeconds: snapshot.quota?.resetEpochSeconds ?? null };
  return STOPS_ALL.has(failure);
}

async function toggle(section: HTMLElement, storageKey: string, id: number, show: boolean): Promise<void> {
  const current = cache;
  if (inflight !== null || !current || mounted !== section || !section.isConnected || !ownsLists(storageKey, current.identity)) return;
  const snapshot = current.snapshot;
  const chosen = storedIds(storageKey);
  if (!snapshot.lists.some((list) => list.id === id) || show === chosen.includes(id) ||
      (show && chosen.length >= MDBLIST_MAX_SHOWN_LISTS)) return;
  saveIds(storageKey, show ? [...chosen, id] : chosen.filter((stored) => stored !== id));
  if (!show) {
    snapshot.rows.delete(id);
    paintMounted(current.identity, storageKey, snapshot);
    return;
  }
  const key = getSettings().mdblistKey.trim();
  const ticket = generation;
  const isCurrent = () => ticket === generation && cache === current && ownsLists(storageKey, current.identity);
  paintMounted(current.identity, storageKey, snapshot, "Loading titles");
  await readRow(snapshot, storageKey, id, key, isCurrent);
  if (isCurrent()) paintMounted(current.identity, storageKey, snapshot);
}

function paint(section: HTMLElement, storageKey: string, snapshot: Snapshot | null, status = ""): void {
  const lists = snapshot?.lists ?? [];
  const shown = new Set(effectiveShownLists(storedIds(storageKey), lists.map((list) => list.id)));
  const full = shown.size >= MDBLIST_MAX_SHOWN_LISTS;
  const quota = snapshot?.quota ? `<p class="mdblist-quota">${escapeHtml(mdblistQuotaText(snapshot.quota))}</p>` : "";
  const failure = snapshot?.failure ?? snapshot?.rowFailure ?? null;
  const notice = failure ? `<p class="mdblist-notice" role="alert">${escapeHtml(mdblistFailureMessage(failure) ?? "")}</p>` : "";
  const empty = snapshot && !snapshot.failure && !lists.length ? `<p>${escapeHtml(MDBLIST_NO_LISTS_MESSAGE)}</p>` : "";
  // Refresh builds a replacement snapshot. The cached picker is display-only until it lands.
  const loading = inflight !== null;
  const chips = lists.map((list) => {
    const on = shown.has(list.id);
    const label = `${list.name}, ${mdblistItemCountText(list.itemCount)}${list.isPrivate ? ", private" : ""}`;
    const blocked = !on && full;
    return `<button class="chip${on ? " selected" : ""}" type="button" data-mdblist-list="${list.id}" aria-pressed="${on}"` +
      ` aria-label="${escapeHtml(label)}"${loading || blocked ? " disabled" : ""}${blocked ? ` title="You already show ${MDBLIST_MAX_SHOWN_LISTS} lists. Hide one to show this one."` : ""}>` +
      `<span>${escapeHtml(list.name)}</span><span class="mdblist-count" aria-hidden="true">${escapeHtml(mdblistItemCountText(list.itemCount))}</span></button>`;
  }).join("");
  const rails = lists.filter((list) => shown.has(list.id) && snapshot?.rows.has(list.id)).map((list) => {
    const items = snapshot!.rows.get(list.id)!;
    const titleId = `mdblist-rail-${list.id}`;
    return `<section class="rail-section" aria-labelledby="${titleId}"><h3 class="rail-title" id="${titleId}">${escapeHtml(list.name)}</h3>` +
      (items.length ? `<div class="rail" role="list">${items.map((item) => posterCard(item)).join("")}</div>` : `<p>No titles from this list can show here yet.</p>`) +
      `</section>`;
  }).join("");
  const canRefresh = Boolean(snapshot) && getSettings().mdblistKey.trim() !== "";
  section.innerHTML =
    `<h2 class="rail-title" id="mdblist-lists-title">Your MDBList lists</h2>` +
    `<p>Pick lists to show here. VortX reads them with the API key you saved for ratings and never changes them.</p>` +
    quota + notice + empty +
    (chips ? `<div class="catalog-switch mdblist-chooser" role="group" aria-label="Your MDBList lists">${chips}</div>` : "") +
    `<p class="mdblist-status" role="status" aria-live="polite">${escapeHtml(status)}</p>` +
    rails +
    (canRefresh ? `<button class="chip" type="button" data-mdblist-refresh${loading ? " disabled" : ""}>Refresh lists</button>` : "");
  section.querySelectorAll<HTMLButtonElement>("[data-mdblist-list]").forEach((button) => {
    button.addEventListener("click", () => {
      if (button.disabled || !button.isConnected || cache?.snapshot !== snapshot) return;
      const id = Number(button.dataset.mdblistList);
      if (Number.isSafeInteger(id)) void toggle(section, storageKey, id, button.getAttribute("aria-pressed") !== "true");
    });
  });
  const refresh = section.querySelector<HTMLButtonElement>("[data-mdblist-refresh]");
  refresh?.addEventListener("click", () => {
    if (!refresh.isConnected || mounted !== section || inflight !== null || !cache ||
        cache.snapshot !== snapshot || !ownsLists(storageKey, cache.identity)) return;
    void load(storageKey, getSettings().mdblistKey.trim(), cache.identity);
  });
}
