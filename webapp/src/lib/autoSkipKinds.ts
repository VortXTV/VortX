import type { AutoSkipKinds } from "./autoSkip";
import type { viewerLocal } from "./viewerLocal";

export const INTRO_PROMPT_LIMIT = 10;

function promptSeconds(value: unknown): number {
  return typeof value === "number" && Number.isInteger(value)
    ? Math.max(-INTRO_PROMPT_LIMIT, Math.min(INTRO_PROMPT_LIMIT, value)) : 0;
}

/** Keep both local skip switches and the prompt timing bound to their original viewer and record. */
export function autoSkipKindSetting(viewer: ReturnType<typeof viewerLocal>) {
  if (!viewer?.current()) return null;
  try {
    let raw = localStorage.getItem(viewer.key);
    if (!viewer.current()) return null;
    let saved: { intro?: unknown; recap?: unknown; introPromptSeconds?: unknown } | null = null;
    try { if (raw !== null) saved = JSON.parse(raw); }
    catch { /* Show defaults without repairing a damaged record until the viewer chooses to save. */ }
    const values: AutoSkipKinds = { intro: saved?.intro !== false, recap: saved?.recap !== false };
    let offset = promptSeconds(saved?.introPromptSeconds);
    const save = (next: AutoSkipKinds, seconds: number): boolean => {
      try {
        if (!viewer.current() || localStorage.getItem(viewer.key) !== raw || !viewer.current()) return false;
        const text = seconds ? JSON.stringify({ ...next, introPromptSeconds: seconds }) :
          next.intro && next.recap ? null : JSON.stringify(next);
        if (text === null) localStorage.removeItem(viewer.key);
        else localStorage.setItem(viewer.key, text);
        if (!viewer.current() || localStorage.getItem(viewer.key) !== text || !viewer.current()) return false;
        raw = text;
        offset = seconds;
        Object.assign(values, next);
        return true;
      } catch { return false; }
    };
    return {
      values,
      get introPromptSeconds() { return offset; },
      setIntroPrompt(seconds: number) { return save(values, promptSeconds(seconds)); },
      toggle(kind: keyof AutoSkipKinds) { return save({ ...values, [kind]: !values[kind] }, offset); },
    };
  } catch { return null; }
}
