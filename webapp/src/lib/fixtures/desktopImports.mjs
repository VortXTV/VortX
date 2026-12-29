import { registerHooks } from "node:module";

// Bare desktop tests run outside the bundler and import the TypeScript bridge directly.
registerHooks({ resolve(specifier, context, next) {
  if (specifier === "./releaseHeights" && context.parentURL === new URL("../desktop.ts", import.meta.url).href) {
    return { url: new URL("../releaseHeights.ts", import.meta.url).href, shortCircuit: true };
  }
  if (specifier === "./archiveSource" && context.parentURL === new URL("../usenetReleaseMemory.ts", import.meta.url).href) {
    return { url: new URL("../archiveSource.ts", import.meta.url).href, shortCircuit: true };
  }
  return next(specifier, context);
} });
