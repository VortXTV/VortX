import type { AutoSkipKinds } from "./autoSkip";
import type { viewerLocal } from "./viewerLocal";

/** Only an explicit opt-out changes the existing delay. Keep the control bound to its original viewer and record. */
export function autoSkipKindSetting(viewer: ReturnType<typeof viewerLocal>) {
  if (!viewer?.current()) return null;
  try {
    const raw = localStorage.getItem(viewer.key);
    if (!viewer.current()) return null;
    const saved = raw === null ? null : JSON.parse(raw);
    const values: AutoSkipKinds = { intro: saved?.intro !== false, recap: saved?.recap !== false };
    return {
      values,
      toggle(kind: keyof AutoSkipKinds): boolean {
        try {
          if (!viewer.current() || localStorage.getItem(viewer.key) !== raw || !viewer.current()) return false;
          const next = { ...values, [kind]: !values[kind] };
          const text = next.intro && next.recap ? null : JSON.stringify(next);
          if (text === null) localStorage.removeItem(viewer.key);
          else localStorage.setItem(viewer.key, text);
          return viewer.current() && localStorage.getItem(viewer.key) === text && viewer.current();
        } catch { return false; }
      },
    };
  } catch { return null; }
}
