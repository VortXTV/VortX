export const STYLE = "vortx.streams.badgeStyle";
export const SEEN = "vortx.streams.badgeStyleChooserSeen";
export const TINTS = "vortx.streams.badgeTints";
export const BADGE_KEYS = [STYLE, SEEN, TINTS] as const;
export type BadgeStyle = "classic" | "plain" | "tinted";
export interface BadgeSettings {
  [STYLE]: BadgeStyle;
  [SEEN]: boolean;
  [TINTS]: string;
}

export const BADGE_DEFAULTS: BadgeSettings = { [STYLE]: "classic", [SEEN]: false, [TINTS]: "{}" };
// The browser can extend a proven native profile, but cannot advertise native support.
export const PROFILE_BADGE_SYNC = import.meta.env?.VITE_PROFILE_BADGE_SYNC === "1";
export const PROFILE_BADGE_FIELDS = ["badgeStyle", "badgeStyleChooserSeen", "badgeTints"] as const;

export function profileBadgeRevision(profile: {
  revision?: number; badgeClocks?: unknown; settings: Record<string, unknown>; pending: boolean; locked: boolean; kids: boolean;
}): number | undefined {
  const {revision, settings, pending, locked, kids, badgeClocks} = profile;
  if (badgeClocks !== undefined) {
    if (!badgeClocks || typeof badgeClocks !== "object" || Array.isArray(badgeClocks)) return;
    for (const key of PROFILE_BADGE_FIELDS) {
      const clock = (badgeClocks as Record<string, unknown>)[key];
      if (clock !== undefined && (typeof clock !== "number" || !Number.isSafeInteger(clock) ||
          clock < 0 || clock >= Number.MAX_SAFE_INTEGER)) return;
    }
  }
  return PROFILE_BADGE_SYNC && !pending && !locked && !kids && revision !== undefined &&
    Number.isSafeInteger(revision) && revision >= 0 && Object.keys(badgeLookFromProfile(settings)).length
    ? revision : undefined;
}

const tintable = ["audio", "codec", "direct", "languages", "quality", "range", "seeders", "size", "sourceType"];

function tintMap(raw: unknown): Record<string, string> | undefined {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return;
  const values = raw as Record<string, unknown>;
  const valid: Record<string, string> = {};
  for (const key of tintable) {
    const value = values[key];
    if (typeof value === "string" && /^#[0-9a-f]{6}$/i.test(value)) valid[key] = value.toUpperCase();
  }
  return !Object.keys(values).length || Object.keys(valid).length ? valid : undefined;
}

export function readTints(raw: unknown): Record<string, string> {
  if (typeof raw !== "string" || raw === "{}") return {};
  try { return tintMap(JSON.parse(raw)) ?? {}; } catch { return {}; }
}

// A sparse profile edit must never turn an omitted or invalid field into a default.
export function badgeLookFromProfile(settings: Record<string, unknown>): Partial<BadgeSettings> {
  const result: Partial<BadgeSettings> = {};
  const {badgeStyle: style, badgeStyleChooserSeen: seen, badgeTints} = settings;
  if (style === "classic" || style === "plain" || style === "tinted") result[STYLE] = style;
  if (typeof seen === "boolean") result[SEEN] = seen;
  const tints = tintMap(badgeTints);
  if (tints) result[TINTS] = JSON.stringify(tints);
  return result;
}

export function profileBadgeFields(look: Partial<BadgeSettings>): Record<string, unknown> {
  const result: Record<string, unknown> = {};
  const style = look[STYLE], seen = look[SEEN], raw = look[TINTS];
  if (style === "classic" || style === "plain" || style === "tinted") result.badgeStyle = style;
  if (typeof seen === "boolean") result.badgeStyleChooserSeen = seen;
  if (typeof raw === "string") {
    try {
      const tints = tintMap(JSON.parse(raw));
      if (tints) result.badgeTints = tints;
    } catch { /* A malformed local value is not a reset. */ }
  }
  return result;
}

export function badgeSettings(s: Partial<Record<keyof BadgeSettings, unknown>>): BadgeSettings {
  const style = s[STYLE];
  return {
    [STYLE]: style === "plain" || style === "tinted" ? style : "classic",
    [SEEN]: s[SEEN] === true,
    [TINTS]: JSON.stringify(readTints(s[TINTS])),
  };
}

export function shouldChooseBadges(context: {
  trigger: string; rowCount: number; chooserSeen: boolean; kidsProfile: boolean;
  pinPromptVisible: boolean; profilePickerVisible: boolean; playbackActive: boolean;
}): boolean {
  return context.trigger === "sourceListRowsShown" && context.rowCount > 0 &&
    !context.chooserSeen && !context.kidsProfile && !context.pinPromptVisible &&
    !context.profilePickerVisible && !context.playbackActive;
}

export function chooseBadgeStyle(choice: string): Partial<BadgeSettings> {
  if (choice === "back" || choice === "keep") choice = "classic";
  if (choice !== "classic" && choice !== "plain" && choice !== "tinted") return {};
  return { [STYLE]: choice, [SEEN]: true };
}
