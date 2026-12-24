#!/bin/bash -e

. ./include/depinfo.sh

[ -z "$WGET" ] && WGET=wget

mkdir -p deps && cd deps

# mbedtls
[ ! -d mbedtls ] && git clone --depth 1 --branch v$v_mbedtls --recurse-submodules https://github.com/Mbed-TLS/mbedtls.git mbedtls
[ "$(git -C mbedtls rev-parse HEAD)" = "$v_mbedtls_sha" ] || {
    echo "mbedTLS source does not match the reviewed maintenance pin; refusing reuse" >&2
    exit 1
}
[ "$(git -C mbedtls/framework rev-parse HEAD)" = "$v_mbedtls_framework_sha" ] || {
    echo "mbedTLS framework does not match the reviewed submodule pin; refusing reuse" >&2
    exit 1
}

# dav1d
[ ! -d dav1d ] && git clone --depth 1 --branch $v_dav1d https://code.videolan.org/videolan/dav1d.git dav1d
[ "$(git -C dav1d rev-parse HEAD)" = "$v_dav1d_sha" ] || {
    echo "dav1d source does not match the reviewed stable pin; refusing reuse" >&2
    exit 1
}

# ffmpeg
[ ! -d ffmpeg ] && git clone --depth 1 --branch n$v_ffmpeg https://github.com/FFmpeg/FFmpeg.git ffmpeg
[ "$(git -C ffmpeg rev-parse HEAD)" = "$v_ffmpeg_sha" ] || {
    echo "FFmpeg source does not match the reviewed maintenance pin; refusing reuse" >&2
    exit 1
}

# freetype2
[ ! -d freetype ] && git clone --depth 1 --branch VER-$v_freetype https://gitlab.freedesktop.org/freetype/freetype.git freetype
[ "$(git -C freetype rev-parse HEAD)" = "$v_freetype_sha" ] || {
    echo "FreeType source does not match the reviewed stable pin; refusing reuse" >&2
    exit 1
}
# The Android source receipt includes each tracked Gitlink, even with debug logging off.
if [ ! -e freetype/subprojects/dlg/.git ]; then
    git -C freetype submodule update -q --init --depth 1 -- subprojects/dlg
fi
[ "$(git -C freetype/subprojects/dlg rev-parse HEAD)" = "$v_freetype_dlg_sha" ] || {
    echo "FreeType dlg does not match the reviewed submodule pin; refusing reuse" >&2
    exit 1
}

# fribidi
[ ! -d fribidi ] && git clone --depth 1 --branch v$v_fribidi https://github.com/fribidi/fribidi.git fribidi
[ "$(git -C fribidi rev-parse HEAD)" = "$v_fribidi_sha" ] || {
    echo "fribidi source does not match the reviewed stable pin; refusing reuse" >&2
    exit 1
}

# harfbuzz
[ ! -d harfbuzz ] && git clone --depth 1 --branch $v_harfbuzz https://github.com/harfbuzz/harfbuzz.git harfbuzz
[ "$(git -C harfbuzz rev-parse HEAD)" = "$v_harfbuzz_sha" ] || {
    echo "harfbuzz source does not match the reviewed stable pin; refusing reuse" >&2
    exit 1
}

# libunibreak
# Verify the exact official release archive before extraction; never reuse unverified sources.
bash -e ../include/download-libunibreak.sh "$v_libunibreak" "$v_libunibreak_sha256"

# libxml2
[ ! -d libxml2 ] && git clone --depth 1 --branch v$v_libxml2 https://gitlab.gnome.org/GNOME/libxml2.git libxml2
[ "$(git -C libxml2 rev-parse HEAD)" = "$v_libxml2_sha" ] || {
    echo "libxml2 source does not match the reviewed stable pin; refusing reuse" >&2
    exit 1
}

# fontconfig
[ ! -d fontconfig ] && git clone --depth 1 --branch $v_fontconfig https://gitlab.freedesktop.org/fontconfig/fontconfig.git fontconfig
[ "$(git -C fontconfig rev-parse HEAD)" = "$v_fontconfig_sha" ] || {
    echo "fontconfig source does not match the reviewed stable pin; refusing reuse" >&2
    exit 1
}

# libass
[ ! -d libass ] && git clone --depth 1 --branch $v_libass https://github.com/libass/libass.git libass
[ "$(git -C libass rev-parse HEAD)" = "$v_libass_sha" ] || {
    echo "libass source does not match the reviewed stable pin; refusing reuse" >&2
    exit 1
}

# lua
# Never silently reuse an old unverified source directory or pipe a response to tar.
bash -e ../include/download-lua.sh "$v_lua" "$v_lua_sha256"

# Exact shared custom commits; no moving branch or older stable-tag fallback.
fetch_commit() {
    local dir=$1 url=$2 sha=$3
    if [ ! -d "$dir" ]; then
        git init -q "$dir"
        git -C "$dir" remote add origin "$url"
        git -C "$dir" fetch -q --depth 1 origin "$sha"
        git -C "$dir" checkout -q --detach FETCH_HEAD
    fi
    [ "$(git -C "$dir" rev-parse HEAD)" = "$sha" ] || {
        echo "$dir source does not match the reviewed commit pin; refusing reuse" >&2
        exit 1
    }
}

# libplacebo
fetch_commit libplacebo https://code.videolan.org/videolan/libplacebo.git "$v_libplacebo_sha"
git -C libplacebo submodule update -q --init --recursive --depth 1

# mpv
fetch_commit mpv https://github.com/mpv-player/mpv.git "$v_mpv_sha"

cd ..
