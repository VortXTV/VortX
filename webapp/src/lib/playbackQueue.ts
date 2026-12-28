import { onDemandPermitted } from "./addon";
import { captureMetadataScope } from "./addonOrder";
import { canonicalPlaybackIdentity, continueWatchingIdentityKeys } from "./continue-watching-dedupe";
import { reliableMetadata } from "./continueView";
import { plainDisplayText } from "./displayText";
import { episodeChoices, episodeLabelIdentity } from "./episodeChoices";
import { recommendationCard, recommendationFacts } from "./familyPicker";
import { hiddenRecommendations } from "./hiddenRecommendations";
import { liveLocks } from "./liveLocks";
import { releaseWithheld, stationAllowed } from "./liveMultiviewPolicy";
import { canonicalJSONHashSync, newProfileEditEventID } from "./nativeProfileEvents";
import { activeProfile, movieCountSlot, seriesLocalKey, titleChoicesRetired } from "./profiles";
import type { Route } from "./router";
import { searchPageKey } from "./searchIntent";
import { episodeHasAired, movieVideoID } from "./series";
import type { Addon, MetaItem, Video } from "./types";
import { sessionOwner } from "./vault";
import { MAX_EPISODE, MAX_SEASON } from "./vortxLink";
import { historyId } from "./watchHistoryFile";

export const queueLimit = 100;
export const playlistLimit = 20;
const storageLimit = 1_200_000;
type Item = { id: string; name: string; provider: string; edition: string };
export type QueueTarget = Item & ({ type: "movie" } |
  { type: "series"; season: number; episode: number; video: string });
export type SavedPlaylist = { name: string; rows: QueueTarget[] };
type Contents = { queue: QueueTarget[]; lists: SavedPlaylist[] };
type Archive = Contents & { owner: string; revision: string };

const digest = (value: unknown) => typeof value === "string" && /^[a-f0-9]{64}$/.test(value);
const clean = (value: unknown, max: number): value is string => typeof value === "string" &&
  !!value && value.length <= max && value === value.trim() && plainDisplayText(value) === value &&
  !/[<>\p{Cc}\p{Cf}\ud800-\udfff]|[\\/]{2}|%[\da-f]{2}|www\.|\b(?:https?|ftp|file|content|data|magnet|rtsp|smb|javascript|blob):|(?:^|\W)(?:(?:(?:access|refresh)[_-]?)?token|session|cookie|credentials?|pass(?:word|phrase)|secret|(?:api[_-]?)?key|auth(?:ori[sz]ation)?)\s*[=:]|\bbearer\s/iu.test(value);
export const playlistName = (name: unknown) => clean(name, 60);
const providerKey = (addon: Addon) =>
  canonicalJSONHashSync([addon.transportUrl, addon.manifest.id], "queue-provider-v1");

function valid(row: QueueTarget) {
  if (!row || !historyId(row.id) || !clean(row.id, 256) || !clean(row.name, 180) || row.id === row.name ||
      !digest(row.provider) || !digest(row.edition) || !recommendationFacts(row)) return false;
  const [identity] = continueWatchingIdentityKeys(row);
  if (!identity || canonicalPlaybackIdentity(row.id, row.type) !== identity) return false;
  return row.type === "movie" ? Object.keys(row).length === 5 :
    row.type === "series" && Object.keys(row).length === 8 && digest(row.video) &&
      Number.isSafeInteger(row.season) && row.season >= 0 && row.season <= MAX_SEASON &&
      Number.isSafeInteger(row.episode) && row.episode > 0 && row.episode <= MAX_EPISODE;
}

function validContents({ queue, lists }: Contents) {
  const rows = (items: QueueTarget[]) => Array.isArray(items) && items.length <= queueLimit && items.every(valid);
  return rows(queue) && Array.isArray(lists) && lists.length <= playlistLimit &&
    lists.every(list => playlistName(list?.name) && Object.keys(list).length === 2 && rows(list.rows)) &&
    new Set(lists.map(list => list.name.toLowerCase())).size === lists.length;
}

// A saved provider key names an installation. Its permissions may have changed since the last read.
function providerPermits(provider: Addon, type: string, id: string): boolean {
  try {
    return !!provider.transportUrl && !!provider.manifest.id?.trim() && !releaseWithheld(provider.manifest) &&
      onDemandPermitted(provider, type, id);
  } catch { return false; }
}

// Use the admitted Detail response, before its episode projection discards provider vetoes.
// The snapshot retains no artwork, raw episode handle, provider address or source information.
export function queueTarget(meta: MetaItem, provider: Addon, video: Video | null): QueueTarget | undefined {
  try {
    const { id, type, videos } = meta;
    if ((type !== "movie" && type !== "series") || !recommendationCard(meta, type) ||
        !providerPermits(provider, type, id) ||
        !stationAllowed(meta) || releaseWithheld(meta) || !recommendationFacts(meta) ||
        (videos != null && !Array.isArray(videos))) return;
    const name = plainDisplayText(meta.name).trim();
    const target = { id, name, provider: providerKey(provider) };
    const permitted = (row: Video) => stationAllowed(row) && !releaseWithheld(row) && recommendationFacts(row) && episodeHasAired(row);
    const videoKey = (row: Video) => searchPageKey({ ...row, type, name: row.title ?? row.name ?? "" });
    if (type === "movie") {
      if (video || (videos?.length && (videos.length !== 1 || !permitted(videos[0]) ||
          videos[0].season != null || videos[0].episode != null ||
          (videos[0].id !== id && videos[0].id !== movieVideoID(type, id, meta, null, false))))) return;
      const row = { ...target, type, edition: canonicalJSONHashSync([searchPageKey(meta),
        videos?.length ? videoKey(videos[0]) : null], "queue-edition-v1") } as const;
      return valid(row) ? row : undefined;
    }
    if (!video || !videos || !historyId(video.id) || video.id === id || !episodeHasAired(video) ||
        !providerPermits(provider, type, video.id)) return;
    const { season, episode } = video;
    if (season == null || episode == null || (video.id.includes(":") && video.id !== id + ":" + season + ":" + episode &&
        !(season === 1 && video.id === id + ":" + episode))) return;
    const matches = videos.filter(v => v?.id === video.id || (v?.season === season && v?.episode === episode));
    const original = matches[0];
    if (matches.length !== 1 || original.id !== video.id || original.season !== season ||
        original.episode !== episode || !reliableMetadata(id, original, original) || !permitted(original)) return;
    // A newly released neighbour must not invalidate a saved episode. Bind the selected cut only.
    const edition = canonicalJSONHashSync([searchPageKey({ ...meta, videos: undefined }),
      videoKey(original)], "queue-edition-v1");
    const row = { ...target, type, season, episode, video: episodeLabelIdentity(id, video), edition } as const;
    return valid(row) ? row : undefined;
  } catch { return; }
}

export interface QueueVisit {
  route: Extract<Route, { name: "detail" }>;
  provider: Addon;
  returning: { key: string; index: number; list: number; failed: boolean };
  current(): boolean;
  accepts(target?: QueueTarget): boolean;
  played(): void;
}

/** Each action sees just one owner and revision, including when two copies of an episode are adjacent.
 * An edited queue or changed viewer revokes every outstanding selection before the next write. */
export function playbackQueue(addons: Addon[]) {
  try {
    const { session, mode } = sessionOwner();
    if (mode !== "persisted" && mode !== "guest") return;
    const viewer = hiddenRecommendations();
    if (!viewer) return;
    const { id, binding, owner } = viewer;
    const slot = movieCountSlot(id);
    if (slot == null) return;
    const key = seriesLocalKey("playback-queue", session, id, binding);
    const owns = () => viewer.current() && movieCountSlot(id) === slot && !titleChoicesRetired(key);
    if (!owns()) return;
    function read() {
      try {
        const metadata = captureMetadataScope(), labels = episodeChoices(activeProfile()), locks = liveLocks();
        if (!owns() || !metadata?.() || !labels || labels.invalid || !locks.available) return;
        const hiddenText = localStorage.getItem(viewer!.key);
        const hidden = viewer!.read();
        if (!hidden) return;
        const raw = localStorage.getItem(key);
        if (raw !== null && raw.length > storageLimit) return;
        const data: Archive = raw === null ? { queue: [], lists: [], owner, revision: "" } : JSON.parse(raw);
        if (Object.keys(data).length !== 4 || data.owner !== owner || !validContents(data) ||
            (raw !== null && (typeof data.revision !== "string" || !/^[0-9a-f-]{36}$/.test(data.revision)))) return;
        const providers = new Map<string, Addon>();
        for (const addon of addons) {
          if (addon.manifest.id?.trim() && !releaseWithheld(addon.manifest) && metadata(addon.transportUrl))
            providers.set(providerKey(addon), addon);
        }
        function available(row: QueueTarget) {
          const provider = providers.get(row.provider);
          if (!provider || !providerPermits(provider, row.type, row.id) ||
              !locks.forSource(provider)(row) || hidden!.has(row)) return false;
          if (row.type === "series" && labels!.hidden(row.id, row.season, row.episode, row.video)) return false;
          return true;
        }
        let retired = false;
        function current(text = raw) {
          try {
            if (!retired && owns() && localStorage.getItem(key) === text &&
                localStorage.getItem(viewer!.key) === hiddenText && labels!.current() && locks.current() &&
                metadata!() && owns()) return true;
          } catch { /* A blocked storage read also retires this snapshot. */ }
          retired = true;
          return false;
        }
        if (!current()) return;
        function save(queue: QueueTarget[], lists: SavedPlaylist[]) {
          try {
            const next = { owner, revision: newProfileEditEventID(), queue, lists };
            if (!validContents(next)) return false;
            const text = queue.length || lists.length ? JSON.stringify(next) : null;
            if ((text && text.length > storageLimit) || !current()) return false;
            if (text === null) localStorage.removeItem(key);
            else localStorage.setItem(key, text);
            const written = current(text);
            retired = true;
            return written;
          } catch { return false; }
        }
        function enqueue(rows: QueueTarget[], next = false) {
          return !!rows.length && rows.length + data.queue.length <= queueLimit && rows.every(available) &&
            save(next ? [...rows, ...data.queue] : [...data.queue, ...rows], data.lists);
        }
        function visit(index: number, list = -1): QueueVisit | undefined {
          const row = (list === -1 ? data.queue : data.lists[list]?.rows)?.[index];
          if (!row || !current() || !available(row)) return;
          const provider = providers.get(row.provider)!;
          const { id, type } = row;
          const route = { name: "detail", type, id,
            ...(row.type === "series" ? { season: row.season, episode: row.episode } : {}) } as const;
          const returning = { key, index, list, failed: false };
          let spent = false;
          const ready = () => !spent && current() && addons.includes(provider) &&
            providerKey(provider) === row.provider && available(row);
          return { route, provider, returning, current: ready,
            accepts: target => !!target && target.id === id && target.type === type && target.name === row.name &&
              target.provider === row.provider && target.edition === row.edition && (row.type === "movie" ||
              (target.type === "series" && target.video === row.video && target.season === row.season && target.episode === row.episode)) &&
              ready(),
            played() {
              if (!ready()) return;
              spent = true;
              if (list === -1) returning.failed = !save(data.queue.filter((_, i) => i !== index), data.lists);
            },
          };
        }
        return { ...data, available, current: () => current(), save, enqueue, visit };
      } catch { return; }
    }
    return { key, owns, read, observe: viewer.observe };
  } catch { return; }
}
