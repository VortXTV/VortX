import { escapeHtml } from "../lib/dom";
import { guardEpisodeScroll } from "../lib/episodeNavigation";
import { numberLabel, orderNames, type EpisodeLink, type Numbering, type Order } from "../lib/episodeOrders";
import type { Video } from "../lib/types";
import { blockHeldActivation } from "./sourceBadgeControls";

type Side = "provider" | "other";
const size = 8;
const pageOf = (index: number) => Math.floor(index / size);
const empty = (order: Order): EpisodeLink => ({ order, provider: [], other: [] });

/** Both columns are read from the current listing. The only navigation callback accepts an
 *  existing provider row, never an alternate ID, a stream handle or an episode to play. */
export function episodeOrderReview(model: Numbering, interactive: () => boolean) {
  let expanded = false, note = "";
  let order: Order = model.unavailable ? "aired" : model.available[0];
  let selection = empty(order), saved: EpisodeLink | undefined;
  let confirm: "remove" | "reset" | undefined;
  let cursor = -1;
  const page = { provider: 0, other: 0 };

  function clear() {
    selection = empty(order);
    cursor = -1;
    saved = confirm = undefined;
  }
  function close() { clear(); expanded = false; note = ""; }

  function mount(root: HTMLElement, refresh: () => void, locate: (video: Video) => void) {
    const active = () => root.isConnected && interactive();
    const current = () => model.unavailable || model.current();
    const retire = () => { close(); refresh(); };
    guardEpisodeScroll(root);
    root.addEventListener("keydown", blockHeldActivation);
    root.addEventListener("keydown", event => {
      if (!expanded || event.key !== "Escape" || event.altKey || event.metaKey || event.ctrlKey ||
          event.isComposing || event.keyCode === 229 || !active()) return;
      event.preventDefault();
      event.stopPropagation();
      if (!event.repeat) root.querySelector<HTMLButtonElement>("[data-numbering-back]")?.click();
    });

    function draw(focus?: string) {
      const actions = new Map<string, () => void>();
      function button(name: string, label: string, run: () => void, options = "", disabled = false) {
        if (!disabled) actions.set(name, run);
        return '<button type="button" class="chip" data-action="numbering" data-numbering="' + name + '" ' + options +
          (disabled ? " disabled" : "") + ">" + label + "</button>";
      }
      const toggle = button("toggle", expanded ? "Close numbering" : "Review numbering", () => {
        if (expanded) close();
        else expanded = true;
        draw("toggle");
      }, 'aria-expanded="' + expanded + '"' + (expanded && !confirm ? " data-numbering-back" : ""));
      function content() {
        if (model.unavailable) return "<p>No verified alternate order is available. Provider numbers stay in place.</p>";
        const { provider, available, alternatives, sourceName } = model;
        const rows = { provider, other: alternatives[order] };
        const names = { provider: "Provider", other: orderNames[order] };
        const describe = (side: Side) => selection[side].map(i => numberLabel(rows[side][i])).join(", ") || "Choose episodes";
        const selected = names.provider + " " + describe("provider") + " ↔ " + names.other + " " + describe("other");
        const caption = '<p><strong>' + escapeHtml(sourceName) + '</strong> · Saved only for this profile on this device. ' +
          "Links add labels and help find episodes. Playback order and watch history stay the same.</p>";
        if (model.invalid) return caption + '<p role="alert">Saved numbering cannot be read. Check browser storage.</p>';
        function change(action: "add" | "remove" | "reset") {
          const link = action === "add" ? selection : saved;
          if (model.unavailable || !model.change(action, link)) {
            note = "Could not save this choice. Check the catalogue, profile and browser storage.";
            confirm = undefined;
            if (!current()) return retire();
            draw("toggle");
            return;
          }
          if (action === "add") saved = selection;
          else clear();
          note = action === "add" ? "Link saved." : action === "reset" ? "Series links reset." : "Link removed.";
          refresh();
          draw(action === "add" ? "clear" : "order-" + order);
        }
        if (confirm) {
          const action = confirm;
          const question = action === "reset" ? "Remove all numbering links for this series?" : "Remove this link? " + selected;
          return caption + '<p role="alert">' + question + '</p><div class="episode-flags">' +
            button("cancel", "Cancel", () => { confirm = undefined; draw(action); }, "data-numbering-back") +
            button("confirm", action === "remove" ? "Remove link" : "Reset series", () => change(action)) + "</div>";
        }
        const reset = model.hasLinks() ? button("reset", "Reset series links", () => { confirm = "reset"; draw("cancel"); }) : "";
        if (model.stale) return caption + '<p role="status">The catalogue changed or a link has multiple owners. ' +
          'Reset these links before reviewing the new numbers.</p><div class="episode-flags">' + reset + "</div>";

        function pick(side: Side, i: number, moving = false) {
          if (model.unavailable) return;
          const existing = model.owner(order, side, i);
          if (moving || saved || existing) clear();
          if (existing) {
            saved = selection = existing;
            note = "Already linked. Remove this link to choose a different match.";
            page.provider = pageOf(side === "provider" ? i : existing.provider[0]);
            page.other = pageOf(side === "other" ? i : existing.other[0]);
          } else {
            if (moving) note = "No link yet.";
            const list = selection[side];
            selection[side] = list.includes(i) ? list.filter(index => index !== i) : [...list, i].sort((a, b) => a - b);
            page[side] = pageOf(i);
          }
          cursor = side === "other" && selection.other.includes(i) ? i : selection.other[0] ?? -1;
          draw(side + "-" + i);
        }

        function column(side: Side) {
          const first = page[side] * size, entries = rows[side], title = names[side];
          const last = pageOf(entries.length - 1);
          const move = (name: string, label: string, to: number) => button(side + "-" + name, label, () => {
            page[side] = to;
            draw(side + "-" + to * size);
          }, 'aria-label="' + title + ", " + label + ' page"', to < 0 || to > last || to === page[side]);
          const paging = last ? '<div class="episode-flags">' + move("first", "First", 0) +
            move("previous", "Previous", page[side] - 1) + move("next", "Next", page[side] + 1) + move("last", "Last", last) +
            "<span>" + (page[side] + 1) + " of " + (last + 1) + "</span></div>" : "";
          const cells = entries.slice(first, first + size).map((row, offset) => {
            const i = first + offset;
            const linked = !model.unavailable && model.owner(order, side, i);
            const on = selection[side].includes(i);
            const label = numberLabel(row) + (linked ? " · Linked" : "");
            return button(side + "-" + i, (on ? "✓ " : "") + label, () => pick(side, i),
              'aria-label="' + title + " " + label + '" aria-pressed="' + on + '"');
          }).join("");
          return '<div role="group" aria-label="' + title + ' episodes"><strong>' + title + " · " + entries.length +
            '</strong><div class="episode-flags">' + cells + "</div>" + paging + "</div>";
        }
        const choose = available.map(kind => button("order-" + kind, orderNames[kind], () => {
          order = kind;
          page.other = 0;
          clear();
          draw("order-" + kind);
        }, 'aria-pressed="' + (order === kind) + '"')).join("");
        const { provider: left, other: right } = selection;
        const complete = left.length && right.length;
        const mismatch = left.length > 1 && right.length > 1 ? "Choose only one episode on one side." :
          complete && !model.agrees(selection) ? "The source identifies a different record. Match the exact episode." : "";
        const type = left.length > 1 ? "Combined" : right.length > 1 ? "Split" :
          complete && describe("provider") !== describe("other") ? "Different numbers" : complete ? "Same numbers" : "";
        const move = (name: string, label: string, i: number) => button(name, label, () => pick("other", i, true),
          'aria-label="' + label + " in " + names.other + ' order"', i < 0 || i >= rows.other.length);
        const navigate = cursor < 0 ? "" : move("earlier", "Earlier", cursor - 1) + move("later", "Later", cursor + 1);
        const targets = saved ? saved.provider.map(i => button("find-" + i, "Find " + numberLabel(provider[i]), () => {
          // Do not restore the trigger during Detail's redraw. A second focus move
          // from that restored button would reveal the episode's concealed artwork.
          if (document.activeElement instanceof HTMLElement) document.activeElement.blur();
          if (!active() || !current()) return;
          close();
          locate(provider[i]);
        })).join("") : "";
        return caption + '<div class="episode-flags" role="group" aria-label="Compare with">' + choose + "</div>" +
          "<p>Choose records on both sides. For split or combined episodes, select multiple parts on one side. " +
          "Select a linked number to see its match.</p>" +
          '<div class="numbering-columns">' + column("provider") + column("other") + "</div>" +
          '<p role="status">' + [note, mismatch || type, selected].filter(Boolean).join(" · ") + "</p>" +
          '<div class="episode-flags">' + navigate + targets +
          button("save", "Save link", () => change("add"), "", !!saved || !complete || !!mismatch) +
          button("clear", "Clear selection", () => { clear(); draw("order-" + order); }) +
          (saved ? button("remove", "Remove link", () => { confirm = "remove"; draw("cancel"); }) : "") + reset + "</div>";
      }
      root.innerHTML = '<div class="episode-flags">' + toggle + "</div>" +
        (expanded ? '<div class="numbering-content">' + content() + "</div>" : "");
      for (const item of root.querySelectorAll<HTMLButtonElement>("[data-numbering]")) {
        const name = item.dataset.numbering!;
        const run = actions.get(name);
        if (!run) continue;
        item.addEventListener("click", event => {
          event.stopPropagation();
          if (!root.contains(item) || !active()) return;
          if (!current()) return retire();
          note = "";
          run();
        });
        if (name === focus) {
          item.focus({ preventScroll: true });
          item.scrollIntoView({ block: "nearest", inline: "nearest" });
        }
      }
    }
    draw();
  }

  return { mount, close, label: (video: Video) => model.unavailable ? "" : model.label(video),
    current: () => model.unavailable || model.current(), key: model.unavailable ? undefined : model.key };
}
