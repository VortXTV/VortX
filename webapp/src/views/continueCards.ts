import { displayText } from "../lib/displayText";
import { finishModes, primaryActions, rowFields, type ContinueOptions, type ContinueView } from "../lib/continueView";
import { escapeHtml } from "../lib/dom";
import type { CWEntry } from "../lib/store";

const labels = {
  all: "All", "30": "30 min", "60": "60 min", "120": "120 min", idle: "Idle 30+ days",
  latest: "Last aired first", art: "Artwork", badges: "Status badges", labels: "Title labels",
  play: "Play", details: "Details", sources: "Choose a source",
};

export function continueTools(view: ContinueView, expanded: boolean): string {
  if (!view.facts.size) return "";
  const { options } = view;
  const button = (field: keyof typeof labels, selected: boolean) => {
    const label = Number(field) ? ` aria-label="Finish within ${labels[field]}"` : "";
    return `<button type="button" class="board-unhide" id="cw-${field}" data-cw="${field}" aria-pressed="${selected}"${label}>${labels[field]}</button>`;
  };
  return `<div class="cw-tools" role="group" aria-label="Continue Watching options">
    <div class="cw-choices">
      <span>Finish within</span>
      ${finishModes.map(mode => button(mode, options.mode === mode)).join("")}
      ${button("latest", options.latest)}
      <button type="button" class="board-unhide" id="cw-options" data-cw="options" aria-expanded="${expanded}" aria-controls="cw-preferences">Row options</button>
    </div>
    <div id="cw-preferences"${expanded ? "" : " hidden"}>
      <div class="cw-choices" role="group" aria-label="Show on these cards"><span>Show</span>
        ${rowFields.map(field => button(field, options[field])).join("")}</div>
      <div class="cw-choices" role="group" aria-label="Primary action"><span>On click, tap or OK</span>
        ${primaryActions.map(action => button(action, options.action === action)).join("")}</div>
      <p>For this profile on this device. Episode dates and counts use listings already opened in Details.</p>
    </div>
    <span role="status" id="cw-status">${!view.rows.length ? "No matches. Choose All to see every title." : ""}</span>
  </div>`;
}

export function editContinueOptions(options: ContinueOptions, field: string): ContinueOptions | undefined {
  for (const mode of finishModes) if (field === mode) return { ...options, mode };
  for (const action of primaryActions) if (field === action) return { ...options, action };
  for (const key of [...rowFields, "latest"] as const) if (field === key) return { ...options, [key]: !options[key] };
}

const date = (at: number) => new Date(at).toISOString().slice(0, 10);

export function continueCard(row: CWEntry, view: ContinueView) {
  const { options } = view;
  const info = view.facts.get(row)!;
  const action = row.type !== "movie" && row.type !== "series" ? "details" : options.action;
  const verb = action === "play" ? "Resume" : labels[action] + " for";
  const lines = row.upNextAfter ? ["Up next", info.episode] :
    [info.episode, info.minutes !== undefined ? info.minutes + " min left" : "Time unknown"];
  if (options.mode === "idle" && info.idleDays !== undefined) lines.push("Idle " + info.idleDays + " days");
  if (info.remaining !== undefined) lines.push(info.remaining + " aired left");
  if (options.latest && row.type === "series") lines.push(info.lastAir === undefined ? "Last aired unknown" : "Last aired " + date(info.lastAir));
  if (info.nextAir !== undefined) lines.push("Next " + date(info.nextAir) + " · in " + info.days + (info.days === 1 ? " day" : " days"));
  const status = lines.filter(Boolean).join(" · ");
  const progress = Number.isFinite(row.position) && row.position > 0 && Number.isFinite(row.duration) && row.duration >= row.position
    ? ", " + Math.round(100 * row.position / row.duration) + "% watched" : "";
  return { ...options, action, spoken: escapeHtml(verb + " " + displayText(row.name) + ", " + status + progress),
    badge: options.badges ? `<span class="cw-badge">${escapeHtml(status)}</span>` : "" };
}

export type ContinueCard = ReturnType<typeof continueCard>;
