// Coverage can veto an otherwise confirmed end. It never establishes a play by itself.
const minimumCoverage = 0.8;

export function playedMovie(video: HTMLVideoElement): boolean {
  try {
    const ranges = video.played, length = ranges.length, duration = video.duration;
    if (!length || length > 256 || !Number.isFinite(duration) || duration <= 0) return false;
    let covered = 0, start = 0, end = 0;
    for (let index = 0; index < length; index++) {
      start = ranges.start(index);
      const next = ranges.end(index);
      if (!(start >= end && next > start && next <= duration + 0.25)) return false;
      covered += next - start;
      end = next;
    }
    return covered >= minimumCoverage * duration && start < duration * 0.95 && end >= duration - 0.25;
  } catch { return false; }
}

/** The desktop shell samples roughly every five seconds. Credit only new,
 *  contiguous forward time. Never count a jump, the initial offset or a replay
 *  of a section already traversed. This keeps constant space even for long films. */
export function desktopMovieCoverage() {
  let prior: { seconds: number; at: number } | null = null;
  let duration = 0, furthest = 0, covered = 0;
  let beforeCredits = false;
  const interrupt = () => { prior = null; beforeCredits = false; };
  return {
    interrupt,
    sample(seconds: number, total: number) {
      if (!(Number.isFinite(total) && total > 0 && seconds >= 0 && seconds <= total)) return interrupt();
      if (total !== duration) {
        interrupt();
        duration = total;
        furthest = covered = 0;
      }
      const at = performance.now();
      if (prior) {
        const elapsed = (at - prior.at) / 1000, delta = seconds - prior.seconds;
        if (delta < 0 || elapsed <= 0 || elapsed > 15 || delta > elapsed * 2 + 0.5) interrupt();
        else if (delta > 0) {
          covered += Math.max(0, seconds - Math.max(prior.seconds, furthest));
          furthest = Math.max(furthest, seconds);
          beforeCredits ||= prior.seconds < duration * 0.95;
        }
      }
      prior = { seconds, at };
    },
    sufficient: () => beforeCredits && covered >= minimumCoverage * duration,
  };
}
