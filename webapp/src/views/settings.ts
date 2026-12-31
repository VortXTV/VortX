import { networkUse, setNetworkMode, watchNetworkUse } from "../lib/networkUse";
import { actionOf, escapeHtml } from "../lib/dom";
import { currentOfflineHost, offlineStatus, offlineSupported, refreshOfflineStatus } from "../lib/offlineStorage";
import { STYLE, TINTS, chooseBadgeStyle, readTints, type BadgeSettings } from "../lib/sourceBadgeSettings";
import { badgePackEditor, packSettings } from "../lib/sourceBadges";
import { badgeEditorButton, badgeEditorPanel, wireBadgeEditor } from "./sourceBadgeEditor";
import { sourceMarks, onMarkChange } from "../lib/sourceMarks";
import { badgeStyleControls, badgeColours, blockHeldActivation, markControls, wireMarkControls } from "./sourceBadgeControls";
import { themeControls, wireThemeControls } from "./themeControls";
import { hiddenPicksPanel, wireHiddenPicks } from "./hiddenPicks";
import { historyPanel, wireHistoryPanel } from "./historyPanel";
import { serviceHealthControls, wireServiceHealth } from "./serviceHealth";
import { currentSession, signOut, accountSyncStatus, retryAccountSync } from "../lib/account";
import { sessionOwner } from "../lib/vault";
import { previewEditor } from "../lib/hostedPreview";
import { playbackChoices, previewDelays, previewDensities } from "../lib/playbackChoices";
import { badSourceAutoRetrySetting } from "../lib/badSourceAutoRetry";
import { sourcePreferenceEditor } from "../lib/sourcePreferences";
import { sourceFilterMemory } from "../lib/sourceQuickFilterMemory";
import { exportBackup, hasWatchClockWarning, importBackup } from "../lib/store";
import { webReleaseMemory } from "../lib/usenetReleaseMemory";
import {
  profiles,
  activeProfileId,
  activeProfile,
  isOwnerProfile,
  setActiveProfile,
  addProfile,
  updateProfileMeta,
  deleteProfile,
  hasNativeProfiles,
  PROFILE_AVATARS,
} from "../lib/profiles";
import {
  ACCENTS,
  SUB_COLORS,
  getSettings,
  onBrowserPermissionsChange,
  updateSettings,
  TEXT_MIN,
  TEXT_MAX,
  TEXT_STEP,
  SUB_MIN,
  SUB_MAX,
  SUB_STEP,
  canonSubMode,
  canonSafety,
  canonSubFont,
  canonSubColor,
  canonSubEdge,
  canonSubBrightness,
  canonTrailerLanguage,
  canonTrailerOrder,
  SUB_BRIGHTNESS_IDS,
  canonMinResolution,
  canonSourceSort,
  type Settings,
  type SubtitleLook,
  type SubtitlesMode,
  type Performance,
  type SubtitleFont,
  type SubtitleColor,
  type SubtitleEdge,
  type SubtitleBrightness,
  type SourceType,
} from "../lib/settings";
import { TIMING_COPY } from "../lib/subtitleTimingContract";
import { AUTO_SKIP_CHOICES, parseAutoSkipDelay, type AutoSkipKinds } from "../lib/autoSkip";
import { upNextSettings, upNextLabels, type UpNextField } from "../lib/upNext";
import { postPlaySetting } from "../lib/postPlay";
import { autoSkipKindSetting, INTRO_PROMPT_LIMIT } from "../lib/autoSkipKinds";
import { episodeChoices, type EpisodeChoices } from "../lib/episodeChoices";
import { episodeButtons, episodeFailure, episodeHint, episodeKinds, episodeNames, episodeToggle } from "./episodeOptions";
import { ALERT_CAPS, episodeAlertSettings } from "../lib/episodeAlerts";
import { playerPosterSetting, viewerLocal } from "../lib/viewerLocal";
import { cinemaPreferences } from "../lib/cinemaIntro";
import { regionalLanguages, trackEditor, trackPlan } from "../lib/trackPreferences";
import { advisoryPreferences, categories, durations, kinds, observeAdvisoryViewer } from "../lib/contentAdvisories";
import { STILL_WATCHING_EPISODE_CHOICES, parseStillWatchingEpisodes } from "../lib/stillWatching";
import { controllerSettingDescription, type GlyphFamily } from "../lib/gamepad";
import { connectedControllerFamily } from "../lib/controllerInput";
import { markFocus, restoreFocus } from "../lib/focusKeep";
import { isDesktop } from "../lib/desktop";
import { wirePlayerEditors } from "../lib/playerActions";
import { wireShortcutEditor } from "./playbackShortcuts";
import { hiddenRecommendations } from "../lib/hiddenRecommendations";
import { wireSettingsSearch } from "./settingsSearch";
import { webReleaseInfo } from "./webReleaseInfo";
import webPackage from "../../package.json" with { type: "json" };
import { soundControls } from "./soundSettings";
import { copyButton, copyPanel, wireProfileCopy } from "./profileCopy";
import type { Addon } from "../lib/types";
import { wirePlaybackCheck } from "../lib/playbackCheck";
import { viewLayoutEditor } from "../lib/viewLayout";
import { simpleControls, simplePreview, viewRows, wireViewLayout } from "./viewLayout";
import { sectionEditor } from "./settingsOrder";
import { playbackSample } from "../lib/playbackSample";
import { captionEditor, captionRows, focusCaptionControl, sample, watchCaptionNames, wireCaptionPreview } from "../lib/captionStyle";
import {
  HOLD_SPEED_CHOICES,
  TIME_LABEL_COPY,
  holdPill,
  parseHoldSpeed,
  parseTimeLabelMode,
  type TimeLabelMode,
} from "../lib/playerTimeLabel";

// The Settings screen: the web twin of the Apple Settings Form, built section-for-section to match the
// app (Account, Metadata, Playback, Notifications, Streams, Usenet, Appearance, Audio & Subtitles, Subtitle
// Style, Backup, About). The four app sections a serverless browser tab cannot honour - Streaming Server,
// Advanced (mpv) options, audio-output device routing, Dolby-Vision/HDR tone-map - and Profiles (a
// separate subsystem) are intentionally omitted. Theme, text size, performance, and subtitle style apply
// LIVE via lib/settings (CSS-variable overrides); the Streams knobs feed lib/streamRanking's filters.

const LANGS: { code: string; name: string }[] = [
  { code: "", name: "Default" },
  { code: "en", name: "English" },
  { code: "es", name: "Spanish" },
  { code: "fr", name: "French" },
  { code: "de", name: "German" },
  { code: "it", name: "Italian" },
  { code: "pt", name: "Portuguese" },
  { code: "ru", name: "Russian" },
  { code: "ja", name: "Japanese" },
  { code: "ko", name: "Korean" },
  { code: "zh", name: "Chinese" },
  { code: "hi", name: "Hindi" },
  { code: "ar", name: "Arabic" },
];

const SKIP_STEPS = [10, 15, 30];
const MAX_QUALITY_OPTS: { v: number; l: string }[] = [
  { v: 0, l: "Unlimited" },
  { v: 2160, l: "4K" },
  { v: 1080, l: "1080p" },
  { v: 720, l: "720p" },
];
// The apps' Minimum quality choices; a source that states no quality is always kept by this floor.
const MIN_QUALITY_OPTS: { v: number; l: string }[] = [
  { v: 0, l: "Off" },
  { v: 720, l: "720p" },
  { v: 1080, l: "1080p" },
  { v: 2160, l: "4K" },
];
const SOURCE_SORT_OPTS: { v: string; l: string }[] = [
  { v: "addon", l: "Add-on" },
  { v: "best", l: "Best" },
  { v: "size", l: "Size" },
  { v: "seeders", l: "Seeders" },
];
const MAX_SIZE_OPTS: { v: number; l: string }[] = [
  { v: 0, l: "Unlimited" },
  { v: 5, l: "5 GB" },
  { v: 15, l: "15 GB" },
  { v: 40, l: "40 GB" },
];
const SUB_SIZES: { v: number; l: string }[] = [
  { v: 0.85, l: "Small" },
  { v: 1.0, l: "Medium" },
  { v: 1.25, l: "Large" },
  { v: 1.5, l: "Huge" },
];
const SOURCE_LABELS: Record<SourceType, { name: string; sub: string }> = {
  debrid: { name: "Debrid", sub: "Real-Debrid, AllDebrid, Premiumize, TorBox" },
  usenet: { name: "Usenet", sub: "NZB / Usenet sources" },
  torrent: { name: "Torrent", sub: "BitTorrent info-hash streams" },
  direct: { name: "Direct", sub: "Plain HTTP/HTTPS streams from add-ons" },
};

function isKnownSourceType(value: unknown): value is SourceType {
  return typeof value === "string" && Object.prototype.hasOwnProperty.call(SOURCE_LABELS, value);
}

let host: HTMLElement | null = null;
let logoutNotice = "";
let releasesNotice = "";
let captions: ReturnType<typeof captionEditor>;
let previews: ReturnType<typeof previewEditor>;
let previewSettings: ReturnType<typeof playbackChoices>;
let nextEditor: ReturnType<typeof upNextSettings> = null;
let endEditor: ReturnType<typeof postPlaySetting> = null;
let retryEditor: ReturnType<typeof badSourceAutoRetrySetting> = null;
let cinemaEditor: ReturnType<typeof cinemaPreferences>;
let advisoryEditor: ReturnType<typeof advisoryPreferences>;
let closeFilmSettings: (() => void) | undefined;
let viewControls: ReturnType<typeof wireViewLayout> | undefined;
let refreshSettingsSearch: ReturnType<typeof wireSettingsSearch>;
let alertEditor: ReturnType<typeof episodeAlertSettings> = null;
let posters: ReturnType<typeof playerPosterSetting>;
let skipEditor: ReturnType<typeof autoSkipKindSetting> = null;
let episodeEditor: EpisodeChoices | null = null;
let sourceEditor: ReturnType<typeof sourcePreferenceEditor> = null;
let filterMemory: ReturnType<typeof sourceFilterMemory> = null;
let markEditor: ReturnType<typeof sourceMarks> = null;
let badgePanel: ReturnType<typeof wireBadgeEditor>;
let checkTheme: ReturnType<typeof wireThemeControls>;
let diagnostic: ReturnType<typeof playbackSample>;
let closeHiddenPicks: (() => void) | undefined;
let playbackCheck: ReturnType<typeof wirePlaybackCheck>;
let closeHistory: (() => void) | undefined;
let closeCaptionNames: (() => void) | undefined;
let closeProfileCopy: (() => void) | undefined;
let closeNetworkUse: (() => void) | undefined;
let closeServiceHealth: (() => void) | undefined;
let installed: Addon[] = [];

if (typeof window !== "undefined") {
  window.addEventListener("vortx:theme-refreshed", () => checkTheme?.());
  window.addEventListener("storage", event => {
    checkFilmSettings();
    if (event.key?.startsWith("vortx.web.theme-colours.")) checkTheme?.(event.key);
    if (event.key?.startsWith("vortx.web.source-badges.")) badgePanel?.current();
  });
}

function permissionSwitches(s: Settings) {
  return {
    "toggle-online-skip": s.onlineSkipSuggestions,
    "toggle-autoplay": s.autoplayTrailers && s.trailerAutoplayAllowed,
    "toggle-trailer-sound": s.trailerAutoplaySound,
  };
}

function refreshPermissionSwitches(next: Settings): void {
  if (!host) return;
  for (const [action, checked] of Object.entries(permissionSwitches(next))) {
    const button = host.querySelector<HTMLElement>(`[data-action="${action}"]`);
    button?.setAttribute("aria-checked", String(checked));
    button?.classList.toggle("on", checked);
  }
}

onBrowserPermissionsChange(refreshPermissionSwitches);

onMarkChange(() => {
  badgePanel?.current();
  const panel = host?.querySelector<HTMLElement>("[data-mark-editor]");
  if (panel && !markEditor?.choices()) panel.textContent = "Reopen Settings to see your badges.";
});

function checkFilmSettings() {
  function remove(selector: string) {
    const section = host?.querySelector(selector)?.closest(".settings-section");
    const focused = section?.contains(document.activeElement);
    section?.remove();
    refreshSettingsSearch?.();
    if (focused) host?.querySelector<HTMLElement>("#settings-search")?.focus();
  }
  if (advisoryEditor && !advisoryEditor.current()) {
    advisoryEditor = undefined;
    remove("[data-advisory-error]");
  }
  if (cinemaEditor && !cinemaEditor.current()) {
    cinemaEditor = undefined;
    remove("[data-cinema-error]");
  }
  if (!advisoryEditor && !cinemaEditor) {
    closeFilmSettings?.();
    closeFilmSettings = undefined;
  }
}

export function disposeSettingsHistory(): void {
  previewSettings = undefined;
  posters = null;
  viewControls?.dispose();
  viewControls = undefined;
  refreshSettingsSearch = undefined;
  closeFilmSettings?.();
  closeFilmSettings = advisoryEditor = cinemaEditor = undefined;
  closeNetworkUse?.();
  closeNetworkUse = undefined;
  closeServiceHealth?.();
  closeServiceHealth = undefined;
  closeCaptionNames?.();
  closeCaptionNames = undefined;
  closeProfileCopy?.();
  closeProfileCopy = undefined;
  installed = [];
  playbackCheck?.dispose();
  playbackCheck = undefined;
  badgePanel?.dispose();
  badgePanel = undefined;
  closeHiddenPicks?.();
  closeHiddenPicks = undefined;
  closeHistory?.();
  closeHistory = undefined;
}

export function renderSettings(target: HTMLElement, addons: Addon[] = []): void {
  diagnostic?.dispose();
  const preview = badgePanel?.snapshot();
  disposeSettingsHistory();
  host = target;
  installed = addons;
  const expanded = target.querySelector<HTMLDetailsElement>(".sb-options")?.open;
  const previous = target.querySelector<HTMLInputElement>("#settings-search");
  const active = activeProfile();
  sourceEditor = sourcePreferenceEditor();
  if (sourceEditor?.id !== active.id) sourceEditor = null;
  const unavailable = active.restricted || (hasNativeProfiles() && !active.nativeBinding);
  filterMemory = unavailable ? null : sourceFilterMemory(active);
  const editor = unavailable || active.kids ? undefined : viewLayoutEditor();
  const view = editor?.id === active.id && editor.binding === active.nativeBinding ? editor : undefined;
  const previewViewer = unavailable || active.kids ? null : viewerLocal("playback-choices");
  previewSettings = previewViewer && previewViewer.id === active.id && previewViewer.binding === active.nativeBinding
    ? playbackChoices(previewViewer) : undefined;
  previews = unavailable || active.kids ? undefined : previewEditor(active.id, active.nativeBinding);
  nextEditor = unavailable || active.kids ? null : upNextSettings(active.id, active.nativeBinding);
  endEditor = unavailable || active.kids ? null : postPlaySetting(active.id, active.nativeBinding);
  retryEditor = unavailable || active.kids ? null : badSourceAutoRetrySetting(active.id, active.nativeBinding);
  cinemaEditor = unavailable || active.kids ? undefined : cinemaPreferences();
  if (cinemaEditor?.id !== active.id || cinemaEditor.binding !== active.nativeBinding) cinemaEditor = undefined;
  advisoryEditor = unavailable || active.kids ? undefined : advisoryPreferences();
  if (advisoryEditor?.id !== active.id || advisoryEditor.binding !== active.nativeBinding) advisoryEditor = undefined;
  alertEditor = unavailable || active.kids ? null : episodeAlertSettings();
  if (alertEditor?.viewer.id !== active.id || alertEditor.viewer.binding !== active.nativeBinding) alertEditor = null;
  posters = unavailable || active.kids ? null : playerPosterSetting();
  const soundViewer = unavailable || active.kids ? null : viewerLocal("night-sound");
  const sound = soundViewer && soundViewer.id === active.id && soundViewer.binding === active.nativeBinding ?
    soundControls(soundViewer, row, toggle) : undefined;
  const skipViewer = unavailable || active.kids ? null : viewerLocal("auto-skip-kinds");
  skipEditor = skipViewer && skipViewer.id === active.id && skipViewer.binding === active.nativeBinding
    ? autoSkipKindSetting(skipViewer) : null;
  episodeEditor = unavailable ? null : episodeChoices(active);
  markEditor = unavailable || active.kids ? null : sourceMarks(active);
  const badgeEditor = unavailable || active.kids ? null : badgePackEditor(active);
  const s = getSettings("permissions");
  const trackViewer = unavailable || active.kids ? null : viewerLocal("track-preferences");
  const tracks = trackViewer && trackViewer.id === active.id && trackViewer.binding === active.nativeBinding
    ? trackEditor(trackViewer) : null;
  const languages = trackPlan(s, tracks?.values);
  if (!previous || !captions?.current()) captions = captionEditor();
  else captions.refresh();
  const style = captions.preview();
  const look = packSettings(s, badgeEditor?.pack());
  target.innerHTML = `
    <div class="settings-page">
      <div class="settings-view-heading">
        <h1 class="t-screen settings-title">Settings</h1>
        ${view ? simpleControls : ""}
      </div>
      ${view ? simplePreview : ""}
      <div class="settings-search" role="search" aria-label="Settings">
        <p class="settings-identity">${unavailable ? "Profile unavailable" : `Active profile · <strong>${escapeHtml(active.name)}</strong>`}</p>
        <div class="settings-search-tools">
          <input class="field" type="search" id="settings-search" placeholder="Search settings" aria-label="Search settings"
            autocomplete="off" spellcheck="false" enterkeyhint="go" maxlength="120" />
          <button type="button" class="chip" data-settings-go disabled>Go to first</button>
          <button type="button" class="chip" data-settings-clear hidden>Clear</button>
        </div>
        <span class="settings-footer" role="status" data-settings-status></span>
        <button type="button" class="chip" data-settings-return hidden>Back to search</button>
      </div>
      ${sectionEditor}
      ${profilesSection(!unavailable && !active.kids && !!currentSession())}
      ${accountSection()}
      ${unavailable || active.kids ? "" : group("integrations", "Integrations",
        row("Trakt", "", "Read-only public comments are available on supported titles. Open Service health to check the last request or clear the public client ID.",
          "On Apple devices and Android phones, open Settings → Integrations. On Android TV, open Settings → Trakt & SIMKL. Android offers optional read-only watched badges on the owner’s Home screen.") +
        row("Trakt and SIMKL tracking", "", "This app doesn’t scrobble playback, send movie or episode ratings, or drop a series on either service. Manage linked accounts on the device where you connected them."))}
      ${metadataSection(s.mdblistKey, s.tmdbKey)}
      ${playbackSection(s.directLinksOnly, s.skipStep, s.preferredQuality, s.autoplayTrailers, s, retryEditor?.enabled, skipEditor?.values, skipEditor?.introPromptSeconds, endEditor?.enabled, upNextRows(), unavailable || active.kids ? "" : networkRow())}
      ${cinemaSection()}
      ${unavailable || active.kids || !hiddenRecommendations() ? "" : group("live-guide", "Live TV",
        row("TV guide and listings", '<a class="chip" href="#/live?edit=guide">Edit TV guide</a>',
          "Match a station, import XMLTV, adjust programme times, change logos or choose a preferred guide language."))}
      ${advisorySection()}
      ${episodeEditor ? episodeSection(episodeEditor) : ""}
      ${unavailable || active.kids ? "" : notificationsSection()}
      ${streamsSection(s)}
      ${usenetReleasesSection(!unavailable && !active.kids)}
      ${appearanceSection(s.accentID, s.background, s.textScale, s.performance, badgeEditor ? look : null, view ? viewRows(row) : "")}
      ${audioSubtitlesSection(languages.audioLang, languages.subtitleLang, s.subtitlesMode, s.subtitleAutoTiming,
        s.subOnlyPreferred, languages.audioFallbackLang, languages.subtitleFallbackLang, tracks, sound?.html)}
      ${subtitleStyleSection(style.subtitleScale, style.subtitleFont, style.subtitleColor, style.subtitleEdge, style.subBrightness,
        sample(style), captionRows(captions, row))}
      ${controllerSection(s.controllerEnabled, connectedControllerFamily())}
      ${offlineSection(!unavailable && !active.kids)}
      ${unavailable || active.kids ? "" : group("service-health", "Service health", serviceHealthControls)}
      ${unavailable || active.kids ? "" : group("hidden-titles", "Not interested", hiddenPicksPanel(),
        "Hidden titles stay out of Top Picks and More Like This for this profile on this device. Restore any of your last 100 choices here.")}
      ${unavailable || active.kids ? "" : group("history", "Watch history", historyPanel(),
        "Export available titles, episodes and progress as CSV or JSON. Imports and optional completions stay in this profile on this device. Signing out clears this account’s local copy. Imports leave Continue Watching and your account unchanged.")}
      ${backupSection()}
      ${aboutSection()}
    </div>`;
  if (expanded) target.querySelector(".sb-options")?.setAttribute("open", "");
  if (!captions.current()) {
    target.querySelector(".caption-sample")?.closest(".settings-card")?.querySelectorAll("button")
      .forEach(button => { button.disabled = true; });
  }
  wireSettings(target, tracks);
  if (target.querySelector("[data-network-status]")) {
    closeNetworkUse = watchNetworkUse(() => updateNetworkRow(target));
    updateNetworkRow(target);
  }
  sound?.wire(target);
  wireCaptionPreview(target, captions, rerender);
  closeCaptionNames = watchCaptionNames(target, captions, () => refreshSettingsSearch?.());
  if ((advisoryEditor || cinemaEditor) && typeof window !== "undefined") {
    closeFilmSettings = observeAdvisoryViewer(checkFilmSettings);
  }
  closeProfileCopy = wireProfileCopy(target, active.id, installed, rerender);
  const actionViewer = unavailable || active.kids ? null : viewerLocal("player-actions");
  wirePlayerEditors(target, isDesktop(), () => !!actionViewer && actionViewer.id === active.id &&
    actionViewer.binding === active.nativeBinding && actionViewer.current());
  const shortcutViewer = unavailable || active.kids ? null : viewerLocal("playback-shortcuts");
  wireShortcutEditor(target, shortcutViewer?.id === active.id && shortcutViewer.binding === active.nativeBinding ? shortcutViewer : null,
    isDesktop(), connectedControllerFamily, s.controllerEnabled);
  wireMarkControls(target, markEditor, look);
  checkTheme = wireThemeControls(target, active);
  closeHiddenPicks = wireHiddenPicks(target, active.id, active.nativeBinding);
  closeHistory = wireHistoryPanel(target, active.id, active.nativeBinding);
  closeServiceHealth = wireServiceHealth(target, active, accountSyncStatus);
  const owner = JSON.stringify([sessionOwner().revision, active.id, active.nativeBinding, unavailable, !!active.kids]);
  const layout = unavailable || active.kids ? null : viewerLocal("settings-order");
  if (view) viewControls = wireViewLayout(target.querySelector<HTMLElement>(".settings-page")!, view, previous,
    () => refreshSettingsSearch?.());
  refreshSettingsSearch = wireSettingsSearch(target, previous, owner, !!currentSession(), hasNativeProfiles(),
    layout?.id === active.id && layout.binding === active.nativeBinding ? layout : null, () => diagnostic?.dispose(), viewControls);
  badgePanel = wireBadgeEditor(target, badgeEditor, s, preview, rerender);
  playbackCheck = wirePlaybackCheck(target, active, isDesktop(), () => diagnostic?.dispose());
  diagnostic = playbackSample(target, active, playbackCheck?.report);
  const status = target.querySelector<HTMLElement>("[data-offline-status]");
  if (status && !unavailable && !active.kids) void refreshOfflineStatus(status);
}

// Playback can keep the page mounted after a rejected account update. Retire those controls
// immediately without repainting live edits when just the installed list changed.
if (typeof window !== "undefined") window.addEventListener("vortx:addons-changed", () => {
  if (host?.querySelector(".caption-sample") && !captions.current()) renderSettings(host, installed);
});

function group(id: string, eyebrow: string, body: string, footer?: string): string {
  return `
    <section class="settings-section" data-section="${escapeHtml(id)}">
      <div class="settings-heading">
        <span class="settings-eyebrow t-eyebrow">${escapeHtml(eyebrow)}</span>
        <span class="settings-scope" data-section-pin hidden>Pinned</span>
      </div>
      <div class="surface-card settings-card">${body}</div>
      ${footer ? `<p class="settings-footer">${escapeHtml(footer)}</p>` : ""}
    </section>`;
}

/** A labelled settings row. `sub` is the description under the label; `note` is one more line below it. */
function row(label: string, control: string, sub?: string, note?: string, publicLabel = label): string {
  return `
    <div class="settings-row">
      <div class="settings-row-label" data-setting-label="${escapeHtml(publicLabel)}">
        <span>${escapeHtml(label)}</span>
        ${sub ? `<span class="settings-row-sub">${escapeHtml(sub)}</span>` : ""}${note ? `<span class="settings-row-sub">${escapeHtml(note)}</span>` : ""}
      </div>
      <div class="settings-row-control">${control}</div>
    </div>`;
}

function episodeSection(editor: EpisodeChoices): string {
  const choices = editor.invalid ? "" : episodeKinds.map(kind =>
    row(episodeNames[kind] + " episodes", episodeButtons(editor, kind))).join("");
  const reset = editor.hasEdits ? row("Clear episode choices",
    '<button type="button" class="chip" data-action="reset-episode-choices" aria-expanded="false">Reset</button>' +
    '<span data-episode-reset hidden><button type="button" class="chip" data-action="cancel-episode-reset">Cancel</button>' +
    '<button type="button" class="chip" data-action="confirm-episode-reset">Clear all labels and filters</button></span>',
    "Removes this profile’s labels and filters for all series on this device. Watch history stays unchanged.") : "";
  const error = editor.invalid ? "Saved episode choices could not be read. Reset to start again." : "";
  return group("episode-choices", "Episode choices", choices + reset + '<div role="status" data-episode-notice>' + error + "</div>", episodeHint);
}

function profilesSection(canManageAccount: boolean): string {
  const list = profiles();
  const activeId = activeProfileId();
  const native = hasNativeProfiles();
  // The roster may be retained while the account is blocked. Its first id is a
  // storage fallback. Keep cached names and avatars hidden until a viewer is available.
  const blocked = native && !list.some(p => p.nativeBinding && !p.restricted);
  const chips = list.map((p, index) => {
    const unavailable = p.restricted || (native && !p.nativeBinding);
    const selected = !unavailable && p.id === activeId;
    const name = blocked || (native && !p.nativeBinding) ? `Profile ${index + 1}` : p.name;
    return `<button class="profile-chip${selected ? " selected" : ""}" data-action="switch-profile" data-id="${escapeHtml(p.id)}"
        aria-pressed="${selected}"${unavailable ? ' disabled aria-disabled="true"' : ""}>
      <span class="profile-avatar" aria-hidden="true">${unavailable ? "🔒" : escapeHtml(p.avatar)}</span>
      <span class="profile-name">${escapeHtml(name)}${unavailable ? '<small class="profile-state">Unavailable</small>' : ""}</span>
      ${selected ? '<span aria-hidden="true">✓</span>' : ""}
    </button>`;
  }).join("");
  const add = hasNativeProfiles() ? "" : `<button class="profile-chip profile-add" data-action="add-profile" aria-label="Add a profile"><span class="profile-avatar" aria-hidden="true">+</span><span class="profile-name">Add</span></button>`;

  const active = activeProfile();
  const avatars = PROFILE_AVATARS.map(
    (a) =>
      `<button class="avatar-swatch${a === active.avatar ? " selected" : ""}" data-action="set-avatar" data-avatar="${a}" aria-pressed="${a === active.avatar}" aria-label="Avatar ${a}">${a}</button>`,
  ).join("");
  const editor = `
    <div class="profile-editor">
      ${row("Name", `<input class="field" id="profile-name" data-text-input="profile-name" value="${escapeHtml(active.name)}" maxlength="24" autocomplete="off" aria-label="Profile name" />`)}
      <div class="settings-row avatar-row">
        <div class="settings-row-label" data-setting-label="Avatar"><span>Avatar</span></div>
        <div class="avatar-swatches" role="group" aria-label="Avatar">${avatars}</div>
      </div>
      ${isOwnerProfile(active.id) ? "" : row("", `<button class="chip chip-danger" data-action="delete-profile" data-id="${escapeHtml(active.id)}">Delete this profile</button>`, undefined, undefined, "Delete this profile")}
    </div>`;

  const copy = !native && canManageAccount ? row("Copy preferences to a new profile", copyButton,
    "Preview your appearance, Home layout and catalogue choices on this device.") + copyPanel : "";
  const manage = canManageAccount ? row("Manage account profiles",
    '<a class="chip" href="https://vortx.tv/dashboard#profiles-list" target="_blank" rel="noopener noreferrer" aria-label="Open dashboard to manage account profiles in a new tab">Open dashboard</a>',
    "If prompted, sign in to the same account and scroll to Profiles on the dashboard.") : "";
  return group(
    "profiles", "Profiles",
    `<div class="profile-row" role="group" aria-label="Switch profile">${chips}${add}</div>${copy}${hasNativeProfiles() ? "" : editor}${manage}`,
    hasNativeProfiles() ? "Open Profiles in the VortX app to add, rename or remove a profile. PIN-protected, Kids and pending profiles cannot be opened here."
      : "Profiles you add here stay on this browser. Each has its own look, languages, Library and Continue Watching. To manage account profiles, open Profiles in the VortX app.",
  );
}

function accountSection(): string {
  const acct = currentSession()?.account;
  if (acct) {
    const who = escapeHtml(acct.username || acct.email || "Signed in");
    const sub = acct.email && acct.username ? escapeHtml(acct.email) : undefined;
    const body = row(who, `<div class="settings-actions">
      <button class="chip" data-action="account-sync">Sync now</button>
      <button class="chip" data-action="account-signout">Sign out</button>
    </div>`, sub, undefined, "Sync now and sign out") +
      `<p class="settings-footer" data-account-sync-status aria-live="polite">${accountSyncMessage()}</p>`;
    return group("account", "Account", body, "Your account data is end to end encrypted.");
  }
  const body = `<a class="btn-primary settings-signin" href="#/login">Sign in to VortX</a><p data-logout-status role="status">${escapeHtml(logoutNotice)}</p>`;
  return group(
    "account", "Account",
    body,
    "Sign in to sync your library, add-ons, and settings across every VortX device (end to end encrypted). You can keep using the web app signed out, stored only on this device.",
  );
}

function accountSyncMessage(): string {
  const status = accountSyncStatus();
  if (status.upgradeRequired) return "Update VortX to continue syncing. Your unsaved changes are retained on this browser.";
  if (status.reconnectRequired) return "Sign out and sign in again to continue syncing. Changes queued on this browser are retained.";
  if (status.unavailable) return "Account data couldn’t be loaded. Select Sync now to retry. Existing data is preserved.";
  if (status.empty) return "This account doesn’t have an encrypted backup yet.";
  const clockNotice = hasWatchClockWarning()
    ? "Some watch history is dated in the future. Check the date and time on your devices. Progress may appear out of order."
    : "";
  if (status.projectionPending) return "Account update received. Supported browser data updates automatically; some native data or profile protections still require VortX." +
    (clockNotice ? " " + clockNotice : "");
  if (clockNotice) return clockNotice;
  if (hasNativeProfiles()) return "Account updates apply automatically. Account Watchlist, trailer autoplay, direct-only links and performance settings sync with durable offline retries. Browser Save is local; other native profile-setting and playback edits stay queued pending compatible sync support. Metadata API keys sync independently.";
  return status.appliedVersion === undefined ? "Checking for account updates…" : "Account updates apply automatically while this page is active.";
}

function refreshAccountSyncMessage(): void {
  const label = host?.querySelector<HTMLElement>("[data-account-sync-status]");
  if (label) label.textContent = accountSyncMessage();
}
if (typeof window !== "undefined") {
  window.addEventListener("vortx:account-sync-changed", refreshAccountSyncMessage);
  window.addEventListener("vortx:profile-changed", refreshAccountSyncMessage);
}

function metadataSection(mdblistKey: string, tmdbKey: string): string {
  const body =
    row("MDBList key", secretField("mdblist-key", "mdblist", mdblistKey, "MDBList API key")) +
    row("TMDB key", secretField("tmdb-key", "tmdb", tmdbKey, "TMDB v4 read access token"));
  return group(
    "metadata", "Metadata",
    body,
    "Add a free MDBList key (mdblist.com) for IMDb, Rotten Tomatoes, and TMDB ratings on detail pages. A TMDB key enriches posters and descriptions.",
  );
}

function previewTuning(): string {
  if (!previewSettings) return "";
  const { density, delay } = previewSettings.previews;
  const tv = document.documentElement.classList.contains("tv");
  const densityButtons = segmented(previewDensities.map(value => ({
    value, label: value[0].toUpperCase() + value.slice(1), on: value === density,
  })), "preview-density", "value", "Seek thumbnails");
  const delays = segmented(previewDelays.filter(ms => !tv || ms <= 500).map(ms => ({
    value: String(ms), label: ms === 0 ? "Instant" : ms === 1000 ? "1 s" : ms + " ms", on: ms === (tv ? Math.min(delay, 500) : delay),
  })), "preview-delay", "value", "Thumbnail delay");
  const detail = previewSettings.active.has("frames") ?
    "Local capture is off in Playback check. Off also hides server pictures." :
    "Save up to 32, 64 or 128 already played frames in memory. Off hides local and server pictures. Seek times stay visible.";
  return row("Seek thumbnails", densityButtons, detail) +
    row("Thumbnail delay", delays, "Wait for the seek position to settle before showing a picture. Applies to this profile on this device.") +
    '<div class="settings-row-sub" role="status" data-preview-status></div>';
}

function previewRow(): string {
  if (!previews) return "";
  const input = previews.enabled ? "" : `<input id="preview-server" class="field" type="url" maxlength="270"
    placeholder="https://previews.example" aria-label="Trusted preview server" aria-describedby="preview-disclosure preview-status"
    autocomplete="off" autocapitalize="none" spellcheck="false" />`;
  const control = `<div class="preview-server">
    <span class="settings-row-sub" id="preview-disclosure">When you hover over the seek bar or scrub, your server can see your IP address, IMDb ID and episode numbers. Video links, file hashes and account details stay private.</span>
    ${input}
    <button type="button" class="chip" data-action="preview-permission" aria-describedby="preview-disclosure preview-status">
      ${previews.enabled ? "Turn off previews from server" : "Allow previews for this session"}</button>
    <span class="settings-row-sub" role="status" id="preview-status">${previews.enabled
      ? "Allowed until you switch profiles, sign out, close this tab or reload."
      : "Enter a trusted HTTPS domain and optional port, without paths or credentials."}</span>
    <details class="settings-row-sub">
      <summary tabindex="0">Server setup</summary>
      <p>Allow CORS reads without cookies or redirects. Serve WebVTT (up to 256 KiB) and JPEG (up to 3 MiB) with the same base path, for example
        <code>/movie/tt1234567</code> or <code>/series/tt1234567/1/2</code>, ending in <code>.vtt</code> and <code>.jpg</code>.</p>
      <p>After WEBVTT, put <code>NOTE VORTX-EDITION-V1 EDITION JPEG</code> in its own block. Replace EDITION with the lowercase SHA-256 digest
        of <code>video:hash:size</code> using the 16-digit lowercase OpenSubtitles hash and file size in bytes. Replace JPEG with the lowercase SHA-256 digest of the image bytes.</p>
      <p>Use 2–400 consecutive cues spanning the video, with equal tiles up to 640 × 360 in row order. Each cue names its sibling image, for example
        <code>2.jpg#xywh=0,0,160,90</code>.</p>
    </details></div>`;
  return row("Preview server", control,
    "Requires browser access to matching VORTX-EDITION-V1 WebVTT and JPEG files. Otherwise the player uses local previews.");
}

/** The Playback fields the screen shows beyond the first four arguments. */
type PlaybackRowFields = Pick<Settings, "timeLabelMode" | "showClock" | "holdSpeed" | "verticalSwipes" | "trailerLanguage" | "autoSkipDelaySeconds"
  | "trailerDelay" | "trailerFraming" | "trailerFocus"
  | "trailerAutoplayAllowed" | "trailerAutoplaySound" | "trailerAutoplayOrder" | "trailerAutoplayTeasersOnly"
  | "stillWatchingPrompt" | "stillWatchingAfterEpisodes">;

function cinemaSection(): string {
  if (!cinemaEditor?.current()) return "";
  const { enabled, ratings, facts, trailer } = cinemaEditor.choices;
  return group("cinema-intro", "Cinema intro",
    row("Show a cinema intro", toggle("toggle-cinema-intro", enabled),
      "When you choose Watch on a film, show each available card for five seconds. Skip starts the film immediately. Back cancels.") +
    (enabled ? row("Ratings and guidance", toggle("cinema-ratings", ratings),
      "Show the certificate and IMDb score when available. Content advisories follow your playback settings.") +
      row("Film facts", toggle("cinema-facts", facts), "Show the release year and running time.") +
      row("Offer a trailer preview", toggle("cinema-trailer", trailer),
        "Choose Preview during the intro to watch up to 15 seconds without sound. Trailers never start on their own.") : "") +
    '<p role="status" class="settings-footer" data-cinema-error></p>',
    "Only on this device. Resume, private playback, shared links and individual source choices skip the intro.");
}

function advisorySection(): string {
  if (!advisoryEditor?.current()) return "";
  const { enabled, seconds, hidden } = advisoryEditor.choices;
  const duration = segmented(durations.map(value => ({
    value: String(value), label: value ? value + "s" : "Details only", on: seconds === value,
  })), "advisory-seconds", "seconds", "Time on screen");
  const names = kinds.map(key => row(categories[key], toggle("advisory-category", !hidden.includes(key),
    false, categories[key], key))).join("");
  return group("advisories", "Content advisories", row("Show content advisories",
    toggle("toggle-advisories", enabled, false, "Show content advisories"),
    "See supplied categories and severity on details and when playback starts. Create a personal guide on a film, series or episode page.") +
    (enabled ? row("Time on screen", duration, "Spoilers stay hidden during playback. Reveal them on the detail page.") + names : "") +
    '<p role="status" class="settings-footer" data-advisory-error></p>',
    "Guides stay on this device. Coverage varies and may be incomplete. Age ratings are separate.");
}

function upNextRows(): string {
  if (!nextEditor) return "";
  const { values } = nextEditor;
  const hints: Partial<Record<UpNextField, string>> = {
    autoplay: "Continue at the end when a matching source is available. You can always play next, choose a source or watch the credits.",
    title: "Spoiler-safe mode keeps unwatched titles, descriptions and artwork hidden.",
    countdown: "Hide the seconds and keep the autoplay notice and Watch credits button.",
    compact: "Use less space for the preview and keep every action.",
  };
  return (Object.keys(upNextLabels) as UpNextField[]).map(field => {
    const name = upNextLabels[field];
    return row(name, toggle("up-next", values[field], false, name, field), hints[field]);
  }).join("") + '<p role="status" class="settings-footer" data-up-next-error></p>';
}

function networkRow(): string {
  const { mode } = networkUse();
  const choices = segmented([
    { value: "usual", label: "Off", on: mode === "usual" },
    { value: "metered", label: "Metered", on: mode === "metered" },
    { value: "always", label: "Always", on: mode === "always" },
  ], "set-network-use", "network", "Save data");
  return row("Save data", choices + '<div class="settings-footer" role="status" data-network-status></div>',
    "Pause automatic trailers only. Metered includes mobile, limited and unknown connections.",
    "Continue Watching, next episode preloading and trailers you start still work on Wi-Fi and mobile data.");
}

function updateNetworkRow(target: HTMLElement) {
  const { mode, cost, saving } = networkUse();
  const label = {
    unknown: "Network cost unknown", offline: "Offline", limited: "Limited connection",
    metered: "Metered or mobile connection", unmetered: "No data limit reported",
  }[cost];
  const status = target.querySelector<HTMLElement>("[data-network-status]");
  if (status) status.textContent = label + (saving ? ". Automatic trailers paused." : ". Usual settings apply.");
  for (const option of target.querySelectorAll<HTMLElement>('[data-action="set-network-use"]')) {
    const selected = option.dataset.network === mode;
    option.classList.toggle("selected", selected);
    option.setAttribute("aria-pressed", String(selected));
  }
}

function playbackSection(
  directLinksOnly: boolean,
  skipStep: number,
  preferredQuality: number,
  autoplay: boolean,
  player: PlaybackRowFields & Pick<Settings, "onlineSkipSuggestions" | "spoilerSafe">,
  badSourceAutoRetry?: boolean,
  skipKinds?: AutoSkipKinds,
  introPromptSeconds?: number,
  postPlay?: boolean,
  nextRows = "",
  network = "",
): string {
  const quality = segmented(
    [
      { value: "0", label: "Auto", on: preferredQuality === 0 },
      { value: "2160", label: "4K", on: preferredQuality === 2160 },
      { value: "1080", label: "1080p", on: preferredQuality === 1080 },
      { value: "720", label: "720p", on: preferredQuality === 720 },
      { value: "480", label: "480p", on: preferredQuality === 480 },
    ],
    "set-quality",
    "q",
  );
  const skip = segmented(
    SKIP_STEPS.map((n) => ({ value: String(n), label: `${n}s`, on: skipStep === n })),
    "set-skip",
    "skip",
  );
  const protect = !!activeProfile().kids || !!activeProfile().restricted;
  const body =
    row("Direct links only", toggle("toggle-direct", directLinksOnly), "Hide torrent and magnet sources; only direct and debrid links play") +
    row("Preferred quality", quality, "Auto-play the best source at or under this resolution") +
    row("Automatically retry failed sources", toggle("toggle-bad-source-auto-retry", badSourceAutoRetry === true,
      badSourceAutoRetry === undefined, "Automatically retry failed sources"),
      badSourceAutoRetry === undefined ? "Unavailable for this profile or browser." :
        "If playback fails or stalls, retry or switch to a matching source. You can always choose a source yourself.") +
    row("Suggestions after credits", toggle("toggle-post-play", postPlay === true, postPlay === undefined, "Suggestions after credits"),
      postPlay === undefined ? "Unavailable for this profile or browser." :
        "After a movie or series finale, show collection and similar titles. Uses available watch history and never starts playback.") +
    row("Spoiler-safe mode", toggle("toggle-spoiler-safe", protect || player.spoilerSafe, protect, "Spoiler-safe mode"),
      "Hide unwatched episode images, titles and summaries. Hover, move focus or tap once to reveal an episode.") +
    nextRows +
    network +
    previewTuning() +
    previewRow() +
    row("Online skip suggestions", toggle("toggle-online-skip", player.onlineSkipSuggestions, false, "Online skip suggestions"),
      "Send the IMDb ID and episode numbers to VortX for optional skip times when playback starts. Built-in chapters work without this.") +
    row("Skip step", skip, "How far the player skip controls jump") +
    (introPromptSeconds === undefined ? "" : introPromptRow(introPromptSeconds)) +
    autoSkipRow(player.autoSkipDelaySeconds) +
    (skipKinds && player.autoSkipDelaySeconds > 0 ?
      row("Auto-skip intros", toggle("toggle-auto-intros", skipKinds.intro, false, "Auto-skip intros"),
        "Turn off to keep the manual Skip button for intros.") +
      row("Auto-skip recaps", toggle("toggle-auto-recaps", skipKinds.recap, false, "Auto-skip recaps"),
        "Turn off to keep the manual Skip button for recaps.") : "") +
    stillWatchingRows(player.stillWatchingPrompt, player.stillWatchingAfterEpisodes) +
    row("Autoplay trailers", toggle("toggle-autoplay", autoplay && player.trailerAutoplayAllowed, false, "Autoplay trailers"),
      "After five seconds without input, trailers for featured titles and posters you hover over or focus on fill the screen. Move or press a key to return. On Details, the page stays visible. When connected, this also changes your account autoplay setting.") +
    row("Autoplay with sound", toggle("toggle-trailer-sound", player.trailerAutoplaySound, false, "Autoplay with sound"),
      "On Details, sound starts after five seconds without input. Elsewhere, it starts when the trailer fills the screen. A muted player or browser setting can keep it silent.") +
    row("Which trailer to play", segmented([
      { value: "any", label: "Any", on: player.trailerAutoplayOrder === "any" },
      { value: "oldest", label: "Oldest", on: player.trailerAutoplayOrder === "oldest" },
      { value: "latest", label: "Latest", on: player.trailerAutoplayOrder === "latest" },
    ], "set-trailer-order", "order", "Which trailer to play"),
    "Any lets VortX choose. For publication dates, add a TMDB key in Metadata. Undated previews keep their listed order.") +
    row("Teasers only", toggle("toggle-trailer-teasers", player.trailerAutoplayTeasersOnly, false, "Teasers only"),
      "Autoplay TMDB trailers with the word 'Teaser' in the title. Add a TMDB key in Metadata. If none match, the artwork stays visible. The Trailer button still plays the full trailer.") +
    trailerPresentationRows(player) +
    trailerLanguageRow(player.trailerLanguage) +
    playerTimeRows(player) +
    row("Player controls",
      '<button type="button" class="chip" data-action="player-controls" aria-expanded="false">Customize</button>' +
      '<button type="button" class="chip" data-action="native-player-controls" aria-expanded="false" hidden>Native player</button>',
      "Choose which actions appear on the player and move the rest to More.") +
    '<div class="pa-editor" data-player-editor hidden></div>' +
    row("Playback shortcuts",
      '<button type="button" class="chip" data-action="playback-shortcuts" aria-label="Customize playback shortcuts" aria-controls="playback-shortcuts" aria-expanded="false">Customize</button>' +
      '<button type="button" class="chip" data-action="native-shortcuts" aria-label="Native player shortcuts" aria-controls="playback-shortcuts" aria-expanded="false" hidden>Native player</button>',
      protect ? "Unavailable for this profile." : "Choose what a short or long press does during playback.") +
    '<div id="playback-shortcuts" class="pa-editor" role="group" aria-label="Playback shortcuts" hidden></div>' +
    row("Device playback check",
      '<button type="button" class="chip" data-action="playback-check" aria-expanded="false" aria-controls="playback-check">Run check</button>',
      "Review display and format hints. Choose or undo local player changes. No downloads or reports.") +
    '<div id="playback-check" class="pa-editor" role="group" aria-label="Device playback check" hidden></div>' +
    row("Video playback test",
      '<button type="button" class="chip" data-action="playback-sample" aria-describedby="playback-sample-status">Test video</button>' +
      '<button type="button" class="chip" data-action="restart-sample" hidden>Restart</button>',
      "Play a silent four-second H.264 clip on this device. Nothing goes into watch history.",
      protect ? undefined : "During playback, choose Record a problem in the player controls or More. Mark a fault, then stop to review the timing on this device.") +
    '<div id="playback-sample-screen"></div><p class="settings-footer" id="playback-sample-status" role="status"></p>';
  return group("playback", "Playback", body);
}

/** The player controls rows: the time label beside the progress bar, the clock and the hold speed. These stay on
 *  this device (the apps keep the same values under vortx.player.*). */
function playerTimeRows(player: Pick<Settings, "timeLabelMode" | "showClock" | "holdSpeed" | "verticalSwipes">): string {
  const modes: { value: TimeLabelMode; label: string }[] = [
    { value: "total", label: TIME_LABEL_COPY.MODE_TOTAL },
    { value: "remaining", label: TIME_LABEL_COPY.MODE_REMAINING },
    { value: "endsAt", label: TIME_LABEL_COPY.MODE_ENDS_AT },
  ];
  const mode = segmented(
    modes.map((m) => ({ value: m.value, label: m.label, on: player.timeLabelMode === m.value })),
    "set-time-label",
    "mode",
  );
  const speed = segmented(
    HOLD_SPEED_CHOICES.map((choice) => ({ value: String(choice), label: holdPill(choice).text, on: player.holdSpeed === choice })),
    "set-hold-speed",
    "speed",
  );
  return (
    row(TIME_LABEL_COPY.SETTING_TIME_LABEL, mode, TIME_LABEL_COPY.SETTING_TIME_LABEL_DESCRIPTION) +
    row(TIME_LABEL_COPY.SETTING_CLOCK, toggle("toggle-player-clock", player.showClock), TIME_LABEL_COPY.SETTING_CLOCK_DESCRIPTION) +
    row(TIME_LABEL_COPY.SETTING_HOLD_SPEED, speed, TIME_LABEL_COPY.SETTING_HOLD_SPEED_DESCRIPTION + " Hold H on a keyboard for the same effect.") +
    row("Swipe to change volume", toggle("toggle-vertical-swipes", player.verticalSwipes),
      "Swipe up or down on the right half of the picture. Some browsers require the device volume buttons.")
  );
}

function promptValue(seconds: number): string {
  return (seconds < 0 ? "−" : seconds > 0 ? "+" : "") + Math.abs(seconds) + "s";
}

function promptPreview(seconds: number): string {
  return `With auto-skip off, an intro at 0:30 shows the button at 0:${30 + seconds}.`;
}

function introPromptRow(seconds: number): string {
  const name = "Skip Intro prompt";
  return row(name, `
    <div class="intro-prompt-controls" role="group" aria-label="${name}">
      <div class="stepper">
        <button type="button" class="stepper-btn" data-action="set-intro-prompt" data-dir="-1" aria-label="Show Skip Intro one second earlier"
          aria-describedby="intro-prompt-preview" aria-disabled="${seconds <= -INTRO_PROMPT_LIMIT}">−</button>
        <span class="stepper-value" id="intro-prompt-value">${promptValue(seconds)}</span>
        <button type="button" class="stepper-btn" data-action="set-intro-prompt" data-dir="1" aria-label="Show Skip Intro one second later"
          aria-describedby="intro-prompt-preview" aria-disabled="${seconds >= INTRO_PROMPT_LIMIT}">+</button>
      </div>
      <button type="button" class="chip" data-action="set-intro-prompt" data-dir="0" aria-label="Reset Skip Intro timing">Reset</button>
      <span id="intro-prompt-preview" role="status" aria-atomic="true">${promptPreview(seconds)}</span>
    </div>`, "Show the button up to 10 seconds earlier or later. It always jumps to the end of the intro. Auto-skip keeps its own timing.");
}

/** The apps' automatic skip row: Off, or the seconds of real playback before a known intro, recap, preview or
 *  credits segment is skipped. */
function autoSkipRow(delay: number | undefined): string {
  const name = "Auto-skip intro, recap & credits";
  const choices = segmented(
    AUTO_SKIP_CHOICES.map((n) => ({ value: String(n), label: n === 0 ? "Off" : `${n}s`, on: delay === n })),
    "set-auto-skip",
    "delay",
    name,
  );
  return row(name, choices,
    "Waits for this much playback in a known segment, then skips it. Pausing and buffering do not count down. Off keeps the Skip button.");
}

/** The apps' "Still watching prompt" switch, and while it is on, how many episodes in a row before it asks. */
function stillWatchingRows(on: boolean, afterEpisodes: number): string {
  const prompt = row("Still watching prompt", toggle("toggle-still-watching", on, false, "Still watching prompt"),
    "Pauses and asks if you are still watching after a long idle stretch or many auto-played episodes. Turn off to keep playing.");
  if (!on) return prompt;
  const countName = "Ask after this many episodes";
  const counts = segmented(
    STILL_WATCHING_EPISODE_CHOICES.map((n) => ({ value: String(n), label: String(n), on: afterEpisodes === n })),
    "set-still-watching-after",
    "episodes",
    countName,
  );
  return prompt + row(countName, counts,
    "Counts episodes that started by themselves, one after another. Any press, click or key starts the count again.");
}

function trailerPresentationRows(player: PlaybackRowFields): string {
  return row("Trailer delay", segmented([0, 1, 3, 5, 10].map(seconds => ({
    value: String(seconds), label: seconds ? seconds + "s" : "Auto", on: player.trailerDelay === seconds,
  })), "set-trailer-delay", "delay", "Trailer delay"),
  "Wait before starting a featured preview on this device. Auto waits half a second.") +
    row("Trailer framing", segmented([
      { value: "fit", label: "Fit", on: player.trailerFraming === "fit" },
      { value: "fill", label: "Fill", on: player.trailerFraming === "fill" },
      { value: "zoom", label: "Zoom", on: player.trailerFraming === "zoom" },
    ], "set-trailer-framing", "framing", "Trailer framing"),
    "Fit shows the entire picture. Fill and Zoom crop the preview. Expand shows the whole trailer without restarting it.") +
    row("Trailer focal point", segmented(["center", "top", "bottom", "left", "right"].map(value => ({
      value, label: value === "center" ? "Centre" : value[0].toUpperCase() + value.slice(1), on: player.trailerFocus === value,
    })), "set-trailer-focus", "focus", "Trailer focal point"), "Keep this part of a cropped preview in view.");
}

/** The apps' Trailer language row. Automatic (empty) follows the audio language, then the browser's language. */
function trailerLanguageRow(code: string | undefined): string {
  const options = LANGS.map((l) => {
    const label = l.code === "" ? "Automatic" : l.name;
    return `<option value="${escapeHtml(l.code)}"${l.code === (code ?? "") ? " selected" : ""}>${escapeHtml(label)}</option>`;
  }).join("");
  const select = `<select class="settings-select" id="trailer-lang" data-select="trailer-lang" aria-label="Trailer language">${options}</select>`;
  return row("Trailer language", select, "Automatic follows your audio language, then your browser's language.");
}

function notificationsSection(): string {
  const master = "New episode alerts";
  if (!alertEditor) return group("notifications", "Notifications", row(master, toggle("toggle-alerts", false, true, master),
    "Reminders need an active profile and access to local storage."));
  const { value, browser } = alertEditor;
  const cap = "Daily alert limit";
  const quiet = "Quiet hours";
  const step = (action: string, name: string, n: number) => {
    const time = String(n).padStart(2, "0") + ":00";
    return row(name, `<div class="stepper" role="group" aria-label="${name}">
      <button class="stepper-btn" data-action="${action}" data-dir="-1" aria-label="${name} earlier, currently ${time}">−</button>
      <span class="stepper-value" aria-live="polite">${time}</span>
      <button class="stepper-btn" data-action="${action}" data-dir="1" aria-label="${name} later, currently ${time}">+</button>
    </div>`);
  };
  const controls = value.enabled ? row(cap, segmented(ALERT_CAPS.map(n => ({
    value: String(n), label: n ? String(n) : "No limit", on: value.cap === n,
  })), "alert-cap", "cap", cap), "Resets at local midnight.") +
    row(quiet, toggle("alert-quiet", value.quiet, false, quiet), "Skip alerts during these hours in local time.") +
    (value.quiet ? step("alert-from", "Quiet from", value.from) + step("alert-until", "Quiet until", value.until) : "") : "";
  return group("notifications", "Notifications",
    row(master, toggle("toggle-alerts", value.enabled, false, master),
      "Choose Episode alerts on a series page or set in-app release reminders in Library’s Upcoming calendar.",
      value.enabled ? "Turning this off clears your series and calendar reminders." : undefined) +
    controls + '<p class="settings-footer" role="status" data-alert-status></p>',
    browser ? "While VortX is open and visible, reminders appear in VortX or as private browser notifications if you allow them. Turning this on may ask for permission."
      : "Reminders appear in VortX only while it’s open and visible. All-day calendar reminders use 09:00 local time.");
}

/** One-tap quality presets: each bundles several Streams knobs. "Custom" = none match exactly. */
const QUALITY_PRESETS: Record<"best" | "balanced" | "fast", Partial<Settings>> = {
  best: { preferredQuality: 0, maxQuality: 0, maxFileSizeGB: 0, instantOnly: false, hideDeadTorrents: true, safetyFilter: "balanced" },
  balanced: { preferredQuality: 1080, maxQuality: 1080, maxFileSizeGB: 15, instantOnly: false, hideDeadTorrents: true, safetyFilter: "balanced" },
  fast: { preferredQuality: 720, maxQuality: 720, maxFileSizeGB: 5, instantOnly: true, hideDeadTorrents: true, safetyFilter: "balanced" },
};

/** Which quality preset the current settings exactly match, or null (Custom). */
function presetOf(s: Settings): keyof typeof QUALITY_PRESETS | null {
  for (const [name, p] of Object.entries(QUALITY_PRESETS) as [keyof typeof QUALITY_PRESETS, Partial<Settings>][]) {
    if ((Object.keys(p) as (keyof Settings)[]).every((k) => s[k] === p[k])) return name;
  }
  return null;
}

function streamsSection(s: Settings): string {
  const preset = presetOf(s);
  const presetSeg = segmented(
    [
      { value: "best", label: "Best", on: preset === "best" },
      { value: "balanced", label: "Balanced", on: preset === "balanced" },
      { value: "fast", label: "Fast", on: preset === "fast" },
    ],
    "set-preset",
    "preset",
  );
  const safety = segmented(
    [
      { value: "off", label: "Off", on: s.safetyFilter === "off" },
      { value: "balanced", label: "Balanced", on: s.safetyFilter === "balanced" },
      { value: "strict", label: "Strict", on: s.safetyFilter === "strict" },
    ],
    "set-safety",
    "safety",
  );
  const maxQ = segmented(
    MAX_QUALITY_OPTS.map((o) => ({ value: String(o.v), label: o.l, on: s.maxQuality === o.v })),
    "set-maxq",
    "mq",
  );
  const maxS = segmented(
    MAX_SIZE_OPTS.map((o) => ({ value: String(o.v), label: o.l, on: s.maxFileSizeGB === o.v })),
    "set-maxsize",
    "ms",
  );
  const minQ = segmented(
    MIN_QUALITY_OPTS.map((o) => ({ value: String(o.v), label: o.l, on: s.minResolution === o.v })),
    "set-minq",
    "minq",
  );
  const sort = segmented(
    SOURCE_SORT_OPTS.map((o) => ({ value: o.v, label: o.l, on: s.defaultSourceSort === o.v })),
    "set-source-sort",
    "sort",
  );
  // In pattern mode the examples show a pattern, so the field says how it will be read.
  const patterns = s.keywordsAreRegex;
  // While signed in the account decides how the synced words read, so the switch shows its choice and is locked.
  const patternsFollowAccount = currentSession() !== null;
  const body =
    row("Quality preset", presetSeg, preset === null ? "Custom" : undefined) +
    row("Look up sources on focus", toggle("toggle-focus-lookup", !!sourceEditor?.values.lookUpOnFocus, !sourceEditor),
      "Pausing on a movie can ask an installed metadata add-on for movie details. Source requests start when you open it. Nothing plays automatically.") +
    row("Use add-on ranking order", toggle("toggle-addon-order", s.useAddonOrder)) +
    reorderList(s.sourceOrder) +
    row("Safety filter", safety) +
    row("Hide words", textField("hide-words", "hide", s.hideWords, patterns ? "cam|telesync" : "cam, ts, hdcam", "Hide words"),
      (patterns ? "Use one pattern per field. " : "Separate terms with commas. ") +
      "Any Hide match removes a source, even if it matches Require.") +
    row("Require words", textField("require-words", "require", s.requireWords, patterns ? "2160p|4k" : "remux, 2160p", "Require words"),
      (patterns ? "An invalid pattern is ignored. " : "Any one required term is enough. ") +
      "Both fields check the source name, title, description and filename.") +
    row("Match words as patterns", toggle("toggle-keyword-patterns", s.keywordsAreRegex, patternsFollowAccount),
      "Read Hide words and Require words as one pattern each, not a comma list. A pattern that does not work hides nothing.",
      patternsFollowAccount ? "Follows your VortX account, so your words mean the same on every device. Change it in the VortX app." : undefined) +
    row("Prefer words", textField("prefer-words", "prefer", s.preferKeywords, "remux, imax", "Prefer words"),
      "Watch and Best rank matching sources higher within their type. Add-on keeps the original order. Sources are never hidden by this preference.") +
    row("Instant sources only", toggle("toggle-instant", s.instantOnly),
      "Includes web links and links an add-on marks as instant. A link alone cannot confirm what is cached in your account.") +
    row("Hide dead torrents", toggle("toggle-dead", s.hideDeadTorrents)) +
    row("HDR sources only", toggle("toggle-hdr", s.hdrOnly)) +
    row("Hide AV1 sources", toggle("toggle-av1", s.hideAV1)) +
    row("Max quality", maxQ) +
    row("Minimum quality", minQ, "Hides sources that say they are below this. Sources that do not say are kept.") +
    row("Hide sources without a stated quality", toggle("toggle-unknown-quality", s.hideUnknownResolution)) +
    row("Hide sources without a stated file size", toggle("toggle-unknown-size", !!sourceEditor?.values.hideUnknownSize, !sourceEditor),
      "Keep only sources with a readable size in MB or GB, including MiB and GiB.") +
    row("Hide sources without a stated audio language", toggle("toggle-unknown-audio", !!sourceEditor?.values.hideUnknownAudio, !sourceEditor),
      "Keep recognized audio language labels. A subtitle or a multi-language label alone does not count.") +
    row("Automatic quality check", toggle("toggle-auto-quality", !!sourceEditor?.values.guardAutoQuality, !sourceEditor),
      "Skip recognized SD and cinema copies on Watch, Resume, Next and automatic retries. You can still pick them in Sources or Quality.") +
    row("Only my audio language", toggle("toggle-my-audio", s.preferredAudioOnly),
      "Hides a release that clearly has one other audio language. Several languages or none stated pass this check.") +
    row("Max file size", maxS) +
    row("Sort sources by", sort, "Each title starts in this order. A sort chosen on the title lasts for that visit.") +
    row("Remember filters", toggle("toggle-remember-filters", !!filterMemory?.enabled, !filterMemory),
      "Keep Range and Codec for this profile on this device. Turn off to clear both.") +
    row("Compact source rows", toggle("toggle-compact-rows", s.compactLabels),
      "Show each source's quality pills and size without the full release name.") +
    row("Show source explanations", toggle("toggle-source-explanations", s.showSourceExplanations),
      "Show ranking reasons and filter tips on this browser.");
  return group(
    "streams", "Streams",
    body,
    "Use add-on ranking order to keep each provider’s sequence in the underlying list. Your default sort controls how Sources opens. Best always shows VortX’s ranking. Filters apply to every source list. When signed in, source priority and torrent / Usenet filters are shared across profiles. Torrents are shown here but cannot play in the browser. Prefer words, minimum and stated quality, audio language, sort and compact rows stay on this browser. Match words as patterns follows your account while you are signed in.",
  );
}

// Fictional fields only. The preview lives in the mounted controls and never edits an add-on.
const usenetExample = [
  { label: "Provider", text: "Example News" },
  { label: "Title", text: "The Quiet Observatory" },
  { label: "Description", text: "1080p WEB · 2.4 GB" },
];

function usenetPreview(): string {
  const fields = segmented(usenetExample.map(({ label }) => ({ label, value: label, on: true })),
    "usenet-preview", "field", "Fields in the Usenet example");
  const text = escapeHtml(usenetExample.map(field => field.text).join(" · "));
  return row("Indexer quota and connections", "",
    "This browser receives direct Usenet links from add-ons. Check your provider for quota, reset time and connection limits.",
    "If you hit a limit, wait for the reset or reduce simultaneous connections in the add-on. Retry only the affected provider.") +
    row("Format preview", `<div class="usenet-example">${fields}<p data-usenet-example role="status">${text}</p></div>`,
      "Choose which fields to include in this example. Your source labels stay unchanged.");
}

function usenetReleasesSection(showPreview: boolean): string {
  const remembered = webReleaseMemory.rememberedCount();
  if (remembered > 0) releasesNotice = "";
  const forget = `<button class="chip" data-action="forget-usenet-releases"${remembered ? "" : " disabled"}>Forget remembered releases</button>`;
  const body =
    (showPreview ? usenetPreview() : "") +
    row("Remembered releases", forget, remembered === 1 ? "1 link" : `${remembered} links`) +
    `<p class="settings-footer" role="status">${escapeHtml(releasesNotice)}</p>`;
  return group(
    "usenet", "Usenet",
    body,
    "For this profile, this browser remembers add-on usenet links that could not be loaded twice for 30 days, and links that played for 14 days. Missing ones are listed last and marked Unavailable, and played ones are marked Played fine.",
  );
}

function appearanceSection(accentID: string, background: string, textScale: number, performance: Performance, badges: Settings | null, display: string): string {
  const { lightweightBrowsing, ambientEffects } = getSettings();
  const swatches = ACCENTS.map(
    (a) =>
      `<button class="swatch${a.id === accentID ? " selected" : ""}" style="--sw:${a.base}" data-action="set-accent" aria-pressed="${a.id === accentID}" data-accent="${a.id}" title="${a.label}" aria-label="${a.label}"></button>`,
  ).join("");
  const bg = segmented([
    { value: "warm", label: "Warm", on: background === "warm" },
    { value: "oled", label: "OLED Black", on: background === "oled" },
  ], "set-bg", "bg");
  const perf = segmented(
    [
      { value: "auto", label: "Auto", on: performance === "auto" },
      { value: "full", label: "Full", on: performance === "full" },
      { value: "reduced", label: "Reduced", on: performance === "reduced" },
    ],
    "set-perf",
    "perf",
  );
  const body =
    row("Import theme", themeControls, "Choose a VortX theme file up to 64 KB. This browser uses only the accent and background colours. Custom styles and layout are ignored.") +
    row("Accent", `<div class="swatches">${swatches}</div>`) +
    (badges ? '<div data-badge-preferences>' +
      row("Badge style", badgeStyleControls(badges), "Choose Tinted to customise each colour.") +
      badgeColours(badges) +
      row("Custom source badges", badgeEditorButton, "Choose details, reorder them or import a layout. Custom layouts keep style and colour edits on this device.") +
      badgeEditorPanel + '</div>' : row("Custom source badges", "", "Unavailable for this profile or browser.")) +
    row("Personal source badges", markControls(markEditor, badges ?? getSettings()),
      "Choose a detail for each symbol. Badges only label matching sources and leave playback and list order unchanged.") +
    row("Background", bg) + display +
    (posters ? row("Player poster orientation", segmented([
      { value: "auto", label: "Auto", on: posters.value === "auto" },
      { value: "portrait", label: "Portrait", on: posters.value === "portrait" },
      { value: "landscape", label: "Landscape", on: posters.value === "landscape" },
    ], "player-posters", "posters", "Player poster orientation") + '<span role="status" data-poster-status></span>',
    "Auto follows your synced poster style when available. Episodes always use wide thumbnails.") : "") +
    row("App text size", stepper("text-size", Math.round(textScale * 100), textScale <= TEXT_MIN + 0.001, textScale >= TEXT_MAX - 0.001, "text")) +
    row("Performance", perf, "Reduced trims animations for low-power devices") +
    row("Lightweight browsing", toggle("toggle-lightweight", lightweightBrowsing, false, "Lightweight browsing"),
      "On this device, load smaller artwork where available, wait for rows to settle and turn off automatic spotlight rotation and blur.") +
    row("Ambient effects", segmented([
      { value: "system", label: "System", on: ambientEffects === "system" },
      { value: "always", label: "Always", on: ambientEffects === "always" },
      { value: "off", label: "Off", on: ambientEffects === "off" },
    ], "set-ambient", "ambient", "Ambient effects"),
    "System dims the backdrop and stops decorative motion on battery when supported. Reduced motion and lightweight browsing take priority.");
  return group("appearance", "Appearance", body, "Accent, background, text size, and performance apply across the whole app instantly.");
}

function audioSubtitlesSection(
  audioLang: string,
  subtitleLang: string,
  mode: SubtitlesMode,
  autoTiming: boolean,
  onlyPreferred: boolean,
  audioFallback = "",
  subtitleFallback = "",
  tracks?: ReturnType<typeof trackEditor>,
  sound = "",
): string {
  // Order and ids follow TrackPreferences.ForcedPolicy (off / forced / always). "Always" is what the webapp
  // used to call "on".
  const subMode = segmented([
    { value: "off", label: "Off", on: mode === "off" },
    { value: "forced", label: "Forced", on: mode === "forced" },
    { value: "always", label: "Always", on: mode === "always" },
  ], "subtitles-mode", "mode");
  const extra = tracks ? tracks.values : null;
  const options = (id: string, name: string, selected: string, choices: string[][]) =>
    `<select class="settings-select" id="${id}" aria-label="${name}" data-select="${id}">${choices.map(([value, label]) =>
      `<option value="${value}"${value === selected ? " selected" : ""}>${label}</option>`).join("")}</select>`;
  const body =
    row("Audio language", langSelect("audio-lang", audioLang, "Original", "Audio language", !!extra),
      "Original follows a marked original track or title language. Otherwise the source chooses.") +
    row("Backup audio language", langSelect("audio-fallback", audioFallback, "None", "Backup audio language", !!extra)) +
    sound +
    row("Subtitle language", langSelect("subtitle-lang", subtitleLang, "None", "Subtitle language", !!extra)) +
    row("Backup subtitle language", langSelect("subtitle-fallback", subtitleFallback, "None", "Backup subtitle language", !!extra)) +
    row("Subtitles", subMode) +
    (extra ?
      row("SDH captions", options("caption-sdh", "SDH captions", extra.sdh,
        [["auto", "Auto"], ["prefer", "Prefer"], ["avoid", "Avoid"]]),
        "Prefer or avoid captions with sound descriptions when the language matches. Auto keeps the source order. Caption text stays unchanged.") +
      row("Anime audio", langSelect("anime-audio", extra.animeAudio, "Use profile", "Anime audio", true),
        "Applies only to titles identified as anime. Animation alone does not count.") +
      row("Anime subtitle language", langSelect("anime-subtitle", extra.animeSubtitle, "Use profile", "Anime subtitle language", true)) +
      row("Anime subtitles", options("anime-mode", "Anime subtitles", extra.animeMode,
        [["profile", "Use profile"], ["always", "Always"], ["off", "Off"]]) + '<span role="status" data-track-status></span>',
        "Always requests full dialogue for anime, even if subtitles are usually off. Manual choices still take priority.") : "") +
    row("Only show subtitles in my languages",
      toggle("toggle-sub-only-preferred", onlyPreferred, false, "Only show subtitles in my languages"),
      "Keeps both languages, the selected track, forced captions, unlabelled tracks and your files.") +
    // Stored on this device only. The web player cannot check timing itself yet, so the extra line says
    // where the hand timing is instead (design S1 and S5).
    row(TIMING_COPY.S_NAME, toggle("toggle-sub-timing", autoTiming), TIMING_COPY.S_DESCRIPTION, TIMING_COPY.S_WEB_EXTRA);
  return group("audio", "Audio & Subtitles", body, "Choose a first language to use its backup. Regions, scripts, backups, SDH and anime choices stay with this profile on this device. Track access depends on the player.");
}

function subtitleStyleSection(
  scale: number,
  font: SubtitleFont,
  color: SubtitleColor,
  edge: SubtitleEdge,
  brightness: SubtitleBrightness,
  preview = "", controls = "",
): string {
  const fontSeg = segmented(
    [
      { value: "modern", label: "Modern", on: font === "modern" },
      { value: "classic", label: "Classic", on: font === "classic" },
    ],
    "set-sub-font",
    "font",
  );
  const colorSwatches = (Object.keys(SUB_COLORS) as SubtitleColor[])
    .map(
      (c) =>
        `<button class="swatch${c === color ? " selected" : ""}" style="--sw:${SUB_COLORS[c]}" data-action="set-sub-color" aria-pressed="${c === color}" data-color="${c}" title="${c}" aria-label="${c}"></button>`,
    )
    .join("");
  const edgeSeg = segmented(
    [
      // SubtitleStyle.backgrounds: outline only / shaded / solid box. The old web-only "Shadow" and "None"
      // had no app equivalent and could not survive a round trip.
      { value: "outline", label: "Outline", on: edge === "outline" },
      { value: "shaded", label: "Shaded", on: edge === "shaded" },
      { value: "box", label: "Box", on: edge === "box" },
    ],
    "set-sub-edge",
    "edge",
  );
  const sizeSeg = segmented(
    SUB_SIZES.map((o) => ({ value: String(o.v), label: o.l, on: Math.abs(scale - o.v) < 0.01 })),
    "set-sub-size",
    "size",
  );
  // The apps' brightness levels. It dims whichever colour is chosen, so the hue stays the same.
  const brightnessSeg = segmented(
    SUB_BRIGHTNESS_IDS.map((id) => ({ value: id, label: `${id}%`, on: brightness === id })),
    "set-sub-brightness",
    "brightness",
    "Brightness",
  );
  const body = preview +
    row("Font", fontSeg) +
    row("Size", sizeSeg) +
    row("Fine size", stepper("sub-size", Math.round(scale * 100), scale <= SUB_MIN + 0.001, scale >= SUB_MAX - 0.001, "subtitle")) +
    row("Color", `<div class="swatches">${colorSwatches}</div>`) +
    row("Brightness", brightnessSeg, "Dims the subtitle colour, which is easier on the eyes over a bright HDR picture.") +
    row("Background", edgeSeg, "Choosing a preset resets outline and background opacity to Auto.") + controls;
  return group("subtitle-style", "Subtitle Style", body, "Saved styles and extra controls apply to this profile on this device. Reset keeps quick saves and named presets. Choose a position for each orientation. Original respects authored placement. Styling works with local text tracks. Native players, casting and image subtitles may look different.");
}

/** Game controller: one device-local switch, off until turned on. The description names the buttons printed on
 *  the pad used last (the generic A and B before any pad has been used). */
function controllerSection(on: boolean, family: GlyphFamily | null): string {
  const label = "Use a game controller";
  return group("controller", "Game controller", row(label, toggle("toggle-controller", on, false, label), controllerSettingDescription(family)));
}

function offlineSection(adult: boolean): string {
  const supported = adult && offlineSupported();
  return group("offline", "Offline downloads", `
    <div class="settings-row">
      <div class="settings-row-label" data-setting-label="Video storage">
        <span>${supported ? "Video storage" : "Streaming only"}</span>
        <span class="settings-row-sub" data-offline-status role="status">${adult ? escapeHtml(offlineStatus(currentOfflineHost())) : "Offline videos require an unlocked adult profile."}</span>
      </div>
      ${supported ? '<a class="chip" href="#/offline">Manage offline videos</a>' : ""}
    </div>`,
    "Videos don’t download in the background. Local backups include settings and library data, without video files.");
}

function backupSection(): string {
  const body = `
    <div class="settings-actions">
      <button class="chip" data-action="export-backup">Export local backup</button>
      <button class="chip" data-action="select-backup">Import local backup</button>
      <input type="file" accept="application/json,.json" data-import-backup hidden />
      <a class="chip" href="https://vortx.tv/dashboard">Encrypted account backups</a>
    </div>
    <p class="settings-footer" data-backup-status role="status"></p>`;
  return group(
    "backup", "Backup & Restore",
    body,
    "Local backups cover this browser. Keep the file private because its add-on URLs can contain service keys.",
  );
}

function aboutSection(): string {
  const { version, updates } = webReleaseInfo(webPackage.version, import.meta.env?.BASE_URL, isDesktop());
  const notes = row("Web client version", `<span class="settings-row-sub">${escapeHtml(version)}</span>`) +
    row("Updates", "", updates, "Update alerts are unavailable here.") +
    row("Web release notes", "",
      "To line up captions with speech, open Subtitles, then Timing and choose “Match a line I heard”.",
      "VortX now ranks sources using your saved order for source types.");
  const body =
    (globalThis.document?.documentElement?.classList?.contains?.("tv")
      ? `<div role="group" aria-label="Web client updates and release notes" tabindex="0">${notes}</div>` : notes) +
    row("Player", `<span class="settings-row-sub">hls.js · native &lt;video&gt;</span>`) +
    row("Website", `<a class="inline-link" href="https://vortx.tv" target="_blank" rel="noopener">vortx.tv</a>`);
  return group("about", "About", body);
}

// ---- Controls -----------------------------------------------------------------------------------

/** A row of choices with one on. Each button tells a screen reader whether it is the one that is on, and `label`
 *  (the row's own name) names the group, so a choice is heard as "5s, Auto-skip intro, recap & credits". */
function segmented(opts: { value: string; label: string; on: boolean }[], action: string, dataKey: string, label?: string): string {
  const items = opts
    .map(
      (o) =>
        `<button class="seg${o.on ? " selected" : ""}" aria-pressed="${o.on ? "true" : "false"}" data-action="${escapeHtml(action)}" data-${dataKey}="${escapeHtml(o.value)}">${escapeHtml(o.label)}</button>`,
    )
    .join("");
  const name = label ? ` aria-label="${escapeHtml(label)}"` : "";
  return `<div class="segmented" role="group"${name}>${items}</div>`;
}

/** A switch. A locked one (`locked`) shows its state but cannot be pressed; its row says why. `label` gives it its
 *  own spoken name when the row's text alone is not enough for a screen reader. */
function toggle(action: string, on: boolean, locked = false, label?: string, category?: string): string {
  const name = label ? ` aria-label="${escapeHtml(label)}"` : "";
  const kind = category ? ` data-category="${escapeHtml(category)}"` : "";
  return `<button class="switch${on ? " on" : ""}" role="switch" aria-checked="${on ? "true" : "false"}"${name}${kind} data-action="${action}"${
    locked ? " disabled" : ""}><span class="switch-knob"></span></button>`;
}

/** A -/+ stepper showing a percentage. `dir` is carried on data-dir; `kind` distinguishes which value. */
function stepper(action: string, pct: number, atMin: boolean, atMax: boolean, kind: string): string {
  return `
    <div class="stepper">
      <button class="stepper-btn" data-action="${action}" data-dir="-1" ${atMin ? "disabled" : ""} aria-label="Smaller ${kind}">-</button>
      <span class="stepper-value">${pct}%</span>
      <button class="stepper-btn" data-action="${action}" data-dir="1" ${atMax ? "disabled" : ""} aria-label="Larger ${kind}">+</button>
    </div>`;
}

/** A text field. `label` names it for screen readers; it falls back to the placeholder for older rows. */
function textField(id: string, key: string, value: string, placeholder: string, label = placeholder): string {
  return `<input class="field settings-key" type="text" id="${id}" data-text-input="${key}"
    placeholder="${escapeHtml(placeholder)}" value="${escapeHtml(value)}" autocomplete="off" spellcheck="false" aria-label="${escapeHtml(label)}" />`;
}

/** A masked (password-dots) field for secrets like API keys, with a Show/Hide reveal toggle. */
function secretField(id: string, key: string, value: string, placeholder: string): string {
  return `<span class="secret-field">
    <input class="field settings-key" type="password" id="${id}" data-text-input="${key}"
      placeholder="${escapeHtml(placeholder)}" value="${escapeHtml(value)}" autocomplete="off" autocapitalize="none"
      spellcheck="false" aria-label="${escapeHtml(placeholder)}" />
    <button type="button" class="chip secret-reveal" data-action="toggle-secret" data-target="${id}" aria-label="Show or hide ${escapeHtml(placeholder)}">Show</button>
  </span>`;
}

function langSelect(id: string, value: string, defaultLabel: string, name: string, regional = false): string {
  const choices = regional ? [...LANGS, { code: "sr", name: "Serbian" }].flatMap(language => [
    language, ...regionalLanguages.filter(([code]) => code.startsWith(language.code + "-")).map(([code, name]) => ({ code, name })),
  ]) : LANGS;
  if (id === "anime-audio") choices.splice(1, 0, { code: "original", name: "Original" });
  const opts = choices.map((l) => {
    const label = l.code === "" ? defaultLabel : l.name;
    return `<option value="${l.code}"${l.code === value ? " selected" : ""}>${label}</option>`;
  }).join("");
  return `<select class="settings-select" id="${id}" aria-label="${name}" data-select="${id}">${opts}</select>`;
}

/** The source-type priority list (highest first), each row with up/down controls. */
function reorderList(order: SourceType[]): string {
  // A saved backup can contain a newer client's type or malformed data. Ignore unsupported rows in
  // this presentation only; do not rewrite the saved order or discard future-client preferences.
  const knownOrder = Array.isArray(order) ? order.filter(isKnownSourceType) : [];
  return knownOrder
    .map((type, i) => {
      const info = SOURCE_LABELS[type];
      const up = `<button class="stepper-btn" data-action="source-move" data-type="${escapeHtml(type)}" data-dir="-1" ${i === 0 ? "disabled" : ""} aria-label="Move ${info.name} up">↑</button>`;
      const down = `<button class="stepper-btn" data-action="source-move" data-type="${escapeHtml(type)}" data-dir="1" ${i === knownOrder.length - 1 ? "disabled" : ""} aria-label="Move ${info.name} down">↓</button>`;
      return row(info.name, `<div class="reorder-ctl">${up}${down}</div>`, info.sub);
    })
    .join("");
}

// ---- Interaction --------------------------------------------------------------------------------

/** Click handler for the settings controls (buttons). Returns true if it consumed the event. */
export function handleSettingsClick(target: EventTarget | null): boolean {
  const hit = actionOf(target);
  if (!hit) return false;
  const d = hit.node.dataset;
  switch (hit.action) {
    case "hide-recaps":
    case "hide-fillers":
    case "skip-recaps":
    case "skip-fillers":
    case "reset-episode-choices":
    case "cancel-episode-reset":
    case "confirm-episode-reset": {
      const edit = episodeToggle(hit.action);
      if (!episodeEditor || !host?.contains(hit.node) || hit.node.closest("[hidden]") || activeProfile().kids || activeProfile().restricted) return true;
      const controls = host.querySelector<HTMLElement>("[data-episode-reset]");
      const reset = host.querySelector<HTMLElement>('[data-action="reset-episode-choices"]');
      if (!edit && (!controls || !reset)) return true;
      if (controls && reset && (hit.action === "reset-episode-choices" || hit.action === "cancel-episode-reset")) {
        controls.hidden = hit.action === "cancel-episode-reset";
        reset.setAttribute("aria-expanded", String(!controls.hidden));
        (controls.hidden ? reset : controls.querySelector("button"))?.focus();
        return true;
      }
      if (!edit && (controls?.hidden || !controls?.contains(hit.node))) return true;
      const saved = edit ? episodeEditor.toggle(edit.kind, edit.flag) : episodeEditor.reset();
      rerender();
      if (!edit) host.querySelector<HTMLElement>('[data-action="hide-recaps"],[data-action="reset-episode-choices"]')?.focus();
      const notice = host.querySelector<HTMLElement>("[data-episode-notice]");
      if (notice && (!saved || !edit)) notice.textContent = saved ? "Episode choices cleared." : episodeFailure;
      return true;
    }
    case "toggle-cinema-intro":
    case "cinema-ratings":
    case "cinema-facts":
    case "cinema-trailer":
      if (cinemaEditor && host?.contains(hit.node) && !document.hidden) {
        if (cinemaEditor.toggle(hit.action)) rerender();
        else {
          const status = host.querySelector("[data-cinema-error]");
          if (status) status.textContent = "Could not save. Reopen Settings and check device storage.";
        }
      }
      return true;
    case "toggle-advisories":
    case "advisory-seconds":
    case "advisory-category":
      if (advisoryEditor && host?.contains(hit.node) && !document.hidden) {
        if (advisoryEditor.configure(hit.action, d)) rerender();
        else {
          const status = host.querySelector("[data-advisory-error]");
          if (status) status.textContent = "Could not save. Reopen Settings and check device storage.";
        }
      }
      return true;
    case "playback-sample":
    case "restart-sample":
      diagnostic?.click(hit.node);
      return true;
    case "badge-style":
      return changeBadge(hit.node, chooseBadgeStyle(d.style ?? ""));
    case "badge-tint":
      return changeTint(hit.node, d.category, d.tint);
    case "badge-reset":
      return changeBadge(hit.node, { [TINTS]: "{}" });
    case "set-accent":
      if (hit.node.hasAttribute("disabled") || checkTheme?.() === false) return true;
      return commit({ accentID: d.accent ?? "vortx" });
    case "player-posters": {
      if (!posters || !host?.contains(hit.node) || hit.node.closest("[hidden]") || document.hidden) return true;
      const saved = posters.save(d.posters);
      rerender();
      const status = host.querySelector("[data-poster-status]");
      if (status && !saved) status.textContent = "Couldn’t save. Check this profile and browser storage.";
      host.querySelector<HTMLElement>('[data-action="player-posters"][aria-pressed="true"]')?.focus({ preventScroll: true });
      return true;
    }
    case "set-bg":
      if (hit.node.hasAttribute("disabled") || checkTheme?.() === false) return true;
      return commit({ background: d.bg === "oled" ? "oled" : "warm" });
    case "set-perf":
      return commit({ performance: (d.perf as Performance) ?? "auto" });
    case "text-size":
      return commit({ textScale: clampScale(getSettings().textScale + (Number(d.dir) || 0) * TEXT_STEP) });
    case "subtitles-mode":
      return commit({ subtitlesMode: canonSubMode(d.mode) ?? "always" });
    case "set-quality":
      return commit({ preferredQuality: Number(d.q) || 0 });
    case "set-skip":
      return commit({ skipStep: Number(d.skip) || 10 });
    case "up-next": {
      if (nextEditor && host?.contains(hit.node)) {
        const saved = nextEditor.toggle(d.category);
        rerender();
        const status = host.querySelector("[data-up-next-error]");
        if (!saved && status) status.textContent = "Could not save Up next. Check your profile and browser storage.";
      }
      return true;
    }
    case "toggle-remember-filters":
    case "toggle-post-play":
    case "toggle-bad-source-auto-retry": {
      const editor = hit.action === "toggle-remember-filters" ? filterMemory : hit.action === "toggle-post-play" ? endEditor : retryEditor;
      if (editor && host?.contains(hit.node)) {
        const saved = editor.toggle();
        rerender();
        if (!saved) {
          const hint = host.querySelector('[data-action="' + hit.action + '"]')
            ?.closest(".settings-row")?.querySelector(".settings-row-sub");
          if (hint) {
            hint.setAttribute("role", "status");
            hint.textContent = "Could not save this choice. Check your profile and browser storage.";
          }
        }
      }
      return true;
    }
    case "toggle-still-watching":
      return commit({ stillWatchingPrompt: !getSettings().stillWatchingPrompt });
    case "set-still-watching-after":
      return commit({ stillWatchingAfterEpisodes: parseStillWatchingEpisodes(Number(d.episodes)) });
    case "preview-density":
    case "preview-delay": {
      if (!previewSettings || !host?.contains(hit.node)) return true;
      const saved = previewSettings.tune(hit.action === "preview-density" ? "density" : "delay", d.value);
      rerender();
      const status = host.querySelector("[data-preview-status]");
      if (!saved && status) status.textContent = "Could not save seek thumbnails. Check your profile and browser storage.";
      return true;
    }
    case "preview-permission": {
      if (!previews || !host?.contains(hit.node)) return true;
      const field = host.querySelector<HTMLInputElement>("#preview-server");
      if (previews.enabled ? previews.stop() : previews.allow(field?.value.trim() ?? "")) rerender();
      else {
        const status = host.querySelector("#preview-status");
        if (status) status.textContent = "Check the HTTPS domain or reopen Settings for the current profile.";
        field?.focus();
      }
      return true;
    }
    case "toggle-spoiler-safe":
      if (!host?.contains(hit.node) || activeProfile().kids || activeProfile().restricted) return true;
      return commit({ spoilerSafe: !getSettings().spoilerSafe });
    case "toggle-online-skip":
    case "toggle-autoplay":
    case "toggle-trailer-sound": {
      // Use the state the viewer clicked. A queued storage event or a replaced control
      // must not turn an intended opt-out into a fresh grant.
      const shown = hit.node.getAttribute("aria-checked");
      const current = getSettings("permissions");
      if (shown !== String(permissionSwitches(current)[hit.action])) {
        refreshPermissionSwitches(current);
        return true;
      }
      const enabled = shown === "false";
      if (hit.action === "toggle-online-skip") return commit({ onlineSkipSuggestions: enabled });
      if (hit.action === "toggle-trailer-sound") return commit({ trailerAutoplaySound: enabled });
      return commit({ autoplayTrailers: enabled, trailerAutoplayAllowed: enabled });
    }
    case "set-intro-prompt": {
      if (!skipEditor || !host?.contains(hit.node) || hit.node.getAttribute("aria-disabled") === "true") return true;
      const dir = Number(d.dir);
      if (dir !== -1 && dir !== 1 && dir !== 0) return true;
      if (!skipEditor.setIntroPrompt(dir === 0 ? 0 : skipEditor.introPromptSeconds + dir)) {
        rerender();
        const hint = host.querySelector("#intro-prompt-preview");
        if (hint) hint.textContent = "Could not save this choice. Check your profile and browser storage.";
        return true;
      }
      // Leave the focused TV control and the live region mounted across repeated presses.
      const seconds = skipEditor.introPromptSeconds;
      host.querySelector("#intro-prompt-value")!.textContent = promptValue(seconds);
      host.querySelector("#intro-prompt-preview")!.textContent = promptPreview(seconds);
      for (const button of host.querySelectorAll<HTMLElement>('[data-action="set-intro-prompt"][aria-disabled]')) {
        button.setAttribute("aria-disabled", String(Number(button.dataset.dir) * seconds >= INTRO_PROMPT_LIMIT));
      }
      return true;
    }
    case "toggle-auto-intros":
    case "toggle-auto-recaps":
      if (skipEditor && host?.contains(hit.node)) {
        const saved = skipEditor.toggle(hit.action === "toggle-auto-intros" ? "intro" : "recap");
        rerender();
        if (!saved) {
          const hint = host.querySelector('[data-action="' + hit.action + '"]')?.closest(".settings-row")?.querySelector(".settings-row-sub");
          if (hint) {
            hint.setAttribute("role", "status");
            hint.textContent = "Could not save this choice. Check your profile and browser storage.";
          }
        }
      }
      return true;
    case "set-auto-skip":
      return commit({ autoSkipDelaySeconds: parseAutoSkipDelay(Number(d.delay)) });
    case "set-preset": {
      const preset = QUALITY_PRESETS[d.preset as keyof typeof QUALITY_PRESETS];
      return preset ? commit(preset) : false;
    }
    case "set-safety":
      return commit({ safetyFilter: canonSafety(d.safety) ?? "off" });
    case "set-maxq":
      return commit({ maxQuality: Number(d.mq) || 0 });
    case "set-maxsize":
      return commit({ maxFileSizeGB: Number(d.ms) || 0 });
    case "set-minq":
      return commit({ minResolution: canonMinResolution(Number(d.minq)) });
    case "set-source-sort":
      return commit({ defaultSourceSort: canonSourceSort(d.sort) });
    case "toggle-keyword-patterns":
      // Signed in, the account decides it (see streamsSection): a press that reaches here changes nothing.
      if (currentSession() !== null) return true;
      return commit({ keywordsAreRegex: !getSettings().keywordsAreRegex });
    case "toggle-unknown-quality":
      return commit({ hideUnknownResolution: !getSettings().hideUnknownResolution });
    case "toggle-focus-lookup":
    case "toggle-unknown-size":
    case "toggle-unknown-audio":
    case "toggle-auto-quality":
      if (sourceEditor && host?.contains(hit.node)) {
        sourceEditor.toggle(hit.action === "toggle-focus-lookup" ? "lookUpOnFocus" :
          hit.action === "toggle-unknown-size" ? "hideUnknownSize" :
          hit.action === "toggle-unknown-audio" ? "hideUnknownAudio" : "guardAutoQuality");
        rerender();
      }
      return true;
    case "toggle-my-audio":
      return commit({ preferredAudioOnly: !getSettings().preferredAudioOnly });
    case "toggle-compact-rows":
      return commit({ compactLabels: !getSettings().compactLabels });
    case "toggle-source-explanations":
      return commit({ showSourceExplanations: !getSettings().showSourceExplanations });
    case "toggle-addon-order":
      return commit({ useAddonOrder: !getSettings().useAddonOrder });
    case "toggle-instant":
      return commit({ instantOnly: !getSettings().instantOnly });
    case "toggle-dead":
      return commit({ hideDeadTorrents: !getSettings().hideDeadTorrents });
    case "toggle-hdr":
      return commit({ hdrOnly: !getSettings().hdrOnly });
    case "toggle-av1":
      return commit({ hideAV1: !getSettings().hideAV1 });
    case "toggle-direct":
      return commit({ directLinksOnly: !getSettings().directLinksOnly });
    case "toggle-lightweight":
      return commit({ lightweightBrowsing: !getSettings().lightweightBrowsing });
    case "set-ambient":
      return commit({ ambientEffects: d.ambient === "always" || d.ambient === "off" ? d.ambient : "system" });
    case "set-network-use": {
      const active = activeProfile();
      if (!host?.contains(hit.node) || hit.node.closest("[hidden]") || active.restricted || active.kids ||
          (hasNativeProfiles() && !active.nativeBinding)) return true;
      if (!setNetworkMode(d.network)) {
        const status = host.querySelector("[data-network-status]");
        if (status) status.textContent = "Could not save this choice. Check browser storage.";
      }
      return true;
    }
    case "set-trailer-delay":
      return commit({ trailerDelay: Number(d.delay) as Settings["trailerDelay"] });
    case "set-trailer-framing":
      return commit({ trailerFraming: d.framing as Settings["trailerFraming"] });
    case "set-trailer-focus":
      return commit({ trailerFocus: d.focus as Settings["trailerFocus"] });
    case "set-trailer-order":
      return commit({ trailerAutoplayOrder: canonTrailerOrder(d.order) });
    case "toggle-trailer-teasers":
      return commit({ trailerAutoplayTeasersOnly: !getSettings().trailerAutoplayTeasersOnly });
    case "set-time-label":
      return commit({ timeLabelMode: parseTimeLabelMode(d.mode) });
    case "toggle-player-clock":
      return commit({ showClock: !getSettings().showClock });
    case "toggle-vertical-swipes":
      return commit({ verticalSwipes: !getSettings().verticalSwipes });
    case "set-hold-speed":
      return commit({ holdSpeed: parseHoldSpeed(Number(d.speed)) });
    case "toggle-sub-only-preferred":
      return commit({ subOnlyPreferred: !getSettings().subOnlyPreferred });
    case "toggle-sub-timing":
      return commit({ subtitleAutoTiming: !getSettings().subtitleAutoTiming });
    case "toggle-controller":
      return commit({ controllerEnabled: !getSettings().controllerEnabled });
    case "toggle-alerts":
    case "alert-cap":
    case "alert-quiet":
    case "alert-from":
    case "alert-until": {
      if (!alertEditor || !host?.contains(hit.node)) return true;
      const saved = alertEditor.edit(hit.action, d.cap ?? d.dir);
      rerender();
      const status = host.querySelector("[data-alert-status]");
      if (!saved && status) status.textContent = "Could not save this choice. Check your profile and browser storage.";
      return true;
    }
    case "source-move":
      return moveSource(d.type as SourceType, Number(d.dir) || 0);
    case "caption-style": {
      if (!host?.contains(hit.node) || hit.node.closest("[hidden], [disabled]") || !captions.current()) return true;
      if (d.value === "font:choose") {
        host.querySelector<HTMLInputElement>("[data-caption-font]")?.click();
        return true;
      }
      const focus = captions.edit(d.value ?? "", host.querySelector<HTMLInputElement>("[data-caption-name]")?.value);
      rerender();
      if (focus) focusCaptionControl(host, focus);
      return true;
    }
    case "set-sub-font":
      return captionSetting(hit.node, { subtitleFont: canonSubFont(d.font) ?? "modern" });
    case "set-sub-color":
      return captionSetting(hit.node, { subtitleColor: canonSubColor(d.color) ?? "white" });
    case "set-sub-brightness":
      return captionSetting(hit.node, { subBrightness: canonSubBrightness(d.brightness) });
    case "set-sub-edge":
      return captionSetting(hit.node, { subtitleEdge: canonSubEdge(d.edge) ?? "outline" });
    case "set-sub-size":
      return captionSetting(hit.node, { subtitleScale: clampSub(Number(d.size) || 1) });
    case "sub-size":
      return captionSetting(hit.node, { subtitleScale: clampSub(captions.look().subtitleScale + (Number(d.dir) || 0) * SUB_STEP) });
    case "account-sync": {
      const button = hit.node as HTMLButtonElement;
      const revision = sessionOwner().revision;
      button.disabled = true;
      button.textContent = "Checking…";
      void retryAccountSync().finally(() => {
        if (!button.isConnected || sessionOwner().revision !== revision) return;
        button.disabled = false;
        button.textContent = "Sync now";
      });
      return true;
    }
    case "account-signout": {
      logoutNotice = "Signed out in this tab; checking saved session…";
      const completion = signOut(), revision = sessionOwner().revision;
      rerender();
      const target = host?.querySelector<HTMLElement>("[data-logout-status]");
      void completion.then((result) => {
        if (sessionOwner().revision !== revision) return;
        logoutNotice = result.status === "not-persisted" ? "Saved session cleared." : "Saved sign-out could not be confirmed. The residual session has not been re-adopted.";
        if (target?.isConnected && target === host?.querySelector("[data-logout-status]")) target.textContent = logoutNotice;
      });
      return true;
    }
    case "switch-profile":
      if (!host?.contains(hit.node) || hit.node.hasAttribute("disabled")) return true;
      if (hasNativeProfiles() && !profiles().some(p => p.id === d.id && p.nativeBinding && !p.restricted)) return true;
      setActiveProfile(d.id ?? ""); // applies the profile's look via updateSettings
      rerender();
      return true;
    case "add-profile":
      if (hasNativeProfiles()) return true;
      addProfile("New profile", PROFILE_AVATARS[profiles().length % PROFILE_AVATARS.length]);
      rerender();
      return true;
    case "set-avatar":
      updateProfileMeta(activeProfileId(), { avatar: d.avatar ?? PROFILE_AVATARS[0] });
      rerender();
      return true;
    case "delete-profile":
      deleteProfile(d.id ?? "");
      rerender();
      return true;
    case "toggle-secret": {
      const input = host?.querySelector<HTMLInputElement>("#" + (hit.node.dataset.target ?? ""));
      if (input) {
        const masked = input.type === "password";
        input.type = masked ? "text" : "password";
        hit.node.textContent = masked ? "Hide" : "Show";
      }
      return true;
    }
    case "export-backup":
      try { downloadBackup(); setBackupStatus("Local backup prepared."); }
      catch { setBackupStatus("Could not save the local backup. Try again."); }
      return true;
    case "select-backup":
      host?.querySelector<HTMLInputElement>("[data-import-backup]")?.click();
      return true;
    case "usenet-preview": {
      const panel = hit.node.closest(".usenet-example");
      const example = panel?.querySelector<HTMLElement>("[data-usenet-example]");
      if (!panel || !example || !host?.contains(hit.node)) return true;
      const pressed = hit.node.getAttribute("aria-pressed") !== "true";
      hit.node.setAttribute("aria-pressed", String(pressed));
      hit.node.classList.toggle("selected", pressed);
      const fields = usenetExample.filter(({ label }) => panel.querySelector(`[data-field="${label}"][aria-pressed="true"]`));
      example.textContent = fields.map(field => field.text).join(" · ") || "Choose a field to preview.";
      return true;
    }
    case "forget-usenet-releases":
      webReleaseMemory.forgetAll();
      releasesNotice = "Remembered releases forgotten.";
      rerender();
      return true;
    default:
      return false;
  }
}

function captionSetting(node: HTMLElement, patch: Partial<SubtitleLook>): boolean {
  if (!host?.contains(node)) return true;
  captions.individual(patch);
  rerender();
  return true;
}

function changeBadge(node: HTMLElement, patch: Partial<BadgeSettings>): boolean {
  if (!host?.contains(node) || !badgePanel?.current()) return true;
  const pack = badgePanel.local();
  if (!pack) return commit(patch);
  badgePanel.change({ ...pack, style: patch[STYLE] ?? pack.style,
    tints: patch[TINTS] === undefined ? pack.tints : readTints(patch[TINTS]) });
  return true;
}

function changeTint(node: HTMLElement, category?: string, colour?: string): boolean {
  if (!category) return false;
  const tints: Record<string,string> = { ...(badgePanel?.local()?.tints ?? readTints(getSettings()[TINTS])) };
  if (colour) tints[category] = colour;
  else delete tints[category];
  return changeBadge(node, { [TINTS]: JSON.stringify(tints) });
}

/** Persist a settings patch, re-render the screen, and report the click as consumed. */
function commit(patch: Partial<Settings>): boolean {
  updateSettings(patch);
  rerender();
  return true;
}

/** Reorder a source type within the priority list (immutably). */
function moveSource(type: SourceType, dir: number): boolean {
  const saved = getSettings().sourceOrder;
  if (!Array.isArray(saved) || !isKnownSourceType(type) || (dir !== -1 && dir !== 1)) return true;
  const order = [...saved];
  // Move between the displayed types, preserving unsupported entries in their original slots.
  const indices = order.flatMap((candidate, index) => isKnownSourceType(candidate) ? [index] : []);
  const i = indices.findIndex((index) => order[index] === type);
  const j = i + dir;
  if (i < 0 || j < 0 || j >= indices.length) return true;
  const swapped = order[indices[j]];
  order[indices[j]] = order[indices[i]];
  order[indices[i]] = swapped;
  updateSettings({ sourceOrder: order });
  rerender();
  return true;
}

/** Download the local data as a JSON file (Backup). */
function downloadBackup(): void {
  const blob = new Blob([exportBackup()], { type: "application/json" });
  const url = URL.createObjectURL(blob);
  const a = document.createElement("a");
  a.href = url;
  a.download = "vortx-web-local-backup.json";
  try { a.click(); }
  finally { setTimeout(() => URL.revokeObjectURL(url), 1_000); }
}

/** Attach change listeners for the native <select> controls (languages) + the text inputs (keys/filters). */
function wireSettings(target: HTMLElement, tracks?: ReturnType<typeof trackEditor>): void {
  const choices = target.querySelector<HTMLElement>("[data-episode-notice]")?.closest<HTMLElement>(".settings-section");
  choices?.addEventListener("keydown", event => {
    blockHeldActivation(event);
    if (event.key !== "Escape" || event.isComposing || event.keyCode === 229) return;
    const cancel = choices.querySelector<HTMLButtonElement>('[data-episode-reset]:not([hidden]) [data-action="cancel-episode-reset"]');
    if (!cancel) return;
    event.preventDefault();
    event.stopPropagation();
    if (!event.repeat) cancel.click();
  });
  target.querySelectorAll<HTMLElement>('button[role="switch"]').forEach(button => {
    button.addEventListener("keydown", event => {
      if (event.key === "Enter" && event.repeat) event.preventDefault();
    });
  });
  target.querySelectorAll<HTMLInputElement>("input[data-colour]").forEach(input =>
    input.addEventListener("change", () => changeTint(input, input.dataset.colour, input.value)));
  target.querySelectorAll<HTMLSelectElement>("select[data-select]").forEach((sel) => {
    sel.addEventListener("change", () => {
      if (!sel.isConnected) return;
      const id = sel.dataset.select ?? "";
      if (tracks && id !== "trailer-lang") {
        const keys = {
          "audio-lang": "audioVariant", "subtitle-lang": "subtitleVariant", "audio-fallback": "audioFallback",
          "subtitle-fallback": "subtitleFallback", "anime-audio": "animeAudio", "anime-subtitle": "animeSubtitle",
          "anime-mode": "animeMode", "caption-sdh": "sdh",
        } as const;
        if (!Object.prototype.hasOwnProperty.call(keys, id)) return;
        const field = keys[id as keyof typeof keys];
        const primary = field === "audioVariant" || field === "subtitleVariant";
        const selected = sel.value;
        const status = target.querySelector<HTMLElement>("[data-track-status]");
        const known = !primary || LANGS.some(lang => lang.code === selected) || selected === "sr" || selected.includes("-");
        if (!known || document.hidden || !target.contains(sel) || sel.closest("[hidden]") ||
            !tracks.save(field, primary && !selected.includes("-") ? "" : selected)) {
          sel.value = sel.querySelector<HTMLOptionElement>("option[selected]")?.value ?? "";
          if (status) status.textContent = "Could not save this choice. Reopen Settings and try again.";
          return;
        }
        if (status) status.textContent = "";
        for (const option of sel.querySelectorAll("option")) option.defaultSelected = option.value === selected;
        if (primary) {
          const base = selected.split("-")[0];
          if (field === "audioVariant") updateSettings({ audioLang: base });
          else updateSettings({ subtitleLang: base });
        }
        return;
      }
      if (sel.dataset.select === "audio-fallback") updateSettings({ audioFallbackLang: sel.value });
      else if (sel.dataset.select === "subtitle-fallback") updateSettings({ subtitleFallbackLang: sel.value });
      else if (sel.dataset.select === "audio-lang") updateSettings({ audioLang: sel.value });
      else if (sel.dataset.select === "subtitle-lang") updateSettings({ subtitleLang: sel.value });
      else if (sel.dataset.select === "trailer-lang") updateSettings({ trailerLanguage: canonTrailerLanguage(sel.value) });
    });
  });

  target.querySelectorAll<HTMLInputElement>("input[data-text-input]").forEach((inp) => {
    inp.addEventListener("change", () => {
      const val = inp.value.trim();
      switch (inp.dataset.textInput) {
        case "mdblist":
          updateSettings({ mdblistKey: val });
          break;
        case "tmdb":
          updateSettings({ tmdbKey: val });
          break;
        case "hide":
          updateSettings({ hideWords: val });
          break;
        case "require":
          updateSettings({ requireWords: val });
          break;
        case "prefer":
          updateSettings({ preferKeywords: val });
          break;
        case "profile-name":
          updateProfileMeta(activeProfileId(), { name: val });
          rerender(); // reflect the new name in the profile chip
          break;
      }
    });
  });

  const importInput = target.querySelector<HTMLInputElement>("input[data-import-backup]");
  let importGeneration = 0;
  importInput?.addEventListener("change", () => {
    const file = importInput.files?.[0];
    importInput.value = "";
    const generation = ++importGeneration;
    if (!file) return;
    if (file.size > 5_000_000) { setBackupStatus("Choose a local backup file of 5 MB or less."); return; }
    const revision = sessionOwner().revision;
    const isCurrent = () => generation === importGeneration && importInput.isConnected &&
      host?.querySelector("[data-import-backup]") === importInput && sessionOwner().revision === revision;
    const reader = new FileReader();
    reader.onload = () => {
      if (!isCurrent()) return;
      if (typeof reader.result === "string" && importBackup(reader.result)) location.reload();
      else setBackupStatus("Could not import that local backup file.");
    };
    reader.onerror = () => { if (isCurrent()) setBackupStatus("Could not read the backup file. Choose it again."); };
    setBackupStatus("Reading local backup…");
    reader.readAsText(file);
  });
}

function setBackupStatus(message: string): void {
  const status = host?.querySelector<HTMLElement>("[data-backup-status]");
  if (status) status.textContent = message;
}

/** Repaint the page and put focus back on the control the viewer was on, so a change made with a controller,
 *  remote or keyboard does not send the next press back to the tab bar. */
function rerender(): void {
  if (!host) return;
  const mark = markFocus(host);
  renderSettings(host, installed);
  restoreFocus(host, mark);
  const search = host.querySelector<HTMLInputElement>("#settings-search");
  if (mark && search?.value && (!host.contains(document.activeElement) || document.activeElement?.closest("[hidden]"))) {
    search.focus();
  }
}

function clampScale(v: number): number {
  return Math.min(TEXT_MAX, Math.max(TEXT_MIN, Math.round(v / TEXT_STEP) * TEXT_STEP));
}

function clampSub(v: number): number {
  return Math.min(SUB_MAX, Math.max(SUB_MIN, Math.round(v / SUB_STEP) * SUB_STEP));
}
