/** Only the playback host can supply this short-lived capability. A catalogue
 *  row cannot grant access. The host binds the exact viewer, origin, source
 *  and output, and revokes the signal on any change. No licence transport
 *  or provider material belongs to the web client. */
export interface BrowserPlaybackApproval {
  readonly version: 1;
  readonly route: "browser";
  readonly transport: "direct-file";
  readonly signal: AbortSignal;
  readonly keySystem: string;
  readonly contentType: string;
  readonly encryptionScheme: "cenc" | "cbcs";
  decision(url: string): "approved" | "denied" | "expired" | "unknown" | "origin-denied" | "output-restricted";
  bind(session: MediaKeySession, signal: AbortSignal): Promise<boolean>;
}

type Refusal = "unsupported" | "denied" | "timeout";
const keySystems = ["com.widevine.alpha", "com.microsoft.playready", "org.w3.clearkey", "com.apple.fps"];

/** One mount, one element, at most one temporary session. Settle a cancelled
 *  caller even if the browser never settles its own capability promise. */
export function browserPlaybackKeys(video: HTMLVideoElement, url: string, approval: BrowserPlaybackApproval | null,
  current: () => boolean, refused: (reason: Refusal) => void) {
  const lifetime = new AbortController();
  const { signal } = lifetime;
  let session: MediaKeySession | undefined;
  let keys: MediaKeys | undefined;
  let ready = false;
  let finish: (ok: boolean) => void;
  const result = new Promise<boolean>(resolve => { finish = resolve; });
  const deadline = setTimeout(() => stop("timeout"), 5000);

  function attached() { return !!keys && video.mediaKeys === keys; }
  function detach() {
    if (attached()) {
      try { void video.setMediaKeys(null).catch(() => {}); } catch { /* Already detached. */ }
    }
  }

  function stop(reason?: Refusal) {
    if (signal.aborted) return;
    clearTimeout(deadline);
    lifetime.abort();
    finish(false);
    try { void session?.close().catch(() => {}); } catch { /* Already closed. */ }
    detach();
    if (reason) refused(reason);
  }

  const { keySystem, contentType, encryptionScheme, signal: owner, bind, decision } = approval ?? {};
  function approved() {
    if (signal.aborted) return false;
    try {
      if (current() && approval?.version === 1 && approval.route === "browser" && approval.transport === "direct-file" &&
          approval.keySystem === keySystem && approval.contentType === contentType && approval.encryptionScheme === encryptionScheme &&
          approval.signal === owner && owner.aborted === false && approval.bind === bind && approval.decision === decision &&
          approval.decision(url) === "approved" && !signal.aborted && !video.srcObject &&
          (!video.src || video.src === url) && (!video.currentSrc || video.currentSrc === url)) return true;
    } catch { /* An unreadable permission cannot authorise playback. */ }
    stop("denied");
    return false;
  }
  function usable() {
    const statuses = session?.keyStatuses;
    if (!statuses?.size) return false;
    for (const status of statuses.values()) if (status !== "usable") return false;
    return true;
  }
  const deny = () => stop("denied");
  function recheck() {
    if (!approved() || !ready) return;
    try { if (!attached() || !usable()) deny(); } catch { deny(); }
  }

  async function prepare() {
    if (!approval || !approved()) return deny();
    const address = new URL(url);
    if (!window.isSecureContext || window.top !== window || navigator.userActivation?.isActive !== true ||
        !keySystem || !keySystems.includes(keySystem) || !contentType || !/^video\/mp4(?:;|$)/i.test(contentType) ||
        (encryptionScheme !== "cenc" && encryptionScheme !== "cbcs") || typeof approval.bind !== "function" ||
        address.protocol !== "https:" || address.username || address.password || address.href !== url ||
        /\.(?:m3u8|mpd)$/i.test(address.pathname) || video.mediaKeys || typeof video.setMediaKeys !== "function" ||
        !["probably", "maybe"].includes(video.canPlayType(contentType))) return stop("unsupported");

    approval.signal.addEventListener("abort", deny, { once: true, signal });
    window.addEventListener("vortx:profile-changed", deny, { signal });
    window.addEventListener("pagehide", deny, { signal });
    window.addEventListener("vortx:account-sync-changed", recheck, { signal });
    video.addEventListener("timeupdate", recheck, { signal });
    const initType = keySystem === "com.apple.fps" ? "sinf" : "cenc";
    const access = await navigator.requestMediaKeySystemAccess(keySystem, [{
      sessionTypes: ["temporary"], distinctiveIdentifier: "not-allowed", persistentState: "not-allowed",
      initDataTypes: [initType], videoCapabilities: [{ contentType, encryptionScheme }],
    }]);
    if (!approved()) return;
    const config = access.getConfiguration();
    const media = config.videoCapabilities;
    if (access.keySystem !== keySystem || config.sessionTypes?.length !== 1 || config.sessionTypes[0] !== "temporary" ||
        config.persistentState !== "not-allowed" || config.distinctiveIdentifier !== "not-allowed" ||
        !config.initDataTypes?.includes(initType) || media?.length !== 1 ||
        media[0].contentType !== contentType || media[0].encryptionScheme !== encryptionScheme) return stop("unsupported");
    keys = await access.createMediaKeys();
    if (!approved()) return;
    await video.setMediaKeys(keys);
    if (!approved()) return detach(); // An old element may have completed the attachment after disposal.
    if (!attached()) return stop("unsupported");
    session = keys.createSession("temporary");
    session.addEventListener("keystatuseschange", recheck, { signal });
    void session.closed.then(deny, deny);
    if (!approved()) return;
    const bound = await approval.bind(session, signal);
    if (!approved()) return;
    if (bound !== true || !attached() || !usable()) return deny();
    ready = true;
    clearTimeout(deadline);
    finish(true);
  }
  void prepare().catch(() => stop("unsupported"));
  return {
    result,
    current() { recheck(); return ready && !signal.aborted; },
    dispose() { stop(); },
  };
}
