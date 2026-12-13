import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { sourcePreferenceProfile } from "./store";
import { captureSessionOwnership, sessionOwner } from "./vault";

// These options never enter shared settings, profile looks or backups.
const defaults = { hideUnknownSize: false, hideUnknownAudio: false, guardAutoQuality: false };
export type SourcePreferences = typeof defaults;

let generation = 0;
if (typeof window !== "undefined") window.addEventListener("vortx:profile-changed", () => generation++);

function read() {
  try {
    const { session, mode, revision } = sessionOwner();
    if (mode === "blocked") return null;
    const profile = sourcePreferenceProfile(session?.account.id);
    if (!profile) return null;
    const digest = canonicalJSONHashSync([session?.account.id ?? null, profile.id, profile.binding ?? null], "source-checks-v1");
    const key = `vortx.source-checks.${digest}`;
    const raw = localStorage.getItem(key);
    const saved = raw === null ? {} : JSON.parse(raw);
    if (!saved || typeof saved !== "object" || Array.isArray(saved)) return null;
    const values = { hideUnknownSize: saved.hideUnknownSize === true, hideUnknownAudio: saved.hideUnknownAudio === true,
      guardAutoQuality: saved.guardAutoQuality === true };
    return { key, raw, values, revision, generation, id: profile.id };
  } catch { return null; }
}

export function sourcePreferences(): SourcePreferences {
  return read()?.values ?? defaults;
}

/** A rendered switch cannot edit another viewer's settings, even after switching away and back. */
export function sourcePreferenceEditor() {
  const initial = read();
  if (!initial) return null;
  const { session } = sessionOwner();
  const current = session && captureSessionOwnership(session);
  return {
    id: initial.id,
    values: initial.values,
    toggle(field: keyof SourcePreferences): void {
      const now = read();
      if (!now || now.key !== initial.key || now.revision !== initial.revision || now.generation !== initial.generation ||
          now.raw !== initial.raw || (current && !current())) return;
      try {
        localStorage.setItem(now.key, JSON.stringify({ ...now.values, [field]: !now.values[field] }));
      } catch { /* The next render reads back only persisted choices. */ }
    },
  };
}
