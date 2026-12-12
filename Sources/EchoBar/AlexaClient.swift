import Foundation

enum AlexaError: LocalizedError {
    case signedOut
    case http(Int, String, String)

    var errorDescription: String? {
        switch self {
        case .signedOut: return "Amazon signed EchoBar out. Please sign in again."
        case .http(let code, let path, let body):
            let detail = body.isEmpty ? "" : " (\(body))"
            return "Amazon answered \(code) for \(path)\(detail)."
        }
    }
}

/// Talks to the same web endpoints the Alexa app uses, on alexa.amazon.<your country>.
@MainActor
final class AlexaClient {
    let country: AmazonCountry
    private(set) var cookies: [String: String]
    private let session: URLSession

    init(country: AmazonCountry, cookies: [String: String]) {
        self.country = country
        self.cookies = cookies
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.timeoutIntervalForRequest = 20
        session = URLSession(configuration: config)
    }

    func replaceCookies(_ fresh: [String: String]) {
        let csrf = cookies["csrf"]
        cookies = fresh
        if let csrf, cookies["csrf"] == nil { cookies["csrf"] = csrf }
    }

    var hasCSRF: Bool { cookies["csrf"] != nil }

    @discardableResult
    func send(_ method: String, _ path: String, query: [String: String] = [:],
              json: Any? = nil, extraHeaders: [String: String] = [:]) async throws -> Data {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = country.alexaHost
        parts.path = "/" + path
        if !query.isEmpty {
            parts.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        let url = parts.url!

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        request.setValue("utf-8", forHTTPHeaderField: "Accept-Charset")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.setValue(country.locale, forHTTPHeaderField: "Accept-Language")
        request.setValue(AmazonConst.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(AmazonAuth.cookieHeader(cookies), forHTTPHeaderField: "Cookie")
        if let csrf = cookies["csrf"] {
            request.setValue(csrf, forHTTPHeaderField: "csrf")
        }
        if let json {
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        }
        for (key, value) in extraHeaders { request.setValue(value, forHTTPHeaderField: key) }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { return data }
        remember(http, url: url)

        switch http.statusCode {
        case 200 ..< 300:
            return data
        case 401, 403:
            throw AlexaError.signedOut
        default:
            // Amazon sends people who are signed out to its sign-in page.
            if http.url?.path.contains("/ap/signin") == true { throw AlexaError.signedOut }
            let body = String(decoding: data.prefix(160), as: UTF8.self)
                .replacingOccurrences(of: "\n", with: " ")
            throw AlexaError.http(http.statusCode, path, body)
        }
    }

    private func remember(_ response: HTTPURLResponse, url: URL) {
        var fields: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            if let key = key as? String, let value = value as? String { fields[key] = value }
        }
        for cookie in HTTPCookie.cookies(withResponseHeaderFields: fields, for: url) {
            cookies[cookie.name] = cookie.value
        }
    }

    func getJSON(_ path: String, query: [String: String] = [:]) async throws -> [String: Any] {
        let data = try await send("GET", path, query: query)
        let object = try? JSONSerialization.jsonObject(with: data)
        if let dict = object as? [String: Any] { return dict }
        if let list = object as? [Any] { return ["items": list] }
        return [:]
    }

    /// Makes sure Amazon has given us its anti-forgery cookie, needed for every change.
    func ensureCSRF() async {
        if hasCSRF { return }
        for path in ["api/language", "api/bootstrap", "templates/oobe/d-device-pick.handlebars"] {
            _ = try? await send("GET", path)
            if hasCSRF { return }
        }
    }

    // MARK: Reading

    func customerID() async throws -> String? {
        let me = try await getJSON("api/users/me")
        return me["id"] as? String
    }

    func devices() async throws -> [EchoDevice] {
        let json = try await getJSON("api/devices-v2/device", query: ["cached": "false"])
        let list = json["devices"] as? [[String: Any]] ?? []
        let ignored: Set<String> = [AmazonConst.deviceType, "A2TF17PFR55MTB", "A1RTAM01W29CUP"]

        var result: [EchoDevice] = []
        for raw in list {
            guard let serial = raw["serialNumber"] as? String,
                  let type = raw["deviceType"] as? String,
                  !ignored.contains(type)
            else { continue }
            let family = raw["deviceFamily"] as? String ?? ""
            let capabilities = raw["capabilities"] as? [String] ?? []
            let members = raw["clusterMembers"] as? [String] ?? []
            let isGroup = family == "WHA" || members.count > 1
            guard isGroup || capabilities.contains("AUDIO_PLAYER") else { continue }
            result.append(EchoDevice(
                id: serial,
                name: raw["accountName"] as? String ?? "Echo",
                type: type,
                members: members.isEmpty ? [serial] : members,
                isGroup: isGroup,
                online: raw["online"] as? Bool ?? true,
                ownerCustomerID: raw["deviceOwnerCustomerId"] as? String))
        }
        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Volume of every speaker, keyed by serial number.
    func volumes() async throws -> [String: Int] {
        let json = try await getJSON("api/devices/deviceType/dsn/audio/v1/allDeviceVolumes")
        var result: [String: Int] = [:]
        for case let item as [String: Any] in (json["volumes"] as? [Any]) ?? [] {
            if let dsn = item["dsn"] as? String, let volume = item["speakerVolume"] as? Int {
                result[dsn] = volume
            }
        }
        return result
    }

    /// What's playing where, keyed by serial number (speakers and groups).
    func nowPlaying(anyDevice: EchoDevice) async throws -> [String: NowPlaying] {
        let json = try await getJSON("api/np/list-media-sessions", query: [
            "deviceSerialNumber": anyDevice.id, "deviceType": anyDevice.type,
        ])
        var result: [String: NowPlaying] = [:]
        for case let session as [String: Any] in (json["mediaSessionList"] as? [Any]) ?? [] {
            let data = session["nowPlayingData"] as? [String: Any] ?? [:]
            let info = data["infoText"] as? [String: Any] ?? [:]
            let art = (data["mainArt"] as? [String: Any])?["largeUrl"] as? String
                ?? (data["mainArt"] as? [String: Any])?["url"] as? String
            let transport = data["transport"] as? [String: Any] ?? [:]
            let provider = (data["provider"] as? [String: Any])?["providerName"] as? String
            let volume = (data["volume"] as? [String: Any])?["volume"] as? Int
            let playing = NowPlaying(
                volume: volume,
                state: data["playerState"] as? String,
                title: info["title"] as? String,
                line1: info["subText1"] as? String,
                line2: info["subText2"] as? String,
                artURL: art.flatMap { URL(string: $0) },
                provider: provider,
                canPlayPause: (transport["playPause"] as? String) == "ENABLED",
                canNext: (transport["next"] as? String) == "ENABLED",
                canPrevious: (transport["previous"] as? String) == "ENABLED")
            for case let endpoint as [String: Any] in (session["endpointList"] as? [Any]) ?? [] {
                if let serial = (endpoint["id"] as? [String: Any])?["deviceSerialNumber"] as? String {
                    result[serial] = playing
                }
            }
        }
        return result
    }

    // MARK: Changing things

    func mediaCommand(_ command: String, device: EchoDevice, customerID: String?, extra: [String: Any] = [:]) async throws {
        var body: [String: Any] = ["type": command, "contentFocusClientId": NSNull()]
        for (key, value) in extra { body[key] = value }
        do {
            try await send("POST", "api/np/command",
                           query: ["deviceSerialNumber": device.id, "deviceType": device.type],
                           json: body)
            PlayLog.add("\(command) on \(device.name): done")
        } catch AlexaError.http(let code, _, let detail) where code == 404 || code == 400 {
            // Some speakers have no player route (Amazon says "No routes found").
            // Do the same thing the way an Alexa routine would.
            PlayLog.add("\(command) on \(device.name): player said \(code) \(detail); using a routine step instead")
            switch command {
            case "PauseCommand":
                try await run([Step(type: "Alexa.DeviceControls.Stop", device: device, extra: [
                    "devices": [["deviceSerialNumber": device.id, "deviceType": device.type]],
                ])], customerID: customerID)
            case "PlayCommand": try await run([Self.textStep(device, "resume")], customerID: customerID)
            case "NextCommand": try await run([Self.textStep(device, "next")], customerID: customerID)
            case "PreviousCommand": try await run([Self.textStep(device, "previous")], customerID: customerID)
            default: throw AlexaError.http(code, "api/np/command", detail)
            }
        }
    }

    struct Step {
        let type: String
        let device: EchoDevice
        let extra: [String: Any]
    }

    /// Volume and typed commands use your account's id, as in EchoBar 1.4, where volume worked.
    /// Music uses the speaker owner's id, the way the Alexa app does.
    private func basePayload(_ device: EchoDevice, customerID: String?, useOwner: Bool = false) -> [String: Any] {
        [
            "deviceType": device.type,
            "deviceSerialNumber": device.id,
            "locale": country.locale,
            "customerId": (useOwner ? device.ownerCustomerID : nil) ?? customerID ?? device.ownerCustomerID ?? "",
        ]
    }

    private static func operationNode(type: String, payload: Any) -> [String: Any] {
        [
            "@type": "com.amazon.alexa.behaviors.model.OpaquePayloadOperationNode",
            "type": type,
            "operationPayload": payload,
        ]
    }

    /// Runs Alexa actions (volume, typed commands) the way an Alexa routine would.
    func run(_ steps: [Step], customerID: String?) async throws {
        guard !steps.isEmpty else { return }
        let nodes: [[String: Any]] = steps.map { step in
            var payload = basePayload(step.device, customerID: customerID)
            for (key, value) in step.extra { payload[key] = value }
            return Self.operationNode(type: step.type, payload: payload)
        }
        let start: [String: Any] = nodes.count == 1 ? nodes[0] : [
            "@type": "com.amazon.alexa.behaviors.model.ParallelNode",
            "nodesToExecute": nodes,
        ]
        try await postSequence(start)
    }

    private func postSequence(_ start: [String: Any]) async throws {
        let sequence: [String: Any] = [
            "@type": "com.amazon.alexa.behaviors.model.Sequence",
            "startNode": start,
        ]
        let sequenceJSON = String(data: try JSONSerialization.data(withJSONObject: sequence), encoding: .utf8) ?? "{}"
        try await send("POST", "api/behaviors/preview", json: [
            "behaviorId": "PREVIEW",
            "sequenceJson": sequenceJSON,
            "status": "ENABLED",
        ])
    }

    // MARK: Music

    struct MusicProvider: Equatable {
        let id: String
        let name: String
        let isDefault: Bool
    }

    /// The music services linked to this Alexa account (Amazon Music, Spotify, JioSaavn…).
    func musicProviders() async throws -> [MusicProvider] {
        let data = try await send("GET", "api/behaviors/entities",
                                  query: ["skillId": "amzn1.ask.1p.music"],
                                  extraHeaders: ["Routines-Version": "3.0.264101"])
        let object = try? JSONSerialization.jsonObject(with: data)
        let list = (object as? [[String: Any]])
            ?? ((object as? [String: Any])?["items"] as? [[String: Any]])
            ?? []
        var result: [MusicProvider] = []
        for raw in list {
            guard let id = raw["id"] as? String, !id.isEmpty,
                  let name = raw["displayName"] as? String, !name.isEmpty
            else { continue }
            let supported = raw["supportedProperties"] as? [String] ?? []
            guard supported.contains("Alexa.Music.PlaySearchPhrase") else { continue }
            if let availability = raw["availability"] as? String, availability != "AVAILABLE" { continue }
            let isDefault = (raw["providerData"] as? [String: Any])?["isDefaultMusicProvider"] as? Bool ?? false
            result.append(MusicProvider(id: id, name: name, isDefault: isDefault))
        }
        return result
    }

    enum MusicError: LocalizedError {
        case notFound(String)
        var errorDescription: String? {
            switch self {
            case .notFound(let what): return "Alexa couldn't find \(what)."
            }
        }
    }

    /// Plays a search on a speaker or group, the way the Alexa app's "Play music" routine step does.
    func playMusic(_ phrase: String, provider: MusicProvider, on device: EchoDevice, customerID: String?) async throws {
        var payload = basePayload(device, customerID: customerID, useOwner: true)
        payload["searchPhrase"] = phrase
        payload["sanitizedSearchPhrase"] = phrase
        payload["musicProviderId"] = provider.id

        let type = "Alexa.Music.PlaySearchPhrase"
        var finalPayload: Any = payload
        PlayLog.add("play \"\(phrase)\" with \(provider.name) (\(provider.id)) on \(device.name) [\(device.type)]")
        // Ask Amazon to check the search first, like the Alexa app does.
        let payloadJSON = String(data: try JSONSerialization.data(withJSONObject: payload), encoding: .utf8) ?? "{}"
        do {
            let data = try await send("POST", "api/behaviors/operation/validate",
                                      json: ["type": type, "operationPayload": payloadJSON])
            PlayLog.add("validate answered: " + String(decoding: data.prefix(1500), as: UTF8.self))
            if let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                if let result = answer["result"] as? String, result != "VALID" {
                    throw MusicError.notFound("\"\(phrase)\" on \(provider.name) (Amazon said \(result))")
                }
                if let checked = answer["operationPayload"] as? [String: Any] {
                    finalPayload = checked
                } else if let text = answer["operationPayload"] as? String,
                          let checked = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] {
                    finalPayload = checked
                }
            }
        } catch let error as MusicError {
            throw error
        } catch AlexaError.signedOut {
            throw AlexaError.signedOut
        } catch {
            PlayLog.add("validate failed, sending anyway: \(error.localizedDescription)")
        }
        do {
            try await postSequence(Self.operationNode(type: type, payload: finalPayload))
            PlayLog.add("Alexa accepted the request")
        } catch {
            PlayLog.add("Alexa refused the request: \(error.localizedDescription)")
            throw error
        }
    }

    static func volumeStep(_ device: EchoDevice, _ level: Int) -> Step {
        Step(type: "Alexa.DeviceControls.Volume", device: device, extra: ["value": String(level)])
    }

    static func textStep(_ device: EchoDevice, _ text: String) -> Step {
        Step(type: "Alexa.TextCommand", device: device,
             extra: ["skillId": "amzn1.ask.1p.tellalexa", "text": text.lowercased()])
    }
}
