"use strict";
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const source = fs.readFileSync(path.join(__dirname, "../app/Sources/Player/MPVMetalViewController.swift"), "utf8");
const seekStart = source.indexOf("func seek(by seconds: Double)");
const seekEnd = source.indexOf("\n    }", seekStart);
assert(seekStart !== -1 && seekEnd > seekStart);
const relative = source.slice(seekStart, seekEnd);
const ordered = ["cancelCacheReanchorForExplicitSeek()", "supersedeSeekEOFRecoveryForExplicitSeek()",
    "let owner = callbackLoadToken(requiresLoadedFile: true)",
    "let target = max(0, position + seconds)", "let wasPaused = getFlag(MPVProperty.pause)",
    "let needsSeekRefill = position.isFinite && seconds.isFinite && target.isFinite && seekTargetOutsideCache(target)",
    "if needsSeekRefill {", "armSeekCacheHold()", "lastOutOfWindowSeekTarget = target",
    'command("seek", args: [String(format: "%.1f", seconds), "relative"]',
    "if status < 0 || owner == nil { self.releaseSeekCacheHoldIfArmed() }",
    "guard status >= 0, let owner, position.isFinite, seconds.isFinite else { return }",
    "if needsSeekRefill { self.armSeekRefillWatchdog(owner: owner) }",
    "owner: owner, target: target, wasPaused: wasPaused"];
let cursor = -1;
for (const token of ordered) {
    const next = relative.indexOf(token, cursor + 1);
    assert(next > cursor, `relative seek must preserve ordered ownership and cache decision: ${token}`);
    cursor = next;
}
assert(!relative.includes('setFlag(MPVProperty.pause'), "relative refill must not change viewer pause intent");
const watchdog = source.slice(source.indexOf("private func scheduleSeekRefillWatchdogCheck"), source.indexOf("private func getDouble"));
cursor = -1;
for (const token of ["self.seekRefillWatchdogGeneration == generation",
    "self.callbackLoadToken(requiresLoadedFile: true) == owner", "command.generation == self.seekRefillCommandGeneration",
    "if self.getFlag(MPVProperty.pause) || !command.observed", "if stillBuffering == false",
    "self.releaseSeekCacheHoldIfArmed()", "guard stillBuffering == true", "forwardCache.isFinite",
    "self.seekRefillRecoveriesThisSeek < Self.seekRefillMaxRecoveries", "self.seekRefillRecoveriesThisSeek += 1",
    "self.seekRefillWatchdogGeneration == generation", "self.callbackLoadToken(requiresLoadedFile: true) == owner"]) {
    const next = watchdog.indexOf(token, cursor + 1);
    assert(next > cursor, 'recovery must remain bounded to a stalled active seek at ' + token);
    cursor = next;
}
console.log("PASS relative seek: conditional refill protection, live relative semantics, pause intent, bounded generation-owned recovery");

const tv = fs.readFileSync(path.join(__dirname, "../app/SourcesTV/TVPlayerView.swift"), "utf8");
const switchStart = tv.indexOf("private func switchStream(to stream:");
const sourceSwitch = tv.slice(switchStart, tv.indexOf("curURL = newURL", switchStart));
cursor = -1;
for (const token of ["let viewerWasPaused = !loadFailed && playbackDeadlineClock.isPaused", "let issuedToken = loadIntoPlayer(",
    "} else if issuedToken == nil", "return false", "queueIncomingTransportIntent(paused: viewerWasPaused)",
    "bindIncomingTransportIntent(to: issuedToken)", "if viewerWasPaused { coordinator.player?.pause() }"]) {
    const next = sourceSwitch.indexOf(token, cursor + 1);
    assert(next > cursor, `source switch must preserve admitted explicit pause intent: ${token}`);
    cursor = next;
}
assert(!sourceSwitch.slice(0, sourceSwitch.indexOf("let issuedToken = loadIntoPlayer(")).includes("coordinator.player?.pause()"));
console.log("PASS source switch: no pre-admission pause, explicit intent preserved for both engines and fenced to accepted token");
