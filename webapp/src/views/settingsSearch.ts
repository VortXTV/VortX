import { wireSettingsOrder, type SectionViewer } from "./settingsOrder";

// Actions are stable across wording changes. Only public labels and these terms enter the index.
const aliases: Record<string, string> = {
  "Audio & Subtitles": "subtitle captions closed captions cc subs subtítulos sous-titres Untertitel उपशीर्षक",
  "Subtitle Style": "saved styles presets portrait landscape position palette local font preview subtitles captions cc subs subtítulos sous-titres Untertitel उपशीर्षक",
  "Backup & Restore": "backups export import local account encrypted download recovery copia de seguridad sauvegarde बैकअप",
  "Not interested": "hidden titles restore dismiss recommendations top picks more like this undo",
  "Watch history": "import export download csv json titles episodes completions watched stats statistics calendar dates seasons progress",
  "Game controller": "gamepad remote joystick",
  "Profiles": "manage switch change household profile avatar add rename remove",
  "Metadata": "api access token ratings",
  "Integrations": "Trakt SIMKL tracking tracker scrobble scrobbling movie episode ratings drop series comments disconnect",
  "Service health": "status connection network offline add-ons addons tracker tracking Trakt SIMKL comments clear public client ID pending uncertain debrid MDBList timeout blocked quota",
  "Appearance": "theme",
  "About": "changelog change log what's new what’s new package version app updates",
  "Streams": "stream filters",
  "source-move": "source order priority reorder ranking orden de fuentes ordre des sources",
  "toggle-focus-lookup": "focus prefetch preload hover movie details add-on metadata",
  "toggle-addon-order": "addon add-on order",
  "toggle-auto-quality": "automatic playback quality autoplay SD cam",
  "toggle-remember-filters": "remember source filters range codec quick list",
  "toggle-unknown-size": "missing unknown file size",
  "toggle-unknown-audio": "missing unknown audio language",
  "toggle-keyword-patterns": "regex regular expressions",
  "set-sub-color": "font colour text",
  "set-sub-edge": "outline box shadow",
  "set-sub-size": "font text",
  "set-bg": "dark oled",
  "portable-setup": "transfer layout code export import reset appearance typeface sizing simple view",
  "view-gradient": "background dusk ocean tint",
  "view-font": "interface font typeface rounded serif",
  "view-size": "comfortable controls tap targets text",
  "view-nav": "top navigation bottom tabs",
  "view-margin": "safe corners inset overscan edge",
  "toggle-lightweight": "low impact performance smart TV low memory reduce blur posters",
  "set-ambient": "battery power saving dim backdrop motion animation",
  "set-network-use": "mobile cellular metered limited offline wifi save data network usage automatic trailer autoplay",
  "set-trailer-delay": "preview autoplay seconds wait",
  "set-trailer-framing": "preview fit fill zoom crop",
  "set-trailer-focus": "preview position alignment centre center top bottom left right",
  "toggle-night-sound": "automatic quiet hours schedule audio",
  "sound-ceiling": "maximum gain volume ceiling audio",
  "sound-codec": "codec bitstream passthrough decoded pcm output audio",
  "player-posters": "landscape portrait style wide artwork series seasons collections",
  "set-accent": "color colour",
  "import-theme": "palette color colour file preview apply reset",
  "badge-style": "source badges colours colors tints",
  "badge-layout": "custom source badge editor visibility show hide reorder order presets layout preview import export json filename",
  "source-marks": "custom badges symbols star heart diamond preview rules",
  "set-skip": "seek jump seconds",
  "set-intro-prompt": "opening earlier later lead delay offset seconds",
  "hide-recaps": "hide skip recap episodes automatic next autoplay",
  "hide-fillers": "hide skip filler episodes automatic next autoplay",
  "reset-episode-choices": "clear reset labels filters recaps filler",
  "preview-density": "seek preview scrub thumbnails density local pictures",
  "preview-delay": "seek preview delay scrub thumbnails",
  "preview-permission": "scrub thumbnails storyboard trickplay seek webvtt",
  "toggle-spoiler-safe": "hide unwatched episode thumbnails titles spoilers",
  "playback-shortcuts": "remote keyboard shortcuts gamepad controller buttons key bindings remap short long press hold",
  "player-controls": "player buttons toolbar order reorder layout customize customise hide show more audio subtitles speed sleep timer",
  "playback-check": "device advice recommendations undo codecs display audio output HDR HEVC AV1 controls contrast thumbnails",
  "playback-sample": "diagnostic sample local clip troubleshoot H.264 record a problem report mark fault",
  "set-time-label": "remaining duration ends at",
  "set-hold-speed": "playback speed",
  "toggle-bad-source-auto-retry": "automatic retry failed bad source fallback stall recovery",
  "up-next": "up next episode prompt choose source watch credits",
  "toggle-post-play": "after credits next movie collection series finale similar titles recommendations",
  "toggle-still-watching": "idle binge",
  "toggle-cinema-intro": "preshow pre-show film movie cards certificate rating trivia facts trailer preview",
  "toggle-advisories": "content warnings parents guide personal guide spoilers severity",
  "toggle-alerts": "notifications reminders daily limit cap quiet hours schedule series",
  "toggle-sub-timing": "sync delay",
  "audio-lang": "original region regional script country variant",
  "subtitle-lang": "region regional script country variant",
  "caption-sdh": "hearing impaired accessibility prefer avoid hard of hearing",
  "anime-audio": "original japanese dub",
  "anime-subtitle": "anime subtitles language",
  "set-quality": "resolution 4k",
  "set-source-sort": "sort sources seeders",
  "usenet-preview": "provider title description NZB format example",
  "forget-usenet-releases": "forget history links",
  "require": "include keywords",
  "hide": "exclude keywords",
  "prefer": "preferred keywords",
};

// The profile's look and languages travel with a switch. Shared controls mirror account.ts's
// settings lists, including the three account-only overrides and the mixed quality preset.
const profile = new Set(["set-accent", "set-bg", "text-size", "badge-style", "audio-lang", "subtitle-lang", "subtitles-mode"]);
const localProfile = new Set([
  "portable-setup", "view-gradient", "view-font", "view-size", "view-nav", "view-margin",
  "toggle-cinema-intro", "cinema-ratings", "cinema-facts", "cinema-trailer",
  "audio-fallback", "subtitle-fallback", "anime-audio", "anime-subtitle", "anime-mode", "caption-sdh",
  "toggle-night-sound", "sound-ceiling", "sound-start", "sound-end", "sound-codec",
  "player-posters", "toggle-advisories", "advisory-seconds", "advisory-category",
  "toggle-alerts", "alert-cap", "alert-quiet", "alert-from", "alert-until",
  "preview-density", "preview-delay",
  "playback-shortcuts", "playback-check", "profile-name", "set-avatar", "delete-profile", "import-theme", "source-marks", "badge-layout", "caption-style",
  "forget-usenet-releases", "toggle-remember-filters", "toggle-bad-source-auto-retry", "toggle-auto-quality", "toggle-unknown-size", "toggle-unknown-audio",
  "up-next", "toggle-post-play", "toggle-auto-intros", "toggle-auto-recaps", "set-intro-prompt", "toggle-focus-lookup",
  "hide-recaps", "hide-fillers", "reset-episode-choices",
]);
const shared = new Set([
  "mdblist", "tmdb", "source-move", "toggle-addon-order", "set-safety", "hide", "require", "toggle-keyword-patterns",
  "toggle-instant", "toggle-dead", "toggle-hdr", "toggle-av1", "set-maxq", "set-maxsize",
  "set-sub-font", "set-sub-size", "sub-size", "set-sub-color", "set-sub-edge",
]);
const accountOverrides = new Set(["toggle-direct", "toggle-autoplay", "set-perf"]);

function scopeFor(key: string, signedIn: boolean, accountProfiles: boolean): string {
  if (!key) return "";
  if (key === "usenet-preview") return "Preview only";
  if (key === "preview-permission") return "This session";
  if (localProfile.has(key)) return "This profile on this browser";
  if (profile.has(key)) return "This profile";
  if (signedIn && (key === "set-preset" || key === "account-sync")) return "Account and this browser";
  if (signedIn && (shared.has(key) || (accountProfiles && accountOverrides.has(key)))) return "Account";
  return "This browser";
}

function normalize(text: string): string {
  return text.toLowerCase().normalize("NFD").replace(/[\u0300-\u036f]/g, "").replace(/[\s&-]+/g, " ").trim();
}

const owners = new WeakMap<HTMLInputElement, string>();

/** Filter whole sections in place. A jump focuses the matching row, never a switch or a destructive action. */
export function wireSettingsSearch(
  host: HTMLElement, previous: HTMLInputElement | null, owner: string, signedIn: boolean, accountProfiles: boolean,
  viewer: SectionViewer | null, stopSample: () => void,
  view?: { hide(section: HTMLElement, hidden: Set<string>): boolean },
): (() => void) | undefined {
  const page = host.querySelector<HTMLElement>(".settings-page");
  const input = page?.querySelector<HTMLInputElement>("#settings-search");
  if (!page || !input) return;
  const go = page.querySelector<HTMLButtonElement>("[data-settings-go]")!;
  const clear = page.querySelector<HTMLButtonElement>("[data-settings-clear]")!;
  const status = page.querySelector<HTMLElement>("[data-settings-status]")!;
  const back = page.querySelector<HTMLButtonElement>("[data-settings-return]")!;
  input.value = previous && owners.get(previous) === owner ? previous.value : "";
  owners.set(input, owner);

  let scopeNumber = 0;
  const sections = Array.from(page.querySelectorAll<HTMLElement>(".settings-section"), section => {
    const title = section.querySelector(".settings-eyebrow")!.textContent!;
    const extra = title === "Profiles" && accountProfiles ? "PIN Kids pending locked" :
      title === "Account" ? (signedIn ? "sync now sign out log out" : "sign in log in") : "";
    const heading = normalize(`${title} ${aliases[title] ?? ""} ${extra}`);
    const rows = Array.from(section.querySelectorAll<HTMLElement>("[data-setting-label]"), label => {
      const node = label.closest<HTMLElement>(".settings-row")!;
      const control = node.querySelector<HTMLElement>("[data-text-input],[data-select],[data-action]");
      const key = control?.dataset.textInput ?? control?.dataset.select ?? control?.dataset.action ?? "";
      const name = label.dataset.settingLabel!;
      const scope = scopeFor(key, signedIn, accountProfiles);
      const colours = key === "badge-style" ? section.querySelector(".sb-options") : null;
      if (scope) {
        const badge = document.createElement("span");
        badge.className = "settings-scope";
        badge.id = `settings-scope-${++scopeNumber}`;
        badge.textContent = scope;
        label.appendChild(badge);
        const controls = "button,input,select";
        const fields = [...node.querySelectorAll<HTMLElement>(controls), ...(colours?.querySelectorAll<HTMLElement>(controls) ?? [])];
        fields.forEach(field => {
          const ids = field.getAttribute("aria-describedby");
          field.setAttribute("aria-describedby", ids ? `${ids} ${badge.id}` : badge.id);
          if (name && (field.getAttribute("role") === "switch" || field.tagName === "SELECT") && !field.hasAttribute("aria-label")) {
            field.setAttribute("aria-label", name);
          }
        });
      }
      const reset = colours?.querySelector('[data-action="badge-reset"]')?.textContent ?? "";
      return { node, name, words: normalize(`${name} ${aliases[key] ?? ""} ${reset}`) };
    });
    return { section, title, heading, rows };
  });

  const tools = page.querySelector<HTMLElement>("[data-view-tools]");
  let first: HTMLElement | undefined;
  const arrange = wireSettingsOrder(page, sections, viewer, filter, stopSample);
  function filter(): void {
    // Keep plain notification searches scoped to the viewer’s available reminder controls.
    const terms = normalize(input!.value).replace(/\bupdates? (?:notifications?|alerts?)\b/g, "updates").split(" ").filter(Boolean);
    const matches = (words: string) => terms.every(term => words.includes(term));
    const hidden = arrange(terms.length > 0);
    let count = 0;
    first?.removeAttribute("role");
    first?.removeAttribute("aria-label");
    first?.removeAttribute("tabindex");
    first = undefined;
    if (tools && !tools.hidden && terms.some(term => ["simple", "simplified", "all"].includes(term)) &&
        matches("simple simplified view all settings turn off")) {
      first = tools;
      first.setAttribute("tabindex", "-1");
      first.setAttribute("role", "group");
      first.setAttribute("aria-label", "Simple view");
      count++;
    }
    // A title such as “Backup & Restore” should outrank a row such as “Backup audio language”.
    const mounted = sections.filter(item => item.section.parentNode === page);
    const titleMatch = terms.length ? mounted.find(item => matches(normalize(item.title))) : undefined;
    for (const { section, title, heading, rows } of mounted) {
      const row = rows.find(item => matches(item.words)) ?? rows.find(item => matches(heading + " " + item.words));
      const hide = terms.length ? !row && !matches(heading) : view?.hide(section, hidden) ?? hidden.has(section.dataset.section!);
      if (hide && !section.hidden && section.dataset.section === "playback") stopSample();
      section.hidden = hide;
      if (section.hidden) continue;
      count++;
      if (!first && terms.length && (!titleMatch || titleMatch.section === section)) {
        first = row && !matches(heading) ? row.node : section;
        first.setAttribute("tabindex", "-1");
        first.setAttribute("role", "group");
        first.setAttribute("aria-label", first === section ? title : `${title} · ${row!.name}`);
      }
    }
    if (first) first.appendChild(back);
    back.hidden = !first;
    clear.hidden = !input!.value;
    go.disabled = !first;
    status.textContent = !terms.length ? "" : !count ? "No settings found. Try another word." :
      count === 1 ? "1 matching section" : `${count} matching sections`;
  }
  function jump(): void {
    if (!first) return;
    back.hidden = false;
    first.focus({ preventScroll: true });
    first.scrollIntoView({ block: "center" });
  }
  function returnToSearch(): void {
    back.hidden = true;
    input!.focus({ preventScroll: true });
    input!.scrollIntoView({ block: "center" });
  }
  function reset(): void {
    input!.value = "";
    filter();
    returnToSearch();
  }
  input.addEventListener("input", filter);
  input.addEventListener("keydown", event => {
    if (event.key !== "Enter" || event.isComposing) return;
    event.preventDefault();
    if (!event.repeat) jump();
  });
  page.addEventListener("keydown", event => {
    if (event.key !== "Escape" || event.isComposing || !input.value) return;
    event.preventDefault();
    if (event.target === input) reset();
    else returnToSearch();
  });
  go.addEventListener("click", jump);
  back.addEventListener("click", returnToSearch);
  clear.addEventListener("click", reset);
  filter();
  return filter;
}
