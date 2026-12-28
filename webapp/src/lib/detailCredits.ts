import { plainDisplayText } from "./displayText";
import { castEvidence, sameIDs } from "./castMatches";
import { presentationFacts, recommendationFacts } from "./familyPicker";
import type { Addon, MetaItem, Video } from "./types";

type Credits = NonNullable<MetaItem["detailCredits"]>;
type Row = Record<string, unknown>;
export type DetailPerson = { name: string; ids: string[]; roles: string[]; guest: boolean };
export type DetailCredits = { people: DetailPerson[]; directors: string[]; writers: string[] };

// Keep IDs and episode credits off serialised metadata, saved rows, links and routes.
const sheets = new WeakMap<Credits | Video, DetailCredits>();
const guests = ["guest_stars", "guestStars", "guests", "guestStar", "guest_star"];
const actors = ["cast", "actors", "actor"];
const directors = ["director", "directors"], writers = ["writer", "writers"];
export const creditFields = [...actors, ...guests, ...directors, ...writers, "credits"];
const encoder = new TextEncoder();
const object = (value: unknown) => value && typeof value === "object" && !Array.isArray(value) ? value as Row : undefined;

function creditText(raw: unknown): string | undefined {
  if (typeof raw !== "string" || raw.length > 160 || encoder.encode(raw).length > 160) return;
  const value = raw.trim();
  const safe = (name: string) => !!name && name.toLowerCase() !== "null" && !name.startsWith("/") && !name.includes("://") &&
    !/^[A-Za-z][A-Za-z0-9+.-]*:|[<>@\\\p{Cc}\p{Cf}]|(?:token|auth|password|key)=/iu.test(name);
  if (!safe(value) || !safe(plainDisplayText(value).trim())) return;
  return value;
}

function parse(fields: Row, provider?: Addon) {
  const evidence = castEvidence(provider);
  const billed: DetailPerson[] = [];
  const identities = new Map<string, Set<string>>();
  const links = Array.isArray(fields.links) ? fields.links.slice(0, 256) : [];
  const group = object(fields.credits);
  const nested = group && recommendationFacts(group, true) ? group : undefined;
  function read(keys: string[], add: (name: string, row?: Row) => void) {
    function visit(raw: unknown) {
      const row = object(raw);
      const name = creditText(row ? row.name : raw);
      // Respect restrictions while the original fields are still available.
      if (name && (!row || recommendationFacts(row, true))) add(name, row);
    }
    for (const key of keys) {
      for (const field of [fields[key], nested?.[key]]) {
        if (Array.isArray(field)) field.slice(0, 128).forEach(visit);
        else if (field) visit(field);
      }
    }
    for (const link of links) {
      if (typeof link?.category === "string" && keys.some(key => key.toLowerCase() === link.category.toLowerCase())) visit(link);
    }
  }
  function names(keys: string[]) {
    const result = new Set<string>();
    read(keys, name => { if (result.size < 64) result.add(name); });
    return [...result];
  }
  // Join all supplied namespaces before grouping. A later row can identify two
  // earlier aliases or make an otherwise usable ID ambiguous.
  for (const keys of [actors, guests]) {
    const guest = keys === guests;
    read(keys, (name, row) => {
      if (billed.length >= 256) return;
      const ids = evidence.add(name, row) ?? [];
      const roles = [row?.character, row?.role];
      if (Array.isArray(row?.roles)) for (const role of row.roles.slice(0, 128)) {
        if (object(role) && !recommendationFacts(role, true)) continue;
        roles.push(typeof role === "string" ? role : role?.character, role?.role);
      }
      const parts = [...new Set(roles.map(creditText).filter((part): part is string => !!part))];
      if (ids.length) {
        const group = new Set(ids);
        for (const id of ids) identities.get(id)?.forEach(alias => group.add(alias));
        for (const id of group) identities.set(id, group);
      }
      billed.push({ name, ids, roles: parts, guest });
    });
  }
  const people: DetailPerson[] = [];
  const known = new Map<Set<string>, DetailPerson>();
  const labels = new Set<string>();
  for (const entry of billed) {
    const group = identities.get(entry.ids[0]);
    const ids = group ? [...group] : [];
    if (group && sameIDs(entry.ids, ids)) {
      const person = known.get(group);
      if (person) {
        person.roles = [...new Set([...person.roles, ...entry.roles])];
        // A guest appearance cannot remove a principal billing on the same title.
        person.guest &&= entry.guest;
        continue;
      }
      entry.ids = ids;
      known.set(group, entry);
    } else {
      // No identity inference from display text. Suppress exact duplicate labels
      // only, keeping distinct roles and conflicting people separate and inert.
      entry.ids = [];
      const label = JSON.stringify([entry.guest, entry.name, entry.roles]);
      if (labels.has(label)) continue;
      labels.add(label);
    }
    people.push(entry);
  }
  const sheet = { people, directors: names(directors), writers: names(writers) };
  return { sheet, evidence };
}

/** Keep the legacy summary shape for catalogue consumers. */
export function detailCredits(meta: MetaItem, provider?: Addon): Credits {
  const { sheet, evidence } = parse(presentationFacts(meta) ? meta as unknown as Row : {}, provider);
  const credits = {
    cast: sheet.people.filter(p => !p.guest).slice(0, 64).map(({ name, roles }) => roles.length ? { name, character: roles[0] } : { name }),
    directors: sheet.directors,
    writers: sheet.writers,
  };
  evidence.attach(credits);
  sheets.set(credits, sheet);
  return credits;
}

/** Bind only to exact, unique episodes surviving the series projection. A second
 *  listing keeps its own installation namespace even on a shared title page. */
export function bindEpisodeCredits(source: MetaItem, videos: Video[], provider?: Addon, title?: MetaItem) {
  if (!Array.isArray(source.videos) || !videos.length) return;
  const visible = presentationFacts(source) && (!title || source === title || presentationFacts(title));
  const projected = new Map(videos.map(v => [v.id, v]));
  for (const row of source.videos) {
    const video = projected.get(row?.id);
    if (!video || row.season !== video.season || row.episode !== video.episode) continue;
    const fields = row as unknown as Row;
    sheets.delete(video);
    if (!visible || !presentationFacts(fields)) {
      // This is the new presentation copy from seriesEpisodes. Preserve its route and numbering.
      delete video.overview;
      delete video.description;
      delete video.thumbnail;
      delete video.rating;
    } else if (fields.links || creditFields.some(key => fields[key])) {
      sheets.set(video, parse(fields, provider).sheet);
    }
  }
}

export function creditsFor(meta: MetaItem, episode?: Video) {
  const key = episode ?? meta.detailCredits;
  return key && sheets.get(key);
}

export function creditsForEpisode(video: Video) { return sheets.get(video); }
