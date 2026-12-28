import { movieCountSlot, nativeOfflineKey, offlineGrant, seriesLocalKey } from "./profiles";
import { sessionOwner } from "./vault";
import { viewerLocal } from "./viewerLocal";

export interface OfflineViewer { key: string; scope: string; current(): boolean }

/** A remembered navigation row is insufficient. Use the live account/guest,
 *  generation, selected viewer, adult access and every shared parent binding. */
export function offlineViewer(): OfflineViewer | null {
  try {
    const { session, mode } = sessionOwner();
    if ((mode !== "guest" && mode !== "persisted") || (session && !session.dataKey.length)) return null;
    const viewer = viewerLocal("offline");
    if (!viewer) return null;
    const { id, binding } = viewer;
    const slot = movieCountSlot(id);
    if (slot === null) return null;
    const scope = seriesLocalKey("offline", session, id, binding);
    const key = binding ? nativeOfflineKey(slot, session) : scope;
    let grant = localStorage.getItem(key);
    let live = true;
    const current = () => {
      if (!live) return false;
      try {
        const next = localStorage.getItem(key);
        live = (grant === null || grant === next) && viewer.current() && movieCountSlot(id) === slot && offlineGrant(key);
        grant = next;
      } catch { live = false; }
      return live;
    };
    return current() ? {key, scope, current} : null;
  } catch { return null; }
}
