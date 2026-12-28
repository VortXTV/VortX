import Foundation

// Executable contract for when a parked VortX link's title page shows on iPhone, iPad and Mac, and how the one sheet
// it shows in hands over from link to link. Plain values: no view, saved data or network. Run by
// scripts/test-vortx-link.sh with the real VortXLinkAdmission.swift and the Apple TV link rule in TopShelfPlan.swift.

@MainActor private var checks = 0
@MainActor private var failures = 0

@MainActor private func check(_ name: String, _ condition: @autoclosure () -> Bool) {
    checks += 1
    if !condition() {
        failures += 1
        print("FAIL  \(name)")
    }
}

@MainActor private func group(_ name: String, _ body: () -> Void) {
    let before = failures
    body()
    print(failures == before ? "PASS  \(name)" : "FAIL  \(name) (\(failures - before) failed checks)")
}

private typealias Outcome = VortXLinkAdmission.Outcome

/// Counts the looks at a Kids profile's Continue Watching.
@MainActor private final class Looks {
    var count = 0
}

/// One look at a parked link. The defaults describe a settled ordinary profile with nothing else on screen, so each
/// check names only what it changes.
@MainActor private func admit(pickerOwed: Bool = false, needsPicker: Bool = false, playerActive: Bool = false,
                              queueBusy: Bool = false, kids: Bool = false, loaded: Bool = true,
                              inContinueWatching: Bool = false, looks: Looks = Looks()) -> Outcome {
    VortXLinkAdmission.decide(pickerOwed: pickerOwed, needsPicker: needsPicker, playerActive: playerActive,
                              queueBusy: queueBusy, isKids: kids) { () -> (loaded: Bool, contains: Bool) in
        looks.count += 1
        return (loaded: loaded, contains: inContinueWatching)
    }
}

private let flags = [true, false]

/// A page in the sheet: the tests need only its identity.
private struct Page: Identifiable, Equatable {
    let id: Int
}

@MainActor private func runAdmission() {
    group("a settled ordinary profile opens the title page at once") {
        check("nothing in the way: the page shows", admit() == .present)
        check("an ordinary profile never waits for or reads a Continue Watching",
              flags.allSatisfy { loaded in flags.allSatisfy { admit(loaded: loaded, inContinueWatching: $0) == .present } })
        let looks = Looks()
        _ = admit(looks: looks)
        check("an ordinary profile never looks at Continue Watching", looks.count == 0)
    }

    group("the picker, a PIN and the playback queue's own page come first") {
        check("a picker still owed keeps the link parked and its page closed", admit(pickerOwed: true) == .wait)
        check("a profile store still waiting for a profile does the same", admit(needsPicker: true) == .wait)
        check("the playback queue's own page or editor keeps the one sheet", admit(queueBusy: true) == .wait)
        check("a Kids profile waits for them as well, whatever its Continue Watching says",
              flags.allSatisfy { loaded in flags.allSatisfy { contains in
                  admit(pickerOwed: true, kids: true, loaded: loaded, inContinueWatching: contains) == .wait
                      && admit(needsPicker: true, kids: true, loaded: loaded, inContinueWatching: contains) == .wait
              } })
        let looks = Looks()
        _ = admit(pickerOwed: true, kids: true, looks: looks)
        _ = admit(needsPicker: true, kids: true, looks: looks)
        _ = admit(queueBusy: true, kids: true, looks: looks)
        check("the Kids check runs only once the profile is settled", looks.count == 0)
    }

    group("a playing title keeps the screen") {
        check("while a title plays nothing changes", admit(playerActive: true) == .unchanged)
        check("even with the picker owed, the queue busy or a Kids profile",
              flags.allSatisfy { owed in flags.allSatisfy { busy in flags.allSatisfy { kids in
                  admit(pickerOwed: owed, needsPicker: owed, playerActive: true, queueBusy: busy, kids: kids,
                        loaded: false) == .unchanged
              } } })
        let looks = Looks()
        _ = admit(playerActive: true, kids: true, looks: looks)
        check("a playing title is never interrupted to look at Continue Watching", looks.count == 0)
    }

    group("a Kids profile opens only titles in its own Continue Watching") {
        check("while its Continue Watching loads, the link waits", admit(kids: true, loaded: false) == .hold)
        check("a loaded list without the title drops the link", admit(kids: true, loaded: true) == .drop)
        check("a title in its own Continue Watching opens",
              admit(kids: true, loaded: true, inContinueWatching: true) == .present)
        let looks = Looks()
        _ = admit(kids: true, looks: looks)
        check("a settled Kids profile looks at its Continue Watching exactly once", looks.count == 1)
    }

    group("the same Kids rule as Apple TV") {
        check("every Kids case matches the Apple TV decision for an open link",
              flags.allSatisfy { kids in flags.allSatisfy { loaded in flags.allSatisfy { contains in
                  let expected: Outcome
                  switch TopShelfPlan.linkDecision(requested: .open, isKids: kids, selectionLoaded: loaded,
                                                   isInContinueWatching: contains, isPublishedRecommendation: false,
                                                   trailersEnabled: false) {
                  case .present: expected = .present
                  case .hold: expected = .hold
                  case .drop: expected = .drop
                  }
                  return admit(kids: kids, loaded: loaded, inContinueWatching: contains) == expected
              } } })
    }
}

@MainActor private func runSheet() {
    let a = Page(id: 1), b = Page(id: 2)

    group("one page at a time, asked for once") {
        var sheet = VortXLinkSheet<Page>()
        check("the first page is asked for", sheet.show(a) == a && sheet.presented == a)
        check("asking again for the same page changes nothing", sheet.show(a) == nil && sheet.presented == a)
        var empty = VortXLinkSheet<Page>()
        check("no page asks for nothing", empty.show(nil) == nil && empty.presented == nil)
    }

    group("a page on screen closes before the next one shows") {
        var sheet = VortXLinkSheet<Page>()
        _ = sheet.show(a)
        sheet.didAppear(a.id)
        check("a newer link closes the page on screen first", sheet.show(b) == nil && sheet.presented == nil)
        check("and waits while it closes", sheet.show(b) == nil && sheet.presented == nil)
        check("the reported dismissal asks the host to look again", sheet.didDismiss())
        check("then the newer page shows", sheet.show(b) == b && sheet.presented == b)
        check("a dismissal nobody waits for asks for nothing", !sheet.didDismiss())
    }

    group("a page that never appeared is never waited on") {
        // SwiftUI refuses a sheet while another one holds the screen and then reports no dismissal for it.
        var sheet = VortXLinkSheet<Page>()
        _ = sheet.show(a)
        check("a newer link replaces a page that never appeared straight away", sheet.show(b) == b && sheet.presented == b)
        check("so nothing is left closing", !sheet.didDismiss())
        sheet.didAppear(b.id)
        _ = sheet.show(nil)
        check("a later link is not stuck behind the refused one", sheet.didDismiss() && sheet.show(a) == a)
    }

    group("a refused page is offered again") {
        var sheet = VortXLinkSheet<Page>()
        _ = sheet.show(a)
        check("a page not on screen a moment later is let go", sheet.letGoIfNotShown(a.id) && sheet.presented == nil)
        check("and asked for again", sheet.show(a) == a)
        sheet.didAppear(a.id)
        check("a page on screen is kept", !sheet.letGoIfNotShown(a.id) && sheet.presented == a)
        var swapped = VortXLinkSheet<Page>()
        _ = swapped.show(a)
        _ = swapped.show(b)
        check("the check of a page already replaced leaves the newer one alone",
              !swapped.letGoIfNotShown(a.id) && swapped.presented == b)
        var stale = VortXLinkSheet<Page>()
        _ = stale.show(a)
        stale.didAppear(b.id)
        check("an appearance of another page does not count", stale.letGoIfNotShown(a.id))
    }

    group("the viewer closes the page") {
        var sheet = VortXLinkSheet<Page>()
        _ = sheet.show(a)
        sheet.didAppear(a.id)
        check("the viewer's close forgets that page's link", sheet.viewerClosed(a.id) == a && sheet.presented == nil)
        check("the next page waits for the close", sheet.show(b) == nil)
        check("and shows after it", sheet.didDismiss() && sheet.show(b) == b)
        check("a close for a page no longer shown forgets nothing", sheet.viewerClosed(a.id) == nil && sheet.presented == b)
        var refused = VortXLinkSheet<Page>()
        _ = refused.show(a)
        check("a close of a page that never appeared forgets nothing and waits on nothing",
              refused.viewerClosed(a.id) == nil && refused.presented == nil && !refused.didDismiss()
                  && refused.show(a) == a)
    }

    group("the shell taking the screen back") {
        var shown = VortXLinkSheet<Page>()
        _ = shown.show(a)
        shown.didAppear(a.id)
        check("the picker closes a page on screen and waits for it", shown.show(nil) == nil && shown.presented == nil
              && shown.didDismiss())
        var refused = VortXLinkSheet<Page>()
        _ = refused.show(a)
        check("a page that never appeared is simply let go", refused.show(nil) == nil && refused.presented == nil
              && !refused.didDismiss())
    }
}

@MainActor private func runPlayLinkPreview() {
    group("Play a link previews") {
        let secret = "private_marker"
        let magnet = "magnet:?xt=urn:btih:" + String(repeating: "a", count: 40) + "&dn=" + secret
        var magnetReads = 0
        func preview(_ raw: String, disabled: Bool = false) -> String? {
            LinkResolver.playLinkPreview(raw, torrentsDisabled: disabled) { text in
                magnetReads += 1
                return text == magnet
            }
        }
        check("blank input has no preview", preview(" \n ") == nil)
        check("partial input does not invent a host", preview("partial") == nil)
        check("a bare domain takes the HTTPS path", preview("media.invalid/movie.mp4") == "Direct link · HTTPS")
        check("HTTP is distinct", preview("http://media.invalid/movie") == "Direct link · HTTP")
        check("the query is not the file type", preview("https://media.invalid/\(secret)?file=movie.torrent") == "Direct link · HTTPS")
        check("HLS without echoing the path", preview("media.invalid/\(secret).M3U8?token=x") == "Direct link · HLS")
        check("a torrent URL is not a magnet", preview("https://media.invalid/file.TORRENT?token=x") ==
              "Torrent file · Opens as a direct link · Cache unknown")
        check("Twitch service", preview("twitch.tv/private_marker") == "Live channel · Twitch")
        check("YouTube service", preview("youtu.be/AbCdEfGhI_1") == "Video · YouTube")
        check("unsupported service links keep their refusal", preview("clips.twitch.tv/\(secret)") ==
              "Twitch clips aren't supported yet, only live channels.")
        for (host, service) in [("REAL-DEBRID.com", "Real-Debrid"), ("alldebrid.com", "AllDebrid"),
                                ("cdn.premiumize.me", "Premiumize"), ("dl.torbox.app", "TorBox")] {
            check("only a fixed service label is shown", preview("https://\(host)/\(secret)?ticket=\(secret)#\(secret)") ==
                  "Direct link · \(service) · Cache unknown")
        }
        for host in ["eviltorbox.app", "torbox.app.example.org", "torbox.app@media.invalid"] {
            check("misleading hosts are direct links", preview("https://\(host)/video") == "Direct link · HTTPS")
        }
        check("disabled transport wins before parsing", preview(magnet, disabled: true) == "Magnet link · Torrents are turned off" && magnetReads == 0)
        check("magnet preview has no hash or name", preview(" \(magnet)\n") == "Magnet link · Torrent server · Cache unknown")
        check("edits reclassify the same link", preview("magnet:?xt=no") == "Magnet link · Missing or invalid info hash" && magnetReads == 2)

        for (path, parse) in [("app/SourcesTV/OpenLinkView.swift", "LinkOpener.parseMagnet"),
                              ("app/SourcesiOS/iOSRootView.swift", "OpenLinkMagnet.parse")] {
            let source = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
            let form = source.components(separatedBy: "private var inputForm: some View {").last?
                .components(separatedBy: "Button(working ? \"Working…\" : \"Play\") { play() }").first ?? ""
            check("both forms preview the field using the live policy and their own parser",
                  form.contains("LinkResolver.playLinkPreview(") && form.contains("input, torrentsDisabled: PlaybackSettings.torrentsDisabled") &&
                  form.contains("validMagnet: { \(parse)($0) != nil }") && form.contains("Text(preview)"))
            check("a preview does not submit, read the clipboard, or invoke a resolver",
                  !["play()", "resolveTask", "Pasteboard", "warmUp(", "resolveTwitch(", "beginMagnet("].contains(where: { form.contains($0) }))
            check("Play checks policy again and shares the direct URL rule",
                  source.contains("guard !PlaybackSettings.torrentsDisabled else") &&
                  source.contains("guard let url = LinkResolver.directURL(text)") && source.contains("switch LinkResolver.detect(text)"))
        }
    }
}

@main
private enum VortXLinkAdmissionTests {
    @MainActor static func main() {
        runAdmission()
        runSheet()
        runPlayLinkPreview()
        print("\n\(checks - failures)/\(checks) checks passed")
        if failures > 0 {
            print("FAILED: \(failures)")
            exit(1)
        }
        print("OK")
    }
}
