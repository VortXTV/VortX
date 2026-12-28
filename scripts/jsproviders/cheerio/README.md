# Cheerio browser resource

Use Node 22.24.0 and npm 12.2.3. Run the following from the repository root with a new output directory under the workspace build folder.

```sh
sh scripts/jsproviders/cheerio/rebuild.sh ../_build/cheerio-review
```

The script performs a locked install with lifecycle scripts disabled and builds in the new directory. It never replaces the app resources. A warm npm cache also supports an offline rebuild with `npm_config_offline=true`. The second argument can point to a local copy of the app’s `runtime-preamble.js`.

Compare the three files under `dist/` with the checked-in JavaScript and the two notices before replacing them. Repeat in a second empty directory and compare their bytes. Review `embedded.json` against every shipped notice. The browser bundle contains no external imports. Node helpers, the bundler and test fixtures stay outside the app.

- Use Cheerio’s explicit browser entry to avoid its Node loader and network API. The CommonJS export retains the older callable interface and static helpers.
- The [css-what 8.1.0 override](https://registry.npmjs.org/css-what/8.1.0) exceeds the ranges declared by both selector consumers. Their default dependency has [selector parsing](https://github.com/advisories/GHSA-2xp8-p559-r942), [serialization](https://github.com/advisories/GHSA-9j36-46c5-8qff) and [delimiter handling](https://github.com/advisories/GHSA-4x64-245j-54h4) advisories. Recheck compatibility when updating either consumer.
- The [domutils 4.1.2 override](https://registry.npmjs.org/domutils/4.1.2) addresses [GHSA-42h4-gpjh-8xhf](https://github.com/advisories/GHSA-42h4-gpjh-8xhf) and [GHSA-67qx-9g9r-35qr](https://github.com/advisories/GHSA-67qx-9g9r-35qr). Cheerio 1.2 and its selectors still expect the v3 adapter. `domutils-adapter.mjs` supplies `isTag` from domhandler and exposes the browser operations they use. Review these exports when updating any consumer.
- The [parse5 8.1.1 override](https://registry.npmjs.org/parse5/8.1.1) addresses [GHSA-wp8c-jm64-5g84](https://github.com/advisories/GHSA-wp8c-jm64-5g84). Both overrides exceed the versions requested by Cheerio. The fixtures check overlapping roots, node removal, entity decoding and HTML fragment serialization. Retire the overrides and adapter when upstream supports the patched versions directly.
- The generator verifies the two upstream entity tables by hash and emits their little-endian words directly as typed arrays. It checks that both arrays reproduce the original encoded bytes. Providers can load the tables before browser globals are available.
- The published boolbase 1.0.0 archive specifies ISC but has no standalone license file. Its author and standard terms are included separately in the generator. All other embedded notices come from the corresponding package archives.

The smoke fixture evaluates synthetic local samples through the existing provider aliases. Verify startup and parser behavior within each native interpreter’s existing resource limits before release.
