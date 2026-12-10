import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";

const root = join(import.meta.dirname, "..");
const read = (path) => readFileSync(join(root, path), "utf8");

const npmVersion = "12.2.3";
// Hex of the registry's sha512 integrity for the npm tarball above; Corepack verifies it on install.
const npmSha512 = "a2f98d4517bbe89bdca7513a88e78f43a1fd66be1730eaea81f69e18d86d46f3f75d29762e8fdaf42d4de7f8d194b2ebb2a09e9bfa268067591e96796baca7d5";
// Node 22.24.0 is the newest 22.x security release; older 22.x build hosts are refused.
const nodeVersion = "22.24.0";
const rootDirectory = "webapp";
const buildCommand = "corepack install && corepack npm ci && corepack npm run build";
const buildOutput = "dist";
const skipInstall = "SKIP_DEPENDENCY_INSTALL=1";
// The tools that build (vite) and deploy (wrangler) the Pages site, pinned exactly.
const toolchainPins = { vite: "8.3.8", wrangler: "4.173.1" };
// Published advisories no locked copy may fall inside. Each range is [introduced, first fixed).
const advisories = [
  {
    name: "vite",
    id: "GHSA-p4f5-76q4-ffq7",
    ranges: [["4.0.0", "6.4.6"], ["7.0.0", "7.3.8"], ["8.0.0", "8.1.7"], ["8.2.0", "8.2.5"], ["8.3.0", "8.3.7"]],
  },
  // Reached through wrangler's local runtime (miniflare).
  {
    name: "ws",
    id: "GHSA-37g9-w4hg-h9qr",
    ranges: [["0.0.0", "5.2.8"], ["6.0.0", "6.2.7"], ["7.0.0", "7.5.14"], ["8.0.0", "8.23.0"]],
  },
];

const packageJson = JSON.parse(read("package.json"));
const lock = JSON.parse(read("package-lock.json"));
const readme = read("README.md");
const wrangler = read("wrangler.toml");

assert.equal(
  packageJson.packageManager,
  `npm@${npmVersion}+sha512.${npmSha512}`,
  `packageManager must pin npm ${npmVersion} with its registry integrity hash`,
);
assert.equal(packageJson.engines.node, `>=${nodeVersion}`);
assert.equal(packageJson.engines.npm, npmVersion);
assert.equal(packageJson.devEngines.runtime.version, `>=${nodeVersion}`);
assert.equal(packageJson.devEngines.runtime.onFail, "error");
assert.equal(packageJson.devEngines.packageManager.version, npmVersion);
assert.equal(packageJson.devEngines.packageManager.onFail, "error");
assert.equal(lock.packages[""].engines.node, `>=${nodeVersion}`);
assert.equal(lock.packages[""].engines.npm, npmVersion);
assert.equal(read(".node-version").trim(), nodeVersion);
assert.equal(read(".npmrc").trim(), "engine-strict=true");

for (const name of Object.keys(packageJson.dependencies ?? {})) {
  assert.ok(!name.startsWith("@types/"), `${name} only carries types and belongs in devDependencies`);
}
for (const [name, version] of Object.entries(toolchainPins)) {
  assert.equal(packageJson.devDependencies[name], version, `package.json must pin ${name} exactly to ${version}`);
  assert.equal(lock.packages[""].devDependencies[name], version, `lock root must pin ${name} exactly to ${version}`);
  assert.equal(lock.packages[`node_modules/${name}`]?.version, version, `lock must resolve ${name} ${version}`);
}

const versionParts = (version) => {
  const match = /^(\d+)\.(\d+)\.(\d+)(-[0-9A-Za-z.-]+)?$/.exec(version ?? "");
  assert.ok(match, `locked version ${version} is not comparable`);
  return { core: match.slice(1, 4).map(Number), prerelease: Boolean(match[4]) };
};
const compareVersions = (left, right) => {
  const a = versionParts(left), b = versionParts(right);
  for (let index = 0; index < 3; index++) if (a.core[index] !== b.core[index]) return Math.sign(a.core[index] - b.core[index]);
  return Number(b.prerelease) - Number(a.prerelease);
};
for (const { name, id, ranges } of advisories) {
  const copies = Object.entries(lock.packages).filter(([path]) => path.endsWith(`node_modules/${name}`));
  assert.ok(copies.length > 0, `${id}: no locked ${name} found, so the advisory check would prove nothing`);
  for (const [path, entry] of copies) {
    const affected = ranges.find(([introduced, fixed]) => compareVersions(entry.version, introduced) >= 0 && compareVersions(entry.version, fixed) < 0);
    assert.ok(!affected, `${path} ${entry.version} is inside ${id} (fixed in ${affected?.[1]})`);
  }
}
assert.equal(
  packageJson.scripts.test,
  "node scripts/cloudflare-pages-contract.test.mjs && node --test src/lib/*.test.mjs src/views/login.auth-adoption.test.mjs",
);
assert.equal(
  packageJson.scripts.deploy,
  "tsc && vite build && wrangler pages deploy dist --project-name=vortx-web",
);
assert.doesNotMatch(
  `${packageJson.scripts.test}\n${packageJson.scripts.deploy}`,
  /(^|[;&|]\s*)npm\s+run\b/,
  "scripts entered through Corepack must not escape to Node's bundled npm",
);

for (const [label, value] of [
  ["Pages root directory", rootDirectory],
  ["Pages build command", buildCommand],
  ["Pages build output", buildOutput],
  ["Pages dependency-install override", skipInstall],
]) {
  assert.ok(readme.includes(`\`${value}\``), `${label} is missing from README.md`);
  assert.ok(wrangler.includes(value), `${label} is missing from wrangler.toml guidance`);
}

assert.match(
  readme,
  /SKIP_DEPENDENCY_INSTALL[\s\S]*Pages build-system setting/,
  "README must identify SKIP_DEPENDENCY_INSTALL as a Pages build-system setting",
);
assert.ok(
  readme.includes("`wrangler.toml` cannot configure those Git-connected build settings"),
  "README must not imply Wrangler controls Git-connected Pages build settings",
);
assert.match(
  wrangler,
  /dashboard-only settings/,
  "Wrangler guidance must identify the dashboard-only settings",
);

// HTTPS fetch permission does not authorize the separate WSS scheme used by live sync.
const headers = read("public/_headers");
const csp = headers.match(/^\s*Content-Security-Policy:\s*(.+)$/m)?.[1];
assert.ok(csp, "Pages must publish a content security policy");
const connectSources = csp.split(";").map((entry) => entry.trim()).find((entry) => entry.startsWith("connect-src "))?.split(/\s+/).slice(1) ?? [];
assert.ok(connectSources.includes("wss://api.vortx.tv"), "live account sync must be allowed to connect to the API WebSocket");
assert.ok(!connectSources.includes("wss:") && !connectSources.includes("*"), "the WebSocket allowance must stay limited to the VortX API");
// Plain HTTP is allowed only for the desktop shell: its numeric-loopback streaming server and Tauri's
// Windows IPC endpoint. Nothing else.
assert.ok(connectSources.includes("http://127.0.0.1:*"), "the desktop shell must reach its loopback streaming server");
assert.ok(!connectSources.some((source) => source === "http:" || /^http:\/\/(?!127\.0\.0\.1:\*$|ipc\.localhost$)/.test(source)),
  "no other plain-HTTP origin may be allowed");
assert.match(
  read("src/lib/vault.ts"),
  /new URL\("\/v1\/sync\/connect", API\)[\s\S]*?url\.protocol = "wss:"/,
  "the CSP allowance must match the actual live sync transport",
);
