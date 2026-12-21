#!/bin/bash -e

## Dependency versions

v_platform=android-37.0
v_sdk=14742923_latest
v_ndk=30.0.16248370
v_sdk_build_tools=37.0.0
v_cmake=4.4.5

v_lua=5.2.4
# Official full archive SHA-256: https://www.lua.org/ftp/ . mpv 0.42 supports Lua 5.1 and 5.2.
v_lua_sha256=b9e2e4aad6789b3b63a056d442f7b39f0ecfca3ae0f1fc0ae4e9614401b69f4b
v_libunibreak=8_0_1
v_libunibreak_sha256=ac0dcc96c395bc86ff7f86f6b91d8b45bc8c39db775f3f1e73f947a11520737b
v_libass=0.17.5
v_libass_sha=4a05d8127f525943ebf45fdc6497c9e665947f0d
v_harfbuzz=15.2.0
v_harfbuzz_sha=ed51d202cfd0c29372d3ee056eb0dc715688a410
v_fribidi=1.0.18
v_fribidi_sha=15393e4937aa95bcf865d92143735746aeb654fa
v_freetype=2-15-0
v_freetype_sha=37515cf56ba3349656049edbed89ffc6f6466f2d
v_freetype_dlg_sha=395ccad2c1e0daae535c4d20bb0a3f2424648e17
v_libxml2=2.15.4
v_libxml2_sha=96498992efa48d52b0e8b83058bd88dbdaf153c1
v_fontconfig=2.18.4
v_fontconfig_sha=fbe1d59967aabb7b05e785c7a86704a1ece8fa6f
v_mbedtls=3.6.8
v_mbedtls_sha=82e69999f91126589a28b70dd75b69fbcabe2711
v_mbedtls_framework_sha=ced31491c5ec907a6be533512f19dc1779230ac1
# Stable libplacebo v7.387.0 retains the prior custom FEL base (141 ahead, 0 behind).
# Android has no LittleCMS dependency; do not invent an LCMS runtime upgrade here.
v_libplacebo_sha=275f7dea27924cdd34ab2e6c20e448b6bc4fab65
v_dav1d=1.5.5
v_dav1d_sha=6c7bee685677fd997a431302be4fea8ea4017606
v_ffmpeg=9.1
v_ffmpeg_sha=74e4393595cf2b5857f0da925c4e0dd74ea306e5
v_mpv_sha=b0841e8c4d156b8403dc1876c4cbd9011eb583f3


## Dependency tree
# I would've used a dict but putting arrays in a dict is not a thing

dep_mbedtls=()
dep_dav1d=()
dep_ffmpeg=(mbedtls dav1d libxml2)
dep_freetype2=()
dep_fontconfig=(libxml2 freetype)
dep_fribidi=()
dep_harfbuzz=()
dep_libunibreak=()
dep_libass=(freetype fontconfig fribidi harfbuzz libunibreak)
dep_lua=()
dep_libplacebo=()
dep_mpv=(ffmpeg libass lua libplacebo)
dep_mpv_android=(mpv)
