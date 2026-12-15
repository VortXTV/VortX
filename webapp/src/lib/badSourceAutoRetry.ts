import { viewerLocal } from "./viewerLocal";

/** Default on, like Android's BadSourceAutoRetrySetting. Keep this viewer's choice out of account sync. */
export function badSourceAutoRetrySetting(id: string, binding?: string) {
  try {
    const viewer = viewerLocal("bad-source-auto-retry");
    if (!viewer || viewer.id !== id || viewer.binding !== binding) return null;
    const raw = localStorage.getItem(viewer.key);
    if (!viewer.current()) return null;
    const enabled = raw === null || raw === "true";
    const current = () => viewer.current() && localStorage.getItem(viewer.key) === raw && viewer.current();
    return {
      enabled,
      permitsRetry() {
        try { return enabled && current(); }
        catch { return false; }
      },
      toggle() {
        try {
          if (!current()) return false;
          const next = String(!enabled);
          localStorage.setItem(viewer.key, next);
          return viewer.current() && localStorage.getItem(viewer.key) === next && viewer.current();
        } catch { return false; }
      },
    };
  } catch { return null; }
}
