// The player time label, the clock and the hold speed pill: pure helpers with no DOM, storage or player.
// Twins: app/SourcesShared/PlayerTimeLabel.swift (PlayerTimeLabelCore) and
// android/app/src/main/kotlin/com/vortx/android/player/PlayerTimeLabel.kt. All three replay
// scripts/tests/fixtures/player-time-label-vectors.json, and scripts/tests/test_player_time_label_twins.py checks
// that they keep the same keys, defaults and copy.
//
// The label beside the progress bar cycles Total, Time left and Ends at. Ends at is the wall clock time the
// title finishes at the current playback rate, so it keeps moving while the player is paused. When the title
// has a known credits segment ahead, Ends at also says when the credits start.

export type TimeLabelMode = "total" | "remaining" | "endsAt";

export const TIME_LABEL_MODES: readonly TimeLabelMode[] = ["total", "remaining", "endsAt"];

/** The device-local keys, the same name on every platform. Never synced: the account's playback parser does
 *  not know them. */
export const PLAYER_TIME_KEYS = {
  timeLabelMode: "vortx.player.timeLabelMode",
  showClock: "vortx.player.showClock",
  holdSpeed: "vortx.player.holdSpeed",
} as const;

/** The web settings fields (vortx.web.settings.v1) that hold the same three values. */
export const PLAYER_TIME_WEB_FIELDS = {
  timeLabelMode: "timeLabelMode",
  showClock: "showClock",
  holdSpeed: "holdSpeed",
} as const;

export const DEFAULT_TIME_LABEL_MODE: TimeLabelMode = "total";
export const DEFAULT_SHOW_CLOCK = false;
export const DEFAULT_HOLD_SPEED = 2;
export const HOLD_SPEED_CHOICES: readonly number[] = [1.5, 2, 2.5, 3];

/** How close a stored speed must be to a choice to count as that choice. */
const HOLD_SPEED_TOLERANCE = 0.001;

export const TIME_LABEL_COPY = {
  MODE_TOTAL: "Total",
  MODE_REMAINING: "Time left",
  MODE_ENDS_AT: "Ends at",
  TOTAL_A11Y: "Total time {d}",
  REMAINING_A11Y: "Time left {d}",
  ENDS: "Ends {t}",
  ENDS_A11Y: "Ends at {t}",
  CREDITS: "Credits {t}",
  CREDITS_A11Y: "Credits start at {t}",
  CLOCK_A11Y: "Current time {t}",
  LABEL_HINT: "Switches between total time, time left and the time it ends",
  HOLD_PILL: "{s}x",
  HOLD_PILL_A11Y: "Playing at {s} times speed",
  SETTING_TIME_LABEL: "Time label",
  SETTING_TIME_LABEL_DESCRIPTION: "What the time beside the progress bar shows. Select the time in the player to switch.",
  SETTING_CLOCK: "Show clock",
  SETTING_CLOCK_DESCRIPTION: "Shows the time of day in the player controls.",
  SETTING_HOLD_SPEED: "Hold to speed up",
  SETTING_HOLD_SPEED_DESCRIPTION: "Press and hold the picture to play faster. Let go to return to your speed.",
} as const;

/** How the device writes a time of day: 12 or 24 hours, and the locale's day period symbols and their side. */
export interface ClockStyle {
  uses24Hour: boolean;
  am: string;
  pm: string;
  periodBefore: boolean;
}

export interface LocalClockTime {
  hour: number;
  minute: number;
}

/** Turns an epoch millisecond into the local hour and minute (the device calendar in the app). */
export type LocalTimeOf = (epochMs: number) => LocalClockTime;

/** A known segment; only `credits` matters here. */
export interface TimeLabelSegment {
  kind: string;
  start: number;
}

export interface TimeLabelInput {
  mode: TimeLabelMode;
  positionSeconds: number | null | undefined;
  durationSeconds: number | null | undefined;
  rate: number | null | undefined;
  nowMs: number;
  segments?: readonly TimeLabelSegment[];
}

export interface TimeLabelText {
  text: string;
  accessibility: string;
  credits: string | null;
  creditsAccessibility: string | null;
}

export interface SpokenText {
  text: string;
  accessibility: string;
}

const isFiniteNumber = (value: unknown): value is number => typeof value === "number" && Number.isFinite(value);

const fill = (template: string, key: "d" | "t" | "s", value: string): string => template.replace(`{${key}}`, value);

export function parseTimeLabelMode(raw: unknown): TimeLabelMode {
  return typeof raw === "string" && (TIME_LABEL_MODES as readonly string[]).includes(raw) ? (raw as TimeLabelMode) : DEFAULT_TIME_LABEL_MODE;
}

export function nextTimeLabelMode(mode: TimeLabelMode): TimeLabelMode {
  const at = TIME_LABEL_MODES.indexOf(mode);
  return TIME_LABEL_MODES[(at + 1) % TIME_LABEL_MODES.length] ?? DEFAULT_TIME_LABEL_MODE;
}

export function parseShowClock(raw: unknown): boolean {
  return typeof raw === "boolean" ? raw : DEFAULT_SHOW_CLOCK;
}

export function parseHoldSpeed(raw: unknown): number {
  if (!isFiniteNumber(raw)) return DEFAULT_HOLD_SPEED;
  return HOLD_SPEED_CHOICES.find((choice) => Math.abs(raw - choice) <= HOLD_SPEED_TOLERANCE) ?? DEFAULT_HOLD_SPEED;
}

/** Whole seconds of a media time; unknown or negative is 0. */
const wholeSeconds = (seconds: number | null | undefined): number =>
  isFiniteNumber(seconds) && seconds > 0 ? Math.floor(seconds) : 0;

const isKnownDuration = (duration: number | null | undefined): duration is number => isFiniteNumber(duration) && duration > 0;

const effectiveRate = (rate: number | null | undefined): number => (isFiniteNumber(rate) && rate > 0 ? rate : 1);

const effectivePosition = (position: number | null | undefined, duration: number | null | undefined): number => {
  const at = Math.max(0, isFiniteNumber(position) ? position : 0);
  return isKnownDuration(duration) ? Math.min(at, duration) : at;
};

/** m:ss below an hour, h:mm:ss from an hour. */
export function formatMediaTime(seconds: number | null | undefined): string {
  const s = wholeSeconds(seconds);
  const h = Math.floor(s / 3600);
  const m = Math.floor(s / 60) % 60;
  const x = s % 60;
  const ss = String(x).padStart(2, "0");
  return h ? `${h}:${String(m).padStart(2, "0")}:${ss}` : `${m}:${ss}`;
}

const unit = (count: number, word: string): string => `${count} ${word}${count === 1 ? "" : "s"}`;

/** A duration a screen reader can say: hours and minutes, or minutes and seconds, or seconds. */
export function spokenDuration(seconds: number | null | undefined): string {
  const s = wholeSeconds(seconds);
  const h = Math.floor(s / 3600);
  const m = Math.floor(s / 60) % 60;
  const x = s % 60;
  if (h) return unit(h, "hour") + (m ? ` ${unit(m, "minute")}` : "");
  if (m) return unit(m, "minute") + (x ? ` ${unit(x, "second")}` : "");
  return unit(x, "second");
}

/** Whole seconds left: floor(duration) - floor(position), so position plus time left is the total shown. */
export function remainingSeconds(position: number | null | undefined, duration: number | null | undefined): number | null {
  if (!isKnownDuration(duration)) return null;
  return Math.max(0, Math.floor(duration) - Math.floor(effectivePosition(position, duration)));
}

/** The epoch millisecond the title ends at the current rate. */
export function endsAtMs(
  nowMs: number,
  position: number | null | undefined,
  duration: number | null | undefined,
  rate: number | null | undefined,
): number | null {
  if (!isKnownDuration(duration)) return null;
  return nowMs + Math.floor(((duration - effectivePosition(position, duration)) * 1000) / effectiveRate(rate) + 0.5);
}

/** The earliest credits start after the position and before the end, or null. */
export function creditsStart(
  segments: readonly TimeLabelSegment[] | null | undefined,
  position: number | null | undefined,
  duration: number | null | undefined,
): number | null {
  const at = effectivePosition(position, duration);
  let best: number | null = null;
  for (const segment of segments ?? []) {
    if (segment.kind !== "credits" || !isFiniteNumber(segment.start)) continue;
    if (segment.start <= at || (isKnownDuration(duration) && segment.start >= duration)) continue;
    if (best === null || segment.start < best) best = segment.start;
  }
  return best;
}

/** The epoch millisecond the credits start at the current rate. */
export function creditsAtMs(
  nowMs: number,
  position: number | null | undefined,
  duration: number | null | undefined,
  rate: number | null | undefined,
  start: number,
): number {
  return nowMs + Math.floor(((start - effectivePosition(position, duration)) * 1000) / effectiveRate(rate) + 0.5);
}

/** A wall clock result is shown at the nearest minute. */
export function displayMinute(epochMs: number): number {
  return Math.floor((epochMs + 30000) / 60000) * 60000;
}

/** The current time shows the minute it is in. */
export function clockMinute(epochMs: number): number {
  return Math.floor(epochMs / 60000) * 60000;
}

export function formatClock(hour: number, minute: number, style: ClockStyle): string {
  const mm = String(minute).padStart(2, "0");
  if (style.uses24Hour) return `${String(hour).padStart(2, "0")}:${mm}`;
  const time = `${hour % 12 || 12}:${mm}`;
  const symbol = hour < 12 ? style.am : style.pm;
  if (!symbol) return time;
  return style.periodBefore ? `${symbol} ${time}` : `${time} ${symbol}`;
}

/** The text beside the progress bar for a mode, or null when the duration is unknown (a live stream). */
export function timeLabel(input: TimeLabelInput, style: ClockStyle, localTime: LocalTimeOf): TimeLabelText | null {
  const { mode, positionSeconds, durationSeconds, rate, nowMs } = input;
  if (!isKnownDuration(durationSeconds)) return null;
  const clockAt = (ms: number): string => {
    const local = localTime(displayMinute(ms));
    return formatClock(local.hour, local.minute, style);
  };
  if (mode === "remaining") {
    const left = remainingSeconds(positionSeconds, durationSeconds) ?? 0;
    return {
      text: "-" + formatMediaTime(left),
      accessibility: fill(TIME_LABEL_COPY.REMAINING_A11Y, "d", spokenDuration(left)),
      credits: null,
      creditsAccessibility: null,
    };
  }
  if (mode === "endsAt") {
    const end = clockAt(endsAtMs(nowMs, positionSeconds, durationSeconds, rate) ?? nowMs);
    const start = creditsStart(input.segments, positionSeconds, durationSeconds);
    const credits = start === null ? null : clockAt(creditsAtMs(nowMs, positionSeconds, durationSeconds, rate, start));
    return {
      text: fill(TIME_LABEL_COPY.ENDS, "t", end),
      accessibility: fill(TIME_LABEL_COPY.ENDS_A11Y, "t", end),
      credits: credits === null ? null : fill(TIME_LABEL_COPY.CREDITS, "t", credits),
      creditsAccessibility: credits === null ? null : fill(TIME_LABEL_COPY.CREDITS_A11Y, "t", credits),
    };
  }
  return {
    text: formatMediaTime(durationSeconds),
    accessibility: fill(TIME_LABEL_COPY.TOTAL_A11Y, "d", spokenDuration(durationSeconds)),
    credits: null,
    creditsAccessibility: null,
  };
}

/** The current time of day for the clock in the player controls. */
export function clockLabel(nowMs: number, style: ClockStyle, localTime: LocalTimeOf): SpokenText {
  const local = localTime(clockMinute(nowMs));
  const text = formatClock(local.hour, local.minute, style);
  return { text, accessibility: fill(TIME_LABEL_COPY.CLOCK_A11Y, "t", text) };
}

/** The speed without trailing zeros: 2 is "2", 1.5 is "1.5". */
const speedText = (speed: number): string => String(Number(speed.toFixed(6)));

/** The pill shown while a hold plays faster. */
export function holdPill(speed: number): SpokenText {
  const s = speedText(speed);
  return { text: fill(TIME_LABEL_COPY.HOLD_PILL, "s", s), accessibility: fill(TIME_LABEL_COPY.HOLD_PILL_A11Y, "s", s) };
}

const FALLBACK_CLOCK_STYLE: ClockStyle = { uses24Hour: true, am: "AM", pm: "PM", periodBefore: false };

/** The clock style of a locale (undefined: the device's own), read from Intl. */
export function clockStyleFor(locale?: string): ClockStyle {
  try {
    const hourCycle = new Intl.DateTimeFormat(locale, { hour: "numeric" }).resolvedOptions().hourCycle;
    const twelve = new Intl.DateTimeFormat(locale, { hour: "numeric", minute: "2-digit", hour12: true });
    const partsAt = (hour: number) => twelve.formatToParts(new Date(2000, 0, 1, hour, 0));
    const period = (hour: number) => partsAt(hour).find((part) => part.type === "dayPeriod")?.value ?? "";
    const morning = partsAt(9);
    const periodAt = morning.findIndex((part) => part.type === "dayPeriod");
    const hourAt = morning.findIndex((part) => part.type === "hour");
    return {
      uses24Hour: hourCycle === "h23" || hourCycle === "h24",
      am: period(9),
      pm: period(21),
      periodBefore: periodAt >= 0 && hourAt >= 0 && periodAt < hourAt,
    };
  } catch {
    return FALLBACK_CLOCK_STYLE;
  }
}

/** The device calendar's local hour and minute. */
export function deviceLocalTime(epochMs: number): LocalClockTime {
  const date = new Date(epochMs);
  return { hour: date.getHours(), minute: date.getMinutes() };
}
