#!/usr/bin/env bash
# Install the pinned ripgrep release binary for the CI contract scripts.
#
# Homebrew no longer builds bottles for Intel macOS runners, so `brew install ripgrep` there builds
# ripgrep, Rust and their dependencies from source and outlives the job. This fetches the official
# release binary by exact version and admits it only when its SHA-256 matches the pin below. The
# digests are the ones GitHub publishes for the 15.2.0 release assets; change the version and both
# digests together, in review.
set -euo pipefail

RIPGREP_VERSION="15.2.0"
case "$(uname -s)-$(uname -m)" in
  Darwin-x86_64)
    target="x86_64-apple-darwin"
    sha256="af7825fcc69a2afc7a7aea55fc9af90e26421d8f20fe59df32e233c0b8a231c1"
    ;;
  Darwin-arm64)
    target="aarch64-apple-darwin"
    sha256="3750b2e93f37e0c692657da574d7019a101c0084da05a790c83fd335bad973e4"
    ;;
  *)
    echo "install-pinned-ripgrep: no pinned ripgrep for $(uname -s) $(uname -m)" >&2
    exit 1
    ;;
esac

# The base URL can point a test at a stand-in release. It cannot weaken the pin: whatever it serves
# must still match the digest above.
base_url="${RIPGREP_RELEASE_BASE_URL:-https://github.com/BurntSushi/ripgrep/releases/download}"
name="ripgrep-${RIPGREP_VERSION}-${target}"
download_dir="$(mktemp -d "${RUNNER_TEMP:?RUNNER_TEMP is required}/pinned-ripgrep-download.XXXXXX")"
archive="$download_dir/$name.tar.gz"

curl -fsSL --retry 3 -o "$archive" "$base_url/${RIPGREP_VERSION}/$name.tar.gz"
printf '%s  %s\n' "$sha256" "$archive" > "$archive.sha256"
shasum -a 256 -c "$archive.sha256"

install_dir="$(mktemp -d "$RUNNER_TEMP/pinned-ripgrep.XXXXXX")"
tar -xzf "$archive" -C "$install_dir"
test -x "$install_dir/$name/rg"
"$install_dir/$name/rg" --version
echo "$install_dir/$name" >> "${GITHUB_PATH:?GITHUB_PATH is required}"
