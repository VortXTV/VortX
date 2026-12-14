#!/usr/bin/env bash
# Source from an explicitly selected contributor build. Prints Cargo's
# space-separated flags, without inheriting options from the calling shell.
VORTX_ENGINE_RECIPE=1

vortx_engine_rustflags() {
    [[ $# == 1 ]] || return 1
    local engine="$1" cargo="${CARGO_HOME:-${HOME:?}/.cargo}" rustup="${RUSTUP_HOME:-${HOME:?}/.rustup}" path
    for path in "$engine" "$cargo" "$rustup"; do
        [[ "$path" == /* && "$path" != / && -d "$path" && "$path" != *[[:space:][:cntrl:]=]* ]] || return 1
        [[ "$(cd "$path" && pwd -P)" == "$path" ]] || return 1
    done
    [[ "$engine" != "$cargo" && "$engine" != "$rustup" && "$cargo" != "$rustup" ]] || return 1
    printf '%s %s %s %s\n' "--remap-path-prefix=$engine=/vortx-engine" \
        "--remap-path-prefix=$cargo=/cargo" "--remap-path-prefix=$rustup=/rustup" '-Zlocation-detail=none'
}
