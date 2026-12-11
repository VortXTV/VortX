Google Cast in VortX for iPhone and iPad

Google Cast SDK 4.8.6 (Google):
  The Cast SDK binaries are under Google's own Cast SDK terms of service and
  license agreement, not under an open-source license. https://developers.google.com/cast
  The Swift package manifest that fetches them, google-cast-ios-sdk, is Apache-2.0: Apache-2.0.txt.
  Source: https://github.com/googlecast/google-cast-ios-sdk (tag 4.8.6)

GTMSessionFetcher 3.x (Google), Apache-2.0: Apache-2.0.txt.
  The Cast SDK package depends on it (up to the next major version from 3.0.0); Swift Package
  Manager resolves the exact 3.x release when the app is built.
  Source: https://github.com/google/gtm-session-fetcher

The Apple TV and Mac apps do not include the Cast SDK or GTMSessionFetcher; this folder is bundled
with every app because the license folder is shared. The VortX application code is under the license
in its LICENSE file, and that source is at https://github.com/VortXTV/VortX. The VortX engine inside
the app is proprietary and is not part of that source.
