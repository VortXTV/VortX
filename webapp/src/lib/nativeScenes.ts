import { bounded } from "./nativeReplay";
import type { captureNativeReplay } from "./desktop";
import { sceneMenu, type SceneIdentity } from "./sceneMenu";

/** Marks come from a fresh position sample. The supervisor applies them against
 *  the exact playing file. Progress events only establish its duration. */
export function nativeScenes(menu: HTMLElement, driver: NonNullable<ReturnType<typeof captureNativeReplay>>,
  identity: SceneIdentity, current: () => boolean) {
  const apply = driver.scenes;
  if (!apply) return;
  let retired = false, armed = false, revision = 0, duration = 0;
  const view = sceneMenu(menu, identity, {
    captions: false, current,
    now: async () => {
      const sample = await bounded(driver.position());
      if (sample?.durationMs === duration && !retired && current()) return sample.positionMs;
    },
    changed(plan, ms) {
      const rows = plan.enabled ? plan.ranges : [];
      if (!ms) retired = true;
      if (!rows.length && !armed) return;
      const token = ++revision;
      armed = true;
      void bounded(apply!(rows, ms)).then(ok => {
        if (token !== revision) return;
        if (ok) armed = !!rows.length;
        else if (!retired && current()) {
          view?.note("Could not update native playback. Reopen this file to try again.");
          if (rows.length) void apply!([], 0);
        }
      });
    },
  });
  if (!view) return;
  function progress(ms: number) {
    if (retired) return;
    if (!view?.current()) return view?.dispose();
    if (ms === duration) return;
    if (!view.load(ms)) return view.dispose();
    duration = ms;
  }
  function refresh() {
    if (retired || duration || !current()) return;
    void bounded(driver.position()).then(sample => { if (sample && !duration) progress(sample.durationMs); });
  }
  refresh();
  return { refresh, progress, dispose: view.dispose };
}
