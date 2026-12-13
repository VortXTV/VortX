// A VortX link on the title page: what the watch route adds to an ordinary open (an episode by its numbers, a time
// and a play request), and where it lands once the title's own videos are known. The page opens with Play ready
// and never starts playback by itself; the time is used when the viewer presses Play.

import type { Route } from "../lib/router";
import type { Video } from "../lib/types";
import { videoIdFor } from "../lib/vortxLink";
import { formatMediaTime, spokenDuration } from "../lib/playerTimeLabel";

/** What a link adds to the title page. Season and episode come together, on a series. */
export interface DetailLink {
  readonly season: number | null;
  readonly episode: number | null;
  /** Seconds into the title, or into the episode; null for no time. */
  readonly startSeconds: number | null;
  /** Play is ready when the page opens; playback still waits for a press. */
  readonly play: boolean;
}

/** Where a link lands on a title whose videos are known. */
export interface LinkLanding {
  /** The episode the link names, or null for a film or an episode the title does not list. */
  readonly episode: Video | null;
  /** The time Play starts at; dropped with an episode that cannot be found. */
  readonly startSeconds: number | null;
}

/** The link `route` carries for the title `type`/`id`, or null for a plain open or another title's route. */
export function detailLinkOf(route: Route, type: string, id: string): DetailLink | null {
  if (route.name !== "detail" || route.type !== type || route.id !== id) return null;
  const season = route.season !== undefined && route.episode !== undefined ? route.season : null;
  const episode = season !== null ? route.episode ?? null : null;
  const startSeconds = route.startSeconds ?? null;
  const play = route.play === true;
  if (season === null && startSeconds === null && !play) return null;
  return { season, episode, startSeconds, play };
}

/** Where `link` lands on a title: the episode it names among `videos` (first match in list order) with its time,
 *  the film itself with its time, or the page's own choice with no time when the episode is not there. */
export function linkLanding(link: DetailLink, isSeriesTitle: boolean, videos: readonly Video[]): LinkLanding {
  if (link.season !== null && link.episode !== null) {
    const id = isSeriesTitle ? videoIdFor({ season: link.season, episode: link.episode }, videos) : null;
    const episode = id === null ? undefined : videos.find((video) => video.id === id);
    return episode ? { episode, startSeconds: link.startSeconds } : { episode: null, startSeconds: null };
  }
  // The parser only gives a series a time together with an episode.
  return { episode: null, startSeconds: isSeriesTitle ? null : link.startSeconds };
}

/** The Play button's words for a link's time, shown and spoken. */
export function playFromWords(seconds: number): { text: string; spoken: string } {
  return { text: `Play from ${formatMediaTime(seconds)}`, spoken: `Play from ${spokenDuration(seconds)}` };
}
