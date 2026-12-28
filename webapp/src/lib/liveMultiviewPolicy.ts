export const object = (value: unknown): value is Record<string, unknown> =>
  !!value && typeof value === "object" && !Array.isArray(value);
export const indirect = /debrid|torbox|premiumize|offcloud|pikpak|put\.io|torrent|magnet:|acestream|usenet|easynews|nzb|⚡|\[(?:rd|ad|pm|tb|dl|oc|ed|st|db|pp)\+?\]|(?:^|[./?&=_ -])(?:cmd|command|download|resolve|unrestrict|proxy|cached|uncached|instant|p2p)(?:$|[./?&=_ -])/i;

const capField = /^(?:max(?:imum)?(?:simultaneous|concurrent)?(?:streams|connections|decoders|playbacks)|(?:concurrent|simultaneous)?(?:stream|connection|decoder)limit|concurrentstreams)$/;
const activeField = /^active(?:cons|connections|streams)$/;
const group = /^(?:behaviorhints|behaviourhints|limits|rights|permissions|userinfo)$/;

const withdrawnField = (key: string, value: unknown) =>
  (/^(?:is)?(?:withdrawn|cancell?ed|deleted|postponed)$/.test(key) && value !== false) ||
  (key === "status" && typeof value === "string" && /^(withdrawn|cancell?ed|deleted|postponed)$/i.test(value.trim()));

// Preserve an explicit provider refusal when a response is reduced to its
// individual cards. A future release can still be unavailable for playback.
const withheld = new WeakSet<object>();
export function withholdRelease(row: object) { withheld.add(row); }
export function releaseWithheld(row: unknown, depth = 0): boolean {
  if (!object(row) || depth > 3) return false;
  if (withheld.has(row)) return true;
  return Object.entries(row).some(([name, value]) => {
    const key = name.replace(/[\s_.-]/g, "").toLowerCase();
    return withdrawnField(key, value) ||
      (/^(?:is|has)?(?:private|blocked|hidden|restricted|agerestricted|adult|adultcontent|nsfw|spoilers?|geoblocked|regionblocked|regionrestricted)$/.test(key) && value !== false) ||
      (/^(?:is)?(?:visible|public|regionavailable|availableinregion)$/.test(key) && value !== true) ||
      (group.test(key) && releaseWithheld(value, depth + 1));
  });
}

/** Combine all supplied ceilings, including malformed/zero values and duplicate catalogue rows,
 *  conservatively. Four is the wall's hard ceiling, never the viewer's starting allowance. */
export function limit(row: unknown, mode: "listing" | "direct" | "capacity" | "single" | "vod" = "listing"): number {
  let maximum = Infinity, occupied = 0;
  function accepts(fields: unknown, depth: number): boolean {
    if (depth > 3 || !object(fields)) return false;
    for (const [name, value] of Object.entries(fields)) {
      const key = name.replace(/[\s_.-]/g, "").toLowerCase();
      if (capField.test(key) || activeField.test(key)) {
        const n = typeof value === "string" && /^\d+$/.test(value) ? Number(value) : value;
        if (typeof n !== "number" || !Number.isSafeInteger(n) || n < 0) return false;
        if (activeField.test(key)) occupied = Math.max(occupied, n);
        else maximum = Math.min(maximum, n);
      } else if (group.test(key)) {
        if (!accepts(value, depth + 1)) return false;
      } else if (mode === "capacity") continue;
      else if (withdrawnField(key, value)) return false;
      else if (mode === "vod" && /^(?:is)?(?:unavailable|disabled|removed|upcoming|unreleased)$/.test(key)) {
        if (value !== false) return false;
      } else if (mode === "vod" && /^(?:is)?released$/.test(key) && value === false) return false;
      else if ((mode === "vod" || mode === "single") && /^(?:is|has)?(?:adult(?:only|content)?|sensitive(?:content)?|nsfw)$/.test(key)) {
        if (value !== false && value !== 0) return false;
      } else if (mode === "vod" && /^(?:(?:is)?(?:live|linear|scheduled|livestream|livechannel|livetv)|hasscheduledvideos)$/.test(key)) {
        if (value !== false) return false;
      } else if ((mode === "single" || mode === "vod") && /^(?:no|disable|disallow|is|allow|can)?multiview(?:allowed|enabled)?$/.test(key)) continue;
      else if (/^(?:is|has)?(?:drm(?:protected)?|(?:copy)?protected|encrypted|private|blocked|notwebready|restricted|hidden|geoblocked|regionblocked|georestricted|regionrestricted)$/.test(key) ||
          /^(?:no|disable|disallow)(?:play|playback|multiview)$/.test(key)) {
        if (value !== false) return false;
      } else if (/^(?:is|allow|can)?(?:play|playable|playback|multiview|drmfree|live|linear|direct|available|visible|availableinregion|allowed)(?:allowed|enabled)?$/.test(key)) {
        if (value !== true) return false;
      } else if (/^(?:(?:allowed|available|blocked|denied|restricted|excluded)?(?:regions|countries|territories)|(?:geo|region|country)(?:restrictions?|allowlist|blocklist|whitelist|blacklist))$/.test(key)) {
        return false;
      } else if (/^(?:is|allow|can|no|disable|disallow)?(?:recordable|record|recording|timeshift|dvr|capture)(?:allowed|enabled)?$/.test(key) &&
          typeof value === "boolean") {
        // A recording-only restriction is independent of viewing rights.
        continue;
      } else if (mode === "vod" && /^(?:infohash|fileidx|peerid|sources|ytid|nzburls?|debrid|torrent|magnet|sourcetype|externalurl)$/.test(key)) {
        // Ordinary on-demand routes retain the player's existing eligibility and quality checks.
        continue;
      } else if (/^(?:drm|licen[cs]e|encryption|contentprotection|protection|keysystem|widevine|fairplay|playready|clearkey|pssh|proxyheaders|command|externalurl)/.test(key) ||
          /^(?:infohash|fileidx|peerid|sources|headers|ytid|nzburls?|debrid|torrent|magnet|proxy)$/.test(key) ||
          (key === "sourcetype" && (typeof value !== "string" || indirect.test(value)))) {
        return false;
      } else if (mode === "direct") {
        if (name === "url" && !depth) continue;
        if (typeof value !== "string" || value.length > 4096 || indirect.test(value) ||
            /\b(?:drm|widevine|fairplay|playready|encrypted|protected)\b/i.test(value)) return false;
        if (/^(?:type|sourcetype|protocol)$/.test(key)) {
          if (!/^(?:direct|hls|live|https)$/i.test(value)) return false;
        } else if (!/^(?:name|title|description)$/.test(key)) return false;
      }
    }
    return true;
  }
  // No assumption that an in-use slot is ours. A positive count without its ceiling
  // cannot establish spare capacity for another stream.
  if (mode !== "capacity" && releaseWithheld(row)) return 0;
  if (!accepts(row, 0)) return 0;
  // The station menu inspects the selected player and never reserves another connection.
  if (mode === "single" || mode === "vod") return maximum > 0 ? 1 : 0;
  if (occupied && !Number.isFinite(maximum)) return 0;
  return Math.max(0, Math.min(4, maximum - occupied));
}

function headerClaims(headers: Headers) {
  const claims: Record<string, unknown> = Object.create(null);
  for (const [name, raw] of headers) {
    if (!name.startsWith("x-")) continue;
    const value = raw.trim().toLowerCase();
    claims[name.slice(2)] = value === "true" ? true : value === "false" ? false : value;
  }
  return claims;
}

/** A channel veto stops only that selection. An explicit connection limit applies to the provider. */
export function wallHeaders(headers: Headers, single = false) {
  const claims = headerClaims(headers);
  return { capacity: limit(claims, "capacity"), allowed: limit(claims, single ? "single" : "listing") > 0 };
}

export function publicResponse(headers: Headers) {
  try { return !releaseWithheld(headerClaims(headers)); } catch { return false; }
}
export function onDemandHeaders(headers: Headers) {
  try { return onDemandAllowed(headerClaims(headers)); } catch { return false; }
}

// Header and envelope refusals follow only the corresponding in-memory rows.
const hidden = new WeakSet<object>();
export function hideStation(value: object) { hidden.add(value); }
export function stationAllowed(value: unknown) {
  return object(value) && !hidden.has(value) && limit(value, "single") > 0;
}
export function onDemandAllowed(value: unknown) {
  return object(value) && !hidden.has(value) && limit(value, "vod") > 0;
}
export function stationHeaders(headers: Headers) {
  try { return wallHeaders(headers, true).allowed; } catch { return false; }
}
