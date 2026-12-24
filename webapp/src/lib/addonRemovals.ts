/** Same monotone install/remove receipts as Apple's AddonTombstones. Hydration must never
 * turn an old flat removal list into a fresh removal that defeats an explicit reinstall. */
function addonReceipts(doc: Record<string, unknown>) {
  const object = (value: unknown): Record<string, unknown> =>
    value && typeof value === "object" && !Array.isArray(value) ? value as Record<string, unknown> : {};
  const normalize = (value: string) => value.trim().toLowerCase();
  const validStamp = (value: unknown): value is number =>
    typeof value === "number" && Number.isFinite(value) && value >= 0;
  const removed = new Map<string, number>();
  const added = new Map<string, number>();
  const stamped = new Set<string>();
  const put = (map: Map<string, number>, raw: string, stamp: number) => {
    const url = normalize(raw);
    if (url && url.length <= 2048) map.set(url, Math.max(map.get(url) ?? 0, stamp));
  };
  const vortx = object(doc.vortx);
  for (const [url, value] of Object.entries(object(vortx.deletedAddonsTs))) {
    const entry = object(value);
    if (validStamp(entry.removedAt)) { put(removed, url, entry.removedAt); stamped.add(normalize(url)); }
    if (validStamp(entry.addedAt)) { put(added, url, entry.addedAt); stamped.add(normalize(url)); }
  }
  for (const [url, value] of Object.entries(object(doc.removedAddons))) {
    // The website writes numeric epoch milliseconds. Bad/old values remain legacy receipts,
    // not wall-clock "now", so importing the same document is deterministic.
    put(removed, url, validStamp(value) ? value : 1);
  }
  for (const list of [doc.webAddonRemovals, vortx.deletedAddons]) {
    if (!Array.isArray(list)) continue;
    for (const url of list) {
      if (typeof url === "string" && !stamped.has(normalize(url))) put(removed, url, 1);
    }
  }
  const effective = new Set([...removed].filter(([url, time]) => time > (added.get(url) ?? 0)).map(([url]) => url));
  return { removed, added, effective };
}

export function effectiveAddonRemovals(doc: Record<string, unknown>): Set<string> {
  return addonReceipts(doc).effective;
}

/** Legacy website pulls replace the previous document wholesale. Remember observed winners before
 * the next, potentially capped snapshot. Deferred URLs restrict imports only, never local pruning. */
export function addonImportAdmission(doc: Record<string, unknown>, urls: string[], owner: string | undefined,
  digest: (value: string) => string, storage?: Pick<Storage, "getItem" | "setItem">) {
  const { removed, added, effective } = addonReceipts(doc);
  const deferred = new Set<string>();
  if (!owner) return { removed: effective, deferred };
  const slot = "vortx.sync.addonImportBoundary.v1." + digest(owner);
  const history = new Map<string, number>();
  try {
    const raw = (storage ?? localStorage).getItem(slot);
    const stored: unknown = raw && JSON.parse(raw);
    if (stored && typeof stored === "object" && !Array.isArray(stored)) {
      for (const [key, clock] of Object.entries(stored)) {
        if (/^(?:[a-f0-9]{64}|[a-f0-9]{3})$/.test(key) && typeof clock === "number" && Number.isFinite(clock))
          history.set(key, clock);
      }
    }
  } catch { /* Blocked or malformed local storage cannot invalidate the current document. */ }
  const candidates = new Set(urls.map(url => url.trim().toLowerCase()));
  let changed = false;
  for (const url of new Set([...candidates, ...removed.keys(), ...added.keys()])) {
    if (!url || url.length > 2048) continue;
    const key = digest(JSON.stringify([owner, url]));
    const exact = history.get(key);
    const prior = exact ?? history.get(key.slice(0, 3)) ?? 0;
    const r = removed.get(url) ?? 0, a = added.get(url) ?? 0;
    // Positive values are removals, negative values explicit installations. Never recreate
    // a removal from history, or let an old flat list defeat an observed newer install.
    if ((prior < 0 || exact === undefined) && r <= Math.abs(prior)) effective.delete(url);
    const winner = r > a ? r : -a;
    // A tied explicit install wins over a known exact removal, never over a prefix alone.
    if (Math.abs(winner) > Math.abs(prior) || (exact !== undefined && exact > 0 && winner === -exact)) {
      history.set(key, winner);
      changed = true;
    } else if (prior > 0 && candidates.has(url) && !effective.has(url)) {
      deferred.add(url);
    }
  }
  if (changed) {
    // One full native receipt window, then bounded high-water clocks per 12-bit digest prefix.
    const keys = [...history.keys()].filter(key => key.length === 64);
    if (keys.length > 10_000) {
      // Keep exact reinstalls that settled a removal prefix. A prefix with only older
      // additions must not become removal evidence, even when many receipts age out together.
      const reinstalls = new Set(keys.filter(key => history.get(key)! < 0 && (history.get(key.slice(0, 3)) ?? 0) > 0));
      keys.sort((a, b) => Number(reinstalls.has(b)) - Number(reinstalls.has(a)) ||
        Math.abs(history.get(b)!) - Math.abs(history.get(a)!) || (a < b ? -1 : a > b ? 1 : 0));
      for (const key of keys.slice(10_000)) {
        const prefix = key.slice(0, 3), winner = history.get(key)!, old = history.get(prefix) ?? 0;
        // Prefix sign records any removal. Magnitude covers every writer, including installs.
        const ceiling = Math.max(Math.abs(old), Math.abs(winner));
        history.set(prefix, old > 0 || winner > 0 ? ceiling : -ceiling);
        history.delete(key);
      }
    }
    try { (storage ?? localStorage).setItem(slot, JSON.stringify(Object.fromEntries(history))); }
    catch { /* Still apply this pull when browser storage is unavailable. */ }
  }
  return { removed: effective, deferred };
}

/** Explicit website user intent writes the same timestamp receipts the apps consume.
 * Merely hydrating an installed list must never call this or mint new timestamps. */
export function applyAddonIntents(doc: Record<string, unknown>,
  hint: { added?: string[]; removed?: string[] } | undefined, now: number): void {
  if (!hint || !Number.isFinite(now) || now < 0) return;
  const object = (value: unknown): Record<string, unknown> =>
    value && typeof value === "object" && !Array.isArray(value) ? { ...value as Record<string, unknown> } : {};
  const vortx = object(doc.vortx);
  const stamps = object(vortx.deletedAddonsTs);
  const webRemoved = object(doc.removedAddons);
  const normalize = (value: string) => value.trim().toLowerCase();
  const write = (raw: string, field: "addedAt" | "removedAt") => {
    const url = normalize(raw);
    if (!url || url.length > 2048) return;
    const entry: Record<string, unknown> = {};
    // Fold casing aliases before writing, retaining newer receipts from another device.
    for (const [key, value] of Object.entries(stamps)) if (normalize(key) === url) {
      for (const [name, field] of Object.entries(object(value)))
        if (name !== "addedAt" && name !== "removedAt") entry[name] = field;
      for (const name of ["addedAt", "removedAt"]) {
        const time = object(value)[name];
        if (typeof time === "number" && Number.isFinite(time) && time >= 0)
          entry[name] = Math.max(Number(entry[name] ?? 0), time);
      }
      delete stamps[key];
    }
    // Older website clients store real removal clocks in this sibling map. Deleting its alias
    // before folding it could let a stale reinstall erase a newer device's removal.
    for (const [key, value] of Object.entries(webRemoved)) if (normalize(key) === url) {
      const time = typeof value === "number" && Number.isFinite(value) && value >= 0 ? value : 1;
      entry.removedAt = Math.max(Number(entry.removedAt ?? 0), time);
    }
    entry[field] = Math.max(Number(entry[field] ?? 0), now);
    stamps[url] = entry;
    for (const key of Object.keys(webRemoved)) if (normalize(key) === url) delete webRemoved[key];
    if (field === "removedAt") webRemoved[url] = entry.removedAt;
  };
  for (const url of hint.removed ?? []) write(url, "removedAt");
  for (const url of hint.added ?? []) write(url, "addedAt");
  vortx.deletedAddonsTs = stamps;
  doc.vortx = vortx;
  doc.removedAddons = webRemoved;
  const removed = effectiveAddonRemovals(doc);
  doc.webAddonRemovals = [...removed];
  vortx.deletedAddons = [...removed];
}
