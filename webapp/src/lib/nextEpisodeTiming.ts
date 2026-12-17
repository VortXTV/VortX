/** The listing lookup stays separate from opening an admitted link near the end. */
export const PREPARE_FRACTION = 0.4;

/** Without a known length, how far in the next episode is prepared. */
export const DURATIONLESS_PREPARE_SECONDS = 90;

/** The last seconds of an episode, where a preparation that found nothing gets one more try. */
export const NEAR_CREDITS_REMAINING_SECONDS = 100;

/** Without a known length, how far in the near credits try runs. */
export const DURATIONLESS_NEAR_CREDITS_SECONDS = 300;

/** A prepared next episode older than this is never used: its sources are looked up again. */
export const PREPARED_MAX_AGE_MS = 30 * 60_000;

const hasLength = (duration: number): boolean => Number.isFinite(duration) && duration > 0;
const validPosition = (position: number): boolean => Number.isFinite(position) && position >= 0;

/** Whether playback at `position` of `duration` (seconds) has reached the point the next episode is prepared. */
export function preparationDue(position: number, duration: number): boolean {
  if (!validPosition(position)) return false;
  return hasLength(duration) ? position / duration >= PREPARE_FRACTION : position >= DURATIONLESS_PREPARE_SECONDS;
}

/** Whether playback at `position` of `duration` (seconds) is in the last stretch before the credits. */
export function nearCredits(position: number, duration: number): boolean {
  if (!validPosition(position)) return false;
  return hasLength(duration)
    ? duration - position <= NEAR_CREDITS_REMAINING_SECONDS
    : position >= DURATIONLESS_NEAR_CREDITS_SECONDS;
}

/** Whether a next episode prepared at `at` can still be used at `now` (both in milliseconds). */
export function preparedFresh(at: number, now: number): boolean {
  return now >= at && now - at < PREPARED_MAX_AGE_MS;
}

/** Only a known, playing episode can spend the one extra media load. Times are in seconds. */
export function preloadDue(position: number, duration: number): boolean {
  return hasLength(duration) && validPosition(position) && position > 0 && position < duration && duration - position <= 360;
}
