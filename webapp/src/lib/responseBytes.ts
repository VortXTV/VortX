/** The catalogue, stream and supplementary metadata limits apply to the decoded body. */
export const RESOURCE_BYTES = 8 * 1024 * 1024;

/** Read a response body, or null once it is larger than `maxBytes`: a declared length over the bound is
 *  refused without reading, and a streamed body is cancelled as soon as it passes the bound. */
export async function readCappedBytes(res: Response, maxBytes: number, signal?: AbortSignal): Promise<Uint8Array | null> {
  const declared = Number(res.headers.get("content-length") ?? "");
  if (signal?.aborted || (Number.isFinite(declared) && declared > maxBytes)) {
    void res.body?.cancel().catch(() => undefined);
    return null;
  }
  const reader = res.body?.getReader();
  if (!reader) return null;
  const cancel = () => { void reader.cancel().catch(() => undefined); };
  signal?.addEventListener("abort", cancel, { once: true });
  // Copy fragments as they arrive. Retaining an object or its backing store per
  // chunk can exhaust memory even when the decoded data is well within bounds.
  let bytes = new Uint8Array(0);
  let total = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (signal?.aborted) return null;
      if (done) break;
      if (value.byteLength > maxBytes - total) {
        cancel();
        return null;
      }
      const needed = total + value.byteLength;
      if (needed > bytes.length) {
        const next = new Uint8Array(Math.min(maxBytes, Math.max(4096, bytes.length * 2, needed)));
        next.set(bytes.subarray(0, total));
        bytes = next;
      }
      bytes.set(value, total);
      total = needed;
    }
  } finally {
    signal?.removeEventListener("abort", cancel);
    reader.releaseLock();
  }
  return total === bytes.length ? bytes : bytes.slice(0, total);
}

/** Metadata needs one complete document. Keep text so shared detail reads can parse independent trees. */
export async function readProviderText(response: Response, signal?: AbortSignal): Promise<string> {
  if (response.status === 206 || response.headers.has("content-range") || !response.body?.getReader) {
    void response.body?.cancel().catch(() => undefined);
    throw new Error("Incomplete response");
  }
  const bytes = await readCappedBytes(response, RESOURCE_BYTES, signal);
  if (signal?.aborted) throw new DOMException("Request cancelled", "AbortError");
  if (!bytes) throw new Error("Response too large");
  return new TextDecoder("utf-8", { fatal: true }).decode(bytes);
}
