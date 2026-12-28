import { releaseInstallation } from "../lib/episodeAlerts";
import type { Schedule } from "../lib/guideCorrections";
import type { AgendaMemory } from "../lib/liveAgenda";
import { isOn, LiveReminderPolicy, programmeRefs, type LiveGuideChannel, type LiveGuideProgramme, type LivePrefs } from "../lib/liveGuide";
import { stationAllowed } from "../lib/liveMultiviewPolicy";
import { canonicalJSONHashSync } from "../lib/nativeProfileEvents";
import { localDay, type Release } from "../lib/releaseCalendar";
import type { CalendarBroadcast, CalendarGuide } from "./releaseCalendar";

interface Station {
  key: string;
  label: string;
  channel: LiveGuideChannel;
  listing(): Schedule | undefined;
  open(): void;
}

// Unqualified episode IDs are routinely reused. Require the series ID as
// well, and never carry an opaque reference across installations.
const titleID = /^(?:(?:imdb:)?tt(?!0+$)\d{1,10}|(?:tmdb|tvdb):(?:(?:movie|series|tv|show):)?[1-9]\d{0,9})$/i;
const episodeID = /^(?:(?:imdb:)?tt\d+|(?:tmdb|tvdb):(?:(?:series|tv|show):)?\d+):\d+:\d+$/i;
function matches(row: Release, installation: string, show: LiveGuideProgramme) {
  if (localDay(show.start) !== row.day) return false;
  const refs = programmeRefs(show);
  if (!refs) return false;
  const exact = row.video?.id ?? row.id;
  for (const [name, value] of Object.entries(refs)) {
    if (name === "movieid" && row.type === "movie" && value === row.id) continue;
    if (name === "imdbid" && /^(?:imdb:)?tt\d+$/.test(row.id) && value === row.id.replace(/^imdb:/, "")) continue;
    if ((name === "tmdbid" || name === "tvdbid") && row.id.startsWith(name.slice(0, 4) + ":") &&
        String(value) === row.id.slice(row.id.lastIndexOf(":") + 1)) continue;
    if ((name === "metaid" || name === "titleid") && value === row.id) continue;
    if (name === "videoid" && value === exact) continue;
    if (!row.video) return false;
    if (/^(series|show|parent)id$/.test(name) && value === row.id) continue;
    if (name === "episodeid" && value === exact) continue;
    if (/^season(number)?$/.test(name) && value === row.video.season) continue;
    if (/^episode(number)?$/.test(name) && value === row.video.episode) continue;
    return false;
  }
  if ((titleID.test(show.id) || episodeID.test(show.id)) && show.id !== exact) return false;
  if (row.type === "movie") {
    if ((refs.movieid ?? show.id) !== row.id) return false;
    return titleID.test(row.id) || installation === row.slot.installation;
  }
  if (!row.video || (refs.episodeid ?? show.id) !== exact) return false;
  if (titleID.test(row.id) && exact === row.id + ":" + row.video.season + ":" + row.video.episode) return true;
  return refs.seriesid === row.id && installation === row.slot.installation;
}

export function releaseGuide(current: () => boolean, stations: Station[], live: LivePrefs,
    choices: AgendaMemory, lifetime: number): CalendarGuide {
  const binding = live.reminderBinding;
  return { current, listings(rows, now) {
    const results = new Map<string, CalendarBroadcast[]>();
    if (!rows.length || !current()) return results;
    if (!choices.current()) choices.reload();
    const last = rows[rows.length - 1].day;
    const first = Math.max(now, Date.parse(rows[0].day + "T00:00:00"));
    let inspected = 0;
    outer: for (const station of stations) {
      const { channel } = station;
      const schedule = station.listing();
      if (schedule?.state !== "loaded" || !schedule.attributed || !schedule.stationVerified ||
          schedule.failedAt !== undefined || schedule.corrected || now < schedule.at || now - schedule.at >= lifetime) continue;
      const { list } = schedule;
      let low = 0, high = list.length;
      while (low < high) {
        const mid = (low + high) >>> 1;
        if (list[mid].end <= first) low = mid + 1; else high = mid;
      }
      const installation = releaseInstallation(channel.addonBase);
      for (let i = low; i < list.length && localDay(list[i].start) <= last; i++) {
        if (++inspected > 8192) break outer;
        const show = list[i];
        if (show.estimatedEnd || show.repeat || show.ambiguousStart || show.occurrence?.stationKey !== channel.stationKey ||
            !stationAllowed(show) || list[i + 1]?.ambiguousStart || show.end <= now || show.end <= show.start) continue;
        for (const row of rows) {
          if (!matches(row, installation, show)) continue;
          const admitted = (at: number) => !document.hidden && current() && live.reminderBinding === binding &&
            station.listing() === schedule && list[i] === show && at >= schedule.at && at < schedule.at + lifetime &&
            at < show.end && stationAllowed(show) && matches(row, installation, show);
          const title = canonicalJSONHashSync([row.provider, row.slot.title], "release-station-v1");
          const preferred = choices.channels.get(title) === station.key;
          const candidate = LiveReminderPolicy.canRemind(show, now) ?
            LiveReminderPolicy.forProgramme(channel, show, live.reminders) : undefined;
          const reminded = !!candidate && LiveReminderPolicy.slot(candidate, live.reminders) === "set";
          const item: CalendarBroadcast = {
            key: show.occurrence.event, label: station.label, preferred,
            start: show.start, end: show.end, expires: schedule.at + lifetime,
            remember: choices.editable ? () => admitted(Date.now()) && choices.current() &&
              choices.correct(title, preferred ? undefined : station.key) : undefined,
            watch: isOn(show, now) ? () => {
              const at = Date.now();
              if (!admitted(at) || !isOn(show, at)) return false;
              station.open();
              return true;
            } : undefined,
            reminded,
            remind: candidate?.event && candidate.channelKey === channel.stationKey ? () => {
              const at = Date.now();
              return admitted(at) && live.toggleListedReminder(candidate, reminded, binding, at);
            } : undefined,
          };
          const matchesForTitle = results.get(row.slot.key) ?? [];
          if (preferred) matchesForTitle.unshift(item); else matchesForTitle.push(item);
          results.set(row.slot.key, matchesForTitle);
        }
      }
    }
    return current() ? results : new Map();
  } };
}
