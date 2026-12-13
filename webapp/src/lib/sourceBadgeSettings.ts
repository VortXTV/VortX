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
const tintable = ["audio", "codec", "direct", "languages", "quality", "range", "seeders", "size", "sourceType"];

export function readTints(raw: unknown): Record<string, string> {
  if (typeof raw !== "string" || raw === "{}") return {};
  try {
    const values = JSON.parse(raw);
    if (!values || typeof values !== "object" || Array.isArray(values)) return {};
    return Object.fromEntries(tintable.filter(key =>
      typeof values[key] === "string" && /^#[0-9a-f]{6}$/i.test(values[key]),
    ).map(key => [key, values[key].toUpperCase()]));
  } catch { return {}; }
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
