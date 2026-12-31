#!/usr/bin/env bash
set -euo pipefail
# Type checks the real TV guide model, grid, Live TV memory and controls, and screens per platform SDK (tvOS 18,
# iOS 16, macOS 14) against signature stubs. No app build, device or network.
cd "$(dirname "$0")/.."
# Run guide behaviour alongside the platform checks, including the loaded-schedule fixtures.
bash scripts/test-live-guide.sh
bash scripts/test-live-multiview.sh
mkdir -p app/build
dir=$(mktemp -d app/build/live-guide-views.XXXXXX)
trap 'rm -rf "$dir"' EXIT
{
  printf '%s\n' 'import Foundation'
  # Exercise the production catalogue and selected-provider decoders, including restart admission.
  sed -n '/^enum LiveTypes /,/^}/p; /^struct CoreManifestResource: /,/^}/p; /^struct CoreMeta: /,/^}/p; /^struct CoreMetaItem: /,/^}/p; /^struct CoreMetaBehaviorHints: /,/^}/p;
          /^struct CoreLink: /,/^}/p; /^struct CoreVideo: /,/^}/p; /^struct EPGSchedule /,/^}/p;
          /^extension Array where Element == CoreVideo /,/^}/p; /^extension ISO8601DateFormatter /,/^}/p' \
    app/SourcesShared/CoreModels.swift
  sed -n '/^struct CoreBoardRow:/,/^}/p; /^struct CoreCatalogPage:/,/^}/p; /^struct CoreResourceRequest:/,/^}/p;
          /^struct CoreResourcePath:/,/^}/p; /^enum CoreLoadable</,/^}/p; /^struct CoreSearchSuggestion:/,/^}/p;
          /^struct CoreDiscover: Decodable/,/^struct CoreLibraryRequest: Codable/{p;};
          /^struct CoreLibraryRequest: Codable/,/^}/ { /^struct CoreLibraryRequest: Codable/!p; }' app/SourcesShared/CoreModels.swift
  sed -n '/^struct CoreCWItem: /,/^}/p; /^struct CoreLibState: /,/^}/p' app/SourcesShared/CoreModels.swift
  sed -n '/^struct CoreStream: /,/^}/p; /^extension CoreStream {/,/^}/p; /^struct CoreStreamBehaviorHints: /,/^}/p; /^struct CoreProxyHeaders: /,/^}/p;
          /^struct CoreStreamSourceGroup: /,/^}/p' app/SourcesShared/CoreModels.swift
  printf '%s\n' 'enum EpisodePlaybackIdentity {'
  sed -n '/    static func playableTorrentFileIndex(/,/^    }/p; /    static func usesSeriesLifecycle(/,/^    }/p' app/SourcesShared/CoreModels.swift
  printf '%s\n' '}'
  sed -n '/^enum StremioServer {/,$p' app/Tests/ProviderResourceHostStubs.swift | sed '/^final class CommunityStreamGateway:/,/^}/d'
  sed -n '/^indirect enum VortxJSON/,/^}/p; /^struct VortxResourceRequest:/,/^}/p; /^struct VortxResourceAddon:/,/^}/p; /^struct VortxResourceGroup:/,/^}/p; /^struct VortxResourceSnapshot:/,/^}/p' app/SourcesShared/VortxResourceBridge.swift
  sed -n '/^enum VortxResourceProjection {/,/^}/p' app/SourcesShared/VortxResourceProjection.swift
  printf '%s\n' 'import CryptoKit'
  sed -n '/^extension LiveAgendaCaption {/,/^}$/p; /^extension LiveGuideChannel {/,/^}$/p' app/SourcesShared/ReleaseGrid.swift
  echo 'enum ReleaseGrid {'
  sed -n '/^    static func caption(/,/^    }$/p; /^    static func liveCaption(/,/^    }$/p; /^    static func stationName(/,/^    }$/p' app/SourcesShared/ReleaseGrid.swift
  echo '}'
  sed -n '/^enum VortxOnDemandProvider {/,/^}/p' app/SourcesShared/VortxNativeCoreFacade.swift
  sed -n '/^enum VortxNativeError/,/^}/p' app/SourcesShared/VortxNativeRuntime.swift
  printf '%s\n' 'enum VortxNativeHostPreferences {'
  sed -n '/^    static let forYouPrefix = /,/^    }$/p' app/SourcesShared/VortxNativeHostPreferences.swift
  printf '%s\n' '}'
  # ForYouViewStubs.swift names these For You and curation types; the guide never uses them, so empty
  # shapes are enough here (scripts/test-for-you-views.sh compiles the real ones).
  printf '%s\n' 'struct ForYouInterests {}' 'struct SmartCollection {}' 'struct CurationNativeEdit {}' 'struct VortxNativeHostFieldEdit {}'
  # NetworkShareViewStubs shares the player launch type. The guide has no share store.
  printf '%s\n' 'struct NetworkShareCaptions {}' 'struct NetworkShare {}' 'struct NetworkShareListing {}'
  cat <<'SWIFT'
@MainActor final class RecommendationFeedback: ObservableObject {
    static let shared = RecommendationFeedback()
    struct Viewer: Equatable { let stamp: String }
    let revision: UInt64 = 0
    let viewer: Viewer? = nil
}
SWIFT
} > "$dir/support.swift"
shared=(
  "$dir/support.swift" app/Tests/ForYouViewStubs.swift app/Tests/NetworkShareViewStubs.swift app/Tests/LiveGuideViewStubs.swift
  app/Tests/LiveViewStubs.swift app/SourcesShared/ValueChangeObservation.swift
  app/SourcesShared/UsenetStreamValidation.swift app/SourcesShared/LiveStationLocks.swift
  app/SourcesShared/LiveStationAlternatives.swift app/SourcesShared/ProfileAddonPreferences.swift app/SourcesShared/TabBarPrefs.swift
  app/SourcesShared/ReceiverURLPolicy.swift app/SourcesShared/AirPlayVideoPolicy.swift
  app/SourcesShared/LiveResponsePermissions.swift
  app/SourcesShared/LiveRecordingMedia.swift app/SourcesShared/LiveRecordingRules.swift app/SourcesShared/LiveRecordingVault.swift
  app/SourcesShared/LiveRecordingPlayback.swift app/SourcesShared/LiveRecordingSession.swift app/SourcesShared/LiveRecordingView.swift
  app/SourcesShared/LiveGuide.swift app/SourcesShared/LiveGuideGrid.swift app/SourcesShared/LiveProgrammePlayback.swift
  app/SourcesShared/LiveStationHUD.swift app/SourcesShared/LiveStationHUDPolicy.swift
  app/Sources/Player/MPVTrack.swift app/Sources/Player/AudioLanguagePolicy.swift
  app/SourcesShared/LiveSportsAgenda.swift app/SourcesShared/LiveSportsAgendaView.swift
  app/Tests/LiveMultiviewStubs.swift app/SourcesShared/LiveViewer{Lease,Eligibility}.swift app/SourcesShared/FullscreenPlaybackGate.swift
  app/SourcesShared/JSProviders/{JSProviderURLPolicy,PinnedHTTPClient,CommunityStreamGateway}.swift
  app/Sources/Player/StreamRequestHeaderPolicy.swift app/SourcesShared/ThemeFileJSON.swift
  app/SourcesShared/LiveMultiview{Direct,Media,Playback,Player,Session,Grid,View}.swift
  app/SourcesShared/LiveGuideEditing.swift app/SourcesShared/LiveGuideSettings.swift
  app/SourcesShared/LiveTVPreferences.swift app/SourcesShared/LiveTVControls.swift app/SourcesShared/LiveChannelManagement.swift
  app/SourcesShared/LiveStationGroupEditor.swift
  app/SourcesShared/AddonDisplayText.swift app/SourcesShared/LiveOnDemand.swift app/SourcesShared/LiveOnDemandMedia.swift app/SourcesShared/LiveStationTransfer.swift
  app/Tests/LiveOnDemandStubs.swift app/SourcesShared/LiveOnDemandPlayback.swift
  app/SourcesShared/LiveOnDemandView.swift app/SourcesShared/LiveStationTransferView.swift app/SourcesShared/QRCodeImage.swift
)
check() {
  local sdk=$1 target=$2
  shift 2
  xcrun --sdk "$sdk" swiftc -typecheck -swift-version 5 -target "$target" "$@"
  local lite=""
  [[ " $* " == *" VORTX_NO_EMBEDDED_SERVER "* ]] && lite=" (Lite, VORTX_NO_EMBEDDED_SERVER)"
  printf 'type-checked: %s%s\n' "$target" "$lite"
}
check appletvsimulator arm64-apple-tvos18.0-simulator "${shared[@]}" app/SourcesTV/TVLiveGuideView.swift app/SourcesTV/LiveView.swift
# VortXTVLite compiles the same screens without the embedded server.
check appletvsimulator arm64-apple-tvos18.0-simulator -D VORTX_NO_EMBEDDED_SERVER "${shared[@]}" \
  app/SourcesTV/TVLiveGuideView.swift app/SourcesTV/LiveView.swift
check iphonesimulator arm64-apple-ios16.0-simulator "${shared[@]}" app/SourcesiOS/iOSLiveGuideView.swift app/SourcesiOS/iOSLiveView.swift
xcrun --sdk macosx swiftc -swift-version 5 -target arm64-apple-macos14.0 -parse-as-library "${shared[@]}" \
  app/SourcesiOS/iOSLiveGuideView.swift app/SourcesiOS/iOSLiveView.swift app/Tests/LiveGuideRenderingTests.swift -o "$dir/guide-ui"
"$dir/guide-ui"
xcrun --sdk macosx swiftc -swift-version 5 -target arm64-apple-macos14.0 -parse-as-library "${shared[@]}" \
  app/SourcesiOS/iOSLiveGuideView.swift app/SourcesiOS/iOSLiveView.swift app/Tests/LiveOnDemandTests.swift -o "$dir/on-demand"
"$dir/on-demand"
xcrun --sdk macosx swiftc -swift-version 5 -target arm64-apple-macos14.0 -parse-as-library "${shared[@]}" \
  app/SourcesiOS/iOSLiveGuideView.swift app/SourcesiOS/iOSLiveView.swift app/Tests/LiveMultiviewPresentationTests.swift -o "$dir/multiview-ui"
"$dir/multiview-ui"
echo "TV guide and Live TV views: type-checked on tvOS (and Lite), iOS and macOS"
# The screens' wiring the type check cannot see.
node - <<'NODE'
const fs = require('node:fs');
const read = (file) => fs.readFileSync(file, 'utf8');
const failures = [];
const check = (condition, message) => { if (!condition) failures.push(message); };
function slice(text, start, end) {
  const a = text.indexOf(start);
  const b = a < 0 ? -1 : text.indexOf(end, a + start.length);
  if (a < 0 || b < 0) { failures.push(`missing marker: ${start.trim()}`); return ''; }
  return text.slice(a, b);
}

// A reminder's Watch finds the channel first: a channel that is not listed right now gets no Watch, and the
// reminder is used up only once its channel opens.
const banner = slice(read('app/SourcesShared/LiveTVControls.swift'), 'struct LiveReminderBanner: View {', '\n}\n');
check(banner.includes('@ObservedObject private var profiles = ProfileStore.shared') &&
      banner.includes('access.canBrowseGuide') && banner.includes('first(where: access.allowsReminder)') && banner.includes('access.allowsReminder(reminder) { onWatch(reminder)') &&
      banner.includes('access.allowsReminder(reminder) { live.dismissReminder(reminder)') &&
      banner.includes('access.allowsReminder(reminder) && live.reminders.contains(reminder)'),
      'the banner observes profile policy and guards presentation, Watch, Dismiss and announcements');
check(!banner.includes('reminder.channelName') && banner.includes('catalogue?.reminderName(reminder)') &&
      banner.includes('banner(reminder, channelName: channelName)') && banner.includes('announce(reminder, started: started, access: access)'),
      'banner and spoken reminder use only the current presentation and preserve the saved reminder for actions');
check(banner.includes('let canWatch: (String) -> Bool'), 'the banner is told which channels can open');
check(banner.includes('if canWatch(reminder.channelKey) {'), 'Watch shows only for a channel that is listed right now');
check(!/dismissReminder\(reminder\)\s*onWatch\(reminder\)/.test(banner), 'Watch never forgets the reminder before its channel opens');
for (const file of ['app/SourcesTV/LiveView.swift', 'app/SourcesTV/TVLiveGuideView.swift',
                    'app/SourcesiOS/iOSLiveView.swift', 'app/SourcesiOS/iOSLiveGuideView.swift']) {
  const text = read(file);
  check(!text.includes('.recordOpened('), file + ' leaves station history untouched until playback');
  check(text.includes('LiveReminderBanner(canWatch:'), `${file} tells the banner which channels can open`);
  const watch = slice(text, 'private func watch(_ reminder: LiveReminder) {', '\n    }\n');
  check(watch.includes('.watchReminder(reminder'), `${file} opens the channel before the reminder is used up`);
}

// Previous pushes a stable value even when playback subsequently reorders the rail.
const tv = read('app/SourcesTV/LiveView.swift');
const previous = slice(slice(tv, '    private func chips(_ board: LiveStationBoard) -> some View {', '\n    }\n'), 'if let key = live.previousKey', '.accessibilityLabel(');
check(!previous.includes('NavigationLink'), 'the Previous chip is not a link built from the previous channel');
check(previous.includes('board.byKey[key]') && previous.includes('Button { open(previous) }'), 'the Previous chip opens its channel through the one value route');
check(tv.includes('.navigationDestination(item: $opened)'), 'the value route pushes the channel it was given');

// These checks bind the tested guide rules to real player actions, without launching a stream.
const phonePlayer = read('app/Sources/PlayerScreen.swift');
const tvPlayer = read('app/SourcesTV/TVPlayerView.swift');
check(phonePlayer.indexOf('private func liveChannelButton(') < phonePlayer.indexOf('private var touchHeader: PlayerTouchHeader'),
      'the shared live channel button must be declared outside the touch-only header');
for (const [name, player] of [['Apple TV', tvPlayer], ['iPhone, iPad and Mac', phonePlayer]]) {
  const first = slice(player, 'if ApplePlaybackStartPolicy.hasStarted(', 'if let t = pendingLibmpvResumeSeek');
  check(first.includes('ownsLivePresentation()') && first.includes('activeLoadToken == event.loadToken') &&
        first.includes('liveNavigation?.confirmPlayback(') && first.includes('!isTrailer') &&
        first.includes('downloadedPlayback == nil'), name + ' records the launched station only on its own first frame');
  const seek = slice(player, 'private func seekLiveProgramme(', '\n    }');
  check(player.includes('seekLiveProgramme(offer)') && seek.includes('await offer.seek') &&
        seek.includes('return liveProgrammeOffer') && seek.includes('activeLoadToken == offer.mount.load'),
        name + ' revalidates a dated live seek and handles only its own mount');
  const step = slice(player, 'private func openLiveChannel(', '\n    }');
  check(step.includes('stillOwnsCurrentContext(core: core)') && step.includes('!ProfileStore.shared.needsPicker'),
        name + ' rechecks playback ownership and profile access');
  check(step.includes('leavePlayback()') && step.includes('navigation.open('),
        name + ' uses real player teardown and the existing channel page');
}
check(phonePlayer.includes('previous: isLive ? liveChannelButton(') &&
      phonePlayer.includes('next: isLive ? liveChannelButton(') &&
      phonePlayer.includes('if isLive { liveChannelButton('), 'both touch and Mac transports expose channel controls');
check(tvPlayer.includes('navigation.steps.previous') && tvPlayer.includes('navigation.steps.next') &&
      read('app/SourcesTV/RootTabView.swift').includes('liveNavigation: req.liveNavigation'),
      'TV settings expose the neighbours of the launched channel only');
for (const file of ['app/SourcesiOS/iOSDetailView.swift', 'app/SourcesTV/DetailView.swift']) {
  check(read(file).includes('liveChannelPage?.navigation(') && read(file).includes('LiveProgrammeSchedule.capture('),
        file + ' passes the Live page and selected guide schedule on explicit playback');
}
for (const file of ['app/SourcesiOS/iOSLiveView.swift', 'app/SourcesTV/LiveView.swift', 'app/SourcesTV/TVLiveGuideView.swift']) {
  check(read(file).includes('LiveChannelPage(choice: ') && read(file).includes('LiveStationChoice('),
        file + ' carries the exact station and access captured at selection');
}

const grid = read('app/SourcesShared/LiveGuideGrid.swift');
const controls = read('app/SourcesShared/LiveTVControls.swift');
const agenda = read('app/SourcesShared/LiveSportsAgendaView.swift');
check(grid.includes('LiveSportsAgendaView(') && grid.includes('Label("Sports schedule"') &&
      agenda.includes('model.schedules') && !/URLSession|AsyncImage|\.request\(|loadMeta\(|loadStreams\(|beginPlayback/.test(agenda),
      'the shared sports schedule reads only existing guide data');
check(agenda.includes('access.allowsAlternatives') && agenda.includes('access.allowsSchedule(') &&
      agenda.includes('choice.canCorrect(using: model)') &&
      read('app/SourcesShared/LiveSportsAgenda.swift').includes('model.admitsReminder(') && agenda.includes('.canOpen(in:') &&
      agenda.includes('onOpen(') && agenda.includes('saveAgenda('),
      'channel choices recheck the viewer, visibility and on-air occurrence before normal navigation');
check(agenda.includes('presented && scenePhase == .active') &&
      agenda.includes('page == .event(event.id) || page == .channels(event.id)') &&
      agenda.includes('guard page == .channels(event.id), grant.accepts(channel), canCorrect(event)'),
      'retired pages, stale schedules and offscreen views cannot save an event correction');
check(grid.includes('!channel.isEventListing || access.allowsLinearDetail') &&
      grid.includes('(channel.isLinearStation || channel.isEventListing) && !choice.access.allowsLinearDetail'),
      'profile or PIN changes revoke event detail and delayed source admission');
check(agenda.includes('.focused(') && agenda.includes('onExitCommand') && agenda.includes('accessibility') &&
      grid.includes('cell.programme.guideTitle(on: channel, category: category)') && controls.includes('LiveAgendaCaption.safe(reminder.title, event: event)'),
      'schedule keyboard and remote focus, captions and announcements are protected');
for (const [name, player] of [['Apple TV', tvPlayer], ['iPhone, iPad and Mac', phonePlayer]]) {
  const command = slice(player, 'private func chooseLiveAlternative(', '\n    }');
  check(command.includes('liveAlternativePicker?.id ==') && command.includes('ownsLivePresentation()') &&
        command.includes('sourceSwitchGeneration') && command.includes('navigation.openAlternative(') &&
        command.includes('leavePlayback()') && command.includes('stillOwnsCurrentContext(core: core)'),
        name + ' switches only the live presentation and source that opened the alternative picker');
  check(player.includes('case .liveAlternatives:') && player.includes('openLiveAlternatives(') &&
        player.includes('liveAlternativeRows') && player.includes('String(localized: "Alternative channels")'),
        name + ' exposes an explicit alternative picker from the live player');
}
check(slice(phonePlayer, 'private var loadErrorActions:', '\n    }').includes('openLiveAlternatives(') &&
      slice(tvPlayer, 'private func handleFailurePress(', '\n    }').includes('openLiveAlternatives(') &&
      tvPlayer.includes('case "failure.alternatives": openLiveAlternatives()') &&
      slice(tvPlayer, 'private func handlePlaybackProblemPress(', '\n    }').includes(
        'if type == .downArrow && downOpensBackups { return false }') &&
      tvPlayer.includes('Down = alternative channels'),
      'a failed live load can choose an alternative by touch, remote or VoiceOver');
check(controls.includes('editAlternatives(') && controls.includes('LiveAlternativeEditor(') &&
      grid.includes('LiveAlternativeButton(') && grid.includes('LiveStationRoute(channel: station, primary: nil)'),
      'both the list menu and channel page expose explicit linking and ordinary steps reset the primary');
const alternatives = read('app/SourcesShared/LiveStationAlternatives.swift');
check(!/URLSession|AsyncImage|loadMeta\(|loadStreams\(|fetch\(|loadEnginePlayer|beginPlayback/.test(alternatives) &&
      alternatives.includes('access.allowsAlternatives') && controls.includes('!ProfileStore.activeIsKids()') &&
      controls.includes('pickerPresentation().pinChallenge == nil') && controls.includes('TabBarPrefs.hideLive') &&
      controls.includes('profiles.active?.isKids == kidsAtSelection') && grid.includes('!channel.isLinearStation || access.allowsLinearDetail') &&
      grid.includes('authorization.allows(access, backup:') && grid.includes('original?.primary.map(access.accepts)'),
      'alternative discovery is local and delayed source selection still checks the linked viewer');
check(phonePlayer.includes('onValueChange(of: liveAlternativeExpired)') && tvPlayer.includes('onChange(of: liveAlternativeExpired)') &&
      slice(tvPlayer, '.onChange(of: liveAlternativeExpired)', '\n        }').includes('if expired { closePanel() }') &&
      slice(tvPlayer, 'private func closePanel()', '\n    }').includes('if panelKind == .liveAlternatives { liveAlternativePicker = nil; panelRows = [] }') &&
      alternatives.includes('onExitCommand') && alternatives.includes('.onSubmit') && alternatives.includes('.focused('),
      'retired actions close the picker and keyboard and remote focus can leave search');
const bridge = read('app/SourcesShared/CoreBridge.swift');
const ios = read('app/SourcesiOS/iOSDetailView.swift');
const locks = read('app/SourcesShared/LiveStationLocks.swift');
const manager = read('app/SourcesShared/LiveChannelManagement.swift');
const repair = slice(manager, 'struct LiveStationRepairButton', 'struct LiveChannelManagementButton');
check(repair.includes('!LiveStationPrivacy.settingsLocked') &&
      /repair\(selected, current: \{[^}]*!LiveStationPrivacy.settingsLocked/.test(repair),
      'an old repair confirmation cannot reset channel settings while Main has locked them');
check(tv.includes('onChange(of: LiveStationAccess().catalogue?.id)') && tv.includes('access.accepts(item.channel)') &&
      tv.includes('focusModel.resetFocus(); seed()'),
      'same-rail membership changes revoke a focused station and its pending backdrop');
const titleFilter = slice(bridge, 'private func displayedTitleMatches(', '\n    }');
check(titleFilter.includes('let visible = cards.visibleSearch(membership)') &&
      titleFilter.includes('LiveTitleMatches.ranked(visible, for: query)') &&
      bridge.includes('searchResults = displayedTitleMatches(search.items, token: searchToken, membership: LiveStationPrivacy.membership)') &&
      bridge.includes('self.refreshLiveProtection(boardRefresh: true)') &&
      bridge.includes('stationViewer?.isCurrentViewer') && locks.includes('item.listingProvider'),
      'published searches keep provider ownership until filtering and replacements recheck stored rows');

check(read('app/SourcesShared/HomeGenreView.swift').includes('excludingUnboundLive(') &&
      bridge.includes('LiveStationPrivacy.permitsLookup(') && bridge.includes('stationInventory.excludingUnboundLive('),
      'cached genre pages, fresh direct requests and Home board refreshes use the restriction');
const tvTitles = read('app/SourcesTV/DetailView.swift');
const shelfWriter = read('app/SourcesTV/TopShelfSnapshotWriter.swift');
check(slice(ios, 'private func playTrailer(', '\n    }').includes('stationRevision == LiveStationPrivacy.shared.revision') &&
      slice(tvTitles, 'private func ownsTrailerAction(', '\n    }').includes('stationRevision == LiveStationPrivacy.shared.revision') &&
      slice(tvTitles, 'private func playTrailerStream(', '\n    }').includes('stationRevision == LiveStationPrivacy.shared.revision'),
      'delayed title and source trailers cannot revive an earlier station permission');
check(slice(ios, 'private func playMovie(', '\n    }').includes('stationRevision == LiveStationPrivacy.shared.revision') &&
      slice(ios, 'private func playStream(', '\n    }').includes('stationRevision == LiveStationPrivacy.shared.revision') &&
      slice(ios, 'private func play(\n', '\n    }').includes('stationRevision == LiveStationPrivacy.shared.revision') &&
      slice(tvTitles, 'private func playBestResolving(', '\n    }').includes('stationRevision == LiveStationPrivacy.shared.revision') &&
      slice(tvTitles, 'private func playResolving(', '\n    }').includes('stationRevision == LiveStationPrivacy.shared.revision'),
      'source and Watch callbacks cannot revive an earlier station permission');
check(slice(shelfWriter, 'static func publishCurrent()', '\n    }').includes('rows.excludingUnboundLive(LiveStationPrivacy.membership'),
      'all system shelf selections apply known denials before warming');
check(bridge.includes('if let stationSearch, stationSearch.viewer.isCurrentViewer, searchPublication.accepts(stationSearch.token)') &&
      bridge.includes('searchResults = displayedTitleMatches(stationSearch.items, token: stationSearch.token, membership: membership)'),
      'a retained search rechecks both providers before choosing a newly permitted peer');
const livePlay = slice(ios, 'private func playLiveStream(', '\n    }');
check(ios.includes('playLiveStream(stream, url: url, sourceOrigin: origin, enginePreference: preference)') &&
      livePlay.includes('SourceOrigin.current(for: stream, clicked: clicked, groups: sourceList.groups)') &&
      livePlay.includes('clicked == nil || origin != nil') && livePlay.includes('wasExplicitPick: clicked != nil') &&
      livePlay.includes('primePlayback(stream, origin: boundOrigin)') &&
      ios.includes('guard let current = SourceOrigin.current(for: stream, clicked: origin, groups: sourceList.groups)') &&
      ios.includes('core.loadEnginePlayer(for: stream, sourceGroupID: current.id)'),
      'an explicit Live row keeps its exact add-on through the player request, including embedded streams');
check(grid.includes('access.accepts(channel)') && grid.includes('selection.wrappedValue == original') &&
      grid.includes('channel.legacyKey == nil || boundAlternative') &&
      grid.includes('damagedAlternatives = linked == .damaged') &&
      grid.includes('damagedAlternatives || hasAlternatives || original?.authorization != nil') &&
      grid.includes('access.permitsAlternative(channel)') && grid.includes('revision == LiveTVPreferences.shared.alternativeRevision') &&
      grid.includes('origin?.utf8.elementsEqual(channel.addonBase.utf8)') &&
      alternatives.includes('source.providesMeta, source.providesStreams'),
      'overlapping and explicitly linked stations pin the exact live provider, including delayed source actions');
for (const file of ['app/SourcesiOS/iOSDetailView.swift', 'app/SourcesTV/DetailView.swift']) {
  const source = read(file);
  check((source.match(/LiveStationPrivacy\.permitsDetail\(/g) || []).length >= 2,
        file + ' protects the whole detail screen and delayed play or handoff');
  check(source.includes('liveChannelPage?.isCurrent != false') &&
        source.includes('core.metaDetails?.selected?.liveProvider == liveChannelPage?.provider') &&
        source.includes('liveProvider: liveChannelPage?.provider') &&
        source.includes('liveChannelPage?.admitsPlayback('),
        file + ' validates the chosen station on lookup, retry and playback');
}
check(bridge.includes('selected?.liveProvider == liveProvider') && bridge.includes('liveProvider: request.liveProvider') &&
      bridge.includes('args["liveProvider"]') && bridge.includes('details.selected?.liveProvider == nil'),
      'metadata refresh, retries, source recovery and auxiliary contributors respect the same provider');
const navigation = slice(grid, 'struct LiveChannelNavigation {', '\n}\n');
check(grid.includes('let registry = core.nativeRegistryBinding') && grid.includes('let owner = PlaybackMutationTarget.capture(core: core)') &&
      navigation.includes('core.nativeRegistryBinding == registry') && navigation.includes('owner.stillOwnsCurrentContext(core: core)'),
      'the native lineup, account and selected viewer must match the launch');
check(/steps\.permits\([\s\S]*?isCurrent else \{ return false \}\s+leave\(\)\s+guard isCurrent else \{ return false \}\s+selection\.wrappedValue = LiveStationRoute\(channel: station, primary: nil\)/.test(navigation),
      'station selection checks the same live authority before and after player teardown');
check(!grid.includes('.recordOpened(') && grid.includes('includingSingle: true') &&
      navigation.includes('liveBoardRows, matching:') && navigation.includes('shared.confirmPlayback('),
      'a single station can confirm only while the original listing is still present');
check(grid.includes('ForEach(shown, id: \\.key)') && grid.includes('.id(channel.presentationID)') && !grid.includes('.id(channel)') && grid.includes('model.schedules[channel]') &&
      read('app/SourcesShared/LiveGuide.swift').includes('schedules: [LiveGuideChannel: Schedule]'),
      'channel previews use opaque listing keys and retain provider-specific schedules');
check(grid.includes('@AppStorage(LiveGuideDensity.storageKey)') && grid.includes('density = .standard') &&
      grid.includes('density = .large') && grid.includes('density = .compact') &&
      grid.includes('timeline.reset(now:') && grid.includes('timeline.refresh(now:'),
      'the device setting, reset, Now and live clock are wired to the rendered guide');
check(grid.includes('LiveGuideDiscovery(channels: shown') && grid.includes('TextField("Channel or programme"') &&
      grid.includes('onExitCommand') && grid.includes('sportsOnly: sportsOnly') && grid.includes('model.schedules') &&
      grid.includes('Button { onPreview(cell.programme) }') && grid.includes('canChooseLive(on:') &&
      grid.includes('model.admitsReminder('),
      'discovery uses the filtered lineup, loaded schedules, a back path and guarded programme details');
check(!grid.includes('onPreview: { preview = cell.programme }, onWatch: { onOpen(channel) }') &&
      !grid.includes('Button { onOpen(channel) } label: {\n            VStack(alignment: .leading, spacing: 2)'),
      'a past or future programme must not open the current broadcast');
check(grid.includes('channel.isLinearStation || channel.isEventListing ? destination : nil'),
      'event detail pages preserve the same provider and profile admission as station pages');
check(grid.includes('timeline.resize(hours: narrow ? 1 :') && grid.includes('timeline.page(later: true)') &&
      grid.includes('timeline.page(later: false)') && grid.includes('if phase == .active') &&
      grid.includes('if scenePhase == .active && !Task.isCancelled') &&
      controls.includes('enabled, let digit =') && grid.includes('enabled: !finding'),
      'smaller screens use contiguous pages, guide reads pause in the background and search owns typed digits');
check(grid.includes('LiveGuideChannel.disabledSchedules(') && grid.includes('model.suppressSchedules(') &&
      grid.includes('case .unavailable, .disabled:') && grid.includes('enabled: { access.allowsSchedule(') &&
      grid.includes('live.declineSchedule(') && controls.includes('LiveReminderPolicy.allowed(') &&
      banner.includes('access.allowsReminder(reminder)'),
      'catalogue and provider schedule opt-outs retire programme UI and reminders while preserving the channel');
const guideEditor = read('app/SourcesShared/LiveGuideSettings.swift');
check(grid.includes('LiveGuideSettingsButton(') && read('app/SourcesShared/IPTVSettingsView.swift').includes('LiveGuideSettingsButton(') &&
      grid.includes('projection.schedule(') && grid.includes('projection.logo(') && grid.includes('matches.past') &&
      grid.includes('LiveGuideOverlapList(') && grid.includes('overlapRows.contains(row)') &&
      grid.includes('projection.discoverySchedules(') && grid.includes('display.events = events') &&
      guideEditor.includes('.fileImporter(') && guideEditor.includes('.onExitCommand') && guideEditor.includes('.focused(') &&
      guideEditor.includes('access.allowsAlternatives') && guideEditor.includes('RecommendationFeedback.shared.viewer') &&
      guideEditor.includes('saveGuide(') && !/URLSession|loadStreams|beginPlayback|AsyncImage/.test(guideEditor),
      'guide and playlist settings share the viewer-guarded local editor, remote back path and corrected display rows');
const management = read('app/SourcesShared/LiveChannelManagement.swift');
for (const file of ['app/SourcesTV/LiveView.swift', 'app/SourcesiOS/iOSLiveView.swift']) {
  const page = read(file);
  check(page.includes('LiveChannelManagementButton(') && page.includes('catalogue?.visible') &&
        !page.includes('LiveStationBoard(core.liveBoardRows)'),
        file + ' exposes editing for a completely hidden lineup and filters the memory rails');
}
check(management.includes('request.access.canBrowseGuide') && management.includes('current:') &&
      management.includes('live.save(') && management.includes('LiveStationCatalogue.Playlist') &&
      management.includes('.accessibilityValue(') && management.includes('.focused('),
      'playlist editing has named focus and revalidates the opening grant at Save');
check(grid.includes('catalogue?.visible') && navigation.includes('catalogue?.visible') &&
      controls.includes('catalogue.allowsReminder(reminder.channelKey)') && controls.includes('catalogue?.visible.byKey'),
      'guide, channel actions, reminder banners and player steps honour the same visible board');
check(grid.includes('.onValueChange(of: catalogue) { _ in refreshNumbers()') &&
      /private func refreshNumbers\(\) \{\s+numberEntry.cancel\(\)/.test(grid) &&
      grid.includes('open: openNumber') && grid.includes('let generation = numberedCatalogue') &&
      grid.includes('LiveStationAccess().catalogue?.id == generation'),
      'changing a hidden number cancels typed digits and retires delayed shortcuts');
const programmePlayer = read('app/SourcesShared/LiveProgrammePlayback.swift');
check(programmePlayer.includes('!meta.scheduleDisabled') &&
      programmePlayer.includes('allowsSchedule(navigation.steps.current)'),
      'a disabled guide cannot grant restart from either source metadata or an old mount');
const preview = slice(grid, 'private func programmeDetails(', '\n    }');
check(preview.includes('LiveGuidePolicy.nowAndNext') && !preview.includes('onOpen(') && !preview.includes('.request('),
      'the preview uses the loaded station schedule without opening the stream');
check(controls.split('if access.accepts(channel) { onPreview() }').length === 3 && controls.includes('Text("Programme details")'),
      'programme details are reachable by menu and accessibility action');

check(controls.split('if access.accepts(channel) { live.toggleFavourite(').length === 3 &&
      controls.split('if access.accepts(channel) { toggleReminder(').length === 3,
      'old channel menus cannot edit the current profile or an ambiguous legacy entry');
check(!tv.includes('.onAppear { LiveTVPreferences.shared.recordOpened(') &&
      tv.includes('Button(action: onOpen)') && tv.includes('access.accepts(item.channel)'),
      'returning to a TV channel cannot file an old visit');

const providerView = read('app/SourcesShared/LiveOnDemandPlayback.swift');
const providerLookup = read('app/SourcesShared/FocusedSourceLookup.swift');
check(!providerView.includes('.loadMeta(') && !providerView.includes('DetailView(') &&
      providerView.includes('current.streams.contains(stream)') && providerView.includes('sourceGroupID: current.base') &&
      providerView.includes('sourceInstallation: installation') && providerView.includes('wasExplicitPick: true') &&
      providerView.includes('core.onDemandMovieUnclaimed') && !providerView.includes('loadEpisode:'),
      'exact on-demand playback is a fresh explicit source choice without unscoped episode backfill');
check(bridge.includes('intent.host.action["args"]?["args"]?["onDemandProvider"] == nil') &&
      providerLookup.includes('args["onDemandProvider"] == nil') &&
      bridge.includes('guard details.selected?.onDemandProvider == nil else { return [] }'),
      'an on-demand selection is isolated from generic lookup and source switching');
check(phonePlayer.includes('guard privatePlayback == nil, curMeta != nil else { return false }') &&
      tvPlayer.includes('EpisodePlaybackIdentity.engineWritesAllowed(boundVideoID: enginePlayerVideoId, displayedVideoID: curMeta?.videoId)') &&
      !tvPlayer.includes('enginePlayerVideoId == curMeta?.videoId') && !tvPlayer.includes('enginePlayerVideoId == playingVideoID'),
      'a no-history launch cannot deliver progress to an idle prior engine selection');

const catalogue = JSON.parse(read('app/Resources/Localizable.xcstrings')).strings;
function localised(source, label) {
  const values = Array.from(source.matchAll(/String\(localized: "([^"\n]+)"\)/g),
    match => match[1].replace(/\\\([^)]*\)/g, '%@'));
  check(values.includes(label), 'translate the full label for ' + label);
  check(catalogue[label]?.localizations?.en?.stringUnit?.value === label, 'English source for ' + label);
}
for (const direction of ['Previous', 'Next']) {
  localised(phonePlayer, direction + ' channel, %@, choose source');
  localised(tvPlayer, direction + ' channel');
}
localised(tvPlayer, 'Live TV · Choose source');
for (const source of [phonePlayer, tvPlayer]) {
  localised(source, 'The channel list has changed. Open Live TV to choose a channel.');
}
localised(preview, 'Now %@');
localised(preview, 'Next at %@  %@');

if (failures.length) {
  for (const failure of failures) console.error('FAIL ' + failure);
  process.exit(1);
}
console.log('Live TV screen wiring: checked');
NODE
