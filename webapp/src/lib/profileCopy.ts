import { admitsPublicCatalog, catalogRefs } from "./addon";
import { addonOrder } from "./addonOrder";
import { catalogKey, openHomeChoices, openHomeViewer, type HomeWatchOptions } from "./homeChoices";
import { blankLayout, hiddenByLayout, readLayout, type HomeLayout } from "./homeLayout";
import { encodeLocalTheme, localThemeEditor } from "./localTheme";
import { activeProfile, prepareProfileCopy } from "./profiles";
import { ACCENTS, TEXT_MAX, TEXT_MIN } from "./settings";
import { hasNativeAccountProjection, libraryText } from "./store";
import type { Addon } from "./types";
import { sessionOwner } from "./vault";

export type CopyGroup = "appearance" | "layout" | "catalogues";

// Match only already loaded, enabled Home rows. Rebuild the layout from those
// local keys, flattening folders so no IDs, free text or genre queries travel.
function catalogueChoices(addons: Addon[], saved: HomeLayout, featured: string[], customOrder: boolean) {
  const keys = catalogRefs(addons.filter(admitsPublicCatalog))
    .filter(({ addon, def }) => libraryText(def.id) && libraryText(def.type) &&
      (addon.manifest.id == null || libraryText(addon.manifest.id)))
    .map(catalogKey);
  if (!keys.length || keys.length > 512 || new Set(keys).size !== keys.length) return;
  const installed = new Map(keys.map(key => [key, key]));
  const match = (ids: string[]) => ids.flatMap(id => installed.get(id) ?? []);
  const folders = new Map(saved.folders.map(folder => [folder.id, match(folder.rows)]));
  const grouped = new Set([...folders.values()].flat());
  const byPin = (a: string, b: string) => Number(saved.pinned.includes(b)) - Number(saved.pinned.includes(a));
  const roots = [...new Set([...saved.order, ...keys, ...folders.keys()])].filter(key => !grouped.has(key));
  const layout = blankLayout();
  layout.order = roots.sort(byPin).flatMap(key => folders.get(key)?.sort(byPin) ?? installed.get(key) ?? []);
  layout.hidden = keys.filter(key => hiddenByLayout(saved, key));
  // A member pin sorts only inside its folder. Promote only pinned roots.
  layout.pinned = roots.filter(key => saved.pinned.includes(key))
    .flatMap(key => folders.get(key) ?? installed.get(key) ?? []);
  const picks = match(featured);
  if (!customOrder && !match(saved.order).length && !grouped.size && !layout.hidden.length &&
      !layout.pinned.length && !picks.length) return;
  return { layout, featured: picks };
}

/** A draft has no target selector and no write until explicit confirmation. */
export function openProfileCopy(sourceId: string, addons: Addon[]) {
  try {
    const source = activeProfile(), account = sessionOwner().session?.account.id;
    if (!account || source.id !== sourceId || hasNativeAccountProjection()) return null;
    const target = prepareProfileCopy(source, account);
    if (!target) return null;
    const viewer = openHomeViewer(), theme = localThemeEditor();
    const order = addonOrder(addons, "catalog", "home");
    if (!viewer || !theme || theme.id !== sourceId || !order.bound) return null;
    const homeKey = "vortx.web.home.v1." + viewer.binding;
    const layoutKey = "vortx.web.catalog-layout.v1." + viewer.binding;
    const homeRaw = localStorage.getItem(homeKey), layoutRaw = localStorage.getItem(layoutKey);
    const choices = openHomeChoices()?.choices;
    const saved = readLayout(layoutRaw);
    const catalogues = saved && choices && catalogueChoices(order.addons, saved, choices.featured, order.custom);
    const value = choices?.watch;
    const watch: HomeWatchOptions | undefined = value && ["show", "dim", "hide"].includes(value.visibility) &&
      typeof value.split === "boolean" && typeof value.recent === "boolean"
      ? { visibility: value.visibility, split: value.split, recent: value.recent } : undefined;
    const { accentID, background, textScale } = source.look;
    const accent = ACCENTS.find(item => item.id === accentID);
    const colors = theme.saved();
    const appearance = accent && (background === "warm" || background === "oled") &&
      Number.isFinite(textScale) && textScale >= TEXT_MIN && textScale <= TEXT_MAX
      ? { accentID, background, textScale } : undefined;
    const palette = colors ? "Imported colours " + colors.accent + " · " : "";
    const preview = {
      appearance: appearance && `${palette}${accent?.label} · ${background === "oled" ? "OLED" : "Warm"} · ${Math.round(textScale * 100)}% text`,
      layout: watch && `${watch.visibility === "dim" ? "Dim" : watch.visibility === "hide" ? "Hide" : "Show"} watched titles · ${watch.split ? "Separate" : "Combined"} Continue Watching · Recently Watched ${watch.recent ? "on" : "off"}`,
      catalogues: catalogues ? `${catalogues.layout.order.length} rows · ${catalogues.layout.pinned.length} pinned · ${catalogues.layout.hidden.length} hidden · ${catalogues.featured.length} featured` : undefined,
    };
    let closed = false;
    const admitted = () => !hasNativeAccountProjection() && order.current() && theme.current() &&
      !!viewer.current() && localStorage.getItem(homeKey) === homeRaw && localStorage.getItem(layoutKey) === layoutRaw;
    function current(): boolean {
      try {
        if (!closed && target?.current() && admitted()) return true;
      } catch { /* A failed read retires the draft. */ }
      closed = true;
      return false;
    }
    if (!current()) return null;
    return {
      sourceName: source.name, preview, current,
      create(name: string, selected: Set<CopyGroup>) {
        if (!selected.size || [...selected].some(key => !preview[key]) || !current()) return null;
        closed = true;
        const withCatalogues = selected.has("catalogues") && catalogues;
        const featured = withCatalogues ? withCatalogues.featured : [];
        const options = selected.has("layout") ? watch : undefined;
        return target.create(name, selected.has("appearance") ? appearance : undefined, {
          theme: selected.has("appearance") && colors ? encodeLocalTheme(colors) : undefined,
          home: options || featured.length ? JSON.stringify({ watch: options, featured, dismissed: [] }) : undefined,
          layout: withCatalogues ? JSON.stringify(withCatalogues.layout) : undefined,
        }, admitted);
      },
    };
  } catch { return null; }
}
