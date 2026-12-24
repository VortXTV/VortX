# Community JavaScript add-on runtime inventory

This directory contains a source-built interpreter. Builds use only the checked-in files below and
never download dependencies.

| Component | Version | Source and reproducibility pin | License |
| --- | --- | --- | --- |
| QuickJS | 2026-06-04 | `https://bellard.org/quickjs/quickjs-2026-06-04.tar.xz`, archive SHA-256 `b376e839b322978313d929fd20663b11ba58b75df5a46c126dd19ea2fa70ad2a`; C and header files have trailing spaces and tabs removed, with hashes in `SHA256SUMS` | MIT, `LICENSE` |
| crypto-js resource | 4.2.0 | Checked-in resource SHA-256 `769a555de553babc35a3338f344dd7aa16260c93cea2c7db290707c90484e7cc` | MIT |
| cheerio resource | 1.2.0 | Checked-in resource SHA-256 `dadcd7dd92f9cb6a1dbae5c8bde5efbb6844d5b23a0b108a18770fecc9b63015` | MIT |

Compile `quickjs.c`, `cutils.c`, `libregexp.c`, `libunicode.c`, `dtoa.c`, and
`VortXQuickJSBridge.c` as GNU C11 with `CONFIG_VERSION=\"2026-06-04\"`. XcodeGen applies that definition to
every Apple application target through `project.yml`.

From this directory, run `shasum -a 256 -c SHA256SUMS` to check the vendored files. The manifest covers
all upstream C sources, headers, the licence and version. The VortX bridge is maintained separately.
The Apple and Android targets use the same packaged JS assets and parser licence notices.
The [browser build](../../../../scripts/jsproviders/cheerio/README.md) pins css-what 8.1.0 and documents how to regenerate and test the parser and its third-party notices.

The bridge is intentionally small and contains no provider implementation. Provider code is downloaded only
after manifest validation and is never copied into this directory.
