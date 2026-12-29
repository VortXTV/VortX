#!/usr/bin/env python3
"""Read-only hosted-CI beta preparation/verification. Never builds or publishes.

Only GET requests are issued. Protected preflight needs only the exact original candidate runs.
prepare writes a new local nine-file upload directory;
verify-draft and verify-published independently authenticate both original CI artifacts.
The existing local Apple verifier supplies package/route inspection, NOT local provenance.
"""
from __future__ import annotations

import argparse
from datetime import datetime, timedelta
import functools
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import pyexpat
import re
import selectors
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import zipfile

REPO = "VortXTV/VortX"
MARKER = "<!-- vortx-distribution: hosted-direct-beta -->"
PROVENANCE = "VortX-Hosted-Direct-Beta-Provenance.json"
SUMS = "SHA256SUMS.txt"
ENGINE = "a3169f338f3f05da4ad3adb39a1e557c3ddcac33"
NATIVE_BETA7_TAG = "v0.5.6-beta.7"
NATIVE_BETA7_ENGINE = "2ea2e0f27dd2e53b7b28228435ca35a70f92831f"
# Beta 11 follows the same reviewed native-only workflows and engine pin as beta 7, with the VortXAetherKit
# framework as a sixth Apple version pair. Both lanes are built at the candidate tag, on the release tag's
# exact commit; the protected release tag is pushed only after a full dry run of this checker passes against
# those builds, so a contract miss can no longer burn the release number (beta 9).
NATIVE_BETA11_TAG = "v0.5.6-beta.11"
NATIVE_BETA11_BUILD_TAG = "v0.5.6-beta.11-candidate.1"
NATIVE_BETA12_TAG = "v0.5.6-beta.12"
NATIVE_BETA13_TAG = "v0.5.6-beta.13"
NATIVE_BETA14_TAG = "v0.5.6-beta.14"
NATIVE_BETA15_TAG = "v0.5.6-beta.15"
# 0.5.8 Beta 1 is the first hosted beta on a newer engine pin. Every earlier tag keeps NATIVE_BETA7_ENGINE.
NATIVE_058_BETA1_TAG = "v0.5.8-beta.1"
NATIVE_058_BETA2_TAG = "v0.5.8-beta.2"
NATIVE_058_TAGS = (NATIVE_058_BETA1_TAG, NATIVE_058_BETA2_TAG)
NATIVE_058_BETA1_ENGINE = "4ad78b652dfa09bc2c4c0f3d6f6cb6bc6e4d87ac"
NATIVE_058_BETA2_ENGINE = "e398eb352b9396ae02e86557a9edd191d51065e9"
# Incremental evidence only. Never admit this tag via a direct release.
NATIVE_058_BETA3_TAG = "v0.5.8-beta.3"
NATIVE_058_BETA4_TAG = "v0.5.8-beta.4"
NATIVE_058_BETA4_ENGINE = "a3664c3cbea4d76655b3a3524178fcad5f6e7cdb"
NATIVE_058_BETA3_ENGINE = "fcd724faaa237604e6309a83b09c471b0d847dc8"
# Final tag -> exact build tag, cross-platform build, local preflight receipt mode.
PROTECTED_RELEASES = {
    NATIVE_BETA12_TAG: ("v0.5.6-beta.12-candidate.3", "283", "beta12-candidate-preflight"),
    NATIVE_BETA13_TAG: ("v0.5.6-beta.13-candidate.1", "285", "beta13-candidate-preflight"),
    NATIVE_BETA14_TAG: ("v0.5.6-beta.14-candidate.2", "293", "beta14-candidate-preflight"),
    NATIVE_BETA15_TAG: ("v0.5.6-beta.15-candidate.6", "301", "beta15-candidate-preflight"),
    # Candidate 1 was cancelled and candidate 2 failed its tvOS build. Only candidate 3 can back Build 303.
    NATIVE_058_BETA1_TAG: ("v0.5.8-beta.1-candidate.3", "303", "beta058-1-candidate-preflight"),
    # Build 306 has two exact original tags. The Android tag is the base for the release verifier.
    NATIVE_058_BETA2_TAG: ("v0.5.8-beta.2-candidate.6", "306", "beta058-2-candidate-preflight"),
}
# Candidate 4 finished Apple. Only CI and verification changed to recover Android on candidate 6.
# Never infer interchangeability from version numbers or accept alternative runs for this pair.
BUILD_306 = {
    "apple": {
        "headBranch": "v0.5.8-beta.2-candidate.4", "tagObjectSha": "01ba1b6a6d07c218b9beb3e0d200722325cf871c",
        "sourceCommit": "5c9ea91bef90d1d081b694aa777f54bc7543a5c1", "sourceTree": "7a4f18b1ead0759feeccc3dcc4121bb016db27d5",
        "workflowId": 293211344, "runId": 49422154529, "attempt": 1, "jobId": 152125103275,
        "artifactId": 16840212918, "artifactSize": 312090175,
        "artifactSha256": "5404cead3cf01ba2cc978355eb59e171c9d733539aa238e1d0c59584decc4bee",
    },
    "android": {
        "headBranch": PROTECTED_RELEASES[NATIVE_058_BETA2_TAG][0], "tagObjectSha": "8797b7edc1b13c6fdf5a27d9edfce86e8a2c11f7",
        "sourceCommit": "1acd7d7ce35ffd63c5df44ba41a426c154330db9", "sourceTree": "2cdbf3e7459c760229c11c040248fd5f932b352f",
        "workflowId": 342394030, "runId": 49486567629, "attempt": 1, "jobId": 152342632511,
        "artifactId": 16856326995, "artifactSize": 281694379,
        "artifactSha256": "c497eaf14b598cf1d518acab8de1cf2b00928cf3dacc0571d5978f9f69c0e581",
    },
}
BUILD_306_REVIEW = {b"scripts/verify-ci-direct-beta.py", b"scripts/tests/test_ci_direct_beta.py"}
BUILD_306_CI = BUILD_306_REVIEW | {
    b".github/workflows/release-tvos.yml", b".github/workflows/android-release.yml",
    b".github/workflows/release-packaging-validation.yml", b"scripts/verify-protected-apple-aether.py",
    b"scripts/tests/test_protected_apple_aether.py",
}
# SHA-256 of the other 4,369 raw NUL-terminated Git entries, including names, types, modes and object IDs.
BUILD_306_PRODUCT = "103c208b0be74a538e5891d33972e665bfdd7da65397a4700ea816bda9af8a35"
NATIVE_BACKUP_CAS_TAGS = (NATIVE_BETA13_TAG, NATIVE_BETA14_TAG, NATIVE_BETA15_TAG, *NATIVE_058_TAGS)
NATIVE_ACCOUNT_REGRESSION_TAGS = (NATIVE_BETA14_TAG, NATIVE_BETA15_TAG, *NATIVE_058_TAGS)
# Tags whose Apple build runs the Beta 15 update, trailer, short history and host preference gates.
BETA15_APPLE_TAGS = (NATIVE_BETA15_TAG, *NATIVE_058_TAGS)
NATIVE_TAGS = (NATIVE_BETA7_TAG, NATIVE_BETA11_TAG, *PROTECTED_RELEASES)
NATIVE_TARGETS = ("VortXiOSNative", "VortXMac", "VortXTV", "VortXTopShelf", "VortXTVLite")
NATIVE_TAG_TARGETS = {tag: NATIVE_TARGETS + (() if tag == NATIVE_BETA7_TAG else ("VortXAetherKit",)) for tag in NATIVE_TAGS}
HISTORICAL_BETA2_ENGINE = "af29b22e4c45740a1f5b6cb415b81f8430f55b9f"
STREMIO = "31c66611822043e089f5819ad232a5df93975873"
BUNDLETOOL_SHA = "a099cfa1543f55593bc2ed16a70a7c67fe54b1747bb7301f37fdfd6d91028e29"
MAX_ARCHIVE = 5 * 1024**3
APPLE_INPUTS = {
    "native_only": True, "release_tag": "", "publish_release": False,
    "publish_existing_055": False, "tvos_test_only": False,
    "recovery_source_commit": "", "resume_handoff": "",
    "mpvkit_artifacts_url": "", "mpvkit_artifacts_sha256": "",
    "apple_only": False, "release_id": "", "altstore_note": "",
}
TOOLS = (
    "scripts/verify-ci-direct-beta.py", "scripts/verify-apple-direct-test-release.py",
    "scripts/verify-native-apple-package.py", "scripts/verify-android-release-signing.sh",
    "scripts/verify-android-release-version.sh", ".github/workflows/release-tvos.yml",
    ".github/workflows/android-release.yml", "app/project.yml", "android/app/build.gradle.kts",
)
BETA12_TOOLS = (
    "scripts/verify-native-engine-abi.sh", "scripts/test-native-cutover-live-abi.sh",
    "scripts/test-native-oauth-intents.sh", "app/Tests/VortxNativeLiveABITests.swift",
    "scripts/run-protected-account-backup-abi.py", "scripts/test-account-backup-repair-live-abi.sh",
    "scripts/test-account-file-repair-service-live-abi.sh", "scripts/test-account-file-restore-live-abi.sh",
    "scripts/test-android-native-sync-host.sh", "android/native-sync-hosted.init.gradle",
    "scripts/verify-protected-apple-aether.py",
)
BETA15_APPLE_TOOLS = (
    "app/SourcesShared/UpdateChecker.swift", "app/SourcesShared/UpdatePromptView.swift",
    "app/SourcesTV/RootTabView.swift", "app/SourcesTV/SettingsView.swift",
    "app/SourcesiOS/VortXiOSApp.swift", "app/SourcesiOS/iOSRootView.swift", "app/SourcesiOS/iOSSettingsView.swift",
    "app/Tests/UpdateCheckerTests.swift", "app/Tests/UpdateNotificationPresentationContractTests.swift",
    "app/Sources/Player/MPVPreviewSeekStormPolicy.swift", "app/Tests/MPVPreviewSeekStormPolicyTests.swift",
    "app/SourcesShared/DiagnosticPlaybackIntegrityPolicy.swift", "app/Tests/PlaybackCompletionEvidenceTests.swift",
    "app/Sources/PlayerScreen.swift", "app/SourcesTV/TVPlayerView.swift",
    "scripts/test-watched-playback-dwell.py", "app/Tests/WatchedPlaybackDwellCallsiteTests.swift",
    "app/SourcesShared/WatchedPlaybackDwell.swift", "app/SourcesShared/CoreModels.swift",
    "app/SourcesShared/VortxNativeHostPreferences.swift", "app/Tests/VortxNativeProfileEditHostTests.swift",
)
APPLE_STEPS = (
    "Select the authenticated native source revision",
    "Bind native acceptance tooling to workflow and source provenance",
    "Record artifact-only dispatch inputs for hosted beta verification",
    "Preflight the engine token (fail closed)",
    "Fetch stremiox-core (private, pinned)", "Fetch vortx-core (private monorepo, pinned)",
    "Promote the vortx-core engine workspace + verify both engines (fail closed)",
    "Select the newest Xcode on the runner", "Show toolchain",
    "Install XcodeGen (pinned release artifact, sha256-verified)",
    "Rust nightly with rust-src (tvOS is a tier 3 target)",
    "Verify complete native engine ABI", "Build native macOS streaming server from the same pin",
    "Verify Apple engine artifacts (fail closed)",
    "Verify native account and episode ABI against the reviewed engine",
    "Fetch the MPVKit-DVFEL artifacts (pinned, sha256-verified)", "Generate the Xcode project",
    "Capture exact native SDK and player inputs before app compilation",
    "Check shared server settings at the iOS 16 deployment target",
    "Smoke-test tvOS launch in a simulator (fail closed)",
    "Build tvOS (Full)", "Build tvOS (Lite)", "Build iOS",
    "Gate iOS-simulator link + dSYM (fail closed)", "Build macOS",
    "Final-sign macOS before native app acceptance", "Verify exact native app selection and linked inputs",
    "Verify tvOS device artifact metadata (fail closed)", "Audit bundle symlinks (fail closed)",
    "Package the IPAs", "Upload the immutable app handoff",
)
ANDROID_STEPS = (
    "Bind the build to the requested release tag (fail closed)",
    "Preflight the engine token (fail closed)", "Preflight release signing inputs (fail closed)",
    "Fetch stremiox-core (private, pinned)", "Fetch vortx-core (private monorepo, pinned)",
    "Promote the vortx-core workspace + record exact private source pins",
    "Build release APKs and Play bundle",
    "Verify native BuildConfig and native-only engine in every Android artifact",
    "Verify pinned production signer on every Android artifact",
    "Verify Play APK remains GPL-native-library free", "Stage verified release assets and provenance",
    "Upload the immutable Android handoff", "Create or append to the draft release",
)
LANES = {
    "apple": ("release-tvos.yml", "build-tvos", "VortX-tvOS-ci", APPLE_STEPS,
              "Upload the immutable app handoff"),
    "android": ("android-release.yml", "release-android", "VortX-Android-release", ANDROID_STEPS,
                "Upload the immutable Android handoff"),
}


# Historical step contracts above are immutable: beta7 follows the reviewed native-only workflows.
NATIVE_BETA7_APPLE_STEPS = ("Preserve the workflow revision's native acceptance tool",) + tuple(
    "Promote the vortx-core engine workspace + verify it (fail closed)"
    if step == "Promote the vortx-core engine workspace + verify both engines (fail closed)" else step
    for step in APPLE_STEPS if step != "Fetch stremiox-core (private, pinned)")
NATIVE_BETA7_ANDROID_STEPS = (
    "Acquire reviewed Android mpv component from the checked-out release source",
    "Build exact host JNI for native sync release tests",
    "Require real native sync revision and account tests before packaging",
    "Retain native sync release JUnit and bounded provenance",
) + tuple(
    {"Promote the vortx-core workspace + record exact private source pins":
         "Promote the vortx-core workspace + record the exact private source pin",
     "Verify native BuildConfig and native-only engine in every Android artifact":
         "Verify native-only engine in every Android artifact"}.get(step, step)
    for step in ANDROID_STEPS if step != "Fetch stremiox-core (private, pinned)")
BETA12_LIVE_ABI = "Verify native account and episode ABI against the reviewed engine"
BETA12_APPLE_GATE = "Verify account backup repair, file service and restore against the packaged SDK"
BETA12_APPLE_EVIDENCE = "Retain account backup ABI evidence"
BETA12_ANDROID_GATE = "Require real native sync revision and account tests before packaging"
BETA12_ANDROID_EVIDENCE = "Retain native sync release JUnit and bounded provenance"
BETA12_AETHER_RESOLVE = "Resolve pinned Apple Aether release packages"
BETA12_AETHER_VERIFY = "Verify packaged Apple Aether linkage"
BETA12_AETHER_EVIDENCE = "Upload protected Apple Aether release evidence"
BETA13_ANDROID_BACKUP_CAS = "Verify protected Android backup format and CAS"
BETA14_ANDROID_REGRESSIONS = "Verify protected Android account setup and release regressions"
BETA15_APPLE_UPDATE = "Verify protected Apple update checking and presentation"
BETA15_APPLE_UPDATE_MARKER = "Apple update checker and presentation contracts: verified"
BETA15_APPLE_TRAILER = "Verify protected Apple trailer seek containment"
BETA15_APPLE_TRAILER_MARKER = "MPVPreviewSeekStormPolicyTests: all checks passed"
BETA15_APPLE_SHORT_HISTORY = "Verify protected Apple short playback history"
BETA15_APPLE_SHORT_HISTORY_MARKER = "PlaybackCompletionEvidenceTests: "
BETA15_APPLE_WATCHED_CALLSITE_MARKER = "PASS: actual iOS/macOS and tvOS watched/EOF/film-exit methods"
BETA15_APPLE_HOST_PREFS_MARKER = "Apple host preference equivalence and conflict diagnostics: verified"
BETA14_ANDROID_SUITES = tuple("com.vortx.android." + name for name in (
    "sync.AndroidRealtimeSyncTest",
    "sync.VortXSessionOwnerTransitionContractTest",
    "engine.NativeAddonAccountReadinessTest",
    "engine.NativeHostDocumentTest",
    "integrations.TraktCredentialTruthTest",
    "integrations.NativeProviderCredentialsTest",
    "update.UpdatePolicyTest",
    "ui.ArtworkFallbackTest",
    "ui.tv.TvPosterLayoutPolicyTest",
    "player.PlayerKeyboardShortcutTest",
    "player.SubtitleAddonHttpTest",
    "downloads.DownloadPlaybackRoutingTest",
    "downloads.DownloadedSeasonBoundaryTest",
))
BETA15_ANDROID_SUITES = BETA14_ANDROID_SUITES + tuple("com.vortx.android." + name for name in (
    "diagnostics.DiagnosticExportTest",
    "profile.ProfileSelectionWiringTest",
    "profile.BackupRecoveryEntryWiringTest",
    "ui.profilepicker.ProfilePickerToolsControllerTest",
    "ui.profilepicker.ProfilePickerToolsRestoreControllerTest",
    "ui.profilepicker.ProfilePickerToolsManagerTest",
    "backup.accountfiles.AccountBackupDocumentsTest",
    "sync.SessionRenewalManagerTest",
    "sync.VortXQrJoinFlowTest",
    "player.PlayerRecoveryParityTest",
    "engine.NativeDurableWatchReceiptJniTest",
))
# 0.5.8 Beta 1 runs the 0.5.7 protected regression set: Beta 15's suites plus the TV player exit contract.
BETA058_ANDROID_SUITES = BETA15_ANDROID_SUITES + ("com.vortx.android.player.PlayerTvExitContractTest",)
ANDROID_DRAFT_STEP = "Create or append to the draft release"
# AetherEngine 7.53.0 and LibDovi 2.1.0 (verify-protected-apple-aether.py AETHER_7_53): the frozen Aether receipt
# of the published tags, 0.5.6 Beta 12 through 0.5.7.
BETA12_AETHER_PACKAGES = {
    "aetherengine": {"version": "7.53.0", "revision": "4a82484b256deb70a2ae80d6923707d1fe54c6e7",
                     "location": "https://github.com/superuser404notfound/AetherEngine"},
    "libdovi": {"version": "2.1.0", "revision": "0d7cce1d6836a30d13a3a2326e50a153af53f014",
                "location": "https://github.com/superuser404notfound/LibDovi"},
}
# 0.5.8 Beta 1 (verify-protected-apple-aether.py AETHER_7_53_GRAPH for refs/tags/v0.5.8-beta.1-candidate.3): the
# same engine, with every package the AetherEngine 7.53.0 graph resolves held to its exact commit and repository.
# LibTrueHD sits behind the TrueHDObjectAudio trait, which is off, and is reviewed absent only.
BETA058_AETHER_PACKAGES = {
    **BETA12_AETHER_PACKAGES,
    "ffmpegbuild": {"version": "3.11.1", "revision": "6b5d084664234649c258248d16111dbac64684be",
                    "location": "https://github.com/superuser404notfound/FFmpegBuild"},
    "smbclient": {"version": "0.3.1", "revision": "e636c2b2458930770932a36d311ec9d478575b90",
                  "location": "https://github.com/kishikawakatsumi/SMBClient"},
}
# Beta 2 candidates .2 and .3 use the four packages resolved by the reviewed Xcode 27.2 packaging run.
# LibTrueHD was absent. A different trait resolution needs review before hosted evidence can be accepted.
BETA058_2_AETHER_PACKAGES = {
    "aetherengine": {"version": "7.82.0", "revision": "422784f7f1309129537f307decddb29acb093062",
                     "location": "https://github.com/superuser404notfound/AetherEngine"},
    "ffmpegbuild": {"version": "4.1.3", "revision": "ed3acf56523c8f8559994484ca5207faee103b0c",
                    "location": "https://github.com/superuser404notfound/FFmpegBuild"},
    "libdovi": {"version": "2.2.0", "revision": "caff700968700467c089a3f38c8b4180620518b5",
                "location": "https://github.com/superuser404notfound/LibDovi"},
    "smbclient": {"version": "0.3.1", "revision": "e636c2b2458930770932a36d311ec9d478575b90",
                  "location": "https://github.com/kishikawakatsumi/SMBClient"},
}
BETA058_4_AETHER_PACKAGES = {
    **BETA058_2_AETHER_PACKAGES,
    "aetherengine": {"version": "7.85.0", "revision": "7e0235fae75e58f2ba6c9ff0fa9aefaca74a5c66",
                     "location": "https://github.com/superuser404notfound/AetherEngine"},
    "ffmpegbuild": {"version": "4.2.2", "revision": "1d079deaf86e1bc54e223951a77920bcb266db05",
                    "location": "https://github.com/superuser404notfound/FFmpegBuild"},
}
BETA058_4_OPTIONAL_TRUEHD = {"version": "3.2.1", "revision": "75d2090039f09a52ac7bcc81e78fb2dafb1371af",
                             "location": "https://github.com/superuser404notfound/LibTrueHD"}
BETA058_AETHER_TRAIT_GATED = {"libtruehd": "absent"}
BETA12_AETHER_APPS = {"tvos-simulator": ("tvos", "simulator"), "ios-simulator": ("ios", "simulator"),
    "tvos": ("tvos", ""), "tvos-lite": ("tvos", ""), "ios": ("ios", ""), "macos": ("macos", "")}
BETA12_AETHER_BINARIES = {"VortXAetherKit", "AetherLibavcodec", "AetherLibavfilter", "AetherLibavformat",
    "AetherLibavutil", "AetherLibdav1d", "AetherLibswresample", "AetherLibswscale", "AetherLibzimg", "AetherLibzvbi"}
BETA12_JNI_CLASSES = {
    "com.vortx.android.sync.VortXSyncManagerBackupRevisionTest": 14,
    "com.vortx.android.sync.NativeAccountSyncTest": 19,
    "com.vortx.android.integrations.NativeProspectiveProviderTest": 2,
    "com.vortx.android.engine.NativeRepositoryMutationJniTest": 18,
    "com.vortx.android.engine.NativeOwnerHistoryJniTest": 5,
    "com.vortx.android.engine.NativeOwnerHistoryCompatibilityTest": 25,
    "com.vortx.android.engine.NativeRawHostPreferencesTest": 22,
    "com.vortx.android.engine.DetachedAccountFileKernelJniTest": 1,
    "com.vortx.android.sync.AccountBackupRepairJniTest": 1,
}
BETA12_JNI_SUBSET = {
    name: count if name != "com.vortx.android.sync.NativeAccountSyncTest" else 13
    for name, count in BETA12_JNI_CLASSES.items()
    if name.rsplit(".", 1)[1] in ("VortXSyncManagerBackupRevisionTest", "NativeAccountSyncTest",
        "NativeRepositoryMutationJniTest", "NativeOwnerHistoryJniTest", "DetachedAccountFileKernelJniTest", "AccountBackupRepairJniTest")
}
BETA12_JNI_TOTAL = sum(BETA12_JNI_CLASSES.values())
BETA12_REAL_JNI = sum(BETA12_JNI_SUBSET.values())
# 0.5.8 Beta 1 runs two more real JNI backup reconcile classes in scripts/test-android-native-sync-host.sh;
# every case in both is real JNI. The Beta 12 table stays the contract of every earlier protected tag.
BETA058_JNI_ADDED = {
    "com.vortx.android.sync.HouseholdOnlyBackupReconcileJniTest": 6,
    "com.vortx.android.sync.AppleShapedBackupReconcileJniTest": 3,
}
BETA058_JNI_CLASSES = {**BETA12_JNI_CLASSES, **BETA058_JNI_ADDED}
BETA058_JNI_SUBSET = {**BETA12_JNI_SUBSET, **BETA058_JNI_ADDED}
# Build 304 adds three real repository mutations. Preserve the earlier class and subset counts.
MUTATION_JNI_CLASS = "com.vortx.android.engine.NativeRepositoryMutationJniTest"
BETA058_2_MUTATION_CASES = {
    "saved poster keys follow live typed membership and retire on profile or parental change",
    "TV series preview preserves a dismissed pause and existing watches with one exact undo",
    "TV series cannot claim a standalone completed film with the same video key",
}
BETA058_4_MUTATION_CASES = {
    "reorder needs the displayed revision and a complete permutation of installed rows",
    "offlineTraktPreviewRechecksOwnerAndDoesNotReplayHistory",
    "portableHistoryCannotMakeAValidGenericAccountTooLargeToSync",
    "portableHistoryUsesOneVerifiedCheckpointAndRejectsStalePreviews",
    "portableHistoryRejectsCrossKeyTypeConflictsBeforeWritingAnyRows",
    "portableHistoryChecksUnsavedContextsEvenAfterDismissal",
    "portableHistoryPreservesLocalArtworkAndKnownDurationWithoutExportingThePoster",
    "portableHistorySharedExamplesSurviveNativeCommitAndReopen",
    "portableHistoryRoundTripsOlderPartialEpisodesOutsideTheContinueWatchingRail",
    "portableHistoryRechecksTheMountAndLocalPlaybackImmediatelyBeforeWrite",
}
BETA058_2_JNI_CLASSES = {**BETA058_JNI_CLASSES, MUTATION_JNI_CLASS: 21}
BETA058_2_JNI_SUBSET = {**BETA058_JNI_SUBSET, MUTATION_JNI_CLASS: 21}


def require(ok, message):
    if not ok:
        raise ValueError(message)


def positive(value):
    require(type(value) is int and 0 < value < 2**63, "expected positive immutable numeric ID")
    return value


def sha(value, length=64):
    require(isinstance(value, str) and re.fullmatch(r"[0-9a-f]{%d}" % length, value), "invalid digest")
    return value


def stream_digest(stream):
    result = hashlib.sha256()
    for chunk in iter(lambda: stream.read(1024**2), b""):
        result.update(chunk)
    return result.hexdigest()


def digest(path):
    with path.open("rb") as stream:
        return stream_digest(stream)


def canonical(value):
    return (json.dumps(value, sort_keys=True, indent=2, ensure_ascii=True) + "\n").encode()


def read_json(path):
    require(path.stat().st_size <= 32 * 1024**2, "JSON receipt exceeds bound")
    return json.loads(path.read_bytes())


def api(endpoint):
    # No caller-supplied host, method, token, URL, query, or gh command is accepted.
    return json.loads(subprocess.check_output(["gh", "api", "--method", "GET", "--", f"repos/{REPO}/{endpoint}"]))


RAW_ESCAPE_FLAG = "--allow-escape-sequences"
# Ask the CLI's own flag parser instead of reading its help layout, which changes between releases:
# gh 2.106.1 on the hosted macOS runner broke the help parser in the Beta 1 post-publish check.
RAW_ESCAPE_PROBE = ("api", RAW_ESCAPE_FLAG, "--help")
RAW_ESCAPE_REFUSED = "unknown flag: " + RAW_ESCAPE_FLAG
# Fixed local metadata commands and the exit codes each may return. A CLI that knows the flag prints the
# API help and exits 0; an older one refuses the flag before reading --help and exits 1.
CLI_METADATA = {RAW_ESCAPE_PROBE: (0, 1), ("--version",): (0,)}


def gh_metadata(arguments):
    # Local CLI metadata only: no endpoint, authentication request or shell.
    require(arguments in CLI_METADATA, "unsupported CLI metadata command")
    process = subprocess.Popen(["gh", *arguments], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    deadline = time.monotonic() + 10
    output = bytearray()
    try:
        with selectors.DefaultSelector() as monitor:
            monitor.register(process.stdout, selectors.EVENT_READ)
            while True:
                remaining = deadline - time.monotonic()
                require(remaining > 0 and monitor.select(remaining), "CLI metadata timed out")
                chunk = os.read(process.stdout.fileno(), min(4096, 65537 - len(output)))
                if not chunk:
                    break
                output.extend(chunk)
                require(len(output) <= 65536, "CLI metadata exceeds bound")
        status = process.wait(timeout=max(0.001, deadline - time.monotonic()))
        require(status in CLI_METADATA[arguments], "CLI metadata command failed")
    finally:
        if process.poll() is None:
            process.kill()
            process.wait()
        process.stdout.close()
    require(output, "CLI metadata is empty")
    return status, bytes(output)


@functools.lru_cache(maxsize=1)
def gh_raw_options():
    # Probe once before any raw response. Never retry a failed raw download with
    # different flags, and do not change api()'s JSON metadata command.
    probe_status, probe_raw = gh_metadata(RAW_ESCAPE_PROBE)
    version_status, version_raw = gh_metadata(("--version",))
    require(version_status == 0, "CLI metadata command failed")
    probe_text, version_text = (value.decode("utf-8") for value in (probe_raw, version_raw))
    require(not re.search(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]", probe_text + version_text),
            "CLI metadata contains control bytes")
    version_lines = version_text.splitlines()
    require(version_lines and re.fullmatch(r"gh version [0-9]+\.[0-9]+\.[0-9]+(?: [^\r\n]+)?", version_lines[0]),
            "unrecognized CLI version metadata")
    if probe_status == 0:
        options = (RAW_ESCAPE_FLAG,)
    else:
        # Only the parser's own refusal of this exact flag means "older CLI". Any other failure stops here.
        refusal = probe_text.splitlines()
        require(probe_status == 1 and refusal and refusal[0] == RAW_ESCAPE_REFUSED,
                "unrecognized raw escape capability probe")
        options = ()
    receipt = {"schemaVersion": 2, "version": version_lines[0],
               "versionSha256": hashlib.sha256(version_raw).hexdigest(),
               "probe": ["gh", *RAW_ESCAPE_PROBE], "probeExit": probe_status,
               "probeSha256": hashlib.sha256(probe_raw).hexdigest(), "probeBytes": len(probe_raw),
               "rawOptions": list(options)}
    print("GitHub raw transport capability: " + json.dumps(receipt, sort_keys=True), file=sys.stderr)
    return options


def api_download(endpoint, destination, limit, accept=None):
    # Both old and new CLIs keep exact raw bytes on this captured binary pipe.
    command = ["gh", "api", "--method", "GET", *gh_raw_options()]
    if accept:
        command += ["-H", f"Accept: {accept}"]
    command += ["--", f"repos/{REPO}/{endpoint}"]
    with destination.open("xb") as target:
        process = subprocess.Popen(command, stdout=subprocess.PIPE)
        try:
            count = 0
            while chunk := process.stdout.read(1024**2):
                count += len(chunk)
                require(count <= limit, "download exceeds declared bound")
                target.write(chunk)
            require(process.wait() == 0, f"GitHub raw read failed: {endpoint}")
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
            process.stdout.close()


def public_download(tag, name, destination, size, expected_sha):
    # Keep public readback anonymous even on machines with a customized curl configuration.
    tag_version(tag)
    require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", name), "invalid public asset name")
    url = f"https://github.com/{REPO}/releases/download/{tag}/{name}"
    command = ["curl", "-q", "--silent", "--show-error", "--fail", "--location", "--max-redirs", "4",
               "--proto", "=https", "--proto-redir", "=https", "--max-time", "600",
               "--max-filesize", str(positive(size)), "--", url]
    with destination.open("xb") as target, subprocess.Popen(
            command, stdout=subprocess.PIPE, env={"PATH": os.environ["PATH"]}) as download:
        count = 0
        while chunk := download.stdout.read(1024**2):
            count += len(chunk)
            require(count <= size, "public response is larger than the authenticated asset")
            target.write(chunk)
        require(download.wait() == 0, "public tag download failed")
    require(count == size and digest(destination) == expected_sha, "public tag download bytes differ")


def tag_version(tag):
    match = re.fullmatch(r"v([0-9]+\.[0-9]+\.[0-9]+)-beta\.([1-9][0-9]*)", tag)
    require(match is not None, "only strict beta.N tags are eligible")
    return match[1]


def build_tag(tag, lane="android"):
    """The original dispatch tag for this platform, including protected evidence uploads."""
    if tag == NATIVE_058_BETA2_TAG:
        return BUILD_306[lane]["headBranch"]
    if tag in PROTECTED_RELEASES:
        return PROTECTED_RELEASES[tag][0]
    return NATIVE_BETA11_BUILD_TAG if tag == NATIVE_BETA11_TAG else tag


def expected_engine(tag):
    # Exact reviewed tag interpretation, never a caller-supplied/fallback engine pin.
    if tag == NATIVE_058_BETA1_TAG:
        return NATIVE_058_BETA1_ENGINE
    if tag == NATIVE_058_BETA2_TAG:
        return NATIVE_058_BETA2_ENGINE
    if tag in NATIVE_TAGS:
        return NATIVE_BETA7_ENGINE
    if tag == "v0.5.6-beta.2":
        return HISTORICAL_BETA2_ENGINE
    # beta.3 was tagged but never published; beta.4 is its corrected build and beta.5/beta.6 follow on the
    # same reviewed engine.
    require(tag in ("v0.5.6-beta.3", "v0.5.6-beta.4", "v0.5.6-beta.5", "v0.5.6-beta.6"), "no reviewed native engine pin for this beta tag")
    return ENGINE


def receipt_engine(tag):
    if tag == NATIVE_058_BETA4_TAG:
        return NATIVE_058_BETA4_ENGINE
    return NATIVE_058_BETA3_ENGINE if tag == NATIVE_058_BETA3_TAG else expected_engine(tag)


def jni_tables(tag):
    """Exact hosted Android JNI roster for a protected tag: classes, real JNI subset, executed and real totals."""
    if tag == NATIVE_058_BETA4_TAG:
        classes = {**BETA058_2_JNI_CLASSES, MUTATION_JNI_CLASS: 32}
        subset = {**BETA058_2_JNI_SUBSET, MUTATION_JNI_CLASS: 32}
    elif tag == NATIVE_058_BETA3_TAG:
        classes = {**BETA058_2_JNI_CLASSES, MUTATION_JNI_CLASS: 22}
        subset = {**BETA058_2_JNI_SUBSET, MUTATION_JNI_CLASS: 22}
    elif tag == NATIVE_058_BETA2_TAG:
        classes, subset = BETA058_2_JNI_CLASSES, BETA058_2_JNI_SUBSET
    elif tag == NATIVE_058_BETA1_TAG:
        classes, subset = BETA058_JNI_CLASSES, BETA058_JNI_SUBSET
    else:
        classes, subset = BETA12_JNI_CLASSES, BETA12_JNI_SUBSET
    return classes, subset, sum(classes.values()), sum(subset.values())


def aether_resolutions(tag):
    """Every exact Aether resolution a protected tag admits: (packages, traitGatedPackages or None).

    Earlier tags keep their frozen two-pin receipt. Each 0.5.8 beta binds its own four linked
    packages. Beta 4 also permits an exact unlinked LibTrueHD pin.
    """
    if tag == NATIVE_058_BETA4_TAG:
        return ((BETA058_4_AETHER_PACKAGES, BETA058_AETHER_TRAIT_GATED),
                ({**BETA058_4_AETHER_PACKAGES, "libtruehd": BETA058_4_OPTIONAL_TRUEHD}, {"libtruehd": "pinned"}))
    if tag in (NATIVE_058_BETA2_TAG, NATIVE_058_BETA3_TAG):
        return ((BETA058_2_AETHER_PACKAGES, BETA058_AETHER_TRAIT_GATED),)
    if tag == NATIVE_058_BETA1_TAG:
        return ((BETA058_AETHER_PACKAGES, BETA058_AETHER_TRAIT_GATED),)
    return ((BETA12_AETHER_PACKAGES, None),)


def check_tag(tag, source):
    obj = api(f"git/ref/tags/{tag}")["object"]
    for _ in range(4):
        if obj["type"] == "commit":
            require(obj["sha"] == source, "release tag does not peel to original source")
            return
        require(obj["type"] == "tag", "tag has an unsupported object type")
        obj = api(f"git/tags/{sha(obj['sha'], 40)}")["object"]
    raise ValueError("tag nesting exceeds bound")


def check_build_tags(tag, source):
    if tag != NATIVE_058_BETA2_TAG:
        if build_tag(tag) != tag:
            check_tag(build_tag(tag), source)
        return
    for original in BUILD_306.values():
        name, oid = original["headBranch"], original["tagObjectSha"]
        ref = api(f"git/ref/tags/{name}")
        obj = api(f"git/tags/{oid}")
        require(ref["ref"] == "refs/tags/" + name and ref["object"]["type"] == "tag" and
                ref["object"]["sha"] == obj["sha"] == oid and obj["tag"] == name and
                obj["object"]["type"] == "commit" and obj["object"]["sha"] == original["sourceCommit"],
                "Build 306 original annotated tag or target changed")


BUILD_306_INTERMEDIATE = "b537769078f6d94debcfd02d6deed6b1bcb9823d"
BUILD_306_COMPOSE = (b"100644 blob 6696f702ff3b3a9e6539a757984a34ff285abc81\t"
                     b"scripts/prepare-android-compose-ci.sh")


def check_306_tree(entries, *, compose=False):
    # Only candidate 6 and its verifier merge contain the exact, reviewed resolver.
    if compose:
        require(entries.split(b"\0").count(BUILD_306_COMPOSE) == 1, "Build 306 Compose resolver changed")
    product = hashlib.sha256()
    tooling = {}
    for record in entries.split(b"\0"):
        if not record:
            continue
        if compose and record == BUILD_306_COMPOSE:
            continue
        metadata, path = record.split(b"\t", 1)
        if path in BUILD_306_CI:
            require(metadata.startswith(b"100644 blob ") and path not in tooling, "Build 306 CI file type changed")
            tooling[path] = metadata
        else:
            product.update(record + b"\0")
    require(tooling.keys() == BUILD_306_CI and product.hexdigest() == BUILD_306_PRODUCT,
            "Build 306 product tree differs from the verified original")
    return tooling


def check_306_sources(root, final):
    def rev(spec):
        return subprocess.check_output(["git", "-C", str(root), "rev-parse", spec], text=True).strip()

    def tree(commit):
        return check_306_tree(subprocess.check_output(["git", "-C", str(root), "ls-tree", "--full-tree",
                                                        "-r", "-z", commit]), compose=commit != apple)

    apple, android = (BUILD_306[lane]["sourceCommit"] for lane in ("apple", "android"))
    require(rev(final + "^1") == android and rev(android + "^1") == BUILD_306_INTERMEDIATE and
            rev(BUILD_306_INTERMEDIATE + "^1") == apple and
            all(rev(row["sourceCommit"] + "^{tree}") == row["sourceTree"] for row in BUILD_306.values()),
            "Build 306 candidate tree or first parent changed")
    first, second, release = tree(apple), tree(android), tree(final)
    require({path for path in first if first[path] != second[path]} == BUILD_306_CI and
            {path for path in second if second[path] != release[path]} == BUILD_306_REVIEW,
            "Build 306 only permits the reviewed CI and verifier changes")


def check_306_original(lane, record):
    expected = BUILD_306[lane]
    keys = expected.keys() - {"tagObjectSha", "sourceTree"}
    require(all(record.get(key) == expected[key] for key in keys), f"wrong original Build 306 {lane} handoff")


def release_identity(release, release_id, tag, draft, source):
    require(release.get("id") == release_id and release.get("tag_name") == tag and
            release.get("target_commitish") == source and
            release.get("draft") is draft and release.get("prerelease") is True and
            (release.get("published_at") is None if draft else
             isinstance(release.get("published_at"), str) and bool(release["published_at"])),
            "wrong release identity/state/source")
    body = release.get("body") or ""
    require(body.splitlines().count(MARKER) == 1 and body.count("vortx-distribution:") == 1 and
            "vortx-channel: latest-beta" not in body and "vortx-platforms: apple" not in body,
            "release requires the unique hosted direct beta marker, without another channel/platform override")


def provenance_binding(body):
    lines = [line for line in body.splitlines() if "vortx-ci-provenance-sha256:" in line]
    require(len(lines) == 1, "release body needs one exact prepared-provenance digest line")
    match = re.fullmatch(r"<!-- vortx-ci-provenance-sha256: ([0-9a-f]{64}) -->", lines[0])
    require(match is not None, "malformed prepared-provenance digest line")
    return match[1]


def source_tools(root, source, tag, *, checkout):
    hashes = {}
    tools = TOOLS
    if tag in PROTECTED_RELEASES:
        tools += BETA12_TOOLS
    if tag in BETA15_APPLE_TAGS:
        tools += BETA15_APPLE_TOOLS
    for relative in tools:
        recorded = subprocess.check_output(["git", "-C", str(root), "show", f"{source}:{relative}"])
        if checkout:
            require((root / relative).read_bytes() == recorded, f"working file differs from source: {relative}")
        hashes[relative] = hashlib.sha256(recorded).hexdigest()
    return hashes


def source_contract(root, source, version, tag):
    require(subprocess.check_output(["git", "-C", str(root), "rev-parse", "HEAD"], text=True).strip() == source,
            "verifier checkout is not the exact source commit")
    if tag == NATIVE_058_BETA2_TAG:
        check_306_sources(root, source)
    hashes = source_tools(root, source, tag, checkout=True)
    build = source_versions((root / "app/project.yml").read_text(),
                            (root / "android/app/build.gradle.kts").read_text(), version, tag)
    return build, hashes


def source_versions(project, gradle, version, tag):
    expected_engine(tag)  # Unknown future tags cannot select a version/step policy.
    require(tag_version(tag) == version, "source version differs from the exact beta tag")
    versions = re.findall(r'^\s*MARKETING_VERSION:\s*"?([0-9.]+)"?\s*$', project, re.M)
    builds = re.findall(r'^\s*CURRENT_PROJECT_VERSION:\s*"?([0-9]+)"?\s*$', project, re.M)
    expected_pairs = 5 if tag == NATIVE_BETA7_TAG else 6
    require(len(versions) == len(builds) == expected_pairs and set(versions) == {version} and len(set(builds)) == 1,
            "Apple target version/build pairs must agree with the exact beta contract")
    if tag in NATIVE_TAGS:
        sections = project.split("\ntargets:\n")
        require(len(sections) == 2, "native beta requires the actual project target section")
        targets = sections[1].split("\nschemes:\n", 1)[0]
        blocks = re.findall(r'^  ([A-Za-z_][A-Za-z0-9_]*):\n(.*?)(?=^  [A-Za-z_][A-Za-z0-9_]*:\n|\Z)',
                            targets, re.M | re.S)
        for name in NATIVE_TAG_TARGETS[tag]:
            selected = [body for target, body in blocks if target == name]
            require(len(selected) == 1 and
                    re.findall(r'^\s*MARKETING_VERSION:\s*"?([0-9.]+)"?\s*$', selected[0], re.M) == [version] and
                    re.findall(r'^\s*CURRENT_PROJECT_VERSION:\s*"?([0-9]+)"?\s*$', selected[0], re.M) == [builds[0]],
                    "native beta target version/build differs: " + name)
    require(re.findall(r'versionName = "([^"]+)"', gradle) == [version] and
            re.findall(r'^\s*versionCode = ([0-9]+)\s*$', gradle, re.M) == [builds[0]],
            "Android source version/build differs from Apple/tag")
    positive(int(builds[0]))
    if tag in PROTECTED_RELEASES:
        require(builds[0] == PROTECTED_RELEASES[tag][1], "protected release requires the exact cross-platform build number")
    return builds[0]


def job_contract(lane, tag):
    expected_engine(tag)
    required = LANES[lane][3]
    skipped = ("Refuse Android-only publication",) if lane == "android" else (
        "Validate immutable Beta 1 source recovery", "Build the content-addressed release feed artifact",
        "Upload the immutable feed handoff", "Constrain legacy comparison to artifact-only builds",
        "Constrain Full tvOS test mode to artifact-only builds", "Package Full tvOS test IPA",
    )
    if tag in NATIVE_TAGS:
        required = NATIVE_BETA7_APPLE_STEPS if lane == "apple" else NATIVE_BETA7_ANDROID_STEPS
        if lane == "apple":
            skipped = tuple("Reject removed legacy comparison builds"
                            if step == "Constrain legacy comparison to artifact-only builds" else step
                            for step in skipped) + (
                "Checkout the immutable recovered app source", "Verify immutable recovered source checkout")
    if tag in PROTECTED_RELEASES:
        if lane == "apple":
            required += (BETA12_APPLE_GATE, "Record account backup ABI gate outcome", BETA12_APPLE_EVIDENCE)
            required += (BETA12_AETHER_RESOLVE, BETA12_AETHER_VERIFY, BETA12_AETHER_EVIDENCE)
        else:
            required = tuple(name for name in required if name != ANDROID_DRAFT_STEP)
            skipped += (ANDROID_DRAFT_STEP,)
    if tag in NATIVE_BACKUP_CAS_TAGS:
        if lane == "apple":
            required += (f"Verify protected Beta {tag.rsplit('.', 1)[1]} artifact-only dispatch",)
        else:
            required += (BETA13_ANDROID_BACKUP_CAS,)
    if tag in NATIVE_ACCOUNT_REGRESSION_TAGS:
        required += (("Verify protected Apple legacy archive recovery",) if lane == "apple"
                     else (BETA14_ANDROID_REGRESSIONS,))
    if tag in BETA15_APPLE_TAGS and lane == "apple":
        required += (BETA15_APPLE_UPDATE, BETA15_APPLE_TRAILER, BETA15_APPLE_SHORT_HISTORY)
    if tag == NATIVE_058_BETA2_TAG and lane == "android":
        required += ("Prepare verified Kotlin Compose plugin for Android CI",)
    return required, skipped


def successful_job(jobs, lane, run_id, attempt, source, tag):
    _, name, _, _, upload = LANES[lane]
    required, skipped = job_contract(lane, tag)
    found = [job for job in jobs if job.get("name") == name]
    require(len(found) == 1, "expected one exact original build job")
    job = found[0]
    require(job.get("run_id") == run_id and job.get("run_attempt") == attempt and
            job.get("head_sha") == source and job.get("status") == "completed" and
            job.get("conclusion") == "success", "build job was not successful at the requested attempt")
    steps = job["steps"]
    for name in required:
        selected = [step for step in steps if step.get("name") == name]
        require(len(selected) == 1 and selected[0].get("status") == "completed" and
                selected[0].get("conclusion") == "success", f"required step did not succeed: {name}")
    for name in skipped:
        selected = [step for step in steps if step.get("name") == name]
        require(len(selected) == 1 and selected[0].get("conclusion") == "skipped",
                f"forbidden publication/recovery/comparison step was not skipped: {name}")
    return job, next(step for step in steps if step["name"] == upload)


def upload_proof(artifact, step, lines):
    parse = lambda value: datetime.fromisoformat(value.replace("Z", "+00:00"))
    start, end = parse(step["started_at"]), parse(step["completed_at"])
    boundary = end + timedelta(seconds=1)
    require(end >= start and start <= parse(artifact["created_at"]) <= boundary,
            "artifact creation is outside the original upload step")
    expected = [
        f"SHA256 digest of uploaded artifact is {artifact['digest'][7:]}",
        f"Artifact {artifact['name']} successfully finalized. Artifact ID {artifact['id']}",
        f"Artifact {artifact['name']} has been successfully uploaded! Final size is {artifact['size_in_bytes']} bytes. Artifact ID is {artifact['id']}",
    ]
    matches = [[] for _ in expected]
    for line in lines:
        stamp, separator, body = line.rstrip("\r\n").partition(" ")
        stamp = stamp[1:] if stamp.startswith("\ufeff") else stamp
        require("\ufeff" not in stamp, "internal/repeated BOM in upload timestamp")
        if separator and body in expected:
            when = parse(stamp)
            require(start <= when < boundary, "upload proof falls outside its step")
            matches[expected.index(body)].append(when)
    require(all(len(items) == 1 for items in matches), "missing/duplicate exact upload ID/name/size/digest log proof")
    require(matches[0][0] <= matches[1][0] <= matches[2][0], "upload proof order differs")


def extract_exact(path, artifact, names, output):
    # Same opened, nonsymlink regular file for hash and ZIP; extract flat regular files only.
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    with os.fdopen(descriptor, "rb") as stream:
        metadata = os.fstat(stream.fileno())
        require(stat.S_ISREG(metadata.st_mode) and metadata.st_size == artifact["size_in_bytes"], "artifact ZIP size/type differs")
        require(stream_digest(stream) == artifact["digest"][7:], "artifact ZIP digest differs")
        stream.seek(0)
        with zipfile.ZipFile(stream) as archive:
            entries = archive.infolist()
            require(len(entries) == len(names) and {entry.filename for entry in entries} == names,
                    "artifact has missing, duplicate, or extra files")
            require(sum(entry.file_size for entry in entries) <= MAX_ARCHIVE, "unpacked artifact exceeds bound")
            for entry in entries:
                mode = entry.external_attr >> 16
                require(re.fullmatch(r"[A-Za-z0-9._-]{1,200}", entry.filename) and not entry.is_dir() and
                        not entry.flag_bits & 1 and stat.S_IFMT(mode) in (0, stat.S_IFREG) and
                        0 < entry.file_size <= 2 * 1024**3, "unsafe artifact ZIP entry")
            output.mkdir()
            for entry in entries:
                with archive.open(entry) as source, (output / entry.filename).open("xb") as target:
                    shutil.copyfileobj(source, target)


def step_time(value):
    require(isinstance(value, str) and "\ufeff" not in value, "invalid step timestamp")
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def require_step_order(steps, names):
    for before, after in zip(names, names[1:]):
        first, second = steps[before], steps[after]
        require(first["number"] < second["number"] and
                step_time(first["completed_at"]) <= step_time(second["started_at"]),
                "protected native gate did not precede packaging")


def unique_step_marker(log, step, prefix, pattern):
    start, end = step_time(step["started_at"]), step_time(step["completed_at"])
    require(end >= start, "negative protected native step duration")
    found = []
    with log.open(errors="strict") as lines:
        for line in lines:
            stamp, _, body = line.rstrip("\r\n").partition(" ")
            if body.startswith(prefix):
                require(start <= step_time(stamp.removeprefix("\ufeff")) < end + timedelta(seconds=1) and
                        re.fullmatch(pattern, body), "invalid protected native gate log marker")
                found.append(body)
    require(len(found) == 1, "missing or repeated protected native gate log marker")
    return found[0]


def android_regression_proof(log, step, tag):
    suites = {}
    expected_suites = {NATIVE_BETA14_TAG: BETA14_ANDROID_SUITES, NATIVE_BETA15_TAG: BETA15_ANDROID_SUITES,
                       NATIVE_058_BETA1_TAG: BETA058_ANDROID_SUITES,
                       NATIVE_058_BETA2_TAG: BETA058_ANDROID_SUITES,
                       NATIVE_058_BETA3_TAG: BETA058_ANDROID_SUITES,
                       NATIVE_058_BETA4_TAG: BETA058_ANDROID_SUITES}[tag]
    for suite in expected_suites:
        prefix = f"Verified protected Android regression: {suite} "
        pattern = re.escape(prefix) + r"\(([1-9][0-9]{0,3}) cases\); XML SHA256 ([0-9a-f]{64})"
        marker = unique_step_marker(log, step, prefix, pattern)
        cases, digest = re.fullmatch(pattern, marker).groups()
        suites[suite] = {"cases": int(cases), "xmlSha256": digest}
    total = sum(result["cases"] for result in suites.values())
    if tag == NATIVE_058_BETA4_TAG:
        require(total == 488, "Android Beta 4 regression roster differs")
    prefix = "Verified protected Android account setup and release regressions: "
    unique_step_marker(log, step, prefix, re.escape(f"{prefix}{total} cases"))
    return {"cases": total, "suites": suites}


def protected_gate_zip(name, names, run_id, repo_id, tag, source, step, log, work, lane):
    rows = api(f"actions/runs/{run_id}/artifacts?name={name}&per_page=100")
    require(rows.get("total_count") == 1 and len(rows["artifacts"]) == 1, "missing or ambiguous native gate artifact")
    artifact_id = positive(rows["artifacts"][0]["id"])
    artifact = api(f"actions/artifacts/{artifact_id}")
    run = artifact.get("workflow_run", {})
    require(artifact.get("id") == artifact_id and artifact.get("name") == name and artifact.get("expired") is False and
            run.get("id") == run_id and run.get("head_sha") == source and run.get("head_branch") == build_tag(tag, lane) and
            run.get("repository_id") == repo_id and run.get("head_repository_id") == repo_id and
            type(artifact.get("size_in_bytes")) is int and 0 < artifact["size_in_bytes"] <= 16 * 1024**2 and
            re.fullmatch(r"sha256:[0-9a-f]{64}", artifact.get("digest", "")), "native gate artifact has wrong original identity")
    with log.open(errors="strict") as lines:
        upload_proof(artifact, step, lines)
    path = work / f"protected-gate-{artifact_id}.zip"
    api_download(f"actions/artifacts/{artifact_id}/zip", path, artifact["size_in_bytes"])
    require(path.stat().st_size == artifact["size_in_bytes"] and digest(path) == artifact["digest"][7:],
            "native gate ZIP does not match its original metadata")
    with zipfile.ZipFile(path) as archive:
        entries = archive.infolist()
        require(len(entries) == len(names) and {row.filename for row in entries} == names and
                sum(row.file_size for row in entries) <= 16 * 1024**2 and
                all(0 < row.file_size <= 4 * 1024**2 and not row.flag_bits & 1 and
                    stat.S_IFMT(row.external_attr >> 16) in (0, stat.S_IFREG) for row in entries),
                "native gate ZIP inventory differs")
        # Read exact allowlisted entry names without writing raw receipts or XML to public output.
        contents = {row.filename: archive.read(row) for row in entries}
    return contents, {"artifactId": artifact_id, "artifactSha256": artifact["digest"][7:]}


def protected_apple_gate(contents, pointer, tag, source, *, workflow=None):
    if workflow is not None:
        require(tag == NATIVE_058_BETA4_TAG and source == "8fec36174af2c0133f30f8406bd576f5f1dd600f" and
                sha(workflow, 40) != source and
                (Path(__file__).with_name("apple-313-recovery.commit")).read_bytes() == (workflow + "\n").encode(),
                "wrong protected Apple 313 workflow pin")
    gate, outcome, eligibility = (json.loads(contents[name]) for name in ("gate.json", "workflow-step.json", "eligibility.json"))
    identity = {"schemaVersion": 1, "sourceCommit": source, "workflowCommit": workflow or source,
                "runID": str(pointer["runId"]), "attempt": str(pointer["attempt"])}
    require(canonical(outcome) == canonical({**identity, "stepOutcome": "success"}), "Apple protected gate outcome differs")
    require(all(gate.get(key) == value for key, value in identity.items()) and
            gate.get("nativeSourceRevision") == receipt_engine(tag) and gate.get("status") == "PASS" and
            gate.get("sdkUnchanged") is True and gate.get("sdkBefore") == gate.get("sdkAfter") and
            set(gate["sdkBefore"]) == {"headerSHA256", "librarySHA256"}, "Apple protected gate source/SDK differs")
    present = {f"app/SourcesShared/{name}.swift": True for name in (
        "VortxAccountBackupRepair", "VortxAccountFileRepairService", "VortxAccountFileRestore", "VortxAccountFileRestoreJournal")}
    require(canonical(eligibility) == canonical({"schemaVersion": 1, "sourceCommit": source, "featureFilesPresent": present,
            "restoreRequired": True, "required": True, "reason": "feature_gates_required"}), "Apple protected gate eligibility differs")
    fixtures = {"converter": ("ABI_COMPATIBILITY_PASS", 269, "backup-repair-abi"),
                "service": ("SERVICE_BOUNDARY_ABI_PASS", 35, "backup-repair-abi"),
                "restore": ("RESTORE_ADMISSION_JOURNAL_ABI_PASS", 63, "account-file-restore-abi")}
    require(set(gate["fixtures"]) == set(fixtures), "Apple protected gate fixture roster differs")
    for label, (status, minimum, binary) in fixtures.items():
        report = gate["fixtures"][label]
        require(report == json.loads(contents[label + ".json"]) and report.get("status") == "PASS" and
                type(report.get("entryExitCode")) is int and report["entryExitCode"] == 0 and report.get("receiptStatus") == status and
                type(report.get("passLines")) is int and report["passLines"] >= minimum and
                report.get("postRunInputsUnchanged") is True and
                all(type(report[phase].get("exitCode")) is int and report[phase]["exitCode"] == 0 and report[phase].get("timedOut") is False
                    for phase in ("compiler", "runtime")), "Apple protected gate fixture did not pass")
        sha(report["outputHashes"][binary])
    return {"coordinatorSha256": sha(gate["coordinatorSHA256"]),
            "sdkHeaderSha256": sha(gate["sdkBefore"]["headerSHA256"]),
            "sdkArchiveSha256": sha(gate["sdkBefore"]["librarySHA256"]),
            "assertionCounts": {label: gate["fixtures"][label]["passLines"] for label in fixtures}}


def junit_cases(raw, class_name, count):
    """Read only the direct test cases in one bounded Gradle suite."""
    require(0 < len(raw) <= 4 * 1024**2, "invalid JUnit XML size")
    text = raw.decode("utf-8")
    require("\0" not in text and "<!DOCTYPE" not in text and "<!ENTITY" not in text, "unsupported JUnit XML declarations")
    cases = set()
    depth = elements = 0

    def reject(*_):
        raise ValueError("unsupported JUnit XML declaration or namespace")

    def declaration(version, encoding, standalone):
        require(version == "1.0" and (encoding or "utf-8").lower() == "utf-8", "unsupported JUnit XML encoding")

    def start(tag, attrs):
        nonlocal depth, elements
        depth += 1
        elements += 1
        require(depth <= 32 and elements <= 65536 and len(attrs) <= 64, "JUnit XML limits exceeded")
        require("}" not in tag and tag not in ("failure", "error", "skipped", "disabled"), "invalid JUnit result")
        if depth == 1:
            require(tag == "testsuite" and attrs.get("name") == class_name and attrs.get("tests") == str(count)
                    and all(attrs.get(key) == "0" for key in ("skipped", "failures", "errors"))
                    and attrs.get("disabled", "0") == "0", "Android JUnit suite differs")
        elif tag == "testcase":
            name = attrs.get("name")
            require(depth == 2 and attrs.get("classname") == class_name and attrs.get("status", "run") == "run"
                    and name and name not in cases and len(cases) < count, "Android JUnit case differs")
            cases.add(name)
        else:
            require(tag != "testsuite", "nested JUnit suite")

    def end(tag):
        nonlocal depth
        depth -= 1

    parser = pyexpat.ParserCreate(encoding="UTF-8", namespace_separator="}")
    parser.SetParamEntityParsing(pyexpat.XML_PARAM_ENTITY_PARSING_NEVER)
    parser.StartDoctypeDeclHandler = parser.EntityDeclHandler = parser.ExternalEntityRefHandler = reject
    parser.StartNamespaceDeclHandler = parser.ProcessingInstructionHandler = reject
    parser.XmlDeclHandler = declaration
    parser.StartElementHandler, parser.EndElementHandler = start, end
    try:
        parser.Parse(text, True)
    except pyexpat.ExpatError:
        raise ValueError("malformed JUnit XML") from None
    require(len(cases) == count, "Android JUnit exact roster differs")
    return cases


def protected_android_gate(contents, tag, source):
    reports = "reports/native-sync-host/"
    toolchain = "nightly-2026-12-13" if tag in (NATIVE_058_BETA2_TAG, NATIVE_058_BETA3_TAG, NATIVE_058_BETA4_TAG) else "nightly-2026-07-19"
    host, accepted = (json.loads(contents[reports + name]) for name in ("host-jni.json", "host-jni-accepted.json"))
    require(host.get("schema") == 1 and host.get("appSource") == source and
            host.get("engineSource") == receipt_engine(tag) and host.get("features") == "jni,server,resource-host" and
            host.get("toolchain") == toolchain and host.get("hostTarget") == "x86_64-unknown-linux-gnu" and
            all(accepted.get(key) == value for key, value in host.items()), "Android host JNI identity differs")
    library, source_inputs = sha(host["librarySha256"]), sha(host["sourceInputsSha256"])
    classes, subset, executed, real = jni_tables(tag)
    require(accepted.get("postRuntimeLibrarySha256") == library and accepted.get("postRuntimeSourceInputsSha256") == source_inputs and
            canonical(accepted.get("testClasses")) == canonical(classes) and
            type(accepted.get("executed")) is int and accepted["executed"] == executed and
            type(accepted.get("realJniCases")) is int and accepted["realJniCases"] == real and
            all(type(accepted.get(key)) is int and accepted[key] == 0
                for key in ("skipped", "failures", "errors")), "Android exact host JNI result differs")
    observed, xml_hashes = {}, {}
    names = accepted["realJniCaseNames"]
    require(set(names) == set(classes), "Android real JNI case classes differ")
    for class_name, count in classes.items():
        name = f"TEST-{class_name}.xml"
        raw = contents["test-results/testPlayDebugUnitTest/" + name]
        cases = junit_cases(raw, class_name, count)
        required = names[class_name]
        require(isinstance(required, list) and len(set(required)) == len(required) == subset.get(class_name, 0) and
                set(required) <= cases, "Android JUnit exact roster or real JNI subset differs")
        if tag in (NATIVE_058_BETA2_TAG, NATIVE_058_BETA3_TAG, NATIVE_058_BETA4_TAG) and class_name == MUTATION_JNI_CLASS:
            require(BETA058_2_MUTATION_CASES <= set(required), "Android Beta 2 mutation cases missing")
            if tag == NATIVE_058_BETA4_TAG:
                require(BETA058_4_MUTATION_CASES <= set(required), "Android Beta 4 mutation cases missing")
            if tag in (NATIVE_058_BETA3_TAG, NATIVE_058_BETA4_TAG):
                require("direct removal honours the exact reviewed installation and keeps configured peers" in required,
                        "Android Beta 3 removal case missing")
        observed[class_name] = len(required)
        xml_hashes[name] = hashlib.sha256(raw).hexdigest()
    require(accepted.get("junitXmlSha256") == xml_hashes, "Android original JUnit bytes differ")
    return {"hostLibrarySha256": library, "hostSourceInputsSha256": source_inputs, "executed": executed,
            "realJniCases": sum(observed.values()), "junitXmlSha256": xml_hashes}


def protected_gate_proof(lane, pointer, tag, source, repo_id, job, log, work):
    steps = {step["name"]: step for step in job["steps"]}
    run_id, attempt = pointer["runId"], pointer["attempt"]
    if lane == "apple":
        if tag in BETA15_APPLE_TAGS:
            require_step_order(steps, ("Show toolchain", BETA15_APPLE_UPDATE, BETA15_APPLE_TRAILER,
                                       BETA15_APPLE_SHORT_HISTORY, "Verify complete native engine ABI"))
            unique_step_marker(log, steps[BETA15_APPLE_UPDATE], BETA15_APPLE_UPDATE_MARKER,
                               re.escape(BETA15_APPLE_UPDATE_MARKER))
            unique_step_marker(log, steps[BETA15_APPLE_TRAILER], BETA15_APPLE_TRAILER_MARKER,
                               re.escape(BETA15_APPLE_TRAILER_MARKER))
            unique_step_marker(log, steps[BETA15_APPLE_SHORT_HISTORY], BETA15_APPLE_SHORT_HISTORY_MARKER,
                               re.escape(BETA15_APPLE_SHORT_HISTORY_MARKER) + r"[1-9][0-9]{0,3} checks passed")
            unique_step_marker(log, steps[BETA15_APPLE_SHORT_HISTORY], BETA15_APPLE_WATCHED_CALLSITE_MARKER,
                               re.escape(BETA15_APPLE_WATCHED_CALLSITE_MARKER))
        require_step_order(steps, ("Verify complete native engine ABI", BETA12_LIVE_ABI, BETA12_APPLE_GATE,
            BETA12_APPLE_EVIDENCE, "Capture exact native SDK and player inputs before app compilation", "Build tvOS (Full)"))
        unique_step_marker(log, steps[BETA12_LIVE_ABI], "app/Tests/VortxNativeLiveABITests.swift:",
                           r"app/Tests/VortxNativeLiveABITests\.swift: OK")
        if tag in BETA15_APPLE_TAGS:
            unique_step_marker(log, steps[BETA12_LIVE_ABI], BETA15_APPLE_HOST_PREFS_MARKER,
                               re.escape(BETA15_APPLE_HOST_PREFS_MARKER))
        runtime = {}
        for kind in ("library", "header"):
            prefix = "Verified unchanged " + kind + " "
            runtime[kind + "Sha256"] = unique_step_marker(log, steps[BETA12_LIVE_ABI], prefix,
                re.escape(prefix) + r"[0-9a-f]{64}").rsplit(" ", 1)[1]
        name = f"VortX-account-backup-abi-evidence-{run_id}-{attempt}"
        names = {"eligibility.json", "gate.json", "workflow-step.json", "converter.json", "service.json", "restore.json"}
        contents, artifact = protected_gate_zip(name, names, run_id, repo_id, tag, source, steps[BETA12_APPLE_EVIDENCE], log, work, lane)
        return {**artifact, **protected_apple_gate(contents, pointer, tag, source), "fullLiveAbi": runtime}
    ordered = ("Build exact host JNI for native sync release tests", BETA12_ANDROID_GATE, BETA12_ANDROID_EVIDENCE)
    if tag in NATIVE_BACKUP_CAS_TAGS:
        ordered += (BETA13_ANDROID_BACKUP_CAS,)
    if tag in NATIVE_ACCOUNT_REGRESSION_TAGS:
        ordered += (BETA14_ANDROID_REGRESSIONS,)
    require_step_order(steps, (*ordered, "Build release APKs and Play bundle"))
    classes, _, executed, real = jni_tables(tag)
    marker = (f"Verified exact JUnit XML: {executed} executed, {real} real-JNI-required cases; "
              "zero skips/failures/errors")
    unique_step_marker(log, steps[BETA12_ANDROID_GATE], "Verified exact JUnit XML:", re.escape(marker))
    names = {f"test-results/testPlayDebugUnitTest/TEST-{key}.xml" for key in classes}
    names |= {"reports/native-sync-host/host-jni.json", "reports/native-sync-host/host-jni-accepted.json"}
    contents, artifact = protected_gate_zip("VortX-Android-native-sync-host-tests", names, run_id, repo_id, tag, source,
                                           steps[BETA12_ANDROID_EVIDENCE], log, work, lane)
    result = {**artifact, **protected_android_gate(contents, tag, source)}
    if tag in NATIVE_BACKUP_CAS_TAGS:
        prefix = "Verified protected Android backup CAS: 16 cases; XML SHA256 "
        result["backupCas"] = {"cases": 16, "xmlSha256": unique_step_marker(
            log, steps[BETA13_ANDROID_BACKUP_CAS], prefix, re.escape(prefix) + r"[0-9a-f]{64}").rsplit(" ", 1)[1]}
    if tag in NATIVE_ACCOUNT_REGRESSION_TAGS:
        result["accountRegressions"] = android_regression_proof(log, steps[BETA14_ANDROID_REGRESSIONS], tag)
    return result


def protected_aether_gate(contents, pointer, tag, source, app_handoff):
    identity = {"schemaVersion": 1, "sourceCommit": source, "workflowCommit": source,
                "ref": "refs/tags/" + build_tag(tag, "apple"), "runId": pointer["runId"], "attempt": pointer["attempt"]}
    raw_resolution = contents["aether-resolved.json"]
    resolved = json.loads(raw_resolution)
    lock_sha = sha(resolved["packageResolvedSha256"])
    admitted = []
    for packages, trait_gated in aether_resolutions(tag):
        expected = {**identity, "packageResolvedSha256": lock_sha, "packages": packages}
        if trait_gated is not None:
            expected["traitGatedPackages"] = trait_gated
        if canonical(resolved) == canonical(expected):
            admitted.append((packages, trait_gated))
    require(len(admitted) == 1, "Apple Aether resolution source or pins differ")
    packages, trait_gated = admitted[0]
    resolution_sha = hashlib.sha256(raw_resolution).hexdigest()
    apps = {}
    for key, (platform, variant) in BETA12_AETHER_APPS.items():
        report = json.loads(contents[f"aether-{key}.json"])
        native = app_handoff / f"native-{key}.json"
        fields = {**identity, "key": key, "architecture": "arm64", "resolutionReceiptSha256": resolution_sha,
                  "packageResolvedSha256": lock_sha, "nativeAppReceiptSha256": digest(native),
                  "aetherLinkMapSha256": sha(report["aetherLinkMapSha256"])}
        require(set(report) == set(fields) | {"provider", "binaries"} and
                canonical({name: report[name] for name in fields}) == canonical(fields),
                "Apple Aether receipt does not bind its original native app")
        provider = report["provider"]
        require(set(provider) == {"platform", "variant", "libraryIdentifier", "upstreamSha256", "processedSha256", "arm64Sha256"} and
                provider["platform"] == platform and provider["variant"] == variant and
                re.fullmatch(r"[A-Za-z0-9_-]{1,100}", provider["libraryIdentifier"]), "Apple Aether provider slice differs")
        for field in ("upstreamSha256", "processedSha256", "arm64Sha256"):
            sha(provider[field])
        payload = read_json(native)["bundlePayload"]
        binaries = report["binaries"]
        require(set(binaries) == BETA12_AETHER_BINARIES, "Apple Aether framework roster differs")
        for name, binary in binaries.items():
            prefix = "Contents/Frameworks/" if key == "macos" else "Frameworks/"
            versioned = r"(?:Versions/[A-Za-z0-9_-]+/)?" if key == "macos" else ""
            require(set(binary) == {"path", "architectures", "rawSha256", "normalizedSha256"} and
                    re.fullmatch(re.escape(prefix + name + ".framework/") + versioned + re.escape(name), binary["path"]) and
                    binary["architectures"] in (["arm64"], ["arm64", "x86_64"]) and
                    (name != "VortXAetherKit" or binary["architectures"] == ["arm64"]) and
                    sha(binary["normalizedSha256"]) == payload[binary["path"]]["sha256"],
                    "Apple Aether framework path, architecture or normalized bytes differ")
            sha(binary["rawSha256"])
        apps[key] = {"nativeAppReceiptSha256": fields["nativeAppReceiptSha256"],
                     "aetherLinkMapSha256": fields["aetherLinkMapSha256"], "provider": provider, "binaries": binaries}
    result = {"resolutionReceiptSha256": resolution_sha, "packageResolvedSha256": lock_sha,
              "packages": packages, "apps": apps}
    if trait_gated is not None:
        result["traitGatedPackages"] = trait_gated
    return result


def protected_aether_proof(pointer, tag, source, repo_id, job, log, work, app_handoff):
    steps = {step["name"]: step for step in job["steps"]}
    mac_sign = "Final-sign macOS before native app acceptance"
    require_step_order(steps, ("Generate the Xcode project", BETA12_AETHER_RESOLVE, "Build tvOS (Full)",
        mac_sign, "Verify exact native app selection and linked inputs", BETA12_AETHER_VERIFY, "Package the IPAs",
        BETA12_AETHER_EVIDENCE, "Upload the immutable app handoff"))
    signing_marker = "Protected Mac Aether link output sealed across final signing"
    unique_step_marker(log, steps[mac_sign], signing_marker, re.escape(signing_marker))
    names = {"aether-resolved.json"} | {f"aether-{key}.json" for key in BETA12_AETHER_APPS}
    contents, artifact = protected_gate_zip("VortX-Apple-Aether-release-evidence", names, pointer["runId"],
        repo_id, tag, source, steps[BETA12_AETHER_EVIDENCE], log, work, "apple")
    return {**artifact, **protected_aether_gate(contents, pointer, tag, source, app_handoff)}


def authenticate_build(lane, pointer, tag, source, names, work):
    require(set(pointer) == {"runId", "attempt", "artifactId"}, "build pointer has unknown/missing fields")
    run_id, attempt, artifact_id = (positive(pointer[key]) for key in ("runId", "attempt", "artifactId"))
    workflow, job_name, artifact_name, _, _ = LANES[lane]
    required, _ = job_contract(lane, tag)
    run = api(f"actions/runs/{run_id}")
    workflow_meta = api(f"actions/workflows/{workflow}")
    repository = run.get("repository", {})
    head_repository = run.get("head_repository", {})
    repo_id = positive(repository.get("id"))
    require(repository.get("full_name") == head_repository.get("full_name") == REPO and
            head_repository.get("id") == repo_id and run.get("id") == run_id and
            run.get("run_attempt") == attempt and run.get("event") == "workflow_dispatch" and
            run.get("head_sha") == source and run.get("head_branch") == build_tag(tag, lane) and
            run.get("path") == workflow_meta.get("path") == f".github/workflows/{workflow}" and
            run.get("workflow_id") == workflow_meta.get("id") and
            run.get("status") == "completed" and run.get("conclusion") == "success",
            "workflow/run/repository/ref/source/latest-attempt identity differs")
    jobs = []
    for page in range(1, 11):
        payload = api(f"actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100&page={page}")
        jobs.extend(payload["jobs"])
        if len(jobs) >= payload["total_count"]:
            break
    require(len(jobs) == payload["total_count"], "job pagination incomplete")
    job, upload = successful_job(jobs, lane, run_id, attempt, source, tag)
    if lane == "apple":
        require(all(j.get("conclusion") == "skipped" for j in jobs if j.get("name") in
                    ("attach-release", "publish-existing-055")), "Apple write lane unexpectedly ran")
    artifact = api(f"actions/artifacts/{artifact_id}")
    workflow_run = artifact.get("workflow_run", {})
    require(artifact.get("id") == artifact_id and artifact.get("name") == artifact_name and
            artifact.get("expired") is False and type(artifact.get("size_in_bytes")) is int and
            0 < artifact["size_in_bytes"] <= MAX_ARCHIVE and
            re.fullmatch(r"sha256:[0-9a-f]{64}", artifact.get("digest", "")) and
            workflow_run.get("id") == run_id and workflow_run.get("head_sha") == source and
            workflow_run.get("head_branch") == build_tag(tag, lane) and workflow_run.get("repository_id") == repo_id and
            workflow_run.get("head_repository_id") == repo_id, "artifact metadata is not the original run's output")
    log = work / f"{lane}.log"
    api_download(f"actions/jobs/{positive(job['id'])}/logs", log, 512 * 1024**2)
    with log.open(errors="strict") as lines:
        upload_proof(artifact, upload, lines)
    archive = work / f"{lane}.zip"
    api_download(f"actions/artifacts/{artifact_id}/zip", archive, artifact["size_in_bytes"])
    output = work / lane
    extract_exact(archive, artifact, names, output)
    public = {**pointer, "workflow": f".github/workflows/{workflow}", "workflowId": workflow_meta["id"],
              "sourceCommit": source, "headBranch": build_tag(tag, lane), "event": "workflow_dispatch",
              "repositoryId": repo_id, "jobId": job["id"], "jobName": job_name,
              "requiredSuccessfulSteps": list(required), "artifactName": artifact_name,
              "artifactSha256": artifact["digest"][7:], "artifactSize": artifact["size_in_bytes"],
              "artifactCreatedAt": artifact["created_at"]}
    if tag == NATIVE_058_BETA2_TAG:
        require(repo_id == 1261501126 and run["actor"]["id"] == run["triggering_actor"]["id"] == 50227842,
                "Build 306 original repository or actor changed")
        check_306_original(lane, public)
    if tag in PROTECTED_RELEASES:
        public["protectedNativeGate"] = protected_gate_proof(lane, pointer, tag, source, repo_id, job, log, work)
        if lane == "apple":
            public["protectedAetherGate"] = protected_aether_proof(pointer, tag, source, repo_id, job, log, work, output)
    return output, public


def checksums(path, files, prefix=""):
    expected = {prefix + name: digest(file) for name, file in files.items()}
    observed = {}
    for line in path.read_text().splitlines():
        match = re.fullmatch(r"([0-9a-f]{64})  ([A-Za-z0-9._/-]+)", line)
        require(match is not None and match[2] not in observed, "malformed or duplicate checksum entry")
        observed[match[2]] = match[1]
    require(observed == expected, "checksum matrix/content differs")


def file_matrix(tag, version):
    apple = {key: f"VortX-{slug}-ci.{extension}" for key, slug, extension in (
        ("ios", "iOS", "ipa"), ("tvos", "tvOS", "ipa"), ("tvos-lite", "tvOS-lite", "ipa"),
        ("macos", "macOS", "dmg"))}
    receipts = {"native-build-inputs.json", "native-workflow-provenance.json", "native-ci-dispatch.json",
                "native-ios-simulator.json", "native-tvos-simulator.json"}
    for key in apple:
        receipts |= {f"native-{key}.json", f"native-package-{key}.json"}
    android = {f"VortX-{version}-full-mpv-universal.apk", f"VortX-{version}-play-media3-universal.apk",
               f"VortX-{version}-play-media3.aab"}
    return apple, set(apple.values()) | receipts | {"SHA256SUMS-ci.txt"}, android


def validate_dispatch(receipt, pointer, tag, source):
    expected = {"schemaVersion": 1, "event": "workflow_dispatch", "ref": f"refs/tags/{build_tag(tag, 'apple')}",
                "sourceCommit": source, "workflowCommit": source, "runId": pointer["runId"],
                "attempt": pointer["attempt"], "inputs": APPLE_INPUTS}
    require(canonical(receipt) == canonical(expected), "original typed Apple dispatch inputs differ")


def inspect_apple(directory, pointer, tag, source, version, build, tools, helper, aether=None):
    engine = expected_engine(tag)
    workflow = read_json(directory / "native-workflow-provenance.json")
    require(workflow == {"schemaVersion": 1, "sourceCommit": source, "workflowCommit": source,
                        "verifierSha256": tools["scripts/verify-native-apple-package.py"], "tag": "",
                        "runId": pointer["runId"], "attempt": pointer["attempt"]},
            "original Apple workflow provenance differs; tag must remain empty")
    dispatch = read_json(directory / "native-ci-dispatch.json")
    validate_dispatch(dispatch, pointer, tag, source)
    inputs = read_json(directory / "native-build-inputs.json")
    require(inputs.get("schema") == 1 and inputs.get("engineSourceRevision") == engine and
            inputs.get("features") == helper.EXPECTED_NATIVE_FEATURES, "native SDK input identity differs")
    index = {}
    for row in inputs["inputs"]:
        key = (row.get("kind"), row.get("slice"), row.get("target"))
        require(key not in index, "duplicate native SDK input")
        index[key] = sha(row["sha256"])
    native = helper.NATIVE
    expected_keys = {("engine", value, None) for value in native.ENGINE_SLICES.values()}
    expected_keys |= {("header", value, None) for value in native.ENGINE_SLICES.values()}
    expected_keys |= {("mpv", value, target) for value in native.MPV_SLICES.values() for target in native.MPV_TARGETS}
    expected_keys |= {("mpv-manifest", None, None), ("mac-server", None, None)}
    require(set(index) == expected_keys and len({index[key] for key in index if key[0] == "header"}) == 1,
            "native SDK/player input matrix or copied headers differ")
    apple, _, _ = file_matrix(tag, version)
    checksums(directory / "SHA256SUMS-ci.txt", {name: directory / name for name in apple.values()}, "out/")
    records = []
    for key in (*apple, "ios-simulator", "tvos-simulator"):
        platform = {"tvos-lite": "tvos", "ios-simulator": "ios-sim", "tvos-simulator": "tvos-sim"}.get(key, key)
        raw = read_json(directory / f"native-{key}.json")
        accepted = helper._portable_receipt(raw, platform)
        require(accepted["engineSourceRevision"] == engine and accepted["version"] == version and
                accepted["build"] == build, "accepted native app revision/version/build differs")
        for name, value in accepted["loadedArchives"].items():
            if name == "libvortx_ffi.a":
                input_key = ("engine", native.ENGINE_SLICES[platform], None)
            else:
                targets = [target for target, binary in native.MPV_TARGETS.items() if binary == name]
                require(len(targets) == 1, "unrecognized linked archive")
                input_key = ("mpv", native.MPV_SLICES[platform], targets[0])
            require(index.get(input_key) == value, "accepted linker input hash differs from captured SDK")
        if key not in apple:
            continue  # Simulator payloads were checked by authenticated CI; not release packages.
        package = directory / apple[key]
        package_receipt = read_json(directory / f"native-package-{key}.json")
        expected_package = {field: raw[field] for field in
                            ("engineSourceRevision", "platform", "bundleIdentifier", "version", "build")}
        expected_package.update(schema=1, artifact=package.name, artifactSha256=digest(package))
        require(package_receipt == expected_package, "CI package receipt differs from original archive")
        spec = helper.ARTIFACTS[key]
        require(accepted["bundleIdentifier"] == spec[3], "native bundle identifier differs")
        item = {"name": package.name.replace("-ci.", f"-{tag}-ci."), "sha256": digest(package),
                "size": package.stat().st_size, "platform": key, "version": version, "build": build,
                "bundleIdentifier": spec[3], "signature": spec[5], "notarization": spec[6]}
        helper.inspect_artifact(package, {**item, "acceptedAppReceipt": accepted}, key)
        if aether is not None:
            with helper.open_app(package, spec[0]) as app:
                for binary in aether["apps"][key]["binaries"].values():
                    original = app / binary["path"]
                    require(original.is_file() and original.resolve() == app.resolve() / binary["path"] and
                            digest(original) == binary["rawSha256"], "packaged Apple Aether raw framework bytes differ")
        records.append((package, item))
    return records, {"originalWorkflow": workflow, "originalDispatch": dispatch,
                     "receiptSha256": {path.name: digest(path) for path in sorted(directory.glob("native-*.json"))}}


def validate_android_evidence(lines, pointer, tag, source, version, build):
    engine = expected_engine(tag)
    expected = [
        ("release tag", build_tag(tag, "android")), ("release tag commit", source), ("source commit", source),
        ("native engine source commit", engine), ("native engine Cargo features", "jni,server,resource-host"),
        ("workflow run", f"https://github.com/{REPO}/actions/runs/{pointer['runId']}"),
        ("workflow run attempt", str(pointer["attempt"])),
        ("Android versionCode", build), ("Android versionName", version),
    ]
    if tag in NATIVE_TAGS:
        require(not any(line.startswith("legacy Stremio source commit") for line in lines),
                "native beta7 evidence must not record a legacy engine source")
    else:
        expected.append(("legacy Stremio source commit (not packaged)", STREMIO))
    for label, value in expected:
        require([line for line in lines if line.startswith(label + ": ")] == [f"{label}: {value}"],
                f"original Android evidence identity differs: {label}")


def inspect_android(directory, pointer, tag, source, version, build, root, bundletool):
    engine = expected_engine(tag)
    _, _, names = file_matrix(tag, version)
    files = {name: directory / name for name in sorted(names)}
    checksums(directory / "SHA256SUMS-android.txt", files)
    evidence = (directory / "SIGNING_PROVENANCE.txt").read_text()
    validate_android_evidence(evidence.splitlines(), pointer, tag, source, version, build)
    require(digest(bundletool) == BUNDLETOOL_SHA, "bundletool content is not the pinned verifier")
    environment = dict(os.environ, BUNDLETOOL_JAR=str(bundletool))
    paths = [str(files[name]) for name in sorted(files)]
    subprocess.run(["bash", str(root / "scripts/verify-android-release-signing.sh"), "verify", *paths],
                   check=True, env=environment)
    subprocess.run(["bash", str(root / "scripts/verify-android-release-version.sh"), build, version, *paths],
                   check=True, env=environment)
    for name, path in files.items():
        with zipfile.ZipFile(path) as archive:
            require(archive.testzip() is None, "Android package CRC differs")
            entries = archive.namelist()
            require(len(entries) == len(set(entries)), "duplicate Android archive entries")
            prefix = "base/" if name.endswith(".aab") else ""
            native_libraries = {entry for entry in entries if entry.endswith("/libvortx_ffi.so")}
            require(native_libraries == {f"{prefix}lib/{abi}/libvortx_ffi.so" for abi in
                                        ("arm64-v8a", "armeabi-v7a", "x86_64")}, "native Android ABI matrix differs")
            require(not any("libstremiox" in entry or "libnode" in entry for entry in entries),
                    "legacy engine payload in native Android package")
            if "-play-" in name:
                require(not any(re.search(r"/lib(mpv|player|avcodec|avformat|avutil)\.so$", entry) for entry in entries),
                        "GPL native payload in Play package")
    return [(path, {"name": name, "sha256": digest(path), "size": path.stat().st_size,
                    "platform": "android", "version": version, "build": build,
                    "signature": "pinned-production-signer"}) for name, path in files.items()], {
        "signingAndVersionEvidenceSha256": digest(directory / "SIGNING_PROVENANCE.txt"),
        "checksumEvidenceSha256": digest(directory / "SHA256SUMS-android.txt"),
        "engineSourceCommit": engine, "nativeFeatures": "jni,server,resource-host",
    }


def stable_snapshot(tag, helper):
    latest = api("releases/latest")
    require(latest.get("tag_name") != tag and latest.get("prerelease") is False and latest.get("draft") is False,
            "beta is Latest or stable Latest cannot be proved")
    return {"latest": {"id": positive(latest["id"]), "tag": latest["tag_name"]},
            "mainCommit": sha(api("git/ref/heads/main")["object"]["sha"], 40),
            "routes": helper.capture_public_routes(tag)}


def build_manifest(args, pointers, stable, helper, work, candidate_only=False):
    version = tag_version(args.tag)
    source = sha(args.source_commit, 40)
    build, tools = source_contract(args.repo_root, source, version, args.tag)
    if not candidate_only:
        check_tag(args.tag, source)
    else:
        require(args.tag in PROTECTED_RELEASES, "candidate-only verification requires an exact protected release tag")
    check_build_tags(args.tag, source)
    apple_names, apple_matrix, android_names = file_matrix(args.tag, version)
    sources = {lane: source for lane in LANES}
    if args.tag == NATIVE_058_BETA2_TAG:
        sources = {lane: row["sourceCommit"] for lane, row in BUILD_306.items()}
        for lane, original in BUILD_306.items():
            require(pointers[lane] == {key: original[key] for key in ("runId", "attempt", "artifactId")},
                    f"wrong original Build 306 {lane} pointer")
    apple_dir, apple_run = authenticate_build("apple", pointers["apple"], args.tag, sources["apple"], apple_matrix, work)
    android_dir, android_run = authenticate_build("android", pointers["android"], args.tag, sources["android"],
                                                android_names | {"SHA256SUMS-android.txt", "SIGNING_PROVENANCE.txt"}, work)
    apple_tools = tools
    if args.tag == NATIVE_058_BETA2_TAG:
        for lane, run in (("apple", apple_run), ("android", android_run)):
            original = BUILD_306[lane]
            run.update(sourceTree=original["sourceTree"], tagObjectSha=original["tagObjectSha"],
                       sourceFileSha256=source_tools(args.repo_root, sources[lane], args.tag, checkout=False))
        apple_tools = apple_run["sourceFileSha256"]
    apple, apple_evidence = inspect_apple(apple_dir, pointers["apple"], args.tag, sources["apple"], version, build,
                                         apple_tools, helper, aether=apple_run.get("protectedAetherGate"))
    android, android_evidence = inspect_android(android_dir, pointers["android"], args.tag, sources["android"], version,
                                               build, args.repo_root, args.bundletool)
    if args.tag in PROTECTED_RELEASES:
        proof = apple_run["protectedNativeGate"]
        native_inputs = read_json(apple_dir / "native-build-inputs.json")["inputs"]
        headers = {item["sha256"] for item in native_inputs if item.get("kind") == "header"}
        mac_archives = [item["sha256"] for item in native_inputs if item.get("kind") == "engine" and item.get("slice") == "macos-arm64"]
        require(headers == {proof["sdkHeaderSha256"]} == {proof["fullLiveAbi"]["headerSha256"]} and
                mac_archives == [proof["sdkArchiveSha256"]] and
                proof["coordinatorSha256"] == apple_tools["scripts/run-protected-account-backup-abi.py"],
                "full live ABI or packaged-SDK proof does not bind the original Apple app inputs")
    records = sorted(apple + android, key=lambda pair: pair[1]["name"])
    manifest = {"schemaVersion": 1, "distribution": "hosted-direct-beta", "repository": REPO,
                "tag": args.tag, "sourceCommit": source,
                "version": version, "build": build, "sourceFileSha256": tools,
                "builds": {"apple": apple_run, "android": android_run},
                "evidence": {"apple": apple_evidence, "android": android_evidence},
                "artifacts": [item for _, item in records], "stableMustRemain": stable}
    if not candidate_only:
        manifest["releaseId"] = positive(args.release_id)
    return manifest, records


def candidate_receipt(manifest):
    return {"schemaVersion": 1, "mode": PROTECTED_RELEASES[manifest["tag"]][2], "evidence": {
        key: value for key, value in manifest.items() if key != "releaseId"}}


def require_uncreated_protected_tag(tag):
    require(tag in PROTECTED_RELEASES, "only exact protected release tags can use preflight")
    ref = "refs/tags/" + tag
    matches = api("git/matching-refs/tags/" + tag)
    require(isinstance(matches, list) and all(row["ref"].startswith(ref) and row["ref"] != ref for row in matches),
            "protected release tag already exists or its absence cannot be verified")


def original_pointers(args):
    return {lane: {"runId": positive(getattr(args, f"{lane}_run")),
                   "attempt": positive(getattr(args, f"{lane}_attempt")),
                   "artifactId": positive(getattr(args, f"{lane}_artifact"))} for lane in LANES}


def release_assets(release, expected):
    assets = release.get("assets")
    require(isinstance(assets, list) and len(assets) == len(expected), "release has missing/extra assets")
    by_name = {asset.get("name"): asset for asset in assets}
    require(set(by_name) == expected, "release asset names differ or repeat")
    for asset in assets:
        positive(asset.get("id"))
        require(asset.get("state") == "uploaded" and type(asset.get("size")) is int and
                0 < asset["size"] <= 2 * 1024**3 and
                re.fullmatch(r"sha256:[0-9a-f]{64}", asset.get("digest", "")), "release asset metadata is incomplete")
    # Download counts and other mutable counters are not asset identity. Recheck only these
    # exact content/ID/URL fields before and after downloading; never reject our own reads.
    fields = ("id", "name", "state", "size", "digest", "browser_download_url")
    return {name: {field: asset[field] for field in fields} for name, asset in by_name.items()}


def validate_asset_url(command, release, tag, name, url):
    require(command in ("verify-draft", "verify-published"), "unsupported asset URL verification mode")
    canonical_url = f"https://github.com/{REPO}/releases/download/{tag}/{name}"
    allowed = url == canonical_url
    if command == "verify-draft":
        require(release.get("draft") is True, "temporary asset URL requires an authenticated draft")
        html = release.get("html_url")
        match = re.fullmatch(rf"https://github\.com/{re.escape(REPO)}/releases/tag/(untagged-[0-9a-f]{{20}})",
                             html) if isinstance(html, str) else None
        if match is not None:
            allowed = allowed or url == f"https://github.com/{REPO}/releases/download/{match[1]}/{name}"
    require(allowed, "release asset URL differs from its exact tag or authenticated draft URL")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("preflight", "prepare", "verify-draft", "verify-published"))
    parser.add_argument("--tag", required=True)
    parser.add_argument("--source-commit", required=True)
    parser.add_argument("--release-id", type=int)
    parser.add_argument("--repo-root", required=True, type=Path)
    parser.add_argument("--work-dir", required=True, type=Path)
    parser.add_argument("--bundletool", required=True, type=Path)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--preflight-receipt", type=Path)
    parser.add_argument("--provenance-sha256")
    parser.add_argument("--event-file", type=Path)
    for lane in LANES:
        for field in ("run", "attempt", "artifact"):
            parser.add_argument(f"--{lane}-{field}", type=int)
    args = parser.parse_args()
    tag_version(args.tag)
    expected_engine(args.tag)
    sha(args.source_commit, 40)
    if args.command != "preflight":
        positive(args.release_id)
    # Authenticate checked-out helper bytes before importing their package/route inspection.
    source_contract(args.repo_root, args.source_commit, tag_version(args.tag), args.tag)
    specification = importlib.util.spec_from_file_location("direct_apple_content", args.repo_root / "scripts/verify-apple-direct-test-release.py")
    helper = importlib.util.module_from_spec(specification)
    specification.loader.exec_module(helper)
    if args.command == "preflight":
        require(args.tag in PROTECTED_RELEASES and args.release_id is None and args.event_file is None and
                args.provenance_sha256 is None and args.preflight_receipt is None and args.output is not None and
                not args.output.exists(), "protected preflight requires a new local receipt and candidate-only inputs")
        require_uncreated_protected_tag(args.tag)
        stable = stable_snapshot(args.tag, helper)
        with tempfile.TemporaryDirectory(prefix="ci-direct-beta-preflight-", dir=args.work_dir) as temporary:
            manifest, _ = build_manifest(args, original_pointers(args), stable, helper, Path(temporary), candidate_only=True)
        require(stable_snapshot(args.tag, helper) == stable, "stable Latest/main/feeds/route snapshot changed")
        require_uncreated_protected_tag(args.tag)
        check_build_tags(args.tag, args.source_commit)
        with args.output.open("xb") as receipt:
            receipt.write(canonical(candidate_receipt(manifest)))
        print(f"Verified both original {args.tag} candidate builds; no release writes. Receipt SHA-256: {digest(args.output)}")
        return
    require((args.preflight_receipt is not None) == (args.tag in PROTECTED_RELEASES and args.command == "prepare"),
            "only protected release preparation requires its original preflight receipt")
    release = api(f"releases/{args.release_id}")
    release_identity(release, args.release_id, args.tag, args.command != "verify-published", args.source_commit)
    expected_provenance = args.provenance_sha256
    if args.event_file is not None:
        require(args.command == "verify-published" and expected_provenance is None,
                "event provenance binding applies only to published verification")
        event = read_json(args.event_file)
        require(event.get("action") == "published" and event.get("repository", {}).get("full_name") == REPO,
                "wrong release event identity")
        release_identity(event["release"], args.release_id, args.tag, False, args.source_commit)
        expected_provenance = provenance_binding(event["release"]["body"])
    if args.command != "prepare":
        sha(expected_provenance)
        require(provenance_binding(release["body"]) == expected_provenance,
                "current release body differs from the prepared/event provenance binding")
    with tempfile.TemporaryDirectory(prefix="ci-direct-beta-", dir=args.work_dir) as temporary:
        work = Path(temporary)
        if args.command == "prepare":
            require(args.output is not None and not args.output.exists(), "prepare requires a new output directory")
            if args.tag in PROTECTED_RELEASES:
                require(release.get("assets") == [], "protected release requires an empty exact new draft")
            pointers = original_pointers(args)
            stable = stable_snapshot(args.tag, helper)
            manifest, records = build_manifest(args, pointers, stable, helper, work)
            if args.tag in PROTECTED_RELEASES:
                require(args.preflight_receipt.stat().st_size <= 1024**2 and
                        args.preflight_receipt.read_bytes() == canonical(candidate_receipt(manifest)),
                        "protected release source/builds/assets/routes differ from the root-held candidate proof")
        else:
            version = tag_version(args.tag)
            apple, _, android = file_matrix(args.tag, version)
            final_names = {name.replace("-ci.", f"-{args.tag}-ci.") for name in apple.values()} | android | {SUMS, PROVENANCE}
            assets = release_assets(release, final_names)
            provenance_file = work / PROVENANCE
            record = assets[PROVENANCE]
            require(record["size"] <= 1024**2, "public provenance is unexpectedly large")
            api_download(f"releases/assets/{record['id']}", provenance_file, record["size"], "application/octet-stream")
            require(provenance_file.stat().st_size == record["size"] and digest(provenance_file) == record["digest"][7:],
                    "provenance release metadata differs")
            require(digest(provenance_file) == expected_provenance,
                    "provenance differs from the root-held preparation digest or published event")
            recorded = read_json(provenance_file)
            pointers = {lane: {key: recorded["builds"][lane][key] for key in ("runId", "attempt", "artifactId")} for lane in LANES}
            stable = recorded["stableMustRemain"]
            manifest, records = build_manifest(args, pointers, stable, helper, work)
            require(recorded == manifest and provenance_file.read_bytes() == canonical(manifest),
                    "public provenance differs from reauthenticated CI evidence")
        sums = "".join(f"{item['sha256']}  {item['name']}\n" for _, item in records).encode()
        require(stable_snapshot(args.tag, helper) == stable, "stable Latest/main/feeds/route snapshot changed")
        check_tag(args.tag, args.source_commit)
        check_build_tags(args.tag, args.source_commit)
        current_release = api(f"releases/{args.release_id}")
        release_identity(current_release, args.release_id, args.tag, args.command != "verify-published", args.source_commit)
        if args.command == "prepare":
            if args.tag in PROTECTED_RELEASES:
                require(current_release.get("assets") == [], "protected release draft changed during preparation")
            args.output.mkdir()
            for path, item in records:
                with path.open("rb") as source, (args.output / item["name"]).open("xb") as target:
                    shutil.copyfileobj(source, target)
            (args.output / SUMS).write_bytes(sums)
            (args.output / PROVENANCE).write_bytes(canonical(manifest))
            print(f"Prepared exactly nine local assets; no remote writes: {args.output}")
            print(f"Prepared provenance SHA-256: {digest(args.output / PROVENANCE)}")
            return
        expected_bytes = {SUMS: sums, PROVENANCE: canonical(manifest)}
        expected_hashes = {item["name"]: (item["size"], item["sha256"]) for _, item in records}
        expected_hashes.update({name: (len(value), hashlib.sha256(value).hexdigest()) for name, value in expected_bytes.items()})
        current_assets = release_assets(current_release, set(expected_hashes))
        require(current_assets == assets, "release assets changed during verification")
        for name, (size, expected_sha) in expected_hashes.items():
            asset = current_assets[name]
            require(asset["size"] == size and asset["digest"] == f"sha256:{expected_sha}",
                    "release asset metadata differs from original CI bytes")
            validate_asset_url(args.command, current_release, args.tag, name, asset.get("browser_download_url"))
            destination = work / ("verified-" + name)
            if args.command == "verify-published":
                public_download(args.tag, name, destination, size, expected_sha)
            else:
                api_download(f"releases/assets/{asset['id']}", destination, size, "application/octet-stream")
                require(destination.stat().st_size == size and digest(destination) == expected_sha, "draft bytes differ")
        require(stable_snapshot(args.tag, helper) == stable, "stable routes changed during downloads")
        check_tag(args.tag, args.source_commit)
        check_build_tags(args.tag, args.source_commit)
        final_release = api(f"releases/{args.release_id}")
        release_identity(final_release, args.release_id, args.tag, args.command != "verify-published", args.source_commit)
        require(provenance_binding(final_release["body"]) == expected_provenance, "release provenance binding changed")
        require(release_assets(final_release, set(expected_hashes)) == current_assets, "release changed during byte checks")
        print(f"Verified {args.command}: original CI evidence, all nine asset bytes, unchanged stable routes")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, TypeError, OSError, subprocess.SubprocessError, zipfile.BadZipFile) as error:
        print(f"CI direct beta verification failed: {error}", file=sys.stderr)
        raise SystemExit(1)
