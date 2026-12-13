#!/usr/bin/env bash
# Offline contributor inputs only. The shipping and staged SDK builders have
# separate ABI and symbol-retention requirements and never call this helper.
# VORTX_ENGINE_DIR must point at the exact clean, pinned Cargo workspace.
# All three output paths must be fresh absolute leaves outside both checkouts.
# Only the full matrix is eligible for a separate disclosure and package audit.
set -euo pipefail
umask 077
scripts="$(cd "$(/usr/bin/dirname "$0")" && pwd -P)"
[[ -z "${RUSTFLAGS+x}${CARGO_ENCODED_RUSTFLAGS+x}${CARGO_BUILD_RUSTFLAGS+x}${RUSTC_WRAPPER+x}${RUSTC_WORKSPACE_WRAPPER+x}" ]] || {
    echo 'Apple contributor build stopped (ambient compiler overrides).' >&2
    exit 1
}
# Neither build scripts nor developer tools inherit login or signing credentials.
allowed=("HOME=$HOME" "PATH=$PATH" LC_ALL=C GIT_OPTIONAL_LOCKS=0 GIT_NO_LAZY_FETCH=1)
for key in VORTX_ENGINE_DIR CARGO_HOME RUSTUP_HOME CARGO_BUILD_JOBS DEVELOPER_DIR TMPDIR; do
    [[ -z "${!key:-}" ]] || allowed+=("$key=${!key}")
done
exec /usr/bin/env -i "${allowed[@]}" /bin/bash --noprofile --norc -c '
    set -euo pipefail
    scripts="$1"
    shift
    source "$scripts/lib/apple-engine-hardening.sh"
    apple_contributor_build "$@"
' apple-contributor "$scripts" "$@"
