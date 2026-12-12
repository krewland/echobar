import AppKit
import CryptoKit
import Foundation
import WebKit

/// Values the Alexa phone app uses when it registers itself with Amazon.
/// Taken from the open-source Home Assistant Alexa library (aioamazondevices).
enum AmazonConst {
    static let deviceType = "A2IVLV5VM2W81"
    static let appName = "EchoBar"
    static let appVersion = "2.2.663733.0"
    static let softwareVersion = "35602678"
    static let osVersion = "18.5"
    static let bundleID = "com.amazon.echo"
    static let appID = "MAPiOSLib/6.0/ToHideRetailLink"
    static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 Safari/605.1.15"
}

struct AmazonCountry: Identifiable, Hashable, Codable {
    let id: String      // the part after "amazon.", e.g. "in"
    let name: String
    let locale: String  // used for Alexa commands, e.g. "en-IN"

    static let all: [AmazonCountry] = [
        .init(id: "in", name: "India (amazon.in)", locale: "en-IN"),
        .init(id: "com", name: "United States (amazon.com)", locale: "en-US"),
        .init(id: "co.uk", name: "United Kingdom (amazon.co.uk)", locale: "en-GB"),
        .init(id: "ca", name: "Canada (amazon.ca)", locale: "en-CA"),
        .init(id: "com.au", name: "Australia (amazon.com.au)", locale: "en-AU"),
        .init(id: "de", name: "Germany (amazon.de)", locale: "de-DE"),
        .init(id: "fr", name: "France (amazon.fr)", locale: "fr-FR"),
        .init(id: "it", name: "Italy (amazon.it)", locale: "it-IT"),
        .init(id: "es", name: "Spain (amazon.es)", locale: "es-ES"),
        .init(id: "co.jp", name: "Japan (amazon.co.jp)", locale: "ja-JP"),
        .init(id: "com.br", name: "Brazil (amazon.com.br)", locale: "pt-BR"),
        .init(id: "com.mx", name: "Mexico (amazon.com.mx)", locale: "es-MX"),
    ]

    static func find(_ id: String) -> AmazonCountry {
        all.first { $0.id == id } ?? all[0]
    }

    var retailHost: String { "www.amazon.\(id)" }
    var alexaHost: String { "alexa.amazon.\(id)" }
}

/// What EchoBar keeps in your Keychain between launches. No password is ever stored.
struct SavedSession: Codable {
    var refreshToken: String
    var serial: String
    var countryID: String
    var customerID: String?
}

enum AuthError: LocalizedError {
    case cancelled
    case noCode
    case registerFailed(String)
    case cookiesFailed(String)

    var errorDescription: String? {
        switch self {
        case .cancelled: return "Sign-in was cancelled."
        case .noCode: return "Amazon didn't finish the sign-in. Please try again."
        case .registerFailed(let why): return "Amazon didn't accept EchoBar: \(why)"
        case .cookiesFailed(let why): return "Couldn't renew your Amazon session: \(why)"
        }
    }
}

enum AmazonAuth {
    // MARK: Small helpers

    static func base64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return Data(bytes)
    }

    static func newSerial() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").uppercased()
    }

    static func clientID(serial: String) -> String {
        Data("\(serial)#\(AmazonConst.deviceType)".utf8).map { String(format: "%02x", $0) }.joined()
    }

    /// Cookies the phone app sends before sign-in. They make a CAPTCHA less likely.
    static func startCookies(frc: String) -> [String: String] {
        let mapMD: [String: Any] = [
            "device_user_dictionary": [Any](),
            "device_registration_data": ["software_version": AmazonConst.softwareVersion],
            "app_identifier": ["app_version": AmazonConst.appVersion, "bundle_id": AmazonConst.bundleID],
        ]
        let mapJSON = (try? JSONSerialization.data(withJSONObject: mapMD)) ?? Data()
        let mapValue = mapJSON.base64EncodedString().replacingOccurrences(of: "=", with: "")
        return ["amzn-app-id": AmazonConst.appID, "frc": frc, "map-md": mapValue]
    }

    static func signInURL(country: AmazonCountry, serial: String, challenge: String) -> URL {
        var parts = URLComponents()
        parts.scheme = "https"
        // Every Amazon account signs in on amazon.com for this kind of device sign-in, whatever
        // its country; the country's own site answers "not a functioning page". Your country is
        // picked up afterwards, when EchoBar asks for cookies for your Amazon site.
        parts.host = "www.amazon.com"
        parts.path = "/ap/signin"
        let params: [(String, String)] = [
            ("openid.return_to", "https://www.amazon.com/ap/maplanding"),
            ("openid.oa2.code_challenge_method", "S256"),
            ("openid.assoc_handle", "amzn_dp_project_dee_ios"),
            ("openid.identity", "http://specs.openid.net/auth/2.0/identifier_select"),
            ("pageId", "amzn_dp_project_dee_ios"),
            ("accountStatusPolicy", "P1"),
            ("openid.claimed_id", "http://specs.openid.net/auth/2.0/identifier_select"),
            ("openid.mode", "checkid_setup"),
            ("openid.ns.oa2", "http://www.amazon.com/ap/ext/oauth/2"),
            ("openid.oa2.client_id", "device:\(clientID(serial: serial))"),
            ("language", country.locale.replacingOccurrences(of: "-", with: "_")),
            ("openid.ns.pape", "http://specs.openid.net/extensions/pape/1.0"),
            ("openid.oa2.code_challenge", challenge),
            ("openid.oa2.scope", "device_auth_access"),
            ("openid.ns", "http://specs.openid.net/auth/2.0"),
            ("openid.pape.max_auth_age", "0"),
            ("openid.oa2.response_type", "code"),
        ]
        parts.queryItems = params.map { URLQueryItem(name: $0.0, value: $0.1) }
        return parts.url!
    }

    static func authorizationCode(in url: URL?) -> String? {
        guard let url, url.path.contains("/ap/maplanding"),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        else { return nil }
        return items.first { $0.name == "openid.oa2.authorization_code" }?.value
    }

    static func cookieHeader(_ cookies: [String: String]) -> String {
        cookies.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
    }

    static func jsonObject(_ data: Data) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    // MARK: Steps

    /// Shows Amazon's own sign-in page, then registers EchoBar with your account.
    /// Returns the long-lived token EchoBar keeps in the Keychain.
    @MainActor
    static func signIn(country: AmazonCountry, window: SignInWindow) async throws -> SavedSession {
        let serial = newSerial()
        let verifier = base64url(randomBytes(32))
        let challenge = base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
        let frc = randomBytes(313).base64EncodedString().replacingOccurrences(of: "=", with: "")
        let cookies = startCookies(frc: frc)

        let url = signInURL(country: country, serial: serial, challenge: challenge)
        let code = try await window.run(url: url, cookies: cookies, domains: [".amazon.\(country.id)", ".amazon.com"])

        let refreshToken = try await register(
            code: code, verifier: verifier, serial: serial, frc: frc, country: country, cookies: cookies)
        return SavedSession(refreshToken: refreshToken, serial: serial, countryID: country.id, customerID: nil)
    }

    static func register(code: String, verifier: String, serial: String, frc: String,
                         country: AmazonCountry, cookies: [String: String]) async throws -> String {
        let body: [String: Any] = [
            "requested_extensions": ["device_info", "customer_info"],
            "cookies": ["website_cookies": [Any](), "domain": ".amazon.\(country.id)"],
            "registration_data": [
                "domain": "Device",
                "app_version": AmazonConst.appVersion,
                "device_type": AmazonConst.deviceType,
                "device_name": "%FIRST_NAME%\u{0027}s%DUPE_STRATEGY_1ST%\(AmazonConst.appName)",
                "os_version": AmazonConst.osVersion,
                "device_serial": serial,
                "device_model": "iPhone",
                "app_name": AmazonConst.appName,
                "software_version": AmazonConst.softwareVersion,
            ],
            "auth_data": [
                "use_global_authentication": "true",
                "client_id": clientID(serial: serial),
                "authorization_code": code,
                "code_verifier": verifier,
                "code_algorithm": "SHA-256",
                "client_domain": "DeviceLegacy",
            ],
            "user_context_map": ["frc": frc],
            "requested_token_type": ["bearer", "mac_dms", "website_cookies", "store_authentication_cookie"],
        ]

        var request = URLRequest(url: URL(string: "https://api.amazon.com/auth/register")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(country.locale, forHTTPHeaderField: "Accept-Language")
        request.setValue(AmazonConst.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(cookieHeader(cookies), forHTTPHeaderField: "Cookie")
        request.httpShouldHandleCookies = false

        let (data, response) = try await URLSession.shared.data(for: request)
        let json = jsonObject(data)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200,
              let success = (json["response"] as? [String: Any])?["success"] as? [String: Any],
              let tokens = success["tokens"] as? [String: Any],
              let bearer = tokens["bearer"] as? [String: Any],
              let refresh = bearer["refresh_token"] as? String
        else {
            let message = (((json["response"] as? [String: Any])?["error"] as? [String: Any])?["message"] as? String)
                ?? "HTTP \(status)"
            throw AuthError.registerFailed(message)
        }
        return refresh
    }

    /// Swaps the long-lived token for fresh Alexa website cookies for your country.
    static func sessionCookies(refreshToken: String, country: AmazonCountry) async throws -> [String: String] {
        let form: [(String, String)] = [
            ("app_name", AmazonConst.appName),
            ("app_version", AmazonConst.appVersion),
            ("di.sdk.version", "6.12.4"),
            ("source_token", refreshToken),
            ("package_name", AmazonConst.bundleID),
            ("di.hw.version", "iPhone"),
            ("platform", "iOS"),
            ("requested_token_type", "auth_cookies"),
            ("source_token_type", "refresh_token"),
            ("di.os.name", "iOS"),
            ("di.os.version", AmazonConst.osVersion),
            ("current_version", "6.12.4"),
            ("previous_version", "6.12.4"),
            ("domain", country.retailHost),
        ]
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encoded = form.map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)"
        }.joined(separator: "&")

        var request = URLRequest(url: URL(string: "https://api.amazon.com/auth/token")!)
        request.httpMethod = "POST"
        request.httpBody = Data(encoded.utf8)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(country.locale, forHTTPHeaderField: "Accept-Language")
        request.setValue(AmazonConst.userAgent, forHTTPHeaderField: "User-Agent")
        request.httpShouldHandleCookies = false

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = jsonObject(data)
        guard status == 200,
              let tokens = (json["response"] as? [String: Any])?["tokens"] as? [String: Any],
              let byDomain = tokens["cookies"] as? [String: Any]
        else {
            throw AuthError.cookiesFailed("HTTP \(status)")
        }

        var cookies: [String: String] = [:]
        for (_, list) in byDomain {
            for case let cookie as [String: Any] in (list as? [Any]) ?? [] {
                if let name = cookie["Name"] as? String, let value = cookie["Value"] as? String {
                    cookies[name] = value.replacingOccurrences(of: "\"", with: "")
                }
            }
        }
        if cookies.isEmpty { throw AuthError.cookiesFailed("no cookies returned") }
        return cookies
    }
}

/// A small window that shows Amazon's real sign-in page. EchoBar never sees your
/// password: it only watches for the moment Amazon hands back a one-time code.
@MainActor
final class SignInWindow: NSObject, WKNavigationDelegate, NSWindowDelegate {
    private var window: NSWindow?
    private var webView: WKWebView?
    private var continuation: CheckedContinuation<String, Error>?

    func run(url: URL, cookies: [String: String], domains: [String]) async throws -> String {
        close()

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let store = config.websiteDataStore.httpCookieStore
        for domain in domains {
            for (name, value) in cookies {
                if let cookie = HTTPCookie(properties: [
                    .name: name, .value: value, .domain: domain, .path: "/", .secure: "TRUE",
                ]) {
                    await store.setCookie(cookie)
                }
            }
        }

        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 520, height: 760), configuration: config)
        web.navigationDelegate = self
        web.customUserAgent = AmazonConst.userAgent

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 760),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered, defer: false)
        win.title = "Sign in to Amazon"
        win.contentView = web
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.center()
        window = win
        webView = web

        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        web.load(URLRequest(url: url))

        return try await withCheckedThrowingContinuation { continuation = $0 }
    }

    func close() {
        webView?.navigationDelegate = nil
        webView?.stopLoading()
        window?.delegate = nil
        window?.close()
        window = nil
        webView = nil
    }

    private func finish(_ result: Result<String, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(with: result)
        close()
    }

    private func check(_ url: URL?) -> Bool {
        if let code = AmazonAuth.authorizationCode(in: url) {
            finish(.success(code))
            return true
        }
        return false
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if check(navigationAction.request.url) {
            decisionHandler(.cancel)
        } else {
            decisionHandler(.allow)
        }
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        _ = check(webView.url)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        _ = check(webView.url)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        _ = check(webView.url)
    }

    func windowWillClose(_ notification: Notification) {
        finish(.failure(AuthError.cancelled))
    }
}
