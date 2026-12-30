import Foundation
import AppKit

enum VortXEdgeAuth { static func sign(_ request: inout URLRequest) {} }
enum VXProbe { static func log(_ channel: String, _ message: String) {} }

/// Replace only transport. ImageIO, the decode budget and both cache lookups are production code.
final class URLSession: Sendable {
    init(configuration: URLSessionConfiguration) {}
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2560, pixelsHigh: 1440,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)!
        return (bitmap.representation(using: .png, properties: [:])!,
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

@main enum BrowseRenderingTests {
    @MainActor static func main() async {
        let normal = BrowseRendering(lightweight: false)
        let light = BrowseRendering(lightweight: true)
        for choice in ["auto", "invalid", "always", "off"] {
            for battery in [false, true] {
                for contrast in [false, true] {
                    let allowed = !contrast && choice != "off" && (!battery || choice == "always")
                    precondition(normal.decorates(choice: choice, savingPower: battery, accessible: contrast) == allowed)
                    precondition(!light.decorates(choice: choice, savingPower: battery, accessible: contrast))
                }
            }
        }
        precondition(normal.heroPixels(3840) == 3840 && light.heroPixels(3840) == 1280)
        precondition(normal.heroPixels(1920, display: 1080) == 1080)
        precondition(light.heroPixels(2048, display: 768) == 768)
        precondition(Set((1290...1950).map { light.heroPixels($0) }) == [1280])
        precondition(normal.posterPixels == 900 && normal.landscapePixels == 1280)
        precondition(light.posterPixels == 480 && light.landscapePixels == 720)
        let url = URL(string: "https://fixture.invalid/banner.png")!
        for size in [normal.heroPixels(1920), light.heroPixels(1920), light.landscapePixels, light.posterPixels] {
            let image = await PosterImageLoader.load(url.absoluteString, maxPixel: CGFloat(size))
            let decoded = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            precondition(decoded?.width == size)
            precondition(PosterImageLoader.cached(url, maxPixel: CGFloat(size)) === image)
            print("ImageIO width", size, "decoded height", decoded!.height)
        }

        // In a rapid pass each transient cell starts and is then recycled before the dwell ends.
        for mode in [normal, light] {
            var started = 0
            for index in 0..<16 {
                var entered = false
                let cell = Task { @MainActor in
                    entered = true
                    if await mode.readyForArtwork() { started += 1 }
                }
                while !entered { await Task.yield() }
                if index < 15 { cell.cancel() }
                await cell.value
            }
            precondition(started == (mode.lightweight ? 1 : 16))
            print("Lightweight", mode.lightweight, "artwork starts", started, "of 16")
        }

        let viewport = CGRect(x: 0, y: 0, width: 375, height: 680)
        let band = CGRect(x: 0, y: 0, width: 375, height: 240)
        precondition(TrailerVisibility.includes(band.offsetBy(dx: 0, dy: 679), in: viewport))
        precondition(!TrailerVisibility.includes(band.offsetBy(dx: 0, dy: 680), in: viewport))
        precondition(!TrailerVisibility.includes(band.offsetBy(dx: 375, dy: 0), in: viewport))
        precondition(!TrailerVisibility.includes(band.offsetBy(dx: 0, dy: -240), in: nil))
        precondition(!TrailerVisibility.includes(.zero, in: nil))
        print("Preview eligibility rejects empty and fully offscreen geometry")

        let auto = TrailerTiming("auto")
        precondition(auto.beforeRequest(homeTV: true) == .seconds(3))
        precondition(auto.beforeRequest(homeTV: false) == .zero)
        precondition(auto.revealDelay(tv: false) == 0.4 && auto.revealDelay(tv: true) == 2.5)
        for value in ["-1", "0", "2", "NaN", "99", ""] { precondition(TrailerTiming(value) == auto) }
        for seconds in [1, 3, 5, 10] {
            let timing = TrailerTiming(String(seconds))
            precondition(timing.beforeRequest(homeTV: true) == .seconds(seconds))
            precondition(timing.beforeRequest(homeTV: false) == .seconds(seconds))
            precondition(timing.revealDelay(tv: true) == 0)
        }
        let focus = TrailerFocus()
        var trace = [String]()
        focus.onChange = { seat in
            switch seat {
            case .resting: trace.append("-")
            case .withheld: trace.append("x")
            case .poster(let title): trace.append(title.id)
            }
        }
        let first = focus.enter(.init(id: "a", type: "movie"))
        let second = focus.enter(.init(id: "b", type: "movie"))
        focus.leave(first)
        precondition(focus.current?.id == "b")
        focus.leave(second)
        precondition(focus.current == nil)
        let last = focus.enter(.init(id: "b", type: "series"))
        focus.hold()
        focus.leave(last)
        precondition(focus.current?.type == "series")
        focus.release()
        precondition(focus.current == nil && trace == ["a", "b", "-", "b", "-"])
        // A card or row that must not preview holds the seat without naming a title.
        let hidden = focus.enter(nil)
        precondition(focus.seat == .withheld && focus.current == nil)
        focus.withhold(true)
        focus.leave(hidden)
        precondition(focus.seat == .withheld, "the row still holds the remote")
        let inside = focus.enter(.init(id: "c", type: "movie"))
        focus.withhold(false)
        precondition(focus.current?.id == "c", "a poster outranks its row")
        focus.leave(inside)
        precondition(focus.seat == .resting && trace.suffix(3) == ["x", "c", "-"])
        // The seat only changes hands when the expanded preview closes.
        focus.hold()
        focus.withhold(true)
        precondition(focus.seat == .resting)
        focus.release()
        precondition(focus.seat == .withheld)
        print("Timing, movement, private-row retirement and expansion focus checks passed")

        let screen = CGSize(width: 320, height: 320)
        let source = CGSize(width: 1920, height: 1080)
        func crop(_ mode: String, _ anchor: String, size: CGSize = source) -> CGRect {
            TrailerFraming(mode: mode, focal: anchor).frame(video: size, viewport: screen)
        }
        precondition(crop("fit", "left") == CGRect(x: 0, y: 70, width: 320, height: 180))
        precondition(crop("fill", "left").minX == 0 && crop("fill", "right").maxX == 320)
        precondition(crop("zoom", "top").minY == 0 && crop("zoom", "bottom").maxY == 320)
        precondition(crop("zoom", "center").height > crop("fill", "center").height)
        precondition(crop("invalid", "invalid") == crop("fill", "center"))
        precondition(crop("fit", "left", size: .zero) == CGRect(origin: .zero, size: screen))
        let portrait = CGSize(width: 720, height: 1280)
        precondition(crop("fill", "top", size: portrait).minY == 0)
        precondition(crop("fill", "bottom", size: portrait).maxY == 320)
        print("Fit, fill, zoom, focal crop and invalid metadata checks passed")
    }
}
