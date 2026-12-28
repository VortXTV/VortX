import { transferBytes, type liveTransfer } from "../lib/liveTransfer";

type Transfer = NonNullable<ReturnType<typeof liveTransfer>>;

/** Only an explicit local selection or pasted text can start a review. */
export class TransferEditor {
  private body: HTMLElement;
  private current: () => boolean;
  private transfer: Transfer;
  private review?: NonNullable<ReturnType<Transfer["preview"]>>;
  private generation = 0;
  private raw = "";

  constructor(body: HTMLElement, transfer: Transfer, current: () => boolean) {
    this.body = body;
    this.transfer = transfer;
    this.current = current;
    this.edit();
    this.body.querySelector<HTMLElement>('[data-action="live-transfer-export"]')?.focus();
  }

  private field() { return this.body.querySelector<HTMLTextAreaElement>("#live-transfer-text"); }
  private note(text: string) { this.body.querySelector<HTMLElement>("#live-list-note")!.textContent = text; }

  private edit(message = "") {
    this.generation++;
    this.review = undefined;
    this.body.innerHTML = `<section id="live-editor" class="live-corrections" aria-labelledby="live-editor-title">
      <div class="live-guide-bar">
        <button type="button" class="chip" id="live-clear" data-action="live-transfer-back">Back to Live</button>
        <h2 id="live-editor-title">Transfer favourites and groups</h2>
      </div>
      <p class="small muted">Only visible channels in the loaded playlists are included. Personal groups become numbered
        groups of channels on the other device. Names, links and viewing history stay here. Keep your transfer private.</p>
      <div class="live-guide-bar">
        <button type="button" class="chip" data-action="live-transfer-export">Create transfer text</button>
        <button type="button" class="chip" data-action="live-transfer-download">Save file</button>
      </div>
      <label for="live-transfer-text">Copy or paste transfer text · up to 64 KB</label>
      <textarea class="field" id="live-transfer-text" rows="6" maxlength="${transferBytes}" dir="ltr"
        autocapitalize="off" autocomplete="off" autocorrect="off" spellcheck="false"></textarea>
      <div class="live-guide-bar">
        <label for="live-transfer-file">Or open a local file</label>
        <input type="file" id="live-transfer-file" accept=".json,.txt,application/json,text/plain">
        <button type="button" class="btn-primary" data-action="live-transfer-preview">Preview import</button>
      </div>
      <p role="status" id="live-list-note" class="muted small"></p>
    </section>`;
    const field = this.field()!;
    field.value = this.raw;
    field.addEventListener("input", () => { this.generation++; });
    const file = this.body.querySelector<HTMLInputElement>("#live-transfer-file")!;
    file.addEventListener("change", async () => {
      const selection = file.files?.[0], issued = ++this.generation;
      if (!selection || !this.current()) return;
      field.value = "";
      try {
        if (!selection.size || selection.size > transferBytes) throw Error();
        const bytes = await selection.arrayBuffer();
        if (issued !== this.generation || !this.current() || !field.isConnected) return;
        field.value = new TextDecoder("utf-8", { fatal: true }).decode(bytes);
        this.note("File opened. Preview the matches before merging.");
        this.body.querySelector<HTMLElement>('[data-action="live-transfer-preview"]')?.focus();
      } catch {
        if (issued === this.generation && this.current() && field.isConnected)
          this.note("Could not open this file. Choose a text file up to 64 KB.");
      }
    });
    this.note(message);
  }

  private preview() {
    this.generation++;
    this.raw = this.field()?.value ?? "";
    this.review = this.transfer.preview(this.raw);
    if (!this.review) return this.note("Invalid or mismatched transfer. Check the file, profile and installed playlists.");
    const { matched, unavailable, groups, skipped, favourites, fits, merge } = this.review;
    this.body.innerHTML = `<section id="live-editor" aria-labelledby="live-editor-title">
      <h2 id="live-editor-title">Review transfer</h2>
      <p role="status">${matched} matched · ${unavailable} unavailable</p>
      <p>${favourites} new favourites · ${groups} new groups · ${skipped} groups skipped</p>
      <p class="muted small">${!fits ? "There is no room for all of these favourites." : !merge ? "No new matches to add." :
        "Only matched channels will be added. Existing choices stay in place. Confirm within one minute."}</p>
      <div class="live-guide-bar">
        <button class="chip" type="button" id="live-clear" data-action="live-transfer-back">Back to transfer</button>
        ${merge ? '<button class="btn-primary" type="button" data-action="live-transfer-merge">Merge matches</button>' : ""}
      </div>
    </section>`;
    this.body.querySelector<HTMLElement>("#live-clear")?.focus();
  }

  cancelReview() {
    this.generation++;
    if (this.review) {
      this.edit("Preview the matches again before merging.");
      this.body.querySelector<HTMLElement>("#live-clear")?.focus();
    }
  }

  handle(node: HTMLElement): boolean | "transferred" {
    if (!this.body.contains(node) || !this.current()) return false;
    const action = node.dataset.action;
    if (action === "live-transfer-back") {
      if (!this.review) return true;
      this.edit();
      this.body.querySelector<HTMLElement>('[data-action="live-transfer-preview"]')?.focus();
    } else if (this.review) {
      if (action === "live-transfer-merge") {
        if (this.review.merge?.()) return "transferred";
        this.edit("Could not complete the transfer. Check the latest favourites, groups and device storage.");
        this.body.querySelector<HTMLElement>("#live-clear")?.focus();
      }
    } else if (action === "live-transfer-preview") this.preview();
    else if (action === "live-transfer-export" || action === "live-transfer-download") {
      this.generation++;
      const output = this.transfer.encode();
      if (!output) {
        this.note("No transferable favourites or groups, or the transfer exceeds 64 KB.");
        return false;
      }
      const field = this.field()!;
      field.value = output;
      field.focus();
      field.select?.();
      this.note("Transfer ready. Copy the text to your other device.");
      if (action === "live-transfer-download") {
        try {
          const link = document.createElement("a");
          link.href = URL.createObjectURL(new Blob([output], { type: "application/json" }));
          link.download = "live-favourites.json";
          try { link.click(); } finally { window.setTimeout(() => URL.revokeObjectURL(link.href), 1000); }
        } catch { this.note("File saving is unavailable. Copy the transfer text instead."); }
      }
    }
    return false;
  }
}
