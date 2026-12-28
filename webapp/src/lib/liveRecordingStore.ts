import { localAgendaKey, nativeAgendaKey, recordingPointer } from "./liveGuide";
import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { movieCountSlot } from "./profiles";
import { sourcePreferenceProfile } from "./store";
import { viewerLocal } from "./viewerLocal";
import { sessionOwner } from "./vault";
import { clearTransport, SEGMENT_LIMIT, type LocalPart } from "./liveRecording";
import { digest, finish, stationId, validRule, type RecordingRule } from "./liveRecordingRules";

export const MAX_SAVED = 2 * 1024 * 1024 * 1024;
const RETENTION = 7 * 86400000;
const MAX_PARTS = 21600;
const ID = /^[a-f0-9]{32}$/;
export type Capture = { id: string; station: string; start: number; target: number; event?: string };
export type Recording = Capture & { durations: number[]; bytes: number };
export type Shelf = { rules: RecordingRule[]; files: Recording[] };

function check(ok: unknown): asserts ok {
  if (!ok) throw new Error("Device storage unavailable");
}

export function recordingId(): string {
  return Array.from(crypto.getRandomValues(new Uint8Array(16)), n => n.toString(16).padStart(2, "0")).join("");
}

export function recordingOwner() {
  try {
    if (!globalThis.indexedDB) return;
    const viewer = viewerLocal("live-recordings");
    const { session } = sessionOwner();
    if (session && (!(session.dataKey instanceof Uint8Array) || session.dataKey.length !== 32)) return;
    const account = session?.account.id, profile = sourcePreferenceProfile(account);
    if (!profile || !viewer || viewer.id !== profile.id || viewer.binding !== profile.binding) return;
    const slot = movieCountSlot(profile.id);
    if (slot === null || (profile.nativeScope && !slot)) return;
    const key = (profile.nativeScope ? nativeAgendaKey(slot) : localAgendaKey(profile.id, account, profile.owner)) + ".recordings";
    // An account reset can retain every profile ID and shared binding. Bind the pointer
    // and shelf to the admitted data key without storing it or exposing it in a database name.
    const stamp = canonicalJSONHashSync([viewer.key, slot, session ? Array.from(session.dataKey) : null], "recording-owner-v1");
    let pointer = localStorage.getItem(key);
    const previous = pointer === null ? null : recordingPointer(pointer);
    if (pointer !== null && !previous) return;
    let name = previous?.[2] === stamp ? previous[1] : undefined;
    let retired = false;
    const current = () => {
      try {
        if (!viewer.current() || movieCountSlot(profile.id) !== slot || localStorage.getItem(key) !== pointer) retired = true;
      } catch { retired = true; }
      return !retired;
    };
    if (!current()) return;
    return { current, stamp, database() {
      check(current());
      if (!name) {
        name = "vortx.live.recordings." + recordingId();
        pointer = name + "." + stamp;
        localStorage.setItem(key, pointer);
        check(current());
        if (previous) {
          try { indexedDB.deleteDatabase(previous[1]); } catch { /* The old address has been retired. */ }
        }
      }
      return name;
    } };
  } catch { return; }
}

function validCapture(file: Capture): boolean {
  return !!file && typeof file.id === "string" && ID.test(file.id) && stationId(file.station) &&
    (!("event" in file) || digest(file.event)) && Number.isSafeInteger(file.start) && file.start > 0 && file.start <= 8.64e15 &&
    Number.isInteger(file.target) && file.target >= 1 && file.target <= 30;
}

export function validShelf(shelf: Shelf): boolean {
  return !!shelf && Object.keys(shelf).length === 2 && Array.isArray(shelf.rules) && shelf.rules.length <= 128 &&
    shelf.rules.every(validRule) && Array.isArray(shelf.files) && shelf.files.length <= 128 &&
    shelf.files.every(file => validCapture(file) && Object.keys(file).length === (file.event ? 7 : 6) &&
      Number.isSafeInteger(file.bytes) && file.bytes > 0 && Array.isArray(file.durations) &&
      file.durations.length > 0 && file.durations.length <= MAX_PARTS && file.durations.every(duration =>
        Number.isFinite(duration) && duration >= 0.5 && Math.round(duration) <= file.target)) &&
    new Set(shelf.files.map(f => f.id)).size === shelf.files.length && storedBytes(shelf) <= MAX_SAVED;
}

export function storedBytes(shelf: Shelf) { return shelf.files.reduce((n, file) => n + file.bytes, 0); }

export function retained(file: Recording, now = Date.now()): boolean {
  return now >= file.start && now - file.start < RETENTION;
}

export function prune(shelf: Shelf, now: number): string[] {
  const removed = shelf.files.filter(file => now - file.start >= RETENTION).map(file => file.id);
  shelf.files = shelf.files.filter(file => !removed.includes(file.id));
  shelf.rules = shelf.rules.filter(rule => rule.kind !== "once" || finish(rule) > now);
  return removed;
}

export function appendRecording(shelf: Shelf, capture: Capture, duration: number, bytes: number): number {
  check(validCapture(capture) && Number.isSafeInteger(bytes) && bytes > 0 && bytes <= SEGMENT_LIMIT &&
    storedBytes(shelf) + bytes <= MAX_SAVED && Number.isFinite(duration) && duration >= 0.5 && Math.round(duration) <= capture.target);
  let file = shelf.files.find(row => row.id === capture.id);
  if (!file) {
    check(shelf.files.length < 128);
    file = { ...capture, bytes: 0, durations: [] };
    shelf.files.unshift(file);
  }
  check(file.station === capture.station && file.event === capture.event && file.start === capture.start &&
    file.target === capture.target && file.durations.length < MAX_PARTS);
  file.bytes += bytes;
  return file.durations.push(duration) - 1;
}

type Owner = NonNullable<ReturnType<typeof recordingOwner>>;
const partsFor = (id: string) => IDBKeyRange.bound([id, 0], [id, MAX_PARTS]);

/** The index and each new segment commit together. A tab can disappear at any
 * point without leaving an unfinished file or an unaccounted segment behind. */
export class RecordingStore {
  private db: IDBDatabase;
  private current: () => boolean;
  private stamp: string;
  private lease = recordingId();
  private transactions = new Set<IDBTransaction>();
  private closed = false;

  private constructor(db: IDBDatabase, owner: Owner, current: () => boolean) {
    this.db = db;
    this.current = () => !this.closed && owner.current() && current();
    this.stamp = owner.stamp;
    db.onversionchange = () => this.close();
    db.onclose = () => this.close();
  }

  static async open(owner: Owner, current: () => boolean) {
    check(current() && owner.current());
    const db = await new Promise<IDBDatabase>((resolve, reject) => {
      const request = indexedDB.open(owner.database(), 1);
      let abandoned = false;
      request.onblocked = request.onerror = () => { abandoned = true; reject(new Error("Storage busy")); };
      request.onupgradeneeded = () => {
        if (abandoned || !current() || !owner.current()) return request.transaction?.abort();
        request.result.createObjectStore("shelf").put({ stamp: owner.stamp, rules: [], files: [] }, "index");
        request.result.createObjectStore("parts");
      };
      request.onsuccess = () => {
        if (abandoned || !current() || !owner.current()) { request.result.close(); reject(new Error("Viewer changed")); }
        else resolve(request.result);
      };
    });
    return new RecordingStore(db, owner, current);
  }

  private transaction<T>(run: (tx: IDBTransaction, done: (result: T) => void) => void, write = true): Promise<T> {
    return new Promise((resolve, reject) => {
      check(this.current());
      const tx = this.db.transaction(["shelf", "parts"], write ? "readwrite" : "readonly");
      this.transactions.add(tx);
      let result: T, complete = false;
      tx.oncomplete = () => {
        this.transactions.delete(tx);
        if (complete && this.current()) resolve(result);
        else reject(new Error("Viewer changed"));
      };
      tx.onabort = () => { this.transactions.delete(tx); reject(new Error("Storage interrupted")); };
      try {
        run(tx, value => {
          if (!this.current()) return tx.abort();
          result = value;
          complete = true;
        });
      } catch { tx.abort(); }
    });
  }

  /** A short renewable lease serialises captures in tabs that lack Web Locks. */
  claim(): Promise<boolean> {
    return this.transaction((tx, done) => {
      const store = tx.objectStore("shelf"), request = store.get("lease");
      request.onsuccess = () => {
        const lease = request.result, now = Date.now();
        if (lease && lease.id !== this.lease && lease.until > now) return done(false);
        store.put({ id: this.lease, until: now + 15000 }, "lease");
        done(true);
      };
    });
  }

  private edit(change?: (shelf: Shelf, parts: IDBObjectStore) => void, locked = false): Promise<Shelf> {
    return this.transaction((tx, done) => {
      const store = tx.objectStore("shelf"), request = store.get("index"), parts = tx.objectStore("parts");
      const lease = locked ? store.get("lease") : undefined;
      (lease ?? request).onsuccess = () => {
        try {
          check(this.current() && (!locked || (lease?.result?.id === this.lease && lease.result.until > Date.now())));
          const { stamp, ...shelf } = request.result;
          check(stamp === this.stamp && validShelf(shelf));
          const count = shelf.rules.length;
          const removed = prune(shelf, Date.now());
          for (const id of removed) parts.delete(partsFor(id));
          change?.(shelf, parts);
          check(this.current() && validShelf(shelf));
          if (change || removed.length || count !== shelf.rules.length) store.put({ stamp, ...shelf }, "index");
          done(shelf);
        } catch { tx.abort(); }
      };
    });
  }

  list() { return this.edit(); }
  add(rule: RecordingRule) {
    return this.edit(shelf => {
      check(validRule(rule) && !shelf.rules.some(row => row.station === rule.station && row.kind === rule.kind &&
        row.match === rule.match && (rule.kind !== "days" || JSON.stringify(row.days) === JSON.stringify(rule.days))));
      shelf.rules.push(rule);
    });
  }
  cancel(rule: RecordingRule) {
    return this.edit(shelf => { shelf.rules = shelf.rules.filter(row => JSON.stringify(row) !== JSON.stringify(rule)); });
  }
  remove(id: string) {
    return this.edit((shelf, parts) => {
      check(shelf.files.some(file => file.id === id));
      shelf.files = shelf.files.filter(file => file.id !== id);
      parts.delete(partsFor(id));
    });
  }
  append(capture: Capture, part: LocalPart, count: number, rule?: RecordingRule) {
    check(clearTransport(part.data));
    return this.edit((shelf, parts) => {
      check(!rule || shelf.rules.some(row => JSON.stringify(row) === JSON.stringify(rule)));
      const index = appendRecording(shelf, capture, part.duration, part.data.length);
      check(index === count);
      parts.add(part.data, [capture.id, index]);
    }, true);
  }
  async read(file: Recording, seq: number): Promise<Uint8Array> {
    check(Number.isInteger(seq) && seq >= 0 && seq < file.durations.length && retained(file));
    const data = await this.transaction<Uint8Array>((tx, done) => {
      const request = tx.objectStore("parts").get([file.id, seq]);
      request.onsuccess = () => done(request.result);
    }, false);
    check(retained(file) && data instanceof Uint8Array && clearTransport(data));
    return data;
  }

  close() {
    if (this.closed) return;
    this.closed = true;
    for (const tx of this.transactions) try { tx.abort(); } catch { /* Already finished. */ }
    try {
      const store = this.db.transaction("shelf", "readwrite").objectStore("shelf"), request = store.get("lease");
      request.onsuccess = () => { if (request.result?.id === this.lease) store.delete("lease"); };
    } catch { /* A closing database expires its lease. */ }
    this.db.close();
  }
}
