import { readCappedBytes } from "./responseBytes";
import { badgeByteLimit } from "./sourceBadgePack";

// Explicit public JSON links only. No credentials, query, port, local address, same-origin
// paths, redirects or server-side proxy. The browser must grant ordinary CORS access.
export async function readBadgeLink(raw: string, signal: AbortSignal): Promise<string> {
  const error = () => new Error("Choose a public HTTPS link ending in .json, or paste the file contents.");
  if (signal.aborted || raw.length > 2048 ||
      !/^https:\/\/[a-z0-9.-]+\/(?:[a-z0-9_~-][a-z0-9_.~-]*\/)*[a-z0-9_~-][a-z0-9_.~-]*\.json$/i.test(raw)) throw error();
  const url = new URL(raw), host = url.hostname;
  if (host === globalThis.location?.hostname || host.length > 253 || !/\.[a-z]{2,63}$/.test(host) ||
      /\.(?:localhost|local|internal|lan|home|arpa|onion|invalid)$/.test(host) ||
      host.split(".").some(part => !/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(part) || part.startsWith("xn--"))) throw error();
  const request = new AbortController(), cancel = () => request.abort();
  signal.addEventListener("abort", cancel, { once:true });
  const timer = setTimeout(cancel, 10000);
  try {
    const response = await fetch(url.href, { signal: request.signal, mode: "cors", credentials: "omit",
      referrerPolicy: "no-referrer", redirect: "error", cache: "no-store", headers: { Accept: "application/json" } });
    if (response.status !== 200 || response.redirected || response.headers.has("content-range")) {
      void response.body?.cancel().catch(() => {});
      throw error();
    }
    const bytes = await readCappedBytes(response, badgeByteLimit, request.signal);
    if (!bytes || request.signal.aborted) throw error();
    return new TextDecoder("utf-8", { fatal: true }).decode(bytes);
  } finally {
    clearTimeout(timer);
    signal.removeEventListener("abort", cancel);
  }
}
