"""Android build inputs that close known security advisories.

Source checks only: no Gradle run and no network. The runtime OkHttp version is proven separately by
android/app/src/test/kotlin/com/vortx/android/net/OkHttpCertificateBlocklistFloorTest.kt.
"""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
ANDROID = ROOT / "android"

# One exact wrapper distribution, with the SHA-256 Gradle publishes for it at
# https://services.gradle.org/distributions/gradle-<version>-bin.zip.sha256
GRADLE_VERSION = "9.9.4"
GRADLE_BIN_SHA256 = "b2e9488498a2495d12f499d55c9a16fc48b1961ef051d384e13276e333de9f9b"

# First Gradle 9 release that fixes each advisory (github.com/gradle/gradle/security/advisories).
# Every 9.x release up to and including 9.9.0 is affected by all five.
GRADLE_9_FIRST_FIXED = {
    "GHSA-3cfg-jpcr-gfp3": (9, 9, 1),  # critical: version catalog accessor code injection
    "GHSA-586q-8676-p43g": (9, 9, 4),  # critical: Kotlin DSL plugin accessor code injection
    "GHSA-882j-w269-vr32": (9, 9, 4),  # includeModule content filter matched as a regular expression
    "GHSA-7f7r-77ff-fr6f": (9, 9, 2),  # dependency verification skipped transitive snapshots
    "GHSA-35pj-rg5r-8rpv": (9, 9, 2),  # daemon registry creation race exposed daemon tokens
}

# OkHttp 5.5.1 refuses the eight compromised eMudhra intermediates. Sources: the OkHttp 5.5.1
# changelog entry (https://github.com/square/okhttp/blob/parent-5.5.1/CHANGELOG.md#version-551) and
# the Mozilla dev-security-policy thread it links
# (https://groups.google.com/a/mozilla.org/g/dev-security-policy/c/0R3XLJL6FuE/m/0XofdebrAAAJ).
# OkHttp published no CVE or GHSA for this change. Devices without Google Play Services (Fire TV and
# other AOSP builds) get that refusal only from our copy.
OKHTTP_FLOOR = (5, 5, 1)


def read_properties(text: str) -> dict[str, str]:
    values = {}
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith(("#", "!")):
            continue
        key, separator, value = line.partition("=")
        if not separator:
            raise ValueError(f"Unsupported properties line: {line}")
        if key in values:
            raise ValueError(f"Duplicate properties key: {key}")
        values[key.strip()] = value.strip().replace("\\:", ":")
    return values


def release_version(text: str) -> tuple[int, int, int]:
    if not re.fullmatch(r"\d+\.\d+\.\d+", text):
        raise ValueError(f"Not an exact release version: {text!r}")
    return tuple(int(part) for part in text.split("."))


def wrapper_version(properties: dict[str, str]) -> tuple[int, int, int]:
    match = re.fullmatch(r"https://services\.gradle\.org/distributions/gradle-(\d+\.\d+\.\d+)-bin\.zip",
                         properties.get("distributionUrl", ""))
    if not match:
        raise ValueError("The wrapper must name one exact official -bin distribution")
    return release_version(match.group(1))


def open_gradle_advisories(version: tuple[int, int, int]) -> list[str]:
    return sorted(ghsa for ghsa, fixed in GRADLE_9_FIRST_FIXED.items() if version < fixed)


def catalog_version(catalog: str, key: str) -> tuple[int, int, int]:
    found = re.findall(rf'^{re.escape(key)}\s*=\s*"([^"]*)"\s*$', catalog, flags=re.MULTILINE)
    if len(found) != 1:
        raise ValueError(f"Expected one [versions] entry for {key}, found {len(found)}")
    return release_version(found[0])


class GradleWrapperPin(unittest.TestCase):
    def setUp(self):
        path = ANDROID / "gradle/wrapper/gradle-wrapper.properties"
        self.properties = read_properties(path.read_text(encoding="utf-8"))

    def test_wrapper_names_one_exact_official_distribution_and_its_published_checksum(self):
        self.assertEqual(self.properties["distributionUrl"],
                         f"https://services.gradle.org/distributions/gradle-{GRADLE_VERSION}-bin.zip")
        self.assertEqual(self.properties["distributionSha256Sum"], GRADLE_BIN_SHA256)
        self.assertEqual(self.properties["validateDistributionUrl"], "true")

    def test_wrapper_version_closes_every_known_gradle_advisory(self):
        self.assertEqual(open_gradle_advisories(wrapper_version(self.properties)), [])

    def test_advisory_gate_rejects_the_previous_and_fallback_versions(self):
        self.assertEqual(open_gradle_advisories((9, 7, 0)), sorted(GRADLE_9_FIRST_FIXED))
        self.assertEqual(open_gradle_advisories((9, 8, 2)), sorted(GRADLE_9_FIRST_FIXED))
        self.assertEqual(open_gradle_advisories((9, 9, 1)),
                         ["GHSA-35pj-rg5r-8rpv", "GHSA-586q-8676-p43g",
                          "GHSA-7f7r-77ff-fr6f", "GHSA-882j-w269-vr32"])
        for url in ("https://services.gradle.org/distributions/gradle-9.9.4-all.zip",
                    "https://example.com/distributions/gradle-9.9.4-bin.zip",
                    "https://services.gradle.org/distributions/gradle-9.9.4-rc-1-bin.zip"):
            with self.subTest(url=url), self.assertRaises(ValueError):
                wrapper_version({"distributionUrl": url})


class OkHttpPin(unittest.TestCase):
    def setUp(self):
        self.catalog = (ANDROID / "gradle/libs.versions.toml").read_text(encoding="utf-8")

    def test_okhttp_is_one_exact_version_at_or_above_the_blocklist_floor(self):
        self.assertGreaterEqual(catalog_version(self.catalog, "okhttp"), OKHTTP_FLOOR)

    def test_the_app_library_uses_that_version(self):
        self.assertRegex(self.catalog, re.compile(
            r'^okhttp = \{ group = "com\.squareup\.okhttp3", name = "okhttp", version\.ref = "okhttp" \}$',
            re.MULTILINE))

    def test_floor_rejects_the_unpatched_release_and_ranges(self):
        self.assertLess(catalog_version('okhttp = "5.5.0"\n', "okhttp"), OKHTTP_FLOOR)
        for text in ('okhttp = "[5.5.1,)"\n', 'okhttp = "5.+"\n', 'okhttp = "5.5.1"\nokhttp = "5.5.0"\n'):
            with self.subTest(text=text), self.assertRaises(ValueError):
                catalog_version(text, "okhttp")


class OkioPin(unittest.TestCase):
    def test_both_editions_constrain_okio_and_its_jvm_variant(self):
        catalog = (ANDROID / "gradle/libs.versions.toml").read_text(encoding="utf-8")
        app = (ANDROID / "app/build.gradle.kts").read_text(encoding="utf-8")
        self.assertGreaterEqual(catalog_version(catalog, "okio"), (3, 19, 0))
        constraints = re.search(r"(?ms)^    constraints \{(.*?)^    \}", app)
        self.assertIsNotNone(constraints)
        for suffix, module in (("core", "okio"), ("jvm", "okio-jvm")):
            with self.subTest(module=module):
                self.assertIn(f'okio-{suffix} = {{ group = "com.squareup.okio", name = "{module}", version.ref = "okio" }}',
                              catalog.splitlines())
                self.assertIn(f"implementation(libs.okio.{suffix})", constraints.group(1))


class MediaSessionDependencies(unittest.TestCase):
    def test_player_and_first_frame_runner_select_the_same_android_guava(self):
        catalog = (ANDROID / "gradle/libs.versions.toml").read_text(encoding="utf-8")
        app = (ANDROID / "app/build.gradle.kts").read_text(encoding="utf-8")
        runner = (ROOT / "scripts/test-android-first-frame-presentation.sh").read_text(encoding="utf-8")
        self.assertEqual(len(re.findall(r'^guava = "\d+\.\d+\.\d+-android"$', catalog, re.MULTILINE)), 1)
        self.assertIn('guava = { group = "com.google.guava", name = "guava", version.ref = "guava" }', catalog)
        self.assertIn('implementation(libs.guava)', app)
        self.assertIn('guava_version="$(catalog_version guava -android)"', runner)


class ReviewedMpvComponentOnly(unittest.TestCase):
    """The Full flavor links only the reviewed, checksum-pinned component; no Maven libmpv."""

    def assertAbsent(self, needle: str, text: str, where: str) -> None:
        self.assertFalse(needle in text, f"{needle!r} is still present in {where}")

    def test_catalog_has_no_maven_libmpv_coordinate(self):
        catalog = (ANDROID / "gradle/libs.versions.toml").read_text(encoding="utf-8")
        for needle in ("dev.jdtech.mpv", "mpvLibmpv", "mpv-libmpv"):
            self.assertAbsent(needle, catalog, "the version catalog")

    def test_root_build_selects_only_the_checksum_pinned_component(self):
        root_build = (ANDROID / "build.gradle.kts").read_text(encoding="utf-8")
        for needle in ("libs.mpv", "vortxMpvComponentSelected"):
            self.assertAbsent(needle, root_build, "android/build.gradle.kts")
        self.assertEqual(root_build.count('extra["vortxMpvAarDependency"] ='), 1)
        self.assertIn('extra["vortxMpvAarDependency"] = files(aar).builtBy(verifyMpvComponent)', root_build)

    def test_seam_checks_the_component_abi_set_unconditionally(self):
        seam = (ANDROID / "mpv-seam/build.gradle.kts").read_text(encoding="utf-8")
        self.assertAbsent("vortxMpvComponentSelected", seam, "android/mpv-seam/build.gradle.kts")
        self.assertIn("check(abis.map { it.name }.toSet() == androidAbis.toSet())", seam)

    def test_committed_descriptor_selects_one_reviewed_component(self):
        descriptor = read_properties((ANDROID / "mpv-component.properties").read_text(encoding="utf-8"))
        self.assertEqual(set(descriptor), {"url", "sha256"})
        self.assertRegex(descriptor["url"], r"^https://github\.com/VortXTV/VortX/releases/download/"
                                            r"vendor-[A-Za-z0-9._-]+/[A-Za-z0-9._-]+\.aar$")
        self.assertRegex(descriptor["sha256"], r"^[0-9a-f]{64}$")


if __name__ == "__main__":
    unittest.main()
