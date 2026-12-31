import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { viewerRefresh } from "./viewerLocal";
import { sourcePreferenceProfile } from "./store";
import { canDisplaySavedPosters, captureSessionOwnership, sessionOwner } from "./vault";

// These options never enter shared settings, profile looks or backups.
const defaults = { hideUnknownSize: false, hideUnknownAudio: false, guardAutoQuality: false };
export type SourcePreferences = typeof defaults & { lookUpOnFocus?: boolean };

let generation = 0;
let observedSlot: string | undefined;
const refresh = viewerRefresh(() => generation++);
if (typeof window !== "undefined") {
  window.addEventListener?.("vortx:profile-changed", refresh.changed);
  window.addEventListener?.("storage", ({ key }) => {
    if (key === null || key === "vortx.web.profiles.v1" || key?.startsWith("vortx.web.activeProfile.v1")) generation++;
  });
}

function readCurrent(editor: boolean, owns?: () => boolean) {
  try {
    const { session, mode, revision } = sessionOwner();
    if (mode === "blocked" || (!session && mode !== "guest")) return null;
    const epoch = generation;
    const profile = sourcePreferenceProfile(session?.account.id);
    // A storage event can lag a sign-in in another tab. Check the actual descriptor
    // and tab key before reading the record, including when the cached viewer is a guest.
    if (!profile || !canDisplaySavedPosters(revision)) return null;
    const digest = canonicalJSONHashSync([session?.account.id ?? null, profile.id, profile.binding ?? null], "source-checks-v1");
    const key = `vortx.source-checks.${digest}`;
    const raw = localStorage.getItem(key);
    const saved = raw === null ? {} : JSON.parse(raw);
    if (!saved || typeof saved !== "object" || Array.isArray(saved) || (owns && !owns())) return null;
    // Confirm the same selection before returning a saved record or accepting an
    // edit, including a first write. A missing read-only record gives only defaults.
    if (editor || raw !== null) {
      const live = sourcePreferenceProfile(session?.account.id);
      if (!live || live.id !== profile.id || live.owner !== profile.owner || live.binding !== profile.binding) return null;
    }
    if (!canDisplaySavedPosters(revision) || epoch !== generation) return null;
    const slot = `${revision}:${profile.owner}:${digest}`;
    if (slot !== observedSlot) {
      observedSlot = slot;
      generation++;
    }
    const values = { hideUnknownSize: saved.hideUnknownSize === true, hideUnknownAudio: saved.hideUnknownAudio === true,
      guardAutoQuality: saved.guardAutoQuality === true, ...(saved.lookUpOnFocus === true ? { lookUpOnFocus: true } : {}) };
    return { key, raw, values, revision, generation, id: profile.id, profile };
  } catch { return null; }
}

function read(editor = false, owns?: () => boolean) {
  const snapshot = readCurrent(editor, owns);
  // A failed observation retires controls already on screen, even if storage recovers.
  if (!snapshot) generation++;
  return snapshot;
}

export function sourcePreferences(): SourcePreferences {
  return read()?.values ?? defaults;
}

/** A decision belongs to the original viewer and exact stored settings. */
function captureChecks() {
  const initial = read(true);
  if (!initial) return null;
  const { session, mode } = sessionOwner();
  refresh.capture(initial.profile, initial.revision, session?.account.id);
  const captured = generation;
  const owns = session ? captureSessionOwnership(session) : () => mode === "guest" && canDisplaySavedPosters(initial.revision);
  let retired = false;
  const current = (write = false) => {
    if (retired || generation !== captured) return null;
    const now = read(true, write ? owns : undefined);
    if (now && now.key === initial.key && now.revision === initial.revision &&
        now.generation === captured && now.raw === initial.raw) return now;
    retired = true;
    return null;
  };
  return { id: initial.id, current };
}

/** A playback offer may inspect the original record but cannot write it. */
export function captureSourceChecks(): () => boolean {
  const snapshot = captureChecks();
  return () => !!snapshot?.current();
}

/** A rendered switch cannot edit another viewer's settings, even after switching away and back. */
export function sourcePreferenceEditor() {
  const snapshot = captureChecks();
  if (!snapshot) return null;
  const { id, current } = snapshot;
  return {
    id,
    get values(): SourcePreferences { return current()?.values ?? defaults; },
    toggle(field: keyof SourcePreferences): void {
      const now = current(true);
      if (!now) return;
      try {
        const values: SourcePreferences = now.values;
        localStorage.setItem(now.key, JSON.stringify({ ...values, [field]: !values[field] }));
        window.dispatchEvent(new Event("vortx:source-checks-changed"));
      } catch { /* The next render reads back only persisted choices. */ }
    },
  };
}
