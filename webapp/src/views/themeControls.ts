import { localThemeEditor, readLocalTheme, type WebPalette } from "../lib/localTheme";
import { refusalMessage, THEME_INKS } from "../lib/themeFile";

export const themeControls = `
  <div class="settings-theme">
    <input hidden type="file" id="theme-file" accept=".json,.vortxtheme,.vortx-theme,application/json" aria-label="Theme file" />
    <div id="theme-preview" hidden></div>
    <div class="settings-theme-actions">
      <button type="button" class="chip" data-action="import-theme" aria-describedby="theme-status">Choose theme file</button>
      <button type="button" class="chip selected" data-action="apply-theme" aria-describedby="theme-status" disabled hidden>Apply colours</button>
      <button type="button" class="chip" data-action="cancel-theme" disabled hidden>Cancel</button>
      <button type="button" class="chip" data-action="reset-theme" disabled hidden>Reset imported colours</button>
    </div>
    <p class="settings-row-sub" id="theme-status" role="status" aria-live="polite"></p>
  </div>`;

/** The only variable values in this sample are the validator's canonical six-digit hex colours. */
function sample(p: WebPalette): string {
  return `<div style="background:${p.canvas};border:1px solid ${p.hairline};padding:.6rem;border-radius:.6rem">
    <div style="background:${p.surface1};padding:.45rem;color:${p.accentBright}">Preview · ${p.accent}</div>
    <div style="background:${p.surface2};padding:.45rem">
      <span style="background:${p.accent};color:${THEME_INKS.inkDark};padding:.2rem .45rem;border-radius:.4rem">Selected</span>
      <span style="background:${p.surface3};color:${p.accent};padding:.2rem .45rem">More</span>
    </div>
  </div>`;
}

export function wireThemeControls(host: HTMLElement, profile: { id: string; nativeBinding?: string }) {
  const file = host.querySelector<HTMLInputElement>("#theme-file");
  if (!file) return;
  const editor = localThemeEditor();
  const status = host.querySelector<HTMLElement>("#theme-status")!;
  const tile = host.querySelector<HTMLElement>("#theme-preview")!;
  const button = (name: string) => host.querySelector<HTMLButtonElement>(`[data-action="${name}-theme"]`)!;
  const choose = button("import"), apply = button("apply"), cancel = button("cancel"), reset = button("reset");
  if (!editor || editor.id !== profile.id || editor.binding !== profile.nativeBinding) {
    choose.disabled = true;
    status.textContent = "Theme files are unavailable for this profile.";
    return;
  }
  let revision = 0;
  let draft: WebPalette | null = null;
  const preview = (next: WebPalette | null) => {
    ++revision;
    draft = next;
    tile.innerHTML = next ? sample(next) : "";
    tile.hidden = !next;
    for (const action of [apply, cancel]) action.disabled = action.hidden = !next;
  };
  const disablePresets = (disabled: boolean) => {
    host.querySelectorAll<HTMLButtonElement>('[data-action="set-accent"],[data-action="set-bg"]')
      .forEach(control => { control.disabled = disabled; });
  };
  const current = (changedKey?: string) => {
    if (!file.isConnected) return false;
    if (editor.current(changedKey)) return true;
    preview(null);
    file.value = "";
    reset.disabled = reset.hidden = choose.disabled = true;
    disablePresets(true);
    status.textContent = "Reopen Settings to see your theme.";
    return false;
  };
  const showSaved = () => {
    preview(null);
    const saved = editor.saved();
    if (!current()) return false;
    reset.disabled = reset.hidden = !saved;
    disablePresets(!!saved);
    status.textContent = saved ? `Using ${saved.accent}. Reset to use Accent and Background again.` : "";
    return true;
  };
  choose.addEventListener("click", () => {
    if (!current() || !showSaved()) return;
    file.value = "";
    file.click();
  });
  file.addEventListener("change", async () => {
    if (!current()) return;
    const picked = file.files?.length === 1 ? file.files[0] : null;
    file.value = "";
    if (!showSaved() || !picked) return;
    const reading = revision;
    status.textContent = "Checking theme…";
    const result = await readLocalTheme(picked);
    if (reading !== revision || !current()) return;
    if (!result.ok) { status.textContent = refusalMessage(result.refusal); return; }
    preview(result.colors);
    status.textContent = `Preview · ${result.colors.accent}. Colours are adjusted for contrast. Apply to use them.`;
  });
  cancel.addEventListener("click", () => {
    if (!draft || !current()) return;
    showSaved();
    choose.focus();
  });
  const save = (colors: WebPalette | null) => {
    if (!current()) return;
    if (!editor.save(colors)) {
      if (current()) status.textContent = "Could not save the change. Check browser storage and try again.";
      return;
    }
    if (!showSaved()) return;
    if (!colors) status.textContent = "Saved accent and background restored.";
    choose.focus();
  };
  apply.addEventListener("click", () => { if (draft) save(draft); });
  reset.addEventListener("click", () => { if (!reset.disabled) save(null); });
  showSaved();
  return current;
}
