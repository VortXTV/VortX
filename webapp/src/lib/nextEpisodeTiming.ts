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

/** A source may run out of frames a little before its stated end. Only follow
 * a moving long episode into the final 2% and 30 seconds. This evidence is for
 * offering Next, never for writing a later position to viewing history. */
export function movingEpisodeEnd(video: HTMLVideoElement): () => boolean {
  let playing = false;
  let last: { time: number; at: number; duration: number; src: string; moving: boolean } | undefined;
  const reset = () => { playing = false; last = undefined; };
  for (const event of ["seeking", "waiting", "error", "loadstart", "emptied"]) video.addEventListener(event, reset);
  video.addEventListener("pause", () => { if (!video.ended) reset(); });
  video.addEventListener("playing", () => { playing = true; });
  video.addEventListener("timeupdate", () => {
    if (video.ended || !playing) return;
    const { currentTime: time, duration, currentSrc: src, playbackRate } = video;
    if (video.paused || video.seeking || video.error || document.hidden || video.readyState < 3 ||
        !src || !video.videoHeight || !video.videoWidth || !hasLength(duration) || duration < 600 ||
        !validPosition(time) || time < duration * 0.95 || time > duration) {
      last = undefined;
      return;
    }
    const at = Date.now();
    const moving = !!last && last.src === src && last.duration === duration && at > last.at && at - last.at <= 2000 &&
      time > last.time && playbackRate > 0 && time - last.time <= (at - last.at) * playbackRate / 1000 + 0.5;
    last = { time, at, duration, src, moving };
  });
  return () => {
    if (!last?.moving) return false;
    const age = Date.now() - last.at;
    return age >= 0 && age <= 2000 && !document.hidden &&
      video.videoHeight > 0 && video.videoWidth > 0 && video.readyState >= 2 && video.currentSrc === last.src &&
      video.duration === last.duration && video.currentTime >= last.time && video.currentTime - last.time <= 1 &&
      video.duration - video.currentTime <= 30 && video.currentTime >= video.duration * 0.98;
  };
}
