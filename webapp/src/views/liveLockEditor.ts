import { escapeHtml } from "../lib/dom";
import { guideText } from "../lib/liveGuide";
import type { LiveGroup } from "../lib/liveLineup";
import type { LiveLockDraft } from "../lib/liveLocks";
import type { LivePlaylist } from "./liveEditor";

const PAGE = 24;
export type LockPlaylist = LivePlaylist & { locks: LiveLockDraft };

function button(action: string, text: string, index?: number, label?: string) {
  return `<button class="chip" type="button" data-action="live-${action}"
    ${action === "list-back" ? 'id="live-clear"' : ""} ${index === undefined ? "" : 'data-index="' + index + '"'}
    ${label ? 'aria-label="' + escapeHtml(label) + '"' : ""}>${escapeHtml(text)}</button>`;
}

/** Locked rows never reach this editor. Even the owner sees only numbered
 * removal controls until an explicit change has been confirmed and saved. */
export class LiveLockEditor {
  private body: HTMLElement;
  private playlists: LockPlaylist[];
  private selected?: LockPlaylist;
  private groups: LiveGroup[] = [];
  private group?: LiveGroup;
  private offset = 0;
  private query = "";
  private previous?: { offset: number; query: string; index: number };
  private confirm?: () => boolean;

  constructor(body: HTMLElement, playlists: LockPlaylist[]) {
    this.body = body;
    this.playlists = playlists;
    if (playlists.length === 1) this.open(playlists[0]);
    else {
      this.render("Choose a playlist", playlists.map(({ label }, index) => button("list-source", label, index)).join(""));
      this.focus("list-source");
    }
  }

  private open(playlist: LockPlaylist): void {
    this.selected = playlist;
    this.groups = playlist.lineup.draft(playlist.channels).groups;
    this.edit();
    this.focus("list-protect");
  }

  private focus(action: string, index?: number): void {
    const target = `[data-action="live-${action}"]` + (index === undefined ? "" : `[data-index="${index}"]`);
    (this.body.querySelector<HTMLElement>(target) ?? this.body.querySelector<HTMLElement>("#live-clear"))?.focus();
  }

  private render(title: string, controls: string, content = "", back = "Cancel"): void {
    this.body.innerHTML = `<section id="live-editor" aria-labelledby="live-editor-title">
      <h2 id="live-editor-title">${escapeHtml(title)}</h2>
      <div class="live-guide-bar">${button("list-back", back)}${controls}</div>
      ${content}
    </section>`;
  }

  private edit(error = ""): void {
    const { label, locks } = this.selected!;
    const placeholder = this.group ? "Find a channel" : "Find a group";
    const protect = button("list-protect", "Protect source edits · " + (locks.edits ? "On" : "Off"));
    this.render(this.group?.name ?? "Channel locks", button("apply-list", "Review changes") + (this.group ? "" : protect),
      `<p class="muted small">${escapeHtml(label)} · Applies to every profile using this playlist on this device, even after sign-out.
        Locking a group hides its channels in every group. Unverified Live cards and links outside Live are hidden.
        Only the signed-in owner can change locks. This client has no PIN check.</p>
       ${this.group ? "" : '<p class="muted small">Protecting edits also pauses add-on changes and channel backup edits on this device.</p>'}
       <p class="muted small" id="live-list-note" role="status">${escapeHtml(error || locks.summary)}</p>
       <input type="search" class="field" id="live-list-filter" aria-label="${placeholder}" placeholder="${placeholder}"
          maxlength="100" spellcheck="false" autocomplete="off" value="${escapeHtml(this.query)}">
       <div id="live-list-rows"></div>`, this.group ? "Back to groups" : "Cancel");
    this.paint();
  }

  private paint(): void {
    const locks = this.selected!.locks;
    const rows = this.group?.channels ?? this.groups;
    const query = guideText(this.query);
    const saved = this.group || query ? [] : locks.saved;
    const matches = rows.flatMap((row, i) => !query || guideText(row.name).includes(query) ? [i] : []);
    const total = saved.length + matches.length;
    const end = Math.min(total, this.offset + PAGE);
    let html = "";
    for (let i = this.offset; i < end; i++) {
      const previous = saved[i];
      const index = matches[i - saved.length];
      const row = rows[index];
      const name = previous?.label ?? row.name;
      const text = previous ? (locks.removing(i) ? "Undo removal" : "Remove lock") : locks.selected(row) ? "Undo lock" : "Lock";
      html += `<div class="live-edit-row" role="listitem" aria-posinset="${i + 1}" aria-setsize="${total}">
        <div class="live-edit-name"><strong>${escapeHtml(name)}</strong></div><div class="live-guide-bar">
        ${!previous && !this.group ? button("list-channels", "Channels", index, "Channels in " + name) : ""}
        ${button(previous ? "list-remove" : "list-lock", text, previous ? i : index, text + " " + name)}</div></div>`;
    }
    this.body.querySelector<HTMLElement>("#live-list-rows")!.innerHTML =
      `<p role="status" class="muted small">${total ? `${this.offset + 1}–${end} of ${total}` : "No matches."}</p>
       <div role="list">${html}</div><div class="live-guide-bar">
       ${this.offset ? button("list-prev", "Previous page") : ""}${end < total ? button("list-next", "Next page") : ""}</div>`;
  }

  cancelReview(): void {
    if (!this.confirm) return;
    this.confirm = undefined;
    this.edit("Review your changes again before confirming.");
    this.focus("apply-list");
  }

  search(value: string): void {
    if (!this.selected || this.confirm) return;
    this.offset = 0;
    this.query = value.slice(0, 100);
    this.paint();
  }

  handle(node: HTMLElement): boolean | "locks-saved" {
    if (!this.body.contains(node) || node.hasAttribute("disabled")) return false;
    const op = node.dataset.action, index = Number(node.dataset.index);
    if (op === "live-list-back") {
      if (this.confirm) {
        this.confirm = undefined;
        this.edit();
        this.focus("apply-list");
      } else if (this.previous) {
        const { offset, query, index } = this.previous;
        this.previous = this.group = undefined;
        this.query = query;
        this.offset = offset;
        this.edit();
        this.focus("list-channels", index);
      } else return true;
      return false;
    }
    if (!this.selected) {
      if (op === "live-list-source" && this.playlists[index]) this.open(this.playlists[index]);
      return false;
    }
    const { locks, label } = this.selected;
    if (op === "live-apply-list" || op === "live-list-confirm") {
      if (op === "live-apply-list" && !this.confirm && (this.confirm = locks.review())) {
        this.render("Change locks for this playlist?", button("list-confirm", "Confirm changes"),
          `<p>${escapeHtml(label)}</p><p>${locks.summary}</p>
           <p class="muted small">Removing a lock makes those channels available to all profiles on this device.
             Confirm within one minute.</p>`, "Back to editing");
        this.focus("list-back");
      } else if (op === "live-list-confirm" && this.confirm?.()) return "locks-saved";
      else {
        this.confirm = undefined;
        this.edit("Changes could not be confirmed. Check this profile and device storage, then try again.");
        this.focus("apply-list");
      }
    } else if (op === "live-list-channels" && !this.group && this.groups[index]) {
      this.previous = { offset: this.offset, query: this.query, index };
      this.group = this.groups[index];
      this.query = "";
      this.offset = 0;
      this.edit();
      this.focus("list-lock");
    } else if (op === "live-list-protect") {
      locks.toggleEdits();
      this.edit();
      this.focus("list-protect");
    } else if (op === "live-list-prev" || op === "live-list-next") {
      this.offset += op === "live-list-prev" ? -PAGE : PAGE;
      this.paint();
      this.body.querySelector<HTMLElement>("#live-list-rows button")?.focus();
    } else if (op === "live-list-lock" || op === "live-list-remove") {
      const target = (this.group?.channels ?? this.groups)[index];
      if (op === "live-list-remove") locks.toggleSaved(index);
      else if (target) locks.toggle(target);
      this.paint();
      this.body.querySelector<HTMLElement>("#live-list-note")!.textContent = locks.summary;
      this.focus(op.slice(5), index);
    }
    return false;
  }
}
