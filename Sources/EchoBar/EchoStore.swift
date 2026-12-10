import AppKit
import Foundation

struct EchoDevice: Identifiable, Hashable {
    let id: String          // serial number
    let name: String
    let type: String
    let members: [String]   // a speaker is its own only member
    let isGroup: Bool
    let online: Bool
}

struct NowPlaying: Equatable {
    var state: String?
    var title: String?
    var line1: String?
    var line2: String?
    var artURL: URL?
    var provider: String?
    var canPlayPause: Bool
    var canNext: Bool
    var canPrevious: Bool

    var isPlaying: Bool { state == "PLAYING" }
    var hasTrack: Bool { !(title ?? "").isEmpty }
}

enum Phase: Equatable {
    case signedOut
    case signingIn
    case connecting
    case ready
    case failed(String)
}

@MainActor
final class EchoStore: ObservableObject {
    @Published var phase: Phase = .signedOut
    @Published var country: AmazonCountry = AmazonCountry.find("in")
    @Published private(set) var speakers: [EchoDevice] = []
    @Published private(set) var groups: [EchoDevice] = []
    @Published private(set) var volumes: [String: Int] = [:]
    @Published private(set) var playing: [String: NowPlaying] = [:]
    @Published var message: String?

    var menuOpen = false {
        didSet { if menuOpen && !oldValue { Task { await refreshState() } } }
    }

    private var saved: SavedSession?
    private var client: AlexaClient?
    private let signInWindow = SignInWindow()
    private var pollTask: Task<Void, Never>?
    private var lastDeviceLoad = Date.distantPast
    private var holdVolumeUntil: [String: Date] = [:]

    var anyPlaying: Bool { playing.values.contains { $0.isPlaying } }
    var allDevices: [EchoDevice] { speakers + groups }

    init() {
        if let saved = Keychain.load() {
            self.saved = saved
            country = AmazonCountry.find(saved.countryID)
            Task { await connect() }
        }
    }

    // MARK: Signing in and out

    func signIn() async {
        phase = .signingIn
        message = nil
        do {
            let session = try await AmazonAuth.signIn(country: country, window: signInWindow)
            Keychain.save(session)
            saved = session
            await connect()
        } catch AuthError.cancelled {
            phase = .signedOut
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    func signOut() {
        pollTask?.cancel()
        Keychain.delete()
        saved = nil
        client = nil
        speakers = []
        groups = []
        volumes = [:]
        playing = [:]
        message = nil
        phase = .signedOut
    }

    private func connect() async {
        guard var session = saved else { phase = .signedOut; return }
        phase = .connecting
        do {
            let cookies = try await AmazonAuth.sessionCookies(refreshToken: session.refreshToken, country: country)
            let client = AlexaClient(country: country, cookies: cookies)
            self.client = client
            await client.ensureCSRF()
            if session.customerID == nil {
                session.customerID = try? await client.customerID()
                saved = session
                Keychain.save(session)
            }
            try await loadDevices()
            phase = .ready
            await refreshState()
            startPolling()
        } catch AlexaError.signedOut {
            phase = .failed("Amazon asked EchoBar to sign in again.")
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// Gets fresh Amazon cookies after they expire, then retries once.
    private func withSession<T>(_ work: (AlexaClient) async throws -> T) async throws -> T {
        guard let client else { throw AlexaError.signedOut }
        do {
            return try await work(client)
        } catch AlexaError.signedOut {
            guard let saved else { throw AlexaError.signedOut }
            let fresh = try await AmazonAuth.sessionCookies(refreshToken: saved.refreshToken, country: country)
            client.replaceCookies(fresh)
            await client.ensureCSRF()
            return try await work(client)
        }
    }

    // MARK: Keeping up to date

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                let open = self?.menuOpen ?? false
                try? await Task.sleep(nanoseconds: (open ? 4 : 30) * 1_000_000_000)
                guard let self, !Task.isCancelled else { return }
                if Date().timeIntervalSince(self.lastDeviceLoad) > 600 { try? await self.loadDevices() }
                await self.refreshState()
            }
        }
    }

    func refreshAll() async {
        if client == nil { await connect(); return }
        do {
            try await loadDevices()
            await refreshState()
        } catch {
            message = error.localizedDescription
        }
    }

    private func loadDevices() async throws {
        let all = try await withSession { try await $0.devices() }
        speakers = all.filter { !$0.isGroup }
        groups = all.filter { $0.isGroup }
        lastDeviceLoad = Date()
    }

    func refreshState() async {
        guard phase == .ready, let any = speakers.first(where: { $0.online }) ?? speakers.first else { return }
        do {
            let fresh = try await withSession { try await $0.volumes() }
            let now = Date()
            var merged = volumes
            for (serial, level) in fresh where (holdVolumeUntil[serial] ?? .distantPast) < now {
                merged[serial] = level
            }
            if merged != volumes { volumes = merged }

            let sessions = try await withSession { try await $0.nowPlaying(anyDevice: any) }
            if sessions != playing { playing = sessions }
            if message?.hasPrefix("Couldn't refresh") == true { message = nil }
        } catch AlexaError.signedOut {
            phase = .failed("Amazon asked EchoBar to sign in again.")
        } catch {
            message = "Couldn't refresh: \(error.localizedDescription)"
        }
    }

    private func refreshSoon() {
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await refreshState()
        }
    }

    // MARK: Reading for the views

    func volume(of device: EchoDevice) -> Int? {
        if !device.isGroup { return volumes[device.id] }
        let levels = device.members.compactMap { volumes[$0] }
        guard !levels.isEmpty else { return nil }
        return levels.reduce(0, +) / levels.count
    }

    /// A group can be playing under its own name or under one of its speakers.
    func nowPlaying(for device: EchoDevice) -> NowPlaying? {
        if let own = playing[device.id] { return own }
        if device.isGroup { return device.members.lazy.compactMap { self.playing[$0] }.first }
        return nil
    }

    private func speakerDevices(for device: EchoDevice) -> [EchoDevice] {
        guard device.isGroup else { return [device] }
        return device.members.compactMap { serial in speakers.first { $0.id == serial } }
    }

    // MARK: Actions

    func setVolume(_ device: EchoDevice, to level: Int) {
        let level = max(0, min(100, level))
        let targets = speakerDevices(for: device)
        guard !targets.isEmpty else { return }
        let hold = Date().addingTimeInterval(8)
        for target in targets {
            volumes[target.id] = level
            holdVolumeUntil[target.id] = hold
        }
        let steps = targets.map { AlexaClient.volumeStep($0, level) }
        perform { try await $0.run(steps, customerID: self.saved?.customerID) }
    }

    func stepAllSpeakers(by delta: Int) {
        let hold = Date().addingTimeInterval(8)
        var steps: [AlexaClient.Step] = []
        for speaker in speakers where speaker.online {
            guard let current = volumes[speaker.id] else { continue }
            let level = max(0, min(100, current + delta))
            volumes[speaker.id] = level
            holdVolumeUntil[speaker.id] = hold
            steps.append(AlexaClient.volumeStep(speaker, level))
        }
        perform { try await $0.run(steps, customerID: self.saved?.customerID) }
    }

    func playPause(_ device: EchoDevice) {
        let command = (nowPlaying(for: device)?.isPlaying ?? false) ? "PauseCommand" : "PlayCommand"
        media(command, device)
    }

    func next(_ device: EchoDevice) { media("NextCommand", device) }
    func previous(_ device: EchoDevice) { media("PreviousCommand", device) }

    private func media(_ command: String, _ device: EchoDevice) {
        // Send it to whichever device Amazon says is playing.
        var target = device
        if playing[device.id] == nil, device.isGroup,
           let member = device.members.first(where: { playing[$0] != nil }),
           let speaker = speakers.first(where: { $0.id == member }) {
            target = speaker
        }
        perform { try await $0.mediaCommand(command, device: target) }
    }

    /// Sends typed words to Alexa, as if you'd said them to that speaker.
    func ask(_ text: String, on device: EchoDevice) {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return }
        var target = device
        var command = words
        if device.isGroup {
            // A group can't hear, so ask its first speaker to play on the group.
            guard let first = speakerDevices(for: device).first else { return }
            target = first
            let lower = words.lowercased()
            if lower.hasPrefix("play ") && !lower.contains(" on ") {
                command = "\(words) on \(device.name)"
            }
        }
        let step = AlexaClient.textStep(target, command)
        perform { try await $0.run([step], customerID: self.saved?.customerID) }
    }

    private func perform(_ work: @escaping (AlexaClient) async throws -> Void) {
        Task {
            do {
                try await withSession(work)
                if message?.hasPrefix("Couldn't") == true { message = nil }
                refreshSoon()
            } catch {
                message = "Couldn't do that: \(error.localizedDescription)"
            }
        }
    }
}
