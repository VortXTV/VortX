// The browser owns playback activation and its default transport. This tab only
// supplies the one explicit episode action missing from the video element.
const owners = new WeakMap<MediaSession, MediaSessionActionHandler>();

export function mountSystemNext(allowed: (confirm: boolean) => boolean, advance: () => void) {
  let session: MediaSession | undefined;
  let registered: MediaSessionActionHandler | undefined;
  let unsupported = false;
  let disposed = false;
  let dispatching = false;

  function clear() {
    const callback = registered;
    registered = undefined;
    if (!session || !callback || owners.get(session) !== callback) return;
    owners.delete(session);
    try { session.setActionHandler("nexttrack", null); }
    catch { /* A queued or retained browser callback has already lost its grant. */ }
  }

  function eligible(confirm = false) {
    try { return !disposed && !unsupported && allowed(confirm); }
    catch { return false; }
  }

  function refresh() {
    if (!eligible()) return clear();
    if (registered) return;
    try {
      session ??= globalThis.navigator?.mediaSession;
      if (typeof session?.setActionHandler !== "function") {
        unsupported = true;
        return;
      }
      const current = session;
      const callback = () => {
        if (registered !== callback || owners.get(current) !== callback || dispatching) return;
        if (!eligible(true)) return clear();
        dispatching = true;
        try { advance(); }
        finally {
          dispatching = false;
          refresh();
        }
      };
      current.setActionHandler("nexttrack", callback);
      registered = callback;
      owners.set(current, callback);
    } catch {
      // Some implementations expose MediaSession while rejecting this action.
      unsupported = true;
    }
  }

  return { refresh, dispose() { disposed = true; clear(); } };
}
