import TVServices
import os

/// The `VortXTopShelf` extension's principal class: draws what VortX published for the tvOS Home screen's
/// Top Shelf when VortX is the focused app. That is the viewer's Continue Watching titles followed by
/// recommended ones, as a spotlight of one large title at a time or as rows of posters.
///
/// This runs in its OWN process, on the system's schedule, usually while VortX itself is not running.
/// It therefore does exactly one thing: read the JSON snapshot the app left in the shared App Group
/// container (`TopShelfSnapshot`), ask `TopShelfSnapshot.presentation(for:)` what to show, and hand the
/// system that. Whether it is nothing, rows or a spotlight is decided there and never here: the app
/// composes a publication with the same function, so the two processes cannot disagree. It boots no engine,
/// opens no socket, and reads no `UserDefaults.standard` (all of which belong to the app's container,
/// not ours). The system falls back to the static Top Shelf image if we are slow or return nothing.
/// Snapshot I/O and JSON decoding are synchronous; this path can still block and must finish promptly.
///
/// This target compiles exactly two files: this one and `SourcesShared/TopShelfSnapshot.swift`.
final class ContentProvider: TVTopShelfContentProvider {
    private static let log = Logger(subsystem: "com.stremiox.app", category: "topshelf-provider")

    /// What one load hands to the system, as the only words the log line can print for it.
    private enum Shown: String { case nothing = "none", rows, spotlight }

    /// The answer to one load: the content for the system, and the closed word and bounded counts that
    /// describe it in the log. The counts are the titles actually handed over, at most eight of each part.
    private struct Rendered {
        let content: (any TVTopShelfContent)?
        let shown: Shown
        let continueWatching: Int
        let recommended: Int

        func diagnostic(status: TopShelfSnapshot.ReadStatus) -> TopShelfSnapshot.ProviderOutput {
            switch shown {
            case .rows: return .rows
            case .spotlight: return .spotlight
            case .nothing: return status == .empty ? .empty : .unavailable
            }
        }
    }

    /// Implement the SDK's original completion-handler entry point.
    ///
    /// The content protocol is not Sendable, so do not return it across an async isolation boundary.
    /// Build the content and invoke the supplied callback in this call, without a task or queue hop.
    /// The SDK permits the callback on any queue and requires it promptly; we neither store nor
    /// capture it. The completion-handler form does not make the snapshot read or decoding nonblocking.
    /// The callback is the last statement and nothing leaves this function before it, so every path
    /// invokes it exactly once.
    override func loadTopShelfContent(completionHandler: @escaping ((any TVTopShelfContent)?) -> Void) {
        let result = TopShelfSnapshot.readResult()
        let rendered = render(TopShelfSnapshot.presentation(for: result))
        let output = rendered.content == nil ? "static" : "dynamic"
        // One bounded line per invocation; only closed enums and already-bounded counts. `layout` is what
        // was handed to the system, which is rows when the file asked for a spotlight its wide images can
        // no longer fill; `rows` and `rec` count the Continue Watching and the recommended titles in it.
        // Unified-log evidence is separate from the host app's exported diagnostic file.
        // The group fields are the same closed values the app logs, so one export from each side shows whether
        // the two processes made the same choice. No title, identifier, path or team is ever written.
        Self.log.info("read=\(result.status.rawValue, privacy: .public) layout=\(rendered.shown.rawValue, privacy: .public) rows=\(rendered.continueWatching, privacy: .public) rec=\(rendered.recommended, privacy: .public) output=\(output, privacy: .public) group=\(TopShelfSnapshot.appGroupSource.rawValue, privacy: .public) source=\(TopShelfSnapshot.appGroupResolutionSource, privacy: .public) decision=\(TopShelfSnapshot.appGroupResolutionDecision, privacy: .public) candidates=\(TopShelfSnapshot.appGroupCandidateCount, privacy: .public)")
        TopShelfSnapshot.noteProviderOutput(rendered.diagnostic(status: result.status), publicationID: result.publicationID)
        completionHandler(rendered.content)
    }

    /// The system content for one presentation. This maps and decides nothing: which titles are shown, in
    /// what order and in which layout all arrive in the argument.
    private func render(_ presentation: TopShelfSnapshot.Presentation) -> Rendered {
        switch presentation {
        case .none:
            // No snapshot, no App Group container (an unsigned / sideloaded build whose profile carries no
            // group), both parts switched off or nothing to show: deliver nil, which is the system's
            // documented cue to show the app's static Top Shelf image. This is the degrade path, and it
            // must never be a crash or an empty row.
            return Rendered(content: nil, shown: .nothing, continueWatching: 0, recommended: 0)
        case let .rows(continueWatching, recommended, labels):
            // The system draws the sections as one sideways row and names the one in view above it. A part
            // with no titles gets no section, so a heading is never drawn over nothing. The headings were
            // localized by the app; the extension has no string catalog of its own.
            var sections: [TVTopShelfItemCollection<TVTopShelfSectionedItem>] = []
            if !continueWatching.isEmpty {
                sections.append(section(continueWatching.map(sectionedItem), title: labels.continueWatching))
            }
            if !recommended.isEmpty {
                // A recommended title has nowhere to resume from, so its poster carries no stripe whatever
                // progress the file gave it.
                let posters = recommended.map { sectionedItem($0.replacingProgress(0)) }
                sections.append(section(posters, title: labels.recommended))
            }
            return Rendered(content: TVTopShelfSectionedContent(sections: sections), shown: .rows,
                            continueWatching: continueWatching.count, recommended: recommended.count)
        case let .spotlight(entries):
            // The details style is the one that shows the summary and genre beside the two buttons.
            let carousel = TVTopShelfCarouselContent(style: .details, items: entries.map(carouselItem))
            return Rendered(content: carousel, shown: .spotlight,
                            continueWatching: entries.filter { $0.kind == .continueWatching }.count,
                            recommended: entries.filter { $0.kind == .recommended }.count)
        }
    }

    /// One titled section of posters.
    private func section(_ items: [TVTopShelfSectionedItem], title: String)
        -> TVTopShelfItemCollection<TVTopShelfSectionedItem> {
        let collection = TVTopShelfItemCollection(items: items)
        // Names the section on the Home screen, above the posters.
        collection.title = title
        return collection
    }

    /// One row of either part as a Top Shelf poster.
    private func sectionedItem(_ item: TopShelfSnapshot.Item) -> TVTopShelfSectionedItem {
        // Home's identity is (type, provider id), not provider id alone. In particular a movie
        // and series from different catalogs may share an id without sharing a shelf identifier.
        let shelf = TVTopShelfSectionedItem(identifier: item.shelfIdentifier)
        shelf.title = item.title
        shelf.imageShape = .poster   // 2:3, matching the portrait art the snapshot carries
        shelf.playbackProgress = item.progress   // draws the resume stripe the rail shows in-app

        if let poster = item.poster, let url = URL(string: poster) {
            // The system picks the variant per screen scale. We publish ONE art URL: the source is a
            // single fixed-size poster, so pointing both traits at it is honest, and claiming a
            // distinct 2x asset we do not have would gain nothing.
            shelf.setImageURL(url, for: .screenScale1x)
            shelf.setImageURL(url, for: .screenScale2x)
        }

        // Both actions open the title's detail page, where the primary button already reads
        // "Resume <time>" and runs the app's real resume (exact stored source, fresh debrid link,
        // episode-moved handling). Routing the play button straight into playback would mean a SECOND
        // copy of that resume logic living out here, drifting from the one on the rail; sending both
        // to the one screen that already owns it keeps a single implementation. See the note in
        // StremioTVApp's link handler.
        let open = TopShelfSnapshot.openURL(type: item.type, id: item.id).map(TVTopShelfAction.init)
        shelf.displayAction = open   // item selected
        shelf.playAction = open      // play/pause pressed while focused
        return shelf
    }

    /// One slot of the spotlight: a title over its wide image, with why it is shown, what it is about and
    /// two buttons.
    ///
    /// Only still art and text are set. Nothing here plays on the Home screen or states a fact the shelf
    /// cannot vouch for, so every property of the item that this function does not name keeps the value
    /// the system gave it.
    private func carouselItem(_ entry: TopShelfSnapshot.SpotlightEntry) -> TVTopShelfCarouselItem {
        let item = entry.item
        let shelf = TVTopShelfCarouselItem(identifier: item.shelfIdentifier)
        shelf.title = item.title
        // The app wrote these already localized and the reader bounded their length. One the file lacks
        // stays nil.
        shelf.contextTitle = item.context
        shelf.summary = item.summary
        shelf.genre = item.genre

        // In this layout the image is the whole shelf. It is a file the app stored and the reader checked
        // on disk before the slot was offered, so the system fetches nothing remote for a spotlight. One
        // stored image serves both screen scales.
        if let wide = item.wide, let url = URL(string: wide) {
            shelf.setImageURL(url, for: .screenScale1x)
            shelf.setImageURL(url, for: .screenScale2x)
        }

        // The second button of every slot opens the title's page. The first button follows the part the
        // slot came from: a title in progress opens that same page, whose main button resumes it, and a
        // recommended title asks the app for its trailer. Each link only names the title. What the app
        // presents for it is the app's decision, taken when the link arrives.
        let open = TopShelfSnapshot.openURL(type: item.type, id: item.id).map(TVTopShelfAction.init)
        shelf.displayAction = open
        switch entry.kind {
        case .continueWatching:
            shelf.playAction = open
        case .recommended:
            shelf.playAction = TopShelfSnapshot.trailerURL(type: item.type, id: item.id).map(TVTopShelfAction.init)
        }
        return shelf
    }
}
