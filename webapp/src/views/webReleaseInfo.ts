// The desktop app loads the hosted site. Only the TV packages bundle the client
// with relative assets. A TV user agent or remote control alone cannot tell us that.
export function webReleaseInfo(webVersion: unknown, base: string | undefined, desktop: boolean) {
  const version = typeof webVersion === "string" && webVersion.length <= 64 &&
    /^(?:0|[1-9]\d*)(?:\.(?:0|[1-9]\d*)){2}(?:-[a-z0-9-]+(?:\.[a-z0-9-]+)*)?(?:\+[a-z0-9-]+(?:\.[a-z0-9-]+)*)?$/i.test(webVersion)
    ? webVersion : "Unavailable";
  const updates = base === "./"
    ? "For TV updates, get a newer package for your model from the original source. The package version is in config.xml for Samsung Tizen or appinfo.json for LG webOS."
    : desktop
      ? "Reopen VortX to load web changes. For the desktop app version, check your installed apps or package manager. Get desktop updates from the original source."
      : "Reload this page after watching to pick up web changes. The web client updates separately from the installed apps.";
  return { version, updates };
}
