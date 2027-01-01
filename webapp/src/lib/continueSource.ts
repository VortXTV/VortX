import type { StreamGroup } from "./addon";
import { canonicalJSONHashSync } from "./nativeProfileEvents";
import { fileNamespace, namedUploadId, printedMember } from "./bingePick";
import { directPath } from "./sourceShortlist";
import { cwSource } from "./store";
import { pictureClass } from "./sourceStall";
import { catalogueWords, cinemaCopy, conflictingResolutions, isWebReady, linkAvailability, matchesDirectFile, matchesFileQuery, providerEpisodeFile, releaseClassScore, reportsCacheMiss, resolutionOf, resumeAudio, sourceExpired, statedAudio, withoutCollectionHeadings } from "./streamRanking";
import type { Stream, Video } from "./types";

// Compare freshly returned rows. Neither a configured add-on address nor a signed
// playback URL is a reusable credential in Continue Watching.
export { cwSource };

const providerKey = (base: string) => canonicalJSONHashSync(base, "continue-source-installation-v1");

// Keep the exact file and original installation independent of the optional
// release comparison. No provider configuration or URL goes to storage.
export function rememberProvider(file: string, base: string, release?: string, floor?: number | null, language?: string, unlabelled = false): string {
  // A file-only key can still remember what was heard. The tag cannot
  // double as an edition digest or authorize a different provider.
  const preference = release || (language && floor ? "a" + mark("audio", language) : "");
  return file + ":" + providerKey(base) + (preference ? ":" + preference : "") + (floor ? ":h" + floor + (unlabelled ? "u" : "") : "");
}

export function resumeEvidence(key: string) {
  const height = /:h(\d{3,4})(u?)$/.exec(key);
  const tag = key.split(":")[2] ?? "";
  const audio = /^a([0-9a-f]{64})$/.exec(tag)?.[1];
  return { floor: height ? +height[1] : 0, unlabelled: height?.[2] === "u", named: tag.length === 64,
    heard: audio ? (language: string) => mark("audio", language) === audio : undefined };
}

// Compare the year attached to the title. Premiere dates can differ by a
// year. Later seasons can carry a year well after the series premiere.
export function anotherFilmYear(row: Stream, title: string, year?: string, episodic = false) {
  const catalogue = typeof year === "string" && year.match(/(?:19|20)\d\d/)?.[0];
  if (!catalogue || !title) return false;
  const name = catalogueWords(title);
  if (!name) return false;
  const other = (file?: string) => {
    if (typeof file !== "string") return false;
    const leaf = catalogueWords(file.split(/[\\/]/).pop()!);
    const exact = leaf.startsWith(name + " ");
    const shorter = !exact && /^(.+?) ((?:19|20)\d\d)\b/.exec(leaf);
    const dated = exact ? /^(?:19|20)\d\d\b/.exec(leaf.slice(name.length + 1))?.[0] :
      shorter && name.startsWith(shorter[1] + " ") ? shorter[2] : undefined;
    return !!dated && (+dated < +catalogue - 1 || (!episodic && +dated > +catalogue + 1));
  };
  if (other(row.behaviorHints?.filename)) return true;
  if (row.url) try {
    const url = new URL(row.url);
    if (other(decodeURIComponent(url.pathname.split("/").pop()!))) return true;
    for (const [key, value] of url.searchParams) if (/^(?:file(?:name)?|name|path)$/i.test(key) && other(value)) return true;
  } catch { /* Invalid playback addresses are handled by the ordinary source checks. */ }
  return [row.name, row.title, row.description].some(field => typeof field === "string" &&
    field.split(/[\r\n]/).some(line => /\.(?:mp4|m4v|webm|mov|mkv|avi)\s*$/i.test(line) && other(line)));
}

export function resumeProvider(key: string) {
  const provider = key.split(":")[1];
  return provider ? (base: string) => providerKey(base) === provider : undefined;
}

// Only a known, explicitly indexed resolver member can renew. An
// arbitrary redirect path or another service cannot stand in for it.
function resolverRoute(path: string, videoHash?: string) {
  const route = /^(\/resolve\/(?:torbox|realdebrid|alldebrid|premiumize|debridlink)\/[\w.=-]+\/)([a-f0-9]{40})(\/(?:null|\d{1,10})\/\d{1,10}\/)[^/]+$/i.exec(path);
  if (!route || /^0+$/.test(route[2])) return;
  // Only a separately verified video hash plus the file key's exact name
  // and size may bridge a pack change. Both member selectors must agree.
  return route[1] + (videoHash ? "file-" + videoHash.toLowerCase() : route[2].toLowerCase()) + route[3];
}

// These fields can stay on the *same* link or agree verbatim on two
// independently named copies from one listing. Never use them to refresh a
// URL or carry a choice to a different listing. Only the comparison is made
// on a copy of the URL. The player always gets the installed address.
function fixedDelivery(address: URL, episode: Video | null, running = false) {
  const checked = new URL(address.href);
  for (const key of ["dl", "download", "n", ...(running ? ["api_password"] : [])]) {
    const values = checked.searchParams.getAll(key);
    if (!values.length) continue;
    const [value] = values;
    if (values.length !== 1) return;
    if (key === "n") {
      // A named delivery may end in the episode number. A bare numeric
      // selector could be a pack index and is not evidence of a copy.
      const suffix = /^[a-z][\w-]{0,90}e(\d{1,4})$/i.exec(value);
      if (!suffix || +suffix[1] !== (episode?.episode ?? 0) ||
          /(?:season|episode|bonus|trailer|sample|extra|pack|part|s\d+|\d+x\d+|e\d+\D)/i.test(value)) return;
    } else if (key === "api_password" ? !/^[\w-]{1,2048}={0,2}$/.test(value) : value !== "1") return;
    checked.searchParams.delete(key);
  }
  return matchesFileQuery(checked, episode, "signed") ? checked : undefined;
}

function fileKey(base: string, row: Stream, episode: Video | null, at = Date.now(), mode: boolean | "mounted" | "reopen" | "resume" | "catalogue" = false, title?: string): string | undefined {
  if (row.infoHash !== undefined && (typeof row.infoHash !== "string" || /^0+$/.test(row.infoHash))) return;
  const path = directPath(row, episode, title);
  if (!path || !row.url?.startsWith("https://") || row.url.includes("#") || /[\\\p{Cc}]/u.test(path)) return;
  const link = new URL(row.url);
  // An expired signature is no longer a second way to open this file.
  if (sourceExpired(link, at, episode)) return;
  if (!matchesFileQuery(link, episode, "signed") &&
      (mode !== "mounted" || !title || !printedMember(row, episode, path) || !fixedDelivery(link, episode))) return;
  if (/%(?:25|2f|5c|23|3f)/i.test(link.pathname) || /(?:^|\/)redirect(?:[./]|$)/i.test(path)) return;
  // A mounted resolver may be remembered only as a digest. Never persist
  // its address, or let this path admit a measured-only container.
  const resolver = /(?:^|\/)resolve(?:[./]|$)/i.test(path);
  const renewing = mode === "resume" ? resolver && isWebReady(row) : mode === "catalogue" ? "mounted" : mode;
  const proxy = /(?:^|\/)proxy(?:[./]|$)/i.test(path);
  if (mode === "resume" && pendingProxy(row)) return;
  if (proxy && ((!renewing && !isWebReady(row)) || !/^\/api\/v1\/proxy\/[eu]\.[\w=-]+\.[\w=-]+\/[^/]+$/.test(path))) return;
  const { filename, videoHash, videoSize, bingeGroup } = row.behaviorHints ?? {};
  if (videoSize !== undefined && (!Number.isSafeInteger(videoSize) || videoSize <= 0)) return;
  if (videoHash !== undefined && (typeof videoHash !== "string" || !/^(?!0+$)[a-f0-9]{16}$/i.test(videoHash))) return;
  const member = resolver ? resolverRoute(path, videoSize ? videoHash : undefined) : undefined;
  if (resolver && (!renewing || !member || path.slice(path.lastIndexOf("/") + 1) !== filename ||
      link.pathname.slice(0, link.pathname.lastIndexOf("/")) !== path.slice(0, path.lastIndexOf("/")))) return;
  const leaf = path.slice(path.lastIndexOf("/") + 1);
  if (!leaf || (filename && /[\\/\r\n]/.test(filename))) return;
  // A changed route requires independent file evidence. A name alone cannot
  // move a generic /play endpoint to another host or a different member.
  // A measured decoder can prove a container the initial picker cannot.
  // A proxy stays on the same host and route. A fresh Continue Watching
  // listing may identify a unique, catalogued member without a byte count.
  // It cannot renew an active stream or admit a measured-only container.
  // "reopen" compares named files on the original host and delivery route.
  // It can only authorise another read of the exact address already playing.
  const bound = proxy || (renewing && (renewing === "reopen" || resolver || !isWebReady(row)));
  const mountedOnly = bound && (renewing === "mounted" || renewing === "reopen");
  if (bound && !videoSize && !mountedOnly && !member) {
    if (mode !== "resume" || !proxy || !title) return;
    // directRelease uses the stricter address checks in mounted mode.
    const release = directRelease(row, episode, title, undefined, "resume");
    if (!release || release.unusual) return;
  }
  if (bound && (!filename || leaf !== filename ||
      !/\.(?:mp4|m4v|webm|mov|mkv)$/i.test(filename))) return;
  const named = bound || !!filename && /\.(?:mp4|m4v|webm|mov)$/i.test(filename);
  const stable = row.infoHash || videoHash || (named && (videoSize || /^torrentio\|[a-f0-9]{40}$/i.test(bingeGroup ?? "")));
  if (named && leaf !== filename && /\.(?:mp4|m4v|webm|mov)$/i.test(leaf) &&
      !/^(?:\d+|[a-f0-9]{16,64})\./i.test(leaf)) return;
  if (!stable && !mountedOnly && !/\.(?:mp4|m4v|webm|mov)$/i.test(leaf)) {
    // A later Home press can recognise a named episode behind a new code.
    // Do not extend this to repair or let the code alone identify a release.
    if (!title || !named || (mode !== "resume" && mode !== "catalogue") || !printedMember(row, episode, path, true)) return;
    if (mode === "resume") {
      const release = directRelease(row, episode, title, undefined, "resume");
      if (!release?.catalogueTitle || release.unusual) return;
    }
  }
  const route = bound ? [link.origin, proxy ? "proxy" : member ? member :
    path.startsWith("/api/v1/debrid/playback/") ? "playback" : "direct"] :
    stable ? null : link.origin + link.pathname;
  // Reopening can only retry the address already in use. Compare reported
  // byte counts separately, and allow a new upload id within one namespace.
  const retained = renewing === "reopen" && !member && !row.infoHash;
  const group = retained && typeof bingeGroup === "string" && filename
    ? namedUploadId(bingeGroup, filename) ?? bingeGroup : bingeGroup;
  return canonicalJSONHashSync(JSON.stringify([base, route, row.infoHash?.toLowerCase(), row.fileIdx, filename,
    videoHash?.toLowerCase(), retained ? undefined : videoSize, group, row.name, linkAvailability(row), resolutionOf(row),
    [...statedAudio(row)].sort()]), "continue-source-file-v1");
}

// Resume may prefer a matching mirror, never use it to renew a playing
// file. The digest already binds the group, height, size, name and audio.
function namedMirror(row: Stream, episode: Video | null, title?: string): boolean {
  const { filename, videoSize, bingeGroup } = row.behaviorHints ?? {};
  if (!videoSize || !filename || !resolutionOf(row) || !releaseClassScore({ name: filename }) ||
      !directPath(row, episode, title)?.endsWith("/" + filename)) return false;
  if (typeof bingeGroup === "string" && bingeGroup.trim()) return true;
  // Two delivery mirrors can omit their group. Their saved digest binds
  // the same bytes, name and installation. Also prove the catalogue member.
  const release = title && directRelease(row, episode, title, undefined, "resume");
  return !!release && !release.unusual;
}

// Only a declared miss takes a size-less proxy out of the reply.
// An unknown service or a duplicate with uncertain identity can still veto it.
function pendingProxy(row: Stream) {
  return !row.behaviorHints?.videoSize && !!row.url?.includes("/api/v1/proxy/") && reportsCacheMiss(row);
}

const serviceBadge = /\[(rd|ad|pm|tb|dl|oc|ed|st|db|pp|putio)([+⚡]?)\]/ig;

// A single installation can list the same complete file through several
// cache services. Keep each service's own file key. Duplicate members of
// one service, missing labels and conflicting selectors stay ambiguous.
function distinctProxyServices(rows: Stream[], base: string, episode: Video | null, at: number, title?: string) {
  if (rows.length < 2) return true;
  const seen = new Set<string>();
  for (const row of rows) {
    const badges = typeof row.name === "string" ? [...row.name.matchAll(serviceBadge)] : [];
    const service = badges[0]?.[1].toLowerCase();
    if (badges.length !== 1 || !service || !badges[0][2] || seen.has(service) ||
        !row.url?.includes("/api/v1/proxy/") || row.behaviorHints?.videoSize != null ||
        row.behaviorHints?.videoHash !== rows[0].behaviorHints?.videoHash ||
        !fileKey(base, row, episode, at, "resume", title) ||
        new URL(row.url).origin !== new URL(rows[0].url!).origin) return false;
    seen.add(service);
  }
  return true;
}

// Count against the original reply before a filter or a ranking choice hides a duplicate.
export function playedFile(groups: StreamGroup[], row: Stream, episode: Video | null, at = Date.now(), renewing: boolean | "resume" = false, title?: string): string | undefined {
  const owners = groups.filter(group => group.streams.includes(row));
  if (owners.length !== 1 || owners[0].incompleteIdentity) return;
  const { transportUrl, streams } = owners[0];
  const key = fileKey(transportUrl, row, episode, at, renewing, title);
  const address = row.url && canonicalAddress(row.url);
  const { filename, videoSize } = row.behaviorHints ?? {};
  if (renewing === "resume" && filename && !videoSize && row.url?.includes("/api/v1/proxy/") &&
      !distinctProxyServices(streams.filter(other => other.behaviorHints?.filename === filename && !pendingProxy(other)),
        transportUrl, episode, at, title)) return;
  const addressRows = address && groups.flatMap(group => group.streams)
    .filter(other => other.url && canonicalAddress(other.url) === address && (renewing !== "resume" || !pendingProxy(other)));
  const addressOkay = !addressRows || addressRows.length === 1 ||
    (renewing === "resume" && sameResumeAddress(addressRows, episode, title, at));
  if (!key || !address || groups.filter(group => group.transportUrl === transportUrl).length !== 1 || !addressOkay ||
      ((renewing === true || !namedMirror(row, episode, title)) &&
        streams.some(other => other !== row && fileKey(transportUrl, other, episode, at, renewing, title) === key))) return;
  return key;
}

export function preferredFile(groups: StreamGroup[], key: string, episode: Video | null, allowed: (row: Stream) => boolean, renewing: boolean | "resume" = false, title?: string) {
  const digest = key.split(":")[0];
  const now = Date.now();
  const matches = groups.flatMap(group => group.streams.filter(row => fileKey(group.transportUrl, row, episode, now, renewing, title) === digest));
  // The same service can switch its cache marker between listings. Test
  // the other spelling against the entire saved key, never a looser tier.
  if (!matches.length && renewing === "resume" && resumeEvidence(key).named) {
    const aliases = groups.flatMap(group => group.streams.filter(row => {
      const size = row.behaviorHints?.videoSize;
      if (row.infoHash || !size || !Number.isSafeInteger(size) || size < 1 ||
          typeof row.name !== "string" || !sameResumeName(key, row)) return false;
      const tags = [...row.name.matchAll(serviceBadge)];
      if (tags.length !== 1 || !tags[0][2]) return false;
      const name = row.name.replace(tags[0][0], "[" + tags[0][1] + (tags[0][2] === "+" ? "⚡" : "+") + "]");
      return fileKey(group.transportUrl, { ...row, name }, episode, now, renewing, title) === digest;
    }));
    const [row] = aliases;
    if (aliases.length === 1 && allowed(row) && playedFile(groups, row, episode, now, renewing, title)) return row;
    return;
  }
  if (matches.length > 1 && (renewing === true || !matches.every(row => namedMirror(row, episode, title)))) return;
  const row = matches.find(allowed);
  return row && playedFile(groups, row, episode, now, renewing, title) === digest ? row : undefined;
}

// A label can describe the series or the selected episode itself. Remove
// those names before checking the rest of the line for bonus material.
const extra = /\b(?:teasers?|featurettes?|making of|behind the scenes|deleted scenes?|interviews?|(?:audio descriptions?|descriptive audio) only|gag reels?|sneak peeks?|clips?|promos?|recaps?|trailers?|outtakes?|commentary)\b/;

const countries = "uk us usa au ca nz in jp kr fr de es br it".split(" ");
const countryTag = new RegExp(" (?:" + countries.join("|") + ")$");

/** Same-list repair may compare identical printed members even if the
 * catalogue is missing the film year or gives the premiere of a series.
 * A new Resume request still needs independent, current title evidence. */
export function directRelease(row: Stream, episode: Video | null, title: string, year?: string, purpose: boolean | "resume" = false) {
  const sameListing = purpose === true;
  const path = directPath(row, episode, title);
  if (!path || row.infoHash || row.fileIdx !== undefined ||
      !fileKey("", row, episode, Date.now(), purpose === "resume" ? "catalogue" : "mounted", title)) return;
  const last = path.slice(path.lastIndexOf("/") + 1);
  const hinted = row.behaviorHints?.filename;
  const printed = (member: string) => [row.title, row.description].some(field =>
    typeof field === "string" && field.split(/[\r\n]/).some(line => line.trim() === member));
  const file = hinted ?? (sameListing && printed(last) ? last : undefined);
  if (typeof file !== "string" || !file || !/\.(?:mp4|m4v|webm|mov|mkv)$/i.test(file)) return;
  // The viewer's played file is evidence even when it lacks a release-format
  // label. A fresh provider substitution still needs a known picture floor.
  const credit = releaseCredit(file);
  const grade = releaseClassScore({ name: file });
  const fileHeight = resolutionOf({ name: file });
  // A provider can put the only picture label beside the named file.
  // Keep conflicting measurements out of automatic substitutions.
  const declaredHeight = fileHeight ?? (purpose ? resolutionOf(row) : null);
  if (!fileHeight && declaredHeight && conflictingResolutions(row)) return;
  if (purpose === "resume" ? grade <= 0 && !credit : grade <= 0 || !declaredHeight) return;
  const size = row.behaviorHints?.videoSize;
  // A generic endpoint cannot override a readable, contradictory name.
  if (last !== file) {
    if ((!sameListing && purpose !== "resume") || !printedMember(row, episode, path, purpose === "resume")) return;
  }
  const words = catalogueWords;
  const catalogueName = words(title), leaf = words(file);
  if (!catalogueName) return;
  let name = catalogueName;
  const named = leaf.startsWith(name + " ");
  if (!named) {
    // A viewer can have played a translated or shorter filename. Only a
    // saved choice can match it, and the identity includes that printed name.
    if (purpose !== "resume") return;
    const firstTag = episode ? / (?:s\d{1,3} ?e\d{1,4}|\d{1,2}x\d{1,4})\b/ :
      / (?:(?:19|20)\d{2}|(?:2160|1440|1080|720|576|540|480)p|4k|uhd|web|bluray)\b/;
    const start = leaf.search(firstTag);
    if (start <= 0) return;
    name = leaf.slice(0, start).replace(/ (?:19|20)\d{2}$/, "");
    if (!name || name.startsWith(catalogueName.replace(/^(?:the|a|an) /, "") + " ") && countryTag.test(name) ||
        countryTag.test(catalogueName) && countryTag.test(name) && name.replace(countryTag, "") === catalogueName.replace(countryTag, "")) return;
  }
  let rest = leaf.slice(name.length + 1);
  if (episode && named && purpose === "resume" && !countryTag.test(name)) {
    const region = rest.split(" ", 1)[0];
    if (countryTag.test(" " + region)) {
      name += " " + region;
      rest = rest.slice(region.length + 1);
    }
  }
  // Read a year only after the complete title (including e.g. Space: 1999).
  const catalogue = typeof year === "string" && year.match(/(?:19|20)\d\d/)?.[0];
  const dated = /^(?:19|20)\d\d(?= )/.exec(rest)?.[0];
  const otherYear = dated && catalogue && dated !== catalogue;
  if (otherYear && (episode && purpose !== "resume" ? !sameListing || Number(dated) < Number(catalogue) :
      Math.abs(Number(dated) - Number(catalogue)) > 1)) return;
  const marker = dated ? rest.slice(5) : rest;
  if (episode) {
    const number = /^(?:s(\d+) ?e(\d+)|(\d+)x(\d+))\b/.exec(marker);
    if (!number || +(number[1] ?? number[3]) !== episode.season || +(number[2] ?? number[4]) !== episode.episode) return;
  } else if (!dated && !((sameListing || purpose === "resume") && /^(?:\d{3,4}p|4k|uhd|web|bluray)\b/.test(marker))) return;
  // Only classify text after the catalogue name. "The Interview" may
  // be the film itself; "Film.2024.Interview" is a separate clip.
  const caption = words(episode?.title ?? "");
  const stem = marker.replace(/ \w+$/, "").replace(/ [a-z0-9]+$/, match =>
    credit && match === " " + credit ? "" : match);
  const suffix = caption ? (" " + stem + " ").replace(" " + caption + " ", " ") : stem;
  if (extra.test(suffix)) return;
  // The catalogue can omit an episode title such as "The Cam". Keep explicit
  // camera tags, and require a normal source after the height before trimming it.
  const technical = episode && purpose === "resume" && /\b(?:\d{3,4}p|4k|uhd)\b.*\b(?:web(?:dl|rip)?|blu ?ray|hdtv|bdrip)\b/.exec(suffix);
  const tags = technical && !/\b(?:hd ?(?:cam(?:rip)?|ts|tc)|hq ?cam(?:rip)?)\b/.test(suffix.slice(0, technical.index))
    ? suffix.slice(technical.index) : suffix;
  const headings = new Set([name, leaf]);
  if (dated) headings.add(name + " " + dated);
  if (episode) headings.add(name + " " + rest.split(" ", dated ? 2 : 1).join(" "));
  let unusual = false;
  const own = [name, words(episode?.title ?? "")].filter(Boolean);
  if (row.name != null && typeof row.name !== "string") return;
  let badge = [...(row.name ?? "").matchAll(serviceBadge)][0]?.[0].toLowerCase();
  const labels = withoutCollectionHeadings(row, episode);
  for (const field of [labels.title, labels.description]) {
    if (field != null && typeof field !== "string") return;
    for (const text of field?.split(/[\r\n]/) ?? []) {
      const line = text.replace(file, " ");
      const said = words(line);
      if (!said || headings.has(said) || said === words(row.name ?? "")) continue;
      // A provider can add size, quality, source and audio lines to an exact
      // named file. A second member, transport or edition is not decoration.
      const other = own.reduce((rest, item) => rest.replace(" " + item + " ", " | "), " " + said + " ");
      const height = resolutionOf({ name: line });
      if (/\.(?:mp4|m4v|webm|mov|mkv|avi)\b|\b(?:p2p|torrent|magnet|uncached|download)\b/i.test(line) ||
          (height && pictureClass(height) !== pictureClass(declaredHeight)) || extra.test(other)) return;
      const badges = [...line.matchAll(serviceBadge)];
      if (badges.length) {
        const claim = badges[0][0].toLowerCase();
        if (badges.length !== 1 || !badges[0][2] || (badge ? claim !== badge : !sameListing) ||
            !/^\s*\d+(?:[.,]\d+)?\s*[kmgt]i?b\s*$/i.test(line.replace(serviceBadge, ""))) return;
        badge = claim;
      }
      const suffix = (" " + said + " ").split(" " + name + " ")[1]?.trim();
      if (sameListing && episode && suffix && /^\d{1,3}$/.test(suffix) && +suffix !== episode.episode) {
        // A display-only absolute number ranks behind a clean heading.
        // The complete filename has already proved the season and episode.
        unusual = true;
        continue;
      }
      const claim = /^(?:19|20)\d\d\b/.exec(suffix ?? "")?.[0];
      const sequel = /^(?:(part|chapter|volume|vol) )?(\d{1,3}|[ivx]{1,5})(?: ((?:19|20)\d\d))?(?= |$)/.exec(suffix ?? "");
      if ((sequel && (sequel[1] || (episode ? +sequel[2] !== episode.episode : !/^(?:0?1|i)$/.test(sequel[2])) ||
              (sequel[3] && sequel[3] !== (dated ?? catalogue)))) ||
          (claim && (dated || catalogue) && claim !== (dated || catalogue)) ||
          /^(?:uk|us|usa|au|ca|nz|in|jp|kr|fr|de|es|br|it)\b/.test(suffix ?? "")) return;
      if (suffix === undefined && !/^(?:audio|size|quality|source)\s*[:=]/i.test(line.trim()) &&
          /^.*\p{L}.* (?:19|20)\d\d\b/u.test(said)) unusual = true;
    }
  }
  const link = new URL(row.url!);
  const route = path.startsWith("/api/v1/proxy/") ? "proxy" : path.startsWith("/api/v1/debrid/playback/") ? "playback" :
    resolverRoute(path) ?? "direct";
  // An opaque routing component is not a title. Any explicit film heading
  // naming a second year or media file is contradictory evidence.
  if (!episode) for (const folder of path.split("/").slice(0, -1)) {
    if (/(?:^|\W)(?:19|20)\d\d(?:\W|$)|\.(?:mp4|m4v|webm|mov|mkv)$/i.test(folder) && !headings.has(words(folder))) return;
  }
  const group = row.behaviorHints?.bingeGroup;
  if (group !== undefined && typeof group !== "string") return;
  const exact = !group?.trim() || !credit || otherYear;
  if (!credit && !size && !(purpose === "resume" && route === "proxy")) return;
  const release = exact ? file : file.replace(/([._])v\d+(?=[._](?:[hx]\.?26[45]|hevc|av1)\b)/i, "$1v").toLowerCase();
  const key = JSON.stringify([link.origin, route, (group && fileNamespace(group)) ?? group, release,
    exact ? row.behaviorHints?.videoSize : null, row.name, linkAvailability(row)]);
  // Compare a changing upload ID only inside the original service,
  // configuration and member selectors. Never use this for link renewal.
  const namespace = group && (fileNamespace(group) ?? namedUploadId(group, file) ?? group);
  const resolver = resolverRoute(path);
  const service = resolver?.replace(/\/[a-f0-9]{40}(?=\/(?:null|\d+)\/\d+\/$)/i, "/{pack}") ?? route;
  // A different pack can use different member indices. Only an exact
  // same-list file and byte count can bridge those independent selectors.
  const pack = resolver?.split("/").slice(0, 5).join("/");
  const copyService = resolver?.split("/").slice(0, 4).join("/") ?? route;
  const fixed = sameListing && !matchesFileQuery(link, episode, "signed")
    ? canonicalJSONHashSync(link.search, "continue-same-list-fields") : undefined;
  const copy = JSON.stringify([link.origin, copyService, namespace, release, row.name, linkAvailability(row), badge, fixed, declaredHeight]);
  // Resume ranks a new, current listing for the same title. The original
  // transport remains part of the exact file key and of in-player renewal.
  const releaseYear = !episode && catalogue ? catalogue : dated ?? catalogue;
  const subject = [name, releaseYear, episode?.season, episode?.episode];
  const previous = resolver ? JSON.stringify([...subject, link.origin, service]) : undefined;
  return { key, file, copy, credit, size, resolver, pack, opaque: last !== file, subject: JSON.stringify(subject), previous,
    name, catalogueTitle: name === catalogueName, releaseYear, catalogue: catalogue || undefined, dated,
    camera: cinemaCopy(tags),
    languages: purpose === "resume" ? resumeAudio(row) : statedAudio(row, true), unusual };
}

type DirectRelease = NonNullable<ReturnType<typeof directRelease>>;

const releaseCredit = (file: string) => {
  const stem = file.replace(/\.[^.]+$/, "");
  const tagged = /(?:-|[\s._])((?!(?:dl|rip|ray|hdr|sdr|uhd|avc|hevc|av1|atmos|aac|[hx]26[45]|\d+p)\b)[a-z0-9][a-z0-9_]{1,39})\[[a-z0-9][a-z0-9_-]{1,39}\]$/i.exec(stem)?.[1];
  if (tagged) return tagged.toLowerCase();
  return /(?:-|\[)(?!(?:dl|rip|ray|hdr|sdr|uhd|avc|hevc|av1|atmos|aac|[hx]26[45]|\d+p)\]?\.)([a-z0-9][a-z0-9_]{1,39})\]?\.[a-z0-9]+$/i
    .exec(file)?.[1].toLowerCase();
};

function memberTextConflict(row: Stream, episode: Video | null) {
  if (!episode) return false;
  const marker = /\b(?:s(\d{1,3})\s*e(\d{1,4})|(\d{1,2})\s*x\s*(\d{1,4})|(?:episode|ep)\s*(\d{1,4}))\b/ig;
  for (const field of [row.title, row.description, row.name]) {
    if (typeof field !== "string") continue;
    for (const found of field.matchAll(marker)) {
      const season = found[1] ?? found[3];
      const number = found[2] ?? found[4] ?? found[5];
      if (number && +number !== episode.episode) return true;
      if (season && episode.season && +season !== episode.season) return true;
    }
  }
  return false;
}

function sameResumeAddress(rows: readonly Stream[], episode: Video | null, title: string | undefined, at = Date.now()) {
  if (!title || rows.length < 2) return false;
  const identities = rows.map(row => {
    const { filename, videoSize, videoHash } = row.behaviorHints ?? {};
    // A same-link mirror must have a measured byte count. An unknown size is
    // still usable as a unique saved proxy, but cannot prove a cross-add-on copy.
    if (!filename || !videoSize || !Number.isSafeInteger(videoSize) || videoSize <= 0 ||
        row.infoHash !== undefined || row.fileIdx !== undefined) return;
    const height = resolutionOf({name:filename}), label = resolutionOf({name:row.name});
    if (height && label && pictureClass(height) !== pictureClass(label)) return;
    const release = directRelease(row, episode, title, undefined, "resume");
    if (!release || release.unusual || memberTextConflict(row, episode) || !fileKey("", row, episode, at, "resume", title)) return;
    return JSON.stringify([filename.toLowerCase(), videoSize, videoHash?.toLowerCase() ?? null,
      resolutionOf(row), releaseClassScore({ name: filename }), [...statedAudio(row, true)].sort(), release.subject,
      release.credit ?? "", linkAvailability(row), release.file, release.size ?? null]);
  });
  return identities.every(identity => identity !== undefined && identity === identities[0]);
}

export function sameCopy(before: DirectRelease, after: DirectRelease) {
  if (before.copy !== after.copy) return false;
  if (before.resolver !== after.resolver) return before.pack !== after.pack &&
    before.file === after.file && !!before.size && before.size === after.size;
  if (before.opaque || after.opaque || !before.credit || !after.credit) return before.file === after.file && !!before.size && !!after.size &&
    Math.abs(before.size - after.size) <= Math.min(before.size, after.size) / 100;
  return true;
}

// Local preferences only. Every candidate still has to pass the current
// provider, file, episode and automatic playback checks before it can play.
const mark = (kind: string, value: string, legacyBase?: string) => legacyBase === undefined ?
  canonicalJSONHashSync(value, "continue-source-" + kind + "-v3") :
  canonicalJSONHashSync([legacyBase, value], "continue-source-" + kind + "-v2");

// An optional witness binds a different spelling to this exact catalogue page
// and episode. Existing choices retain their original edition and team checks.
function catalogueWitness(title: string, year: string | undefined, episode: Video | null, camera: boolean) {
  return "v" + mark("catalogue", JSON.stringify([catalogueWords(title), year, episode?.season, episode?.episode, camera]));
}

export function resumeRelease(row: Stream, episode: Video | null, title: string, year?: string, heard?: string) {
  const release = directRelease(row, episode, title, year, "resume");
  if (!release || release.unusual) return;
  const audio = heard || (release.languages.size === 1 ? [...release.languages][0] : "");
  const choice = [mark("edition", release.file), mark("audio", audio),
    mark("credit", release.credit ?? ""), mark("title", release.subject)];
  if (release.camera || release.catalogue && (!release.catalogueTitle || release.releaseYear !== release.catalogue))
    choice.push(catalogueWitness(title, release.catalogue, episode, release.camera));
  return choice.join(":");
}

// Check the same unfiltered ownership, address and file ambiguity rules as
// playedFile once per listing. A large season pack can have hundreds of rows.
export function listedResumeFiles(groups: StreamGroup[], episode: Video | null, provider: (base: string) => boolean, title?: string) {
  const allowed = new Set<Stream>();
  const owners = groups.filter(group => provider(group.transportUrl));
  if (!owners.length) return allowed;
  const addresses = new Map<string, Stream[]>();
  const routes = new Map<string, string>(), members = new Map<string, string>();
  for (const group of groups) for (const row of group.streams) {
    if (pendingProxy(row)) continue;
    const name = row.behaviorHints?.filename;
    if (name && row.url?.includes("/resolve/")) {
      const path = directPath(row, episode, title);
      const route = path && resolverRoute(path);
      if (route) {
        // Different packs can number the same file differently. Inside a
        // pack both selectors must agree. Never combine services or accounts.
        const parts = route.split("/");
        const account = parts.slice(0, 4).join("/");
        const pack = JSON.stringify([name, parts[4]]);
        const same = (routes.get(name) ?? account) === account && (members.get(pack) ?? route) === route;
        routes.set(name, same ? account : "");
        members.set(pack, route);
      }
    }
    const address = row.url && canonicalAddress(row.url);
    if (address) {
      const mirrors = addresses.get(address);
      if (mirrors) mirrors.push(row);
      else addresses.set(address, [row]);
    }
  }
  const at = Date.now();
  for (const [address, rows] of addresses) {
    if (rows.length > 1 && !sameResumeAddress(rows, episode, title, at)) addresses.delete(address);
  }
  for (const { transportUrl, streams, incompleteIdentity, issue } of owners) {
    if (incompleteIdentity || issue || owners.filter(group => group.transportUrl === transportUrl).length !== 1) continue;
    const counts = new Map<string, number>(), names = new Map<string, Stream[]>();
    const keys = streams.map(row => {
      if (pendingProxy(row)) return;
      const filename = row.behaviorHints?.filename;
      if (filename) {
        const copies = names.get(filename);
        if (copies) copies.push(row);
        else names.set(filename, [row]);
      }
      const key = fileKey(transportUrl, row, episode, at, "resume", title);
      if (key) counts.set(key, (counts.get(key) ?? 0) + 1);
      return key;
    });
    streams.forEach((row, i) => {
      const key = keys[i];
      if (!key) return;
      const address = row.url && canonicalAddress(row.url);
      const { filename, videoSize } = row.behaviorHints ?? {};
      // A new route may be ranked only when the raw list agrees on one member.
      // The exact previously played file was checked before this fallback.
      if (filename && row.url?.includes("/resolve/") && routes.get(filename) === "") return;
      if (filename && !videoSize && row.url?.includes("/api/v1/proxy/") &&
          !distinctProxyServices(names.get(filename)!, transportUrl, episode, at, title)) return;
      if (address && addresses.has(address) && (counts.get(key) === 1 || namedMirror(row, episode, title))) allowed.add(row);
    });
  }
  return allowed;
}

// Used on the raw listing as well as playable rows. A filter hiding this
// file on the original installation is not permission to change providers.
export function sameResumeName(key: string, row: Stream) {
  const name = row.behaviorHints?.filename;
  return typeof name === "string" && mark("edition", name) === key.split(":")[2];
}

// A saved variant can fall back to the exact catalogue spelling on the same
// installation. Do not bridge two regions, translations, sequels or years.
// Derive the few accepted old spellings from this listing, so existing saved
// choices work without storing titles or changing the on-disk format.
function savedVariant(subject: string, release: DirectRelease, episode: Video | null, title: string) {
  if (!release.catalogueTitle || !release.releaseYear) return false;
  const name = catalogueWords(title);
  const matches = (old: string) => !!old && old !== name && mark("title",
    JSON.stringify([old, release.releaseYear, episode?.season, episode?.episode])) === subject;
  if (!episode) return matches(name.replace(/ part (?:one|1|i)$/, ""));
  if (matches(name.replace(/^(?:the|a|an) /, ""))) return true;
  if (/^\p{L}+['’]s\s+/iu.test(title) && matches(name.slice(name.indexOf(" ") + 1))) return true;
  return !countryTag.test(name) && countries.some(region => matches(name + " " + region));
}

export function resumeTier(key: string, base: string, row: Stream, episode: Video | null, title: string, year?: string,
    allowOtherAudio = true, anotherProvider: boolean | "heard" = false, preferred = "", after?: Video) {
  const [, , edition, audio, team, subject, tag, floor] = key.split(":");
  const witness = tag?.startsWith("v") ? tag : undefined;
  const height = witness ? floor : tag;
  const release = directRelease(row, episode, title, year, "resume");
  if (!edition || !release || release.unusual) return;
  const file = release.file;
  const spoken = [...release.languages];
  if (!audio || !team) {
    // The old digest bound the whole label and cannot prove a fallback.
    if (canonicalJSONHashSync([base, release.key, file, spoken.sort()], "continue-source-release-v1") === edition) return 0;
    return;
  }
  // Older choices were bound to their installation. A current named
  // release can also lack a height before the decoder reports a picture.
  // The row proved the new episode in directRelease. Compare its series
  // with the saved subject at the completed episode's coordinates.
  const identity = after ? JSON.stringify([release.name, release.releaseYear, after.season, after.episode]) : release.subject;
  const sameSubject = (origin?: string) => mark("title", identity, origin) === subject ||
    !!release.previous && mark("title", release.previous, origin) === subject;
  const legacyBase = !height && !sameSubject() ? base : undefined;
  const previous = after ?? episode;
  const watchedCamera = !!witness && witness === catalogueWitness(title, release.catalogue, previous, true);
  if (!subject) return;
  if (!sameSubject(legacyBase)) {
    if (!height || anotherProvider) return;
    const plain = witness && release.catalogue && release.catalogueTitle &&
      (!release.dated || !episode && release.dated === release.catalogue) &&
      (watchedCamera || witness === catalogueWitness(title, release.catalogue, previous, false));
    if (!plain && !savedVariant(subject, release, previous, title)) return;
  }
  const exact = mark("edition", file, legacyBase) === edition;
  if (!height && !legacyBase && !exact) return;
  const sameTeam = !!release.credit && mark("credit", release.credit, legacyBase) === team;
  if (anotherProvider && !height) return;
  if (!exact && !sameTeam && release.camera && !watchedCamera) return;
  // With multiple tracks the browser may never identify the one heard.
  // That missing observation cannot conflict with the watched release.
  const unheard = mark("audio", "", legacyBase) === audio;
  const matches = unheard ? exact || sameTeam && !spoken.length || spoken.includes(preferred) :
    spoken.some(code => mark("audio", code, legacyBase) === audio);
  // A provider with no usable listing admits another team only with positive
  // evidence for the watched language. A viewer preference alone is insufficient.
  if (anotherProvider && !exact && !sameTeam && (anotherProvider !== "heard" || unheard || !matches)) return;
  if (spoken.length && !matches) return allowOtherAudio && (exact || sameTeam) ? 6 : undefined;
  // A new badge or a missing audio line never loses the actual file.
  return (exact ? 0 : sameTeam ? 2 : 4) + (matches ? 0 : 1);
}

export function canonicalAddress(address: string) {
  try {
    const url = new URL(address);
    url.searchParams.sort();
    return url.href;
  } catch { return; }
}

// Compare only the exact address that already produced a picture. Keep every
// readable folder and selector. Never open or save the URL used to check labels.
function runningFileKey(base: string, row: Stream, episode: Video | null, at: number, title?: string) {
  if (!row.url?.startsWith("https://")) return;
  const path = row.url.split(/[?#]/, 1)[0];
  const opaque = /\/(?:[a-f0-9]{32}|[a-f0-9]{40}|[a-f0-9]{64}|[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12})$/i.test(path);
  const url = opaque ? path.slice(0, path.lastIndexOf("/") + 1) + "_" + row.url.slice(path.length) : row.url;
  if (!directPath({ ...row, url }, episode, title)) return;
  const address = new URL(url);
  const link = fixedDelivery(address, episode, true);
  if (!link || (!opaque && address.search === link.search)) return;
  const labels = { ...row, url: link.href };
  if (matchesDirectFile(labels, episode, "renewal", undefined, title)) return fileKey(base, labels, episode, at, "mounted", title);
}

/** Retain only one mounted file in memory. A fresh listing may contain both the
 *  failed URL and its replacement. Inspect the whole reply before applying filters. */
export function directFileRecovery(input: {
  selected: Stream;
  episode: Video | null;
  title?: string;
  refreshOpening?: boolean;
  groups: StreamGroup[];
  current: () => boolean;
  refresh: (base: string, signal: AbortSignal, current: () => boolean) => Promise<StreamGroup[]>;
  allowed: (groups: StreamGroup[], row: Stream, runningOnly?: boolean) => boolean;
  accept: (row: Stream, url: string) => void;
}) {
  const { selected, groups, episode, title } = input;
  const owner = groups.find(group => group.streams.includes(selected));
  const resolution = resolutionOf(selected);
  if (!owner?.transportUrl || !selected.url || (!episode && !resolution)) return;
  const base = owner.transportUrl;
  const started = Date.now();
  const verified = matchesDirectFile(selected, episode, "renewal", undefined, title);
  const key = verified ? fileKey(base, selected, episode, started, true, title) : undefined;
  const originalKey = key ?? (verified ? fileKey(base, selected, episode, started, "mounted", title) : undefined);
  const runningOnly = !originalKey;
  const mountedKey = originalKey ?? runningFileKey(base, selected, episode, started, title);
  if (!mountedKey) return;
  // A confirmed web file can move across CDN hosts on the same delivery
  // route. The file key above and the unique reply still have to agree.
  const delivery = (row: Stream) => episode && row.url ? providerEpisodeFile(row, new URL(row.url), episode, true) : undefined;
  const original = delivery(selected);
  const sameDelivery = (row: Stream) => {
    const fresh = delivery(row);
    if (original?.webKind && fresh?.webKind && original.webKind !== fresh.webKind) return false;
    return (!original?.masked && !fresh?.masked) || (original?.movable && fresh?.movable) || original?.route === fresh?.route;
  };
  let mountedUrl = selected.url;
  const used = new Set([canonicalAddress(mountedUrl)]);
  const selection = JSON.stringify(selected);
  let replacement: { row: Stream; receipt: string } | undefined;
  let prior: { url: string; row: typeof replacement } | undefined;
  let requested = false, pending = false, unchanged = false, unavailable = false, retainedOnly = false;
  let lastOpening: string | undefined;
  // Identical repeats cannot authorise a replacement. Every declaration of
  // the mounted address must still agree before it can be reopened in place.
  const listed = (group: StreamGroup, url: string, at: number) => {
    const address = canonicalAddress(url);
    const copies = group.streams.filter(row => row.url && canonicalAddress(row.url) === address);
    return !group.incompleteIdentity && copies.some(row => row.url === url) && copies.every(row =>
      (runningOnly ? row.url === url && runningFileKey(base, row, episode, at, title) === mountedKey :
        fileKey(base, row, episode, at, "mounted", title) === mountedKey) && input.allowed([group], row, runningOnly));
  };
  const current = () => input.current() && groups.includes(owner) && owner.transportUrl === base &&
    owner.streams.includes(selected) && JSON.stringify(selected) === selection &&
    (!replacement || JSON.stringify(replacement.row) === replacement.receipt);
  return {
    current, runningOnly,
    measuredOnly: !key || key !== fileKey(base, selected, episode, started, false, title),
    rememberable: !runningOnly && mountedKey === fileKey(base, selected, episode, started, "resume", title),
    unavailable: () => unavailable,
    retryNow: () => unchanged,
    expired: () => sourceExpired(new URL(mountedUrl), Date.now(), episode),
    // The last automatic read and a manual Retry must both be for the
    // address still mounted. A successful refresh retires the original.
    opening(url: string): boolean {
      if (runningOnly || pending || mountedUrl !== url || !current() || (requested && lastOpening !== url)) return false;
      if (replacement) return lastOpening === url && replacement.row.url === url && !this.expired();
      const address = canonicalAddress(url);
      return selected.url === url &&
        !groups.some(group => (group !== owner && group.transportUrl === base) || group.streams.some(row =>
          row.url && (group !== owner || row.url !== url) && canonicalAddress(row.url) === address)) &&
        listed(owner, url, Date.now());
    },
    // Share the single renewal and its used addresses with running playback.
    // An inconclusive reply cannot change the original opening permission.
    async refreshOpening(url: string, floor: number, signal: AbortSignal, mounted: () => boolean): Promise<string | null> {
      if (!input.refreshOpening || !episode || requested || !this.opening(url) || !key || this.measuredOnly ||
          !resolution || pictureClass(resolution) < pictureClass(floor) || playedFile(groups, selected, episode, started, true, title) !== key) return null;
      lastOpening = url;
      try {
        const fresh = await this.next(floor, signal, mounted);
        if (fresh) lastOpening = fresh;
        return fresh;
      } finally {
        unchanged = unavailable = retainedOnly = false;
      }
    },
    // A transient connection loss can leave the installed file unchanged.
    // An unreachable provider gives no new file identity or permission to switch.
    reopen(url: string) {
      if ((!unchanged && !unavailable && !retainedOnly) || pending || mountedUrl !== url || !current() || sourceExpired(new URL(url), Date.now(), episode)) return false;
      unchanged = unavailable = retainedOnly = false;
      if (!runningOnly) lastOpening = url;
      return true;
    },
    // Only the player can confirm sustained playback on the most recent
    // address. An immediate second failure shares the first attempt's budget.
    rearm(url: string) {
      if (!pending && url === mountedUrl && current()) {
        unchanged = unavailable = retainedOnly = false;
        prior = undefined;
        lastOpening = undefined;
        requested = false;
      }
    },
    // The player may have held this reply while paused. A seek can make it
    // obsolete before it reaches the element. Keep the used signature spent.
    discard(url: string) {
      if (!prior || pending || mountedUrl !== url || !current()) return;
      mountedUrl = prior.url;
      replacement = prior.row;
      prior = undefined;
    },
    confirmed: (row: Stream) => replacement?.row === row && current() ? key : undefined,
    async next(floor: number, signal: AbortSignal, mounted: () => boolean) {
      const active = () => !signal.aborted && mounted() && current();
      if (requested || !active()) return null;
      requested = true;
      // Check uniqueness at the original press. The signed URL may since have expired.
      if (!(floor > 0) || !Number.isFinite(floor) || (resolution !== null && pictureClass(resolution) < pictureClass(floor))) return null;
      const renewable = key && playedFile(groups, selected, episode, started, true, title) === key;
      if (!renewable && (groups.some(group => group !== owner && (group.transportUrl === base ||
          group.streams.some(other => other.url === selected.url || (runningOnly && other.url && used.has(canonicalAddress(other.url)))))) ||
          !listed(owner, selected.url!, started))) return null;
      let reply: StreamGroup[];
      pending = true;
      try { reply = await input.refresh(base, signal, active); }
      finally { pending = false; }
      if (!active() || reply.length !== 1 || reply[0].transportUrl !== base || reply[0].incompleteIdentity) return null;
      const { streams, issue } = reply[0];
      if (!streams.length || issue) {
        // Only transport failures from fetchStreams qualify. A successful empty
        // listing, denial, cancellation or malformed reply is not an outage.
        unavailable = !streams.length && (issue === "Could not reach this add-on" ||
          issue === "Request timed out" || /^HTTP (?:408|429|5\d\d)$/.test(issue ?? ""));
        return null;
      }
      const fresh = [{ ...reply[0], streams: reply[0].streams.filter(row => row.url &&
        !used.has(canonicalAddress(row.url))) }];
      const row = renewable ? preferredFile(fresh, key, episode,
        candidate => sameDelivery(candidate) && input.allowed(fresh, candidate), true, title) : undefined;
      if (!active()) return null;
      if (!row?.url) {
        const now = Date.now();
        unchanged = listed(reply[0], mountedUrl, now);
        // Repeated declarations cannot authorise a new link. They can
        // support one more read at the old address if they all agree.
        const originalAddress = canonicalAddress(mountedUrl);
        if (!runningOnly && !unchanged && originalAddress) {
          const activeRow = replacement?.row ?? selected;
          const witness = fileKey(base, activeRow, episode, now, "reopen", title);
          const originalSize = activeRow.behaviorHints?.videoSize;
          const matches = (row: Stream) => {
            const bytes = row.behaviorHints?.videoSize;
            return (!originalSize || !bytes || Math.abs(originalSize - bytes) <= 1) &&
              fileKey(base, row, episode, now, "reopen", title) === witness &&
              sameDelivery(row) && input.allowed(reply, row);
          };
          const copy = witness ? (streams.find(row => row.url && canonicalAddress(row.url) === originalAddress)
            ?? streams.find(matches)) : undefined;
          if (copy?.url) {
            const address = canonicalAddress(copy.url);
            retainedOnly = !!address && streams.every(row => !row.url || canonicalAddress(row.url) !== address || matches(row));
          }
        }
        return null;
      }
      // A re-ordered signature must not disguise an address already attributed to a different file.
      const target = canonicalAddress(row.url);
      if (!target || [...groups, ...reply].some(group => group.streams.some(other =>
          other !== row && other.url && canonicalAddress(other.url) === target))) return null;
      prior = { url: mountedUrl, row: replacement };
      replacement = { row, receipt: JSON.stringify(row) };
      mountedUrl = row.url;
      used.add(target);
      input.accept(row, row.url);
      return row.url;
    },
  };
}
