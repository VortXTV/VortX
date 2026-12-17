import { offlineDecision, type OfflineHost } from "./offlineStorage";

// Unmounted foreground prototype. The caller supplies a private, per-viewer
// directory and a grant for one clear file. This module never requests access,
// accepts a source URL, or falls back to a stream. Only synthetic fixtures call it.
interface Scope {
  report: OfflineHost;
  generation: number;
  permitted: boolean;
  visible: boolean;
  // The host assigns a private opaque slot per viewer and authorised file.
  slot: string;
  digest: string;
}
interface Receipt { handle: string; generation: number; bytes: number; digest: string }
const maxBytes = 4 * 1024 * 1024;
async function fingerprint(file: Blob): Promise<string> {
  const hash = await crypto.subtle.digest("SHA-256", await file.arrayBuffer());
  return Array.from(new Uint8Array(hash), n => n.toString(16).padStart(2, "0")).join("");
}

export function localFileSlot(directory: Pick<FileSystemDirectoryHandle, "getFileHandle" | "removeEntry">, scope: () => Scope) {
  const { generation, slot, digest } = scope();
  function admitted(receipt: Receipt, operation: "save" | "read" | "clear"): boolean {
    const current = scope();
    return current.visible === true && current.permitted === true && Number.isSafeInteger(generation) && generation > 0 &&
      current.generation === generation && receipt.generation === generation && receipt.bytes <= maxBytes &&
      current.slot === slot && receipt.handle === slot && current.digest === digest && receipt.digest === digest &&
      /^[a-f\d]{8}(?:-[a-f\d]{4}){3}-[a-f\d]{12}$/.test(receipt.handle) && /^[a-f\d]{64}$/.test(receipt.digest) &&
      offlineDecision(current.report, { operation, bytes: receipt.bytes }).action === "admit";
  }

  async function read(input: Receipt): Promise<Blob | null> {
    try {
      const receipt = { ...input };
      if (!admitted(receipt, "read")) return null;
      const entry = await directory.getFileHandle(receipt.handle);
      if (!admitted(receipt, "read")) return null;
      const file = await entry.getFile();
      if (file.size !== receipt.bytes || !admitted(receipt, "read") || await fingerprint(file) !== receipt.digest) return null;
      return admitted(receipt, "read") ? file : null;
    } catch { return null; }
  }

  return {
    async save(file: Blob): Promise<Receipt | null> {
      let writer: FileSystemWritableFileStream | undefined;
      try {
        if (!(file instanceof Blob) || !file.size || file.size > maxBytes) return null;
        const receipt = { handle: slot, bytes: file.size, generation, digest };
        if (!admitted(receipt, "save") || await fingerprint(file) !== digest) return null;
        if (!admitted(receipt, "save")) return null;
        const entry = await directory.getFileHandle(receipt.handle, { create: true });
        if (!admitted(receipt, "save")) return null;
        writer = await entry.createWritable();
        if (!admitted(receipt, "save")) return null;
        await writer.write(file);
        if (!admitted(receipt, "save")) return null;
        await writer.close();
        writer = undefined;
        return await read(receipt) ? receipt : null;
      } catch { return null; }
      finally { try { await writer?.abort(); } catch { /* A failed write does not produce a receipt. */ } }
    },
    read,
    async clear(input: Receipt): Promise<boolean> {
      try {
        const receipt = { ...input };
        if (!admitted(receipt, "clear") || !await read(receipt) || !admitted(receipt, "clear")) return false;
        await directory.removeEntry(receipt.handle);
        return true;
      } catch { return false; }
    },
  };
}
