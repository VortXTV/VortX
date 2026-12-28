import { escapeHtml } from "../lib/dom";
import type { EpisodeChoices, EpisodeKind, SeriesChoices } from "../lib/episodeChoices";
import type { Video } from "../lib/types";

export const episodeKinds = ["recap", "filler"] as const;
export const episodeNames = { recap: "Recap", filler: "Filler" };
export const episodeHint = "Label only full recaps or filler on a series page. Leave episodes with story scenes unlabelled. Hide affects the list. Skip affects Next and autoplay. You can always play an episode yourself.";
export const episodeFailure = "Could not save this choice. Check your profile and browser storage.";

const flags = ["hide", "skip"] as const;
export function episodeToggle(action: string) {
  for (const kind of episodeKinds) for (const flag of flags) {
    if (action === flag + "-" + kind + "s") return { kind, flag };
  }
}

export function episodeButtons(editor: EpisodeChoices | SeriesChoices, kind: EpisodeKind) {
  const name = episodeNames[kind] + " episodes";
  return '<div class="episode-flags" role="group" aria-label="' + name + '">' + flags.map(flag => {
    const on = editor.flags[kind][flag];
    const label = flag === "hide" ? "Hide" : "Skip on Next";
    return '<button type="button" class="chip' + (on ? " selected" : "") + '" data-action="' + flag + "-" + kind +
      's" aria-label="' + label + ', ' + name + '" aria-pressed="' + on + '">' + (on ? "✓ " : "") + label + "</button>";
  }).join("") + "</div>";
}

export function episodeOptions(editor: SeriesChoices, editing: boolean, reveal: boolean, hidden: number) {
  const more = hidden && !editing ? '<button type="button" class="chip" data-action="show-all-episodes" aria-pressed="' +
    reveal + '">' + (reveal ? "Apply filters" : "Show all episodes · " + hidden + " hidden") + "</button>" : "";
  const panel = editing ? '<p>' + episodeHint + " Saved for this profile on this device. Select a label again to remove it.</p>" +
    episodeKinds.map(kind => '<div class="episode-choice-row"><strong>' + episodeNames[kind] + " episodes</strong>" +
      episodeButtons(editor, kind) + "</div>").join("") : "";
  return '<div class="episode-options"><div class="episode-flags"><button type="button" class="chip" data-action="episode-options" aria-expanded="' +
    editing + '">' + (editing ? "Done labelling" : "Recaps &amp; filler") + "</button>" + more + "</div>" + panel + "</div>";
}

export function labelButtons(video: Video, selected?: EpisodeKind) {
  const address = "S" + video.season + "E" + video.episode;
  return '<div class="episode-flags" role="group" aria-label="Label ' + address + '">' + episodeKinds.map(kind => {
    const on = selected === kind;
    return '<button type="button" class="chip' + (on ? " selected" : "") + '" data-action="mark-episode" data-kind="' +
      kind + '" data-video-id="' + escapeHtml(video.id) + '" aria-pressed="' + on + '" aria-label="' +
      address + ', whole episode is ' + kind + '">' + (on ? "✓ " : "") + episodeNames[kind] + "</button>";
  }).join("") + "</div>";
}
