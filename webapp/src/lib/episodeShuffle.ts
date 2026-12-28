import { guardEpisodeScroll } from "./episodeNavigation";
import { episodeHasAired } from "./series";
import type { Video } from "./types";

/** Keep only exact route IDs from the original listing. These provider vetoes are lost when
 *  display fields are projected and must not remove episodes from manual browsing or change Next. */
export function shuffleVetoes(series: string, rows: readonly Video[]) {
  const blocked = new Set<string>();
  const parents = ["seriesId", "seriesID", "series_id", "parentId", "parentID", "parent_id",
    "metaId", "metaID", "meta_id", "titleId", "titleID", "title_id"];
  const episodes = ["videoId", "videoID", "video_id", "episodeId", "episodeID", "episode_id"];
  const parts = ["partNumber", "part_number", "partId", "partID", "part_id"];
  function veto(value: unknown, id: string) {
    if (!value || typeof value !== "object") return false;
    const facts = value as Record<string, unknown>;
    return parents.some(key => facts[key] != null && facts[key] !== series) ||
      episodes.some(key => facts[key] != null && facts[key] !== id) || parts.some(key => facts[key] != null) ||
      (facts.type != null && facts.type !== "episode" && facts.type !== "series") ||
      ("isReleased" in facts && facts.isReleased !== true) || ("is_released" in facts && facts.is_released !== true) ||
      facts.isSpecial || facts.is_special || facts.special || facts.isTrailer || facts.is_trailer || facts.trailer === true ||
      facts.isPart || facts.is_part;
  }
  for (const row of rows) {
    if (typeof row?.id !== "string") continue;
    const hints = (row as Video & { behaviorHints?: unknown }).behaviorHints;
    if (veto(row, row.id) || veto(hints, row.id)) blocked.add(row.id);
  }
  return blocked;
}

/** Only use the series' admitted episode objects. Missing dates follow the existing playback policy. */
export function shuffleCandidates(videos: readonly Video[], season: number | null, watched: ReadonlySet<string> | null,
  excluded: (video: Video) => boolean) {
  const now = Date.now();
  return videos.filter(v => Number.isSafeInteger(v.season) && v.season! > 0 && Number.isSafeInteger(v.episode) &&
    v.episode! > 0 && (season === null || v.season === season) && !watched?.has(v.id) && !excluded(v) && episodeHasAired(v, now));
}

/** One visit, in memory only. A smaller pool may run out without exhausting other seasons. */
export function shuffleBag(random = Math.random) {
  const used = new Set<Video>();
  let last: Video | undefined;
  return (pool: readonly Video[], avoid: boolean) => {
    if (!pool.length) return;
    let choices = avoid ? pool.filter(v => !used.has(v)) : pool;
    if (!choices.length) {
      for (const v of pool) used.delete(v);
      choices = pool;
    }
    if (choices.length > 1 && last) choices = choices.filter(v => v !== last);
    last = choices[Math.floor(random() * choices.length)];
    used.add(last);
    return last;
  };
}

export interface EpisodeShuffle {
  pool: (season: number | null, avoid: boolean) => Video[];
  pick: ReturnType<typeof shuffleBag>;
  open: (video: Video, privately: boolean) => void;
}

export interface ShufflePreview {
  all: boolean;
  avoid: boolean;
  privately: boolean;
  count: number;
  video?: Video;
}

/** A suggestion never opens a source. Offer only the number until the viewer confirms that exact row. */
export function mountEpisodeShuffle(root: HTMLElement, model: EpisodeShuffle, season: number,
  nav: { shuffle?: ShufflePreview }, current: () => boolean,
  drawer?: { update: (controls: HTMLElement[]) => void; play: (video: Video) => void }) {
  const box = document.createElement("div");
  box.className = "episode-shuffle";
  box.innerHTML = `<button type="button" class="chip" data-shuffle="toggle" aria-expanded="false">Shuffle</button>
    <div class="shuffle-options" role="group" aria-label="Shuffle episodes" hidden>
      <button type="button" class="chip" data-shuffle="scope"></button>
      <button type="button" class="chip" data-shuffle="avoid">Avoid repeats</button>
      <button type="button" class="chip" data-shuffle="private">Private playback</button>
      <button type="button" class="chip" data-shuffle="again">Pick again</button>
      <button type="button" class="chip" data-shuffle="open"></button>
    </div>
    <span class="shuffle-note" role="status"></span>`;
  root.insertBefore(box, root.firstElementChild);
  guardEpisodeScroll(box);
  const options = box.querySelector<HTMLElement>(".shuffle-options")!;
  const note = box.querySelector<HTMLElement>(".shuffle-note")!;
  const controls = [...box.querySelectorAll("button")];
  const [toggle, scope, avoid, privacy, again, open] = controls;
  const pressed = (button: HTMLButtonElement, on: boolean) => {
    button.setAttribute("aria-pressed", String(on));
    button.classList.toggle("selected", on);
  };
  function paint() {
    const choice = nav.shuffle;
    toggle.setAttribute("aria-expanded", String(!!choice));
    options.hidden = !choice;
    note.textContent = "";
    if (choice) {
      scope.hidden = !season;
      scope.textContent = choice.all ? "Whole series" : "Season " + season;
      scope.setAttribute("aria-label", choice.all ? "Whole series, switch to season " + season :
        "Season " + season + ", switch to whole series");
      pressed(avoid, choice.avoid);
      pressed(privacy, choice.privately);
      const video = choice.video;
      open.hidden = !video;
      const code = video ? "S" + video.season + " E" + video.episode : "";
      open.textContent = (choice.privately ? "Private sources · " : drawer ? "Play " : "Open ") + code;
      again.hidden = choice.count <= (video ? 1 : 0);
      note.textContent = (video ?
        "Picked " + code + (choice.count === 1 ? " · Only eligible episode. " : choice.avoid ? " · Watched episodes excluded. " : ". ") :
        choice.count ? "Episode choices changed. Pick again. " :
        choice.avoid ? "No unwatched episodes here. Try another season or turn off Avoid repeats. " :
          "No eligible episodes here. Try another season. ") +
        (choice.privately ? "Direct links only. No saved history or progress. Providers can still see requests." : "");
    }
    drawer?.update(controls.filter(button => !button.closest("[hidden]")));
  }
  function close() {
    delete nav.shuffle;
    paint();
    toggle.focus({ preventScroll: true });
  }
  const pool = (choice: ShufflePreview) => model.pool(choice.all ? null : season, choice.avoid);
  function pick(choice: ShufflePreview) {
    const available = pool(choice);
    choice.count = available.length;
    choice.video = model.pick(available, choice.avoid);
    paint();
  }
  toggle.addEventListener("click", () => {
    if (!current()) return;
    if (nav.shuffle) return close();
    nav.shuffle = { all: !season, avoid: true, privately: false, count: 0 };
    pick(nav.shuffle);
    (scope.hidden ? avoid : scope).focus();
  });
  for (const button of [scope, avoid, privacy, again, open]) button.addEventListener("click", () => {
    const choice = nav.shuffle;
    if (!choice || button.hidden || !current()) return;
    if (button === open) {
      const video = choice.video;
      const available = pool(choice);
      if (!video || !available.includes(video)) {
        choice.video = undefined;
        choice.count = available.length;
        paint();
        (again.hidden ? avoid : again).focus();
        return;
      }
      delete nav.shuffle;
      if (drawer && !choice.privately) drawer.play(video);
      else model.open(video, choice.privately);
    } else if (button === privacy) {
      choice.privately = !choice.privately;
      paint();
    } else {
      if (button === scope) choice.all = !choice.all;
      if (button === avoid) choice.avoid = !choice.avoid;
      pick(choice);
      if (button.hidden) avoid.focus();
    }
  });
  paint();
  return {
    toggle,
    season(next: number) {
      if (next === season) return;
      season = next;
      delete nav.shuffle;
      paint();
    },
  };
}
