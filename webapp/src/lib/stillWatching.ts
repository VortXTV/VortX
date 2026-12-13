// "Still watching?" on the web: the twin of the apps' guard (Apple PlayerScreen.swift noteInteraction,
// maybePromptStillWatching and the binge boundary; Android StillWatching.kt and StillWatchingSettings). Settings are
// vortx.stillWatchingPrompt (default on) and vortx.stillWatchingAfterEpisodes (default 4, never below 1).
//
// Two triggers pause the player and ask: a run of episodes that started by themselves with no press, click or key in
// between, and 4 hours of playing with no activity at all. The guard holds no DOM: the player controls give it a small
// host (clock, pause, resume, show, hide, leave), so every rule here is testable on its own.

/** The episode counts Settings offers. */
export const STILL_WATCHING_EPISODE_CHOICES: readonly number[] = [2, 3, 4, 5, 6, 8, 10];
export const DEFAULT_STILL_WATCHING_AFTER_EPISODES = 4;
const MAX_STILL_WATCHING_AFTER_EPISODES = 100;
/** No activity for this long while playing raises the prompt (the apps' idleWatchTimeout). */
export const STILL_WATCHING_IDLE_MS = 4 * 60 * 60 * 1000;
/** How often the idle deadline is checked (the apps poll every 15 seconds). */
export const STILL_WATCHING_POLL_MS = 15_000;

export const STILL_WATCHING_COPY = {
  title: "Still watching?",
  idle: "Playback paused after a long stretch with no activity.",
  binge: "Paused before the next episode, after several in a row.",
} as const;

/** A stored episode count as a whole number in 1...100; anything that is not a finite number reads as the default. */
export function parseStillWatchingEpisodes(raw: unknown): number {
  if (typeof raw !== "number" || !Number.isFinite(raw)) return DEFAULT_STILL_WATCHING_AFTER_EPISODES;
  return Math.min(Math.max(Math.round(raw), 1), MAX_STILL_WATCHING_AFTER_EPISODES);
}

// Episodes that started by themselves in a row. It lives here, not in the player, because every episode mounts a new
// player; a press, click or key anywhere in the player starts it again.
let streak = 0;

export function bingeStreak(): number {
  return streak;
}

export function resetBingeStreak(): void {
  streak = 0;
}

/** One episode ended and the next would start by itself: count it, and ask first once the count reaches the setting. */
export function bingeBoundary(current: number, enabled: boolean, afterEpisodes: number): { streak: number; prompt: boolean } {
  const next = current + 1;
  return { streak: next, prompt: enabled && next >= Math.max(1, afterEpisodes) };
}

export type StillWatchingReason = "idle" | "binge";

/** What the guard needs from the player. */
export interface StillWatchingHost {
  settings(): { enabled: boolean; afterEpisodes: number };
  now(): number;
  /** Really playing: not paused, seeking, buffering or ended. */
  isPlaying(): boolean;
  pause(): void;
  resume(): void;
  show(reason: StillWatchingReason): void;
  hide(): void;
  /** Leave the player. */
  leave(): void;
}

export interface StillWatchingGuard {
  /** A press, click or key in the player: the viewer is here. */
  noteInteraction(): void;
  /** The episode ended and `next` would start the following one. */
  atEpisodeEnd(next: () => void): void;
  /** The idle poll. */
  tick(): void;
  continueWatching(): void;
  stop(): void;
  isPrompting(): boolean;
}

export function createStillWatchingGuard(host: StillWatchingHost): StillWatchingGuard {
  let deadline = host.now() + STILL_WATCHING_IDLE_MS;
  let prompting = false;
  let pendingNext: (() => void) | null = null;

  const noteInteraction = () => {
    deadline = host.now() + STILL_WATCHING_IDLE_MS;
    resetBingeStreak();
  };
  const present = (reason: StillWatchingReason, next: (() => void) | null) => {
    if (prompting) return;
    pendingNext = next;
    prompting = true;
    host.pause();
    host.show(reason);
  };

  return {
    noteInteraction,
    atEpisodeEnd(next) {
      const { enabled, afterEpisodes } = host.settings();
      const step = bingeBoundary(streak, enabled, afterEpisodes);
      streak = step.streak;
      if (step.prompt) present("binge", next);
      else next();
    },
    tick() {
      if (prompting || !host.settings().enabled || !host.isPlaying()) return;
      if (host.now() >= deadline) present("idle", null);
    },
    continueWatching() {
      if (!prompting) return;
      prompting = false;
      host.hide();
      noteInteraction();
      const next = pendingNext;
      pendingNext = null;
      if (next) next();
      else host.resume();
    },
    stop() {
      if (!prompting) return;
      prompting = false;
      pendingNext = null;
      host.hide();
      host.leave();
    },
    isPrompting: () => prompting,
  };
}
