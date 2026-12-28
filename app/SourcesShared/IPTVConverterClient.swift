import Foundation

/// Client for the hosted IPTV converter at `iptv.vortx.tv`. It registers a user's M3U playlist or Xtream Codes
/// login with the worker, which stores the (encrypted) credentials server-side and returns an opaque slug; the
/// app then installs `https://iptv.vortx.tv/c/<slug>/manifest.json` as a normal Stremio add-on so the channels
/// flow through the existing Live tab engine-side. Removing a playlist calls /revoke so the slug is destroyed.
///
/// GATING: `iptv.vortx.tv` is in `VortXEdgeAuth.gatedHosts`, so every request here is HMAC-signed. Signing is a
/// safe no-op without a provisioned secret (the worker runs the gate in OBSERVE mode), so this works today and
/// tightens later without a client change.
enum IPTVConverterClient {

    /// A user-facing error from a register / revoke attempt.
    enum ClientError: LocalizedError, CustomStringConvertible, CustomDebugStringConvertible {
        var description: String { errorDescription ?? "IPTV error" }
        var debugDescription: String { description }

        case badResponse
        case xtreamAuthFailed
        case server(String)
        case network(String)

        var errorDescription: String? {
            switch self {
            case .badResponse: return String(localized: "The IPTV service returned an unexpected response.")
            case .xtreamAuthFailed: return String(localized: "Those Xtream details did not sign in. Check the server, username, and password.")
            case .server: return String(localized: "The IPTV service could not add this playlist. Check the details and try again.")
            case .network: return String(localized: "Could not reach the IPTV service. Check your connection and try again.")
            }
        }
    }

    /// A successful registration: the worker slug and the manifest URL to install.
    struct Registration: CustomStringConvertible, CustomDebugStringConvertible {
        var description: String { "IPTV registration" }
        var debugDescription: String { description }

        let slug: String
        let manifestURL: String
    }

    /// The base URL of the converter worker.
    private static var baseURL: URL { URL(string: "https://iptv.vortx.tv")! }

    // Registration contains credentials and revocation changes the service. Neither may
    // follow a redirect, even when a redirected page would return a successful response.
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    // MARK: - Register

    /// Register an M3U playlist. `xmltvURL` is an optional separate EPG source.
    static func registerM3U(url: String, xmltvURL: String?, name: String?) async -> Result<Registration, ClientError> {
        var body: [String: Any] = ["m3u_url": url]
        if let xmltvURL, !xmltvURL.isEmpty { body["xmltv_url"] = xmltvURL }
        if let name, !name.isEmpty { body["name"] = name }
        return await register(body: body)
    }

    /// Register an Xtream Codes login. The worker validates the credentials before returning a slug.
    static func registerXtream(host: String, user: String, pass: String, xmltvURL: String?, name: String?) async -> Result<Registration, ClientError> {
        var body: [String: Any] = ["xtream": ["host": host, "user": user, "pass": pass]]
        if let xmltvURL, !xmltvURL.isEmpty { body["xmltv_url"] = xmltvURL }
        if let name, !name.isEmpty { body["name"] = name }
        return await register(body: body)
    }

    private static func register(body: [String: Any]) async -> Result<Registration, ClientError> {
        guard let data = try? JSONSerialization.data(withJSONObject: body) else {
            return .failure(.badResponse)
        }
        var req = URLRequest(url: baseURL.appendingPathComponent("register"), timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = data
        VortXEdgeAuth.sign(&req)

        do {
            let (respData, resp) = try await URLSession.shared.data(for: req, delegate: NoRedirect())
            guard let http = resp as? HTTPURLResponse, http.url == req.url else { return .failure(.badResponse) }
            let obj = (try? JSONSerialization.jsonObject(with: respData)) as? [String: Any]
            if (200..<300).contains(http.statusCode) {
                guard let obj, let slug = obj["slug"] as? String, let manifestURL = obj["manifest_url"] as? String else {
                    return .failure(.badResponse)
                }
                return .success(Registration(slug: slug, manifestURL: manifestURL))
            }
            // Response text can echo the submitted playlist or login details.
            if obj?["error"] as? String == "xtream_auth_failed" { return .failure(.xtreamAuthFailed) }
            return .failure(.server(String(http.statusCode)))
        } catch {
            return .failure(.network(String((error as NSError).code)))
        }
    }

    // MARK: - Revoke

    /// Keep the local retry until this exact endpoint confirms completion.
    static func revoke(slug: String) async -> Bool {
        guard !slug.isEmpty else { return false }
        var req = URLRequest(url: baseURL.appendingPathComponent("c").appendingPathComponent(slug).appendingPathComponent("revoke"),
                             timeoutInterval: 12)
        req.httpMethod = "POST"
        VortXEdgeAuth.sign(&req)
        do {
            let (_, resp) = try await URLSession.shared.data(for: req, delegate: NoRedirect())
            guard let http = resp as? HTTPURLResponse, http.url == req.url else { return false }
            return http.statusCode == 200 || http.statusCode == 204
        } catch {
            return false
        }
    }
}
