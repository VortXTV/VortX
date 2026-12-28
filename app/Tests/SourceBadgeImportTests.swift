import Foundation

private final class BadgeResponse: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        precondition(url.host == "badges.invalid" && request.httpMethod == "GET")
        precondition(request.value(forHTTPHeaderField: "Cookie") == nil && request.value(forHTTPHeaderField: "Authorization") == nil)
        let status = url.path == "/redirect" ? 302 : 200
        let size = url.path == "/large" ? 65_537 : 65_536
        var headers = ["Content-Type": url.path == "/html" ? "text/html" : "application/json"]
        if status == 302 { headers["Location"] = "https://other.invalid/" }
        if url.path == "/declared" { headers["Content-Length"] = "65537" }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(repeating: 32, count: size))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main
enum SourceBadgeImportTests {
    static func main() async throws {
        func fixture(_ text: String) async throws -> Data {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [BadgeResponse.self]
            return try await SourceBadgeImport.load(text, configuration: configuration, addressCheck: { _ in true })
        }
        let bytes = try await fixture("https://badges.invalid/good")
        precondition(bytes.count == 65_536)
        for text in ["http://badges.invalid/", "https://name@badges.invalid/", "https://badges.invalid/#fragment",
                     "https://badges.invalid/?credential=1", "https://badges.invalid/large", "https://badges.invalid/declared",
                     "https://badges.invalid/redirect", "https://badges.invalid/html"] {
            let value = try? await fixture(text)
            precondition(value == nil, "invalid address or response admitted")
        }
        for text in ["https://127.0.0.1/test", "https://[::1]/test", "https://192.168.0.5/test"] {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [BadgeResponse.self]
            let value = try? await SourceBadgeImport.load(text, configuration: configuration)
            precondition(value == nil, "private literal passed URL checks")
        }
        let directory = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        let file = directory.appendingPathComponent("pack-\(UUID().uuidString).json")
        let link = file.appendingPathExtension("link")
        defer {
            try? FileManager.default.removeItem(at: link)
            try? FileManager.default.removeItem(at: file)
        }
        try bytes.write(to: file)
        let read = try SourceBadgeImport.readFile(file)
        precondition(read == bytes)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        precondition((try? SourceBadgeImport.readFile(link)) == nil)
        try (bytes + Data([0])).write(to: file)
        precondition((try? SourceBadgeImport.readFile(file)) == nil)
        precondition((try? SourceBadgeImport.readFile(directory)) == nil)
        let task = Task {
            try await SourceBadgeImport.load("https://badges.invalid/good", addressCheck: { _ in
                try? await Task.sleep(for: .seconds(1))
                return true
            })
        }
        task.cancel()
        do { _ = try await task.value; preconditionFailure("cancelled read completed") }
        catch is CancellationError {}
        print("PASS badge link validation, cookie-free offline transport, response limits, redirects and cancellation")
    }
}
