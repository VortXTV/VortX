// One observation per channel for the active viewer. Callers supply only a status or
// two counts, never a request, error, address, response body or provider identity.
type Channel = "readiness" | "addons" | "mdblist" | "comments";
type Outcome = number | "timeout" | "quota" | "invalid" | "unanswered";
type Reading = { at: number; elapsed: number; summary: string };
const minute = 60_000;
const lifetime = 15 * minute;
let enabled = false;
let sequence = 0;
const latest: Partial<Record<Channel, Reading | null>> = {};
const accepted = { readiness: 0, addons: 0, mdblist: 0, comments: 0 };
const generation = { addons: Symbol(), mdblist: Symbol(), comments: Symbol() };
const listeners = new Set<() => void>();
let queued = false;

function changed() {
  if (!listeners.size || queued) return;
  queued = true;
  queueMicrotask(() => {
    queued = false;
    listeners.forEach(listener => listener());
  });
}

export function onServiceHealthChange(listener: () => void) {
  listeners.add(listener);
  return () => listeners.delete(listener);
}

export function forgetMDBListHealth() {
  generation.mdblist = Symbol();
  accepted.mdblist = ++sequence;
  delete latest.mdblist;
  changed();
}

export function forgetCommentHealth() {
  generation.comments = Symbol();
  accepted.comments = ++sequence;
  delete latest.comments;
  changed();
}

export function clearServiceHealth() {
  generation.addons = Symbol();
  accepted.addons = accepted.readiness = ++sequence;
  delete latest.addons;
  delete latest.readiness;
  forgetMDBListHealth();
  forgetCommentHealth();
}

export function resetServiceHealth(active: boolean) {
  enabled = active;
  clearServiceHealth();
}

// Installation batches need the status even when another manifest succeeds later.
export class AddonHttpError extends Error {
  readonly status: number;
  constructor(status: number) {
    super(`Add-on request failed (${status})`);
    this.status = status;
  }
}

function describe(result: Outcome): string {
  if (result === "quota") return "Daily quota used";
  if (result === "invalid") return "Unreadable response";
  if (result === "unanswered" || result === 0) return "No response";
  if (result === "timeout" || result === 408 || result === 504) return "Timed out";
  if (result === 401) return "Authentication required";
  if (result === 403 || result === 451) return "Blocked";
  if (result === 429) return "Rate limited";
  if (result >= 500 && result < 600) return "Service error";
  if (result >= 200 && result < 300) return "Responded";
  return "Request failed";
}

function measure(channel: Channel) {
  const order = ++sequence;
  let start = performance.now();
  return {
    dispatched() { start = performance.now(); },
    finish(summary: string) {
      // Retiring or clearing a viewer also invalidates work still in flight.
      if (!enabled || accepted[channel] >= order) return;
      accepted[channel] = order;
      latest[channel] = { at: Date.now(), elapsed: Math.max(0, Math.round(performance.now() - start)), summary };
      changed();
    },
  };
}

// A follow-up page or fallback belongs to the read that initiated it. Clearing
// history must not cancel that read or let a later step refill the cleared row.
export function healthGeneration(channel: keyof typeof generation) { return generation[channel]; }

export function measureService(channel: keyof typeof generation, initial = generation[channel]) {
  if (!enabled || initial !== generation[channel]) return;
  const request = measure(channel);
  return {
    dispatched: request.dispatched,
    finish(result: Outcome, current?: () => boolean) {
      // Failure can arrive after the caller has retired, without an abort signal.
      // An unavailable viewer must never change the original request's result.
      if (initial !== generation[channel]) return;
      try { if (current && !current()) return; } catch { return; }
      request.finish(channel === "comments" && (result === 401 || result === 403)
        ? "Check public client ID and allowed origins" : describe(result));
    },
  };
}

export function measureAddonReadiness(total: number) {
  if (!enabled || !total) return;
  const batch = measure("readiness");
  const problems = new Set<string>();
  return {
    failed(status: number) { problems.add(describe(status)); },
    finish(ready: number) { batch.finish([`${ready} of ${total} ready`, ...problems].join(" · ")); },
  };
}

export function serviceHealthReading(channel: Channel) {
  const reading = latest[channel];
  if (reading === undefined) return { text: "Unknown" };
  const age = reading ? Date.now() - reading.at : lifetime;
  if (!reading || age < 0 || age >= lifetime) {
    latest[channel] = null;
    return { text: "History expired" };
  }
  const minutes = Math.floor(age / minute);
  const when = !minutes ? "Just now" : minutes === 1 ? "1 minute ago" : minutes + " minutes ago";
  return { text: reading.summary, timing: ` · ${reading.elapsed} ms · ${when}`, refreshIn: minute - age % minute };
}
