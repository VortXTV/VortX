import { canonicalPlaybackIdentity, episodeFinishKeys } from "../lib/continue-watching-dedupe";
import { rating } from "../lib/playerBrowse";
import { episodeHasAired, sortedVideos } from "../lib/series";
import type { Video } from "../lib/types";

const ROWS = 6, COLUMNS = 12;
type Numbered = Video & { season: number; episode: number };
type Cell = { video: Numbered; unavailable: "" | "Unaired" | "Unknown" };
type Row = { season: number; cells: Cell[]; total: number; page: number };
type Completions = (ids: string[]) => ReadonlySet<string>;

export function seasonLabel(season: number): string {
  return season === 0 ? "Specials" : `Season ${season}`;
}

/** Opaque IDs can be distinct stream handles but share a saved finish key. Include
 *  partial and live entries here, before reducing the listing to drawable rows. */
export function ambiguousEpisodeIds(seriesId: string, videos: Video[]): Set<string> {
  const title = { id: seriesId, type: "series" };
  const parent = canonicalPlaybackIdentity(seriesId, title.type);
  const prefix = seriesId.toLowerCase() + ":";
  const owners = new Map<string, string>(), blocked = new Set<string>();
  for (const { id, season, episode } of videos) {
    const keys = episodeFinishKeys(title, id);
    // A provider can append either an absolute number or a season and episode to
    // its own title ID, even when that ID lives outside the known namespaces.
    const normalized = id.toLowerCase();
    const known = /^((?:imdb:)?tt\d+|(?:tmdb|tvdb):(?:(?:movie|tv|series|show):)?\d+|(?:kitsu|anilist|mal|anidb):\d+):(\d+(?::\d+)?)$/.exec(normalized);
    const suffix = normalized.startsWith(prefix) ? normalized.slice(prefix.length) : known?.[2];
    const address = suffix && /^(?:(\d+):)?(\d+)$/.exec(suffix);
    if (!keys.size || canonicalPlaybackIdentity(id, title.type) === parent ||
        (known && canonicalPlaybackIdentity(known[1], title.type) !== parent) ||
        (address && (Number(address[2]) !== episode || (address[1] !== undefined && Number(address[1]) !== season)))) {
      blocked.add(id);
    }
    for (const key of keys) {
      const first = owners.get(key);
      if (first !== undefined) { blocked.add(first); blocked.add(id); }
      else owners.set(key, id);
    }
  }
  return blocked;
}

// Detail has already rejected duplicate identities and out-of-range numbers. Do not
// promote incomplete entries to Specials or count scheduled programmes as episodes.
export function chartable(video: Video, live: WeakSet<Video>): video is Numbered {
  return Number.isSafeInteger(video.season) && Number.isSafeInteger(video.episode) && !live.has(video);
}

/** Show the first, last, adjacent and halfway ranges. Even very long seasons can
 *  be traversed in logarithmically many presses without filling the TV focus order. */
function ranges(items: number, size: number, page: number, label: (index: number) => number, season?: number): string {
  const last = Math.ceil(items / size) - 1;
  if (last <= 0) return "";
  const choices = new Set([0, Math.floor(page / 2), page - 1, page, page + 1, Math.ceil((last + page) / 2), last]);
  const scope = season === undefined ? "Seasons" : seasonLabel(season) + ", episodes";
  const row = season === undefined ? "" : ` data-season="${season}"`;
  const buttons = [...choices].filter(i => i >= 0 && i <= last).sort((a, b) => a - b).map(i => {
    const start = label(i * size), end = label(Math.min(items, (i + 1) * size) - 1);
    const text = start === end ? String(start) : start + "–" + end;
    return `<button type="button" class="chip" data-action="chart-page"${row} data-page="${i}"
      aria-label="${scope} ${text}" aria-pressed="${i === page}">${text}</button>`;
  });
  return `<div class="chart-ranges" role="group" aria-label="${scope}">${buttons.join("")}</div>`;
}

function cellHtml({ video, unavailable }: Cell, protect: boolean, finished: ReadonlySet<string>): string {
  const watched = !unavailable && finished.has(video.id);
  const { season, episode } = video;
  const hidden = protect && !watched;
  const score = !unavailable && !hidden && rating(video.rating);
  const meter = score ? `<span class="chart-score" aria-hidden="true"><span style="width:${Math.round(Number(score) * 10)}%"></span></span>` : "";
  const text = unavailable || (hidden ? "Hidden" : score || "Unrated");
  const value = score ? score + " out of 10" : hidden && !unavailable ? "score hidden" : text;
  const label = (unavailable ? "" : "Jump to ") + seasonLabel(season) + ", episode " + episode +
    (unavailable ? "" : watched ? ", watched" : ", unwatched") + ", " + value;
  return `<button type="button" class="chart-cell${watched ? " watched" : ""}" data-action="chart-jump"
    data-season="${season}" data-episode="${episode}" aria-label="${label}"${unavailable ? " disabled" : ""}>
    <span>E${episode}${watched ? " ✓" : ""}</span><strong>${text}</strong>${meter}</button>`;
}

function rowHtml(row: Row, protect: boolean, finished: ReadonlySet<string>): string {
  const { season, page, cells, total } = row;
  let watched = 0;
  for (const cell of cells) if (!cell.unavailable && finished.has(cell.video.id)) watched++;
  const start = page * COLUMNS;
  const visible = cells.slice(start, start + COLUMNS);
  // Disabled cells stay inert. Give a remote one way to reach the whole row.
  const statuses = visible.every(c => c.unavailable)
    ? visible.map(c => "episode " + c.video.episode + ", " + c.unavailable).join(". ") : "";
  const stop = statuses ? ` role="group" tabindex="0" data-action="chart-status" data-season="${season}"
    aria-label="${seasonLabel(season)}, ${statuses}"` : "";
  const summary = total ? `${watched} of ${total} watched` : "0 watched · No available episodes";
  const progress = total ? `<span class="chart-progress" aria-hidden="true"><span style="width:${100 * watched / total}%"></span></span>` : "";
  return `<section class="chart-season" aria-labelledby="chart-season-${season}">
    <div class="chart-head"><h3 id="chart-season-${season}">${seasonLabel(season)}</h3>
      <span>${summary}</span>${progress}
      ${ranges(cells.length, COLUMNS, page, i => cells[i].video.episode, season)}
    </div>
    <div class="chart-cells"${stop}>${visible.map(c => cellHtml(c, protect, finished)).join("")}</div>
  </section>`;
}

/** Preserve the admitted video objects for release validation and the jump back.
 *  Fetch this viewer's local completion markers once per draw, only for visible seasons. */
export class SeasonChart {
  private readonly rows: Row[] = [];
  private page: number;
  private readonly completed: Completions;

  constructor(videos: Video[], live: WeakSet<Video>, selected: number, completed: Completions) {
    this.completed = completed;
    const now = Date.now();
    let row: Row | undefined;
    for (const video of sortedVideos(videos)) {
      if (!chartable(video, live)) continue;
      if (!row || row.season !== video.season) {
        row = { season: video.season, cells: [], total: 0, page: 0 };
        this.rows.push(row);
      }
      const unavailable = episodeHasAired(video, now) ? "" : episodeHasAired(video, Infinity) ? "Unaired" : "Unknown";
      if (!unavailable) row.total++;
      row.cells.push({ video, unavailable });
    }
    this.page = Math.max(0, Math.floor(this.rows.findIndex(row => row.season === selected) / ROWS));
  }

  private visible() {
    return this.rows.slice(this.page * ROWS, (this.page + 1) * ROWS);
  }

  move(page: number, season?: number): boolean {
    if (!Number.isInteger(page) || page < 0) return false;
    if (season === undefined) {
      if (page * ROWS >= this.rows.length) return false;
      this.page = page;
    } else {
      const row = this.visible().find(r => r.season === season);
      if (!row || page * COLUMNS >= row.cells.length) return false;
      row.page = page;
    }
    return true;
  }

  target(season: number, episode: number): Video | undefined {
    const row = this.visible().find(r => r.season === season);
    if (!row) return;
    const start = row.page * COLUMNS;
    return row.cells.slice(start, start + COLUMNS).find(c => !c.unavailable && c.video.episode === episode)?.video;
  }

  html(protect: boolean): string {
    const rows = this.visible();
    const finished = this.completed(rows.flatMap(row => row.cells.map(cell => cell.video.id)));
    return `<div class="chart-head">
      <button type="button" class="chip" data-action="season-chart" aria-expanded="true">Back to episodes</button>
      <h2 class="t-card">Ratings &amp; progress</h2>
      ${ranges(this.rows.length, ROWS, this.page, i => this.rows[i].season)}
    </div>
    <p class="chart-key">✓ Watched · Scores out of 10${protect ? " · Unwatched scores hidden" : ""}<br>
      Counts include saved completions and local marks for listed episodes. Unaired episodes and invalid dates are excluded. Select an episode to find it in the list.</p>
    ${rows.map(row => rowHtml(row, protect, finished)).join("")}`;
  }
}
