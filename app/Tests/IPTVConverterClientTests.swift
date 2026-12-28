import Foundation

// Only this test binary links the converter to an inert signer and synthetic URL protocol.
enum VortXEdgeAuth {
    static func sign(_ request: inout URLRequest) {
        precondition(request.httpMethod == "POST" && request.url?.host == "iptv.vortx.tv")
        var parts = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
        parts.host = "converter.invalid"
        request.url = parts.url!
    }
}

private final class ConverterResponse: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        precondition(url.host == "converter.invalid" && url.lastPathComponent == "revoke")
        let id = url.deletingLastPathComponent().lastPathComponent
        let returned = id == "different" ? url.deletingLastPathComponent() : url
        let reply = HTTPURLResponse(url: returned, statusCode: Int(id) ?? 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: reply, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@main enum IPTVConverterClientTests {
    static func main() async {
        let marker = "SyntheticFeed_42"
        let link = "https://iptv.vortx.tv/c/" + marker + "/manifest.json"
        let registration = IPTVConverterClient.Registration(slug: marker, manifestURL: link)
        precondition(registration.slug == marker && registration.manifestURL == link)
        precondition(!String(reflecting: registration).contains(marker))
        for failure in [IPTVConverterClient.ClientError.server(link), .network(link)] {
            precondition(!failure.localizedDescription.contains(marker))
            precondition(!String(reflecting: failure).contains(marker))
        }
        precondition(URLProtocol.registerClass(ConverterResponse.self))
        defer { URLProtocol.unregisterClass(ConverterResponse.self) }
        for id in ["200", "204", "202", "206", "302", "404", "503", "different"] {
            let revoked = await IPTVConverterClient.revoke(slug: id)
            guard revoked == (id == "200" || id == "204") else {
                print("Unexpected revoke confirmation for \(id)")
                exit(1)
            }
        }
        print("Only a completed converter removal at the requested URL is confirmed")
    }
}
