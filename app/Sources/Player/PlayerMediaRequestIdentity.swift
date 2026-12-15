import Foundation

/// The HTTP identity libmpv's FFmpeg presents for one media URL, and the bounded warm request that copies it.
///
/// Every next-episode warm, re-warm and near-credits refresh builds its request here. A resolver that answers
/// by user agent (some return 500 or 504 to anything that is not a browser) then hands the warm the same
/// redirect target FFmpeg would get, so a final URL captured from the warm is one the player can open.
/// `MPVMetalViewController.loadFile` performs the same split; a contract test pins the two together.
enum PlayerMediaRequestIdentity {
    /// libmpv's user agent when a stream names none. Byte-identical with `MPVMetalViewController`'s
    /// `defaultUserAgent` and Android's `MpvConfig.USER_AGENT`.
    static let defaultUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 "
        + "(KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    struct Identity: Equatable, Sendable {
        struct Field: Equatable, Sendable {
            let name: String
            let value: String
        }

        /// mpv's `user-agent` option.
        let userAgent: String
        /// mpv's `referrer` option. Empty sends no Referer.
        let referrer: String
        /// mpv's `http-header-fields`, in the order the controller writes them.
        let fields: [Field]
    }

    /// The controller's split: the add-on's headers pass `StreamRequestHeaderPolicy.sanitized`, in sorted order;
    /// a user agent and a referer (either spelling) become options, everything else a header field.
    static func identity(for headers: [String: String]?) -> Identity {
        var fields: [Identity.Field] = []
        var userAgent = ""
        var referrer = ""
        for (name, value) in StreamRequestHeaderPolicy.sanitized(headers).sorted(by: { $0.key < $1.key }) {
            switch name.lowercased() {
            case "user-agent": userAgent = value
            case "referer", "referrer": referrer = value
            default: fields.append(.init(name: name, value: value))
            }
        }
        return Identity(userAgent: userAgent.isEmpty ? defaultUserAgent : userAgent, referrer: referrer,
                        fields: fields)
    }

    /// One bounded range GET carrying exactly `identity(for: headers)`: its fields, its user agent, its Referer
    /// when set, and `range`. No cookie and nothing else the add-on supplied is sent.
    static func warmRequest(url: URL, headers: [String: String]?, range: ClosedRange<Int>,
                            timeout: TimeInterval) -> URLRequest {
        let identity = identity(for: headers)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                                 timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        for field in identity.fields {
            request.setValue(field.value, forHTTPHeaderField: field.name)
        }
        request.setValue(identity.userAgent, forHTTPHeaderField: "User-Agent")
        if !identity.referrer.isEmpty {
            request.setValue(identity.referrer, forHTTPHeaderField: "Referer")
        }
        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
        return request
    }
}
