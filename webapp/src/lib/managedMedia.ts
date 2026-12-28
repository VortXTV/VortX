/** Each source is closed over one authorised, local snapshot. No paths or URLs. */
export type MediaSource = {
  bytes: number;
  count: number;
  read(index: number): Promise<Uint8Array | undefined>;
};
export type MediaReview = { state: "Complete" | "Partial" | "Missing" | "Unchecked"; verified: number };

function check(value: unknown): asserts value {
  if (!value) throw new Error("Media unavailable");
}

export function mediaBytes(value: number): string {
  const unit = value >= 1e9 ? 3 : value >= 1e6 ? 2 : value >= 1e3 ? 1 : 0;
  return (value / 1000 ** unit).toLocaleString(undefined, { maximumFractionDigits: 2 }) + [" B", " KB", " MB", " GB"][unit];
}

export async function siteCapacity(limit: number, estimate = () => navigator.storage.estimate()) {
  try {
    const { quota, usage } = await estimate();
    if (typeof quota === "number" && typeof usage === "number" && Number.isSafeInteger(quota) &&
        Number.isSafeInteger(usage) && quota >= usage && usage >= 0 && Number.isSafeInteger(limit) && limit >= 0)
      return Math.min(limit, quota - usage);
  } catch { /* A local limit alone cannot prove space on disk. */ }
  return null;
}

function valid(source: MediaSource) {
  return Number.isSafeInteger(source.bytes) && source.bytes > 0 && Number.isSafeInteger(source.count) && source.count > 0;
}

export async function inspectMedia(source: MediaSource, current: () => boolean): Promise<MediaReview> {
  check(valid(source));
  let seen = 0, complete = 0, verified = 0;
  for (let i = 0; i < source.count; i++) {
    check(current());
    const part = await source.read(i);
    check(current());
    if (part === undefined) continue;
    seen++;
    if (!part.length) continue;
    complete++;
    verified += part.length;
  }
  return { state: !seen ? "Missing" : complete === source.count && verified === source.bytes ? "Complete" : "Partial", verified };
}

type Picker = (options: { mode: "readwrite" }) => Promise<FileSystemDirectoryHandle>;

export function mediaPicker(): Picker | undefined {
  if (globalThis.isSecureContext !== true || document.documentElement.classList.contains("tv")) return;
  const picker = (window as Window & { showDirectoryPicker?: Picker }).showDirectoryPicker;
  if (typeof picker === "function") return picker.bind(window);
}

export const folderHint = "Choose a folder on this device. Check free space there first. " +
  "The system checks writes as they happen. Copies stay outside your profile, even after sign-out.";

/** A directory picker lets us create a new opaque name without invoking a save
 * dialog that may truncate a pre-existing file. Never enumerate or retain the folder.
 * The browser reports no volume capacity. Reserve in the staged writer, check each
 * write, then compare the committed file with the source in bounded blocks. */
export async function copyMedia(format: "ts" | "mp4", current: () => boolean,
  open: () => Promise<MediaSource>, progress: (written: number, verifying: boolean) => void,
  picker = mediaPicker()) {
  check(picker && current() && (format === "ts" || format === "mp4"));
  const folder = await picker({ mode: "readwrite" });
  check(current() && folder.kind === "directory");
  const source = await open();
  check(current() && valid(source));
  const suffix = Array.from(crypto.getRandomValues(new Uint8Array(16)), n => n.toString(16).padStart(2, "0")).join("");
  const name = (format === "ts" ? "Recording-" : "Video-") + suffix + "." + format;
  try {
    await folder.getFileHandle(name);
    throw new Error("File already exists");
  } catch (error) {
    if (!(error instanceof DOMException) || error.name !== "NotFoundError") throw error;
  }
  check(current());
  const entry = await folder.getFileHandle(name, { create: true });
  check(current() && entry.kind === "file" && entry.name === name && (await entry.getFile()).size === 0 && current());
  const writer = await entry.createWritable({ mode: "exclusive" } as FileSystemCreateWritableOptions);
  let committed = false;
  try {
    check(current());
    await writer.truncate(source.bytes);
    let offset = 0;
    for (let i = 0; i < source.count; i++) {
      check(current());
      const block = await source.read(i);
      check(current() && block && block.byteLength > 0 && offset + block.byteLength <= source.bytes);
      await writer.write(block.slice());
      check(current());
      offset += block.byteLength;
      progress(offset, false);
    }
    check(current() && offset === source.bytes);
    await writer.close();
    committed = true;
    check(current());
    const file = await entry.getFile();
    check(current() && file.size === source.bytes);
    offset = 0;
    for (let i = 0; i < source.count; i++) {
      check(current());
      const block = await source.read(i);
      check(current() && block && block.byteLength > 0 && offset + block.byteLength <= file.size);
      const copy = new Uint8Array(await file.slice(offset, offset + block.byteLength).arrayBuffer());
      check(current() && copy.length === block.length && block.every((byte, index) => byte === copy[index]));
      offset += block.byteLength;
      progress(offset, true);
    }
    check(current() && offset === file.size);
    return name;
  } finally {
    if (!committed) try { await writer.abort(); } catch { /* No success receipt for a failed write. */ }
  }
}
