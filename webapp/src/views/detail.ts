import { providerName } from "../lib/homeLayout";
import { displayText, isolateDisplayText } from "../lib/displayText";
import { bindMovieWatchBadges } from "./movieWatchBadges";
import { mountWatchTrip, noteEpisodeLengths } from "./tripReview";
import { bindPosterOwner } from "../lib/posterOwner";
import { hasArchive, archiveNotice } from "../lib/archiveSource";
import { liveLocks, LIVE_LOCKS_KEY, LIVE_MEMBERSHIP_CHANGED } from "../lib/liveLocks";
import { recordingDenied, recordingVeto, type LiveChannelLookup } from "../lib/liveGuide";
import { onDemandVisit } from "../lib/onDemandVisit";
import { releaseWithheld, stationAllowed } from "../lib/liveMultiviewPolicy";
import type { LiveStationPanel } from "../lib/liveStation";
import type { ResumeVisit } from "./homeWatch";
import { anotherFilmYear, canonicalAddress, cwSource, directFileRecovery, directRelease, listedResumeFiles, playedFile, preferredFile, rememberProvider, resumeEvidence, resumeProvider, resumeRelease, resumeTier, sameCopy, sameResumeName } from "../lib/continueSource";
import { continueInventoryAvailable, reliableMetadata, rememberContinueEpisodes } from "../lib/continueView";
import type { MixVisit } from "./seriesMixes";
import type { FocusedMovie } from "../lib/focusLookup";
import type { SearchVisit } from "../lib/searchIntent";
import { addonOrder, captureMetadataScope } from "../lib/addonOrder";
import { streamLookup, type BackupSearch, type StreamLookup } from "../lib/streamBackups";
import type { Addon, MetaItem, Stream, Video } from "../lib/types";
import { pickKey } from "../lib/homeChoices";
import { episodeAddress, historyId } from "../lib/watchHistoryFile";
import { recommendationVisible } from "../lib/homeLayout";
import { hiddenRecommendations, displayPick, pickFailure, pickLabel } from "../lib/hiddenRecommendations";
import { filmOrder } from "../lib/filmOrder";
import { postPlayHistory, postPlayPicks, postPlaySetting } from "../lib/postPlay";
import { rating, relatedTitles, sourceText, type PlayerBrowse } from "../lib/playerBrowse";
import { streamSubtitleChoices } from "../lib/streamSubtitles";
import { fetchMeta, fetchSimilar, type RecommendationPage, type RecommendationRead, fetchStreams, fetchSubtitles, type StreamGroup } from "../lib/addon";
import { posterCard } from "./board";
import { previewFeatured } from "./featuredTrailer";
import {
  applyStreamFilters,
  automaticQualityAllowed,
  continuityFacts,
  countPlayableStreams,
  sizeForSort,
  exceedsCopySizeLimit,
  type UnknownEffects,
  hasOnlyUnplayable,
  isPlayable,
  isTorrent,
  isWebReady,
  linkAvailability,
  matchesDirectFile, matchesResumeFile, sourceExpired,
  pickPreferred,
  playableGroups,
  playbackFallbacks,
  rankedGroups,
  releaseLabel,
  resolutionOf,
  resumeAudio,
  rowFacts,
  rowViewerLanguage,
  sortedSourceRows,
  spokenRowFacts,
  tiers,
  variantOptions,
  watchLabel,
  type RankedGroup,
  type WatchShortlist,
  type SourceRowFacts,
} from "../lib/streamRanking";
import { fetchSkipSegments } from "../lib/skip";
import type { SourceSort } from "../lib/settings";
import { fileAlternatives, firstPerAddon, paginateSourceRows, SourcePage, sourceRows, type AddonWindow, type SourceRow } from "../lib/sourcePaging";
import { EMPTY_SOURCE_SEARCH, SOURCE_SEARCH_QUERY_LIMIT, searchSourceGroups, sourceSearchExplanation, sourceSearchQuery, type SourceSearchQuery } from "../lib/sourceSearch";
import { focusedControl, restoreControlFocus, tvFocusOn, type ControlData } from "./detailFocus";
import { NO_QUICK_FILTERS, SourceQuickFilterIndex, quickFiltersActive, type SourceQuickFilters } from "../lib/sourceQuickFilters";
import {
  allHiddenNote,
  hiddenSourcesLine,
  pickQuickFacet,
  quickMenuOf,
  sourceSortOf,
  sourceTools,
  type QuickMenu,
} from "./sourceListControls";
import { defaultSeason, episodeHasAired, episodesForSeason, isSchedule, isSeries, matchesSeries, movieVideoID, seasonsOf, seriesEpisodes, sortedVideos } from "../lib/series";
import { actionOf, escapeHtml, httpUrl, cssImageURL } from "../lib/dom";
import { icon } from "../lib/icons";
import { previewTarget } from "../lib/hostedPreview";
import { traktReader } from "./traktReader";
import { EPISODES_PER_PAGE, episodePage, guardEpisodeScroll, mountEpisodeTools, type EpisodeNavigation } from "../lib/episodeNavigation";
import { mountEpisodeShuffle, shuffleBag, shuffleCandidates, shuffleVetoes, type EpisodeShuffle } from "../lib/episodeShuffle";
import { captureReleaseQuality, rememberReleases } from "../lib/releaseCalendar";
import { seriesAlerts } from "../lib/episodeAlerts";
import { flagEpisodeConflicts, prefixInventory } from "../lib/episodePrefix";
import { bindEpisodeWatch, episodeWatchButton } from "./episodeWatch";
import { episodeOrders } from "../lib/episodeOrders";
import { episodeOrderReview } from "./episodeOrderReview";
import { episodeChoices, episodeSequence, type EpisodeKind, type SeriesChoices } from "../lib/episodeChoices";
import { episodeFailure, episodeNames, episodeOptions, episodeToggle, labelButtons } from "./episodeOptions";
import { cinemaCards, cinemaFilm, cinemaPreferences, cinemaTrailer } from "../lib/cinemaIntro";
import { showCinemaIntro } from "./cinemaIntro";
import { detailAdvisories } from "./contentAdvisories";
import { bindEpisodeCredits } from "../lib/detailCredits";
import { bindDetailReaders, DetailPresentation } from "./detailPresentation";
import { bindEpisodeCovers } from "./episodeCovers";
import { castPage, castRail, forgetCastVisit } from "./castRail";
import { openSeasonFiles } from "../lib/seasonFilesView";
import { seasonSubtitles } from "../lib/seasonSubtitles";
import { ambiguousEpisodeIds, chartable, SeasonChart, seasonLabel } from "./seasonChart";
import { playbackQueue, queueLimit, queueTarget, type QueueVisit } from "../lib/playbackQueue";
import { play, setSkipSegments, currentPlayToken, close as closePlayer, isPlayerOpen, type EpisodeRequest, type SourceOutcome } from "../lib/player";
import { usenetRecovery } from "../lib/usenetRecovery";
import { hasUsenetLinks, orderUsenetRows, usenetOrders, type UsenetOrder } from "../lib/usenetSort";
import { browserOnline, countsAgainstLink, EMPTY_RELEASES, isUsenetDirect, webReleaseMemory, type ReleaseSnapshot } from "../lib/usenetReleaseMemory";
import * as desktop from "../lib/desktop";
import { playNative, releaseNative } from "../lib/nativePlayer";
import { titleTracks } from "../lib/trackPreferences";
import { captureProgressAdmission, installedUrls, cwPosition, cwProgressForEpisodes, completedMovieIds, completedEpisodeIds, cwResumeId, inLibrary, toggleLibrary, hasNativeAccountProjection,
  canEditAccountWatchlist, inAccountWatchlist, setAccountWatchlist } from "../lib/store";
import { getSettings, updateSettings } from "../lib/settings";
import { badSourceAutoRetrySetting } from "../lib/badSourceAutoRetry";
import { assessment, sourceExplanation, startKey, viewerStarts, type StartResult } from "../lib/sourceGuidance";
import { captureSourceChecks, sourcePreferences } from "../lib/sourcePreferences";
import { sourceFilterMemory } from "../lib/sourceQuickFilterMemory";
import { movieSeconds, shortlistIndex, sourceMeasurements, tripFileSizes, type ShortlistRow } from "../lib/sourceShortlist";
import { sourceShortlist } from "./sourceShortlist";
import { activeProfile } from "../lib/profiles";
import { SEEN, STYLE, chooseBadgeStyle, shouldChooseBadges } from "../lib/sourceBadgeSettings";
import { badgePackEditor, badgePainter, packSettings, sourceBadgeRow } from "../lib/sourceBadges";
import type { BadgePack } from "../lib/sourceBadgePack";
import { sourceMarks, onMarkChange } from "../lib/sourceMarks";
import { blockHeldActivation, fitBadges, openBadgeChooser, personalBadges } from "./sourceBadgeControls";
import { fetchRatings, ratingsText, type Ratings } from "../lib/mdblist";
import { resolveBackendTrailer, userTrailerLang } from "../lib/trailer";
import { trailerYouTubeID } from "../lib/trailerPlayback";
import { hashFor, navigate, parseRoute, replaceRoute, type Route } from "../lib/router";
import { detailLinkOf, linkLanding, playFromWords, type DetailLink } from "./detailLink";
import { admittedGroups, allowAutomaticPlayback, bingePick, coldPick, coldSource, dashedEpisodeNumber, episodeBonus, episodeSiblings, episodeSource, expiredEpisodeLink, measuredFileLabel, noteEpisodeNumbers, openingEpisodeCopies, peerEpisodeSource, preloadEpisodeFile, reanchor, sourceAnchor,
  type ColdSource, type WatchedSource } from "../lib/bingePick";
import { upNextCard, upNextSettings, type UpNext } from "../lib/upNext";
import { networkOffline, watchOffline } from "../lib/networkUse";
import { preparedFresh } from "../lib/nextEpisodeTiming";
import { lines, pictureClass, playingFloor, type HopFacts } from "../lib/sourceStall";

// The Detail page: a full-bleed backdrop with a gradient scrim, a logo/title hero, a meta row
// (rating, year, runtime, genres), a primary Watch button that plays the best ranked source, a
// two-level quality picker and an "all sources" toggle revealing the per-add-on stream list, plus
// series season/episode handling and a YouTube trailer embed. A web port of desktop/src/detail.ts -
// the structure and ranking are the same; the transport is the add-on protocol (addon.ts) and the
// player is the HTML5 <video>/hls.js sink (player.ts), not the Tauri/mpv path.

const TRAILER_HOST = "https://www.youtube-nocookie.com";

interface SourceListSnapshot {
  shortlist?: ReturnType<NonNullable<ReturnType<typeof sourceShortlist>>["project"]>;
  routePages: ((page: number) => string)[];
  releaseRows: Map<string, (button: HTMLElement) => void>;
  openRoute?: { toggle: HTMLElement; panel: HTMLElement; overflow: HTMLElement };
  moves: (() => SourceRow)[];
  listed: RankedGroup[];
  visible: RankedGroup[];
  rules: string;
  kept: Set<Stream> | null;
  preview?: SourceRowFacts;
  hidden: number;
}

type WatchedReply = { group: StreamGroup; at: number };
const CONTINUE_WINDOW_MS = 50_000;
type ResumeLookup = { key: string; after?: Video; ready: () => boolean; until: number; matched?: Stream; retried?: boolean };

interface DetailLookup extends StreamLookup {
  retainStream?: (transport: string) => () => boolean;
  watchedReply?: Promise<WatchedReply>;
  cancel: () => void;
  advance: () => void;
  desktopReady: () => void;
  showArrivals: () => void;
  admit?: () => void;
}

interface DetailState {
  searchBound?: boolean;
  advisories?: ReturnType<typeof detailAdvisories>;
  trip?: ReturnType<typeof mountWatchTrip>;
  cinemaCurrent?: () => boolean;
  cancelIntro?: () => void;
  startedFromIntro?: boolean;
  // Armed for this movie or episode until a source takes ownership of the choice.
  privatePlayback?: { position?: number };
  privatePlayToken?: number;
  comments?: ReturnType<typeof traktReader>;
  liveChannel?: LiveChannelLookup;
  onDemand?: (value: unknown) => boolean;
  metadata: AbortController;
  type: string;
  id: string;
  meta: MetaItem | null;
  metaSource?: Addon;
  episodeSource?: Addon;
  groups: StreamGroup[]; // streams for the current movie / open episode
  postersCurrent?: () => boolean;
  movieBadges?: ReturnType<typeof bindMovieWatchBadges>;
  listingCurrent?: () => boolean;
  desktopRefreshAfterTrailer?: boolean;
  backups?: BackupSearch;
  streamsLoading: boolean;
  loading?: DetailLookup;
  episodePress?: number;
  confirmPress?: { token: number; current: () => boolean };
  previewBase?: string;
  retrying?: Set<StreamGroup>;
  followUps?: AbortController;
  // A list opened for a held episode stays free of the chooser through the redraw that starts playback.
  sourceListMode: "viewer" | "held" | null;
  sourceFilter: string | null; // addon transport base, or null for "All"
  sourcePage: SourcePage;
  sourceSort: SourceSort | null;
  usenetOrder: UsenetOrder;
  separate: { links: SourceSort; others: SourceSort } | null;
  limitPerAddon: boolean;
  sourceSearch: SourceSearchQuery;
  renderedSources?: SourceListSnapshot;
  shortlist?: ReturnType<typeof sourceShortlist>;
  measured?: ReturnType<typeof sourceMeasurements>;
  playedFromListing?: { row: Stream; receipt: string; context: string };
  marks?: ReturnType<typeof sourceMarks>;
  mix?: MixVisit;
  queue?: QueueVisit;
  fromQueue?: boolean;
  queueMeta?: MetaItem;
  queueViewer?: ReturnType<typeof playbackQueue>;
  queueAction?: { hash: string; video: Video | null };
  resuming?: boolean;
  castPage: ReturnType<typeof castPage>;
  castRail?: ReturnType<typeof castRail>;
  presentation?: DetailPresentation;
  relatedOverflow?: MetaItem[];
  relatedPage?: number;
  presentations: WeakMap<Stream, { language: string; row: SourceRowFacts }>;
  renderedVariants?: Stream[];
  renderedFocus?: { source?: Stream; variant?: Stream };
  sourcesCurrent?: () => boolean;
  mountedSource?: () => boolean;
  confirmPlayback?: () => void;
  confirmedViewer?: () => boolean;
  releaseOrder?: boolean;
  similarCurrent?: () => boolean;
  similarAliases?: RecommendationPage["aliases"];
  similarReady?: Promise<void>;
  recommendations?: ReturnType<typeof hiddenRecommendations>;
  paintSimilar?: () => void;
  undoPick?: string;
  // Only Range and Codec can carry over. The menu, compatibility estimate and revealed rows stay local.
  quickFilters: SourceQuickFilters;
  filterMemory?: ReturnType<typeof sourceFilterMemory>;
  compatibleOnly?: boolean;
  watchSource?: Stream;
  shortlists: WeakMap<Stream, WatchShortlist>;
  explanations?: WeakMap<Stream, string>;
  exclusions?: WeakMap<Stream, string>;
  starts?: ReturnType<typeof viewerStarts>;
  quickMenu: QuickMenu | null;
  showFiltered: boolean;
  pickerOpen: boolean;
  pickerTier: string | null;
  selectedSeason: number | null;
  episodeNavigation?: EpisodeNavigation & { chartPick?: Video; returning?: Video };
  shufflePick?: ReturnType<typeof shuffleBag>;
  shuffleBlocked?: ReadonlySet<string>;
  episodeChart?: SeasonChart;
  labels?: SeriesChoices;
  numbering?: ReturnType<typeof episodeOrderReview>;
  editingLabels?: boolean;
  revealAll?: boolean;
  ambiguousEpisodes?: Set<string>;
  prefix?: ReturnType<typeof prefixInventory>;
  refreshEpisodeMarks?: () => void;
  chartCurrent?: () => boolean;
  openEpisode: Video | null;
  choosingNext?: Video;
  homeEpisode?: Video;
  liveEpisodes: WeakSet<Video>;
  alerts?: ReturnType<typeof seriesAlerts>;
  alertError?: boolean;
  incompleteEpisodes?: boolean;
  resumeTitleWithheld?: boolean;
  withheldResumeEpisodes?: Set<string>;
  episodeChoice?: { remaining: Addon[]; current: () => boolean; pending: Addon | null; link: DetailLink | null; confirmedResume?: string;
    grant: ReturnType<typeof captureMetadataScope> };
  ratings: Ratings | null; // MDBList IMDb/RT/TMDB, fetched async when an MDBList key is set
  similar: MetaItem[]; // "More Like This" - keyless Cinemeta genre catalog, fetched async
  trailerUrl: string | null; // resolved backend full-trailer mp4 url (trailer.vortx.tv), null until/if resolved
  trailerPreview?: { layer: HTMLElement; meta: MetaItem; dispose: () => void };
  trailerFinished?: boolean;
  // A VortX link's offer on this page: the video it lands on (the film, or an episode) and its time, until Play is
  // first pressed for that video. Null for a plain open, an episode the title does not list, or once used.
  link: { videoId: string; startSeconds: number | null; from: DetailLink } | null;
  // The next episode's sources, found ahead of time at the player's ask (never a link opened), and a lookup still
  // out. Used once, by moving on to that episode, while fresh (see nextEpisodeTiming).
  prepared: { episodeId: string; groups: StreamGroup[]; at: number; checkedAt?: number; request: DetailLookup;
    confirmed?: { transport: string; current: () => boolean } } | null;
  preparing: { episodeId: string; promise: Promise<StreamGroup[] | null>; request: DetailLookup } | null;
  // The next episode did not start on its own because no source was as good as the one watched: its sources are
  // listed with a note until the viewer acts.
  bingeHeld: boolean | "stall" | "empty";
  torrentRejected: boolean;
  protectionHeld?: boolean;
  torrentCheck?: { controller: AbortController; path?: string; movies?: desktop.CheckedTorrentFile[];
    confirm?: (index?: string) => Promise<void> };
}

/** Who started a play: the viewer (a press, a row, a variant) or the binge (the next episode on its own). */
type PlayHow = "viewer" | "binge";
// A source change carries a clock. An episode change carries the action, even
// when the viewer chose the very same episode that Next would have opened.
type EpisodeRun = {
  current: () => boolean;
  shown: Map<Video, string>;
  pending?: { token: number; from: Video; target: Video; request: EpisodeRequest };
  keep?: (temporary?: boolean) => boolean;
  pressed?: { target: Video; at: number };
};
type EpisodeRetry = { at: number; restore(): boolean };
type PlayPosition = { seconds?: number; start?: "drawer" | "next"; run?: EpisodeRun };
type ResumeStart = { position: number; current: () => boolean };

// Aborts the in-flight backend-trailer probe when the user navigates to another title.
let trailerAbort: AbortController | null = null;

let state: DetailState | null = null;
let addons: Addon[] = [];
let hostEl: HTMLElement | null = null;
// Monotonic guard for in-flight stream fetches: only the latest request may apply its results. Without
// it, a slower earlier fetch (e.g. episode A) can resolve after a newer one (episode B) and clobber the
// open episode's streams - so "Watch" would play the wrong episode's source. Latest request wins.
let streamReqToken = 0;
// A viewer can act on the page while native playback is stopping, even reopening the very same episode.
let detailActionToken = 0;
let seasonDialog: ReturnType<typeof openSeasonFiles>;
let dismissBadges: (() => void) | null = null;
let badgeSizes: ResizeObserver | undefined;
let badgeFrame: number | undefined;

function retireBadges(): void {
  if (badgeFrame !== undefined) window.cancelAnimationFrame?.(badgeFrame);
  badgeFrame = undefined;
  badgeSizes?.disconnect();
  badgeSizes = undefined;
}

/** Open the Detail surface for a title. Only a validated title can publish sources. A VortX link in the
 *  route (`link`, read from the address by default) opens its episode with Play ready and offers its time on Play;
 *  it never starts playback. It is the same open as any other, for the same profile. */
export async function openDetail(
  host: HTMLElement,
  installed: Addon[],
  type: string,
  id: string,
  link: DetailLink | null = detailLinkOf(parseRoute(), type, id),
  liveChannel?: LiveChannelLookup,
  focused?: FocusedMovie,
  mix?: MixVisit,
  resume?: ResumeVisit,
  search?: SearchVisit,
  queue?: QueueVisit,
): Promise<void> {
  state?.trailerPreview?.dispose();
  trailerAbort?.abort();
  state?.comments?.close();
  seasonDialog?.dispose();
  state?.cancelIntro?.();
  dismissBadges?.();
  dismissBadges = null;
  retireBadges();
  removePageStatus();
  state?.movieBadges?.dispose();
  // A second navigation to this title can subscribe before the old page detaches.
  if (state) cancelTorrentCheck(state);
  cancelLookups(state);
  state?.advisories?.retire();
  const previous = state?.metadata;
  if (previous) queueMicrotask(() => previous.abort());
  // An overlapping Live station cannot fall back to whichever provider wins the generic lookup.
  const route = parseRoute();
  const address = globalThis.location?.hash ?? "";
  const demand = onDemandVisit(address);
  if (address.startsWith("#/on-demand/")) {
    focused?.cancel();
    focused = undefined;
    resume = undefined;
    if (!demand || demand.id !== id || demand.type !== type || !installed.includes(demand.addon) ||
        installed.filter(addon => addon.transportUrl === demand.addon.transportUrl).length !== 1) {
      closeDetail();
      host.innerHTML = '<div class="detail-loading"><a class="chip" href="#/live">Reopen On demand in Live</a></div>';
      return;
    }
    installed = [demand.addon];
  }
  const station = route.name === "detail" ? route.station : undefined;
  const listing = station && route.name === "detail" && route.type === type && route.id === id
    ? installed.filter(addon => liveChannel?.accepts?.(station, addon.transportUrl)) : [];
  const locks = liveLocks();
  const unverified = locks.restricted && !installed.some(addon => locks.forSource(addon)({ id, type }));
  if (unverified && (!station || listing.length !== 1)) {
    focused?.cancel();
    return withholdStation(host);
  }
  if (station) {
    if (listing.length !== 1) installed = [];
    else if (unverified || !liveChannel?.allowsSharedSources) installed = listing;
  }
  addons = installed;
  hostEl = host;
  streamReqToken++; // navigating to a new title invalidates any prior in-flight stream fetch
  if (link) armLinkFocus();
  else disarmLinkFocus();
  state = {
    metadata: new AbortController(),
    castPage: castPage(type, id),
    onDemand: demand?.visible,
    searchBound: !!search,
    liveChannel,
    type,
    id,
    meta: null,
    groups: [],
    streamsLoading: false,
    presentations: new WeakMap(),
    shortlists: new WeakMap(),
    sourceListMode: null,
    sourceFilter: null,
    sourcePage: new SourcePage(),
    sourceSort: null,
    usenetOrder: "original",
    separate: null,
    limitPerAddon: false,
    sourceSearch: EMPTY_SOURCE_SEARCH,
    quickFilters: NO_QUICK_FILTERS,
    quickMenu: null,
    showFiltered: false,
    pickerOpen: false,
    pickerTier: null,
    selectedSeason: null,
    openEpisode: null,
    liveEpisodes: new WeakSet(),
    ratings: null,
    similar: [],
    trailerUrl: null,
    link: null,
    prepared: null,
    preparing: null,
    bingeHeld: false,
    torrentRejected: false,
  };
  const page = state;
  const queueHere = () => !!queue && location.hash === hashFor(queue.route) && queue.current() &&
    installed.includes(queue.provider) && queue.route.id === id && queue.route.type === type;
  if (queue) {
    if (!queueHere() || demand || mix || resume || search || liveChannel || station) return queueUnavailable(host);
    page.queue = queue;
    page.fromQueue = true;
  }
  const offered = !demand && !mix && !station && !liveChannel && !link && resume?.entry.id === id &&
    resume.entry.type === type ? resume : undefined;
  const checks = offered && captureSourceChecks();
  const routeHere = () => location.hash === hashFor({ name: "detail", type, id });
  const resumeCurrent = () => !!offered && routeHere() && !document.hidden && !activeProfile().kids &&
    !activeProfile().restricted && (offered.chooseSource || allowAutomaticPlayback()) && !!checks?.() && offered.current();
  const ready = () => resumeCurrent() && !document.pictureInPictureElement && !isPlayerOpen() &&
    !desktop.nativePlaybackOwned() &&
    !document.body.querySelector(".pin-prompt, .profile-picker, dialog[open], [aria-modal=true]:not([hidden])");
  page.resuming = ready();
  if (page.resuming) {
    host.innerHTML = `<div class="detail-loading"><div><p role="status">Finding a source…</p>
      <a href="#/" class="chip" data-cancel-resume>Cancel</a></div></div>`;
    const cancel = host.querySelector<HTMLElement>("[data-cancel-resume]");
    cancel?.addEventListener("click", () => {
      if (state !== page || !page.resuming) return;
      page.resuming = false;
      page.metadata.abort();
      cancelLookups(page);
      navigate({ name: "home" });
    });
    cancel?.focus({ preventScroll: true });
  } else if (queue) {
    host.innerHTML = `<div class="detail"><div class="detail-loading"><div><p role="status">Loading queue item…</p>
      <a class="chip" href="#/library" data-queue-return>Cancel</a></div></div></div>`;
    host.querySelector<HTMLElement>("[data-queue-return]")?.focus();
  } else host.innerHTML = `<div class="detail">${castBack()}<div class="detail-loading">Loading…</div></div>`;
  if (state.castPage.blocked) {
    focused?.cancel();
    navigate({ name: "home" });
    return;
  }
  page.castPage.watch?.(() => {
    if (state !== page) return;
    page.castPage = {};
    host.querySelector("[data-cast-return]")?.remove();
  }, page.metadata.signal);
  bindCastBack(host, state);

  const mixUnavailable = () => {
    host.innerHTML = `<div class="detail"><div class="detail-loading">This mix episode is unavailable.
      <a class="chip" href="#/library" data-mix-return>Back to Series Mixes</a></div></div>`;
  };
  if (mix && !mix.current()) return mixUnavailable();
  const openedState = state;
  const transports = installed.map(addon => addon.transportUrl);
  const viewer = activeProfile();
  const { id: profileId, nativeBinding, badgeAccount, kids } = viewer;
  // A Home press or a returning child's opened series can cross sign-in
  // only for the same viewer. Listing and source checks still apply.
  const admitted = captureProgressAdmission(undefined, !!page.resuming || !!kids && type === "series" &&
    !demand && !station && !liveChannel && !search && !mix && !queue);
  if (!demand && !liveChannel && !station) {
    openedState.filterMemory = sourceFilterMemory(viewer);
    openedState.quickFilters = openedState.filterMemory?.filters() ?? NO_QUICK_FILTERS;
  }
  if (!demand && !kids && !liveChannel && !station) openedState.starts = viewerStarts(profileId, nativeBinding);
  openedState.marks = kids || demand ? null : sourceMarks({ id: profileId, nativeBinding });
  const sameOwner = () => {
    if (state !== openedState || host.isConnected === false || !admitted()) return false;
    const profile = activeProfile();
    return profile.id === profileId && profile.nativeBinding === nativeBinding &&
      profile.badgeAccount === badgeAccount && !!profile.kids === !!kids;
  };
  const current = (mounted = false) => {
    if (demand && !demand.current()) return false;
    if (!sameOwner() && !(mounted && state === openedState && host.isConnected !== false && openedState.confirmedViewer?.())) return false;
    if (activeProfile().restricted || (!locks.current() && listingBlocked(openedState, liveLocks()))) return false;
    if (page.queue && !queueHere()) return false;
    if (search && (search.type !== type || search.id !== id || !routeHere() || !search.current() ||
        search.provider && !installed.includes(search.provider))) return false;
    if (station && (listing.length !== 1 || !liveChannel?.accepts?.(station, listing[0].transportUrl))) return false;
    const allowed = new Set(installedUrls().map(url => url.trim().replace(/^stremio:\/\//i, "https://")));
    return installed.length === transports.length &&
      transports.every((url, index) => installed[index].transportUrl === url) &&
      (transports.every(url => allowed.has(url)) || openedState.mountedSource?.() === true);
  };
  let remaining: Addon[] = [];
  openedState.postersCurrent = sameOwner;
  const grant = captureMetadataScope();
  const metadataCurrent = () => current() && (!grant || grant());
  const detail = () => fetchMeta(queue ? [queue.provider] : search?.provider ? [search.provider] : installed, type, id, {
    current, owner: grant, signal: openedState.metadata.signal, onDemand: demand?.visible, remaining: list => { remaining = list; },
    acceptsStation: transport => acceptsStation(openedState, transport),
    received: (addon, incomplete) => {
      openedState.metaSource = addon;
      if (incomplete) openedState.incompleteEpisodes = true;
    },
    stationMeta: station && !kids ? liveChannel?.stationMeta : undefined,
  });
  // Only a deliberate poster activation can transfer this read. IMDb movies cannot be
  // retargeted by movieVideoID. Keep conditional backups on the ordinary metadata-first path.
  const offer = focused && !queue && !search && !link && !liveChannel && !station && type === "movie" && focused.id === id &&
    focused.installed === installed && metadataCurrent() && focused.current() ? focused : undefined;
  if (offer) openedState.metadata.signal.addEventListener("abort", offer.cancel, { once: true });
  else focused?.cancel();
  const early = offer && !offered && !locks.restricted && !offer.order.backups?.selected.size
    ? openedState.loading = findStreams(openedState, type, id, null,
      () => current() && (!!openedState.meta || offer.current()), undefined, false, undefined, offer.order) : undefined;
  if (early) offer?.signal.addEventListener("abort", early.cancel, { once: true });
  let meta = offer ? await offer.title : null;
  if (offer) {
    openedState.metadata.signal.removeEventListener("abort", offer.cancel);
    if (early) offer.signal.removeEventListener("abort", early.cancel);
    if (!offer.current()) meta = null;
    else if (meta && installed.includes(offer.provider)) openedState.metaSource = offer.provider;
  }
  if (!meta && metadataCurrent()) meta = await detail();
  if (state !== openedState || hostEl !== host || host.isConnected === false || (offered && !routeHere())) return;
  if (demand && meta && !demand.accepts(meta)) meta = null;
  if (search && (!meta || !metadataCurrent() || !search.accepts(meta))) {
    cancelLookups(openedState);
    host.innerHTML = '<div class="detail"><div class="detail-loading" role="status">This edition could not be verified. Go back to choose another result.</div></div>';
    return;
  }
  // Capture restrictions before projecting the response. The original title can
  // also carry a provider refusal on the response envelope, lost on a spread.
  page.resumeTitleWithheld = !!meta && (type === "movie" || type === "series") && (withheldForResume(meta) ||
    (type === "movie" && Array.isArray(meta.videos) && meta.videos.some(withheldForResume)));
  if (offered && page.resumeTitleWithheld) meta = null;
  // A catalogue can serve the title card but no episode list. A deliberate Continue
  // Watching play can ask one more installed metadata provider to verify this episode.
  let confirmed: MetaItem | undefined;
  const supplier = remaining[0];
  if (meta && supplier && offered && !offered.chooseSource && page.resuming && ready() &&
      grant && metadataCurrent() && !locks.restricted && !page.incompleteEpisodes &&
      emptyResumeListing(meta, offered.entry)) {
    const active = () => !!page.resuming && ready() && metadataCurrent() && grant(supplier.transportUrl);
    let incomplete = false;
    const peer = await fetchMeta([supplier], type, id, { current: active, owner: grant, signal: page.metadata.signal,
      received: (_, partial) => { incomplete = partial; } });
    if (state !== page || hostEl !== host || !routeHere() || page.metadata.signal.aborted) return;
    if (peer && active() && !incomplete && matchesSeries(meta, peer) && confirmsResumeEpisode(peer, offered.entry.resumeId)) {
      confirmed = peer;
      page.episodeSource = supplier;
    }
  }
  if (!meta || !metadataCurrent()) {
    if (!demand && type === "series" && metadataCurrent()) rememberContinueEpisodes(id, undefined, [], undefined, grant);
    cancelLookups(openedState);
    if (queue) return queueUnavailable(host);
    if (mix) return mixUnavailable();
    const alternatives = !kids && metadataCurrent() ? linkedChannels(openedState) : "";
    if (alternatives) {
      openedState.sourcesCurrent = current;
      host.innerHTML = detailShell("", "", '<h2 role="alert">Could not load this channel.</h2>' + alternatives);
      host.querySelector<HTMLElement>("[data-live-alternatives]")?.addEventListener("keydown", blockHeldActivation);
      host.querySelector<HTMLElement>('[data-action="live-alternative"]')?.focus();
      return;
    }
    host.innerHTML = `<div class="detail">${castBack()}<div class="detail-loading">Could not load this title.</div></div>`;
    bindCastBack(host, state);
    return;
  }

  if (!station && !liveLocks().forSource(openedState.metaSource)(meta)) return withholdStation(host);
  const series = isSeries(type);
  state.meta = meta;
  state.sourcesCurrent = () => current(true);
  if (!demand && !kids && !station && !liveChannel && grant && !mix && state.metaSource && meta.id === id && meta.type === type) {
    state.queueViewer = playbackQueue(installed);
    if (state.queueViewer) state.queueMeta = meta;
  }
  if (!demand && !kids && !station && !liveChannel && meta.id === id && meta.type === type) {
    if (state.metaSource && !queue && !state.privatePlayback && !mix && !state.incompleteEpisodes && metadataCurrent())
      rememberReleases(state.metaSource, [meta], true);
    state.advisories = detailAdvisories(meta, metadataCurrent);
    if ((type === "series" || type === "movie") && !isSchedule(meta)) {
      state.presentation = new DetailPresentation(meta, metadataCurrent);
    }
    state.comments = traktReader(state, host, () => {
      // A new hash can already be visible while its replacement Detail is still loading.
      const here = parseRoute();
      return route.name === "detail" && here.name === "detail" && here.id === id && here.type === type &&
        here.season === route.season && here.episode === route.episode && metadataCurrent() && !concealStarts(openedState) &&
        !isPlayerOpen() && !desktop.nativePlaybackOwned() && !seasonDialog && !dismissBadges && !host.querySelector(".trailer-overlay");
    });
    // A plain /watch link can carry neither a time nor a play flag. Require the normal Detail route.
    if (type === "movie" && !link && !mix && route.name === "detail" && route.type === type && route.id === id &&
        /^#\/?detail\//.test(location.hash)) {
      const address = location.hash;
      state.cinemaCurrent = () => location.hash === address && !openedState.metadata.signal.aborted && metadataCurrent();
    }
  }
  if (series) {
    if (!demand && !kids && !liveChannel && meta.type === type && meta.id === id && !isSchedule(meta)) {
      state.chartCurrent = () => metadataCurrent() || (current(true) && openedState.mountedSource?.() === true);
    }
    const videos = listedEpisodes(state, confirmed ?? meta, confirmed ? "alternate" : "original");
    if (confirmed) {
      // Keep the original artwork and title. A secondary inventory is scoped to this
      // visit and cannot confer queue or resume authority on another episode.
      state.queueMeta = undefined;
      state.episodeChoice = { remaining: [], current: metadataCurrent, grant, pending: null, link,
        confirmedResume: offered?.entry.resumeId };
    }
    if (!demand && !kids && !station && !liveChannel && meta.id === id && meta.type === type) {
      rememberContinueEpisodes(id, meta.videos, !confirmed && continueInventoryAvailable(meta) ? videos : [],
        state.ambiguousEpisodes, grant, state.liveEpisodes, meta);
    }
    state.meta = { ...meta, videos };
    if (!demand) bindNumbering(state, confirmed ?? meta, videos);
    if (!confirmed && !demand && !kids && !station && !liveChannel && meta.id === id) state.alerts = seriesAlerts(state.meta, state.liveEpisodes);
    if (!videos.length && !kids && remaining.length && !isSchedule(meta)) {
      state.episodeChoice = { remaining, current: metadataCurrent, grant, pending: null, link };
    }
  }
  if (series && link && !station && !mix) state.labels = seriesLabels(state);
  if (link) landLink(state, state.meta, link, series);
  if (queue && !queue.accepts(queueSelection(state))) return queueUnavailable(host);
  if (mix) {
    const video = state.openEpisode;
    if (!video || video.id !== mix.videoId || isSchedule(meta) || state.liveEpisodes.has(video) ||
        !episodeHasAired(video) || !mix.current()) return mixUnavailable();
    state.mix = mix;
  }
  // Keep the ordinary title and episode actions as the fallback. Only the in-memory
  // Home press can play a revalidated saved file early. A miss waits for the complete ranking.
  // The player snapshots this handle as it starts, before the related catalogue loads.
  if (!demand && !kids && grant) {
    state.recommendations = hiddenRecommendations();
    state.similarCurrent = metadataCurrent;
  }
  const target = offered && page.resuming && ready() ? resumeTarget(state, offered) : null;
  if (!target) page.resuming = false;
  // A movie loads its streams immediately; a series waits until an episode is opened (a link may have opened one).
  const sourceId = state.openEpisode?.id ?? (series ? null : id);
  if (sourceId !== null) {
    const initial = early && offer?.current() && early.current() ? early : undefined;
    if (target) {
      const stillHere = () => !!page.resuming && !document.hidden && routeHere() && metadataCurrent() &&
        (!offered?.chooseSource || offered.current());
      const choice = !offered?.chooseSource && offered?.entry.resumeId === sourceId && resumeChoice(page);
      const resume: ResumeLookup | undefined = choice ? { ...choice, ready, until: performance.now() + CONTINUE_WINDOW_MS } : undefined;
      const loaded = await loadStreams(type, sourceId, stillHere, undefined, !!resume, resume ? undefined : initial, resume);
      if (loaded && !offered?.chooseSource && page.groups.some(temporaryListing)) {
        await retryResumeListing(page, sourceId, () => stillHere() && ready() && page.openEpisode === target.episode, resume);
      }
      if (state !== page || !page.resuming || !routeHere()) return;
      page.resuming = false;
      if (!metadataCurrent()) {
        cancelLookups(page);
        host.innerHTML = `<div class="detail-loading"><div><p role="status">This view has changed.</p>
          <a href="#/" class="chip">Back to Home</a></div></div>`;
        host.querySelector<HTMLElement>("a")?.focus();
        return;
      }
      const admitted = loaded && ready() && page.listingCurrent?.() && !page.streamsLoading && page.openEpisode === target.episode;
      if (admitted && offered?.chooseSource) {
        page.sourceListMode = "viewer";
      } else if (admitted) {
        const top = homeResumePick(page, resume?.retried);
        const groups = page.groups;
        const latest = offered?.latest?.();
        const position = latest && latest.resumeId === sourceId ? latest.position : target.position;
        const current = () => metadataCurrent() && resumeCurrent() && !!page.listingCurrent?.() &&
          page.groups === groups && page.openEpisode === target.episode && !page.streamsLoading &&
          (!latest || offered?.latest?.()?.position === latest.position);
        if (top && (!resume?.matched || top === resume.matched) && current()) {
          void playStream(top, { position, current });
        }
      }
      render();
      if (admitted && offered?.chooseSource && !dismissBadges && ready()) {
        restoreControlFocus(host, null, [{ action: "play-stream" }, { action: "show-filtered" }, { action: "refresh-sources" }]);
      }
    } else void loadStreams(type, sourceId, undefined, undefined, false, initial);
  }
  if (demand) {
    // This visit grants access to one provider only, including all episode lookups.
    if (sourceId === null) render();
    return;
  }
  void loadRatings(meta); // IMDb/RT/TMDB, only when an MDBList key is set; repaints when it lands
  if (!kids && grant) {
    const off = state.recommendations?.observe(() => {
      if (state === openedState) openedState.paintSimilar?.();
    });
    if (off) state.metadata.signal.addEventListener("abort", off, { once: true });
    state.similarReady = loadSimilar(meta, installed, {
      current: metadataCurrent, owner: grant, signal: openedState.metadata.signal, visible: recommendationVisible,
    });
  }
  void loadTrailer(meta); // full trailer via trailer.vortx.tv; repaints when it resolves (fail-soft)
  // loadStreams already drew the pending state. Keep its controls and focus in place.
  if (sourceId === null) render();
}

function withheldForResume(row: unknown) {
  return releaseWithheld(row) || !stationAllowed(row);
}

function emptyResumeListing(meta: MetaItem, entry: ResumeVisit["entry"]) {
  return meta.id === entry.id && entry.type === "series" && continueInventoryAvailable(meta) &&
    (meta.videos == null || (Array.isArray(meta.videos) && !meta.videos.length)) &&
    episodeAddress(meta.id, entry.resumeId) && /^[1-9]\d*:[1-9]\d*$/.test(entry.resumeId.slice(meta.id.length + 1)) &&
    (entry.nativeAccepted || entry.position / entry.duration < 0.95);
}

function confirmsResumeEpisode(meta: MetaItem, id: string) {
  if (!continueInventoryAvailable(meta) || withheldForResume(meta) || !Array.isArray(meta.videos) ||
      meta.videos.some(withheldForResume)) return false;
  const matches = meta.videos.filter(video => video?.id === id);
  const row = matches[0];
  // The projected list and resumeTarget still veto conflicting numbers, ambiguous aliases and live rows.
  return matches.length === 1 && Number.isInteger(row.season) && Number.isInteger(row.episode) &&
    id === meta.id + ":" + row.season + ":" + row.episode && reliableMetadata(meta.id, row, row) && episodeHasAired(row);
}

/** A resume is never a request for the first episode. Native watch state owns its
 *  finish decision, even with no known duration or a position in the credits. */
function resumeTarget(owner: DetailState, visit: ResumeVisit) {
  const meta = owner.meta, row = visit.entry;
  if (!meta || meta.id !== row.id || meta.type !== row.type || isSchedule(meta)) return null;
  const finished = !row.nativeAccepted && row.position / row.duration >= 0.95;
  if (row.type === "movie") {
    const videos = meta.videos;
    if (finished || !historyId(meta.id) || row.resumeId !== meta.id || (videos != null && !Array.isArray(videos))) return null;
    if (videos?.length) {
      const only = videos[0];
      if (videos.length > 1 || !only || only.season != null || only.episode != null || isSchedule({ type: meta.type, ...only }) ||
          (only.id !== meta.id && only.id !== movieVideoID(meta.type, meta.id, meta, null, false))) return null;
    }
    return { position: row.position, episode: null };
  }
  const safe = (video: Video) => !!video.season && !!video.episode && episodeHasAired(video) &&
    !owner.withheldResumeEpisodes?.has(video.id) && !owner.ambiguousEpisodes?.has(video.id) && !owner.liveEpisodes.has(video) && historyId(video.id) &&
    (!video.id.includes(":") || episodeAddress(meta.id, video.id));
  const saved = meta.videos?.find(video => video.id === row.resumeId);
  if (!saved || !safe(saved)) return null;
  owner.labels = seriesLabels(owner);
  if (row.upNextAfter) {
    // Home showed the specific successor confirmed by the last play. Never
    // redirect that press to another episode after a catalogue change.
    const previous = meta.videos?.find(video => video.id === row.upNextAfter);
    if (!previous || !safe(previous) || nextEpisode(previous) !== saved ||
        completedEpisodeIds(meta.id, [saved.id]).has(saved.id) || cwPosition(saved.id) > 0) return null;
  }
  const episode = finished ? nextEpisode(saved) : saved;
  if (!episode || episode === "choose" || (finished && (!safe(episode) ||
      completedEpisodeIds(meta.id, [episode.id]).has(episode.id) || cwPosition(episode.id) > 0))) return null;
  owner.openEpisode = episode;
  owner.homeEpisode = episode;
  owner.selectedSeason = episode.season ?? null;
  return { position: finished ? 0 : row.position, episode };
}

/** Losing rows can make two seasons look adjacent. Let the viewer choose what comes next. */
function listedEpisodes(owner: DetailState, meta: MetaItem, source: "original" | "alternate"): Video[] {
  const locks = liveLocks();
  const episodes = seriesEpisodes(owner.id, meta.videos, source, owner.liveEpisodes);
  const permits = locks.forSource(owner.episodeSource ?? owner.metaSource);
  const videos = !locks.restricted || owner.liveChannel ? episodes :
    episodes.filter(video => !owner.liveEpisodes.has(video) && permits(video));
  owner.comments?.inventory(locks.restricted ? videos : Array.isArray(meta.videos) ? meta.videos : []);
  owner.ambiguousEpisodes = ambiguousEpisodeIds(owner.id, videos);
  if (Array.isArray(meta.videos)) {
    // Retain just the vetoed IDs for this visit. An unavailable neighbour must
    // neither block this episode nor be skipped to jump to a later one.
    if (source === "original") for (const row of meta.videos) {
      if (typeof row?.id === "string" && withheldForResume(row)) (owner.withheldResumeEpisodes ??= new Set()).add(row.id);
    }
    flagEpisodeConflicts(owner.id, meta.videos, videos, owner.ambiguousEpisodes);
    if (source === "original" && !owner.ambiguousEpisodes.size && owner.id === meta.id) noteEpisodeNumbers(owner.id, meta.videos, videos, meta.releaseInfo);
    if (owner.chartCurrent) {
      noteEpisodeLengths(meta.videos, videos);
      owner.shuffleBlocked = shuffleVetoes(owner.id, meta.videos);
    }
  }
  if (owner.chartCurrent && owner.meta && videos.length) {
    owner.prefix = prefixInventory(owner.meta, meta, videos, owner.liveEpisodes, owner.ambiguousEpisodes);
  }
  owner.advisories?.observeEpisodes(meta, videos, owner.ambiguousEpisodes, owner.liveEpisodes);
  if (owner.presentation) bindEpisodeCredits(meta, videos.filter(v =>
    chartable(v, owner.liveEpisodes) && !owner.ambiguousEpisodes?.has(v.id)), owner.episodeSource ?? owner.metaSource, owner.meta ?? undefined);
  if (Array.isArray(meta.videos) && videos.length < meta.videos.length) owner.incompleteEpisodes = true;
  return videos;
}

/** Keep alternate inventories on this visit. No provider extension flows into a saved title
 *  or the rows used by playback, progress, recommendations or external tracking. */
function bindNumbering(owner: DetailState, sourceMeta: MetaItem, videos: Video[]) {
  if (!owner.meta) return;
  Reflect.deleteProperty(owner.meta, "episodeOrders");
  const source = owner.episodeSource ?? owner.metaSource;
  const ambiguous = owner.ambiguousEpisodes;
  if (!owner.chartCurrent || !source || !ambiguous || !videos.length || owner.incompleteEpisodes) return;
  const admitted = () => {
    const route = parseRoute();
    const profile = activeProfile();
    return state === owner && route.name === "detail" && route.type === "series" && route.id === owner.id &&
      !route.station && !profile.kids && !profile.restricted && !owner.liveChannel && !owner.mix &&
      !owner.metadata.signal.aborted && !!owner.chartCurrent?.() && owner.meta?.videos === videos &&
      owner.meta.id === owner.id && owner.meta.type === "series" && !isSchedule(owner.meta) &&
      !owner.incompleteEpisodes && owner.ambiguousEpisodes === ambiguous && (owner.episodeSource ?? owner.metaSource) === source;
  };
  // Watching intentionally vetoes flagged specials. Check their identities separately
  // for this read-only presentation, without relaxing any playback or history gate.
  const conflicts = ambiguous.size && videos.every(v => v.season === 0 || !ambiguous.has(v.id))
    ? ambiguousEpisodeIds(owner.id, videos) : ambiguous;
  const model = episodeOrders(sourceMeta, videos, source, addons, conflicts, owner.liveEpisodes, admitted);
  if (model) owner.numbering = episodeOrderReview(model, () => admitted() && !concealStarts(owner) &&
    !owner.openEpisode && !owner.episodeChart && !document.hidden && !isPlayerOpen() && !desktop.nativePlaybackOwned() &&
    !seasonDialog && !dismissBadges && !owner.comments?.isOpen() && !hostEl?.querySelector(".trailer-overlay"));
}

/** Ask just the next installed add-on, once per press. Keep the original title and its artwork. */
async function findEpisodes(button: HTMLElement): Promise<boolean> {
  const owner = state;
  const choice = owner?.episodeChoice;
  if (!owner?.meta || !choice || choice.pending || !choice.current() || !hostEl?.contains(button) ||
      owner.meta.videos?.length || isPlayerOpen() || hostEl.querySelector(".trailer-overlay")) return true;
  const next = choice.remaining.shift();
  if (!next) return true;
  choice.pending = next;
  render();
  const peer = await fetchMeta([next], owner.type, owner.id, {
    current: choice.current, owner: choice.grant, signal: owner.metadata.signal,
    received: (addon, incomplete) => {
      owner.episodeSource = addon;
      if (incomplete) owner.incompleteEpisodes = true;
    },
  });
  if (!choice.current() || choice.pending !== next) return true;
  choice.pending = null;
  const videos = peer && matchesSeries(owner.meta, peer) ? listedEpisodes(owner, peer, "alternate") : [];
  if (!videos.length) {
    render();
    return true;
  }
  if (owner.queueViewer && peer && owner.queueMeta && !releaseWithheld(owner.queueMeta) &&
      stationAllowed(owner.queueMeta) && owner.queueMeta.name === peer.name) owner.queueMeta = peer;
  else owner.queueMeta = undefined;
  owner.meta = { ...owner.meta, videos };
  if (peer && !owner.onDemand) bindNumbering(owner, peer, videos);
  owner.labels = seriesLabels(owner);
  choice.remaining = [];
  if (choice.link) landLink(owner, owner.meta, choice.link, true);
  if (owner.openEpisode) {
    if (document.activeElement === hostEl?.querySelector('[data-action="find-episodes"]')) armLinkFocus();
    await loadStreams(owner.type, owner.openEpisode.id);
  } else {
    renderFocusing({ action: "open-episode" });
  }
  return true;
}

/** Put a link's landing on the page: its episode opened (a link names it exactly, watched or not) and its offer
 *  kept for the video it lands on. An episode the title does not list leaves the page as it opens, with no time. */
function landLink(s: DetailState, meta: MetaItem, link: DetailLink, series: boolean): void {
  const landing = linkLanding(link, series, meta.videos ?? []);
  if (landing.episode) {
    s.comments?.close();
    s.selectedSeason = landing.episode.season ?? null;
    s.openEpisode = landing.episode;
  }
  const videoId = landing.episode?.id ?? (series ? null : meta.id);
  s.link = videoId ? { videoId, startSeconds: landing.startSeconds, from: link } : null;
}

/** The link's time still offered for `videoId`, or null. */
function linkStartFor(videoId: string | undefined): number | null {
  const link = state?.link;
  return link && videoId === link.videoId ? link.startSeconds : null;
}

/** Spend the link's offer when Play is pressed for its video, and return its time. The address drops the time so a
 *  refresh or a redraw does not offer it again, and Play gets its usual words back. Undefined for any other video. */
function useLinkOffer(videoId: string | undefined): number | undefined {
  const s = state;
  const link = s?.link;
  if (!s || !link || videoId !== link.videoId) return undefined;
  s.link = null;
  if (link.from.startSeconds !== null || link.from.play) forgetLinkTime(s, link.from);
  refreshPrimaryWords();
  return link.startSeconds ?? undefined;
}

/** Replace the address with the title route the link leaves behind: its episode, without the time or play request.
 *  Only while the address is still this title's. */
function forgetLinkTime(s: DetailState, from: DetailLink): void {
  const current = parseRoute();
  if (current.name !== "detail" || current.type !== s.type || current.id !== s.id) return;
  const route: Route = from.season !== null && from.episode !== null
    ? { name: "detail", type: s.type, id: s.id, season: from.season, episode: from.episode }
    : { name: "detail", type: s.type, id: s.id };
  replaceRoute(route);
}

// A link's page lands on its Play (the page's primary action) once it can play, unless the viewer acts first: a key,
// a point, a control pressed, or focus moved on from one of the page's controls (a game controller or a screen
// reader's cursor, which send no key). Their own place stands. A seat from nothing, or from outside the page (the
// TV remote layer's first focus), is not the viewer's. Nothing is armed for a plain open.
let releaseLinkFocus: (() => void) | null = null;

function armLinkFocus(): void {
  disarmLinkFocus();
  const viewerActed = (): void => disarmLinkFocus();
  const focusMoved = (event: FocusEvent): void => {
    const from = event.relatedTarget;
    if (from instanceof HTMLElement && hostEl?.contains(from)) disarmLinkFocus();
  };
  document.addEventListener("keydown", viewerActed, true);
  document.addEventListener("pointerdown", viewerActed, true);
  document.addEventListener("focusin", focusMoved, true);
  releaseLinkFocus = () => {
    document.removeEventListener("keydown", viewerActed, true);
    document.removeEventListener("pointerdown", viewerActed, true);
    document.removeEventListener("focusin", focusMoved, true);
  };
}

function disarmLinkFocus(): void {
  const release = releaseLinkFocus;
  releaseLinkFocus = null;
  release?.();
}

/** Focus the page's Play once it is on screen and enabled, for a link still waiting to land. Never under the player. */
function landLinkFocus(host: HTMLElement): void {
  if (!releaseLinkFocus || isPlayerOpen()) return;
  const primary = host.querySelector<HTMLElement>(".btn-primary:not([disabled])");
  if (!primary) return;
  disarmLinkFocus();
  primary.focus({ preventScroll: true });
  primary.scrollIntoView({ block: "nearest", inline: "nearest" });
}

/** Resolve the FULL trailer for this title from the VortX trailer backend (the same /yt resolver the native
 *  apps use). On success the Trailer button plays the progressive mp4 in the web player; on 404/error the
 *  backend url stays null and the button falls back to the YouTube iframe embed (or hides if neither works).
 *  Fail-soft, aborted on navigation, repaints on arrival. */
async function loadTrailer(meta: MetaItem): Promise<void> {
  const owner = state;
  trailerAbort?.abort();
  if (isSchedule(meta) || owner?.liveChannel) return;
  trailerAbort = new AbortController();
  const lang = userTrailerLang(getSettings().audioLang);
  const url = await resolveBackendTrailer(meta.id, meta.type, lang, trailerAbort.signal);
  // Staleness is title identity only: the trailer is tied to the title, not to a stream fetch, so it must
  // NOT be gated on streamReqToken (a same-title stream refetch - e.g. opening an episode - bumps that and
  // would wrongly drop a valid trailer). Navigating away is covered by the meta.id check plus trailerAbort.
  if (!state || state !== owner || state.meta?.id !== meta.id || state.metadata.signal.aborted || !state.sourcesCurrent?.()) return;
  if (!url) return; // no backend trailer - keep whatever the iframe fallback offers
  state.trailerUrl = url;
  // An open episode shows neither the trailer nor similar titles. Back renders both.
  if (!state.openEpisode) render();
}

async function loadSimilar(meta: MetaItem, providers: Addon[], request: RecommendationRead): Promise<void> {
  const owner = state;
  let page: RecommendationPage | undefined;
  const similar = await fetchSimilar(meta, providers, { ...request, admitted: access => { page = access; } });
  if (!state || state !== owner || state.meta?.id !== meta.id || state.meta.type !== meta.type ||
      request.signal.aborted || !request.current() || !page?.current()) return;
  const source = page;
  state.similarCurrent = () => request.current() && source.current();
  if (!owner.liveChannel && !owner.mix && meta.id === owner.id && meta.type === owner.type) {
    state.castRail = castRail(meta, similar, providers, request, source, state.castPage.restore,
      () => document.hidden || isPlayerOpen() || !!dismissBadges || !!hostEl?.querySelector(".trailer-overlay"));
  }
  if (!similar.length && !state.castRail && !source.remaining?.length) return;
  state.relatedOverflow = source.remaining;
  state.similarAliases = source.aliases;
  state.similar = similar;
  if (!state.openEpisode) render();
}

/** Fetch MDBList ratings for this title (no-op without a key / imdb id). Fail-soft; repaints on arrival. */
async function loadRatings(meta: MetaItem): Promise<void> {
  const key = getSettings().mdblistKey;
  const imdb = imdbId(meta);
  if (!key || !imdb) return;
  const owner = state;
  const r = await fetchRatings(imdb, meta.type, key);
  if (!state || state !== owner || state.meta?.id !== meta.id) return;
  state.ratings = r;
  render();
}

/** The IMDb id for a title (Cinemeta ids are already tt...; otherwise none). */
function imdbId(meta: MetaItem): string | undefined {
  return meta.id.startsWith("tt") ? meta.id : undefined;
}

function episodeContext(video?: Video | null) {
  return video ? { video, series: state?.meta?.name } : undefined;
}

/** state.groups after the user's Streams filters (Hide/Require/Safety/HDR-only/Max-quality/size/...). */
function filteredGroups(effects?: UnknownEffects, rejected?: WeakMap<Stream, string>): StreamGroup[] {
  return state ? applyStreamFilters(state.groups, getSettings(), sourcePreferences(), effects, rejected, episodeContext(state.openEpisode)) : [];
}

/** Leave manual rows and installation identity intact, even when an entire group fails the check. */
function automaticGroups(groups: RankedGroup[], episode?: Video | null): RankedGroup[] {
  const quality = sourcePreferences().guardAutoQuality;
  if (!quality && !episode) return groups;
  return groups.map(group => ({ ...group, streams: group.streams.filter(row =>
    (!quality || automaticQualityAllowed(row)) && (!episode || !episodeBonus(row, episode))) }));
}

function ordinaryResume(owner: DetailState) {
  const episode = owner.openEpisode;
  return !owner.resumeTitleWithheld && !(episode && owner.withheldResumeEpisodes?.has(episode.id)) &&
    !owner.privatePlayback && !owner.onDemand && !owner.fromQueue && !owner.mix && !owner.link &&
    (!owner.episodeChoice || (!!episode && owner.episodeChoice.confirmedResume === episode.id && owner.episodeChoice.current())) &&
    !owner.incompleteEpisodes && !!owner.sourcesCurrent?.() && privateAvailable(owner) &&
    (!episode || (!owner.ambiguousEpisodes?.has(episode.id) && episodeHasAired(episode)));
}

function resumeFile(owner: DetailState, follows?: (previous: string) => boolean) {
  return ordinaryResume(owner) && cwSource(owner.type, owner.id, owner.openEpisode?.id ?? owner.id, follows);
}

// A completed episode identifies its installation for Up Next. Its exact file and
// playhead are never candidates for the incoming episode.
function resumeChoice(owner: DetailState) {
  let after: Video | undefined;
  const key = resumeFile(owner, id => {
    const previous = owner.meta?.videos?.find(video => video.id === id);
    if (!previous || !owner.openEpisode || nextEpisode(previous) !== owner.openEpisode) return false;
    after = previous;
    return true;
  });
  return key ? { key, after } : undefined;
}

// This check belongs to automatic Watch and Resume only. The manual
// source list keeps its original rows, including other editions.
function watchFile(owner: DetailState | null | undefined, row: Stream, floor?: number) {
  if (owner?.meta && (owner.type === "movie" || owner.openEpisode) &&
      anotherFilmYear(row, owner.meta.name, owner.meta.releaseInfo, !!owner.openEpisode)) return false;
  return floor === undefined || (!isTorrent(row) && pictureClass(resolutionOf(row)) >= pictureClass(floor));
}

function matchingResumeFile(owner: DetailState, groups: StreamGroup[], key: string, episode: Video | null,
  eligible: RankedGroup[], snapshot: ReleaseSnapshot) {
  const meta = owner.meta, { named } = resumeEvidence(key);
  return preferredFile(groups, key, episode, row => {
    // An exact file can have an absent or understated resolution label.
    // Its decoded height is a floor for substitute files only.
    if (isTorrent(row) || !watchFile(owner, row) || !eligible.some(group => group.streams.includes(row))) return false;
    if (!resumeSource(row, episode, snapshot, meta?.name)) {
      // preferredFile already compared the whole saved digest, including
      // installation, filename and byte count. No substitute uses this label.
      const label = !named && measuredFileLabel(row, episode, meta?.name);
      return !!label && resumeSource(row, label, snapshot, meta?.name);
    }
    // Even a stable file key cannot overrule a fresh claim of another file.
    if (!named) return true;
    const claimed = meta && directRelease(row, episode, meta.name, meta.releaseInfo, "resume");
    if (claimed) return !claimed.unusual;
    // A catalogue can change language. Only a complete saved file digest
    // and its independent member name can stand in for the previous title.
    const file = row.behaviorHints?.filename;
    if (!file || !meta || !sameResumeName(key, row)) return false;
    const prefix = (episode ? /^(.+?)[. _-]+(?:s\d+[. _-]*e\d+|\d+x\d+)\b/i :
      /^(.+)[. _-]+(?:19|20)\d\d\b/).exec(file)?.[1];
    return !!prefix && resumeTier(key, "", row, episode, prefix, meta.releaseInfo) === 0;
  }, "resume", meta?.name);
}

function watchPick(groups: RankedGroup[], snapshot: ReleaseSnapshot, resume: boolean | "home" = false,
    retried = false): Stream | undefined {
  const { preferredQuality, sourceOrder, preferKeywords } = getSettings();
  const owner = state;
  const choice = resume && owner && !owner.streamsLoading && owner.listingCurrent?.() && allowAutomaticPlayback()
    ? resumeChoice(owner) : undefined;
  const key = choice?.key, after = choice?.after;
  const evidence = key ? resumeEvidence(key) : undefined;
  let eligible = automaticGroups(groups, owner?.openEpisode);
  if (key && evidence) {
    // The listing already checked the file's label. A season pack can print
    // a second, much larger total. Check only the byte hint on a substitute.
    const limit = getSettings().maxFileSizeGB;
    if (limit) eligible = eligible.map(group => ({ ...group, streams: group.streams.filter(row =>
      sameResumeName(key, row) || (row.behaviorHints?.videoSize ?? 0) <= limit * 1024 ** 3) }));
  }
  if (key && owner && evidence && !after) {
    const matched = matchingResumeFile(owner, owner.groups, key, owner.openEpisode, eligible, snapshot);
    if (matched) return matched;
  }
  if (resume === "home" && owner) eligible = eligible.map(group => ({ ...group,
    streams: group.streams.filter(row => resumeSource(row, owner.openEpisode, snapshot, owner.meta?.name)) }));
  const episode = resume && owner?.openEpisode;
  if (episode && eligible.some(group => group.streams.some(row => dashedEpisodeNumber(row) === episode.episode))) {
    // A list that names the local episode can also contain its neighbours.
    // Keep out-of-season running numbers and the exact saved file above.
    const season = new Set(owner.meta?.videos?.filter(video => video.season === episode.season).map(video => video.episode));
    eligible = eligible.map(group => ({ ...group, streams: group.streams.filter(row => {
      const number = dashedEpisodeNumber(row);
      return number === undefined || number === episode.episode || !season.has(number);
    }) }));
  }
  if (evidence || owner?.type === "movie" || (owner?.openEpisode && owner.meta?.releaseInfo)) eligible = eligible.map(group => ({ ...group,
    streams: group.streams.filter(row => {
      // For Up Next the next file will have a different name. An absent
      // label is not a smaller picture. Still check the episode and year.
      if ((after || evidence?.named && evidence.unlabelled) && evidence?.floor && !resolutionOf(row)) return !isTorrent(row) && watchFile(owner, row);
      const height = resolutionOf(row);
      if (watchFile(owner, row, evidence?.floor)) return true;
      // Some exact releases have no resolution label, even after the URL
      // rotates. A different encode still has to meet the measured floor.
      return !height && key && evidence?.named && !isTorrent(row) && watchFile(owner, row) && sameResumeName(key, row);
    }) }));
  if (key && owner && evidence) {
    if (evidence.named && owner.meta) {
      const installed = resumeProvider(key);
      if (!installed) return;
      // Inspect the unfiltered reply. Hidden rows, incomplete identities
      // and conflicting installations are not an absent provider.
      const original = owner.groups.filter(group => installed(group.transportUrl));
      const active = addons.filter(addon => installed(addon.transportUrl));
      const missing = !active.length && !original.length;
      const reply = active.length === 1 && original.length === 1 && !original[0].incompleteIdentity ? original[0] : undefined;
      const noCopy = reply && !reply.streams.length &&
        (!reply.issue || reply.issue === "No sources" || /^HTTP (401|403|404)$/.test(reply.issue));
      const unavailable = reply && temporaryListing(reply);
      const elsewhere = !!evidence.floor && (missing || noCopy || unavailable && (resume !== "home" || retried));
      // Give temporary failures a retry before accepting a substitute.
      // A successful reply with other rows can only be supplemented by the exact file.
      const identicalOnly = addons.length > 1 && !!evidence.floor && !elsewhere && reply &&
        (unavailable || !reply.issue && !reply.streams.some(row => sameResumeName(key, row)));
      const allowed = (base: string) => (elsewhere ? !installed(base) : identicalOnly || installed(base)) &&
        addons.filter(addon => addon.transportUrl === base).length === 1;
      const strict = getSettings().preferredAudioOnly || sourcePreferences().hideUnknownAudio;
      const preferredAudio = rowViewerLanguage(getSettings().audioLang ?? "");
      const listed = listedResumeFiles(owner.groups, owner.openEpisode, allowed, owner.meta.name);
      let best = Infinity;
      const tiers = new Map<Stream, number>();
      for (const group of eligible) {
        if (!allowed(group.base)) continue;
        const other = !installed(group.base);
        for (const row of group.streams) {
          if (other && identicalOnly && !sameResumeName(key, row)) continue;
          if (!listed.has(row) || !resumeSource(row, owner.openEpisode, snapshot, owner.meta.name)) continue;
          const crossProvider = other && !missing;
          const tier = resumeTier(key, group.base, row, owner.openEpisode, owner.meta.name, owner.meta.releaseInfo,
            !strict, crossProvider && (noCopy || unavailable) ? "heard" : crossProvider, preferredAudio, after);
          if (tier === undefined) continue;
          if (tier === 0) return row;
          // Each release family ranks known audio just ahead of unknown.
          // Within that family prefer the watched picture size before audio.
          const family = Math.floor(tier / 2);
          const height = lines(resolutionOf(row));
          const larger = !after && evidence.floor && pictureClass(height) > pictureClass(evidence.floor);
          // Prefer a labelled HD alternative over likely SD after a labelled HD
          // episode. An entire series can use the same tags without naming a height.
          const likelySD = !evidence.unlabelled && pictureClass(evidence.floor) > 480 && !height &&
            /\b(?:sd|hdtv|pdtv|dsr|dvd(?:rip)?|xvid)\b/i.test(
              [row.name, row.title, row.behaviorHints?.filename ?? row.description].join(" ").replaceAll("_", " "));
          const rank = (likelySD ? 16 : 0) + family * 4 + (larger ? 2 : 0) + tier % 2;
          if (rank > best) continue;
          best = rank;
          tiers.set(row, rank);
        }
      }
      if (tiers.size) {
        const choices = eligible.map(group => ({ ...group, streams: group.streams.filter(row => tiers.get(row) === best) }));
        const picked = pickPreferred(choices, preferredQuality, sourceOrder, snapshot, preferKeywords, owner.shortlists);
        if (picked) return picked;
      }
      if (resume === "home" || evidence.floor) return;
    } else if (!evidence.named && evidence.floor && owner.meta) {
      // Some older files saved only the exact link key and picture height.
      // After a miss, the viewer's language is a preference, never a claim
      // that a newly listed encode is the same release.
      const language = rowViewerLanguage(getSettings().audioLang ?? "");
      const known = new Set<Stream>();
      eligible = eligible.map(group => ({ ...group, streams: group.streams.filter(row => {
        if (!resumeSource(row, owner.openEpisode, snapshot, owner.meta?.name)) return false;
        if (!language && !evidence.heard) return true;
        const spoken = resumeAudio(row);
        if (!spoken.size) return true;
        if (evidence.heard ? ![...spoken].some(evidence.heard) : !spoken.has(language)) return false;
        known.add(row);
        return true;
      }) }));
      // An ambiguous or missing file match cannot promote a bare resolution
      // label. Use the watched size only for an independently identified release.
      const meta = owner.meta;
      if (!after) {
        const matching = eligible.map(group => ({ ...group, streams: group.streams.filter(row => {
          if (pictureClass(resolutionOf(row)) !== pictureClass(evidence.floor)) return false;
          const release = directRelease(row, owner.openEpisode, meta.name, meta.releaseInfo, "resume");
          return release?.catalogueTitle && release.credit && !release.unusual;
        }) }));
        if (matching.some(group => group.streams.length)) eligible = matching;
      }
      if (eligible.some(group => group.streams.some(row => known.has(row)))) {
        eligible = eligible.map(group => ({ ...group, streams: group.streams.filter(row => known.has(row)) }));
      }
    }
  }
  const pick = (choices: RankedGroup[]) => {
    const top = pickPreferred(choices, preferredQuality, sourceOrder, snapshot, preferKeywords, state?.shortlists);
    if (!top || (!state?.streamsLoading && !state?.previewBase) || !declaresProtection(top)) return top;
    // Preserve the manual disclosure, but a blocked file cannot occupy the early Watch slot.
    const clear = choices.map(g => ({ ...g, streams: g.streams.filter(row => !declaresProtection(row)) }));
    return pickPreferred(clear, preferredQuality, sourceOrder, snapshot, preferKeywords, state?.shortlists);
  };
  // Opening Sources or Quality exposes later replies without replacing the advertised Watch choice.
  const base = state?.previewBase;
  const first = base && eligible.length > 1 && eligible.find(group => group.base === base);
  if (first) {
    const row = pick([first]);
    if (row && snapshot.verdict(row) !== "dead") return row;
  }
  return pick(eligible);
}

/** Keep rows separate until the automatic admission rule has checked every installation. */
function continuityGroups(groups = state?.groups ?? [], episode = state?.openEpisode): RankedGroup[] {
  const filtered = applyStreamFilters(groups, getSettings(), sourcePreferences(), undefined, undefined, episodeContext(episode));
  return automaticGroups(filtered.map(({ transportUrl, addonName, streams }) =>
    ({ base: transportUrl, addon: addonName, streams })));
}

/** Only visible lists and the quality picker need the full display order. */
function rankedFiltered(snapshot: ReleaseSnapshot = releases()): RankedGroup[] {
  return rankForList(filteredGroups(), snapshot);
}

function rankForList(groups: StreamGroup[], snapshot: ReleaseSnapshot): RankedGroup[] {
  const settings = getSettings();
  return rankedGroups(groups, settings.useAddonOrder, settings.sourceOrder, snapshot, settings.preferKeywords);
}

const streamCount = (groups: readonly RankedGroup[]): number => groups.reduce((n, g) => n + g.streams.length, 0);

/** The groups the source list offers before its own filters: the filtered ones, or every playable source while
 *  the viewer has asked to see the ones their filters hide. */
function listedGroups(snapshot: ReleaseSnapshot, slot?: number): RankedGroup[] {
  if (!state) return [];
  const groups = state.showFiltered ? state.groups : filteredGroups();
  if (slot === undefined) return rankForList(groups, snapshot);
  // Ranking drops groups without playable rows. Search and quick filters preserve
  // the remaining slots even when empty, so only the clicked group needs ranking.
  for (const group of groups) {
    if (state.sourceFilter !== null && group.transportUrl !== state.sourceFilter) continue;
    if (group.streams.some(isPlayable) && slot-- === 0) return rankForList([group], snapshot);
  }
  return [];
}

// Preserve each installation slot, even when the format estimate excludes all its files.
function byFormat(groups: readonly RankedGroup[], only?: boolean): readonly RankedGroup[] {
  return only ? groups.map(group => ({ ...group,
    streams: group.streams.filter(row => assessment(row, declaresProtection(row)).likely) })) : groups;
}

/** What the source list shows after the query, range and codec filters. A row's add-on and index
 *  point into this projection, so a click resolves against the same one the viewer saw. The order (Best, Size,
 *  Seeders) only rearranges rows and never changes an index. */
function displayedGroups(snapshot: ReleaseSnapshot, query = EMPTY_SOURCE_SEARCH, slot?: number,
  compatibleOnly = state?.compatibleOnly): readonly RankedGroup[] {
  const listed = byFormat(searchSourceGroups(listedGroups(snapshot, slot), query), compatibleOnly);
  return state ? new SourceQuickFilterIndex(listed).matchingGroups(state.quickFilters) : listed;
}

/** Only the viewer’s remembered range and codec cross episode boundaries. */
function resetListSession(s: DetailState): void {
  s.choosingNext = undefined;
  s.homeEpisode = undefined;
  s.comments?.close();
  s.shortlist?.retire();
  s.shortlist = s.measured = undefined;
  s.privatePlayback = undefined;
  s.queue = undefined;
  cancelTorrentCheck(s);
  cancelFollowUps(s);
  s.torrentRejected = false;
  s.protectionHeld = false;
  s.backups = undefined;
  s.previewBase = undefined;
  s.sourceSort = null;
  s.usenetOrder = "original";
  s.separate = null;
  s.limitPerAddon = false;
  s.sourceSearch = EMPTY_SOURCE_SEARCH;
  s.compatibleOnly = false;
  s.quickFilters = s.filterMemory?.filters() ?? NO_QUICK_FILTERS;
  s.quickMenu = null;
  s.showFiltered = false;
}

/** What this browser remembers about the active profile's usenet links (dead ones rank last). */
function releases(): ReleaseSnapshot {
  return webReleaseMemory.snapshot();
}

/** The release memory the visible rows were ranked with (the last render). A verdict learned since (a load
 *  failure while the player was open) moves a row only at the next render, so a row or variant click resolves
 *  against this one and plays the row the viewer saw. */
let renderedReleases: ReleaseSnapshot | null = null;

function shownReleases(): ReleaseSnapshot {
  return renderedReleases ?? releases();
}

/** Remember how a usenet link turned out: played, or could not be loaded (twice marks it dead). A network
 *  error or an offline browser teaches nothing. Other links are ignored. */
function rememberSourceOutcome(stream: Stream | undefined, outcome: SourceOutcome): void {
  if (!stream) return;
  if (outcome.kind === "played") webReleaseMemory.recordPlayed(stream);
  else if (countsAgainstLink(outcome.code, isWebReady(stream), browserOnline())) webReleaseMemory.recordFailure(stream);
}

// Once the main listing settles, retries and deferred backups still occupy provider slots.
// Cancel them together when this listing is retired. A prepared episode owns its own reads.
function cancelFollowUps(owner: DetailState): void {
  owner.followUps?.abort();
  owner.followUps = undefined;
  owner.retrying = undefined;
}

function cancelLookups(owner: DetailState | null): void {
  if (!owner) return;
  owner.shortlist?.retire();
  cancelFollowUps(owner);
  owner.loading?.cancel();
  owner.loading = undefined;
  owner.preparing?.request.cancel();
  owner.preparing = null;
}

function acceptsStation(owner: DetailState, transport: string): boolean {
  const route = parseRoute();
  return route.name === "detail" && route.type === owner.type && route.id === owner.id &&
    !!route.station && !!owner.liveChannel?.accepts?.(route.station, transport);
}

/** Publish the first useful installation while the full ranked listing is still pending.
 *  Next has a stricter shortcut. Only the watched installation can supply its release, and
 *  only after the player actually asks to advance. A configured backup policy still runs in full. */
function findStreams(owner: DetailState, type: string, id: string, episode: Video | null,
  current: () => boolean, watched?: () => WatchedSource | null, refind = false, resume?: ResumeLookup,
  installed = addonOrder(addons, "stream", owner.meta && !owner.liveChannel && !owner.onDemand &&
    !owner.fromQueue && !owner.mix && !watched && !resume ? "title" : undefined)): DetailLookup {
  const controller = new AbortController();
  const live = !!owner.liveChannel || (!!episode && owner.liveEpisodes.has(episode));
  // A child can request only another aired episode of the opened series,
  // from the installation that supplied the playing file.
  if (watched && !resume && episode && !live && owner.openEpisode === episode &&
      type === "series" && owner.type === type && owner.meta?.type === type && owner.meta.id === owner.id &&
      !owner.fromQueue && !owner.onDemand && !owner.mix && !owner.privatePlayback && !owner.incompleteEpisodes &&
      owner.meta.videos?.includes(episode) && !owner.ambiguousEpisodes?.has(id) &&
      !owner.withheldResumeEpisodes?.has(id) && episodeHasAired(episode) && activeProfile().kids &&
      owner.mountedSource?.() && captureProgressAdmission(undefined, true).childPlayback?.()) {
    const prior = watched();
    const own = prior && addons.filter(addon => prior.installedAt(addon.transportUrl));
    if (own?.length === 1) installed = addonOrder(own, "stream", "title");
  }
  // Next can be prepared before it is opened. Pin this lookup's target now, including
  // on both listing guards that can survive a conditional backup search.
  const title = owner.id, season = episode?.season, number = episode?.episode;
  const hint = movieVideoID(type, id, owner.meta, episode, live);
  const sameTarget = () => owner.id === title && owner.type === type && (episode
    ? episode.id === id && episode.season === season && episode.episode === number
    : title === id && movieVideoID(type, id, owner.meta, null, !!owner.liveChannel) === hint);
  const roles = installed.backups;
  const order = { ...installed, current: () => sameTarget() && installed.current(),
    backups: roles && { ...roles, current: () => sameTarget() && roles.current() } };
  // An installation returns one complete group. Only it can supply a matching release.
  // Wake an explicit preload request without completing the listing or cancelling other providers.
  let notify: ((reply: WatchedReply) => void) | undefined;
  let match: StreamGroup | undefined;
  const nextReplies = new Map<string, StreamGroup>();
  const fastResume = resume && !resume.after && !roles?.selected.size && order.addons.length > 1 ? resume : undefined;
  const titleChoice = !watched && !owner.resuming && !live && owner.openEpisode === episode && allowAutomaticPlayback()
    ? resumeChoice(owner) : undefined;
  const key = resume?.key ?? titleChoice?.key;
  const priority = key ? resumeProvider(key) : undefined;
  let finish: ((groups: StreamGroup[]) => void) | undefined;
  let requestedList = false;
  const advance = () => {
    if (owner.openEpisode !== episode || controller.signal.aborted) return;
    // Choosing sources joins the existing lookup, but must not let a match
    // from the previous installation cancel the rest of the listing.
    if (owner.sourceListMode === "viewer") requestedList = true;
    if (requestedList || !match || !finish || !watched || !current() || !order.current()) return;
    const row = nextStream([match], watched(), episode);
    if (!row?.url || declaresProtection(row) || !current() || !order.current()) return;
    // Only the watched installation can start playback. Keep other replies already in
    // hand for manual selection, without waiting for the remaining providers.
    finish(order.addons.flatMap(addon => nextReplies.get(addon.transportUrl) ?? []));
    controller.abort();
  };
  // The desktop server can finish starting between two replies. Retain the first manual
  // and Watch candidates, then recheck live filters without refetching.
  let waitingTorrent: StreamGroup | undefined;
  let waitingWatch: StreamGroup | undefined;
  let manualOnly = false;
  const arrivals: StreamGroup[] = [];
  const preview = (group: StreamGroup, drawing = true) => {
    if (controller.signal.aborted || !owner.streamsLoading || !current() || !order.current()) return;
    const expanded = owner.sourceListMode || owner.pickerOpen;
    const startingDesktop = desktop.isDesktop() && !desktop.torrentsAvailable();
    // A malformed pack must not claim the first preview and cancel providers still in flight on click.
    if (desktop.isDesktop() && group.streams.some(isTorrent)) {
      const movie = torrentMovie(owner), meta = owner.meta;
      const target = !meta || meta.id !== owner.id || isSchedule(meta) ? null : movie ? { movie } :
        episode && !live && isSeries(type) && isSeries(meta.type) ? { episode } : null;
      const streams = group.streams.filter(row => !isTorrent(row) || (target && desktop.canCheckTorrent(row, target)));
      if (!streams.length) return;
      if (streams.length !== group.streams.length) group = { ...group, streams };
    }
    const local = sourcePreferences();
    const [filtered] = applyStreamFilters([group], getSettings(), local, undefined, undefined, episodeContext(episode));
    if (startingDesktop) {
      const checkable = (row: Stream) => isTorrent(row) && !declaresProtection(row);
      if (!waitingTorrent && filtered.streams.some(checkable)) waitingTorrent = group;
      if (local.guardAutoQuality && !waitingWatch &&
          filtered.streams.some(row => checkable(row) && automaticQualityAllowed(row))) waitingWatch = group;
    }
    if (!filtered.streams.some(row => isPlayable(row) && !declaresProtection(row))) return;
    // Keep Watch bound to the displayed direct choice if its provider also returned a torrent.
    // The complete listing will include both when it replaces this preview.
    if (startingDesktop) group = { ...group, streams: group.streams.filter(row => !isTorrent(row)) };
    if (!owner.groups.length) {
      owner.groups = [group];
      manualOnly = local.guardAutoQuality && !filtered.streams.some(row =>
        isPlayable(row) && !declaresProtection(row) && automaticQualityAllowed(row));
    } else {
      const top = manualOnly && local.guardAutoQuality && watchPick(playableGroups([filtered]), shownReleases());
      const enablesWatch = top && !declaresProtection(top) && !watchPick(playableGroups(filteredGroups()), shownReleases());
      if (!enablesWatch && !expanded) {
        arrivals.push(group);
        return;
      }
      // The desktop server may now be able to check a file from a reply already on screen.
      const received = new Map(owner.groups.map(g => [g.transportUrl, g]));
      if (received.has(group.transportUrl) && group !== waitingWatch) return;
      received.set(group.transportUrl, group);
      owner.groups = order.addons.flatMap(addon => received.get(addon.transportUrl) ?? []);
      if (enablesWatch) manualOnly = false;
    }
    if (!manualOnly) {
      owner.previewBase ??= group.transportUrl;
      waitingTorrent = waitingWatch = undefined;
    }
    owner.listingCurrent = order.current;
    if (drawing) renderProviderUpdate();
  };
  // Keep unattended replies cheap. Opening either picker draws all the waiting groups once.
  const showArrivals = () => {
    if (!owner.sourceListMode && !owner.pickerOpen) return;
    for (const group of arrivals.splice(0)) preview(group, false);
  };
  let drawQueued = false;
  const held: StreamGroup[] = [];
  const onGroup = (group: StreamGroup, pending: number) => {
    if (!owner.meta) { if (pending) held.push(group); return; }
    // The last reply of a complete search already has a final, ordered result to publish.
    if (!pending && (watched || !order.backups?.selected.size)) {
      arrivals.length = 0;
      return;
    }
    if (fastResume && finish) {
      nextReplies.set(group.transportUrl, group);
      if (controller.signal.aborted || (priority && !priority(group.transportUrl)) ||
          !current() || !order.current() || !fastResume.ready() || resumeFile(owner) !== fastResume.key) return;
      const snapshot = releases();
      const eligible = automaticGroups(playableGroups(applyStreamFilters([group], getSettings(), sourcePreferences(), undefined, undefined, episodeContext(episode)), snapshot), episode);
      const row = matchingResumeFile(owner, [group], fastResume.key, episode, eligible, snapshot);
      if (!row || !current() || !order.current() || !fastResume.ready()) return;
      const groups = order.addons.flatMap(addon => nextReplies.get(addon.transportUrl) ?? []);
      // Even a filtered duplicate in another completed response vetoes a shortcut.
      if (groups.some(other => other !== group && other.streams.some(candidate => candidate.url === row.url))) return;
      fastResume.matched = row;
      finish(groups);
      controller.abort();
      return;
    }
    if (watched) {
      if (!request.watchedInstallation || controller.signal.aborted || !current() || !order.current() ||
          order.addons.filter(addon => addon.transportUrl === group.transportUrl).length !== 1) return;
      nextReplies.set(group.transportUrl, group);
      if (request.watchedInstallation(group.transportUrl)) {
        match = group;
        notify?.({ group, at: Date.now() });
        advance();
      }
      return;
    }
    if (!owner.streamsLoading || controller.signal.aborted) return;
    if (!owner.groups.length || manualOnly) return preview(group);
    arrivals.push(group);
    // Coalesce same-turn replies without making the first choice wait for a timer or another frame.
    if (!drawQueued && (owner.sourceListMode || owner.pickerOpen)) {
      drawQueued = true;
      queueMicrotask(() => {
        drawQueued = false;
        const before = owner.groups;
        showArrivals();
        if (owner.groups !== before) renderProviderUpdate();
      });
    }
  };
  const read: typeof fetchStreams = (providers, kind, target, listing) =>
    fetchStreams(providers, kind, target, {
      current: listing?.current ?? current, refind, signal: listing?.signal ?? controller.signal, onDemand: owner.onDemand ?? owner.fromQueue,
      acceptsStation: transport => acceptsStation(owner, transport), titleId: owner.id,
      get foreground() { return owner.openEpisode === episode; },
      watchedInstallation: listing?.watchedInstallation ?? priority,
      // A prepared Next starts before the episode opens. In a single wave fetchStreams
      // grants this window only to the watched installation or the sole eligible provider.
      continuingUntil: (owner.openEpisode === episode && (watched || owner.resuming)) ||
        (!live && (kind === "movie" || kind === "series") && providers === order.addons)
        ? resume?.until ?? performance.now() + CONTINUE_WINDOW_MS : undefined,
      movieVideoID: listing?.movieVideoID,
      onGroup: order.addons.length > 1 ? onGroup : undefined,
    });
  const request = streamLookup(order, read, type, id, owner.meta, episode, live, current, watched);
  const watchedReply = request.watchedInstallation && owner.openEpisode !== episode && order.addons.length > 1
    ? new Promise<WatchedReply>(resolve => { notify = resolve; }) : undefined;
  if ((request.watchedInstallation || fastResume) && order.addons.length > 1) {
    request.promise = Promise.race([request.promise, new Promise<StreamGroup[]>(resolve => { finish = resolve; })]);
  }
  const desktopReady = () => {
    if (!desktop.torrentsAvailable() || !request.current()) return;
    if (waitingTorrent) preview(waitingTorrent);
    if (waitingWatch && waitingWatch !== waitingTorrent) preview(waitingWatch);
  };
  const admit = () => { for (const group of held.splice(0)) onGroup(group, 1); };
  const retainStream = "retainStream" in installed && installed.retainStream;
  const retain = retainStream ? (transport: string) => {
    const current = retainStream(transport);
    return () => sameTarget() && current();
  } : undefined;
  return Object.assign(request, { cancel: () => controller.abort(), advance, desktopReady, showArrivals, watchedReply, admit,
    retainStream: retain });
}

/** Fetch streams for a movie or episode id; only the newest request may repaint the surface. */
async function loadStreams(type: string, id: string, current: () => boolean = () => true,
  watched?: () => WatchedSource | null, refind = false, early?: DetailLookup, resume?: ResumeLookup): Promise<boolean> {
  if (!state || (isSeries(type) && !state.openEpisode) || (state.episodeChoice && !state.episodeChoice.current())) return false;
  const owner = state;
  const token = ++streamReqToken;
  if (!watched && !owner.resuming && !owner.sourceListMode && resumeFile(owner)) {
    refind = true;
    early = undefined;
  }
  if (owner.loading !== early) owner.loading?.cancel();
  owner.shortlist?.retire();
  owner.shortlist = owner.measured = undefined;
  state.streamsLoading = true;
  state.sourcePage = new SourcePage();
  state.groups = [];
  state.listingCurrent = undefined;
  state.previewBase = undefined;
  state.backups = undefined;
  cancelFollowUps(owner);
  if (!sourcesCurrent(owner)) return false;
  const episode = owner.openEpisode;
  const active = () => state === owner && token === streamReqToken && owner.openEpisode === episode &&
    current() && !!owner.sourcesCurrent?.() && (!owner.episodeChoice || owner.episodeChoice.current());
  const request = owner.loading = early ?? findStreams(owner, type, id, episode, active, watched, refind, resume);
  render();
  early?.admit?.();
  const groups = await request.promise;
  if (state !== owner || token !== streamReqToken || owner.loading !== request ||
      (owner.episodeChoice && !owner.episodeChoice.current())) return false;
  owner.loading = undefined;
  const preview = owner.groups.length > 0;
  const accepted = active() && request.current();
  state.groups = accepted ? groups : [];
  state.previewBase = undefined;
  state.backups = accepted ? request.more : undefined;
  state.listingCurrent = accepted ? request.current : undefined;
  state.streamsLoading = false;
  if (preview) renderProviderUpdate();
  // The first Next listing is drawn by playEpisodeById after dispatching the watched row.
  else if (!accepted || !watched || refind) render();
  return accepted;
}

/** A recovered provider may precede the source that owns focus. Keep the actual file,
 *  including a focused quality variant, even if its previous index now means another row. */
function renderProviderUpdate(): void {
  if (!hostEl || state?.resuming) return;
  if (state?.bingeHeld === "empty" && state.groups.some(g => g.streams.length)) liftBingeHold(state);
  const trailer = hostEl.querySelector(".trailer-overlay");
  if (trailer) {
    trailer.setAttribute("data-provider-refresh", "");
    return;
  }
  const before = focusedControl(hostEl);
  const action = before?.data.action;
  const fileAt = (data: DOMStringMap) => action === "play-variant"
    ? state?.renderedVariants?.[Number(data.index)]
    : state?.renderedSources?.visible[Number(data.group)]?.streams[Number(data.index)];
  const file = before && (action === "play-stream" || action === "play-variant") ? fileAt(before.data) : undefined;
  // A TV's ordinary ordinal fallback could briefly focus the wrong release before the exact file.
  render(file && (action === "play-variant" ? { variant: file } : { source: file }));
  if (!before || dismissBadges || isPlayerOpen()) return;
  if (file) {
    const same = Array.from(hostEl.querySelectorAll<HTMLButtonElement>("[data-action]")).find(button =>
      button.dataset.action === action && fileAt(button.dataset) === file);
    // The same route can now be grouped under an earlier provider's copy of this file.
    if (same?.disabled && same.dataset.alternative === "true") {
      const panel = same.closest<HTMLElement>('[role="group"]');
      const toggle = panel?.hidden && hostEl.querySelector<HTMLElement>(`[data-action="source-alternatives"][aria-controls="${panel.id}"]`);
      if (toggle) toggleSourceRoutes(toggle, false);
    }
    if (same && !same.disabled && hostEl.contains(same)) {
      same.focus({ preventScroll: true });
      same.scrollIntoView({ block: "nearest", inline: "nearest" });
    } else restoreControlFocus(hostEl, null, [{ action: "toggle-sources" }]);
  } else if (action === "retry-provider" || action === "all-backups") {
    restoreControlFocus(hostEl, null, [before.data, { action: "toggle-sources" }, { action: "refresh-sources" }]);
  } else if (!tvFocusOn()) restoreControlFocus(hostEl, before);
}

function retryConnection(offline: boolean): void {
  const status = hostEl?.querySelector<HTMLElement>("[data-provider-connection]");
  if (status) status.textContent = offline ? "Offline. Reconnect, then choose Retry." : "";
}

function homeResumePick(page: DetailState, retried = false) {
  const snapshot = releases();
  if (page !== state) return;
  return watchPick(playableGroups(filteredGroups(), snapshot), snapshot, "home", retried);
}

const soleTimeout = (groups: readonly StreamGroup[]) =>
  groups.length === 1 && !groups[0].streams.length && groups[0].issue === "Request timed out";

const temporaryListing = (group: StreamGroup) => !group.streams.length &&
  /^(?:HTTP (?:408|429|5\d\d)|Could not reach this add-on|Request timed out)$/.test(group.issue ?? "");

// Keep the original Home press and source list. Re-read only a failed installation,
// never a successful empty reply, a denied request or the whole add-on roster.
async function retryResumeListing(page: DetailState, id: string, ready: () => boolean, resume?: ResumeLookup) {
  const token = streamReqToken, { signal } = page.metadata;
  const active = () => state === page && token === streamReqToken && !signal.aborted && browserOnline() &&
    ready() && !!page.listingCurrent?.() && !!page.sourcesCurrent?.() && (!resume || resumeChoice(page)?.key === resume.key);
  const preferred = resume && resumeProvider(resume.key);
  const delays = preferred ? [1000, 3000, 6000] : [1500, 3500, 5000];
  for (const delay of delays) {
    if (!active()) return;
    const failed = page.groups.filter(group => temporaryListing(group) &&
      (group.issue !== "Request timed out" || (!resume?.retried && preferred?.(group.transportUrl))));
    const selected = failed.filter(group => preferred?.(group.transportUrl));
    // Other providers may have replied with a different show or a different release.
    // They can end this wait only if they actually supplied an admissible resume.
    if (page.groups.some(group => group.streams.length) && (!selected.length || homeResumePick(page))) return;
    const retry = selected.length ? selected : failed;
    const installed = addons.filter(addon => retry.some(group => group.transportUrl === addon.transportUrl));
    if (!installed.length) return;
    if (resume && performance.now() + delay >= resume.until) {
      if (selected.length) resume.retried = true;
      return;
    }
    await new Promise<void>(resolve => {
      const finish = () => {
        clearTimeout(timer);
        signal.removeEventListener("abort", finish);
        resolve();
      };
      const timer = setTimeout(finish, delay);
      signal.addEventListener("abort", finish, { once: true });
    });
    if (!active()) return;
    if (resume && performance.now() >= resume.until) {
      if (selected.length) resume.retried = true;
      return;
    }
    const results = await fetchStreams(installed, page.type, id, {
      current: active, refind: true, signal, titleId: page.id, onDemand: page.onDemand ?? page.fromQueue,
      continuingUntil: resume?.until, watchedInstallation: preferred,
      movieVideoID: movieVideoID(page.type, id, page.meta, page.openEpisode, false),
    });
    if (!active()) return;
    if (resume && selected.length) resume.retried = true;
    page.groups = page.groups.map(group => retry.includes(group)
      ? results.find(result => result.transportUrl === group.transportUrl) ?? group : group);
  }
}

async function retryProvider(node: HTMLElement): Promise<boolean> {
  if (!state || !hostEl?.contains(node) || state.streamsLoading || state.backups?.busy ||
      document.hidden || isPlayerOpen() || desktop.nativePlaybackOwned()) return true;
  const owner = state, token = streamReqToken, episode = owner.openEpisode;
  const addon = addons[Number(node.dataset.provider)];
  const group = owner.groups.find(g => g.transportUrl === addon?.transportUrl);
  if (!group?.issue || group.streams.length || owner.retrying?.has(group)) return true;
  const id = episode?.id ?? owner.id;
  const hint = movieVideoID(owner.type, owner.id, owner.meta, episode, !!owner.liveChannel);
  const current = () => state === owner && token === streamReqToken && owner.openEpisode === episode &&
    owner.meta?.id === owner.id && owner.meta.type === owner.type &&
    owner.groups.includes(group) && !!owner.sourcesCurrent?.() && !!owner.listingCurrent?.() &&
    (!owner.episodeChoice || owner.episodeChoice.current());
  if (!addon || !current()) return true;
  const offline = !browserOnline();
  retryConnection(offline);
  if (offline) return true;
  (owner.retrying ??= new Set()).add(group);
  node.setAttribute("aria-disabled", "true");
  node.textContent = `Checking ${providerLabel(group.addonName)}…`;
  const { signal } = owner.followUps ??= new AbortController();
  const [result] = await fetchStreams([addon], owner.type, id, {
    current: () => browserOnline() && current(), movieVideoID: hint, signal, refind: true,
    acceptsStation: transport => acceptsStation(owner, transport), titleId: owner.id, onDemand: owner.onDemand ?? owner.fromQueue });
  // Reconnecting can start a new retry for this very group before the abandoned read settles.
  if (signal.aborted || token !== streamReqToken || !owner.retrying?.delete(group) || !sourcesCurrent(owner)) return true;
  if (!current()) {
    hostEl?.querySelector("[data-provider-issues]")?.remove();
    return true;
  }
  if (browserOnline() && result?.transportUrl === group.transportUrl && !isPlayerOpen() && !desktop.nativePlaybackOwned()) {
    owner.groups = owner.groups.map(g => g === group ? result : g);
    if (result.streams.length && owner.backups?.retry) owner.backups = undefined;
  }
  renderProviderUpdate();
  return true;
}

async function showBackups(node: HTMLElement): Promise<boolean> {
  if (!state?.backups || !hostEl?.contains(node)) return true;
  const owner = state, pending = state.backups, token = streamReqToken;
  if (pending.busy || owner.retrying?.size) return true;
  if (!pending.current()) {
    node.textContent = "Add-ons changed. Refresh sources.";
    node.setAttribute("aria-disabled", "true");
    return true;
  }
  pending.busy = true;
  node.setAttribute("aria-disabled", "true");
  node.textContent = "Checking backups…";
  const episode = owner.openEpisode;
  const current = () => state === owner && token === streamReqToken && owner.backups === pending &&
    owner.openEpisode === episode && !!owner.sourcesCurrent?.() && (!owner.episodeChoice || owner.episodeChoice.current()) &&
    pending.current();
  const { signal } = owner.followUps ??= new AbortController();
  const groups = await pending.load(owner.groups, current, signal);
  if (state !== owner || token !== streamReqToken || owner.backups !== pending || !hostEl) return true;
  if (!sourcesCurrent(owner)) return true;
  if (isPlayerOpen() || desktop.nativePlaybackOwned()) {
    pending.busy = false;
    renderProviderUpdate();
    return true;
  }
  if (!current()) {
    owner.backups = undefined;
    owner.groups = [];
    render();
    return true;
  }
  if (!groups.some(group => group.streams.length && !owner.groups.includes(group))) {
    pending.busy = false;
    pending.retry = true;
  } else {
    owner.backups = undefined;
  }
  owner.groups = groups;
  renderProviderUpdate();
  return true;
}

async function refreshStreams(): Promise<boolean> {
  if (!state || state.streamsLoading) return true;
  cancelTorrentCheck(state);
  state.torrentRejected = false;
  state.protectionHeld = false;
  if (state.bingeHeld === "stall" || state.bingeHeld === "empty") liftBingeHold(state);
  const targetId = state.openEpisode?.id ?? state.id;
  await loadStreams(state.type, targetId, undefined, undefined, true);
  return true;
}

function listingBlocked(owner: DetailState, locks: ReturnType<typeof liveLocks>): boolean {
  if (!locks.restricted) return false;
  const videos = owner.meta?.videos;
  const hint = owner.meta?.behaviorHints?.defaultVideoId;
  const permitsEpisode = locks.forSource(owner.episodeSource ?? owner.metaSource);
  return !locks.forSource(owner.metaSource, false)(owner.meta ?? owner) ||
    (Array.isArray(videos) && videos.some(video => owner.liveEpisodes.has(video) || !permitsEpisode(video))) ||
    owner.groups.some(group => {
      const permits = locks.forSource(group.transportUrl);
      return !permits({ id: owner.id, type: owner.type, videoId: owner.openEpisode?.id, defaultVideoId: hint }) ||
        group.streams.some(row => !permits(row));
    });
}

function withholdStation(host: HTMLElement): void {
  if (isPlayerOpen() || desktop.nativePlaybackOwned()) closePlayer();
  closeDetail();
  document.title = "VortX";
  host.innerHTML = '<div class="detail"><div class="detail-loading">Open a listed channel in Live. <a class="chip" href="#/live">Go to Live</a></div></div>';
  host.querySelector<HTMLElement>('a[href="#/live"]')?.focus();
}

// Sign-in may retire the grid before the episode opens, leaving a fresh
// source list but no order for Next. Recheck this catalogue and this viewer's
// local skips only on a new press. Keep an unreadable order unavailable.
function refreshEpisodeOrder(page: DetailState, installed: Addon[]): boolean {
  if (!page.labels) return true;
  if (!page.chartCurrent?.()) {
    const catalogue = page.metaSource?.transportUrl;
    const renewed = captureMetadataScope();
    if (!catalogue || !installed.some(a => a.transportUrl === catalogue) || !renewed?.(catalogue) ||
        page.episodeChoice || !sourcesCurrent(page)) return false;
    page.chartCurrent = () => !!page.sourcesCurrent?.() &&
      (renewed(catalogue) || page.mountedSource?.() === true);
  } else if (page.labels.current()) return true;
  page.labels = seriesLabels(page) ?? page.labels;
  return true;
}

/** Keep an explicit episode when sync preserves its providers in order.
 *  A new owner or changed access must re-open normally. */
export function retainSyncedEpisode(type: string, id: string, installed: Addon[]): boolean {
  const page = state, episode = page?.openEpisode;
  if (!page || !episode || type !== "series" || page.type !== type || page.id !== id ||
      !page.meta?.videos?.includes(episode) || page.liveEpisodes.has(episode) || page.onDemand ||
      installed.length < addons.length) return false;
  const same = (a: Addon, b: Addon) => a.transportUrl === b.transportUrl &&
    JSON.stringify(a.manifest) === JSON.stringify(b.manifest);
  const unchanged = installed.length === addons.length && installed.every((entry, index) => same(entry, addons[index]));
  if (!page.postersCurrent?.() || !page.sourcesCurrent?.()) {
    // A returning viewer can be confirmed between the episode press and the
    // stream reply. Carry only that press into a fresh, current catalogue.
    const press = page.confirmPress, host = hostEl;
    if (!host?.isConnected || !unchanged || isPlayerOpen() || !press || press.token !== streamReqToken || !press.current()) return false;
    page.confirmPress = undefined;
    const { id: video, season, episode: number } = episode;
    const opened = openDetail(host, installed, type, id);
    const token = streamReqToken;
    void opened.then(() => {
      const next = state;
      if (!next || next.type !== type || next.id !== id || next.meta?.id !== id || next.meta.type !== type ||
          next.openEpisode || token !== streamReqToken || host !== hostEl || next.incompleteEpisodes ||
          !next.sourcesCurrent?.() || !press.current() || isPlayerOpen()) return;
      const row = next.meta?.videos?.find(v => v.id === video && v.season === season && v.episode === number);
      if (row && episodeHasAired(row) && !next.liveEpisodes.has(row) && !next.ambiguousEpisodes?.has(row.id)) void showEpisode(row);
    });
    return true;
  }
  if (installed.length > addons.length) {
    // Back may deliver an add-on refresh deferred during the episode. Keep
    // the page only if every original provider is still present and unchanged.
    if (!addons.length || page.streamsLoading || isPlayerOpen() || page.bingeHeld ||
        new Set(installed.map(a => a.transportUrl)).size !== installed.length) return false;
    const urls = new Set(addons.map(a => a.transportUrl));
    const prior = installed.filter(a => urls.has(a.transportUrl));
    if (prior.length !== addons.length || !prior.every((entry, index) => same(entry, addons[index]))) return false;
    const fresh = page.listingCurrent?.();
    if (!fresh && (page.episodePress !== streamReqToken || !refreshEpisodeOrder(page, installed))) return false;
    addons = installed;
    if (!fresh) {
      page.episodePress = undefined;
      void loadStreams(type, episode.id);
    }
    return true;
  }
  // A sign-in refresh can retire the listing while the first episode press is
  // still loading. Reissue that press once under the new grant, never use the
  // old response or repeat a play action. Back and another choice change the token.
  if (unchanged && page.episodePress === streamReqToken && !isPlayerOpen() &&
      !(page.streamsLoading ? page.loading?.current() : page.listingCurrent?.())) {
    page.episodePress = undefined;
    if (!refreshEpisodeOrder(page, installed)) return false;
    const pending = page.confirmPress;
    void loadStreams(type, episode.id);
    // Validation and the first account document may both retire a listing.
    if (pending && page.loading) pending.token = streamReqToken;
    return true;
  }
  if (!page.streamsLoading && !page.listingCurrent?.()) return false;
  if (unchanged) return true;

  // An empty Next listing has no ranked rows to keep. A deferred reorder
  // must leave Retry on the incoming episode and use the new order there.
  if (page.streamsLoading || page.bingeHeld !== "empty" || page.groups.some(g => g.streams.length)) return false;
  const prior = new Map(addons.map(entry => [entry.transportUrl, entry]));
  for (const entry of installed) {
    const old = prior.get(entry.transportUrl);
    if (!old || !same(entry, old)) return false;
    prior.delete(entry.transportUrl);
  }
  addons = installed;
  return true;
}

/** Tear down the Detail surface (called by the router when leaving the route). */
export function closeDetail(): void {
  state?.trailerPreview?.dispose();
  state?.comments?.close();
  state?.cancelIntro?.();
  forgetCastVisit();
  state?.movieBadges?.dispose();
  if (state) cancelTorrentCheck(state);
  cancelLookups(state);
  state?.advisories?.retire();
  state?.metadata.abort();
  seasonDialog?.dispose();
  dismissBadges?.();
  dismissBadges = null;
  retireBadges();
  disarmLinkFocus();
  removePageStatus();
  trailerAbort?.abort();
  trailerAbort = null;
  state = null;
  addons = [];
  hostEl = null;
}

/** A profile or add-on change can leave this overlay mounted while its replacement loads. */
function sourcesCurrent(owner: DetailState): boolean {
  if (state !== owner) return false;
  if (owner.queue && !owner.queue.current() && hostEl) {
    queueUnavailable(hostEl);
    return false;
  }
  if (owner.similarCurrent && !owner.similarCurrent()) {
    owner.similarCurrent = undefined;
    owner.similarAliases = undefined;
    owner.similar = [];
    owner.relatedOverflow = undefined;
    owner.metadata.abort();
    hostEl?.querySelector("#rail-more")?.closest(".rail-section")?.remove();
  }
  if (owner.chartCurrent && !owner.chartCurrent()) {
    owner.chartCurrent = undefined;
    owner.episodeChart = undefined;
    owner.numbering = undefined;
    hostEl?.querySelectorAll(".numbering-review, .numbering-label").forEach(node => node.remove());
    owner.prefix = undefined;
    hostEl?.querySelectorAll(".episode-watch").forEach(node => node.remove());
    hostEl?.querySelector(".episode-chart")?.remove();
    hostEl?.querySelector('[data-action="season-chart"]')?.remove();
  }
  if (owner.sourcesCurrent?.()) return true;
  owner.trailerPreview?.dispose();
  owner.comments?.close();
  if (owner.comments) hostEl?.querySelector('[data-action="trakt-comments"]')?.remove();
  cancelTorrentCheck(owner);
  owner.cancelIntro?.();
  cancelLookups(owner);
  seasonDialog?.dispose();
  dismissBadges?.();
  dismissBadges = null;
  retireBadges();
  owner.movieBadges?.dispose();
  owner.trip?.dispose();
  owner.advisories?.retire();
  owner.sourcesCurrent = undefined;
  owner.episodeNavigation = undefined;
  hostEl?.querySelector(".episodes-section")?.remove();
  removePageStatus();
  if (owner.backups || hostEl?.querySelector('[data-action="toggle-sources"]')) {
    owner.backups = undefined;
    hostEl?.querySelector(".hero-actions")?.remove();
    hostEl?.querySelector("[data-watch-reason]")?.remove();
  }
  owner.renderedSources = undefined;
  hostEl?.querySelector("[data-provider-issues]")?.remove();
  hostEl?.querySelector("[data-live-alternatives]")?.remove();
  owner.sourceSearch = EMPTY_SOURCE_SEARCH;
  hostEl?.querySelector(".stream-panel")?.remove();
  return false;
}

// A completion can be removed while a trailer or the player covers Detail. Redact
// the chart immediately without replacing the covering surface or taking its focus.
function refreshChart(): void {
  if (!state?.episodeChart || !sourcesCurrent(state)) return;
  const root = hostEl?.querySelector<HTMLElement>(".episode-chart");
  if (!root || !state.episodeChart) return;
  const before = focusedControl(root);
  root.innerHTML = state.episodeChart.html(getSettings().spoilerSafe !== false);
  if (before && !isPlayerOpen() && !hostEl?.querySelector(".trailer-overlay")) restoreControlFocus(root, before);
}

// A sync can preserve playback and defer the route redraw. Retire a lost source scope immediately,
// including a chooser mounted outside the page. Re-adding the installation requires a fresh listing.
if (typeof window !== "undefined") {
  const checkSources = () => {
    state?.confirmPlayback?.();
    if (state?.sourcesCurrent) sourcesCurrent(state);
    if (state?.presentation && !state.presentation.current()) redactReading();
  };
  window.addEventListener?.("offline", () => {
    if (state?.retrying?.size) {
      // A backup wave and individual retries are mutually exclusive.
      cancelFollowUps(state);
      renderProviderUpdate();
    }
    retryConnection(true);
  });
  window.addEventListener?.("online", () => retryConnection(false));
  window.addEventListener?.("vortx:progress-removed", refreshChart);
  window.addEventListener?.("vortx:progress-removed", redactAppearances);
  window.addEventListener?.("pagehide", () => {
    hostEl?.querySelector<HTMLButtonElement>("[data-cancel-prefix]")?.click();
    if (state?.privatePlayback) setPrivatePlayback(state, false);
  });
  window.addEventListener?.("vortx:playback-viewer-checked", () => state?.confirmPlayback?.());
  window.addEventListener?.("vortx:addons-changed", checkSources);
  window.addEventListener?.("vortx:profile-changed", checkSources);
  window.addEventListener?.(LIVE_MEMBERSHIP_CHANGED, () => {
    if (state && hostEl && (state.liveChannel || listingBlocked(state, liveLocks()))) withholdStation(hostEl);
  });
  window.addEventListener?.("storage", ({ key }) => {
    if ((key === LIVE_LOCKS_KEY || key === null) && state && hostEl &&
        (state.liveChannel || listingBlocked(state, liveLocks()))) return withholdStation(hostEl);
    state?.advisories?.verify();
    if (state?.presentation && (!key || key === state.presentation.key)) {
      redactReading();
      if (!sourcesCurrent(state)) return;
      state.presentation.refresh();
      if (!isPlayerOpen() && !hostEl?.querySelector(".trailer-overlay")) render();
    }
    if (!key || key.startsWith("vortx.web.cw.removed.") || key.startsWith("vortx.history.") ||
        key.startsWith("vortx.web.settings.") || key.startsWith("vortx.web.episode-choices.")) redactAppearances();
    if (!key || key === "vortx.session.v1" || key.startsWith("vortx.web.") || key.startsWith("vortx.live.lineup.")) {
      checkSources();
      if (state?.liveChannel && !state.liveChannel.alternatives?.().length) hostEl?.querySelector("[data-live-alternatives]")?.remove();
    }
    if (!key || key.startsWith("vortx.history.")) {
      hostEl?.querySelector<HTMLButtonElement>("[data-cancel-prefix]")?.click();
      if (!key || key.endsWith(".marked")) state?.refreshEpisodeMarks?.();
    }
    if (!key || key.startsWith("vortx.web.cw.removed.") || key.startsWith("vortx.history.")) refreshChart();
    if (state?.numbering && (!key || key === state.numbering.key) && !state.numbering.current()) {
      state.numbering = undefined;
      hostEl?.querySelectorAll(".numbering-review, .numbering-label").forEach(node => node.remove());
      state.refreshEpisodeMarks?.();
    }
    if (state?.labels && !state.labels.current()) {
      state.preparing?.request.cancel();
      state.preparing = state.prepared = null;
      if (!state.openEpisode && !hostEl?.querySelector(".trailer-overlay")) render();
    }
  });
}

function removeSourceDescription(node: Element): void {
  const row = node.closest(".stream");
  const remaining = row?.getAttribute("aria-describedby")?.split(" ").filter(id => id !== node.id).join(" ");
  if (remaining) row?.setAttribute("aria-describedby", remaining);
  else row?.removeAttribute("aria-describedby");
  node.remove();
}

// Remove just the personal decoration. A refresh must not replace the focused Play button.
function retireChangedMarks(): void {
  const owner = state;
  if (!owner?.marks || owner.marks.choices() || owner !== state) return;
  hostEl?.querySelectorAll("[data-row-marks]").forEach(removeSourceDescription);
}
onMarkChange(retireChangedMarks);

/** Re-rank the current listing when the desktop server becomes available. Keep the
 *  episode, filters and search selection, without a route change or another lookup. */
export function refreshDesktopSources(): void {
  if (!hostEl || !state?.sourcesCurrent?.() || (state.episodeChoice && !state.episodeChoice.current())) return;
  if (state.streamsLoading) {
    state.loading?.desktopReady();
    return;
  }
  if (!state.listingCurrent?.() || !state.groups.some(group => group.streams.some(isTorrent))) return;
  if (hostEl.querySelector(".trailer-overlay")) {
    state.desktopRefreshAfterTrailer = true;
    return;
  }
  renderProviderUpdate();
}

function toggleSourceRoutes(node: HTMLElement, paging: boolean): boolean {
  if (!state) return true;
  const snapshot = state.renderedSources;
  if (!hostEl?.contains(node) || !snapshot || (node as HTMLButtonElement).disabled) return true;
  if (!alternativesCurrent(state, snapshot)) {
    render();
    return true;
  }
  const panel = document.getElementById(node.getAttribute("aria-controls") ?? "");
  if (!panel || !hostEl.contains(panel) || (paging && (panel.hidden || !panel.contains(node)))) return true;
  const open = paging || panel.hidden === true;
  panel.hidden = !open;
  const overflow = panel.querySelector<HTMLElement>(".route-page");
  if (overflow) {
    const draw = snapshot.routePages[Number(overflow.dataset.index)];
    if (!draw) return true;
    // One window of up to forty distant options, even when several files have mirrors.
    const previous = snapshot.openRoute;
    if (!paging && open && previous && previous.panel !== panel) {
      previous.overflow.innerHTML = "";
      previous.panel.hidden = true;
      previous.panel.querySelectorAll<HTMLButtonElement>("button").forEach(choice => { choice.disabled = true; });
      previous.toggle.setAttribute("aria-expanded", "false");
      previous.toggle.textContent = alternativesLabel(Number(previous.toggle.dataset.count), false);
    }
    if (!paging) snapshot.openRoute = open ? { toggle: node, panel, overflow } : undefined;
    overflow.innerHTML = open ? draw(paging ? Number(node.dataset.page) : 0) : "";
    badgeSizes?.disconnect();
    badgeSizes = fitBadges(hostEl);
  }
  panel.querySelectorAll<HTMLButtonElement>("button").forEach(choice => { choice.disabled = !open; });
  if (paging) {
    overflow?.querySelector<HTMLElement>(".stream")?.focus();
  } else {
    node.setAttribute("aria-expanded", String(open));
    node.textContent = alternativesLabel(Number(node.dataset.count), open);
  }
  return true;
}

/** Handle a click inside the Detail surface. Returns true if it consumed the event. */
export async function handleDetailClick(target: EventTarget | null): Promise<boolean> {
  const hit = actionOf(target);
  if (state?.cancelIntro || (state?.startedFromIntro && hit?.action === "play-best" &&
      (state.torrentCheck || isPlayerOpen() || desktop.nativePlaybackOwned()))) return true;
  if (hit?.action === "live-alternative") {
    // Linked channels remain usable even when this channel's metadata failed.
    if (!state || !hostEl?.contains(hit.node) || !hit.node.closest("[data-live-alternatives]") ||
        document.hidden || isPlayerOpen() || !sourcesCurrent(state)) return true;
    const choice = state.liveChannel?.alternatives?.().find(row => row.key === hit.node.dataset.key);
    if (!choice?.open()) hostEl.querySelector("[data-live-alternatives]")?.remove();
    return true;
  }
  if (!state || !state.meta || !sourcesCurrent(state)) return false;
  // Menu actions bubble through the same body listener, even if the menu
  // has already redrawn and detached the button.
  if (!hit || hit.action.startsWith("player-")) return false;
  // These stores use title IDs without an installation. A retained button
  // must not let a scoped provider row overwrite an unrelated saved title.
  if (state.onDemand && ["toggle-library", "toggle-account-watchlist", "series-alerts", "share", "play-trailer"].includes(hit.action)) return true;
  if (state.comments?.isOpen() && hit.action !== "private-playback") return true;
  // Neither a focus escape nor a repeated press behind the overlay may start a recorded play.
  if (state.privatePlayToken !== undefined && state.privatePlayToken === currentPlayToken() && isPlayerOpen()) return true;
  if (hit.action === "private-playback" && (!hostEl?.contains(hit.node) || isPlayerOpen() || !privateAvailable(state))) return true;
  // A queued Watch from the previous title must never use its replacement's viewing mode.
  if (hit.action === "play-best" && !hostEl?.contains(hit.node)) return true;
  if (hit.action === "queue-add" || hit.action === "queue-next") {
    if (!hostEl?.contains(hit.node) || document.hidden || isPlayerOpen() || desktop.nativePlaybackOwned() ||
        document.pictureInPictureElement || dismissBadges || hostEl.querySelector(".trailer-overlay") ||
        state.privatePlayback || state.fromQueue || hit.node.closest("[hidden]")) return true;
    const choice = state.queueAction;
    if (!choice || choice.hash !== location.hash || (state.openEpisode && choice.video !== state.openEpisode) ||
        !queueListing(state) || (state.episodeChoice && !state.episodeChoice.current())) return true;
    const snapshot = state.queueViewer?.read();
    const row = queueSelection(state, choice.video);
    const next = hit.action === "queue-next";
    if (!snapshot || !row || !snapshot.available(row)) announceOnPage("This title is no longer available for the queue.");
    else if (snapshot.queue.length >= queueLimit) announceOnPage("The queue is full. Remove an item in Library.");
    else if (!snapshot.enqueue([row], next)) announceOnPage("Could not save the queue. Check your profile and device storage.");
    else announceOnPage(next ? "First in the playback queue." : "Added to the playback queue.");
    return true;
  }
  if (hit.action === "trakt-comments") {
    disarmLinkFocus();
    state.comments?.open(hit.node);
    return true;
  }
  if (hit.action === "chart-status") return true;
  if (hit.action.startsWith("detail-")) return presentationAction(state, hit.node);
  if ((hit.action === "source-compatible" || hit.action === "quick-pick" || hit.action === "quick-reset") &&
      !hostEl?.contains(hit.node)) return true;
  if (handleEpisodeOptions(state, hit.action, hit.node)) return true;
  if ((hit.action === "open-episode" || hit.action === "select-season") &&
      hit.node.matches?.(".episode, .btn-primary, .chip") && !hostEl?.contains(hit.node)) return true;
  if (hit.action === "confirm-torrent-file" || hit.action === "choose-movie-file") {
    if (hostEl?.contains(hit.node)) await state.torrentCheck?.confirm?.(hit.node.dataset.file);
    return true;
  }
  cancelTorrentCheck(state);
  if (hit.action === "cancel-torrent-file") {
    renderFocusing({ action: "play-best" });
    return true;
  }
  if (hit.action === "find-episodes") return findEpisodes(hit.node);
  if (hit.action === "film-order") {
    if (hostEl?.contains(hit.node) && hit.node.closest(".film-order") && canShowOrder(state.meta)) {
      state.releaseOrder = hit.node.dataset.order === "release";
      renderFocusing({ action: "film-order", order: state.releaseOrder ? "release" : "story" });
    }
    return true;
  }
  disarmLinkFocus(); // the viewer chose a control, so a link no longer moves focus
  // A rejected play must leave the current player's Next action live.
  if (hit.action === "play-best") return playBest();
  if (hit.action === "play-variant") return playVariant(hit.node);
  if (hit.action === "play-stream") return playStreamRow(hit.node);
  if (hit.action === "source-shortlist") {
    const panel = state.renderedSources?.shortlist;
    if (!panel || !hostEl?.contains(hit.node) || document.hidden || isPlayerOpen() || desktop.nativePlaybackOwned() ||
        dismissBadges || hostEl.querySelector(".trailer-overlay") || state.privatePlayback) return true;
    const result = panel.current() ? panel.press(hit.node) : "redraw";
    if (result === "redraw") {
      const { task = "open", value = "" } = hit.node.dataset;
      renderFocusing({ action: "source-shortlist", task, value }, { action: "source-shortlist", task: "open" });
    } else if (result) return playStreamRow(hit.node, result);
    return true;
  }
  if (hit.action === "source-alternatives" || hit.action === "source-route-page") {
    return toggleSourceRoutes(hit.node, hit.action === "source-route-page");
  }
  ++detailActionToken;
  switch (hit.action) {
    case "private-playback":
      setPrivatePlayback(state, !state.privatePlayback);
      // Only an explicit cancellation should reveal earlier activity again.
      if (!state.privatePlayback) paintObservedStarts(state, observedStarts(state), true);
      if (!state.privatePlayback) paintAdvisories(state);
      announceOnPage(state.privatePlayback ? PRIVATE_NOTE : "Private playback off.");
      return true;
    case "retry-provider":
      return retryProvider(hit.node);
    case "all-backups":
      return showBackups(hit.node);
    case "refresh-sources":
      return refreshStreams();
    case "source-top": {
      if (!hostEl?.contains(hit.node) || !state.renderedSources) return true;
      const control = hostEl.querySelector<HTMLElement>('.selected[data-action="filter"]') ??
        hostEl.querySelector<HTMLElement>('[data-action="source-sort"][aria-pressed="true"]');
      control?.focus({ preventScroll: true });
      hostEl.querySelector<HTMLElement>(".source-search")?.scrollIntoView({ block: "start" });
      return true;
    }
    case "source-more":
    case "source-earlier":
    case "source-fewer": {
      const snapshot = state.renderedSources;
      if (!hostEl?.contains(hit.node) || !snapshot) return true;
      if (!alternativesCurrent(state, snapshot)) {
        render();
        return true;
      }
      const move = snapshot.moves[Number(hit.node.dataset.index)];
      if (!move) return true;
      const row = move();
      const group = snapshot.visible.indexOf(row.group);
      render();
      // A new route for an existing file can be inside a closed alternatives group.
      // Leave that choice closed and focus its disclosure instead of a hidden play button.
      const target = hostEl.querySelector<HTMLButtonElement>(
        `.stream[data-group="${group}"][data-index="${row.index}"]`);
      const panel = target?.disabled ? target.closest('[role="group"]') : null;
      const focus = panel ? hostEl.querySelector<HTMLElement>(`[aria-controls="${panel.id}"]`) : target;
      focus?.focus({ preventScroll: true });
      focus?.scrollIntoView({ block: "nearest" });
      return true;
    }

    case "source-page": {
      const page = Number(hit.node.dataset.page);
      if (Number.isInteger(page) && page >= 0) {
        state.sourcePage = new SourcePage(page);
        render();
      }
      return true;
    }
    case "play-trailer":
      if (state.privatePlayback) return true;
      if (state.episodeChoice?.pending) {
        state.episodeChoice.pending = null;
        render();
      }
      return playTrailer();
    case "close-trailer": {
      const refresh = hostEl?.querySelector(".trailer-overlay[data-provider-refresh]");
      closeTrailer();
      if (state.labels && !state.labels.current()) render();
      else refreshChart();
      if (refresh && (!state.episodeChoice || state.episodeChoice.current())) renderProviderUpdate();
      return true;
    }
    case "toggle-sources":
      state.sourceListMode = state.sourceListMode ? null : state.bingeHeld ? "held" : "viewer";
      state.loading?.showArrivals();
      render();
      return true;
    case "toggle-picker":
      state.pickerOpen = !state.pickerOpen;
      state.pickerTier = null;
      state.loading?.showArrivals();
      render();
      return true;
    case "picker-tier":
      state.pickerTier = hit.node.dataset.tier ?? null;
      renderFocusing({ action: "play-variant" }, { action: "picker-back" });
      return true;
    case "picker-back": {
      const tier = state.pickerTier;
      state.pickerTier = null;
      renderFocusing(...(tier ? [{ action: "picker-tier", tier }] : []));
      return true;
    }
    case "filter":
      state.sourceFilter = hit.node.dataset.base || null;
      state.sourcePage = new SourcePage();
      render();
      return true;
    case "source-separate":
      state.separate = state.separate ? null : { links: state.sourceSort ?? sourceSortOf(getSettings().defaultSourceSort) ?? "addon", others: "seeders" };
      state.sourcePage = new SourcePage();
      render();
      return true;
    case "source-limit":
      state.limitPerAddon = !state.limitPerAddon;
      state.sourcePage = new SourcePage();
      render();
      return true;
    case "usenet-sort": {
      const order = usenetOrders.find(choice => choice.id === hit.node.dataset.sort);
      if (order && state.renderedSources && hostEl?.contains(hit.node) && privateAvailable(state)) {
        state.usenetOrder = order.id;
        state.sourcePage = new SourcePage();
        renderFocusing({ action: "usenet-sort", sort: order.id });
      }
      return true;
    }
    case "source-other-sort":
    case "source-sort": {
      // Only Settings chooses the browser default. A title or episode owns this override.
      const sort = sourceSortOf(hit.node.dataset.sort);
      if (sort) {
        if (state.separate) state.separate[hit.action === "source-sort" ? "links" : "others"] = sort;
        else if (hit.action === "source-sort") state.sourceSort = sort;
        state.sourcePage = new SourcePage();
        render();
      }
      return true;
    }
    case "quick-menu": {
      const menu = quickMenuOf(hit.node.dataset.menu);
      if (menu) {
        state.quickMenu = state.quickMenu === menu ? null : menu;
        // Opening the choices lands the remote on the chosen one; closing them keeps the chip.
        if (state.quickMenu) renderFocusing({ action: "quick-pick", menu, facet: state.quickFilters[menu] ?? "" });
        else render();
      }
      return true;
    }
    case "quick-pick": {
      const menu = quickMenuOf(hit.node.dataset.menu);
      const next = menu ? pickQuickFacet(state.quickFilters, menu, hit.node.dataset.facet) : null;
      if (next && menu) {
        state.quickFilters = next;
        if (!concealStarts(state)) state.filterMemory?.save(next);
        state.quickMenu = null;
        state.sourcePage = new SourcePage();
        renderFocusing({ action: "quick-menu", menu }); // the choices close, so back to their chip
      }
      return true;
    }
    case "clear-source-search":
      state.sourceSearch = EMPTY_SOURCE_SEARCH;
      state.sourcePage = new SourcePage();
      render();
      hostEl?.querySelector<HTMLInputElement>(".source-query")?.focus({ preventScroll: true });
      return true;
    case "source-compatible": {
      if (!state.renderedSources) return true;
      state.compatibleOnly = !state.compatibleOnly;
      state.sourcePage = new SourcePage();
      renderFocusing({ action: "source-compatible" });
      if (!tvFocusOn()) hostEl?.querySelector<HTMLElement>('[data-action="source-compatible"]')?.focus({ preventScroll: true });
      return true;
    }
    case "quick-reset":
      state.compatibleOnly = false;
      state.sourceSearch = EMPTY_SOURCE_SEARCH;
      state.quickFilters = NO_QUICK_FILTERS;
      if (!concealStarts(state)) state.filterMemory?.save(NO_QUICK_FILTERS);
      state.quickMenu = null;
      state.sourcePage = new SourcePage();
      renderFocusing({ action: "quick-menu", menu: "range" }); // Reset goes away with the filters
      return true;
    case "show-filtered":
      state.showFiltered = !state.showFiltered;
      // Show anyway opens the list it reveals. Hiding them again closes it when the filters leave nothing to
      // list, so no empty list stays open beside the note's own Show anyway.
      if (state.showFiltered) state.sourceListMode = state.bingeHeld ? "held" : "viewer";
      else if (streamCount(rankedFiltered(shownReleases())) === 0) state.sourceListMode = null;
      state.sourcePage = new SourcePage();
      render();
      return true;
    case "season-chart":
    case "chart-page":
    case "chart-jump":
      return chartAction(hit.action, hit.node);
    case "select-season":
      return selectSeason(hit.node);
    case "open-episode":
      return openEpisode(hit.node);
    case "close-episode":
      return closeEpisode(true);
    case "series-alerts":
      if (state.alerts && hostEl?.contains(hit.node) && !state.openEpisode && !activeProfile().kids) {
        state.alertError = !state.alerts.toggle();
        renderFocusing({ action: "series-alerts" });
      }
      return true;
    case "toggle-library":
      if (state.meta) {
        toggleLibrary(state.meta);
        render();
      }
      return true;
    case "toggle-account-watchlist":
      if (state.meta) { setAccountWatchlist(state.meta, !inAccountWatchlist(state.meta.id, state.meta.type ?? "")); render(); }
      return true;
    case "share":
      return shareTitle();
    default:
      return false;
  }
}

// ---- Render ------------------------------------------------------------------------------------

// On the TV builds, the controls the next draw should focus when the pressed one goes away (see detailFocus).
let focusWishes: readonly ControlData[] = [];

/** Draw again, and on the TV land the remote on the first of `wishes` that is on screen. */
function renderFocusing(...wishes: ControlData[]): void {
  focusWishes = wishes;
  render();
}

function bindTrailerPreview(owner: DetailState, host: HTMLElement) {
  const previous = owner.trailerPreview;
  const meta = owner.meta;
  const layer = typeof IntersectionObserver !== "undefined" && owner.presentation && owner.trailerUrl &&
    !owner.trailerFinished && !owner.onDemand && !owner.mix && !owner.fromQueue && !owner.link && !owner.liveChannel &&
    !owner.resumeTitleWithheld && !owner.openEpisode && !owner.privatePlayback && !owner.pickerOpen && !owner.sourceListMode &&
    !owner.episodeChart && host.querySelector<HTMLElement>(".detail-bg");
  if (previous && previous.layer === layer && previous.meta === meta) return;
  previous?.dispose();
  owner.trailerPreview = undefined;
  if (!meta || !layer) return;
  const current = () => state === owner && owner.meta === meta && !owner.metadata.signal.aborted &&
    !owner.privatePlayback && !owner.openEpisode && !!owner.sourcesCurrent?.() && !activeProfile().kids &&
    !activeProfile().restricted && !isPlayerOpen() && !dismissBadges && !seasonDialog;
  const dispose = previewFeatured(layer, meta, current, () => { owner.trailerFinished = true; });
  owner.trailerPreview = { layer, meta, dispose };
}

function render(focus?: DetailState["renderedFocus"]): void {
  if (!hostEl || state?.resuming || !state?.meta || !sourcesCurrent(state)) return;
  const trailer = hostEl.querySelector(".trailer-overlay");
  if (trailer) {
    trailer.setAttribute("data-provider-refresh", "");
    return;
  }
  // Every draw replaces the overlay's buttons, so on the TV the remote's place is carried across it.
  const editing = state.renderedSources ? hostEl.querySelector<HTMLInputElement>(".source-query") : null;
  const caret = editing && editing === document.activeElement ? [editing.selectionStart, editing.selectionEnd] : null;
  const keepFocus = !focus && (tvFocusOn() || document.activeElement?.closest?.(".numbering-review") || focusWishes[0]?.action === "usenet-sort" || focusWishes[0]?.action.startsWith("detail-") ||
    document.activeElement?.closest?.(".detail-tools, .detail-synopsis, .credits") || focusWishes[0]?.action === "source-shortlist" || document.activeElement?.closest?.(".content-advisories") || document.activeElement?.closest?.("[data-similar]") || focusWishes[0]?.action === "season-chart" ||
    (state.labels && (focusWishes.some(wish => wish.action === "episode-options") ||
      document.activeElement?.closest?.(".episode-options, .episode-label-row"))) ||
    (state.episodeChart && document.activeElement?.closest(".episode-chart")) ||
    (state.episodeNavigation?.chartPick && document.activeElement?.matches(".episode[aria-current]")) || (state.episodeChoice &&
    document.activeElement === hostEl.querySelector('[data-action="find-episodes"]')));
  const castFocus = !focus && ((state.castRail && document.activeElement?.closest?.("[data-cast-matches]")) ||
    (state.castPage.back && document.activeElement?.closest?.("[data-cast-return]")));
  const before = keepFocus || castFocus ? focusedControl(hostEl) : null;
  // Film posters are links. A late provider redraw must keep the same film
  // focused even when the active title is many pages away.
  const active = !focus && !focusWishes.length ? document.activeElement : null;
  const filmLink = active && hostEl.contains(active) && active.classList.contains("poster") &&
    active.closest(".film-order") ? active.getAttribute("href") : null;
  const wishes = focusWishes;
  focusWishes = [];
  retireBadges();
  state.shortlist?.retire();
  state.renderedSources = undefined;
  state.renderedVariants = undefined;
  state.renderedFocus = focus;
  renderedReleases = releases();
  state.explanations = new WeakMap();
  document.title = `${displayText(state.meta.name) || "Untitled"} · VortX`;
  const tripFocus = active?.closest?.(".trip-planner") ? (active as HTMLElement).dataset.trip : undefined;
  state.trip?.dispose();
  state.refreshEpisodeMarks = undefined;
  state.queueAction = undefined;
  if (isSeries(state.type)) renderSeries(hostEl, state.meta);
  else renderMovie(hostEl, state.meta);
  bindTrailerPreview(state, hostEl);
  bindTrip(hostEl, state);
  if (state?.queueViewer) hostEl.querySelectorAll<HTMLElement>("[data-queue-action]").forEach(node => node.addEventListener("keydown", blockHeldActivation));
  paintAdvisories(state);
  if (state.presentation) bindDetailReaders(hostEl);
  state.paintSimilar?.();
  hostEl.querySelector<HTMLElement>("[data-similar]")?.addEventListener("keydown", blockHeldActivation);
  hostEl.querySelector<HTMLElement>("[data-provider-issues]")?.addEventListener("keydown", blockHeldActivation);
  const surface = hostEl.querySelector<HTMLElement>(".detail");
  if (surface && state.postersCurrent) bindPosterOwner(surface, state.postersCurrent);
  const body = surface?.querySelector<HTMLElement>(".detail-body");
  if (body && state.prefix && !state.episodeChart) {
    const owner = state, host = hostEl, open = owner.openEpisode, inventory = state.prefix;
    bindEpisodeWatch(body, owner.id, inventory, state.meta.videos ?? [], () =>
      state === owner && owner.prefix === inventory && owner.openEpisode === open && !!owner.chartCurrent?.() &&
      !owner.privatePlayback && !isPlayerOpen() && !desktop.nativePlaybackOwned() && !host.querySelector(".trailer-overlay") &&
      !activeProfile().kids && !activeProfile().restricted, id => {
        render();
        const target = Array.from(host.querySelectorAll<HTMLElement>('[data-action="mark-through"]'))
          .find(node => node.dataset.videoId === id);
        (target ?? host.querySelector<HTMLElement>(".episode-query"))?.focus();
        return target?.closest(".episode-watch")?.querySelector<HTMLElement>(".episode-watch-note") ??
          host.querySelector<HTMLElement>(".episode-status") ?? undefined;
      });
  }
  const poster = filmLink ? Array.from(hostEl.querySelectorAll<HTMLElement>(".film-order .poster"))
    .find(link => link.getAttribute("href") === filmLink) : undefined;
  const here = poster ?? hostEl.querySelector<HTMLElement>(".film-order .poster[aria-current]");
  if (here?.parentElement) here.parentElement.scrollLeft = here.offsetLeft - (here.parentElement.firstElementChild as HTMLElement).offsetLeft;
  bindCastBack(hostEl, state);
  const returned = state.castRail?.mount(hostEl);
  if (tripFocus) Array.from(hostEl.querySelectorAll<HTMLElement>("[data-trip]"))
    .find(node => node.dataset.trip === tripFocus)?.focus({preventScroll:true});
  else if (poster) poster.focus({ preventScroll: true });
  else if (!returned && (keepFocus || castFocus)) restoreControlFocus(hostEl, before, wishes);
  if (!dismissBadges) landLinkFocus(hostEl);
  if (state.sourceListMode) {
    bindSourceSearch(hostEl, state, wishes.length ? null : caret);
    if (badgeFrame === undefined) badgeSizes = fitBadges(hostEl);
    if (state.sourceListMode === "viewer") offerBadges(hostEl);
  }
}

function offerBadges(host: HTMLElement): void {
  if (state?.privatePlayback || dismissBadges || typeof HTMLDialogElement === "undefined" || !host.isConnected || document.hidden) return;
  const settings = getSettings(), profile = activeProfile();
  if (!shouldChooseBadges({
    trigger: "sourceListRowsShown",
    rowCount: host.querySelectorAll(".streams .stream").length,
    chooserSeen: settings[SEEN] || !!badgePackEditor(profile)?.pack(),
    kidsProfile: !!profile.kids,
    pinPromptVisible: !!profile.restricted || !!document.querySelector(".pin-prompt"),
    profilePickerVisible: !!document.querySelector(".profile-picker, dialog[open], [aria-modal=true]"),
    playbackActive: isPlayerOpen() || desktop.nativePlaybackOwned() || !!document.pictureInPictureElement || !!host.querySelector(".trailer-overlay"),
  })) return;
  const owner = state;
  dismissBadges = openBadgeChooser(settings, choice => {
    dismissBadges = null;
    const now = activeProfile();
    if (owner !== state || !owner?.sourcesCurrent?.() || now.id !== profile.id || now.nativeBinding !== profile.nativeBinding ||
        now.kids || now.restricted || getSettings()[SEEN]) return;
    updateSettings(chooseBadgeStyle(choice));
    render();
    const opener = host.querySelector<HTMLElement>('[data-action="toggle-sources"], [data-action="show-filtered"]');
    opener?.addEventListener("keydown", blockHeldActivation);
    opener?.focus({ preventScroll: true });
  }, owner?.renderedSources?.preview);
}

/** Count only playable sources. Neither the query nor "Show anyway" changes Watch. */
function titleSources() {
  const effects = { before: 0, after: 0, quality: 0, size: 0, audio: 0 };
  const rejected = state?.showFiltered ? new WeakMap<Stream, string>() : undefined;
  if (state) state.exclusions = rejected;
  const filtered = filteredGroups(effects, rejected);
  const groups = state?.pickerOpen || state?.sourceListMode
    ? rankForList(filtered, shownReleases()) : playableGroups(filtered);
  const local = sourcePreferences();
  const missing = [
    getSettings().hideUnknownResolution && `quality ${effects.quality}`,
    local.hideUnknownSize && `file size ${effects.size}`,
    local.hideUnknownAudio && `audio language ${effects.audio}`,
  ].filter(Boolean);
  let note = "";
  if (effects.before && missing.length) {
    note = `After other filters, ${effects.after} of ${effects.before} pass the stated details filters. Missing details · ${missing.join(", ")}.`;
    if (missing.length > 1) note += " Counts can overlap.";
  }
  if (local.guardAutoQuality && effects.after) {
    const kept = streamCount(automaticGroups(groups));
    note += kept ? ` ${kept} of ${effects.after} pass the automatic quality check. ${MANUAL_QUALITY_NOTE}`
      : ` ${effects.after} checked. ${QUALITY_HELD_NOTE}`;
  }
  return { groups, preview: note ? `<p class="muted small source-help">${note.trim()}</p>` : "" };
}

function linkedChannels(owner: DetailState): string {
  const rows = owner.liveChannel?.alternatives?.();
  if (!rows?.length) return "";
  return `<div class="live-linked" data-live-alternatives role="group" aria-label="Linked channels">
    <p class="muted small">Linked channels · Open sources to switch</p>
    <div class="live-guide-bar">${rows.map(row => `<button type="button" class="chip" data-action="live-alternative"
      data-key="${escapeHtml(row.key)}"><strong>${row.primary ? "Return to primary" : "Backup"} · <bdi>${escapeHtml(row.label)}</bdi></strong>
      <span class="small">${escapeHtml(row.detail)}</span></button>`).join("")}</div>
  </div>`;
}

function paintAdvisories(owner: DetailState) {
  if (!owner.advisories || !hostEl) return;
  const host = hostEl;
  const slot = host.querySelector<HTMLElement>("[data-advisories]");
  const privatePlayer = owner.privatePlayToken === currentPlayToken() && isPlayerOpen();
  if (slot) owner.advisories.paint(slot, owner.openEpisode, !!owner.privatePlayback || privatePlayer,
    () => state !== owner || isPlayerOpen() || !!host.querySelector(".trailer-overlay"));
}

const tripSlot = '<section data-title-trip aria-label="Trip planning"></section>';

function bindTrip(host: HTMLElement, owner: DetailState) {
  const root = host.querySelector<HTMLElement>("[data-title-trip]");
  const meta = owner.meta, episode = owner.openEpisode, labels = owner.labels;
  if (!root || !meta || owner.onDemand || owner.liveChannel || owner.mix || owner.editingLabels || owner.episodeChart ||
      meta.id !== owner.id || meta.type !== owner.type || !["movie", "series"].includes(meta.type)) return;
  const address = globalThis.location?.hash;
  const current = () => owner === state && owner.meta === meta && owner.openEpisode === episode &&
    globalThis.location?.hash === address && !!owner.sourcesCurrent?.() && !concealStarts(owner) &&
    (meta.type === "movie" || (!!owner.chartCurrent?.() && (!labels || labels.current()))) &&
    !activeProfile().kids && !activeProfile().restricted;
  const excluded = (v: Video) => owner.liveEpisodes.has(v) || !!owner.ambiguousEpisodes?.has(v.id) ||
    !!owner.shuffleBlocked?.has(v.id) || !!labels?.applies(v, "hide") || !!labels?.applies(v, "skip");
  if (episode && excluded(episode)) return;
  owner.trip = mountWatchTrip(root, owner.metadata.signal, current, {
    meta, episode, release: !!owner.releaseOrder, excluded, accepts: owner.prefix?.accepts,
    open(video) {
      if (!current() || !meta.videos?.includes(video) || !episodeHasAired(video) || excluded(video) ||
          isPlayerOpen() || desktop.nativePlaybackOwned() || host.querySelector(".trailer-overlay")) return;
      disarmLinkFocus();
      ++detailActionToken;
      void showEpisode(video);
    },
    sizes(quality) {
      if (!current() || owner.streamsLoading || !owner.listingCurrent?.() || !privateAvailable(owner)) return [];
      const groups = playableGroups(filteredGroups());
      const snapshot = shownReleases();
      return tripFileSizes({groups, settings:getSettings(), episode,
        allowed: row => privateSource(row) && snapshot.verdict(row) !== "dead"}, quality);
    },
  });
}

function redactReading() {
  hostEl?.querySelectorAll(".credits, .detail-synopsis, .detail-money, .detail-tools, [data-cast-matches], .episode-overview")
    .forEach(node => node.remove());
}

function redactAppearances() {
  if (!state?.presentation?.readingAppearances) return;
  hostEl?.querySelector(".detail-appearances")?.remove();
  if (!isPlayerOpen() && !desktop.nativePlaybackOwned() && !hostEl?.querySelector(".trailer-overlay")) render();
}

function visibleAppearances(owner: DetailState) {
  if (!owner.meta || !owner.chartCurrent?.() || owner.mix || owner.privatePlayback ||
      (owner.labels && !owner.labels.current())) return [];
  const eligible = (owner.meta.videos ?? []).filter(v => chartable(v, owner.liveEpisodes) &&
    !owner.ambiguousEpisodes?.has(v.id) && episodeHasAired(v) && !owner.labels?.applies(v, "hide"));
  if (getSettings("episode-preview").spoilerSafe === false) return eligible;
  const watched = completedEpisodeIds(owner.id, eligible.map(v => v.id), owner.prefix?.accepts);
  return eligible.filter(v => watched.has(v.id));
}

function presentationAction(owner: DetailState, node: HTMLElement) {
  const view = owner.presentation, host = hostEl;
  const route = parseRoute();
  if (route.name !== "detail" || route.type !== owner.type || route.id !== owner.id ||
      !host?.contains(node) || !view?.current() || document.hidden || isPlayerOpen() || desktop.nativePlaybackOwned() ||
      dismissBadges || seasonDialog || owner.torrentCheck || host.querySelector(".trailer-overlay") ||
      !node.closest(".detail-tools, .detail-synopsis, .credits") || node.dataset.action === "detail-reader") return true;
  disarmLinkFocus();
  const target = view.activate(node, owner.castRail?.showPerson);
  if (node.dataset.action === "detail-cast") return true;
  if (target) {
    // Jump by the actual admitted row, without starting a source search or changing the route.
    owner.episodeChart = undefined;
    owner.episodeNavigation = { order: "episode", query: "", page: 0, returning: target };
    owner.selectedSeason = target.season ?? 0;
    if (owner.openEpisode) return closeEpisode();
    render();
  } else {
    const wish = { ...node.dataset } as ControlData;
    renderFocusing(wish, { action: "detail-move", section: wish.section }, { action: "detail-options" });
  }
  return true;
}

function readingSections(owner: DetailState, meta: MetaItem, sources: string, episodes = "", related = "", concealed = false) {
  if (owner.presentation) return owner.presentation.layout(meta, owner.openEpisode ?? undefined, {
    sources, episodes, related, cast: !owner.openEpisode ? owner.castRail?.html : undefined,
    linked: !owner.openEpisode && !owner.presentation.hideCast ? owner.castRail?.linkedIDs() : undefined,
    visible: () => visibleAppearances(owner),
  }, concealed);
  const open = owner.openEpisode;
  const overview = !concealed && (open ? open.overview || open.description : meta.description);
  return (overview ? `<p class="desc t-body">${escapeHtml(overview)}</p>` : "") + sources +
    (open ? "" : creditsRow(meta) + episodes + (owner.castRail?.html ?? "") + related);
}

// A late rating or provider reply can redraw the controls without detaching
// the current trailer, restarting the idle delay or losing its playback time.
function paintTitle(host: HTMLElement, bg: string, body: string) {
  const preview = state?.trailerPreview;
  const previous = preview && state?.meta === preview.meta && host.contains(preview.layer) &&
    !state.castPage.back && !state.episodeChart && host.querySelector<HTMLElement>(".detail-body");
  if (!previous || !previous.parentNode) {
    host.innerHTML = detailShell(bg, "", body);
    return;
  }
  const next = document.createElement("div");
  next.className = "detail-body";
  next.innerHTML = body;
  previous.parentNode.insertBefore(next, previous);
  previous.remove();
}

function renderMovie(host: HTMLElement, meta: MetaItem): void {
  if (!state) return;
  const guide = canShowOrder(meta) ? filmOrder(meta, state.releaseOrder, completedMovieIds) : null;
  const { groups, preview } = titleSources();
  const art = state.presentation?.artwork;
  const bg = art?.background || httpUrl(meta.background) || httpUrl(meta.poster);
  const logo = art?.logo || httpUrl(meta.logo);
  const extra = `${!state.onDemand && hasTrailer(meta) ? trailerButton() : ""}${libraryButton(meta)}${shareButton()}`;
  paintTitle(host, bg,
    `${titleBlock(meta, logo)}
     ${heroActions(groups, extra)}
     ${streamStatusNote(groups)}${providerIssues()}${preview}
     ${state.advisories ? '<div data-advisories></div>' : ""}
     ${linkedChannels(state)}
     ${readingSections(state, meta, streamPanel(groups) + tripSlot, "", filmOrderRow(guide) + moreLikeThis(guide?.parts))}`,
  );
  host.querySelector<HTMLElement>("[data-live-alternatives]")?.addEventListener("keydown", blockHeldActivation);
  const owner = state;
  if (!owner.onDemand && owner.type === "movie" && meta.type === "movie" && owner.id === meta.id && !owner.liveChannel && !isSchedule(meta)) {
    if (owner.movieBadges) owner.movieBadges.paint();
    else owner.movieBadges = bindMovieWatchBadges(host, { id: meta.id,
      visible: () => !!owner.postersCurrent?.() && !owner.privatePlayback });
  }
}

function seriesLabels(owner: DetailState): SeriesChoices | undefined {
  const videos = owner.meta?.videos;
  if (!owner.chartCurrent?.() || !videos?.length || !owner.ambiguousEpisodes || owner.liveChannel || owner.mix ||
      owner.id !== owner.meta?.id || owner.type !== "series" || isSchedule(owner.meta)) return;
  const editor = episodeChoices(activeProfile());
  if (!editor || editor.invalid) return;
  const labels = editor.series(owner.id, videos, owner.liveEpisodes, owner.ambiguousEpisodes);
  return videos.some(labels.canMark) ? labels : undefined;
}

function handleEpisodeOptions(owner: DetailState, action: string, node: HTMLElement): boolean {
  const edit = episodeToggle(action);
  if (!edit && action !== "episode-options" && action !== "show-all-episodes" && action !== "mark-episode") return false;
  const labels = owner.labels;
  if (!labels || !hostEl?.contains(node) || !node.closest(".episodes-section") || owner.openEpisode ||
      !owner.chartCurrent?.() || owner.episodeChart || isPlayerOpen() || hostEl.querySelector(".trailer-overlay")) return true;
  if (!labels.current()) {
    render();
    announceOnPage("Episode choices changed. Check the list and try again.");
    return true;
  }
  let saved = true;
  if (action === "episode-options") {
    owner.editingLabels = !owner.editingLabels;
    owner.revealAll = false;
  } else if (action === "show-all-episodes" && !owner.editingLabels) {
    owner.revealAll = !owner.revealAll;
  } else if (owner.editingLabels && edit) {
    saved = labels.toggle(edit.kind, edit.flag);
  } else if (owner.editingLabels && action === "mark-episode") {
    const { kind, videoId } = node.dataset;
    const video = owner.meta?.videos?.find(v => v.id === videoId);
    if (!video || (kind !== "filler" && kind !== "recap")) return true;
    saved = labels.mark(video, kind);
  } else return true;
  if (owner.episodeNavigation) {
    delete owner.episodeNavigation.chartPick;
    delete owner.episodeNavigation.shuffle;
  }
  renderFocusing({ ...node.dataset, action } as ControlData, { action: "episode-options" });
  if (!saved) {
    const panel = hostEl?.querySelector(".episode-options");
    if (!panel) announceOnPage(episodeFailure);
    else {
      const notice = document.createElement("p");
      notice.setAttribute("role", "alert");
      notice.textContent = episodeFailure;
      panel.appendChild(notice);
    }
  }
  return true;
}

function openWatchButton(owner: NonNullable<typeof state>, video: Video): string {
  if (!owner.prefix || owner.privatePlayback) return "";
  const manual = new Set<string>();
  completedEpisodeIds(owner.id, [video.id], owner.prefix.accepts, manual);
  return episodeWatchButton(owner.prefix, video, manual.has(video.id));
}

function renderSeries(host: HTMLElement, meta: MetaItem): void {
  if (!state) return;
  const videos = meta.videos ?? [];
  const seasons = seasonsOf(videos);
  if (state.selectedSeason === null || !seasons.includes(state.selectedSeason)) {
    state.selectedSeason = defaultSeason(seasons);
  }
  const open = state.openEpisode;
  const art = state.presentation?.artwork;
  const logo = art?.logo || httpUrl(meta.logo);

  if (open) {
    // Opening source choices is not a request to reveal the next episode.
    const concealed = state.choosingNext === open ||
      (state.homeEpisode === open && getSettings("episode-preview").spoilerSafe !== false);
    const shown = concealed ? { id: open.id, season: open.season, episode: open.episode } : open;
    const bg = httpUrl(shown.thumbnail) || art?.background || httpUrl(meta.background) || httpUrl(meta.poster);
    const { groups, preview } = titleSources();
    host.innerHTML = detailShell(
      bg,
      `<button class="back" data-action="close-episode"${state.onDemand ? " data-on-demand-episode" : ""}>${icon("back")}<span>Episodes</span></button>`,
      `${titleBlock(meta, logo, shown)}
       ${heroActions(groups, state.mix ? '<a class="chip" href="#/library" data-mix-return>Series Mixes</a>' : "")}
       <div data-episode-watch>${state.privatePlayback ? "" : openWatchButton(state, open)}</div>
       ${streamStatusNote(groups)}${providerIssues()}${preview}
       ${state.advisories ? '<div data-advisories></div>' : ""}
       ${readingSections(state, meta, streamPanel(groups) + tripSlot, "", "", concealed)}`,
    );
    const viewer = state;
    if (viewer.prefix) viewer.refreshEpisodeMarks = () => {
      if (state !== viewer || viewer.openEpisode !== open || !sourcesCurrent(viewer) || !viewer.chartCurrent?.()) return;
      const slot = host.querySelector<HTMLElement>("[data-episode-watch]");
      if (!slot) return;
      const focused = slot.contains(document.activeElement);
      slot.innerHTML = openWatchButton(viewer, open);
      if (focused && !isPlayerOpen() && !host.querySelector(".trailer-overlay")) {
        slot.querySelector<HTMLElement>('[data-action="mark-through"]')?.focus();
      }
    };
    return;
  }
  const bg = art?.background || httpUrl(meta.background) || httpUrl(meta.poster);
  const labels = state.labels = seriesLabels(state);
  const filtered = labels && (labels.flags.recap.hide || labels.flags.filler.hide) ?
    videos.filter(v => !labels.applies(v, "hide")) : videos;
  const visible = state.editingLabels || state.revealAll ? videos : filtered;
  const options = labels ? episodeOptions(labels, !!state.editingLabels, !!state.revealAll, videos.length - filtered.length) : "";
  const alerts = state.alerts?.current() ? state.alerts : null;
  const reminder = alerts ? `<button class="chip${alerts.selected ? " selected" : ""}" data-action="series-alerts"
      aria-pressed="${alerts.selected}" aria-label="Episode alerts for this series">Episode alerts · ${alerts.selected ? "On" : "Off"}</button>` : "";
  const reminderNote = state.alertError ? "Could not save this choice. Reopen the series and check browser storage."
    : alerts?.selected && !alerts.scheduled ? "No upcoming airtimes listed. Reopen this series to refresh reminders." : "";
  const extra = `${!state.onDemand && hasTrailer(meta) ? trailerButton() : ""}${libraryButton(meta)}${reminder}${shareButton()}`;
  const owner = state;
  const active = document.activeElement;
  const before = owner.episodeNavigation && active instanceof HTMLElement && host.contains(active) &&
    active.closest(".episode-nav") ? active : null;
  const choice = state.episodeChoice;
  const find = choice && (choice.pending || choice.remaining.length)
    ? `<button class="btn-primary" data-action="find-episodes" aria-disabled="${!!choice.pending}">
         <span>Try another add-on</span></button>` : "";
  paintTitle(host, bg,
    `${titleBlock(meta, logo)}
     ${videos.length ? "" : `<p class="desc t-body" role="status">${choice?.pending ? "Looking for episodes…" : "No episodes listed for this series."}</p>`}
     <div class="hero-actions">${find || seriesPrimaryButton(videos)}${extra}${state.comments?.button() ?? ""}</div>
     ${state.advisories ? '<div data-advisories></div>' : ""}
     ${reminderNote ? `<p class="muted small" role="status">${reminderNote}</p>` : ""}
     ${readingSections(state, meta, videos.length && !owner.episodeChart ? tripSlot : "", videos.length ? `<div class="episodes-section">${owner.episodeChart
       ? '<section class="episode-chart" aria-label="Ratings and progress"></section>'
       : seasonSelector(seasons, !!owner.chartCurrent && videos.some(v =>
           !owner.ambiguousEpisodes?.has(v.id) && chartable(v, owner.liveEpisodes))) +
         options + (owner.numbering ? '<section class="numbering-review episode-options" aria-label="Episode numbering"></section>' : "") +
         '<div class="episode-nav"></div><div class="episodes"></div>'}</div>` : "", moreLikeThis())}`,
  );
  if (owner.episodeChart) {
    const root = host.querySelector<HTMLElement>(".episode-chart")!;
    root.innerHTML = owner.episodeChart.html(getSettings().spoilerSafe !== false);
    guardEpisodeScroll(root);
    root.addEventListener("keydown", blockHeldActivation);
    host.querySelector<HTMLElement>(".detail")?.addEventListener("keydown", event => {
      if (event.key !== "Escape" || event.altKey || event.ctrlKey || event.metaKey || event.isComposing ||
          event.keyCode === 229 || isPlayerOpen() || !host.contains(root)) return;
      event.preventDefault();
      event.stopPropagation();
      if (!event.repeat) {
        const trailer = host.querySelector<HTMLButtonElement>('.trailer-overlay [data-action="close-trailer"]');
        (trailer ?? root.querySelector<HTMLButtonElement>('[data-action="season-chart"]'))?.click();
      }
    });
  } else if (videos.length) mountEpisodes(host, owner, visible, state.selectedSeason, before);
}

function castBack() {
  if (onDemandVisit(globalThis.location?.hash ?? ""))
    return `<a class="back" href="#/live" data-on-demand-return>${icon("back")}<span>Back to sources</span></a>`;
  return state?.castPage.back ? `<button type="button" class="back" data-action="cast-return" data-cast-return>${icon("back")}<span>Back to cast</span></button>` : "";
}

function bindCastBack(host: HTMLElement, owner: DetailState) {
  if (!owner.castPage.back) return;
  const button = host.querySelector<HTMLButtonElement>("[data-cast-return]");
  button?.addEventListener("keydown", blockHeldActivation);
  button?.addEventListener("click", event => {
    event.stopPropagation();
    if (state === owner && button.isConnected && !document.hidden && !isPlayerOpen() && !dismissBadges &&
        !host.querySelector(".trailer-overlay")) owner.castPage.back?.();
  });
}

function canShowOrder(meta: MetaItem): boolean {
  if (!state || state.onDemand || state.type !== "movie" || state.id !== meta.id || meta.type !== state.type || isSchedule(meta)) return false;
  const profile = activeProfile();
  return !profile.kids && !profile.restricted;
}

function filmOrderRow(order: ReturnType<typeof filmOrder>): string {
  const release = !!state?.releaseOrder;
  if (!order) return "";
  const position = order.parts.findIndex(film => film.id === order.active) + 1;
  const watched = order.completed ? " · " + order.completed.size + " watched" : "";
  const cards = order.parts.map(film =>
    posterCard(film, undefined, film.id === order.active, order.completed?.has(film.id))).join("");
  return `<section class="rail-section detail-rail film-order" aria-labelledby="rail-story">
    <div class="rail-head library-head">
      <h2 class="rail-title" id="rail-story">${escapeHtml(displayText(order.name))} · ${position} of ${order.parts.length}${watched}</h2>
      <div class="film-options" role="group" aria-label="Watch order">
        <button class="chip" data-action="film-order" data-order="story" aria-pressed="${!release}">Story order</button>
        <button class="chip" data-action="film-order" data-order="release" aria-pressed="${release}">Release order</button>
      </div>
    </div>
    <div class="rail" role="list">${cards}</div>
  </section>`;
}

/** The "More Like This" rail: keyless genre-similar posters, reusing the board's poster card + rail. */
function moreLikeThis(guide?: MetaItem[]): string {
  if (!state?.meta || !state.similarCurrent?.() || (!state.similar.length && !state.relatedOverflow?.length)) return "";
  const choices = state.similar.concat(state.relatedOverflow ?? []);
  const seen = new Set<string>();
  const titles = (guide ? relatedTitles(state.meta, choices, guide, choices.length) : choices).filter(item => {
    const aliases = state?.similarAliases?.(item.id) ?? [item.id];
    if (aliases.some(id => seen.has(id))) return false;
    aliases.forEach(id => seen.add(id));
    return true;
  });
  if (!titles.length) return "";
  const owner = state;
  // A drawer or another tab may change these choices under the player. Refresh this row
  // alone, leaving the current episode, source list, scroll position and player intact.
  owner.paintSimilar = () => {
    const section = hostEl?.querySelector<HTMLElement>("[data-similar]");
    if (!section || state !== owner) return;
    const list = owner.similarCurrent?.() && owner.recommendations?.read();
    if (!list) { section.remove(); return; }
    const focused = section.contains(document.activeElement) ? document.activeElement : null;
    const key = focused?.getAttribute("data-dismiss-pick");
    const href = focused?.getAttribute("href");
    const undo = list.entries.find(row => row.key === owner.undoPick);
    if (!undo) owner.undoPick = undefined;
    const available = !list.entries.length ? titles : titles.filter(item => !(owner.similarAliases?.(item.id) ?? [item.id])
      .some(id => list.has({ id, type: item.type, name: "" })));
    const size = 18;
    const last = Math.max(0, Math.ceil(available.length / size) - 1);
    const page = owner.relatedPage = Math.min(owner.relatedPage ?? 0, last);
    const cards = available.slice(page * size, (page + 1) * size);
    const pageButton = (step: number, label: string) => `<button type="button" class="chip" data-action="related-page"
      data-step="${step}"${page + step < 0 || page + step > last ? " disabled" : ""}>${label}</button>`;
    const pager = last ? `<div class="related-pager" role="group" aria-label="Related title pages">
      ${pageButton(-1, "Previous")}<span aria-live="polite">Page ${page + 1} of ${last + 1}</span>${pageButton(1, "Next")}</div>` : "";
    section.hidden = !cards.length && !undo;
    section.innerHTML = `
      <div class="rail-head pick-head">
        <h2 class="rail-title" id="rail-more">More Like This</h2>${pager}
        <span role="status">${undo ? "Hidden from recommendations." : ""}</span>
        ${undo ? `<button type="button" class="board-unhide" data-action="undo-pick" data-undo-pick aria-label="Undo hiding ${escapeHtml(displayPick(undo.label))}">Undo</button>` : ""}
      </div>
      <div class="rail" role="list">${cards.map(item => `<div class="card-wrap home-pick">${posterCard(item)}
        <button class="board-unhide" type="button" data-action="hide-pick" data-dismiss-pick="${pickKey(item)}"
          aria-label="Not interested in ${escapeHtml(displayPick(pickLabel(item)))}">Not interested</button></div>`).join("")}</div>`;
    for (const button of section.querySelectorAll<HTMLButtonElement>('[data-action="related-page"]')) {
      button.addEventListener("click", event => {
        event.stopPropagation();
        const step = Number(button.dataset.step);
        const route = parseRoute();
        if (route.name !== "detail" || route.type !== owner.type || route.id !== owner.id ||
            button.disabled || !button.isConnected || state !== owner || !owner.similarCurrent?.() ||
            owner.relatedPage !== page || Math.abs(step) !== 1 || document.hidden || isPlayerOpen() ||
            desktop.nativePlaybackOwned() || dismissBadges || hostEl?.querySelector(".trailer-overlay")) return;
        owner.relatedPage = page + step;
        owner.paintSimilar?.();
      });
    }
    const actions = Array.from(section.querySelectorAll<HTMLButtonElement>("[data-dismiss-pick]"));
    const restore = section.querySelector<HTMLButtonElement>("[data-undo-pick]");
    function change(event: Event, button: HTMLButtonElement, item?: MetaItem) {
      event.stopPropagation();
      if (state !== owner || !button.isConnected || !section?.contains(button) || isPlayerOpen() ||
          !owner.similarCurrent?.() || !list || (!item && !undo)) return;
      owner.undoPick = item && pickKey(item);
      const saved = item ? list.hide(item) : list.undo(undo!.key);
      if (!saved) {
        owner.undoPick = undo?.key;
        owner.paintSimilar?.();
        const status = section.querySelector<HTMLElement>('[role="status"]');
        if (status) status.textContent = pickFailure;
        return;
      }
      section.querySelector<HTMLElement>(item ? "[data-undo-pick]" : `[data-dismiss-pick="${undo!.key}"]`)?.focus();
    }
    actions.forEach((button, index) => button.addEventListener("click", event => change(event, button, cards[index])));
    restore?.addEventListener("click", event => change(event, restore));
    if (focused && !isPlayerOpen()) {
      if (focused.getAttribute("data-action") === "related-page" && restoreControlFocus(section, null,
        [{ action: "related-page", step: focused.getAttribute("data-step")! }, { action: "related-page" }])) return;
      const same = href ? Array.from(section.querySelectorAll<HTMLElement>(".poster")).find(a => a.getAttribute("href") === href)
        : actions.find(button => button.dataset.dismissPick === key);
      (same ?? restore ?? actions[0] ?? hostEl?.querySelector<HTMLElement>(".hero-actions button"))?.focus({ preventScroll: true });
    }
  };
  return '<section class="rail-section detail-rail" data-similar aria-labelledby="rail-more"></section>';
}

/** The immersive detail shell: a tall full-bleed backdrop + dual scrim filling the first screen, with
 *  the content block (`body`) overlaid bottom-left over the backdrop and flowing onto the canvas below
 *  (the scrim fades the backdrop into the canvas so the seam is invisible). Mirrors the Mac app, where
 *  the title / meta / actions / synopsis all sit over one immersive backdrop, not a short banner. */
function detailShell(bg: string, back: string, body: string): string {
  return `
    <div class="detail detail-immersive">
      <div class="detail-bg"${bg ? ` style="background-image:${escapeHtml(cssImageURL(bg))}"` : ""}></div>
      <div class="detail-scrim"></div>
      ${back || castBack()}
      <div class="detail-body">${body}</div>
    </div>`;
}

/** The title block: logo-or-serif-title (with a series eyebrow for an open episode) + the meta row. */
function titleBlock(meta: MetaItem, logo: string, episode?: Video): string {
  const name = escapeHtml(displayText(meta.name) || "Untitled");
  const epTitle = episode ? displayText(episode.title || episode.name) || `Episode ${episode.episode ?? 0}` : "";
  const titleHtml = episode
    ? `<span class="detail-eyebrow t-eyebrow">${name}</span><h1 class="detail-title t-hero">${escapeHtml(epTitle)}</h1>`
    : logo
      ? `<h1 class="detail-logo-heading"><img class="detail-logo" src="${escapeHtml(logo)}" alt="${name}" /></h1>`
      : `<h1 class="detail-title t-hero">${name}</h1>`;
  return `<div class="detail-titleblock${episode ? " episode-caption" : ""}">${titleHtml}${episode ? episodeMetaRow(episode, meta) : metaRow(meta) + ratingsRow()}</div>`;
}

/** Cross-provider ratings line (IMDb / RT / TMDB), shown only once MDBList ratings have loaded. */
function ratingsRow(): string {
  if (!state?.ratings) return "";
  const text = ratingsText(state.ratings);
  return text ? `<div class="ratings-row t-label">${escapeHtml(text)}</div>` : "";
}

/** Single-line meta row (rating star + year/runtime/genres joined), so it never forces the hero wider. */
function metaRow(meta: MetaItem): string {
  const facts: string[] = [];
  if (meta.releaseInfo) facts.push(displayText(meta.releaseInfo));
  if (meta.runtime) facts.push(displayText(formatRuntime(meta.runtime)));
  const g = genres(meta).slice(0, 3);
  if (g.length) facts.push(g.map(displayText).join(" · "));
  const raw = meta as MetaItem & { rating?: unknown; vote_average?: unknown };
  const imdb = rating(imdbRating(meta));
  const score = imdb || rating(raw.rating) || rating(raw.vote_average);
  const star = score ? `<span class="rating">${imdb ? "IMDb " : ""}★ ${score}/10</span>` : "";
  const line = facts.length ? `<span class="meta-facts">${escapeHtml(facts.join("  ·  "))}</span>` : "";
  if (!star && !line) return "";
  return `<div class="meta-row t-label">${star}${line}</div>`;
}

function episodeMetaRow(episode: Video, meta: MetaItem): string {
  const facts: string[] = [`S${episode.season ?? 0} · E${episode.episode ?? 0}`];
  const date = episode.released && episode.released.length >= 10 ? episode.released.slice(0, 10) : "";
  if (date) facts.push(date);
  if (meta.runtime) facts.push(displayText(formatRuntime(meta.runtime)));
  const score = rating(episode.rating);
  const star = score ? `<span class="rating">Episode ★ ${score}/10</span>` : "";
  return `<div class="meta-row t-label">${star}<span class="meta-facts">${escapeHtml(facts.join("  ·  "))}</span></div>`;
}

// ---- Stream section (movie + episode share this) -----------------------------------------------
// The action cluster, the status note, and the sources panel are rendered separately so they slot into
// the immersive hero body in the app's order: title -> actions -> note -> synopsis -> panel.

const PRIVATE_NOTE = "For one film or episode, VortX won’t save progress, history or source choices. " +
  "Providers and servers can still see requests. Direct links only. No torrents, casting, external players, rooms or Next. Back ends private playback.";
const PRIVATE_UNAVAILABLE = "Choose a direct video link in Sources for private playback.";

function privateAvailable(owner: DetailState): boolean {
  const { meta, type, id, openEpisode } = owner;
  const profile = activeProfile();
  return !!meta && meta.id === id && meta.type === type && !profile.kids && !profile.restricted &&
    !owner.liveChannel && !isSchedule(meta) && (type === "movie" && !openEpisode ||
      type === "series" && !!openEpisode && !owner.liveEpisodes.has(openEpisode));
}

function privateSource(row: Stream): boolean {
  const url = httpUrl(row.url);
  return !!url && !row.ytId && !row.externalUrl && !row.behaviorHints?.notWebReady &&
    !("nzbUrl" in row) && !("nzbUrls" in row) && !/\.(?:torrent|nzb)(?:[?#]|$)/i.test(url) &&
    !hasArchive(row) && !declaresProtection(row) && !isSchedule(row as Parameters<typeof isSchedule>[0]);
}

function resumeSource(row: Stream, episode: Video | null, snapshot: ReleaseSnapshot, title?: string): boolean {
  return privateSource(row) && snapshot.verdict(row) !== "dead" && matchesResumeFile(row, episode, title);
}

// Leave the focused button and the exact source listing mounted, including on a TV.
function setPrivatePlayback(owner: DetailState, enabled: boolean, blocked = false): void {
  if (owner !== state || !hostEl) return;
  const slot = owner.prefix && hostEl.querySelector<HTMLElement>("[data-episode-watch]");
  const held = owner.privatePlayback?.position;
  owner.privatePlayback = enabled ? owner.privatePlayback ?? {} : undefined;
  bindTrailerPreview(owner, hostEl);
  if (state?.queueViewer) hostEl.querySelectorAll<HTMLElement>("[data-queue-action]").forEach(node => { node.hidden = enabled; });
  owner.trip?.dispose();
  if (!enabled) bindTrip(hostEl, owner);
  if (enabled) owner.comments?.close();
  const comments = hostEl.querySelector<HTMLElement>('[data-action="trakt-comments"]');
  if (comments) comments.hidden = enabled;
  if (slot && owner.openEpisode) slot.innerHTML = enabled ? "" : openWatchButton(owner, owner.openEpisode);
  if (enabled) {
    owner.shortlist?.retire();
    hostEl.querySelector<HTMLElement>("[data-shortlist]")?.remove();
    hostEl.querySelectorAll?.("[data-shortlist-extra]").forEach(removeSourceDescription);
    paintObservedStarts(owner, undefined, true);
  }
  owner.movieBadges?.paint();
  if (enabled) paintAdvisories(owner);
  if (held !== undefined && !enabled) refreshPrimaryWords();
  if (!enabled) clearPageStatus();
  const button = hostEl.querySelector<HTMLElement>('[data-action="private-playback"]');
  const note = hostEl.querySelector<HTMLElement>("#private-playback-note");
  if (button && note) {
    button.setAttribute("aria-pressed", String(enabled));
    button.classList.toggle("selected", enabled);
    button.textContent = enabled ? "Private playback · On" : "Private playback";
    note.hidden = !enabled;
    note.textContent = (blocked ? PRIVATE_UNAVAILABLE + " " : "") + PRIVATE_NOTE;
  }
  const trailer = hostEl.querySelector<HTMLButtonElement>('[data-action="play-trailer"]');
  if (trailer) trailer.disabled = enabled;
  if (blocked) announceOnPage(PRIVATE_UNAVAILABLE);
}

function queueUnavailable(host: HTMLElement) {
  closeDetail();
  document.title = "VortX";
  host.innerHTML = `<div class="detail"><div class="detail-loading"><p role="status">This queue item is unavailable.
    Check the title, profile and add-ons.</p><a class="chip" href="#/library" data-queue-return>Back to queue</a></div></div>`;
  host.querySelector<HTMLElement>("[data-queue-return]")?.focus();
}

function queueSelection(owner: DetailState, video = owner.openEpisode) {
  const meta = owner.queueMeta, provider = owner.episodeSource ?? owner.metaSource;
  if (!meta || !provider || owner.liveChannel || owner.privatePlayback || owner.id !== meta.id || owner.type !== meta.type ||
      (video && (owner.ambiguousEpisodes?.has(video.id) || owner.liveEpisodes.has(video) || !owner.meta?.videos?.includes(video)))) return;
  return queueTarget(meta, provider, video);
}

// An explicit refusal also applies to indirect sources. A transport such as a torrent
// can still be selected through the normal player and its own checks.
function queuePermission(row: unknown, depth = 0): boolean {
  if (!row || typeof row !== "object" || Array.isArray(row) || depth > 3) return false;
  return Object.entries(row).every(([name, value]) => {
    const key = name.replace(/[\s_.-]/g, "").toLowerCase();
    if (/^(?:behaviou?rhints|permissions|rights|limits|userinfo)$/.test(key)) return queuePermission(value, depth + 1);
    if (/^(?:is|allow|can)?(?:play|playable|playback|available|allowed)(?:allowed|enabled)?$/.test(key)) return value === true;
    if (/^(?:(?:no|disable|disallow)(?:play|playback)|(?:is)?unavailable)$/.test(key)) return value === false;
    return true;
  });
}

function queueSource(row: Stream) {
  return !hasArchive(row) && !declaresProtection(row) && !releaseWithheld(row) && queuePermission(row) &&
    !isSchedule(row as Parameters<typeof isSchedule>[0]);
}

function queueListing(owner: DetailState) {
  if (owner.type === "series" && !owner.openEpisode) return !!owner.chartCurrent?.() && !owner.editingLabels && !owner.episodeChart;
  return !owner.streamsLoading && owner.listingCurrent?.() &&
    (!owner.groups.some(g => g.streams.length) || owner.groups.some(g => g.streams.some(queueSource)));
}

function queueButtons(owner: DetailState, pick?: Video) {
  if (owner.fromQueue) return '<a class="chip" href="#/library" data-queue-return>Back to queue</a>';
  if (!owner.queueViewer || !queueListing(owner)) return "";
  const video = pick ?? owner.openEpisode;
  const target = queueSelection(owner, video);
  if (!target || !owner.queueViewer.read()?.available(target)) return "";
  const route = parseRoute();
  if (route.name !== "detail" || route.id !== owner.id || route.type !== owner.type) return "";
  owner.queueAction = { hash: location.hash, video };
  const code = pick ? " · S" + pick.season + "E" + pick.episode : "";
  return `<button type="button" class="chip" data-queue-action data-action="queue-add">Add to queue${code}</button>
    <button type="button" class="chip" data-queue-action data-action="queue-next">Play next${code}</button>
    <a class="chip" data-queue-action href="#/library">View queue</a>`;
}

/** The action cluster: the one primary CTA (Watch / Resume / loading / no-source) + Quality + Sources +
 *  the extra chips (Save / Share / Trailer), all one wrapping, equal-height row. */
function heroActions(groups: RankedGroup[], extraActions: string): string {
  if (!state) return "";
  extraActions += queueButtons(state) + (state.comments?.button() ?? "");
  if (privateAvailable(state)) {
    const armed = !!state.privatePlayback;
    extraActions += `<button type="button" class="chip${armed ? " selected" : ""}" data-action="private-playback"
      aria-pressed="${armed}" aria-describedby="private-playback-note">Private playback${armed ? " · On" : ""}</button>
      <p class="stream-note" style="flex-basis:100%" id="private-playback-note"${armed ? "" : " hidden"}>${PRIVATE_NOTE}</p>`;
  }
  if (state.backups) {
    const { busy, retry } = state.backups;
    extraActions = `<button class="chip" data-action="all-backups" aria-disabled="${!!busy}">${busy
      ? "Checking backups…" : retry ? "No extra sources · Retry backups" : "Show all · Check backups"}</button>${extraActions}`;
  }
  const shownCount = streamCount(groups);
  const top = state.watchSource = watchPick(groups, shownReleases(), true);
  const resume = !top && !state.streamsLoading ? savedPosition() : 0;
  const position = resume > 0 ? `Resume · ${formatTime(resume)} · ` : "";
  if (!top && shownCount) {
    return `<div class="hero-actions">
      <button class="btn-primary" data-action="toggle-sources">${icon("sources")}<span>${
        state.sourceListMode ? "Hide sources" : `${position}Choose a source · ${shownCount}`
      }</span></button>
      <button class="chip" data-action="toggle-picker" aria-expanded="${state.pickerOpen}">${icon("quality")}<span>Quality</span></button>
      <button class="chip" data-action="refresh-sources" ${state.streamsLoading ? "disabled" : ""}>Refresh sources</button>
      ${extraActions}</div>`;
  }
  if (!top && !state.streamsLoading) {
    return `<div class="hero-actions">
      ${position ? `<button class="btn-primary" data-action="refresh-sources">${icon("play")}<span>${position}Refresh sources</span></button>`
        : `<button class="btn-primary is-disabled" disabled>${icon("play")}<span>No playable sources</span></button>
      <button class="chip" data-action="refresh-sources">Refresh sources</button>`}
      ${extraActions}</div>`;
  }
  if (!top) {
    return `<div class="hero-actions">
      <button class="btn-primary is-disabled" disabled><span class="spinner" aria-hidden="true"></span><span>Finding the best source…</span></button>
      ${extraActions}</div>`;
  }

  const why = explainChoice(state, top);
  const words = primaryWords(top);
  const spoken = words.spoken ? ` aria-label="${escapeHtml(words.spoken)}"` : "";
  return `<div class="hero-actions">
    <button class="btn-primary" data-action="play-best"${state.streamsLoading ? " data-finding" : ""}${spoken}>${icon("play")}<span>${escapeHtml(words.text)}</span></button>
    <button class="chip" data-action="toggle-picker" aria-expanded="${state.pickerOpen}">${icon("quality")}<span>Quality</span></button>
    <button class="chip${state.sourceListMode ? " selected" : ""}" data-action="toggle-sources">${icon("sources")}<span>${
      state.sourceListMode ? "Hide sources" : `Sources · ${shownCount}`
    }</span></button>
    <button class="chip" data-action="refresh-sources" ${state.streamsLoading ? "disabled" : ""}>Refresh sources</button>
    ${extraActions}</div>
    ${why ? `<p class="source-guidance" data-watch-reason>${escapeHtml(why)}</p>` : ""}`;
}

function savedPosition(): number {
  const id = state?.openEpisode?.id ?? state?.meta?.id;
  return state?.privatePlayback?.position ?? (!state?.onDemand && id ? cwPosition(id) : 0);
}

/** Play's words for the source `top`: a link's time ("Play from 1:30", with a fuller spoken form), else the saved
 *  place ("Resume · 12:34", playback seeks there), else the source's quality. */
function primaryWords(top: Stream): { text: string; spoken: string | null } {
  const shownId = state?.openEpisode?.id ?? state?.meta?.id;
  const linked = linkStartFor(shownId);
  if (linked !== null) return playFromWords(linked);
  const resumePos = savedPosition();
  return { text: resumePos > 0 ? `Resume · ${formatTime(resumePos)}` : `Watch · ${watchLabel(top)}`, spoken: null };
}

/** Put Play's words right in place after its offer changed, without drawing the page again (which would move
 *  focus off the pressed button in the browser). */
function refreshPrimaryWords(): void {
  const button = hostEl?.querySelector<HTMLElement>('[data-action="play-best"]');
  const label = button?.querySelector<HTMLElement>("span");
  if (!button || !label) return;
  const top = watchPick(playableGroups(filteredGroups()), shownReleases(), true);
  if (!top) return;
  const words = primaryWords(top);
  label.textContent = words.text;
  if (words.spoken) button.setAttribute("aria-label", words.spoken);
  else button.removeAttribute("aria-label");
}

function providerLabel(raw: string): string {
  return isolateDisplayText(providerName(raw)) || "Add-on";
}

function providerIssues(inList = false): string {
  if (!state || !!state.sourceListMode !== inList || state.streamsLoading || state.torrentCheck || !state.listingCurrent?.() ||
      !state.groups.some(group => group.issue || group.streams.some(hasArchive))) return "";
  const { groups, retrying, backups } = state;
  // A deferred backup can insert before a focused provider. Use its stable installation
  // slot, never its sorted position or configured address, as the button identity.
  const slots = new Map<string, number>(), names = new Map<string, number>();
  addons.forEach(({ transportUrl, manifest }, index) => {
    if (slots.has(transportUrl)) return;
    slots.set(transportUrl, index);
    const name = providerLabel(manifest.name);
    names.set(name, (names.get(name) ?? 0) + 1);
  });
  // Keep archive refusals out of ranked rows, keyboard actions and automatic choices.
  const archives: string[] = [];
  let count = 0;
  for (const group of groups) {
    const slot = slots.get(group.transportUrl);
    const name = providerLabel(group.addonName);
    const label = name + (slot !== undefined && (names.get(name) ?? 0) > 1 ? " #" + (slot + 1) : "");
    group.streams.forEach((stream, ordinal) => {
      if (!hasArchive(stream)) return;
      if (++count > 20) return;
      const notice = archiveNotice(stream, ordinal)!;
      archives.push(`<li>${escapeHtml(label)} · ${notice.ordinal + 1} · ${notice.name} · ${notice.description}</li>`);
    });
  }
  const total = count > archives.length ? `first ${archives.length} of ${count}` : count;
  const unavailable = archives.length
    ? `<details class="stream-note"><summary>Unavailable archives (${total})</summary><ul>${archives.join("")}</ul></details>` : "";
  const issues = groups.map(group => {
    if (!group.issue) return "";
    const index = slots.get(group.transportUrl);
    if (index === undefined) return "";
    const name = providerLabel(group.addonName);
    const label = escapeHtml(name) + ((names.get(name) ?? 0) > 1 ? ` #${index + 1}` : "");
    const busy = retrying?.has(group);
    const text = busy ? `Checking ${label}…` : `${label} · ${escapeHtml(group.issue)} · Retry`;
    return `<button type="button" class="chip" data-action="retry-provider" data-provider="${index}"
      aria-disabled="${!!busy || !!backups?.busy}">${text}</button>`;
  }).join("");
  const limited = groups.some(group => group.issue === "HTTP 429")
    ? '<span class="source-guidance">Rate limit reached. Wait for the provider’s quota to reset before retrying.</span>' : "";
  return unavailable + (issues ? `<div class="hero-actions" data-provider-issues role="group" aria-label="Source checks">
    ${issues}${limited}<span class="source-guidance" data-provider-connection role="status">${browserOnline() ? "" : "Offline. Reconnect, then choose Retry."}</span></div>` : "");
}

/** A slim status line under the actions: the "no playable web source" explainer, or "still finding more". */
function streamStatusNote(groups: RankedGroup[]): string {
  if (!state) return "";
  if (state.torrentCheck) {
    const { path: file, movies } = state.torrentCheck;
    return `<div class="stream-note" data-torrent-check>
      ${movies ? `<p>Choose the movie file to play</p>${movies.map(movie =>
        `<button type="button" class="chip" data-action="choose-movie-file" data-file="${movie.index}">
          File ${movie.index + 1} · <bdi dir="auto">${escapeHtml(movie.path)}</bdi>${movie.quality ? ` · ${escapeHtml(movie.quality)}` : ""} · ${Math.ceil(movie.length / 1048576)} MiB</button>`).join("")}`
      : file ? `<p>Check the file before playing this episode</p>
      <bdi dir="auto">${escapeHtml(file)}</bdi>
      <button type="button" class="btn-primary" data-action="confirm-torrent-file">Play this file</button>`
      : `<span role="status">Checking the ${state.openEpisode ? "episode" : "movie"} file…</span>`}
      <button type="button" class="btn-secondary" data-action="cancel-torrent-file">Cancel</button>
    </div>`;
  }
  if (state.protectionHeld) return `<p class="stream-note" role="status">${PROTECTED_SOURCE_NOTE}</p>`;
  if (state.torrentRejected) return `<p class="stream-note">${TORRENT_FILE_NOTE}</p>`;
  if (state.bingeHeld && !state.streamsLoading && !qualityHeld(groups)) {
    return `<p class="stream-note playback-failure">${heldNote(state)}</p>`;
  }
  if (!groups.length && !state.streamsLoading) {
    if (state.groups.length && state.groups.every(group => group.issue || group.streams.every(hasArchive))) return "";
    const hidden = countPlayableStreams(state.groups);
    if (hidden > 0) return allHiddenNote(hidden, state.showFiltered);
    const onlyTorrents = hasOnlyUnplayable(filteredGroups());
    const explain = onlyTorrents
      ? `The only sources found are torrents, which the web app can't play on its own (no streaming
         server). Use a debrid service (RealDebrid, AllDebrid, Premiumize, TorBox) with a stream add-on
         for instant direct links, or open this title in the VortX app.`
      : `None of your add-ons returned a playable source. Add a stream add-on that serves direct or
         debrid links. The web app plays HTTP(S) and HLS sources.`;
    return `<p class="stream-note">${explain} <a class="inline-link" href="#/addons" data-action="nav-addons">Manage add-ons</a></p>`;
  }
  if (groups.length && state.streamsLoading) return `<p class="muted small" data-source-loading>Still finding more sources…</p>`;
  return "";
}

const MANUAL_QUALITY_NOTE = "You can still choose SD and cinema copies in Sources or Quality.";
const QUALITY_HELD_NOTE = `No source passes the automatic quality check. ${MANUAL_QUALITY_NOTE}`;

function qualityHeld(groups: RankedGroup[]): boolean {
  return streamCount(groups) > 0 && streamCount(automaticGroups(groups)) === 0;
}

const PROTECTED_SOURCE_NOTE = "This protected source is unavailable here. Choose another source.";
const TORRENT_FILE_NOTE = "This torrent does not identify a playable file. Try again or choose another source.";

function heldNote(owner: DetailState): string {
  if (owner.liveChannel?.alternatives?.().length) return "Choose a linked channel or try another source below.";
  if (owner.bingeHeld === "empty") {
    const episode = owner.openEpisode;
    const target = episode && owner.choosingNext !== episode ? "S" + episode.season + "E" + episode.episode : "the next episode";
    return "No playable source for " + target + ". Refresh sources to try again.";
  }
  return owner.bingeHeld === "stall"
    ? "This source stopped loading. Pick another below or refresh sources."
    : BINGE_HELD_NOTE;
}

/** Why the next episode is waiting on the viewer (see playNextPick). */
const BINGE_HELD_NOTE =
  "A matching source could not be verified, so playback did not start on its own. Pick a source below.";

/** The elevated panel holding the quality picker + the all-sources list, shown only when toggled open. */
function streamPanel(groups: RankedGroup[]): string {
  if (!state || !(state.pickerOpen || state.sourceListMode)) return "";
  return `<div class="surface-card stream-panel">${qualityPicker(groups)}${
    state.sourceListMode ? sourceList(groups) : ""
  }</div>`;
}

function qualityPicker(groups: RankedGroup[]): string {
  if (!state?.pickerOpen) return "";
  if (state.pickerTier) {
    const settings = getSettings();
    const variants = variantOptions(groups, state.pickerTier, shownReleases(), settings.preferKeywords, state.renderedFocus?.variant);
    state.renderedVariants = variants.map(option => option.stream);
    const back = `<button class="chip" data-action="picker-back">${icon("back")}<span>${escapeHtml(state.pickerTier)}</span></button>`;
    const opts = variants
      .map((v, i) => {
        const reason = explainChoice(state!, v.stream, settings);
        return `<button class="quality-variant" data-action="play-variant" data-tier="${escapeHtml(
          state!.pickerTier as string,
        )}" data-index="${i}">${escapeHtml(v.label)}${reason
          ? `<span class="source-guidance">${escapeHtml(reason)}</span>` : ""}</button>`;
      })
      .join("");
    return `<div class="quality-panel">${back}<div class="quality-variants">${opts}</div></div>`;
  }
  const chips = tiers(groups)
    .map((t) => `<button class="chip" data-action="picker-tier" data-tier="${escapeHtml(t)}">${escapeHtml(t)}</button>`)
    .join("");
  return `<div class="quality-panel"><span class="quality-eyebrow">Pick a quality</span><div class="quality-tiers">${chips}</div></div>`;
}

// Only the saved rules that affect list admission and order. The query itself is session-only.
function sourceRules(s: ReturnType<typeof getSettings>): string {
  return JSON.stringify([s.directLinksOnly, s.instantOnly, s.hideDeadTorrents, s.hdrOnly, s.hideAV1,
    s.safetyFilter, s.maxQuality, s.maxFileSizeGB, s.minResolution, s.hideUnknownResolution,
    s.preferredAudioOnly, s.audioLang, s.keywordsAreRegex, s.hideWords, s.requireWords,
    s.useAddonOrder, s.sourceOrder, s.preferKeywords, sourcePreferences()]);
}

/** The all-sources list: add-on chips, the order and list filters, the hidden count, then one page of rows in
 *  the chosen order, across add-ons. */
function sourceList(filtered: RankedGroup[]): string {
  if (!state) return "";
  const listed = state.showFiltered ? rankForList(state.groups, shownReleases()) : filtered;
  const savedCount = streamCount(filtered);
  const total = state.showFiltered ? streamCount(listed) : countPlayableStreams(state.groups);
  const settings = getSettings();
  const snapshot: SourceListSnapshot = {
    routePages: [],
    releaseRows: new Map(),
    moves: [],
    rules: sourceRules(settings),
    listed,
    visible: [],
    kept: state.showFiltered ? new Set(filtered.flatMap((g) => g.streams)) : null,
    hidden: total - savedCount,
  };
  state.renderedSources = snapshot;
  const rule = settings.keywordsAreRegex
    ? "Each field uses one pattern. Invalid patterns are ignored."
    : "Any required term can match.";
  const saved = settings.hideWords.trim() || settings.requireWords.trim()
    ? `<p class="muted small source-help">${savedCount} of ${total} ${total === 1 ? "source passes" : "sources pass"} your saved filters.${settings.showSourceExplanations ? ` ${rule} Hide takes priority.` : ""}</p>` : "";
  const searchHelp = settings.showSourceExplanations
    ? `<p id="source-search-help" class="muted small source-help">Every word must match the add-on, release or format. Watch and Quality stay the same. <span class="source-explanation">${escapeHtml(sourceSearchExplanation(state.sourceSearch))}</span></p>` : "";
  const results = sourceResults(snapshot, state.renderedFocus?.source);
  return `${providerIssues(true)}${saved}<div class="source-search">
      <input type="text" class="search-input source-query" placeholder="Search sources" aria-label="Search sources"
        ${searchHelp ? 'aria-describedby="source-search-help"' : ""} maxlength="${SOURCE_SEARCH_QUERY_LIMIT}" autocomplete="off" spellcheck="false" autocapitalize="none">
      <button class="chip" data-action="clear-source-search" ${state.sourceSearch.text ? "" : "hidden"}>Clear search</button>
      <span class="source-count small" ${state.sourceListMode === "held" ? "" : 'role="status"'}>${results.count}</span>
    </div>
    ${searchHelp}
    <div class="source-results">${results.html}</div>`;
}

/** Only repaint the projection while typing. Keep the native editing node, keyboard, caret and composition. */
function bindSourceSearch(host: HTMLElement, owner: DetailState, caret: (number | null)[] | null): void {
  const field = host.querySelector<HTMLInputElement>(".source-query");
  const results = host.querySelector<HTMLElement>(".source-results");
  const count = host.querySelector<HTMLElement>(".source-count");
  const explanation = host.querySelector<HTMLElement>(".source-explanation");
  const clear = host.querySelector<HTMLButtonElement>('[data-action="clear-source-search"]');
  const snapshot = owner.renderedSources;
  if (!field || !results || !count || !clear || !snapshot) return;
  // Paging, Back to top and Next can move focus under a held key. Search replaces only this container's children.
  results.addEventListener("keydown", blockHeldActivation);
  field.value = owner.sourceSearch.text;
  if (caret && !isPlayerOpen() && !dismissBadges) {
    field.focus({ preventScroll: true });
    if (caret[0] != null && caret[1] != null) field.setSelectionRange(caret[0], caret[1]);
  }
  const update = () => {
    if (owner.renderedSources !== snapshot || !host.contains(field) || !sourcesCurrent(owner)) return;
    owner.sourceSearch = sourceSearchQuery(field.value);
    owner.sourcePage = new SourcePage();
    if (sourceRules(getSettings()) !== snapshot.rules) return render();
    retireBadges();
    const next = sourceResults(snapshot);
    results.innerHTML = next.html;
    // A held episode announces its reason alone until the viewer starts filtering.
    count.setAttribute("role", "status");
    count.textContent = next.count;
    if (explanation) explanation.textContent = sourceSearchExplanation(owner.sourceSearch);
    clear.hidden = !field.value;
    if (badgeFrame === undefined) badgeSizes = fitBadges(host);
  };
  field.addEventListener("input", update);
  field.addEventListener("keydown", (event) => {
    if (event.key !== "Escape" || (!field.value && !event.isComposing)) return;
    event.stopPropagation();
    if (event.isComposing) return;
    event.preventDefault();
    field.value = "";
    update();
  });
}

function alternativesCurrent(owner: DetailState, snapshot: SourceListSnapshot): boolean {
  return sourceRules(getSettings()) === snapshot.rules && !!owner.listingCurrent?.();
}

function alternativesLabel(count: number, open: boolean): string {
  return `${open ? "Hide" : "Show"} ${count} ${count === 1 ? "alternative" : "alternatives"} for this file`;
}

type Palette = ReturnType<typeof badgePainter>;
type Decorate = (button: HTMLButtonElement, palette: Palette) => void;
type RowBadges = { pack?: BadgePack | null; now?: Palette; later?: (key: string, decorate: Decorate) => void };

// Land a complete, playable page first. One frame lets the browser paint the buttons and
// accept input. The next adds artwork to those same buttons, never recreating the controls.
function rowBadges(owner: DetailState, snapshot: SourceListSnapshot, settings: ReturnType<typeof getSettings>): RowBadges | null {
  const editor = badgePackEditor(activeProfile()), pack = editor?.pack();
  const style = pack?.style ?? settings[STYLE];
  if (style !== "plain" && style !== "tinted") return pack ? { pack } : null;
  if (typeof window === "undefined" || !window.requestAnimationFrame) return { pack, now: badgePainter(packSettings(settings, pack)) };
  const host = hostEl, visible = snapshot.visible;
  const pending = new Map<string, Decorate>();
  let palette: Palette | undefined;
  function current() {
    return host === hostEl && host?.isConnected && owner.renderedSources === snapshot &&
      snapshot.visible === visible && sourcesCurrent(owner);
  }
  function decorate() {
    if (!current() || !host) return;
    badgeFrame = undefined;
    try {
      decorateBatch(host);
    } finally {
      // Another tab's mark change may precede its storage event. Check once per batch,
      // including a partial pass or failed palette, before the browser can paint.
      if (host.querySelector("[data-row-marks]") && current()) retireChangedMarks();
    }
  }
  function decorateBatch(host: HTMLElement) {
    const latest = getSettings();
    if ((pack && !editor?.current()) || latest[STYLE] !== settings[STYLE] ||
        sourceRules(latest) !== snapshot.rules || !owner.listingCurrent?.()) {
      pending.clear();
      return;
    }
    // Yield between small batches on slower devices. Leave the readable row intact if the
    // optional palette is unavailable and never issue a second request for the listing.
    const until = performance.now() + 5;
    try {
      palette ??= badgePainter(packSettings(latest, pack));
    } catch {
      pending.clear();
      return;
    }
    // An ownership or settings read can itself cause a redraw with identical row indices.
    if (!current()) return;
    for (const button of host.querySelectorAll<HTMLButtonElement>(".source-results .stream")) {
      const key = button.dataset.group + "-" + button.dataset.index;
      const job = pending.get(key);
      if (!job) continue;
      pending.delete(key);
      job(button, palette);
      if (pending.size && performance.now() >= until) {
        badgeFrame = window.requestAnimationFrame(decorate);
        return;
      }
    }
    pending.clear();
    badgeSizes?.disconnect();
    badgeSizes = fitBadges(host);
  }
  return { pack, later(key, job) {
    pending.set(key, job);
    if (badgeFrame !== undefined) return;
    badgeFrame = window.requestAnimationFrame(() => {
      if (current()) badgeFrame = window.requestAnimationFrame(decorate);
    });
  } };
}

/** The title and player show the same manual order. Only rearrange admitted rows,
 *  preserving each installation and index for the existing click-time validation. */
function manualSourceRows(owner: DetailState, all: SourceRow[], sort: SourceSort,
  snapshot: ReleaseSnapshot): [SourceRow[], SourceRow[]] {
  const split = owner.separate;
  const links: SourceRow[] = [], others: SourceRow[] = [];
  if (split) for (const row of all) (linkAvailability(row.stream) ? links : others).push(row);
  const primary = split?.links ?? sort;
  const uses = (mode: SourceSort) => primary === mode || split?.others === mode;
  const supplied = uses("addon") ? playableGroups(owner.groups, snapshot) : undefined;
  const settings = getSettings();
  // The quality picker and click-time indexes keep their original order. Only a
  // manual Best view needs the scores skipped by the add-on ranking preference.
  const ranked = uses("best") && settings.useAddonOrder
    ? rankedGroups(owner.groups, false, settings.sourceOrder, snapshot, settings.preferKeywords) : undefined;
  const project = (rows: SourceRow[], mode: SourceSort) => {
    const ordered = sortedSourceRows(rows, mode, mode === "best" ? ranked : supplied);
    if (owner.usenetOrder === "original" || !privateAvailable(owner)) return ordered;
    return orderUsenetRows(ordered, owner.usenetOrder, concealStarts(owner) ? EMPTY_RELEASES : snapshot, declaresProtection);
  };
  return [project(split ? links : all, primary), split ? project(others, split.others) : []];
}

function sourceResults(snapshot: SourceListSnapshot, focused?: Stream): { count: string; html: string } {
  if (!state) return { count: "", html: "" };
  const settings = getSettings();
  const listed = byFormat(searchSourceGroups(snapshot.listed, state.sourceSearch), state.compatibleOnly);
  const index = new SourceQuickFilterIndex(listed);
  const shown = index.matchingGroups(state.quickFilters);
  // An add-on the list filters leave empty drops out of the chips, unless it is the one chosen.
  const chips = shown.filter((g) => g.streams.length > 0 || g.base === state!.sourceFilter);
  const filterBar =
    listed.length > 1
      ? `<div class="source-filter">
          <button class="chip${state.sourceFilter === null ? " selected" : ""}" data-action="filter" data-base="">All (${streamCount(shown)})</button>
          ${chips
            .map(
              (g) =>
                `<button class="chip${state!.sourceFilter === g.base ? " selected" : ""}" data-action="filter" data-base="${escapeHtml(
                  g.base,
                )}">${escapeHtml(providerLabel(g.addon))} (${g.streams.length})</button>`,
            )
            .join("")}
        </div>`
      : "";
  const sort = state.sourceSort ?? sourceSortOf(settings.defaultSourceSort) ?? "addon";
  // The range and codec choices count what the list would show, so with one add-on chosen they count only its
  // sources; the add-on chips above keep counting every add-on.
  const scoped = state.sourceFilter === null ? index : new SourceQuickFilterIndex(listed.filter((g) => g.base === state!.sourceFilter));
  const hidden = hiddenSourcesLine(snapshot.hidden, state.showFiltered);
  const visible = shown.filter((g) => state!.sourceFilter === null || g.base === state!.sourceFilter);
  snapshot.visible = visible;
  // Keep the original group/index pairs for playback. Searching, selecting an add-on or
  // revealing hidden sources always opens every matching row.
  const all = sourceRows(visible);
  const canLimit = !state.sourceSearch.terms.length && state.sourceFilter === null && !state.showFiltered;
  const split = state.separate;
  const [first, second] = manualSourceRows(state, all, sort, shownReleases());
  const limited = canLimit && state.limitPerAddon;
  const top = canLimit ? firstPerAddon(first, 3) : first;
  const rest = canLimit ? firstPerAddon(second, 3) : second;
  const summary = limited ? top.concat(rest) : first.concat(second);
  const { page, expanded } = state.sourcePage.project(summary, visible, state.groups, [first, second], focused);
  // Top three can straddle a page boundary. Count each extra match only once.
  const preview = limited && expanded.added ? new Set(summary) : null;
  const revealed = preview ? expanded.rows.filter(row => !preview.has(row)).length : 0;
  const extra = all.length - top.length - rest.length - revealed;
  const tools = sourceTools({ sort: split?.links ?? sort, otherSort: split?.others, extra, limited,
    usenet: hasUsenetLinks(all) && privateAvailable(state) ? state.usenetOrder : undefined,
    filters: state.quickFilters, menu: state.quickMenu, index: scoped, compatibleOnly: state.compatibleOnly,
    showExplanations: settings.showSourceExplanations });
  // While hidden sources are shown, each one says so; the rest of the list is what the filters keep.
  const kept = snapshot.kept;
  const paint = rowBadges(state, snapshot, settings);
  const marks = state.marks?.choices() ?? null;
  const owner = state;
  const language = rowViewerLanguage(settings.audioLang ?? "");
  const log = observedStarts(owner);
  const guard = sourcePreferences().guardAutoQuality;
  const meta = owner.meta, episode = owner.openEpisode, groups = owner.groups;
  snapshot.shortlist = undefined;
  if (meta && privateAvailable(owner) && !concealStarts(owner) && !owner.bingeHeld && owner.sourceListMode === "viewer" &&
      (!episode || (episodeHasAired(episode) && !owner.ambiguousEpisodes?.has(episode.id))) && owner.listingCurrent?.()) {
    if (!owner.shortlist?.current()) owner.shortlist = sourceShortlist(activeProfile(), owner.measured ??= sourceMeasurements());
    const key = videoKey(owner);
    snapshot.shortlist = owner.shortlist?.project({
      groups: visible, watch: owner.watchSource, settings, episode, pack: paint?.pack, seconds: movieSeconds(meta),
      loading: owner.streamsLoading, host: () => hostEl,
      presentation: row => presentation(owner, row, language).row,
      allowed: row => (!kept || kept.has(row)) && privateSource(row) && shownReleases().verdict(row) !== "dead",
      current: () => state === owner && owner.renderedSources === snapshot && snapshot.visible === visible &&
        owner.groups === groups && owner.meta === meta && owner.openEpisode === episode && videoKey(owner) === key &&
        !concealStarts(owner) && privateAvailable(owner) && !!owner.sourcesCurrent?.() && alternativesCurrent(owner, snapshot) &&
        settings.preferredQuality === getSettings().preferredQuality,
    });
  }
  snapshot.preview = undefined;
  const draw = ({ group, stream, index: at }: SourceRow, choices: string[] | null, starts: typeof log, alternative = 0) => {
    const filtered = kept !== null && !kept.has(stream);
    const facts = presentation(owner, stream, language);
    if (!filtered) snapshot.preview ??= facts.row;
    return streamRow(owner, snapshot, group, stream, facts.row, at, visible.indexOf(group), filtered,
      snapshot.shortlist?.compact ?? settings.compactLabels, paint,
      choices ? personalBadges(choices, facts.row) : "", alternative,
      explainChoice(owner, stream, settings, guard), observedLabel(starts, owner, group.base, stream));
  };
  const oneVideo = owner.meta && !isSchedule(owner.meta) && (torrentMovie(owner) ||
    (owner.type === "series" && episode && !owner.liveEpisodes.has(episode)));
  let currentListing: boolean | undefined;
  const bundles = fileAlternatives(expanded.rows, stream => !!oneVideo && (!kept || kept.has(stream)) &&
    !!linkAvailability(stream) && isWebReady(stream) && shownReleases().verdict(stream) !== "dead" &&
    (currentListing ??= !!owner.listingCurrent?.()), page.pageCount > 1 ? summary : expanded.rows);
  // Alternatives may be displayed with a different add-on's primary row. Put each control
  // after the last visible bundle containing one of that installation's rows, never inside it.
  const lastBundle = new Map<AddonWindow, number>();
  for (const bundle of bundles) {
    for (const row of [bundle.first, ...bundle.alternatives]) {
      const window = expanded.controls.get(row);
      if (window) lastBundle.set(window, bundle.position);
    }
  }
  const footers = new Map<number, string>();
  snapshot.moves = [];
  // Preserve distinct installation numbers when two spellings display identically.
  const captions = new Map<RankedGroup, { text: string; number: number }>();
  const totals = new Map<string, number>();
  const unsafe = /[:/?#@=\\]|\w\.[a-z]{2,}\b|[a-z0-9_-]{32,}/i;
  if (lastBundle.size) for (const group of visible) {
    const plain = providerName(group.addon);
    const text = !plain || unsafe.test(group.addon) || unsafe.test(plain) ? "this add-on" : isolateDisplayText(plain);
    const number = (totals.get(text) ?? 0) + 1;
    captions.set(group, { text, number });
    totals.set(text, number);
  }
  for (const [window, position] of lastBundle) {
    const { text, number } = captions.get(window.group)!;
    const name = escapeHtml(text) + (totals.get(text)! > 1 ? " (" + number + ")" : "");
    const button = (move: (() => SourceRow) | undefined, action: string, text: string) => move
      ? `<button class="chip" data-action="source-${action}" data-index="${snapshot.moves.push(move) - 1}">${text} from ${name}</button>` : "";
    const footer = `<div class="source-addon-page">
      ${button(window.earlier, "earlier", "Show earlier")}${button(window.more, "more", "Show more")}${button(window.fewer, "fewer", "Show fewer")}
      <span class="muted small">${window.shown} of ${window.total} shown</span></div>`;
    footers.set(position, (footers.get(position) ?? "") + footer);
  }

  snapshot.routePages = [];
  snapshot.releaseRows.clear();
  snapshot.openRoute = undefined;
  const rows = bundles.map(({ first, alternatives, otherPages, position: i }) => {
    const position = page.first - 1 + i;
    const heading = split && (i === 0 || i === expanded.boundary)
      ? `<h3 class="quality-eyebrow">${i < expanded.boundary ? "Links matching the Instant filter" : "Torrents and other sources"}</h3>` : "";
    const primary = heading + draw(first, marks, log);
    const footer = footers.get(i) ?? "";
    const count = alternatives.length + otherPages.length;
    if (!count) return primary + footer;
    const id = `file-options-${position}`;
    // Keep distant options out of the initial DOM and page them separately from the source list.
    const routePage = (requested: number) => {
      const routes = paginateSourceRows(otherPages, requested);
      // The viewer can revoke personal marks while this disclosure stays mounted.
      const currentMarks = owner.marks?.choices() ?? null;
      const currentStarts = observedStarts(owner);
      const move = (page: number, label: string) => page < 0 || page >= routes.pageCount ? "" :
        `<button class="chip" data-action="source-route-page" aria-controls="${id}" data-page="${page}">${label}</button>`;
      return `<div class="source-filter">${move(routes.page - 1, "Previous routes")}
        <span class="muted small">From other pages · ${routes.first}–${routes.last} of ${routes.total}</span>
        ${move(routes.page + 1, "Next routes")}</div>` +
        routes.rows.map((row, n) => draw(row, currentMarks, currentStarts, alternatives.length + routes.first + n)).join("");
    };
    const overflow = otherPages.length
      ? `<div class="streams route-page" data-index="${snapshot.routePages.push(routePage) - 1}"></div>` : "";
    return primary + `<div class="source-filter"><button class="chip" data-action="source-alternatives" data-count="${count}"
      aria-expanded="false" aria-controls="${id}">${alternativesLabel(count, false)}</button></div>
      <div class="streams" id="${id}" role="group" aria-label="Alternatives for this file" hidden>
        ${alternatives.map((row, n) => draw(row, marks, log, n + 1)).join("")}${overflow}
      </div>` + footer;
  }).join("");
  const narrowed = quickFiltersActive(state.quickFilters) || state.sourceFilter !== null;
  const empty = page.rows.length ? "" : state.compatibleOnly
    ? '<p class="muted small source-empty">No likely compatible sources match. Show all formats or change your other filters.</p>'
    : state.sourceSearch.terms.length
    ? `<p class="muted small source-empty">No sources match. Clear search or change the list filters.</p>`
    : narrowed ? `<p class="muted small source-empty">No sources match these list filters. Choose All or Reset list filters.</p>` : "";
  const back = expanded.rows.length > 6 || expanded.controls.size
    ? `<div class="source-return">
        <span class="muted small">${expanded.rows.length} of ${all.length} shown</span>
        <button class="chip source-back-top" data-action="source-top">Back to top</button>
      </div>` : "";
  const range = expanded.added ? `Page ${page.page + 1} of ${page.pageCount} · ${expanded.rows.length} shown`
    : `Sources ${page.first}–${page.last} of ${page.total}`;
  const pageNav = page.pageCount > 1 && expanded.rows.length < all.length
    ? `<nav class="source-filter source-pagination" aria-label="Source pages">
        <button class="chip" data-action="source-page" data-page="${page.page - 1}" ${page.page === 0 ? "disabled" : ""}>Previous</button>
        <span class="muted small" role="status">${range}</span>
        <button class="chip" data-action="source-page" data-page="${page.page + 1}" ${page.page === page.pageCount - 1 ? "disabled" : ""}>Next</button>
      </nav>` : "";
  const total = streamCount(snapshot.listed);
  return {
    count: `${page.total + revealed} of ${total} ${total === 1 ? "source" : "sources"}`,
    html: `${filterBar}${tools}${snapshot.shortlist?.html ?? ""}${settings.showSourceExplanations
      ? `<p class="source-guidance">Add-ons with matches · ${chips.filter(g => g.streams.length).length} of ${listed.length}. Format estimates use reported details. Watch and Quality are unchanged.</p>`
      : ""}${hidden}${back}<div class="streams">${rows}</div>${empty}${pageNav}`,
  };
}

// Preserve the release title and other provider text, without repeating unsupported swarm claims.
function spokenSourceText(text: string): string {
  return text.replace(/(?:👤️?[:\t\p{Zs}]*|\bseed(?:er)?s?[\t\p{Zs}]*:[\t\p{Zs}]*|\b(?:seeds|seeders)[\t\p{Zs}]+(?=\d+[\t\p{Zs}]*[|,\/]?[\t\p{Zs}]*(?:peers?|leech(?:ers|es)?)(?![a-z])))[+-]?\d[\d,.\u202f]*(?:e[+-]?\d+|k)?|\b\d[\d,.\u202f]*(?:e[+-]?\d+|k)?[\t\p{Zs}]+(?:seeds|seeders?)\b/giu, " ");
}

/** The row's screen reader label: what the row shows, in reading order, with formats spelled out. */
function spokenStreamRow(addon: string, torrent: boolean, facts: SourceRowFacts, release: string | null, hiddenByFilter: boolean,
  label: string, description: string, drawn?: ReturnType<typeof sourceBadgeRow>): string {
  const parts = [
    drawn?.quality ?? facts.quality ?? "",
    addon,
    torrent ? "Torrent" : "",
    facts.linkLabel ?? "",
    release ?? "",
    hiddenByFilter ? "Hidden by your filters" : "",
    drawn?.speech ?? spokenRowFacts(facts),
    isolateDisplayText(spokenSourceText(label)),
    isolateDisplayText(spokenSourceText(description)),
  ];
  return parts.map((part) => part.replace(/\s+/g, " ").trim()).filter(Boolean).join(", ");
}

function torrentMovie(owner: DetailState | null) {
  return owner?.type === "movie" && !owner.openEpisode && owner.meta?.id === owner.id && !owner.meta.videos?.length
    ? owner.meta : undefined;
}

function explainChoice(owner: DetailState, stream: Stream, settings = getSettings(),
  guarded = sourcePreferences().guardAutoQuality, top = owner.watchSource, memory = shownReleases()): string {
  if (!settings.showSourceExplanations) return declaresProtection(stream) ? assessment(stream, true).reason : "";
  if (concealStarts(owner)) memory = EMPTY_RELEASES;
  const drawn = memory === renderedReleases && top === owner.watchSource ? owner.explanations : undefined;
  const stored = drawn?.get(stream);
  if (stored) return stored;
  const early = !!top && !!owner.previewBase &&
    owner.groups.some(group => group.transportUrl === owner.previewBase && group.streams.includes(top));
  const reason = sourceExplanation(stream, top, settings, memory, declaresProtection(stream),
    guarded, owner.exclusions?.get(stream), early, owner.shortlists.get(stream));
  drawn?.set(stream, reason);
  return reason;
}

function videoKey(owner: DetailState): string {
  return JSON.stringify([owner.type, owner.id, owner.openEpisode?.id]);
}

function concealStarts(owner: DetailState): boolean {
  return !!owner.privatePlayback ||
    (owner.privatePlayToken !== undefined && owner.privatePlayToken === currentPlayToken() && isPlayerOpen());
}

function observedStarts(owner: DetailState) {
  if (concealStarts(owner) || !owner.meta || owner.meta.id !== owner.id ||
      owner.meta.type !== owner.type || isSchedule(owner.meta) ||
      !(owner.type === "movie" || (owner.type === "series" && owner.openEpisode && !owner.liveEpisodes.has(owner.openEpisode)))) return;
  return owner.starts?.();
}

function observedLabel(log: ReturnType<typeof observedStarts>, owner: DetailState, base: string, row: Stream): string {
  if (!log || hasArchive(row) || declaresProtection(row)) return "";
  return log.label(startKey(videoKey(owner), base, row));
}

// Update only the visible evidence. A player event must never reorder a mounted
// list, redraw its controls or rerun Watch while the viewer is choosing a file.
function observeStart(owner: DetailState, row: Stream, outcome: StartResult): void {
  if (!owner.sourcesCurrent?.() || !owner.listingCurrent?.() || owner.streamsLoading || declaresProtection(row)) return;
  const log = observedStarts(owner);
  if (!log) return;
  const providers = owner.groups.filter(group => group.streams.includes(row));
  if (providers.length !== 1) return;
  const video = videoKey(owner);
  log.record(startKey(video, providers[0].transportUrl, row), outcome);
  paintObservedStarts(owner, log);
}

function paintObservedStarts(owner: DetailState, log: ReturnType<typeof observedStarts>, privacyChanged = false) {
  if (privacyChanged) {
    for (const button of hostEl?.querySelectorAll?.<HTMLElement>('[data-action="play-variant"]') ?? []) {
      const stream = owner.renderedVariants?.[Number(button.dataset.index)];
      const reason = button.querySelector(".source-guidance");
      if (stream && reason) reason.textContent = explainChoice(owner, stream);
    }
  }
  for (const button of hostEl?.querySelectorAll?.<HTMLElement>('.source-results [data-action="play-stream"]') ?? []) {
    const group = owner.renderedSources?.visible[Number(button.dataset.group)];
    const stream = group?.streams[Number(button.dataset.index)];
    const status = button.querySelector<HTMLElement>("[data-source-start]");
    if (!status) continue;
    if (privacyChanged) owner.renderedSources?.releaseRows.get(button.dataset.group + "-" + button.dataset.index)?.(button);
    const old = status.textContent;
    const label = button.getAttribute("aria-label") ?? "";
    const base = old && label.endsWith(", " + old) ? label.slice(0, -old.length - 2) : label;
    const result = status.textContent = log && group && stream ? observedLabel(log, owner, group.base, stream) : "";
    button.setAttribute("aria-label", base + (result ? ", " + result : ""));
  }
}

// Cache only within this Detail. Sorting, previews and the playing source share the same parse.
function presentation(owner: DetailState, stream: Stream, language: string) {
  const prior = owner.presentations.get(stream);
  if (prior?.language === language) return prior;
  const row = rowFacts(stream, language, "live");
  const value = { language, row };
  owner.presentations.set(stream, value);
  return value;
}

/** One source row: quality, add-on, TORRENT and link pills, the remembered usenet release, Filtered when the
 *  Streams settings would hide it, then range and audio (or a plain junk word), a quiet facts line, and the
 *  add-on's own name and description as text. A compact row drops the name and description when the pills or
 *  facts line already say something; its spoken label stays complete. */
function streamRow(owner: DetailState, snapshot: SourceListSnapshot, group: RankedGroup, stream: Stream, facts: SourceRowFacts, index: number, slot: number, hiddenByFilter = false, compact = false,
  paint: RowBadges | null = null, personal = "", alternative = 0, reason = "", result = ""): string {
  const quality = facts.quality ? `<span class="qtag qtag-res">${escapeHtml(facts.quality)}</span>` : "";
  const addon = providerLabel(group.addon);
  const badge = `<span class="badge">${escapeHtml(addon.toUpperCase())}</span>`;
  const torrentBadge = isTorrent(stream) ? `<span class="badge badge-torrent">TORRENT</span>` : "";
  const link = facts.linkLabel ? `<span class="qtag">${escapeHtml(facts.linkLabel)}</span>` : "";
  // What this browser remembers about a usenet link: "Unavailable" (listed last) or "Played fine".
  const protectedRow = declaresProtection(stream);
  const prior = protectedRow ? null : releaseLabel(stream, shownReleases());
  let releaseText = concealStarts(owner) ? null : prior;
  const releaseTag = () => releaseText
    ? `<span class="qtag qtag-${releaseText === "Unavailable" ? "dead" : "played"}">${escapeHtml(releaseText)}</span>`
    : "";
  let release = releaseTag();
  const filtered = hiddenByFilter ? `<span class="qtag qtag-filtered">Filtered</span>` : "";
  const pills = facts.pills.map((pill) => `<span class="qtag">${escapeHtml(pill)}</span>`).join("");
  const factsLine = facts.factsLine ? `<span class="stream-facts">${escapeHtml(facts.factsLine)}</span>` : "";
  const draw = (palette?: Palette) => sourceBadgeRow(facts, !!torrentBadge, palette, badge, torrentBadge, link + release + filtered, paint?.pack);
  // Apply visibility on the first text paint too. Optional artwork can arrive in a later frame.
  const drawn = paint?.now || paint?.pack ? draw(paint.now) : undefined;
  const brief = compact && (drawn?.detailsVisible ?? (!!facts.quality || !!facts.factsLine));
  const { label, description } = sourceText(stream);
  const name = label && !brief ? `<div class="stream-name">${escapeHtml(isolateDisplayText(label))}</div>` : "";
  const desc = description && !brief ? `<div class="stream-desc">${escapeHtml(isolateDisplayText(description))}</div>` : "";
  const prefix = alternative ? `Alternative ${alternative}` : "";
  const spoken = (art?: ReturnType<typeof sourceBadgeRow>, status = result) => (prefix ? prefix + ", " : "") +
    spokenStreamRow(addon, !!torrentBadge, facts, releaseText, hiddenByFilter, label, description, art) +
    (reason ? ", " + reason : "") + (status ? ", " + status : "");
  const key = `${slot}-${index}`;
  const markId = "source-marks-" + key;
  const estimate = !hiddenByFilter && !protectedRow && snapshot.shortlist?.extra(stream);
  const estimateId = "source-estimate-" + key;
  const described = [personal && markId, estimate && estimateId].filter(Boolean).join(" ");
  const marks = personal ? `<span class="sb-style" id="${markId}" data-row-marks>${personal}</span>` : "";
  const details = (art: ReturnType<typeof sourceBadgeRow> | undefined, decorations: string) => `
        <span class="stream-meta">${prefix ? `<span class="qtag">${prefix}</span>` : ""}${art?.meta ?? quality + badge + torrentBadge + link + release + filtered + pills}${decorations}</span>
        ${art?.factsLine ?? factsLine}${name}${desc}
        ${estimate && !concealStarts(owner) ? `<span class="source-guidance" id="${estimateId}" data-shortlist-extra>${escapeHtml(estimate)}</span>` : ""}
        ${reason ? `<span class="source-guidance">${escapeHtml(reason)}</span>` : ""}`;
  let currentPalette = paint?.now;
  const repaint = (button: HTMLElement) => {
    const text = button.querySelector(".stream-text");
    if (!text || button.dataset.base !== group.base) return;
    const art = currentPalette || paint?.pack ? draw(currentPalette) : undefined;
    // Move only the existing mark node. A removed description must never be recreated.
    const markNode = text.querySelector("[data-row-marks]");
    const evidence = text.querySelector("[data-source-start]");
    text.innerHTML = details(art, "");
    if (evidence) text.appendChild(evidence);
    if (markNode) text.querySelector(".stream-meta")?.appendChild(markNode);
    text.classList.toggle("sb-row", !!art);
    button.setAttribute("aria-label", spoken(art, evidence?.textContent ?? ""));
  };
  // Keep the exact row, keyboard focus and personal marks mounted. The delayed
  // artwork pass must reuse the current visibility, even on a private start.
  if (prior) snapshot.releaseRows.set(key, button => {
    releaseText = concealStarts(owner) ? null : prior;
    release = releaseTag();
    reason = explainChoice(owner, stream);
    repaint(button);
  });
  paint?.later?.(key, (button, palette) => {
    currentPalette = palette;
    repaint(button);
  });
  return `
    <button class="stream${compact ? " stream-compact" : ""}" data-action="play-stream" data-base="${escapeHtml(group.base)}" data-index="${index}" data-group="${slot}" aria-label="${escapeHtml(spoken(drawn))}"${alternative ? ' data-alternative="true" disabled' : ""}${described ? ` aria-describedby="${described}"` : ""}>
      <span class="stream-icon">${icon("play")}</span>
      <span class="stream-text${drawn ? " sb-row" : ""}">${details(drawn, marks)}
        <span class="source-start" data-source-start>${escapeHtml(result)}</span>
      </span>
    </button>`;
}

// ---- Series: season selector + episode list ----------------------------------------------------

function seasonSelector(seasons: number[], withChart: boolean): string {
  if (!state || seasons.length === 0) return "";
  const chips = seasons
    .map(
      (s) =>
        `<button class="chip${state!.selectedSeason === s ? " selected" : ""}" data-action="select-season" data-season="${s}">${escapeHtml(
          seasonLabel(s),
        )}</button>`,
    )
    .join("");
  const chart = withChart
    ? '<button type="button" class="chip" data-action="season-chart" aria-expanded="false">Ratings &amp; progress</button>' : "";
  return `<div class="season-selector">${chart}${chips}</div>`;
}

/** The series hero primary action: Resume the last-watched episode, else Play the first. Reuses the
 *  open-episode handler (the episode view then plays). Empty when the title has no episodes. */
function seriesPrimaryButton(videos: Video[]): string {
  const pick = seriesPrimaryEpisode(videos);
  if (!pick) return "";
  return `<button class="btn-primary" data-action="open-episode" data-video-id="${escapeHtml(pick.video.id)}">${icon("play")}<span>${escapeHtml(pick.label)}</span></button>` +
    (state ? queueButtons(state, pick.video) : "");
}

/** Pick the episode the hero action should target: the series' in-progress episode (Resume), else the
 *  first episode (Play). */
function seriesPrimaryEpisode(videos: Video[]): { video: Video; label: string } | null {
  const eps = videos.filter((v) => v.episode !== undefined || v.season !== undefined);
  if (!eps.length) return null;
  // A link's episode stays the one to play, with its time, until Play is first pressed for it.
  const link = state?.link;
  const linked = link ? eps.find((e) => e.id === link.videoId) : undefined;
  if (link && linked) {
    const code = `S${linked.season ?? 0}E${linked.episode ?? 0}`;
    const from = link.startSeconds !== null ? ` from ${formatTime(link.startSeconds)}` : "";
    return { video: linked, label: `Play ${code}${from}` };
  }
  const rid = state?.meta && !state.onDemand ? cwResumeId(state.meta.id) : null;
  if (rid) {
    const v = eps.find((e) => e.id === rid);
    if (v) return { video: v, label: `Resume S${v.season ?? 0}E${v.episode ?? 0}` };
  }
  // First episode of the DEFAULT season (skips season-0 specials, matching the episode list), not the
  // globally-first video - otherwise a Special would be labelled S0E1.
  const first = episodesForSeason(eps, defaultSeason(seasonsOf(eps)))[0];
  if (!first) return null;
  return { video: first, label: `Play S${first.season ?? 0}E${first.episode ?? 0}` };
}

function seasonFilesFor(owner: DetailState, season: number | undefined, selection: () => boolean) {
  const meta = owner.meta, videos = meta?.videos;
  if (!meta || !videos || season === undefined || meta.id !== owner.id || meta.type !== owner.type ||
      owner.onDemand || owner.liveChannel || owner.privatePlayback) return;
  return seasonSubtitles(meta, season, videos.filter(v => !owner.liveEpisodes.has(v) && !owner.ambiguousEpisodes?.has(v.id)),
    () => state === owner && owner.meta === meta && meta.videos === videos && selection() &&
      !!owner.sourcesCurrent?.() && (!owner.episodeChoice || owner.episodeChoice.current()));
}

function seriesShuffle(owner: DetailState, playing?: Video): EpisodeShuffle | undefined {
  const meta = owner.meta, videos = meta?.videos;
  if (!videos?.length || owner.mix || owner.editingLabels || !owner.chartCurrent?.()) return;
  const blocked = (v: Video) => owner.liveEpisodes.has(v) || !!owner.ambiguousEpisodes?.has(v.id) || !!owner.shuffleBlocked?.has(v.id);
  if (!videos.some(v => v.season && v.episode && !blocked(v))) return;
  const address = globalThis.location?.hash;
  const current = () => owner === state && owner.meta === meta && owner.openEpisode === (playing ?? null) &&
    globalThis.location?.hash === address &&
    !document.hidden && !!owner.chartCurrent?.() && (!owner.labels || owner.labels.current()) &&
    (!owner.episodeChoice || owner.episodeChoice.current());
  const excluded = (v: Video) => v === playing || blocked(v) ||
    !!owner.labels?.applies(v, "hide") || !!owner.labels?.applies(v, "skip");
  return {
    pick: owner.shufflePick ??= shuffleBag(),
    pool(season, avoid) {
      if (!current()) return [];
      const seen = avoid ? completedEpisodeIds(owner.id, videos.map(v => v.id), owner.prefix?.accepts) : null;
      return shuffleCandidates(videos, season, seen, excluded);
    },
    open(video, privately) {
      if (!current() || !videos.includes(video) || excluded(video) || !episodeHasAired(video)) return;
      if (playing) closePlayer();
      if (!current()) return;
      disarmLinkFocus();
      ++detailActionToken;
      if (privately) owner.shufflePick = undefined;
      void showEpisode(video, privately);
    },
  };
}

function mountEpisodes(host: HTMLElement, owner: DetailState, videos: Video[], season: number, before: HTMLElement | null) {
  const root = host.querySelector<HTMLElement>(".episode-nav");
  const list = host.querySelector<HTMLElement>(".episodes");
  if (!root || !list) return;
  const captions = seasonFilesFor(owner, season, () => !owner.openEpisode && owner.selectedSeason === season && !isPlayerOpen());
  const selector = host.querySelector<HTMLElement>(".season-selector");
  if (selector && captions) {
    const launch = document.createElement("button");
    launch.type = "button";
    launch.className = "chip";
    launch.setAttribute("data-season-import", "");
    launch.setAttribute("aria-haspopup", "dialog");
    launch.textContent = "Season " + season + " subtitles";
    launch.addEventListener("click", event => {
      event.stopPropagation();
      if (!host.contains(launch) || seasonDialog || owner.comments?.isOpen() || !captions.current()) return;
      seasonDialog = openSeasonFiles(document.body, captions, {
        current: () => captions.current(),
        closed(restore) {
          seasonDialog = undefined;
          if (restore && captions.current()) host.querySelector<HTMLElement>("[data-season-import]")?.focus();
        },
      });
    });
    selector.appendChild(launch);
  }
  const nav = owner.episodeNavigation ??= { query: "", page: 0, order: "episode" };
  const episodes = sortedVideos(videos);
  const ids = episodes.map(v => v.id).filter(id => !owner.ambiguousEpisodes?.has(id));
  // A full address may point outside the selected season. Keep progress tied to identity through every sort.
  const positions = new Map<string, number>();
  if (!owner.onDemand) cwProgressForEpisodes(ids).forEach((value, i) => { if (value > 0) positions.set(ids[i], value); });
  const protectedView = () => getSettings().spoilerSafe !== false || !!activeProfile().kids;
  const manual = new Set<string>();
  const readWatched = () => owner.onDemand ? new Set<string>() : completedEpisodeIds(owner.meta!.id, ids, owner.prefix?.accepts, manual);
  const watched = readWatched();
  const seen = protectedView() ? watched : null;
  const readable = (v: Video) => !seen || seen.has(v.id);
  const current = () => {
    if (state !== owner || nav !== owner.episodeNavigation || owner.selectedSeason !== season ||
        !host.contains(root) || !sourcesCurrent(owner) || (owner.episodeChoice && !owner.episodeChoice.current())) return false;
    if (!!seen !== protectedView()) { render(); return false; }
    return true;
  };
  const returning = owner.episodeNavigation?.returning;
  delete owner.episodeNavigation?.returning;
  const project = (anchor?: Video) => episodePage(episodes, season, nav, readable, false, watched, anchor, owner.presentation?.hideText);
  const initial = project(returning);
  nav.page = initial.page;
  if (!initial.canRate && nav.order === "rating") nav.order = "episode";
  const sort = episodes.filter(v => (v.season ?? 0) === season).length < 2 ? false : initial.canRate ? "rating" : "episode";
  const tools = (owner.meta?.videos?.length ?? 0) > 1 ? mountEpisodeTools(root, nav, sort, current,
    () => {
      delete owner.episodeNavigation?.chartPick;
      draw(project());
    }, () => list.querySelector<HTMLElement>(".episode") ?? undefined) : null;
  const review = host.querySelector<HTMLElement>(".numbering-review");
  const draw = (page: ReturnType<typeof episodePage>) => {
    if (owner.numbering && !owner.numbering.current()) {
      owner.numbering = undefined;
      if (review) review.innerHTML = '<p role="status">Episode numbering changed. Reopen this series to review it.</p>';
    }
    tools?.paint(page, season);
    const covers = new Map<string, () => string>();
    list.innerHTML = page.items.map(v => {
      const conceal = !readable(v), position = positions.get(v.id) ?? 0;
      const kind = owner.labels?.kind(v);
      const number = owner.numbering?.label(v);
      if (conceal) covers.set(v.id, () => episodeContent(v, position, false, kind, false, number));
      const picked = v === owner.episodeNavigation?.chartPick ? ' aria-current="true"' : "";
      const card = `<button class="episode" data-action="open-episode" data-video-id="${escapeHtml(v.id)}"${picked}>
        ${episodeContent(v, position, conceal, kind, watched.has(v.id), number)}
      </button>`;
      if (owner.editingLabels && owner.labels?.canMark(v)) {
        return '<div class="episode-label-row">' + card + labelButtons(v, kind) + "</div>";
      }
      const watch = episodeWatchButton(owner.prefix, v, manual.has(v.id));
      return watch ? `<div class="episode-choice">${card}${watch}</div>` : card;
    }).join("");
    bindEpisodeCovers(host, covers, current);
  };
  // Revoke marks behind an overlay without replacing the player, trailer or search field.
  if (owner.prefix) owner.refreshEpisodeMarks = () => {
    if (!current()) return;
    const focused = focusedControl(list);
    watched.clear();
    for (const id of readWatched()) watched.add(id);
    const page = project();
    if (!page.canRate && nav.order === "rating") nav.order = "episode";
    draw(page);
    if (focused && !isPlayerOpen() && !host.querySelector(".trailer-overlay")) restoreControlFocus(list, focused);
  };
  if (!tools) root.innerHTML = '<span class="episodes-eyebrow">' + (initial.total ? "1 episode" : "No visible episodes") + "</span>";
  const model = seriesShuffle(owner);
  const shuffle = model && mountEpisodeShuffle(root, model, season, nav, () => current() && !document.hidden &&
    !isPlayerOpen() && !desktop.nativePlaybackOwned() && !host.querySelector(".trailer-overlay"));
  list.closest<HTMLElement>(".episodes-section")?.addEventListener("keydown", event => {
    if (event.target !== tools?.field) blockHeldActivation(event);
    if (event.key !== "Escape" || (!nav.query && !owner.editingLabels && !nav.shuffle && !event.repeat) ||
        event.altKey || event.ctrlKey || event.metaKey || event.isComposing || event.keyCode === 229) return;
    event.preventDefault();
    event.stopPropagation();
    if (event.repeat || !current() || isPlayerOpen()) return;
    const trailer = host.querySelector<HTMLButtonElement>('.trailer-overlay [data-action="close-trailer"]');
    const done = host.querySelector<HTMLButtonElement>('[data-action="episode-options"][aria-expanded="true"]');
    (trailer ?? (nav.shuffle ? shuffle?.toggle : nav.query ? tools?.clear : done))?.click();
  });
  guardEpisodeScroll(list);
  draw(initial);
  if (review) owner.numbering?.mount(review, () => draw(project()), video => selectSeason(review, video));
  if (returning && !isPlayerOpen() && !document.hidden && initial.items.includes(returning)) {
    const card = Array.from(list.querySelectorAll<HTMLElement>(".episode")).find(el => el.dataset.videoId === returning.id);
    card?.focus({ preventScroll: true });
    card?.scrollIntoView({ block: "nearest", inline: "nearest" });
    return;
  }
  if (!before || isPlayerOpen()) return;
  if (tools && before.classList.contains("episode-query")) {
    const { selectionStart, selectionEnd } = before as HTMLInputElement;
    tools.field.focus({ preventScroll: true });
    if (selectionStart != null && selectionEnd != null) tools.field.setSelectionRange(selectionStart, selectionEnd);
  } else {
    const same = Array.from(root.querySelectorAll("button")).find(button => !button.closest("[hidden]") &&
      button.dataset.shuffle === before.dataset.shuffle && button.dataset.episodeOrder === before.dataset.episodeOrder &&
      button.dataset.episodePage === before.dataset.episodePage);
    same?.focus({ preventScroll: true });
  }
}

function episodeContent(v: Video, prog: number, conceal: boolean, kind?: EpisodeKind, watched = false, number?: string): string {
  const epNum = v.episode ?? 0;
  const season = v.season ?? 0;
  const code = `S${season}E${epNum}`;
  const title = conceal ? "Reveal episode details" : displayText(v.title || v.name) || `Episode ${epNum}`;
  const thumb = !conceal && httpUrl(v.thumbnail);
  const art = conceal ? '<span class="episode-thumb pb-concealed" aria-hidden="true"></span>'
    : thumb ? `<img class="episode-thumb" loading="lazy" referrerpolicy="no-referrer" src="${escapeHtml(thumb)}" alt="" />`
    : `<span class="episode-thumb episode-thumb-empty" aria-hidden="true">${icon("play")}</span>`;
  const date = v.released && v.released.length >= 10 ? v.released.slice(0, 10) : "";
  const score = !conceal && rating(v.rating);
  const meta = [code, watched && "✓ Watched", date, score && "★ " + score].filter(Boolean).join(" · ");
  const overview = !conceal && !state?.presentation?.hideText && (v.overview || v.description);
  const overviewHtml = overview ? `<span class="episode-overview">${escapeHtml(displayText(overview))}</span>` : "";
  // A watched-progress track for an episode that has been started (keyed by the episode video id).
  const bar =
    prog > 0
      ? `<span class="cw-progress" aria-hidden="true"><span style="width:${Math.min(100, Math.round(prog * 100))}%"></span></span>`
      : "";
  return `${art}
      <span class="episode-text">
        <span class="episode-meta">${escapeHtml(meta)}${kind ? ' · <strong class="episode-kind">' + episodeNames[kind] + "</strong>" : ""}</span>
        ${number ? '<span class="numbering-label">' + escapeHtml(number) + '</span>' : ""}
        <span class="episode-title">${escapeHtml(title)}</span>
        ${overviewHtml}${bar}
      </span>`;
}

// ---- Links / rating / trailer helpers ----------------------------------------------------------

/** Seconds to a compact timecode: "M:SS" under an hour, "H:MM:SS" past it. */
function formatTime(seconds: number): string {
  const s = Math.max(0, Math.floor(seconds));
  const h = Math.floor(s / 3600);
  const m = Math.floor((s % 3600) / 60);
  const sec = s % 60;
  const pad = (n: number) => String(n).padStart(2, "0");
  return h > 0 ? `${h}:${pad(m)}:${pad(sec)}` : `${m}:${pad(sec)}`;
}

/** Runtime to the app's "2h 28min" form. Cinemeta gives "148 min"; we keep an already-formatted value
 *  (e.g. "2h 28min") or a non-numeric string as-is. */
function formatRuntime(runtime: string): string {
  const m = /^(\d+)\s*min/i.exec(runtime.trim());
  if (!m) return runtime;
  const mins = parseInt(m[1], 10);
  if (mins < 60) return `${mins}min`;
  const h = Math.floor(mins / 60);
  const rem = mins % 60;
  return rem ? `${h}h ${rem}min` : `${h}h`;
}

function genres(meta: MetaItem): string[] {
  if (meta.genres?.length) return meta.genres;
  return (meta.links ?? []).filter((l) => l.category.toLowerCase() === "genre").map((l) => l.name);
}

/** Cast / Director / Writer lines under the synopsis, each shown only when present and name-capped so a
 *  long IMDb cast list doesn't push the action row away (mirrors iOSDetailView's credit lines). */
function creditsRow(meta: MetaItem): string {
  const line = (role: string, names: string[]): string =>
    names.length
      ? `<div class="credit"><span class="credit-role">${role}</span><span class="credit-names">${escapeHtml(names.map(displayText).join(", "))}</span></div>`
      : "";
  const credits = meta.detailCredits;
  if (!credits) return "";
  const html =
    line("Cast", credits.cast.slice(0, 5).map(person =>
      person.character ? person.name + " (" + person.character + ")" : person.name)) +
    line("Director", credits.directors.slice(0, 3)) +
    line("Writer", credits.writers.slice(0, 3));
  return html ? `<div class="credits">${html}</div>` : "";
}

function imdbRating(meta: MetaItem): string | undefined {
  if (meta.imdbRating) return meta.imdbRating;
  return (meta.links ?? []).find((l) => l.category.toLowerCase() === "imdb")?.name;
}

/** Whether a Trailer affordance should show at all: a resolved backend full trailer, or a YouTube id we can
 *  embed as the fallback. When neither exists the button is hidden (fail-soft - never a broken player). */
function hasTrailer(meta: MetaItem): boolean {
  return !!state?.trailerUrl || !!trailerYouTubeID(meta);
}

function trailerButton(): string {
  return `<button class="chip trailer-chip" data-action="play-trailer"${state?.privatePlayback ? " disabled" : ""}>${icon("trailer")}<span>Trailer</span></button>`;
}

/** Add to Library / In Library toggle (the app's wording), adding the title to the local Library. */
function libraryButton(meta: MetaItem): string {
  if (state?.onDemand) return "";
  const saved = inLibrary(meta.id);
  const native = hasNativeAccountProjection();
  const local = `<button class="chip lib-chip${saved ? " selected" : ""}" data-action="toggle-library" aria-pressed="${saved}">${
    saved ? `${icon("bookmarkFill")}<span>${native ? "Saved in this browser" : "In Library"}</span>` : `${icon("bookmark")}<span>${native ? "Save in this browser" : "Add to Library"}</span>`
  }</button>`;
  if (!native || !["movie", "series"].includes(meta.type ?? "")) return local;
  const listed = inAccountWatchlist(meta.id, meta.type!);
  return local + `<button class="chip${listed ? " selected" : ""}" data-action="toggle-account-watchlist" aria-pressed="${listed}"${canEditAccountWatchlist() ? "" : " disabled"}>${icon("bookmark")}<span>${listed ? "On Account Watchlist" : "Add to Account Watchlist"}</span></button>`;
}

/** Share the current title. The detail route already lives in the URL, so location.href is the link. */
function shareButton(): string {
  if (state?.onDemand) return "";
  return `<button class="chip" data-action="share">${icon("share")}<span>Share</span></button>`;
}
async function shareTitle(): Promise<boolean> {
  if (!state?.meta) return true;
  const url = location.href; // the detail route (#/detail/type/id) is the shareable link
  try {
    if (navigator.share) {
      await navigator.share({ title: state.meta.name, url });
    } else if (navigator.clipboard) {
      await navigator.clipboard.writeText(url);
      flashShareCopied();
    }
  } catch {
    // User dismissed the share sheet, or clipboard write was denied - nothing to recover.
  }
  return true;
}
/** Brief "Link copied" confirmation on the Share button after a clipboard-fallback copy. */
function flashShareCopied(): void {
  // Swap only the label span, not the whole button - setting textContent would wipe the leading icon.
  const span = hostEl?.querySelector<HTMLElement>('[data-action="share"] span');
  if (!span) return;
  const prev = span.textContent ?? "Share";
  span.textContent = "Link copied";
  setTimeout(() => {
    if (span.textContent === "Link copied") span.textContent = prev;
  }, 1500);
}

function openTrailer(youtubeId: string): void {
  if (!hostEl) return;
  const overlay = hostEl.querySelector<HTMLElement>(".detail");
  if (!overlay) return;
  let frame = overlay.querySelector<HTMLDivElement>(".trailer-overlay");
  if (!frame) {
    frame = document.createElement("div");
    frame.className = "trailer-overlay";
    overlay.appendChild(frame);
  }
  const src = `${TRAILER_HOST}/embed/${encodeURIComponent(youtubeId)}?autoplay=1&rel=0`;
  frame.innerHTML = `
    <button class="back trailer-close" data-action="close-trailer">${icon("back")}<span>Close</span></button>
    <iframe class="trailer-frame" src="${escapeHtml(src)}" allow="autoplay; encrypted-media; fullscreen"
            sandbox="allow-scripts allow-same-origin allow-presentation"
            allowfullscreen referrerpolicy="strict-origin"></iframe>`;
}

function closeTrailer(): void {
  hostEl?.querySelector(".trailer-overlay")?.remove();
  if (state?.desktopRefreshAfterTrailer) {
    state.desktopRefreshAfterTrailer = false;
    refreshDesktopSources();
  }
}

// ---- Playback wiring ---------------------------------------------------------------------------

function cancelTorrentCheck(owner: DetailState): void {
  if (!owner.torrentCheck) return;
  owner.torrentCheck.controller.abort();
  owner.torrentCheck = undefined;
  if (state === owner) hostEl?.querySelector("[data-torrent-check]")?.remove();
}

// Verify before spending the deep link or replacing the current player. A confirmation belongs
// to the exact file, viewer and listing that rendered it, even across a slow native start.
async function checkDesktopFile(owner: DetailState, stream: Stream,
  file: ReturnType<typeof desktop.torrentFile>, how: PlayHow, position?: PlayPosition, minimum?: WatchedSource | null): Promise<void> {
  cancelTorrentCheck(owner);
  const video = owner.openEpisode, meta = owner.meta, groups = owner.groups;
  const reject = () => {
    cancelTorrentCheck(owner);
    if (how === "binge") return holdSources(owner, true);
    owner.torrentRejected = true;
    render();
    announceOnPage(TORRENT_FILE_NOTE);
  };
  const movie = torrentMovie(owner);
  if (!meta || meta.id !== owner.id || isSchedule(meta)) return reject();
  if (movie ? (how !== "viewer" || movie.type !== "movie") :
      (!file || !video || !isSeries(owner.type) || !isSeries(meta.type) || owner.liveEpisodes.has(video))) return reject();
  const action = detailActionToken, token = currentPlayToken();
  const identity = () => JSON.stringify([meta.id, meta.type, !!torrentMovie(owner), "fileIdx" in stream,
    stream.infoHash, stream.fileIdx, stream.sources, stream.url, stream.ytId,
    stream.externalUrl, stream.name, stream.title, stream.description, stream.behaviorHints, sourceRules(getSettings())]);
  const original = identity();
  const sameRow = () => !hasArchive(stream) && state === owner && owner.openEpisode === video && owner.groups === groups &&
    owner.meta === meta && groups.some(group => group.streams.includes(stream)) && owner.sourcesCurrent?.() &&
    owner.listingCurrent?.() && (!owner.episodeChoice || owner.episodeChoice.current()) && identity() === original;
  const allowed = (path?: string) => how === "viewer" || (video && minimum?.tier === "peer" &&
    minimum.peerCurrent?.() && minimum.member?.(stream, video, path));
  if (!sameRow() || !allowed()) return reject();
  const check: NonNullable<DetailState["torrentCheck"]> = { controller: new AbortController() };
  owner.torrentCheck = check;
  owner.torrentRejected = false;
  render();
  const retained = () => {
    if (owner.torrentCheck !== check) return false;
    if (action === detailActionToken && token === currentPlayToken() && sameRow() && allowed()) return true;
    cancelTorrentCheck(owner);
    return false;
  };
  const signal = check.controller.signal;
  const proof = file && video ? await desktop.checkEpisodeFile(file, video, signal, stream.behaviorHints?.filename, stream.title) : null;
  const choices = movie ? await desktop.checkMovieFiles(stream, movie, signal) : proof ? [proof] : [];
  if (!retained()) return;
  if (!choices.length) return reject();
  const start = async (choice: desktop.CheckedTorrentFile) => {
    if (!retained()) return;
    const selected = desktop.torrentFile({ ...stream, fileIdx: choice.index });
    if (!selected || !choice.permits(selected, video?.id ?? meta.id)) return reject();
    if (how === "binge" && video && minimum) {
      const checked = { ...stream, behaviorHints:{ ...stream.behaviorHints, filename:choice.path.split("/").pop() } };
      const installation = groups.find(group => group.streams.includes(stream));
      const proof = installation && continuityGroups([{...installation,streams:[checked]}], video).some(group => group.streams.includes(checked))
        ? minimum.member?.(stream, video, choice.path) : undefined;
      if (!proof || proof.audio === "last") {
        // Reconsider ready files from this exact episode when the actual
        // path reveals a different language. Never start another peer job.
        const { preferredQuality, sourceOrder, preferKeywords } = getSettings();
        const direct = allowAutomaticPlayback() && episodeSiblings(episodeGroups(groups, minimum, video), minimum, video,
          preferredQuality, sourceOrder, releases(), preferKeywords).find(row => row.url && minimum.member?.(row, video)?.audio !== "last");
        if (!retained()) return;
        if (direct) {
          cancelTorrentCheck(owner);
          return playStream(direct, "binge", minimum, undefined, undefined, position);
        }
      }
      if (!proof) return reject();
    } else if (!allowed(choice.path)) return reject();
    owner.torrentCheck = undefined;
    hostEl?.querySelector("[data-torrent-check]")?.remove();
    await playStream(stream, how, null, undefined, {
      ...choice, priorLanguage: minimum?.language, permits: (next, id) => !!sameRow() && choice.permits(next, id),
    }, position);
  };
  if (choices.length === 1 && !choices[0].needsChoice) return start(choices[0]);
  if (how !== "viewer") return reject();
  if (movie) check.movies = choices;
  else check.path = choices[0].path;
  check.confirm = async index => {
    const choice = movie ? choices.find(row => String(row.index) === index) : choices[0];
    if (choice) await start(choice);
  };
  renderFocusing({ action: movie ? "choose-movie-file" : "confirm-torrent-file" });
}

function claimListing(owner: DetailState): boolean {
  // The exact listing now belongs to file verification and playback. Retire background
  // lookups before the first await, including the gap before the native player takes over.
  if (owner.loading || owner.retrying?.size || owner.backups?.busy) {
    if (owner.loading && !owner.listingCurrent?.()) return false;
    const preview = owner.loading;
    ++streamReqToken;
    owner.loading?.cancel();
    owner.loading = undefined;
    owner.streamsLoading = false;
    cancelFollowUps(owner);
    if (owner.backups) owner.backups.busy = false;
    if (preview) {
      // Avoid ranking and drawing the entire open source list again inside the click.
      hostEl?.querySelector("[data-source-loading]")?.remove();
      hostEl?.querySelector('[data-action="refresh-sources"]')?.removeAttribute("disabled");
    } else render();
  }
  return true;
}

/** A deliberate play always opens the chosen row. Automatic recovery and next-episode
 *  selection need separate evidence of continuity (see bingePick). */
async function playStream(stream: Stream, choice: PlayHow | "best" | "refound" | "cold" | ResumeStart = "viewer", minimum: WatchedSource | null = null, resumeAt?: number,
  checkedFile?: desktop.CheckedTorrentFile & { priorLanguage?: string }, position?: PlayPosition,
  privatePlayback = !!state?.privatePlayback): Promise<void> {
  // Watch/Resume is a user gesture, but the app still picked the actual row.
  const fromHome = typeof choice === "object" ? choice : undefined;
  const selectedPosition = position?.seconds;
  const refreshed = choice === "refound" || choice === "cold";
  const how: PlayHow = choice === "binge" || refreshed ? "binge" : "viewer";
  if (hasArchive(stream)) return;
  const owner = state;
  if (owner?.onDemand && !owner.sourcesCurrent?.()) return;
  const queued = !privatePlayback && how === "viewer" && owner?.queue;
  // The queue entry is consumed on first playback. Its source restrictions last for the entire visit.
  const allowedForQueue = (row: Stream) => !owner?.fromQueue || queueSource(row);
  if (!allowedForQueue(stream) || (owner?.queue && (!owner.queue.current() || !owner.sourcesCurrent?.() ||
      (queued && !queued.accepts(queueSelection(owner)))))) {
    announceOnPage("This queue item is unavailable. Return to the queue and try again.");
    return;
  }
  const locks = liveLocks();
  if (locks.restricted && (!owner || (owner.liveChannel ? !owner.sourcesCurrent?.() :
      !locks.forSource(owner.groups.find(group => group.streams.includes(stream))?.transportUrl)(stream) ||
      listingBlocked(owner, locks)))) return;
  // Reject before checking torrent files, contacting the native player or consuming a link.
  if (privatePlayback) {
    if (!owner || !owner.sourcesCurrent?.() || !privateAvailable(owner) || how !== "viewer") return;
    if (!privateSource(stream)) return setPrivatePlayback(owner, true, true);
  }
  // Add-on declarations can veto playback, never grant it. Check before resolving
  // a desktop file, spending a link position or disturbing an existing selection.
  if (declaresProtection(stream)) {
    if (!owner) return;
    if (how === "binge") return holdSources(owner, "protected");
    cancelTorrentCheck(owner);
    owner.protectionHeld = true;
    render();
    return;
  }
  if (owner) owner.protectionHeld = false;
  const movie = torrentMovie(owner);
  const torrent = desktop.isDesktop() && isTorrent(stream);
  const file = torrent ? desktop.torrentFile(checkedFile ? { ...stream, fileIdx: checkedFile.index } : stream) : null;
  if (owner && !claimListing(owner)) return;
  if (torrent && owner && !checkedFile && (movie || file)) {
    return checkDesktopFile(owner, stream, file, how, position, minimum);
  }
  if (torrent && !file) {
    if (owner) {
      owner.torrentRejected = true;
      render();
      announceOnPage(TORRENT_FILE_NOTE);
    }
    return;
  }
  owner?.renderedSources?.shortlist?.disarm();
  if (how === "viewer") ++detailActionToken;
  else useLinkOffer(owner?.openEpisode?.id); // Rolling on discards a link's time only after admission.
  if (owner && how === "viewer") {
    owner.prepared = null;
    owner.preparing?.request.cancel();
    owner.preparing = null;
  }
  if (owner?.bingeHeld || owner?.torrentRejected) {
    owner.torrentRejected = false;
    clearPageStatus();
    liftBingeHold(owner);
    render();
  }
  const groupsAtPlay = owner?.groups;
  const listingAtPlay = owner?.listingCurrent;
  // Full-list access never survives a removal. An already playing episode
  // needs only its own unchanged installation to ask for the next episode.
  let retainedSource: (() => boolean) | undefined;
  let mountedGroup: StreamGroup | undefined;
  let deliveryPlayed = false;
  const retainedEpisode = () => !!owner && owner.mountedSource === retainedSource && retainedSource?.() === true;
  const episodeListing = () => owner?.listingCurrent?.() === true ||
    (!!owner && owner.groups === groupsAtPlay && owner.listingCurrent === listingAtPlay && retainedEpisode());
  const confirmQueue = (row: Stream) => {
    if (queued && owner?.queue === queued && !owner.privatePlayback && owner.groups === groupsAtPlay &&
        groupsAtPlay?.some(g => g.streams.includes(row)) && queueSource(row) && owner.sourcesCurrent?.() &&
        owner.listingCurrent?.() && queued.accepts(queueSelection(owner))) {
      queued.played();
      owner.queue = undefined;
    }
  };
  const episode = state?.openEpisode ?? undefined;
  const title = episode
    ? `${state?.meta?.name ?? ""} · S${episode.season ?? 0}E${episode.episode ?? 0}`
    : state?.meta?.name ?? "VortX";
  const action = detailActionToken;
  const ownsSelection = () => state === owner && action === detailActionToken && owner?.openEpisode === (episode ?? null);
  const admitted = captureProgressAdmission(undefined, !privatePlayback && !owner?.liveChannel && !owner?.onDemand);
  const { id: profileID, nativeBinding, badgeAccount, kids } = activeProfile();
  const audio = getSettings().audioLang ?? "";
  const allowDifferentAudio = () => !getSettings().preferredAudioOnly && !sourcePreferences().hideUnknownAudio;
  const ownsProfile = () => {
    const now = activeProfile();
    return admitted() && (!(owner?.liveChannel || owner?.onDemand) || !!owner.sourcesCurrent?.()) &&
      (!owner?.episodeChoice || owner.episodeChoice.current()) && !now.restricted && !!now.kids === !!kids &&
      ((now.id === profileID && now.nativeBinding === nativeBinding && now.badgeAccount === badgeAccount) ||
        admitted.confirmed?.() === true);
  };
  // Settings can change while a previously drawn Watch button still has focus.
  // Capture the actual press so opening the player menu never explains its old winner.
  const showExplanations = getSettings().showSourceExplanations;
  const pressReason = owner && !kids && showExplanations && (choice === "best" || fromHome)
    ? sourceExplanation(stream, stream, getSettings(), shownReleases(), false, false, undefined,
      !!owner.previewBase && owner.groups.some(group => group.transportUrl === owner.previewBase && group.streams.includes(stream)),
      owner.shortlists.get(stream))
    : undefined;
  const selectionReason = (row: Stream) => row !== stream ? "Matching backup" :
    choice === "viewer" ? "Your choice" : choice === "binge" ? "Next episode match" :
      refreshed ? "Refreshed matching release" : "";
  function browser(session: () => number, watchedSource: ((requested: Video) => WatchedSource | null) | null,
    playing: (url: string) => Stream | undefined): PlayerBrowse | undefined {
    const item = owner?.meta;
    if (!owner || owner.onDemand || !item || item.type !== owner.type || item.id !== owner.id || kids || isSchedule(item) ||
        !(item.type === "movie" && !episode || item.type === "series" && episode && !owner.liveEpisodes.has(episode))) return;
    const mounted = () => session() === currentPlayToken() && ownsSelection() && ownsProfile() && owner.meta === item &&
      owner.groups === groupsAtPlay && !!owner.sourcesCurrent?.() && !owner.streamsLoading;
    // The season list belongs to the mounted series. Switching files or
    // opening another title still needs the complete original listing.
    const current = () => mounted() && !!owner.listingCurrent?.();
    const changingEpisode = () => switching(session());
    const canBrowse = () => (mounted() && episodeListing()) || changingEpisode();
    const episodes = () => canBrowse() && episode ? (item.videos ?? []).filter(v => !owner.liveEpisodes.has(v)) : [];
    const eligible = (video: Video) => !owner.incompleteEpisodes && !owner.liveChannel && !owner.liveEpisodes.has(video) &&
      !owner.ambiguousEpisodes?.has(video.id) && episodeHasAired(video) && !!item.videos?.includes(video) &&
      !item.videos.some(v => v !== video && (v.id === video.id || (v.season === video.season && v.episode === video.episode)));
    const listed = (snapshot: ReleaseSnapshot, compatibleOnly: boolean) => {
      return displayedGroups(snapshot, owner.sourceSearch, undefined, compatibleOnly).filter(g => owner.sourceFilter === null || owner.sourceFilter === g.base);
    };
    const end = !privatePlayback && !scheduledSource && !owner.liveChannel && !owner.mix && !owner.episodeChoice &&
      !owner.incompleteEpisodes && !owner.ambiguousEpisodes?.size && owner.recommendations && owner.similarCurrent?.()
      ? postPlaySetting(profileID, nativeBinding) : null;
    return {
      // Provider-bound visits own the detail route for their entire lifetime.
      allowMiniPlayer: !owner.searchBound && !owner.onDemand && !owner.fromQueue && !owner.queue && !owner.mix && !owner.episodeChoice && !owner.liveChannel &&
        !scheduledSource && !owner.castPage?.back,
      seasonFiles: !privatePlayback && episode ? seasonFilesFor(owner, episode.season, () =>
        ownsSelection() && ownsProfile() && owner.groups === groupsAtPlay && !owner.streamsLoading &&
        !!owner.listingCurrent?.() && !owner.liveEpisodes.has(episode)) : undefined,
      timingAllowed: () => !scheduledSource && !owner.liveChannel && !isSchedule(item) &&
        (!episode || !owner.ambiguousEpisodes?.has(episode.id) && !owner.liveEpisodes.has(episode)),
      item, episode, current: canBrowse, episodes, changingEpisode,
      acceptNextPress() {
        if (!run || !episode || !target) return true;
        if (changingEpisode() && owner.openEpisode === target) return false;
        // A fast answer can replace the controls between the two clicks
        // of a double press, even when the first copy was just replaced.
        const now = Date.now(), last = run.pressed;
        if (last?.target === episode && now >= last.at && now - last.at < 500) return false;
        run.pressed = { target, at: now };
        return true;
      },
      spoilerSafe: getSettings().spoilerSafe !== false,
      postPlay: end?.enabled ? () => {
        if (!current() || owner.mix || !end.permitted() || !owner.similarCurrent?.() ||
            (episode && (nextEpisode(episode) !== null || item.videos?.some(video => owner.liveEpisodes.has(video))))) return [];
        const hidden = owner.recommendations?.read();
        if (!hidden) return [];
        const prefix = episode && owner.prefix?.through(episode);
        if (episode && (!prefix || prefix.gaps)) return [];
        return postPlayPicks(item, episode, owner.similar, postPlayHistory(profileID, nativeBinding), hidden,
          owner.releaseOrder, owner.similarAliases);
      } : undefined,
      shuffle: episode && !privatePlayback ? seriesShuffle(owner, episode) : undefined,
      releaseOrder: owner.releaseOrder, watchedMovies: completedMovieIds,
      watched: videos => completedEpisodeIds(item.id, videos.map(v => v.id).filter(id => !owner.ambiguousEpisodes?.has(id)),
        privatePlayback ? undefined : owner.prefix?.accepts),
      metadataKey: () => getSettings().tmdbKey ?? "",
      recommendations: owner.recommendations,
      related: async () => {
        await owner.similarReady;
        return current() && owner.similarCurrent?.() ? owner.similar : [];
      },
      open: title => {
        if (!current()) return;
        closePlayer();
        if (ownsSelection() && ownsProfile()) navigate({ name: "detail", type: title.type, id: title.id });
      },
      previous: episode ? () => {
        if (!canBrowse() || !eligible(episode)) return;
        const videos = sortedVideos(item.videos!);
        const previous = videos[videos.indexOf(episode) - 1];
        if (previous && eligible(previous) && (previous.season === 0) === (episode.season === 0) &&
            episodeSequence(videos, previous) === episode) return previous;
      } : undefined,
      play: (video, stillPlaying) => {
        if (!episode || video === episode || !episodes().includes(video) || !episodeHasAired(video)) return;
        const admitted = () => (!stillPlaying || stillPlaying()) && ownsProfile();
        const { id, season, episode: number } = video;
        const exact = () => owner.meta === item && item.type === "series" && item.id === owner.id && !isSchedule(item) &&
          episode.id === from?.id && episode.season === from.season && episode.episode === from.number &&
          video.id === id && video.season === season && video.episode === number && eligible(episode) && eligible(video);
        const source = watchedSource && (() => watchedSource(video));
        void playEpisodeById(run, video, owner, session(), admitted, source, "drawer", exact);
      },
      compatibleOnly: !!owner.compatibleOnly,
      sources: (address, compatibleOnly = !!owner.compatibleOnly) => {
        if (!current()) return [];
        const selected = address ? playing(address) : stream;
        const allowed = (row: Stream) => isPlayable(row) && !declaresProtection(row) && !hasArchive(row) && allowedForQueue(row);
        const snapshot = releases();
        const settings = getSettings(), guarded = sourcePreferences().guardAutoQuality;
        const top = watchPick(playableGroups(filteredGroups(), snapshot), snapshot);
        const sort = owner.sourceSort ?? sourceSortOf(settings.defaultSourceSort) ?? "addon";
        const groups = listed(snapshot, compatibleOnly);
        const slots = new Map(groups.map((group, index) => [group, index]));
        const all = sourceRows(groups).filter(({ stream }) => allowed(stream));
        const [first, second] = manualSourceRows(owner, all, sort, snapshot);
        return first.concat(second).map(({ group, stream: row }) => {
          const route = row.url, hash = row.infoHash, index = row.fileIdx;
          return {
            addon: group.addon, stream: row, current: row === selected, release: releaseLabel(row, snapshot),
            providerSlot: slots.get(group),
            facts: () => presentation(owner, row, rowViewerLanguage(getSettings().audioLang ?? "")).row,
            explain: () => current() ? [
              showExplanations && row === selected && selectionReason(row),
              row === selected && row === stream && pressReason ? pressReason :
                explainChoice(owner, row, settings, guarded, top, snapshot),
              observedLabel(observedStarts(owner), owner, group.base, row),
            ].filter(Boolean).join(" · ") : "",
            select: (position: number) => {
              if (row === selected || !current() || !Number.isFinite(position) || position < 0 ||
                  row.url !== route || row.infoHash !== hash || row.fileIdx !== index || !allowed(row) ||
                  !listed(releases(), compatibleOnly).some(g => g.base === group.base && g.streams.includes(row))) return false;
              // A torrent can require an explicit file choice on the title page. Keep its existing verifier.
              if (isTorrent(row)) {
                closePlayer();
                if (!ownsSelection() || !ownsProfile() || owner.groups !== groupsAtPlay ||
                    !owner.sourcesCurrent?.() || !owner.listingCurrent?.()) return false;
              }
              void playStream(row, "viewer", null, undefined, undefined, { seconds: position, run });
              return true;
            },
          };
        });
      },
    };
  }
  const scheduledSource = isSchedule(stream as Parameters<typeof isSchedule>[0]);
  const meta = owner?.meta;
  const liveProgramme = (!!meta && isSchedule(meta)) || (!!episode && !!owner?.liveEpisodes.has(episode));
  // Only the series already opened by this viewer. The grant cannot open another
  // title, read adult controls or start a speculative episode lookup.
  const childCurrent = () => !!kids && !!episode && !!owner && !!meta && owner.meta === meta &&
    owner.type === "series" && meta.type === owner.type && owner.id === meta.id && !!meta.videos?.includes(episode) &&
    !owner.fromQueue && !owner.mix && !owner.onDemand && !owner.liveChannel && !owner.incompleteEpisodes &&
    !owner.resumeTitleWithheld && !owner.withheldResumeEpisodes?.has(episode.id) &&
    !owner.ambiguousEpisodes?.has(episode.id) && !privatePlayback && !liveProgramme && !scheduledSource &&
    episodeHasAired(episode) && admitted.childPlayback?.() === true && ownsProfile();
  const childSeries = childCurrent();
  const canAdvance = episode && (!kids || childSeries) && !privatePlayback && !liveProgramme && !scheduledSource;
  if (canAdvance && !kids && how === "viewer" && !position?.run && owner?.labels && !owner.onDemand &&
      owner.meta?.videos?.includes(episode) && !owner.liveEpisodes.has(episode) &&
      ownsSelection() && ownsProfile() && owner.postersCurrent?.() && owner.sourcesCurrent?.() && episodeListing()) {
    refreshEpisodeOrder(owner, addons);
  }
  const next = canAdvance ? nextEpisode(episode) : null;
  // Metadata can be updated in place. Pin both identities through preparation,
  // manual selection and any outstanding listing before considering a match.
  const target = next === "choose" ? undefined : next;
  const from = episode && { id: episode.id, season: episode.season, number: episode.episode };
  const to = target && { id: target.id, season: target.season, number: target.episode };
  const sameNextPair = () => !!target && !!to && !!episode && !!from && owner?.meta === meta &&
    episode.id === from.id && episode.season === from.season && episode.episode === from.number &&
    target.id === to.id && target.season === to.season && target.episode === to.number;
  const exact = () => !!episode && sameNextPair() && nextEpisode(episode) === target;
  // A user can leave at the credits with autoplay off. Pass the checked pair
  // through both players, without inventing an episode number in storage.
  const successor = owner && !owner.onDemand && !owner.mix && target && !owner.episodeChoice?.confirmedResume ?
    { nextAfterFinish: () => exact() && ownsProfile() && !owner.withheldResumeEpisodes?.has(target.id) ? target.id : undefined } : {};

  // Only an in-player handoff carries this run. Reopening the same title starts
  // a fresh one. Keep frame receipts here and read the saved clock at playback.
  const series = meta?.id;
  const run: EpisodeRun | undefined = owner && episode && meta?.type === "series" && (!kids || childSeries) && !privatePlayback && !liveProgramme &&
    !scheduledSource && !owner.onDemand ? position?.run?.current() ? position.run : {
      current: () => state === owner && owner.meta === meta && owner.id === series && meta.id === series && ownsProfile(),
      shown: new Map<Video, string>(),
    } : undefined;
  // The title page displays the incoming episode while its list loads.
  // The mounted player still owns the original catalogue for a newer
  // episode choice, never for switching sources or writing progress.
  const switching = (token: number) => {
    const pending = run?.pending;
    return !!pending && token === pending.token && token === currentPlayToken() && pending.from === episode &&
      pending.target === owner?.openEpisode && !!owner.streamsLoading && state === owner && action === detailActionToken &&
      !!owner.sourcesCurrent?.() && (!!listingAtPlay?.() || retainedEpisode()) && !!run?.current();
  };
  const episodeKey = () => JSON.stringify([episode?.id, episode?.season, episode?.episode]);
  const key = episodeKey();
  const markShown = () => {
    if (episode && run?.current() && key === episodeKey()) run.shown.set(episode, key);
  };
  // The same physical press may arrive on the incoming controls just as
  // autoplay replaces them. Use the normal double-press window in both paths.
  if (run && episode && position?.start === "next" && run.pressed?.target !== episode) {
    run.pressed = { target:episode, at:Date.now() };
  }
  const episodeStart = position?.start === "next" && episode && run?.shown.get(episode) === key
    ? "drawer" : position?.start;

  let promptSettings = next ? upNextSettings(profileID, nativeBinding) : null;
  const retainedAutoplay = () => !promptSettings && (admitted.retainedPlayback?.() === true || childCurrent());
  const allowedAtEnd = () => exact() && (promptSettings?.read()?.autoplay === true || retainedAutoplay());
  function endPrompt(session: () => number): UpNext | undefined {
    if (!owner || !meta || !episode || !next) return;
    // Without a settings slot, show no descriptive metadata. Only a retained
    // playback grant or the native shell's choice prompt can advance.
    const preferences = () => promptSettings ? promptSettings.read() : {
      autoplay: !!file || retainedAutoplay(), title: false, description: false, artwork: false, countdown: false, compact: true,
    };
    const active = () => ownsSelection() && ownsProfile() && session() === currentPlayToken() && hostEl?.isConnected &&
      owner.groups === groupsAtPlay && owner.sourcesCurrent?.() && episodeListing() && exact();
    return {
      read() {
        if (!target || !active()) return null;
        const values = preferences();
        if (!values) return null;
        const readable = (values.title || values.description || values.artwork) && (getSettings("episode-preview").spoilerSafe === false ||
          !owner.onDemand && completedEpisodeIds(meta.id, [target.id], owner.prefix?.accepts).has(target.id));
        return upNextCard(target, values, readable);
      },
      automatic: () => !!active() && preferences()?.autoplay === true,
      choose(stillPlaying = () => true) {
        if (!target || !active() || !stillPlaying()) return;
        void playEpisodeById(run, target, owner, session(), () => stillPlaying() && ownsProfile(), null, "sources", exact);
      },
    };
  }
  if (file) {
    // The native shell confirms its actual file index and moving playback. Keep
    // that evidence local to this session and never use it for a direct link.
    if (isPlayerOpen()) closePlayer();
    const nativeMeta = owner?.meta;
    const live = scheduledSource || liveProgramme;
    const token = currentPlayToken();
    const listing = owner?.listingCurrent;
    const checks = captureSourceChecks();
    const identity = () => JSON.stringify([stream.infoHash, stream.fileIdx, stream.sources, stream.url, stream.name,
      stream.title, stream.description, stream.behaviorHints, sourceRules(getSettings())]);
    const original = identity();
    let started = false;
    const peer = (requested: Video | null | undefined, action: "next" | "drawer") => {
      if (!started || !owner || !episode || !requested || !checkedFile || !groupsAtPlay || owner.onDemand ||
          owner.fromQueue || owner.mix || live || privatePlayback || kids || !ownsProfile() || owner.meta !== nativeMeta ||
          !listing?.() || !checks() || identity() !== original || !desktop.torrentsAvailable()) return null;
      return peerEpisodeSource(groupsAtPlay, stream, checkedFile.path, audio, episode, requested, action,
        allowDifferentAudio(), checkedFile.priorLanguage, nativeMeta?.name);
    };
    await playNative(file, title, {
      providerBound: !!owner?.onDemand,
      titleTracks: live || owner?.onDemand ? undefined : titleTracks(nativeMeta),
      introSuggestions: !live && !privatePlayback && !kids && !owner?.onDemand && !!checkedFile &&
        getSettings().onlineSkipSuggestions === true,
      live,
      privatePlayback,
      advisory: privatePlayback ? undefined : owner?.advisories?.start(episode ?? null),
      browse: browser(() => token, video => peer(video, "drawer"), () => stream),
      onSourceStart: owner && !kids && checkedFile && (queued || checkedFile.index === stream.fileIdx) ? outcome => {
        if (ownsSelection() && ownsProfile() && owner.groups === groupsAtPlay && token === currentPlayToken() &&
            file.fileIdx === checkedFile.index && stream.infoHash?.toLowerCase() === file.infoHash) {
          started = outcome === "started" && !checkedFile.needsChoice && checkedFile.permits(file, episode?.id);
          if (started) markShown();
          if (outcome === "started" && queued && checkedFile.permits(file, episode?.id ?? nativeMeta?.id)) confirmQueue(stream);
          if (stream.fileIdx === checkedFile.index && stream.infoHash === file.infoHash) observeStart(owner, stream, outcome);
        }
      } : undefined,
      checkedFile,
      canControl: () => ownsSelection() && ownsProfile() && currentPlayToken() === token,
      episodeStart,
      startSeconds: how === "viewer" ? selectedPosition ?? useLinkOffer(episode?.id ?? nativeMeta?.id) : undefined,
      ...successor,
      item: nativeMeta
        ? {
            id: nativeMeta.id,
            type: nativeMeta.type,
            name: nativeMeta.name,
            poster: nativeMeta.poster,
            resumeId: episode?.id ?? nativeMeta.id,
          }
        : undefined,
      upNext: endPrompt(() => token),
      onNextEpisode: next && owner ? (current) => {
        if (ownsSelection() || switching(token)) void playEpisodeById(run, next, owner, token, () => current() && ownsProfile(),
          started ? () => peer(target, "next") : null, "next", exact);
      } : undefined,
    });
    if (!privatePlayback && owner?.mix && how === "viewer" && episode?.id === owner.mix.videoId && ownsSelection() &&
        ownsProfile() && token === currentPlayToken() && desktop.nativePlaybackActive()) owner.mix.played();
    return;
  }
  if (!stream.url || !/^https?:\/\//i.test(stream.url)) return;
  // One player at a time: an in-page source revokes an active or pending native request (synchronously, so play()
  // below still starts inside the click's user-activation window).
  if (desktop.nativePlaybackOwned()) releaseNative();
  // A link's time is used by the first play of the video it lands on (no await: the gesture window stays open).
  const startSeconds = resumeAt === undefined ? fromHome?.position ?? selectedPosition ?? owner?.privatePlayback?.position ??
    useLinkOffer(episode?.id ?? state?.meta?.id) : undefined;

  const anchor = sourceAnchor(groupsAtPlay ?? [], stream, audio, episode, meta?.name, !!episode && allowDifferentAudio());
  const member = (row = stream) => JSON.stringify([groupsAtPlay?.find(group => group.streams.includes(row))?.transportUrl,
    row.url, row.name, row.title, row.description, row.behaviorHints]);
  const hints = stream.behaviorHints;
  const memberAtPlay = episode && !scheduledSource && (hints?.bingeGroup || hints?.filename ||
    /s\d+e\d+|\d+x\d+/i.test([stream.url, stream.title, stream.description].join("\n"))) ? member() : undefined;
  const checksForPlay = () => childSeries ? childCurrent : captureSourceChecks();
  const frameChecks = memberAtPlay && !owner?.onDemand && !owner?.fromQueue && !privatePlayback && (!kids || childSeries) && !liveProgramme
    ? { title: meta?.name, valid: checksForPlay() } : null;
  const episodeChecks = !sourcePreferences().hideUnknownAudio ? frameChecks : null;
  let heard: { row: Stream; language: () => string | undefined } | undefined;
  let frame: { row: Stream; width: number; height: number; language: string; hls?: boolean; current: (explicit?: boolean) => boolean } | undefined;
  let replacing: typeof frame;
  let watched: WatchedSource | null = null;
  let english: { width: number; height: number; current: () => boolean } | undefined;
  // A delayed seek still belongs to the original press. Once a picture is confirmed,
  // recording progress must not retire the play that wrote it.
  let startingResume = fromHome;
  const current = () => ownsSelection() && ownsProfile() && (!startingResume || startingResume.current());
  let audioChanged = false;
  const checks = () => JSON.stringify([getSettings().hideUnknownResolution, sourcePreferences()]);
  const initialChecks = checks();
  // A preference arriving during playback is a ranking hint. Explicit filters
  // still apply when the incoming episode is checked against the live list.
  const settingsMatch = () => (!kids || childCurrent()) && !audioChanged && (allowDifferentAudio() || (getSettings().audioLang ?? "") === audio) &&
    checks() === initialChecks;
  const automatic = () => settingsMatch() && allowAutomaticPlayback();
  // Keep the chosen row first. When several add-ons list the same URL, only the first admitted fallback
  // for that URL supplies its facts and identity, and it is tried only once.
  const byUrl = new Map<string, Stream>([[stream.url, stream]]);
  const playerFacts = new WeakMap<Stream, SourceRowFacts>();
  // A fresh episode can try only the ranked siblings admitted for that exact
  // request. A same-episode mirror still requires the original hash and index.
  let retry: { permitsRetry(): boolean } | null = childSeries ? { permitsRetry: childCurrent } :
    owner && !kids ? badSourceAutoRetrySetting(profileID, nativeBinding) : null;
  const initiallyAllowedRetry = retry?.permitsRetry() === true;
  const episodeChain = !!minimum?.member && !!episode && !!groupsAtPlay && how === "binge";
  if (!kids && episodeChain && minimum && episode && groupsAtPlay && retry?.permitsRetry()) {
    const { preferredQuality, sourceOrder, preferKeywords } = getSettings();
    const candidates = episodeSiblings(episodeGroups(groupsAtPlay, minimum, episode), minimum, episode, preferredQuality, sourceOrder,
      releases(), preferKeywords, groupsAtPlay);
    for (const row of candidates) {
      if (row.url && !byUrl.has(row.url) && allowedForQueue(row)) byUrl.set(row.url, row);
    }
  } else if (!kids && !episodeChain && anchor && !isUsenetDirect(stream) && stream.infoHash && Number.isSafeInteger(stream.fileIdx)) {
    const memory = releases(), settings = getSettings();
    const installed = groupsAtPlay?.filter(group => anchor.installedAt(group.transportUrl));
    const chainGroups = admittedGroups(continuityGroups(installed), anchor, memory, stream, episode);
    for (const candidate of playbackFallbacks(chainGroups, settings.sourceOrder, memory, settings.preferKeywords)) {
      if (candidate.url && /^https?:\/\//i.test(candidate.url) && !byUrl.has(candidate.url) &&
          allowedForQueue(candidate) && !declaresProtection(candidate) && (!privatePlayback || privateSource(candidate)) &&
          (!fromHome || resumeSource(candidate, episode ?? null, memory, meta?.name))) byUrl.set(candidate.url, candidate);
    }
  }
  const fallbacks = [...byUrl.keys()];
  const recorded = new Map([...byUrl.values()].map(row => [row, member(row)]));
  let running: Stream | undefined;
  const playSettings = getSettings();
  const initialRules = sourceRules(playSettings);
  // A new ranking or a compatible size limit does not change the file on
  // screen. Reapply live filters before reusing any automatic candidate.
  const stillAllowed = (rows: Iterable<Stream>) => {
    if (sourceRules(getSettings()) === initialRules) return true;
    if (!groupsAtPlay) return false;
    const allowed = new Set(continuityGroups(groupsAtPlay, episode).flatMap(group => group.streams));
    const limit = getSettings().maxFileSizeGB;
    for (const row of rows) {
      if (allowed.has(row) && !exceedsCopySizeLimit(row, limit)) continue;
      // A later size or resolution cap applies to new files, not a reopen
      // of the one that is already on screen. Other filters still apply.
      if (row !== running || sourceRules({ ...getSettings(), maxQuality: playSettings.maxQuality,
        maxFileSizeGB: playSettings.maxFileSizeGB }) !== initialRules) return false;
    }
    return true;
  };
  let copiesCurrent: (() => boolean) | undefined;
  let copyLanguage: string | undefined;
  let copies: ((width: number, height: number, language: string) => string[]) | undefined;
  const siblingsCurrent = () => copiesCurrent ? copiesCurrent() : !episodeChain || (!!owner && current() && owner.groups === groupsAtPlay &&
    !!owner.sourcesCurrent?.() && episodeListing() && !owner.streamsLoading && !!episodeChecks?.valid() &&
    stillAllowed(running ? [running] : recorded.keys()) && [...recorded].every(([row, proof]) => member(row) === proof));
  const directNews = anchor && !kids && !liveProgramme && isUsenetDirect(stream);
  const sameEpisode = () => !!owner && (childSeries ? childCurrent() && owner.openEpisode === episode &&
    !owner.link && !owner.episodeChoice && !!owner.sourcesCurrent?.() : ordinaryResume(owner));
  const directFile = (!kids || childSeries) && !privatePlayback && !liveProgramme && !scheduledSource &&
    (!refreshed || (choice === "refound" && episodeChain)) &&
    (fallbacks.length === 1 || episodeChain) && sameEpisode();
  let checksCurrent = (directFile || (anchor && !kids && !liveProgramme && (directNews || !tvFocusOn())))
    ? checksForPlay() : null;
  const repairListing = (row: Stream) => checksCurrent?.() && owner?.sourcesCurrent?.() &&
    owner.groups === groupsAtPlay && !owner.streamsLoading && stillAllowed(running ? [row] : recorded.keys()) &&
    (owner.listingCurrent?.() || (mountedGroup?.streams.includes(row) && episodeListing()));
  const sameListing = () => checksCurrent?.() && owner?.sourcesCurrent?.() &&
    owner.groups === groupsAtPlay && !!owner.listingCurrent?.() && !owner.streamsLoading && sourceRules(getSettings()) === initialRules;
  // A viewer may choose a lower row from this exact episode. It never joins the
  // automatic chain. Rebuild from the live filters, never from a rendered index.
  function reviewLower(url: string, picture: number) {
    const from = byUrl.get(url);
    if (!owner || !owner.meta || !from || !anchor || !watched || !Number.isFinite(picture) ||
        isSchedule(owner.meta) || (owner.type !== "movie" && !(owner.type === "series" && episode))) return null;
    const valid = () => current() && token === currentPlayToken() && automatic() && !tvFocusOn() && sameListing();
    const find = () => {
      if (!valid()) return null;
      const snapshot = releases();
      const count = new Map<string, number>();
      for (const group of owner.groups) for (const row of group.streams) {
        if (row.url) count.set(row.url, (count.get(row.url) ?? 0) + 1);
      }
      if (count.get(url) !== 1 || from.url !== url) return null;
      const max = Math.min(picture, resolutionOf(from) ?? 0);
      const size = sizeForSort(from);
      const visible = displayedGroups(snapshot, owner.sourceSearch, undefined, false)
        .find(group => anchor.installedAt(group.base) && (!owner.sourceFilter || owner.sourceFilter === group.base));
      if (!visible) return null;
      const allowed = new Set(filteredGroups().flatMap(group => group.streams));
      let best: Stream | null = null;
      for (const row of visible.streams) {
        const height = resolutionOf(row);
        if ((privatePlayback && !privateSource(row)) || !height || height >= max || (best && height <= resolutionOf(best)!) ||
            !row.url || row.url === url || anchor.sameMedia(row) || /\.m3u8(?:[?#]|$)/i.test(row.url) ||
            count.get(row.url) !== 1 || !allowed.has(row) || !allowedForQueue(row) ||
            row.behaviorHints?.bingeGroup !== anchor.release || !linkAvailability(row) ||
            snapshot.verdict(row) === "dead" || !isWebReady(row) || !automaticQualityAllowed(row)) continue;
        // This offered switch must not rely on a browser decoding a Dolby Digital alias.
        const label = [row.name, row.title, row.description, row.behaviorHints?.filename, row.url].join(" ");
        if (/(?<![a-z0-9])(?:e[ ._-]?)?ac[ ._-]?3(?![a-z])|(?<![a-z0-9])dd(?:p|\+)?(?![a-z])/i.test(label)) continue;
        const facts = continuityFacts(row, episode, "incoming");
        if (facts?.language !== anchor.language || facts.tier !== anchor.tier ||
            (size && sizeForSort(row) >= size)) continue;
        best = row;
      }
      return checksCurrent?.() ? best : null;
    };
    const row = find();
    if (!row) return null;
    const target = row.url, resolution = resolutionOf(row)!;
    const live = () => row.url === target && resolutionOf(row) === resolution && find() === row;
    return {
      resolution, current: live,
      play: (seconds: number) => {
        if (Number.isFinite(seconds) && seconds > 0 && live()) void playStream(row, "viewer", null, seconds, undefined, { run }, privatePlayback);
      },
    };
  }
  // Every admitted mirror is the same episode. A later listing may repeat
  // its URL without repeating the file identity that let it into this chain.
  const identity = anchor && {
    ...anchor,
    sameMedia: (candidate: Stream) => anchor.sameMedia(candidate) || (!!candidate.url && byUrl.has(candidate.url)),
  };
  const sourceFacts = owner ? sourceFactsOf(fallbacks, byUrl) : undefined;
  const acceptRenewal = (row: Stream, url: string) => {
    byUrl.set(url, row);
    sourceFacts?.set(url, { resolution: resolutionOf(row), p2p: false });
  };
  // Re-read just this installation, and only on a real failure of an admitted play.
  // Keep the displayed listing intact so a delayed response cannot replace a viewer selection.
  const recovery = directNews && anchor && owner && meta && groupsAtPlay && sourceFacts && meta.id === owner.id &&
    meta.type === owner.type && !owner.liveChannel && (meta.type === "movie" ? !episode : meta.type === "series" && episode) ?
    usenetRecovery({
      selected: stream, anchor, episode: episode ?? null, groups: groupsAtPlay,
      current: () => current() && token === currentPlayToken() && owner.meta === meta && !!sameListing() &&
        automatic() && retry?.permitsRetry() === true &&
        groupsAtPlay.some(group => anchor.installedAt(group.transportUrl) && group.streams.includes(stream)),
      ranked: groups => {
        const memory = releases(), settings = getSettings();
        return playbackFallbacks(continuityGroups(groups), settings.sourceOrder, memory, settings.preferKeywords)
          .filter(row => !minimum?.sameMedia(row) && allowedForQueue(row) && !declaresProtection(row) && memory.verdict(row) !== "dead" &&
            (!fromHome || resumeSource(row, episode ?? null, memory, meta?.name)));
      },
      refresh: refreshed ? undefined : async (valid, signal) => {
        const providers = addons.filter(addon => anchor.installedAt(addon.transportUrl));
        if (providers.length !== 1 || !valid()) return [];
        const id = episode?.id ?? meta.id;
        return fetchStreams(providers, meta.type, id, { current: valid, refind: true, foreground: true, signal, titleId: meta.id,
          movieVideoID: movieVideoID(meta.type, id, meta, episode ?? null, false), onDemand: owner.onDemand ?? owner.fromQueue });
      },
      accept: acceptRenewal,
    }) : undefined;
  const episodeID = episode?.id ?? meta?.id;
  const releaseContext = () => JSON.stringify([meta?.id, meta?.type, episode?.id, episode?.season, episode?.episode]);
  const originalContext = releaseContext();
  const replayFromListing = (choice === "best" || choice === "viewer") &&
    owner?.playedFromListing?.row === stream && owner.playedFromListing.receipt === member() &&
    owner.playedFromListing.context === originalContext;
  // Renewed addresses share the original file's recovery budget. They cannot
  // spend a sibling's allowance or renew again on a failed opening.
  type Repair = NonNullable<ReturnType<typeof directFileRecovery>>;
  const repairs = new Map<string, { selected: Stream; repair: Repair }>();
  if (directFile && owner && meta && groupsAtPlay && sourceFacts && episodeID && meta.id === owner.id &&
      meta.type === owner.type && !owner.liveChannel && (meta.type === "movie" ? !episode : meta.type === "series" && episode) &&
      retry?.permitsRetry() && automatic()) {
    const eligible = (row: Stream) => !isUsenetDirect(row) && privateSource(row) && releases().verdict(row) !== "dead" &&
      automaticQualityAllowed(row);
    const renewable = (row: Stream) => eligible(row) && matchesDirectFile(row, episode ?? null, "renewal", undefined, meta.name);
    let stillDeclared: ((address: string) => boolean) | undefined;
    const enroll = (address: string, selected: Stream) => {
      if (!eligible(selected)) return;
      const repair = directFileRecovery({
        selected, groups: groupsAtPlay, episode: episode ?? null, title: meta.name,
        refreshOpening: (episodeChain && episodeStart === "next" && !refreshed) ||
          (replayFromListing && selected === stream),
        current: () => current() && token === currentPlayToken() && owner.meta === meta && !!repairListing(selected) && siblingsCurrent() &&
          sameEpisode() && releaseContext() === originalContext && settingsMatch() && retry?.permitsRetry() === true &&
          (!stillDeclared || stillDeclared(address)),
        refresh: async (base, signal, valid) => {
          // The just-refreshed episode can reopen its own address, but must
          // establish a picture before asking the provider again.
          if (refreshed && !frame) return [];
          // A completed response can survive a hidden tab. Only the start of
          // a new lookup requires an active, online viewer.
          const providers = addons.filter(addon => addon.transportUrl === base);
          const visible = !document.hidden || (!!document.pictureInPictureElement &&
            document.pictureInPictureElement === document.getElementById("player-video"));
          if (providers.length !== 1 || !valid() || !visible || networkOffline()) return [];
          return fetchStreams(providers, meta.type, episodeID, { current: valid, refind: true, foreground: true, signal,
            titleId: meta.id, movieVideoID: movieVideoID(meta.type, episodeID, meta, episode ?? null, false) });
        },
        allowed: (groups, row, runningOnly) => (runningOnly ? row.url === address && eligible(row) : renewable(row)) &&
          !minimum?.sameMedia(row) &&
          (((!stillDeclared || selected === stream) && initialRules === sourceRules(getSettings())) ||
            !exceedsCopySizeLimit(row, getSettings().maxFileSizeGB)) &&
          (!byUrl.has(row.url!) || repairs.get(row.url!)?.selected === selected) &&
          (!episodeChain || !!episode && !!(minimum?.member?.(row, episode) ??
            minimum?.member?.(row, episode, undefined, "advance"))) &&
          continuityGroups(groups).some(group => group.streams.includes(row)),
        accept: (row, url) => {
          acceptRenewal(row, url);
          repairs.set(url, repairs.get(address)!);
        },
      });
      if (repair) repairs.set(address, { selected, repair });
    };
    for (const [address, selected] of byUrl) enroll(address, selected);
    const source = groupsAtPlay.find(group => group.streams.includes(stream));
    if (!kids && how === "viewer" && !minimum && !episodeChain && repairs.get(stream.url)?.repair.runningOnly === false && source &&
        !source.incompleteIdentity && source.streams.length > 1 && !stream.infoHash) {
      const base = source.transportUrl;
      const snapshot = JSON.stringify(source.streams);
      const title = meta.name, year = meta.releaseInfo;
      const valid = () => current() && owner.meta === meta && title === meta.name && year === meta.releaseInfo &&
        !!repairListing(stream) && releaseContext() === originalContext && ordinaryResume(owner) && groupsAtPlay.includes(source) &&
        source.transportUrl === base && !source.incompleteIdentity && addons.filter(addon => addon.transportUrl === base).length === 1 &&
        groupsAtPlay.filter(group => group.transportUrl === base).length === 1 &&
        source.streams.includes(stream) && JSON.stringify(source.streams) === snapshot;
      copies = (width, height, heard) => {
        if (!valid() || !title) return [];
        const opening = !width && !height;
        const release = directRelease(stream, episode ?? null, title, year, true);
        if (!release) return [];
        const language = heard || (release.languages.size === 1 ? [...release.languages][0] : audio);
        const proof = episode && (opening ? openingEpisodeCopies(stream, episode, title, language, allowDifferentAudio()) :
          episodeSource(groupsAtPlay, stream, audio, episode, episode,
            { width, height, language }, null, "retry", title, meta.id, allowDifferentAudio()));
        if (episode && !proof?.member) return [];
        const named = episode && !opening && openingEpisodeCopies(stream, episode, title, language, allowDifferentAudio());
        const settings = getSettings(), memory = releases();
        // Check all declarations before the saved filters can hide a conflict.
        // Compare sorted query fields, but always play the original signed URL.
        const declarations = () => {
          const declared = new Map<string, Stream | null>();
          for (const group of groupsAtPlay) for (const row of group.streams) {
            const address = row.url && canonicalAddress(row.url);
            if (!address) continue;
            const prior = declared.get(address);
            if (prior === undefined) declared.set(address, row);
            else if (prior && JSON.stringify({ ...prior, url: address }) !== JSON.stringify({ ...row, url: address })) {
              declared.set(address, null);
            }
          }
          return declared;
        };
        const declared = declarations();
        const original = canonicalAddress(stream.url!);
        if (!original || !declared.get(original)) return [];
        const used = new Set([...byUrl.keys()].map(canonicalAddress));
        // The list's Show anyway and search controls do not grant automatic
        // playback. Reapply the current saved rules, including unknown fields.
        const eligible = continuityGroups([source]);
        const rows = settings.useAddonOrder ? eligible.flatMap(group => group.streams).filter(isPlayable) :
          playbackFallbacks(eligible, settings.sourceOrder, memory, settings.preferKeywords);
        if (!rows.includes(stream)) return [];
        const candidates: { row: Stream; last: boolean; unusual: boolean }[] = [];
        for (const row of rows) {
          const address = row.url && canonicalAddress(row.url);
          if (!row.url || !address || used.has(address) || !declared.get(address) || !allowedForQueue(row) || !renewable(row) ||
              (fromHome && !resumeSource(row, episode ?? null, memory, meta?.name)) || exceedsCopySizeLimit(row, settings.maxFileSizeGB)) continue;
          const candidate = directRelease(row, episode ?? null, title, year, true);
          if (!candidate || !sameCopy(release, candidate)) continue;
          const originalBytes = stream.behaviorHints?.videoSize, bytes = row.behaviorHints?.videoSize;
          if (originalBytes && bytes && bytes < originalBytes / 4) continue;
          if (opening && stream.behaviorHints?.videoHash && row.behaviorHints?.videoHash &&
              stream.behaviorHints.videoHash !== row.behaviorHints.videoHash) continue;
          // A measured retry may have a different per-file group. Require
          // the full, identical member and the independent opening proof.
          const member = episode && (proof?.member?.(row, episode) ??
            (named && release.file === candidate.file ? named.member(row, episode) : undefined));
          if (episode && !member) continue;
          const last = member?.audio === "last" || !!(language && candidate.languages.size && !candidate.languages.has(language));
          if (last && (!allowDifferentAudio() || (episode && !member?.audio))) continue;
          used.add(address);
          candidates.push({ row, last, unusual: candidate.unusual });
        }
        // Keep the viewer's ordering within each tier. A strange heading is
        // secondary evidence only when the complete named file agrees.
        candidates.sort((a,b) => Number(a.last) - Number(b.last) || Number(a.unusual) - Number(b.unusual));
        const urls: string[] = [];
        for (const {row, last} of candidates) {
          if (urls.length === 8) break;
          const url = row.url!;
          enroll(url, row);
          if (!repairs.has(url)) continue;
          acceptRenewal(row, url);
          recorded.set(row, member(row));
          if (allowDifferentAudio()) audioFallbacks.set(row, last ? "last" : "eligible");
          urls.push(url);
        }
        if (urls.length) {
          // Another installation can revise its declaration while a copy
          // is opening or a delayed return to the original file is pending.
          stillDeclared = url => {
            const address = canonicalAddress(url);
            const latest = declarations();
            return !!address && !!latest.get(original) && !!latest.get(address);
          };
          copiesCurrent = valid;
          copyLanguage = language;
        }
        return urls;
      };
    }
  }
  const directRecovery = repairs.get(stream.url)?.repair;
  // Only retain the permission granted by this listing for each specific
  // member. A renewed URL inherits the permission of its own verified file.
  const audioFallbacks = new Map<Stream, "last" | "eligible">();
  if (minimum && episode && how === "binge" && allowDifferentAudio()) {
    for (const row of byUrl.values()) {
      const policy = minimum.member?.(row, episode, undefined, "advance")?.audio ?? (minimum.otherAudio?.(row, episode) ? "last" : undefined);
      if (policy) audioFallbacks.set(row, policy);
    }
  }
  // A removed installation or a viewer round trip retires delayed caption choices.
  const subtitleChoiceCurrent = owner && meta && meta.id === owner.id && meta.type === owner.type && !kids &&
      !liveProgramme && (meta.type === "movie" || (meta.type === "series" && episode))
    ? () => current() && owner.meta === meta && owner.groups === groupsAtPlay && !owner.streamsLoading &&
      !!owner.sourcesCurrent?.() && !!owner.listingCurrent?.() : undefined;

  // Start playback SYNCHRONOUSLY inside the click's user-activation window: any `await` between the click and
  // play() (e.g. fetching skip segments) consumes the gesture, so the browser rejects unmuted autoplay and
  // the player falls back to a muted start - the "no sound" bug. So we launch play() with no pre-play await.
  const quality = subtitleChoiceCurrent && owner?.metaSource && meta && !privatePlayback && !scheduledSource &&
    !owner.episodeChoice && !owner.mix && !isSchedule(meta) && (!episode || !owner.liveEpisodes.has(episode))
    ? captureReleaseQuality(owner.metaSource, meta, episode) : undefined;
  const providers = liveProgramme ? groupsAtPlay?.filter(group => group.streams.includes(stream)) : undefined;
  const provider = providers?.length === 1 ? providers[0].transportUrl : undefined;
  const station = liveProgramme && !kids && !episode && how === "viewer" && resumeAt === undefined &&
    startSeconds === undefined && meta && owner?.id === meta.id && owner.type === meta.type ? owner.liveChannel : undefined;
  const currentStation = () => current() && owner && owner.meta === meta && owner.groups === groupsAtPlay &&
    !owner.streamsLoading && owner.sourcesCurrent?.() && owner.listingCurrent?.();
  let stationConfirmed = false;
  // Series projection rejects mismatched public chapter IDs. A partial episode can still play,
  // but must never start a movie lookup or borrow another episode's timing.
  const readTiming = !owner?.onDemand && !privatePlayback && getSettings().onlineSkipSuggestions === true && !kids && !!meta && !liveProgramme &&
    current() && !!owner && owner.id === meta.id && owner.type === meta.type &&
    ((meta.type === "movie" && !episode) ||
      (meta.type === "series" && !!episode && episode.season !== undefined && episode.episode !== undefined));
  // Let the element or HLS loader start in this gesture before contacting subtitle
  // providers. Mirrors reuse this one promise, even if the first source fails early.
  // play() claims the next token synchronously. A nested play or close can advance it again before play() returns.
  const subtitleTarget = meta && { addons, type: meta.type, id: episode?.id ?? meta.id, token: currentPlayToken() + 1 };
  // A fresh play after Back is ordinary. Only this play's guarded source chooser may re-arm it.
  if (owner && privatePlayback) {
    setPrivatePlayback(owner, false);
    owner.privatePlayToken = currentPlayToken() + 1;
  }
  const currentLivePlayer = () => subtitleTarget?.token === currentPlayToken() && !!currentStation();
  const exactStation = provider && station && !privatePlayback && !isUsenetDirect(stream) &&
    !hasArchive(stream) && groupsAtPlay?.filter(group => group.transportUrl === provider).length === 1 &&
    groupsAtPlay.flatMap(group => group.streams).filter(row => row.url === stream.url).length === 1;
  const recording = exactStation && choice === "viewer" ? station.recording?.(provider) : undefined;
  const liveTime = exactStation && stationAllowed(meta) && stationAllowed(stream) &&
    !recordingDenied(meta) && !recordingDenied(stream) && !providers?.[0].recordingBlocked
    ? station.watchTime?.(provider) : undefined;
  const deniedProgramme = (recording || liveTime) && recordingVeto(meta?.videos);
  const watchedAddress = stream.url;
  function playingMember(url: string, proof: { current: (explicit?: boolean) => boolean }) {
    if (!owner || !current() || token !== currentPlayToken() || owner.groups !== groupsAtPlay || !proof.current()) return;
    const row = byUrl.get(url);
    if (!row || row.url !== url) return;
    const sameRow = (selected: Stream) => recorded.has(selected) && member(selected) === recorded.get(selected);
    if (sameRow(row)) return { row, current: (explicit?: boolean) => proof.current(explicit) && byUrl.get(url) === row && sameRow(row) };
    // A verified same-file renewal may use another route. Keep the original
    // installation and file, and retire either row if subsequently changed.
    const repair = repairs.get(url);
    const original = repair?.selected ?? stream;
    if (!sameRow(original) || !(repair?.repair.confirmed(row) || recovery?.current())) return;
    const renewed = member(row);
    return { row: original, current: (explicit?: boolean) => proof.current(explicit) && byUrl.get(url) === row && sameRow(original) && member(row) === renewed };
  }
  // The episode switch replaces the listing. Keep the actual playing sibling
  // pinned while reapplying current filters to the incoming episode's own rows.
  const sourceForEpisode = (requested: Video | null | undefined, action: "next" | "drawer" | "retry",
    explicit = false, interrupted = false) => {
    if (!automatic() || !requested || ((explicit || !current()) && owner?.openEpisode !== requested)) return null;
    const evidence = (explicit || interrupted) && replacing ? replacing : frame;
    if (!evidence) {
      if (explicit && episodeChain && minimum && episode && groupsAtPlay && episodeChecks?.valid() &&
          episodeChecks.title === meta?.name && member() === memberAtPlay && stillAllowed([stream])) {
        return episodeSource(groupsAtPlay, stream, audio, episode, requested, null, minimum, action, meta?.name, meta?.id, allowDifferentAudio());
      }
      return action === "retry" ? null : watched;
    }
    if (!frameChecks?.valid() || frameChecks.title !== meta?.name || !episode || !groupsAtPlay ||
        member() !== memberAtPlay || !evidence.current(explicit || interrupted)) return null;
    const source = episodeSource(groupsAtPlay, evidence.row, audio, episode, requested, evidence, watched ?? minimum,
      action, meta?.name, meta?.id, allowDifferentAudio(), !episodeChecks, kids);
    if (!episodeChecks) {
      if (action === "retry") return null;
      // An explicit label is still required. Try this narrower proof only
      // when the original strict selection had no usable member.
      return source ? { ...(watched ?? { ...source, member:undefined, matchesDelivery:() => false }),
        labelledTransfer:source.member } : watched;
    }
    return source ?? (action === "retry" ? null : watched);
  };
  const nextSource = () => sourceForEpisode(target, "next");
  let stationPanel: LiveStationPanel | undefined;
  const panelCurrent = () => currentLivePlayer() && !activeProfile().restricted && !activeProfile().kids &&
    stream.url === watchedAddress && !!providers && providers[0].transportUrl === provider && providers[0].streams.includes(stream) &&
    stationAllowed(stream) && stationAllowed(meta) && !declaresProtection(stream);
  const livePanel = provider && station?.panel && !privatePlayback && !isUsenetDirect(stream) && !hasArchive(stream) &&
    groupsAtPlay?.filter(group => group.transportUrl === provider).length === 1 &&
    groupsAtPlay.flatMap(group => group.streams).filter(row => row.url === watchedAddress).length === 1
    ? (url: string) => url === watchedAddress && panelCurrent()
      ? stationPanel ??= station.panel?.(provider, panelCurrent) : undefined
    : undefined;
  // Next was resolved once from the full sequence above. Keep the two rows pinned
  // during refreshes and recheck the complete order only when the system action is pressed.
  const nextRows = target ? meta?.videos : undefined;
  const nextRowCount = nextRows?.length;
  const fromIndex = nextRows && episode ? nextRows.indexOf(episode) : -1;
  const toIndex = nextRows && target ? nextRows.indexOf(target) : -1;
  let nextOrderRetired = false;
  const continuing = position?.run && owner?.mountedSource?.();
  const retainDelivery = (played: Stream, url: string) => {
    const film = owner?.type === "movie" && meta?.type === "movie" && !episode && !kids && !privatePlayback &&
      !liveProgramme && !scheduledSource && !owner.onDemand && !owner.liveChannel && !owner.link;
    if (owner && ((run && episode) || film) && groupsAtPlay && !owner.fromQueue && !owner.mix
        && owner.groups === groupsAtPlay && listingAtPlay?.() && owner.listingCurrent === listingAtPlay) {
      const groups = groupsAtPlay.filter(group => group.streams.includes(played));
      const group = groups.length === 1 ? groups[0] : undefined;
      const transport = group?.transportUrl;
      const catalogue = (owner.episodeSource ?? owner.metaSource)?.transportUrl;
      const mountedScope = () => {
        if (!transport || !catalogue) return;
        if (!kids) return captureMetadataScope([transport, catalogue]);
        if (!childSeries || !childCurrent()) return;
        const order = addonOrder(addons, "stream", "title");
        if (!order.current() || order.addons.filter(addon => addon.transportUrl === transport).length !== 1 ||
            !order.addons.some(addon => addon.transportUrl === catalogue)) return;
        return (url?: string) => url === transport && childCurrent() && order.current();
      };
      let scope = mountedScope();
      const present = () => token === currentPlayToken() && group?.transportUrl === transport &&
        !!group?.streams.includes(played) && played.url === url &&
        (run ? run.current() : state === owner && owner.meta === meta && ownsProfile()) &&
        (owner.episodeSource ?? owner.metaSource)?.transportUrl === catalogue;
      mountedGroup = group;
      owner.mountedSource = retainedSource = group && transport && catalogue && scope ? () =>
        present() && !!scope && scope(transport) : undefined;
      // The first account reply may confirm the provisional viewer while an episode
      // is playing. Renew just this mounted delivery, never the original provider list.
      let refreshed = false;
      owner.confirmPlayback = admitted.confirmed && transport && catalogue && retainedSource ? () => {
        if (admitted.confirmed?.()) owner.confirmPlayback = undefined;
        else if (!refreshed && admitted.refreshed?.()) refreshed = true;
        else return;
        if (!present() || !owner.sourcesCurrent || owner.mountedSource !== retainedSource ||
            owner.groups !== groupsAtPlay || owner.listingCurrent !== listingAtPlay) return;
        const renewed = mountedScope();
        if (!renewed?.(transport)) return;
        scope = renewed;
        const stillHere = () => (admitted.confirmed?.() || admitted.refreshed?.() === true) && renewed(transport);
        owner.confirmedViewer = stillHere;
        const viewer = activeProfile();
        promptSettings = next ? upNextSettings(viewer.id, viewer.nativeBinding) : null;
        if (owner.labels) owner.labels = seriesLabels(owner) ?? owner.labels;
        // The first roster can retire provisional checks while the same file is playing.
        // Renew the original permissions only for this viewer and mounted delivery.
        if (initiallyAllowedRetry && !childSeries) {
          const setting = badSourceAutoRetrySetting(viewer.id, viewer.nativeBinding);
          retry = setting && { permitsRetry: () => stillHere() && setting.permitsRetry() };
        }
        if (settingsMatch()) {
          if (frameChecks) frameChecks.valid = checksForPlay();
          if (checksCurrent) checksCurrent = checksForPlay();
        }
        const ready = owner.prepared;
        if (!target || ready?.episodeId !== target.id || !exact() || !automatic() || ready.request.current() ||
            !preparedFresh(ready.at, Date.now())) return;
        // Only the playing installation can be carried forward. The next press still
        // has to prove this exact episode and release, even on a warm hit.
        const order = addonOrder(addons, "stream");
        const installed = "retainStream" in order && order.retainStream?.(transport);
        if (installed && installed() && order.addons.some(addon => addon.transportUrl === transport) &&
            !order.custom && !order.backups?.selected.size) {
          ready.confirmed = { transport, current: () => sameNextPair() && stillHere() && installed() };
        }
      } : undefined;
    }
  };
  const playing = play(stream.url, title, {
    providerBound: !!owner?.onDemand,
    titleTracks: liveProgramme || owner?.onDemand ? undefined : titleTracks(meta),
    privatePlayback,
    // Home's transient Cancel link disappears when the listing lands. A later
    // trailer or ratings repaint may also replace the first Play button.
    returnFocus: fromHome && owner ? () => current() && owner.sourcesCurrent?.() &&
      location.hash === hashFor({ name: "detail", type: owner.type, id: owner.id })
      ? hostEl?.querySelector<HTMLElement>('[data-action="play-best"]') ?? null : null : undefined,
    onPrivateEnded: owner?.advisories && privatePlayback ? () => {
      if (current() && !isPlayerOpen()) paintAdvisories(owner);
    } : undefined,
    advisory: owner?.advisories && !privatePlayback && !liveProgramme && !isSchedule(stream as Parameters<typeof isSchedule>[0])
      ? owner.advisories.start(episode ?? null) : undefined,
    browse: !privatePlayback && !liveProgramme ? browser(() => token, video => sourceForEpisode(video, "drawer", true), url => byUrl.get(url)) : undefined,
    onRetryEpisode: owner && episode && from && episodeChecks ? (seconds: number, phase?: "opening", unavailable?: () => void) => {
      const selected = () => current() && token === currentPlayToken() && owner.meta === meta && !owner.incompleteEpisodes &&
        !owner.ambiguousEpisodes?.has(episode.id) && !owner.liveEpisodes.has(episode) && episodeHasAired(episode) &&
        episode.id === from.id && episode.season === from.season && episode.episode === from.number &&
        !!meta?.videos?.includes(episode) && !!owner.sourcesCurrent?.();
      const source = () => sourceForEpisode(episode, "retry", true);
      if (!selected() || !groupsAtPlay || !listingAtPlay || owner.groups !== groupsAtPlay ||
          !episodeListing() || !source() || !Number.isFinite(seconds)) return false;
      void playEpisodeById(run, episode, owner, token, ownsProfile, source, "retry", selected, undefined, {
        at: phase === "opening" ? seconds : Math.max(0, seconds - 10),
        restore() {
          // Retry replaced the list but never the playing file. Restore only
          // that file's still-authorised listing, so Retry and Next work again.
          if (!selected() || owner.openEpisode !== episode || (!listingAtPlay() && !retainedEpisode())) return false;
          owner.groups = groupsAtPlay;
          owner.listingCurrent = listingAtPlay;
          owner.backups = undefined;
          owner.sourcePage = new SourcePage();
          unavailable?.();
          render();
          return true;
        },
      });
      return true;
    } : undefined,
    preloadedRow: how === "binge" && minimum && !liveProgramme && resumeAt === undefined ? stream : undefined,
    skipTimingPending: readTiming,
    liveWatchTime: liveTime && ((at, elapsed) => panelCurrent() && !deniedProgramme?.(at - elapsed, at) &&
      !recordingDenied(meta) && !recordingDenied(stream) && !providers?.[0].recordingBlocked && liveTime(at, elapsed)),
    liveRecording: recording && { ...recording,
      permits: (start, end) => (recording.permits?.(start, end) ?? true) && !deniedProgramme?.(start, end),
      current: () => currentLivePlayer() && recording.current() &&
      stream.url === watchedAddress && !deniedProgramme?.(Date.now()) && !declaresProtection(stream) && !recordingDenied(meta) && !recordingDenied(stream) &&
      !providers?.[0].recordingBlocked && providers?.[0].transportUrl === provider &&
      !!providers?.[0].streams.includes(stream) },
    livePanel,
    liveProgramme: provider && station?.programme
      ? (url, now) => url === stream.url && currentStation() ? station.programme?.(provider, now) : undefined
      : undefined,
    live: liveProgramme || scheduledSource,
    replayEligible: url => {
      const row = byUrl.get(url);
      return !!owner && !!meta && owner.meta === meta && owner.id === meta.id && owner.type === meta.type &&
        !isSchedule(meta) && !liveProgramme && !!row && row.url === url && !isSchedule(row as Parameters<typeof isSchedule>[0]);
    },
    liveChannel: station ? step => currentStation() ? station(step) : undefined : undefined,
    liveAlternatives: station?.alternatives ? () => currentLivePlayer()
      ? station.alternatives?.().map(row => ({ ...row, open: () => currentLivePlayer() && row.open() })) ?? [] : [] : undefined,
    ...successor,
    item: meta
      ? {
          id: meta.id,
          type: meta.type,
          name: meta.name,
          poster: meta.poster,
          resumeId: episode?.id ?? meta.id,
        }
      : undefined,
    subtitles: subtitleTarget ? Promise.resolve().then(() => {
      if (subtitleTarget.token !== currentPlayToken() || !isPlayerOpen() || !current() || !owner || owner.meta !== meta ||
          owner.groups !== groupsAtPlay || owner.streamsLoading || !owner.sourcesCurrent?.() || !owner.listingCurrent?.()) return [];
      return fetchSubtitles(subtitleTarget.addons, subtitleTarget.type, subtitleTarget.id, {
        current: () => !!currentLivePlayer(), acceptsStation: transport => acceptsStation(owner, transport),
        titleId: owner.id, movieVideoID: meta?.behaviorHints?.defaultVideoId,
      });
    }) : undefined,
    subtitleEpisode: episode ? { season: episode.season, episode: episode.episode } : undefined,
    subtitleChoiceCurrent,
    streamSubtitles: subtitleChoiceCurrent && groupsAtPlay ? (url, indexed) => {
      const row = byUrl.get(url);
      return row?.url === url && subtitleChoiceCurrent()
        ? streamSubtitleChoices(row, groupsAtPlay, addons, indexed) : [];
    } : undefined,
    seriesSubtitleCurrent: !owner?.onDemand && !privatePlayback && meta?.type === "series" ? subtitleChoiceCurrent : undefined,
    fallbacks,
    badSourceAutoRetry: () => current() && siblingsCurrent() && retry?.permitsRetry() === true,
    viewerSelectedSource: choice === "viewer",
    sourceFacts, usenetRecovery: recovery, directRecovery,
    replayFromListing: !!directRecovery && replayFromListing,
    ...((episodeChain || copies) && { recoveryForEpisode: (url: string) => repairs.get(url)?.repair }),
    receiverEligible: owner && meta && !kids && !privatePlayback ? url => {
      const row = byUrl.get(url);
      // Unknown transport fields may carry credentials, a license, or a proxy requirement
      // before the browser reports an encrypted track. Leave those files with the local player.
      if (!row || hasArchive(row) || row.url !== url || !current() || owner.meta !== meta || owner.groups !== groupsAtPlay ||
          owner.streamsLoading || !owner.sourcesCurrent?.() || !owner.listingCurrent?.() ||
          Object.keys(row).some(key => !["url", "name", "title", "description", "behaviorHints"].includes(key))) return false;
      const hints = row.behaviorHints;
      if (hints !== undefined && (!hints || typeof hints !== "object" || Array.isArray(hints) ||
          (hints.notWebReady !== undefined && hints.notWebReady !== false) ||
          Object.keys(hints).some(key => !["filename", "bingeGroup", "notWebReady", "videoHash", "videoSize"].includes(key)))) return false;
      return owner.groups.some(group => group.streams.includes(row));
    } : undefined,
    // A media address alone can belong to different rows. Keep the installation and file
    // description private and require the same unique row throughout this play.
    momentSource: owner && !owner.onDemand && meta && !kids && !privatePlayback && !liveProgramme ? url => {
      const row = byUrl.get(url);
      if (!row || row.url !== url || isSchedule(row as Parameters<typeof isSchedule>[0]) ||
          meta.type !== owner.type || meta.id !== owner.id ||
          !(meta.type === "movie" || (meta.type === "series" && episode?.id && episode.id !== meta.id))) return null;
      const base = owner.groups.find(g => g.streams.includes(row))?.transportUrl;
      if (!base) return null;
      const describe = () => JSON.stringify([base, row.infoHash, row.fileIdx, row.behaviorHints?.filename,
        row.behaviorHints?.bingeGroup, row.name, row.title, row.description]);
      const identity = describe();
      // URL canonicalisation for a large listing belongs to the first menu open, not Play.
      let unique: boolean | undefined;
      const address = (link?: string) => {
        if (!link) return null;
        try { const u = new URL(link); u.hash = ""; return u.href; } catch { return null; }
      };
      return { identity, preview: previewTarget(meta, episode, row), current: () => {
        if (!current() || owner.meta !== meta || owner.groups !== groupsAtPlay || owner.streamsLoading ||
            !owner.sourcesCurrent?.() || !owner.listingCurrent?.() || hasArchive(row) || row.url !== url || describe() !== identity) return false;
        if (unique === undefined) {
          const mounted = address(url);
          unique = !!mounted && owner.groups.filter(g => g.transportUrl === base).length === 1 &&
            owner.groups.flatMap(g => g.streams).filter(s => address(s?.url) === mounted).length === 1;
        }
        return unique;
      } };
    } : undefined,
    onShowSources: owner && !kids ? position => {
      const available = () => current() && sourcesCurrent(owner) && owner.groups === groupsAtPlay &&
        !owner.streamsLoading && !!owner.listingCurrent?.();
      if (token !== currentPlayToken() || !available()) return false;
      const snapshot = releases();
      const hasRows = (only: boolean) => displayedGroups(snapshot, owner.sourceSearch, undefined, only)
        .some(g => g.streams.length > 0 && (owner.sourceFilter === null || g.base === owner.sourceFilter));
      const compatible = !!owner.compatibleOnly && hasRows(true);
      if (!compatible && !hasRows(false)) return false;
      closePlayer();
      if (!available()) return false;
      if (privatePlayback) owner.privatePlayback = { position };
      owner.compatibleOnly = compatible;
      owner.pickerOpen = false;
      owner.sourceListMode = "viewer";
      renderFocusing({ action: "play-stream" });
      if (hostEl && !tvFocusOn()) restoreControlFocus(hostEl, null, [{ action: "play-stream" }]);
      return true;
    } : undefined,
    // A source can advertise HLG or hybrid log-gamma without a display badge or VIDEO-RANGE.
    // Never pass the private filename, label or URL text to the renderer.
    animationEligible: owner && !kids && !liveProgramme ? url => {
      const selected = byUrl.get(url);
      if (!selected || !current() || !sourcesCurrent(owner)) return false;
      const text = [selected.name, selected.title, selected.description, selected.behaviorHints?.filename,
        selected.behaviorHints?.bingeGroup, selected.url].join(" ");
      return !/hlg|hybrid[ ._-]*log[ ._-]*gamma|hdr|dolby[ ._-]*vision|dovi|dvh[1e]|(?:^|[^a-z0-9])(?:dv|pq)(?:[^a-z0-9]|$)/i.test(text);
    } : undefined,
    sourcePresentation: owner && !kids ? url => {
      const selected = byUrl.get(url);
      if (!selected || !sourcesCurrent(owner) || !current() || (getSettings().audioLang ?? "") !== audio) return null;
      const known = playerFacts.get(selected);
      if (known) return known;
      const facts = { ...presentation(owner, selected, rowViewerLanguage(audio)).row,
        reason: showExplanations ? [selectionReason(selected), selected === stream && pressReason ? pressReason : explainChoice(owner, selected)]
          .filter(Boolean).join(" · ") : "" };
      playerFacts.set(selected, facts);
      return facts;
    } : undefined,
    continuity: owner ? {
      current, minimumHeight: minimum?.height ?? null, minimumFloor: minimum?.floor ?? null,
      // The player selects the target before consulting the previous mount.
      // A decoder error still requires an explicit viewer action.
      changingEpisode: () => !!episode && owner.openEpisode !== episode && !!owner.openEpisode &&
        state === owner && owner.meta === meta && action === detailActionToken && token === currentPlayToken() &&
        ownsProfile() && (!startingResume || startingResume.current()),
      // Pin a witnessed direct member immediately before its element is
      // retired. A viewer request or a previously verified end countdown
      // can retain this exact picture during repair.
      replacing: () => {
        if (!frame || frame.hls || !episodeChecks?.valid() || !frame.current(true) || !current() ||
            token !== currentPlayToken() || !automatic() || !groupsAtPlay || owner.groups !== groupsAtPlay ||
            !owner.sourcesCurrent?.() || !episodeListing() || owner.streamsLoading) return;
        const { row, width, height, language } = frame;
        const rules = sourceRules(getSettings());
        replacing = { row, width, height, language, current: () => token === currentPlayToken() &&
          sourceRules(getSettings()) === rules && recorded.has(row) && member(row) === recorded.get(row) &&
          groupsAtPlay.some(group => group.streams.includes(row)) };
      },
      automatic: () => automatic() && siblingsCurrent() && (resumeAt === undefined || episodeChain || !!watched || (!tvFocusOn() && !!sameListing())),
      requiredStart: startingResume?.position || resumeAt,
      reviewLower: resumeAt === undefined && anchor && checksCurrent && !tvFocusOn() ? reviewLower : undefined,
      copies,
      get language() {
        return copyLanguage ?? (minimum?.member || minimum?.labelledTransfer || audioFallbacks.size ? minimum?.language :
          anchor?.language ?? (choice === "cold" ? minimum?.language : undefined));
      },
      get allowUnknownAudio() { return !!minimum?.member || !!episodeChecks || !!copiesCurrent && !sourcePreferences().hideUnknownAudio; },
      allowsSource: episodeChain ? url => {
        const row = repairs.get(url)?.selected ?? byUrl.get(url);
        return !!row && stillAllowed([row]);
      } : undefined,
      audioFallback: audioFallbacks.size || copies ? url => {
        const row = repairs.get(url)?.selected ?? byUrl.get(url);
        return row && allowDifferentAudio() ? audioFallbacks.get(row) : undefined;
      } : undefined,
      sameTeam: episodeChain ? url => {
        const row = repairs.get(url)?.selected ?? byUrl.get(url);
        return !!row && minimum.member?.(row, episode, undefined, "advance")?.sameTeam === true;
      } : undefined,
      episodeSiblings: episodeChain,
      requireMainEnglish: choice === "cold" && !anchor && !audioFallbacks.has(stream),
      audioChanged: () => { audioChanged = true; },
      measured: (width, height) => {
        if (current() && token === currentPlayToken()) {
          startingResume = undefined;
          // Preserve the highest accepted baseline across small crops in a run.
          watched = reanchor(identity, width, height, watched ?? minimum);
          if (frame) {
            frame.width = Math.max(frame.width, width);
            frame.height = Math.max(frame.height, height);
          }
          if (english) english = { ...english, width: Math.max(english.width, width), height: Math.max(english.height, height) };
        }
      },
      choose: reason => {
        if (!current() || token !== currentPlayToken()) return;
        if (privatePlayback) setPrivatePlayback(owner, true);
        if ((resumeAt === undefined && !startingResume?.position) || watched) return holdSources(owner, false, reason);
        // The alternate file could not resume. Keep the original search, filters and page.
        closePlayer();
        if (!current() || !owner.sourcesCurrent?.()) return;
        owner.sourceListMode = "held";
        renderFocusing({ action: "play-stream" });
        if (hostEl && !tvFocusOn()) restoreControlFocus(hostEl, null, [{ action: "play-stream" }]);
        announceOnPage("That source could not resume here. Choose another source.");
      },
    } : undefined,
    upNext: endPrompt(() => token),
    systemNextAllowed: owner && meta && episode && target && nextRows && !owner.onDemand ? (url, confirm) => {
      const row = byUrl.get(url);
      if (nextOrderRetired || !row || row.url !== url || row.externalUrl || row.ytId || row.behaviorHints?.notWebReady ||
          declaresProtection(row) || isSchedule(row as Parameters<typeof isSchedule>[0]) ||
          !current() || token !== currentPlayToken() || owner.groups !== groupsAtPlay || owner.streamsLoading ||
          !owner.sourcesCurrent?.() || !episodeListing() || !sameNextPair() ||
          meta.videos !== nextRows || nextRows.length !== nextRowCount ||
          nextRows[fromIndex] !== episode || nextRows[toIndex] !== target ||
          meta.type !== "series" || meta.id !== owner.id || isSchedule(meta) || owner.incompleteEpisodes || owner.liveChannel ||
          owner.liveEpisodes.has(episode) || owner.liveEpisodes.has(target) ||
          owner.ambiguousEpisodes?.has(episode.id) || owner.ambiguousEpisodes?.has(target.id) ||
          !episodeHasAired(episode) || !episodeHasAired(target)) return false;
      const labels = owner.mix || owner.privatePlayback || !episode.season ? undefined : owner.labels;
      if (labels && (!labels.current() || !owner.chartCurrent?.() || labels.applies(target, "skip"))) return false;
      if (!confirm || exact()) return true;
      // An in-place change elsewhere can break adjacency without moving either row.
      nextOrderRetired = true;
      return false;
    } : undefined,
    onEpisodeListMiss: owner && episode && run && groupsAtPlay && listingAtPlay ? keep => {
      run.keep = temporary => {
        const pending = run.pending;
        const early = pending && owner.openEpisode === episode && owner.groups === groupsAtPlay;
        const issue = early ? undefined : soleTimeout(owner.groups) ? "timeout"
          : owner.groups.some(group => group.issue === "HTTP 429") ? "limited" : undefined;
        if (!pending || pending.from !== episode || (!early && pending.target !== owner.openEpisode) ||
            pending.token !== token || token !== currentPlayToken() || action !== detailActionToken ||
            !run.current() || !owner.sourcesCurrent?.() || (!listingAtPlay() && !retainedEpisode()) || owner.streamsLoading ||
            !groupsAtPlay.some(group => group.streams.includes(stream)) ||
            !keep(networkOffline() || temporary ? pending.request : undefined, issue)) return false;
        run.pending = run.pressed = undefined;
        if (early) return true;
        owner.openEpisode = episode;
        owner.groups = groupsAtPlay;
        owner.listingCurrent = listingAtPlay;
        owner.backups = owner.choosingNext = undefined;
        owner.sourcePage = new SourcePage();
        render();
        return true;
      };
    } : undefined,
    onNextEpisode: owner && next ? reason => {
      if (!current() && (reason === "eof" || !switching(token))) return;
      // A manual Next or preload never sees the observed-track exception. Pin the
      // original row before the episode switch replaces its listing.
      const claim = !kids && reason === "eof" && episode && target && groupsAtPlay && owner.groups === groupsAtPlay &&
        memberAtPlay && episodeListing() && owner.sourcesCurrent?.() &&
        automatic() && !owner.onDemand && !owner.fromQueue
        ? { groups: groupsAtPlay, episode, target, title: meta?.name, rules: sourceRules(getSettings()), valid: captureSourceChecks() } : null;
      const cold = () => claim?.valid() && claim.title === meta?.name && member() === memberAtPlay &&
        automatic() && sourceRules(getSettings()) === claim.rules
        ? coldSource(claim.groups, stream, audio, claim.episode, claim.target, watched, english?.current() ? english : undefined,
          allowDifferentAudio(), claim.title) : null;
      void playEpisodeById(run, next, owner, token, ownsProfile, reason === "eof" ? nextSource : () => sourceForEpisode(target, "next", true),
        "next", reason === "eof" ? allowedAtEnd : exact, claim ? cold : undefined);
    } : undefined,
    onPrepareNextEpisode: !kids && owner && next && next !== "choose" ? () => {
      if (current() && automatic() && token === currentPlayToken() && exact()) prepareNextEpisode(owner, next,
        () => token === currentPlayToken() && ownsProfile() && exact(), nextSource);
    } : undefined,
    onPreparedFailure: owner && episode && target && episodeChecks && !liveProgramme ? opened => {
      const complete = owner.prepared;
      if (!complete || complete.episodeId !== target.id || !frame || frame.hls || replacing || !meta?.name) return;
      const source = sourceForEpisode(target, "next", false, true);
      const row = nextStream(complete.groups, source, target);
      if (!source?.height || !row?.url || !source.member?.(row, target) || row.externalUrl || row.ytId || row.infoHash ||
          row.behaviorHints?.notWebReady || isTorrent(row) || hasArchive(row) || declaresProtection(row)) return;
      const url = row.url, address = new URL(url);
      // Never pre-read a provider proxy. An exact answered member on the
      // same proxy can be selected at actual playback without such a read.
      if (!opened) {
        const previous = frame.row;
        if (!previous.url || !previous.behaviorHints?.bingeGroup?.trim() ||
            row.behaviorHints?.bingeGroup !== previous.behaviorHints.bingeGroup ||
            !address.pathname.startsWith("/api/v1/proxy/") ||
            !previous.url.startsWith(address.origin + "/api/v1/proxy/") ||
            !directRelease(previous, episode, meta.name, meta.releaseInfo) ||
            !directRelease(row, target, meta.name, meta.releaseInfo)) return;
      }
      const snapshot = JSON.stringify(row);
      const valid = () => {
        if (!current() || !allowedAtEnd() || token !== currentPlayToken() || !owner.sourcesCurrent?.() ||
            !owner.listingCurrent?.() || owner.openEpisode !== episode || (!frame && !replacing) ||
            owner.prepared !== complete || !complete.request.current() || !preparedFresh(complete.at, Date.now()) ||
            (complete.request.more && !complete.request.more.sufficient()) || JSON.stringify(row) !== snapshot ||
            (owner.labels && (!owner.labels.current() || !owner.chartCurrent?.())) || sourceExpired(address, Date.now(), target)) return false;
        const prior = sourceForEpisode(target, "next", false, true);
        return prior?.height === source.height && prior.floor === source.floor && nextStream(complete.groups, prior, target) === row;
      };
      // Until a replacement actually retires the original element the
      // live direct preload remains authoritative (including cancellation).
      return valid() ? () => (!opened || !!replacing) && valid() : undefined;
    } : undefined,
    onPreloadNextEpisode: owner && episode && next && next !== "choose" && !liveProgramme ? async () => {
      const active = () => state === owner && token === currentPlayToken() && ownsProfile() && automatic() &&
        !!owner.sourcesCurrent?.() && !!owner.listingCurrent?.() && owner.meta === meta &&
        exact();
      if (!current() || !active() || !nextSource()?.height) return null;
      prepareNextEpisode(owner, next, () => token === currentPlayToken() && ownsProfile() && exact(), nextSource);
      const lookup = owner.preparing?.episodeId === next.id ? owner.preparing : null;
      let early: WatchedReply | undefined;
      if (lookup?.request.watchedReply) {
        early = await Promise.race([lookup.request.watchedReply, lookup.promise.then(() => undefined)]);
      } else if (lookup) await lookup.promise;
      const ready = early && lookup && owner.preparing === lookup
        ? { episodeId: next.id, groups: [early.group], at: early.at, request: lookup.request } : owner.prepared;
      if (!ready || ready.episodeId !== next.id || (lookup && ready.request !== lookup.request) ||
          !current() || !active()) return null;
      const eligible = () => ready.request.current() && preparedFresh(ready.at, Date.now()) &&
        (!ready.request.more || ready.request.more.sufficient());
      if (!eligible()) return null;
      const prior = nextSource();
      if (!prior) return null;
      const row = nextStream(ready.groups, prior, next);
      // New routes require actual playback. Keep the existing bounded read
      // for a direct file that qualified without changing the route.
      if (row && !prior.member?.(row, next) &&
          (prior.member ?? prior.labelledTransfer)?.(row, next, undefined, "advance")?.transfer) return null;
      if (!row?.url || row.externalUrl || row.ytId || row.infoHash || row.behaviorHints?.notWebReady ||
          isTorrent(row) || hasArchive(row) || declaresProtection(row)) return null;
      const permitted = () => preloadEpisodeFile(row, [...installedUrls(), ...addons.map(addon => addon.transportUrl)]);
      if (!permitted()) return null;
      const url = row.url;
      // Use the same row object before and after Detail transfers the prepared listing. A new
      // listing (even one with the same URL), profile, episode, audio or picture invalidates it.
      const { height, floor } = prior;
      const address = new URL(url);
      const retained = () => {
        if (state !== owner || token !== currentPlayToken() || audioChanged || !exact() || !owner.sourcesCurrent?.() ||
            !owner.listingCurrent?.() || row.url !== url || !ready.request.current() ||
            (owner.labels && !owner.labels.current()) || !preparedFresh(ready.at, Date.now()) ||
            sourceExpired(address, Date.now(), next) || !listed()) return false;
        const source = nextSource();
        return source?.height === height && source.floor === floor;
      };
      const listed = () => {
        if (owner.openEpisode === next) return owner.groups;
        if (owner.openEpisode !== episode) return undefined;
        if (owner.prepared?.request === ready.request) return owner.prepared.groups;
        return early && lookup && owner.preparing === lookup ? ready.groups : undefined;
      };
      // A completed read can outlive a media error on the outgoing file.
      // Validate the same choice as Play next without changing the episode,
      // joining a pending listing or asking for another source.
      const preparedMember = member(row);
      const afterFailure = () => {
        const complete = owner.prepared;
        if (!current() || !active() || !allowedAtEnd() || !eligible() || !permitted() || !episodeChecks ||
            !frame || frame.hls || replacing || owner.openEpisode !== episode || member(row) !== preparedMember ||
            row.url !== url || !complete || complete.request !== ready.request || complete.episodeId !== next.id ||
            (owner.labels && (!owner.labels.current() || !owner.chartCurrent?.())) ||
            sourceExpired(address, Date.now(), next)) return false;
        const source = sourceForEpisode(next, "next", false, true);
        return source?.height === height && source.floor === floor && nextStream(complete.groups, source, next) === row;
      };
      return { row, url, episodeId: next.id, retained, afterFailure, current: () => {
        if (!active() || !eligible() || row.url !== url || !permitted()) return false;
        const groups = listed();
        return !!groups && (groups === ready.groups || !!early && groups.includes(early.group)) &&
          nextStream(groups, nextSource(), next) === row;
      } };
    } : undefined,
    onMainEnglish: memberAtPlay && owner && !privatePlayback && !kids && !liveProgramme ? (url, proof) => {
      const playing = playingMember(url, proof);
      english = playing && { ...playing, width: proof.width, height: proof.height };
      if (episodeChecks && !frame && playing) frame = { ...playing, width: proof.width, height: proof.height, language: "en" };
    } : undefined,
    onSourceMedia: owner && meta && !privatePlayback && !kids && !liveProgramme ? (url, media) => {
      const row = byUrl.get(url);
      if (!row || row.url !== url || !current() || token !== currentPlayToken() || owner.meta !== meta ||
          owner.groups !== groupsAtPlay || !privateAvailable(owner) || !privateSource(row) || !owner.sourcesCurrent?.() ||
          !owner.listingCurrent?.() || owner.groups.filter(group => group.streams.includes(row)).length !== 1) return;
      (owner.measured ??= sourceMeasurements()).record(row, media);
    } : undefined,
    continueSource: owner && meta && !privatePlayback && !liveProgramme && !scheduledSource && groupsAtPlay ? url => {
      const row = byUrl.get(url);
      if (!row || row.url !== url || !current() || token !== currentPlayToken() || owner.meta !== meta ||
          owner.groups !== groupsAtPlay || !owner.listingCurrent?.() || !ordinaryResume(owner)) return;
      const picture = frame?.row === row && !frame.hls && frame.current() ? frame : undefined;
      const snapshot = releases();
      const counted = !resumeSource(row, episode ?? null, snapshot, meta.name);
      if (counted) {
        const label = picture && measuredFileLabel(row, episode ?? null, meta.name);
        if (!label || !resumeSource(row, label, snapshot, meta.name)) return;
      }
      const repair = repairs.get(url)?.repair;
      if (repair?.measuredOnly && !repair.rememberable) return;
      const renewed = repair?.confirmed(row);
      const key = renewed ?? playedFile(groupsAtPlay, row, episode ?? null, Date.now(), "resume", meta.name);
      const base = groupsAtPlay.find(group => group.streams.includes(renewed ? repairs.get(url)?.selected ?? stream : row))?.transportUrl;
      if (!key || !base) return;
      const language = heard?.row === row ? heard.language() : undefined;
      const release = counted ? undefined : resumeRelease(row, episode ?? null, meta.name, meta.releaseInfo, language);
      const stated = !release && !language ? resumeAudio(row) : undefined;
      const declared = resolutionOf(row);
      return rememberProvider(key, base, release,
        playingFloor(declared, picture?.width ?? 0, picture?.height ?? 0),
        language || (stated?.size === 1 ? [...stated][0] : undefined), !declared);
    } : undefined,
    onSourceOutcome: privatePlayback ? undefined : (url, outcome, activeAudio) => {
      if (!current() || token !== currentPlayToken()) return;
      const played = byUrl.get(url);
      if (quality && played && played.url === url && groupsAtPlay && subtitleChoiceCurrent?.() &&
          !isSchedule(played as Parameters<typeof isSchedule>[0]) && !declaresProtection(played)) {
        const matches = groupsAtPlay.filter(group => group.streams.some(row => row.url === url));
        if (matches.length === 1 && matches[0].streams.includes(played) &&
            matches[0].streams.filter(row => row.url === url).length === 1) quality(matches[0].transportUrl, outcome);
      }
      if (station && !stationConfirmed && outcome.kind === "played" && played && currentStation()) {
        stationConfirmed = true;
        const panel = livePanel?.(url);
        if (!station.panel || panel) station.confirmPlayback?.();
        panel?.confirm();
      }
      if (played && played.url === url && outcome.kind === "played") {
        running = repairs.get(url)?.selected ?? played;
        if (owner && directRecovery && running === stream && sameListing() && !kids &&
            (played === stream || directRecovery.confirmed(played))) {
          owner.playedFromListing = { row: stream, receipt: member(), context: originalContext };
        }
        heard = activeAudio ? { row: played, language: () => activeAudio.current() ? activeAudio.language : undefined } : undefined;
        if (activeAudio?.current()) markShown();
        confirmQueue(played);
      }
      if (!privatePlayback && owner?.mix && how === "viewer" && episode?.id === owner.mix.videoId && played && outcome.kind === "played") {
        owner.mix.played();
      }
      // A playlist or segment error describes this attempt, not the long-term health of a Usenet link.
      if (outcome.kind === "played" || !outcome.hls) rememberSourceOutcome(played, outcome);
      if (outcome.kind === "failed") {
        // A failed replacement has no picture. The installation that actually
        // played still owns the episode during the next retry.
        if (owner && retainedSource && owner.mountedSource === retainedSource && !deliveryPlayed) {
          owner.mountedSource = retainedSource = undefined;
        }
        frame = undefined;
        english = undefined;
        if (!recovery) watched = null;
      } else if (played) {
        deliveryPlayed = true;
        replacing = undefined;
        retainDelivery(played, url);
        const width = outcome.width ?? 0, height = outcome.height ?? 0;
        if (width && height) watched = reanchor(identity, width, height, watched ?? minimum);
        if (frameChecks) {
          const playing = activeAudio === null ? undefined : playingMember(url, activeAudio ?? { current: () => true });
          // The selected rendition belongs only to this live HLS receipt.
          // Never persist it as a fixed height for the playlist.
          const hls = activeAudio?.hls === true;
          frame = playing && { ...playing, hls, width:hls ? activeAudio.width ?? 0 : width, height:hls ? activeAudio.height ?? 0 : height,
            get language() { return activeAudio?.language ?? (english?.current() ? "en" : ""); } };
        }
      }
      if (owner && !kids && !liveProgramme && played && played.url === url && owner.groups === groupsAtPlay) {
        const result = outcome.kind === "played" ? "started" : outcome.code === 2 ? "network" :
          outcome.code === 3 ? "decode" : outcome.code === 4 ? "load" : null;
        if (result) observeStart(owner, played, result);
      }
    },
    episodeStart,
    startSeconds,
  });

  // Starting playback may synchronously change the viewer. Recheck before disclosing the title,
  // and settle an opted-out lookup with no provider cues so chapter timing never stays pending.
  const token = currentPlayToken();
  // play() advances the player token before the title redraw and before first frame.
  // Carry only this admitted handoff across the redraw. Frame and language evidence
  // still come exclusively from the new player's source outcome.
  if ((continuing || (how === "viewer" && admitted.confirmed)) && current()) retainDelivery(stream, stream.url);
  if (meta && readTiming) {
    const ownsTiming = () => current() && token === currentPlayToken() && owner?.meta === meta;
    const permitted = () => ownsTiming() && getSettings().onlineSkipSuggestions === true;
    if (permitted()) {
      void fetchSkipSegments(meta.id, episode?.season, episode?.episode, permitted).then(timing => {
        if (ownsTiming()) setSkipSegments(token, permitted() ? timing : []);
      });
    } else if (ownsTiming()) setSkipSegments(token, []);
  }

  await playing;
}

// Only explicit protection fields matter. Names, signed links and container
// extensions do not describe the rights of a particular source.
function declaresProtection(row: Stream): boolean {
  for (const entry of [row, row.behaviorHints]) {
    if (!entry) continue;
    for (const [name, value] of Object.entries(entry)) {
      const key = name.replace(/[_-]/g, "").toLowerCase();
      if (/^(?:is)?(?:drm(?:protected)?|protected|encrypted)$/.test(key)) {
        if (value !== false) return true;
      } else if (key === "drmfree") {
        if (value !== true) return true;
      } else if (key === "license" || key === "licence") {
        // Allow ordinary text attribution, never a structured policy or licence endpoint.
        if (typeof value !== "string" || /^https?:\/\//i.test(value.trim())) return true;
      } else if (key.startsWith("drm") || /^(?:contentprotection|protection|keysystems?|widevine|fairplay|playready|clearkey|pssh)$/.test(key) ||
                 /^(?:encryption|protection)scheme$/.test(key) || /^licen[cs]e(?:type|server|(?:server)?(?:url|uri|key|headers?))$/.test(key)) {
        return true;
      }
    }
  }
  return false;
}

/** The episode that follows `current` in play order (next episode this season, else first of the next
 *  season), or null when it's the last one. Drives the player's Next Episode button + binge auto-advance. */
function nextEpisode(current: Video): Video | "choose" | null {
  const owner = state;
  if (!owner?.meta?.videos || owner.incompleteEpisodes || owner.meta.type !== "series" || owner.meta.id !== owner.id ||
      isSchedule(owner.meta) || owner.liveChannel || owner.liveEpisodes.has(current) ||
      owner.ambiguousEpisodes?.has(current.id) || !episodeHasAired(current)) return "choose";
  const labels = owner.mix || owner.privatePlayback || !current.season ? undefined : owner.labels;
  if (labels && (!labels.current() || !owner.chartCurrent?.())) return "choose";
  const next = episodeSequence(owner.meta.videos, current, labels && (v => labels.applies(v, "skip")));
  if (next && next !== "choose" && (owner.liveEpisodes.has(next) || owner.ambiguousEpisodes?.has(next.id))) return "choose";
  return next;
}

/** Each source of a play's chain, as the player's stall hop judges it: its label and whether it is P2P. */
function sourceFactsOf(chain: readonly string[], byUrl: ReadonlyMap<string, Stream>): Map<string, HopFacts> {
  const facts = new Map<string, HopFacts>();
  for (const url of chain) {
    const stream = byUrl.get(url);
    if (stream) facts.set(url, { resolution: resolutionOf(stream), p2p: isTorrent(stream) });
  }
  return facts;
}

// A temporary failure or an explicit empty listing cannot disprove an
// earlier usable file. Keep all other providers' latest evidence.
function retainEpisodeReply(first: StreamGroup[], latest: StreamGroup[], source: WatchedSource) {
  const own = (group: StreamGroup) => source.installedAt(group.transportUrl);
  const before = first.filter(own), after = latest.filter(own);
  if (before.length !== 1 || after.length !== 1 || before[0].incompleteIdentity || after[0].incompleteIdentity ||
      !before[0].streams.length || after[0].streams.length ||
      (!temporaryListing(after[0]) && after[0].issue !== "No sources")) return;
  return latest.map(group => group === after[0] ? before[0] : group);
}

/** Find `next`'s sources ahead of time, at the player's ask: the add-ons' stream lists only, never a link opened
 *  or anything added to a debrid account. Skipped while a fresh result or a lookup for it is in hand; a lookup that
 *  finds nothing is kept for no one, so the next ask tries again. Nothing on screen changes. */
function prepareNextEpisode(owner: DetailState, next: Video, current: () => boolean, watched: () => WatchedSource | null): void {
  if (!allowAutomaticPlayback()) return;
  if (state !== owner || !owner.openEpisode || nextEpisode(owner.openEpisode) !== next) return;
  if (owner.preparing?.episodeId === next.id && owner.preparing.request.current()) return;
  const ready = owner.prepared;
  let refind = false;
  if (ready?.episodeId === next.id && preparedFresh(ready.at, Date.now()) &&
      (ready.request.current() || ready.confirmed?.current())) {
    const prior = watched();
    if (!prior) return;
    const top = nextStream(ready.groups, prior, next);
    if (top) {
      // A later preparation can find the watched team. Keep the playable
      // alternate available while that lookup is out.
      if (Date.now() - (ready.checkedAt ?? ready.at) < 20_000 ||
          (prior.member ?? prior.labelledTransfer)?.(top, next, undefined, "advance")?.sameTeam !== false) return;
      ready.checkedAt = Date.now();
    } else {
      if (!ready.groups.some(group => prior.installedAt(group.transportUrl) &&
          group.streams.some(row => row.behaviorHints?.bingeGroup === prior.release && expiredEpisodeLink(row, next)))) return;
      owner.prepared = null;
    }
    refind = true;
  }
  const from = owner.openEpisode;
  let lookup: Promise<StreamGroup[] | null> | undefined;
  const active = (): boolean => state === owner && (!lookup || owner.preparing?.promise === lookup) && current() &&
    !!owner.sourcesCurrent?.() && (!owner.labels || owner.labels.current()) &&
    (owner.openEpisode === from || owner.openEpisode === next);
  owner.preparing?.request.cancel();
  const request = findStreams(owner, owner.type, next.id, next, active, watched, refind);
  const offNetwork = watchOffline(() => {
    // An explicit Next may already have taken over this same lookup.
    if (owner.openEpisode === from && owner.preparing?.request === request) {
      owner.preparing = null;
      offNetwork();
      request.cancel();
    }
  });
  const settle = (groups: StreamGroup[] | null): StreamGroup[] | null => {
    offNetwork();
    if (state !== owner || owner.preparing?.promise !== lookup) return null;
    owner.preparing = null;
    if (!current() || !request.current() || nextEpisode(from) !== next) return null;
    if (refind && ready && owner.prepared === ready && groups) {
      const source = watched();
      const retained = source && ready.request.current() && preparedFresh(ready.at, Date.now()) &&
        retainEpisodeReply(ready.groups, groups, source);
      if (retained && nextStream(retained, source, next)) {
        owner.prepared = { ...ready, groups: retained, request };
        return retained;
      }
      owner.prepared = null;
    }
    // A joined lookup is the incoming episode's ordinary read, even if empty. Only
    // background preparation discards an empty reply so a later ask can try again.
    if (groups && (owner.openEpisode === next || groups.some(group => group.streams.length > 0))) {
      owner.prepared = { episodeId: next.id, groups, at: Date.now(), request };
    }
    return groups;
  };
  lookup = request.promise.then(settle, () => settle(null));
  owner.preparing = { episodeId: next.id, promise: lookup, request };
}

/** Keep the gesture for a complete, fresh listing. A pending backup search goes through loadEpisodeStreams. */
function usePreparedStreams(owner: DetailState, episode: Video, watched?: () => WatchedSource | null): boolean {
  const ready = owner.prepared;
  if (!ready || ready.episodeId !== episode.id) return false;
  if (!preparedFresh(ready.at, Date.now())) {
    owner.prepared = null;
    return false;
  }
  let groups = ready.groups, current = ready.request.current, more = ready.request.more;
  if (!current()) {
    // An unrelated provider left during sync. Never resurrect its rows or its backup
    // search. Only Next can consume the original installation's exact prepared match.
    const prior = watched?.();
    const own = prior && groups.filter(group => prior.installedAt(group.transportUrl));
    const retained = own?.length === 1 && (ready.confirmed?.transport === own[0].transportUrl
      ? ready.confirmed.current : ready.request.retainStream?.(own[0].transportUrl));
    if (!retained || !retained() || !own || !prior || !nextStream(own, prior, episode)) {
      owner.prepared = null;
      return false;
    }
    groups = own;
    current = retained;
    more = undefined;
  }
  if (more && !more.sufficient()) return false;
  owner.prepared = null;
  streamReqToken++; // an older lookup must not replace these
  cancelFollowUps(owner);
  owner.groups = groups;
  owner.listingCurrent = current;
  owner.backups = more;
  owner.streamsLoading = false;
  owner.sourcePage = new SourcePage();
  return true;
}

/** Load `episodeId`'s sources, waiting for a lookup the player's ask already has out instead of asking again (and
 *  asking afresh if it found nothing). Only the newest request may repaint the page, as loadStreams. */
async function loadEpisodeStreams(owner: DetailState, episodeId: string, current: () => boolean,
  watched: () => WatchedSource | null): Promise<boolean> {
  const lookup = owner.preparing?.episodeId === episodeId ? owner.preparing : null;
  const refresh = () => loadStreams(owner.type, episodeId, current, watched);
  if (!lookup && owner.prepared?.episodeId !== episodeId) return refresh();
  const token = ++streamReqToken;
  owner.streamsLoading = true;
  cancelFollowUps(owner);
  owner.sourcePage = new SourcePage();
  owner.groups = [];
  render();
  function active(): boolean {
    if (state !== owner || token !== streamReqToken || owner.openEpisode?.id !== episodeId) return false;
    if (current() && owner.sourcesCurrent?.() && (!owner.episodeChoice || owner.episodeChoice.current())) return true;
    owner.prepared = null;
    owner.streamsLoading = false;
    render();
    return false;
  }
  if (lookup) {
    lookup.request.advance();
    await lookup.promise;
  }
  if (!active()) return false;
  // A retired or failed request cannot stand in for an accepted empty listing.
  const ready = owner.prepared;
  owner.prepared = null;
  if (!ready || ready.episodeId !== episodeId || (lookup && ready.request !== lookup.request)) return refresh();
  const fresh = () => preparedFresh(ready.at, Date.now()) && ready.request.current();
  if (!fresh()) return refresh();
  let groups = ready.groups, more = ready.request.more;
  if (more && !more.sufficient()) {
    if (!active()) return false;
    if (!fresh()) return refresh();
    const { signal } = owner.followUps ??= new AbortController();
    groups = await more.load(groups, () => active() && fresh(), signal);
    if (!active()) return false;
    if (!fresh()) return refresh();
    more = groups.some(group => group.streams.length && !ready.groups.includes(group)) ? undefined : { ...more, retry: true };
  }
  owner.groups = groups;
  owner.listingCurrent = ready.request.current;
  owner.backups = more;
  owner.streamsLoading = false;
  return true;
}

function episodeGroups(groups: StreamGroup[], watched: WatchedSource, episode: Video | null): RankedGroup[] {
  const installed = groups.filter(group => watched.installedAt(group.transportUrl))
    .map(group => ({ ...group, streams: group.streams.filter(row => (!(watched.member || watched.labelledTransfer) || !declaresProtection(row)) &&
      !isSchedule(row as Parameters<typeof isSchedule>[0])) }));
  return continuityGroups(installed, episode);
}

function nextStream(groups: StreamGroup[], watched: WatchedSource | null, episode: Video | null): Stream | undefined {
  if (!watched || !allowAutomaticPlayback()) return undefined;
  const { preferredQuality, sourceOrder, preferKeywords } = getSettings();
  return bingePick(episodeGroups(groups, watched, episode), watched, preferredQuality, sourceOrder, releases(), preferKeywords, episode, groups);
}

/** Start the open episode on its own: the binge pick (see bingePick). With sources but none as good as the one
 *  watched, nothing starts: the player gives way to the episode's sources and a note, focus (the TV remote's too)
 *  lands on the first source, and the note is read out once. With no rows, focus goes to Refresh on the incoming episode. */
async function playNextPick(owner: DetailState, watched: (() => WatchedSource | null) | null, current: () => boolean,
  action: "drawer" | "next" | "retry", run: EpisodeRun | undefined, cold?: () => ColdSource | null, retry?: EpisodeRetry): Promise<void> {
  if (state !== owner || !current()) return;
  const episode = owner.openEpisode;
  if (episode && action !== "retry" && networkOffline() && run?.keep?.()) return;
  let anchor = watched?.() ?? null;
  let top = nextStream(owner.groups, anchor, episode);
  const unavailable = (group: StreamGroup) => temporaryListing(group) && anchor?.installedAt(group.transportUrl);
  // A sole provider that timed out already spent the long window. Do not start a
  // second full read or ask the player to schedule another automatic retry.
  const expired = () => soleTimeout(owner.groups);
  const position = { start: action === "retry" ? undefined : action, run };
  let refound = !!retry;
  // Skip the extra await on a warm hit. A miss gets one complete provider re-list for this viewer.
  // Without a witnessed source the native shell can still refresh an empty picker.
  const emptyNativePicker = (!watched || anchor?.tier === "peer") && streamCount(rankedFiltered()) === 0;
  if (!top && !refound && !expired() && ((anchor && anchor.tier !== "peer") || cold?.() || emptyNativePicker) &&
      episode && allowAutomaticPlayback() &&
      owner.listingCurrent?.() && owner.sourcesCurrent?.()) {
    const first = cold?.() && { groups: owner.groups, current: owner.listingCurrent };
    if (!await loadStreams(owner.type, episode.id, current, watched ?? undefined, true)) return;
    if (!current() || owner.openEpisode !== episode || !owner.listingCurrent?.() || !owner.sourcesCurrent?.()) return;
    refound = true;
    anchor = watched?.() ?? null;
    top = nextStream(owner.groups, anchor, episode);
    const prior = !top && first && first.current() && cold?.();
    if (prior && first) {
      const retained = retainEpisodeReply(first.groups, owner.groups, prior.minimum);
      if (retained) {
        const { preferredQuality, sourceOrder, preferKeywords } = getSettings();
        const pick = (groups: StreamGroup[]) => coldPick(groups, continuityGroups(groups), prior,
          preferredQuality, sourceOrder, releases(), preferKeywords);
        const row = pick(first.groups);
        if (row && pick(retained) === row) {
          owner.groups = retained;
          return playStream(row, "cold", prior.minimum, undefined, undefined, position);
        }
      }
    }
    // A fast provider outage can affect both the preload and the refresh.
    // Give the witnessed installation one delayed chance. A timeout already
    // spent a full request window and should return control immediately.
    const retryable = !top && run?.keep && owner.groups.find(group => unavailable(group) && group.issue !== "Request timed out");
    if (retryable && action !== "retry") {
      const request = streamReqToken;
      owner.streamsLoading = true;
      await new Promise(resolve => setTimeout(resolve, 1500));
      if (state !== owner || owner.openEpisode !== episode || request !== streamReqToken) return;
      owner.streamsLoading = false;
      if (!current() || !owner.listingCurrent?.() || !owner.sourcesCurrent?.()) return;
      anchor = watched?.() ?? null;
      if (anchor?.installedAt(retryable.transportUrl) && allowAutomaticPlayback()) {
        if (!await loadStreams(owner.type, episode.id, current, watched ?? undefined, true)) return;
        if (!current() || owner.openEpisode !== episode || !owner.listingCurrent?.() || !owner.sourcesCurrent?.()) return;
        anchor = watched?.() ?? null;
        top = nextStream(owner.groups, anchor, episode);
      }
    }
    const fallback = !top && cold?.();
    if (fallback) {
      const { preferredQuality, sourceOrder, preferKeywords } = getSettings();
      top = coldPick(owner.groups, continuityGroups(owner.groups), fallback, preferredQuality, sourceOrder, releases(), preferKeywords);
      if (top) return playStream(top, "cold", fallback.minimum, undefined, undefined, position);
    }
  }
  if (retry && episode && !top) {
    // A failed file and its listing can share one outage. Preserve the
    // interrupted position through a bounded wait. A timeout spent its wait.
    const waits = owner.groups.some(group => unavailable(group) && group.issue === "HTTP 429")
      ? [30000, 60000] : [5000, 15000, 30000];
    for (const wait of waits) {
      if (top || !owner.groups.some(unavailable) || expired()) break;
      const request = streamReqToken;
      await new Promise(resolve => setTimeout(resolve, wait));
      if (state !== owner || request !== streamReqToken || owner.openEpisode !== episode ||
          !current() || !owner.sourcesCurrent?.() || !owner.listingCurrent?.() || !watched?.()) return;
      if (!await loadStreams(owner.type, episode.id, current, watched, true)) return;
      if (!current() || owner.openEpisode !== episode || !owner.listingCurrent?.() || !owner.sourcesCurrent?.()) return;
      anchor = watched();
      top = nextStream(owner.groups, anchor, episode);
    }
    if (!top && owner.groups.some(unavailable) && retry.restore()) return;
  }
  if (top && anchor) return playStream(top, refound ? "refound" : "binge",
    anchor.tier === "peer" ? { ...anchor, peerCurrent: current } : anchor, retry?.at, undefined, position);
  // A list of rejected rows is still a miss. Never trade the running
  // episode for an automatic pick that the current filters rejected.
  if (episode && action !== "retry" && run?.keep) {
    const retry = !expired() && (owner.groups.some(unavailable) ||
      owner.groups.length > 0 && owner.groups.every(group => temporaryListing(group) ||
        !group.streams.length && (!group.issue || group.issue === "No sources")));
    if (run.keep(retry)) return;
  }
  const rows = desktop.isDesktop() ? displayedGroups(shownReleases()).flatMap(group => group.streams) : [];
  const unresolved = rows.length > 0 && rows.every(row => isTorrent(row) && !desktop.torrentFile(row));
  if (!unresolved && !qualityHeld(rankedFiltered())) useLinkOffer(owner.openEpisode?.id);
  if (episode && owner.groups.every(g => !g.streams.length)) {
    // There is no source row to receive focus. Leave the incoming episode open
    // for an explicit retry without scheduling another automatic lookup.
    closePlayer();
    if (state !== owner || owner.openEpisode !== episode || !sourcesCurrent(owner)) return;
    owner.bingeHeld = "empty";
    renderFocusing({ action: "refresh-sources" });
    if (hostEl && !tvFocusOn()) restoreControlFocus(hostEl, null, [{ action: "refresh-sources" }]);
    announceOnPage(heldNote(owner));
    return;
  }
  holdSources(owner, unresolved);
}

function holdSources(owner: DetailState, unresolved: boolean | "protected" = false, reason?: "stall"): void {
  if (state !== owner) return;
  owner.torrentRejected = unresolved === true;
  owner.protectionHeld = unresolved === "protected";
  owner.limitPerAddon = false;
  owner.separate = null;
  const player = unresolved && isPlayerOpen() ? document.getElementById("player") : null;
  const keepPlaying = player && !player.querySelector<HTMLVideoElement>("video")?.ended;
  if (!keepPlaying) closePlayer();
  if (streamCount(listedGroups(releases())) === 0 && !owner.liveChannel?.alternatives?.().length) return;
  owner.sourceFilter = null;
  owner.sourceSearch = EMPTY_SOURCE_SEARCH;
  owner.compatibleOnly = false;
  owner.quickFilters = NO_QUICK_FILTERS;
  owner.quickMenu = null;
  owner.pickerOpen = false;
  owner.sourcePage = new SourcePage();
  owner.bingeHeld = reason ?? true;
  owner.sourceListMode = "held";
  if (keepPlaying) {
    // Next can be pressed during playback. Keep its controls and focus, and make the guidance
    // visible above the active player without covering its controls.
    const note = document.createElement("p");
    note.setAttribute("role", "status");
    note.className = "pl-source-note";
    note.textContent = owner.protectionHeld ? PROTECTED_SOURCE_NOTE : "This torrent does not identify a playable file. Go back and choose another source.";
    player.appendChild(note);
    setTimeout(() => note.remove(), 5000);
    render();
    return;
  }
  const choices = [{ action: "live-alternative" }, { action: "play-stream" }];
  renderFocusing(...choices);
  if (hostEl && !tvFocusOn()) restoreControlFocus(hostEl, null, choices);
  if (!owner.protectionHeld) announceOnPage(owner.torrentRejected ? TORRENT_FILE_NOTE :
    qualityHeld(rankedFiltered(shownReleases())) ? QUALITY_HELD_NOTE : heldNote(owner));
}

/** The next episode is no longer held: its note leaves the page, and the read-out a screen reader could still
 *  find goes with it. */
function liftBingeHold(s: DetailState): void {
  if (!s.bingeHeld) return;
  s.bingeHeld = false;
  clearPageStatus();
}

// A polite status region kept outside the page's markup, which every draw replaces: a note set here is read out once,
// as a change (a region that arrives with its text already in it is commonly skipped), and never again on a redraw.
let pageStatus: HTMLElement | null = null;
let pageStatusTimer: ReturnType<typeof setTimeout> | null = null;

/** How long after the region is emptied its text is set, so even the same note twice is read as a change. */
const PAGE_STATUS_DELAY_MS = 100;

/** Read `message` out through the page's status region. */
function announceOnPage(message: string): void {
  clearPageStatus();
  const owner = state;
  const region = pageStatus?.isConnected ? pageStatus : addPageStatus();
  pageStatusTimer = setTimeout(() => {
    pageStatusTimer = null;
    if (state === owner && owner?.sourcesCurrent?.()) region.textContent = message;
  }, PAGE_STATUS_DELAY_MS);
}

function addPageStatus(): HTMLElement {
  const region = document.createElement("div");
  region.setAttribute("role", "status");
  region.setAttribute("aria-live", "polite");
  Object.assign(region.style, {
    position: "absolute",
    width: "1px",
    height: "1px",
    overflow: "hidden",
    clipPath: "inset(50%)",
    whiteSpace: "nowrap",
  });
  document.body.appendChild(region);
  pageStatus = region;
  return region;
}

/** Empty the page's status region, and drop a read-out still waiting for its beat. */
function clearPageStatus(): void {
  if (pageStatusTimer !== null) clearTimeout(pageStatusTimer);
  pageStatusTimer = null;
  if (pageStatus) pageStatus.textContent = "";
}

function removePageStatus(): void {
  clearPageStatus();
  pageStatus?.remove();
  pageStatus = null;
}

/** Open the next episode (the player's Next Episode action and its end of episode). Mirrors
 *  openEpisode's state setup; prepared sources start it in the same turn, keeping the press's gesture. */
async function playEpisodeById(run: EpisodeRun | undefined, episode: Video | "choose", owner: DetailState, token: number, admitted: () => boolean,
  watched: (() => WatchedSource | null) | null, action: "next" | "drawer" | "sources" | "retry", exact?: () => boolean,
  cold?: () => ColdSource | null, retry?: EpisodeRetry): Promise<void> {
  const fromDrawer = action === "drawer";
  const selected = () => state === owner && token === currentPlayToken() && admitted();
  if (!owner.meta || !selected()) return;
  if (fromDrawer && (episode === "choose" || !owner.meta.videos?.includes(episode) ||
      owner.liveEpisodes.has(episode) || !episodeHasAired(episode))) return;
  const choose = async () => {
    closePlayer();
    await closeEpisode();
    if (state === owner && hostEl) {
      restoreControlFocus(hostEl, null, [{ action: "open-episode" }]);
      announceOnPage("Choose the next episode from the list.");
    }
  };
  const pending = run?.pending;
  const superseded = pending?.token === token && owner.streamsLoading && pending.target === owner.openEpisode ? pending : null;
  const previous = superseded?.from ?? owner.openEpisode;
  if (episode === "choose" || !previous || (!fromDrawer && !exact?.())) return choose();
  if (superseded?.target === episode) return;
  if (superseded) owner.loading?.cancel();
  if (superseded && owner.preparing?.episodeId === superseded.target.id) {
    owner.preparing.request.cancel();
    owner.preparing = null;
  }
  if (run && (fromDrawer || action === "next")) {
    const settings = sourceRules(getSettings()), quality = getSettings().preferredQuality;
    const checks = captureSourceChecks();
    const request: EpisodeRequest = {
      current: () => selected() && run.current() && owner.openEpisode === previous &&
        !!owner.sourcesCurrent?.() && (!!owner.listingCurrent?.() || !!owner.mountedSource?.()) && !owner.streamsLoading &&
        settings === sourceRules(getSettings()) && quality === getSettings().preferredQuality && checks() && !!exact?.(),
      start: () => { void playEpisodeById(run, episode, owner, token, admitted, watched, action, exact, cold); },
    };
    run.pending = { token, from: previous, target: episode, request };
    if (fromDrawer) run.pressed = undefined;
    // Hold the request before it can consume an already prepared listing.
    if (networkOffline() && run.keep?.()) return;
  }
  // Retire a pending lookup and its backup wave on a policy change. The drawer
  // is a deliberate selection and always retains the unfiltered episode list.
  const labels = fromDrawer || owner.mix || !previous.season ? undefined : owner.labels;
  const current = () => selected() && (!exact || exact()) && (!labels || (labels.current() && !!owner.chartCurrent?.()));
  const withdrawn = () => owner.openEpisode === episode && selected() && !current();
  const anchor = watched && (() => fromDrawer || action === "retry" || nextEpisode(previous) === episode ? watched() : null);
  owner.openEpisode = episode;
  owner.sourceListMode = null;
  owner.sourceFilter = null;
  owner.pickerOpen = false;
  owner.pickerTier = null;
  liftBingeHold(owner);
  resetListSession(owner);
  // Every Next can fall back to the picker, including a rejected automatic match.
  if (action === "next" || action === "sources") owner.choosingNext = episode;
  if (action === "sources") owner.sourceListMode = "viewer";
  // The loader clears the old episode's choices and draws the pending state synchronously.
  if (action === "retry" || !usePreparedStreams(owner, episode, action === "next" ? anchor ?? undefined : undefined)) {
    const loaded = action === "retry" ? await loadStreams(owner.type, episode.id, current, anchor ?? undefined, true) :
      await loadEpisodeStreams(owner, episode.id, current, anchor ?? (() => null));
    if (withdrawn()) return choose();
    if (!loaded) return;
  }
  // Closing or replacing the player cancels autoplay even when the episode page stayed open.
  if (withdrawn()) return choose();
  if (owner.openEpisode !== episode || !sourcesCurrent(owner)) return;
  if (!current() || !owner.listingCurrent?.()) {
    if (!owner.streamsLoading) render();
    return;
  }
  if (action === "sources") {
    // Consume the same prepared listing as Play next, but never rank for autoplay,
    // retry an empty result, resolve a file or open media on the viewer's behalf.
    closePlayer();
    if (owner.openEpisode !== episode || !sourcesCurrent(owner) || !exact?.()) return;
    const controls = [{ action: "play-stream" }, { action: "refresh-sources" }];
    renderFocusing(...controls);
    if (hostEl && !tvFocusOn()) restoreControlFocus(hostEl, null, controls);
    announceOnPage(owner.groups.some(group => group.streams.length)
      ? `Choose a source for S${episode.season}E${episode.episode}.` : "No sources found. Refresh sources to try again.");
    return;
  }
  // Dispatch the watched row before ranking the full manual list, in the same gesture on a warm hit.
  // A refresh or a held choice has already drawn the appropriate page and focus.
  const groups = owner.groups;
  const starting = playNextPick(owner, anchor, current, action, run, cold, retry);
  if (state === owner && owner.openEpisode === episode && owner.groups === groups && !owner.bingeHeld) render();
  await starting;
  if (withdrawn()) return choose();
}

function bestNow() {
  // Keep the release order at the press, then recheck live verdicts when picking.
  const snapshot = releases();
  return watchPick(playableGroups(filteredGroups(), snapshot), releases(), true);
}

function offerCinemaIntro(owner: DetailState, stream: Stream): boolean {
  const host = hostEl, meta = owner.meta, visit = owner.cinemaCurrent;
  if (!host || !meta || !visit || owner.privatePlayback || owner.link || owner.openEpisode || owner.liveChannel ||
      owner.mix || !cinemaFilm(meta) || isSchedule(stream as Parameters<typeof isSchedule>[0]) ||
      hasArchive(stream) || declaresProtection(stream) || document.hidden || isPlayerOpen() ||
      desktop.nativePlaybackOwned() || document.pictureInPictureElement || dismissBadges || host.querySelector(".trailer-overlay")) return false;
  const prefs = cinemaPreferences();
  if (!prefs?.choices.enabled || cwPosition(owner.id) !== 0) return false;
  const profile = activeProfile();
  if (profile.kids || profile.restricted || profile.id !== prefs.id || profile.nativeBinding !== prefs.binding) return false;
  const guidance = () => prefs.choices.ratings ? owner.advisories?.cinemaGuidance() : undefined;
  const originalGuide = guidance();
  const cards = cinemaCards(meta, prefs.choices, owner.ratings?.imdb, originalGuide);
  const trailer = prefs.choices.trailer ? cinemaTrailer(meta, owner.trailerUrl, userTrailerLang(getSettings().audioLang)) : undefined;
  if (!cards.length && !trailer) return false;
  if (!cards.length) cards.push({ title: "Before the film", lines: ["Preview the trailer for up to 15 seconds without sound."] });

  // Stop the same pending provider reads as immediate Watch. Do not open any file, request
  // subtitles, probe a trailer or let a later reply silently substitute another release.
  if (!claimListing(owner)) return true;
  const action = ++detailActionToken, token = currentPlayToken(), groups = owner.groups;
  const idle = desktop.captureIdlePlayback();
  const group = groups.find(row => row.streams.includes(stream));
  const identity = () => {
    const settings = getSettings();
    return JSON.stringify([group?.transportUrl, stream.url, stream.infoHash, stream.fileIdx, stream.sources,
      stream.behaviorHints, stream.title, stream.name, stream.description, stream.externalUrl, stream.ytId,
      sourceRules(settings), settings.preferredQuality, settings.trailerLanguage]);
  };
  const original = identity();
  const current = () => state === owner && host === hostEl && host.isConnected && owner.meta === meta &&
    action === detailActionToken && token === currentPlayToken() && !isPlayerOpen() && idle() &&
    !document.pictureInPictureElement && !owner.privatePlayback && !owner.openEpisode && !owner.link &&
    !owner.torrentCheck && !owner.streamsLoading && owner.groups === groups && !!group?.streams.includes(stream) &&
    owner.id === meta.id && owner.type === meta.type && visit() && !!owner.listingCurrent?.() && prefs.current() &&
    cwPosition(owner.id) === 0 && cinemaFilm(meta) && !isSchedule(stream as Parameters<typeof isSchedule>[0]) &&
    !hasArchive(stream) && !declaresProtection(stream) && original === identity() && guidance() === originalGuide && (!trailer || trailer === owner.trailerUrl);
  // Keep the original release. Its delivery may expire even when the ranking has not changed.
  let url: URL | undefined;
  try { if (stream.url) url = new URL(stream.url); } catch { /* Deferred resolution uses the normal player checks. */ }
  const expired = () => !!url && sourceExpired(url);
  const offerRefresh = () => {
    host.querySelector<HTMLElement>('[data-action="refresh-sources"]')?.focus({ preventScroll: true });
    announceOnPage("This link expired. Refresh sources to try again.");
  };
  if (!current()) return true;
  if (expired()) { offerRefresh(); return true; }
  owner.cancelIntro = showCinemaIntro(cards, trailer, () => current() && !expired(), result => {
    owner.cancelIntro = undefined;
    if (!current()) return;
    if (expired() && !document.hidden) { offerRefresh(); return; }
    if (result === "retire") return;
    // The regular player's Back action remembers the focused launcher when it opens.
    host.querySelector<HTMLElement>('[data-action="play-best"]')?.focus({ preventScroll: true });
    if (result === "back") return;
    if (bestNow() !== stream || !current() || expired()) {
      renderFocusing({ action: "play-best" });
      return;
    }
    owner.startedFromIntro = true;
    // Skip must enter the regular player synchronously while the browser gesture is live.
    void playStream(stream, "best");
  });
  return true;
}

async function playBest(): Promise<boolean> {
  if (!state) return true;
  const owner = state, request = owner.loading;
  const choice = request && owner.streamsLoading && allowAutomaticPlayback() ? resumeChoice(owner) : undefined;
  const preferred = choice && resumeProvider(choice.key);
  if (request && choice && preferred && !owner.groups.some(group => preferred(group.transportUrl))) {
    // A quick preview may belong to a different installation. Reuse this listing
    // and honour only a press that still belongs to this title and viewer.
    const action = ++detailActionToken, token = currentPlayToken(), route = location.hash;
    await request.promise;
    if (state !== owner || owner.streamsLoading || owner.listingCurrent !== request.current || !request.current() ||
        action !== detailActionToken || token !== currentPlayToken() || location.hash !== route ||
        document.hidden || isPlayerOpen() || desktop.nativePlaybackOwned() || !allowAutomaticPlayback() || resumeChoice(owner)?.key !== choice.key) return true;
  }
  const top = bestNow();
  if (!top) render(); // A newly enabled check may have retired the displayed choice.
  else if (!offerCinemaIntro(state, top)) await playStream(top, "best");
  return true;
}

async function playVariant(node: HTMLElement): Promise<boolean> {
  if (!state || !hostEl?.contains(node)) return true;
  const tier = node.dataset.tier;
  const index = Number(node.dataset.index);
  const selected = state.renderedVariants?.[index];
  if (!tier || tier !== state.pickerTier || !selected) return true;
  const shown = shownReleases();
  const variants = variantOptions(rankedFiltered(shown), tier, shown, getSettings().preferKeywords, state.renderedFocus?.variant);
  if (variants[index]?.stream === selected) await playStream(selected);
  else render(); // A changed filter must never substitute another release under the same button.
  return true;
}

async function playStreamRow(node: HTMLElement, reviewed?: ShortlistRow): Promise<boolean> {
  const snapshot = state?.renderedSources;
  if (!state || !snapshot || !hostEl?.contains(node) || (node as HTMLButtonElement).disabled) return true;
  // An open list can outlive an order or settings change. Require a fresh press after the redraw.
  if (node.dataset.alternative === "true" && !alternativesCurrent(state, snapshot)) {
    render();
    return true;
  }
  // A transport base can occur more than once. Resolve the exact displayed group and row,
  // then confirm the same stream still occupies that position under today's saved filters.
  const slot = reviewed ? snapshot.visible.indexOf(reviewed.group) : Number(node.dataset.group);
  const index = reviewed ? reviewed.index : Number(node.dataset.index);
  const selected = snapshot.visible[slot];
  const stream = selected?.streams[index];
  if (!stream || (reviewed ? stream !== reviewed.stream : selected.base !== node.dataset.base)) return true;
  const [current] = displayedGroups(shownReleases(), state.sourceSearch, slot);
  if (current?.base !== selected.base || current.streams[index] !== stream) {
    render();
    return true;
  }
  if (reviewed) {
    // Recheck the exact row from scratch on the final gesture. A newly filtered file,
    // ambiguous installation or changed release must never inherit an old acceptance.
    const memory = releases(), groups = filteredGroups();
    const providers = state.groups.filter(group => group.transportUrl === selected.base);
    const admitted = providers.length === 1 && providers[0].streams.includes(stream) &&
      groups.some(group => group.transportUrl === selected.base && group.streams.includes(stream)) &&
      shortlistIndex(state.measured).collect({
        groups: [{ ...selected, streams: [stream] }], settings: getSettings(),
        episode: state.openEpisode, watch: watchPick(playableGroups(groups, memory), memory),
        allowed: row => privateSource(row) && memory.verdict(row) !== "dead",
      }).rows.length === 1;
    if (!admitted || !snapshot.shortlist?.current()) { render(); return true; }
  }
  await playStream(stream);
  return true;
}

async function playTrailer(): Promise<boolean> {
  if (!state?.meta) return true;
  state.trailerFinished = true;
  state.trailerPreview?.dispose();
  state.trailerPreview = undefined;
  // PRIMARY: the backend full trailer (progressive mp4 via trailer.vortx.tv), played in the web player -
  // the same /yt resolver path the native apps use, so web stays consistent. It is NOT HLS, so play() hands
  // it straight to the <video> element (no hls.js). No CW item / subtitles: a trailer must not record
  // Continue Watching progress or pull subtitle tracks.
  if (state.trailerUrl) {
    const owner = state, meta = state.meta;
    const id = trailerYouTubeID(meta), lang = userTrailerLang(getSettings().audioLang);
    const trailerChoice = id ? { id, current: () => state === owner && owner.meta === meta &&
      !owner.metadata.signal.aborted && !!owner.sourcesCurrent?.() && !owner.privatePlayback && !owner.openEpisode &&
      !owner.liveChannel && !activeProfile().kids && !activeProfile().restricted && !desktop.nativePlaybackOwned() &&
      trailerYouTubeID(meta) === id && lang === userTrailerLang(getSettings().audioLang) } : undefined;
    await play(state.trailerUrl, `${meta.name} · Trailer`, trailerChoice ? { trailer: true, trailerChoice } : { trailer: true });
    return true;
  }
  // FALLBACK: the YouTube iframe embed, when the backend has no trailer but the meta carries a YouTube id.
  const id = trailerYouTubeID(state.meta);
  if (id) openTrailer(id);
  return true;
}

function chartAction(action: string, node: HTMLElement): boolean {
  if (!state?.meta?.videos || !hostEl?.contains(node) || !state.chartCurrent?.() || state.openEpisode ||
      isPlayerOpen() || hostEl.querySelector(".trailer-overlay")) return true;
  const chart = state.episodeChart;
  if (action === "season-chart") {
    const { id, ambiguousEpisodes, prefix } = state;
    state.episodeChart = chart ? undefined : new SeasonChart(state.meta.videos.filter(v => !ambiguousEpisodes?.has(v.id)),
      state.liveEpisodes, state.selectedSeason ?? 0, ids => completedEpisodeIds(id, ids, prefix?.accepts));
    renderFocusing({ action: "season-chart" });
    return true;
  }
  const root = node.closest<HTMLElement>(".episode-chart");
  if (!chart || !root || node.hasAttribute("disabled")) return true;
  const { season, page, episode } = node.dataset;
  if (action === "chart-page" && page !== undefined && chart.move(Number(page), season === undefined ? undefined : Number(season))) {
    root.innerHTML = chart.html(getSettings().spoilerSafe !== false);
    restoreControlFocus(root, null, [season === undefined ? { action, page } : { action, page, season }]);
  } else if (action === "chart-jump") {
    const video = chart.target(Number(season), Number(episode));
    if (video) return selectSeason(node, video);
  }
  return true;
}

function selectSeason(node: HTMLElement, target?: Video): boolean {
  if (!state) return true;
  const raw = target ? String(target.season) : node.dataset.season;
  if (raw === undefined) return true;
  // Use the card list's own order, including incomplete neighbours, never episode number
  // arithmetic. A chart jump only seats focus. The ordinary reveal and source actions follow.
  const season = Number(raw);
  const index = target ? episodesForSeason(state.meta?.videos ?? [], season).indexOf(target) : -1;
  if (target && index < 0) return true;
  state.episodeChart = undefined;
  if (target) state.revealAll = true; // Chart pages use the full admitted list, including hidden entries.
  state.episodeNavigation = target
    ? { query: "", page: Math.floor(index / EPISODES_PER_PAGE), order: "episode", chartPick: target } : undefined;
  state.selectedSeason = season;
  render();
  if (target && hostEl) {
    const card = hostEl.querySelector<HTMLElement>('.episode[aria-current="true"]');
    card?.focus({ preventScroll: true });
    card?.scrollIntoView({ block: "nearest", inline: "nearest" });
  }
  return true;
}

async function openEpisode(node: HTMLElement): Promise<boolean> {
  if (!state?.meta) return true;
  const videoId = node.dataset.videoId;
  if (!videoId) return true;
  const episode = state.meta.videos?.find((v) => v.id === videoId);
  if (!episode) return true;
  return showEpisode(episode);
}

async function showEpisode(episode: Video, privately = false): Promise<boolean> {
  if (!state?.meta || (privately && !privateAvailable({ ...state, openEpisode: episode }))) return true;
  cancelLookups(state);
  state.episodeChart = undefined;
  state.numbering?.close();
  // Drop search and preview state. On Back, find this exact row again in the displayed order.
  const order = state.episodeNavigation?.order;
  state.episodeNavigation = order && !privately ? { order, query: "", page: 0 } : undefined;
  state.selectedSeason = episode.season ?? 0;
  state.openEpisode = episode;
  state.editingLabels = false;
  state.revealAll = false;
  state.sourceListMode = null;
  state.sourceFilter = null;
  state.pickerOpen = false;
  state.pickerTier = null;
  liftBingeHold(state);
  resetListSession(state);
  if (privately) state.privatePlayback = {};
  const owner = state;
  const loading = loadStreams(owner.type, episode.id);
  if (!privately && owner.loading && owner.openEpisode === episode) {
    owner.episodePress = streamReqToken;
    owner.confirmPress = undefined;
    const address = globalThis.location?.hash;
    if (owner.type === "series" && owner.meta?.id === owner.id && owner.meta.type === owner.type &&
        !owner.fromQueue && !owner.mix && !owner.searchBound && !owner.onDemand && !owner.link &&
        !owner.episodeChoice && !owner.liveChannel && !owner.privatePlayback && !owner.incompleteEpisodes &&
        !owner.ambiguousEpisodes?.has(episode.id) && !owner.liveEpisodes.has(episode) &&
        episodeHasAired(episode) && !activeProfile().kids && address === hashFor({ name: "detail", type: owner.type, id: owner.id })) {
      const { confirmed } = captureProgressAdmission(undefined, true);
      if (confirmed) owner.confirmPress = { token: streamReqToken, current: () => globalThis.location?.hash === address && confirmed() };
    }
  }
  await loading;
  return true;
}

async function closeEpisode(back = false): Promise<boolean> {
  if (!state) return true;
  if (back && state.openEpisode && state.episodeNavigation && !state.privatePlayback) {
    state.episodeNavigation.returning = state.openEpisode;
    state.selectedSeason = state.openEpisode.season ?? 0;
  }
  cancelLookups(state);
  streamReqToken++; // do not publish the closed episode's in-flight sources onto the series page
  state.openEpisode = null;
  state.mix = undefined;
  state.groups = [];
  state.streamsLoading = false;
  liftBingeHold(state);
  state.sourcePage = new SourcePage();
  state.sourceListMode = null;
  state.sourceFilter = null;
  state.pickerOpen = false;
  state.pickerTier = null;
  resetListSession(state);
  render();
  return true;
}
