import AppKit
import Foundation

struct EchoDevice: Identifiable, Hashable {
    let id: String          // serial number
    let name: String
    let type: String
    let members: [String]   // a speaker is its own only member
    let isGroup: Bool
    let online: Bool
    var ownerCustomerID: String? = nil
}

struct NowPlaying: Equatable {
    var volume: Int? = nil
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
        if let saved = SessionFile.load() {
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
            SessionFile.save(session)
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
        SessionFile.delete()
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
                SessionFile.save(session)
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
            var fresh = try await withSession { try await $0.volumes() }
            let sessions = try await withSession { try await $0.nowPlaying(anyDevice: any) }
            // A speaker that's playing reports its volume with the song; that one is current.
            for (serial, np) in sessions {
                if let level = np.volume, speakers.contains(where: { $0.id == serial }) { fresh[serial] = level }
            }
            let now = Date()
            var merged = volumes
            for (serial, level) in fresh where (holdVolumeUntil[serial] ?? .distantPast) < now {
                merged[serial] = level
            }
            if merged != volumes { volumes = merged }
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
        PlayLog.add("volume \(level) on " + targets.map(\.name).joined(separator: ", "))
        let customerID = saved?.customerID
        let playingNow = targets.filter { playing[$0.id]?.isPlaying == true }
        perform { client in
            do {
                try await client.run(steps, customerID: customerID)
                // A speaker that's playing also takes the level from its player, which
                // some Echos follow when the routine step alone doesn't move them.
                for target in playingNow {
                    try? await client.mediaCommand("VolumeLevelCommand", device: target, customerID: customerID,
                                                   extra: ["volumeLevel": level])
                }
            } catch AlexaError.signedOut {
                throw AlexaError.signedOut
            } catch {
                // Try the player's own volume control instead.
                PlayLog.add("volume step failed (\(error.localizedDescription)); trying the player")
                for target in targets {
                    try await client.mediaCommand("VolumeLevelCommand", device: target, customerID: customerID,
                                                  extra: ["volumeLevel": level])
                }
            }
        }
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
        perform { try await $0.mediaCommand(command, device: target, customerID: self.saved?.customerID) }
    }

    private var musicProviders: [AlexaClient.MusicProvider] = []

    /// Sends typed words to Alexa. "play …" goes through Alexa's music search, so it plays on
    /// the speaker or group you picked, with the service you name ("… on Spotify").
    func ask(_ text: String, on device: EchoDevice) {
        var words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // People often start with "Alexa, …" out of habit.
        if words.lowercased().hasPrefix("alexa") {
            words = String(words.dropFirst(5)).trimmingCharacters(in: CharacterSet(charactersIn: " ,.!:;"))
        }
        guard !words.isEmpty else { return }
        let lower = words.lowercased()
        let firstWord = lower.split(whereSeparator: { $0 == " " || $0 == "," }).first.map(String.init) ?? ""

        if lower.hasPrefix("play ") {
            let request = String(words.dropFirst(5))
            Task { await play(request, on: device) }
            return
        }
        if !Self.commandWords.contains(firstWord) {
            // A song, artist or playlist on its own: play it.
            Task { await play(words, on: device) }
            return
        }
        // Questions and commands go to one speaker, as if you'd said them to it.
        let members = speakerDevices(for: device)
        guard let target = members.first(where: { $0.online }) ?? members.first else { return }
        PlayLog.add("text command \"\(Self.cleaned(words))\" to \(target.name)")
        let step = AlexaClient.textStep(target, Self.cleaned(words))
        note(device.isGroup ? "Sent to Alexa on \(target.name), in \(device.name)." : "Sent to Alexa on \(target.name).")
        perform { try await $0.run([step], customerID: self.saved?.customerID) }
    }

    /// Words that start a question or a command rather than the name of something to play.
    private static let commandWords: Set<String> = [
        "what", "what's", "whats", "who", "who's", "when", "where", "why", "how", "is", "are",
        "can", "could", "do", "does", "will", "set", "turn", "switch", "stop", "pause", "resume",
        "next", "previous", "skip", "volume", "louder", "quieter", "mute", "unmute", "tell", "open",
        "start", "add", "remind", "call", "cancel", "good", "thank", "thanks", "dim", "lock",
        "unlock", "announce", "help", "weather", "time", "timer", "alarm", "wake", "sleep",
    ]

    private func play(_ request: String, on picked: EchoDevice) async {
        do {
            if musicProviders.isEmpty {
                musicProviders = try await withSession { try await $0.musicProviders() }
                PlayLog.add("music services: " + musicProviders.map { "\($0.name) (\($0.id))\($0.isDefault ? " default" : "")" }.joined(separator: ", "))
            }
            var phrase = Self.cleaned(request)
            var target = picked
            var provider: AlexaClient.MusicProvider?
            var asked: String?

            // Peel "on Spotify", "from living room" and the like off the end.
            var changed = true
            while changed {
                changed = false
                guard let split = Self.lastSeparator(in: phrase) else { break }
                let tail = String(phrase[split.upperBound...])
                let head = String(phrase[..<split.lowerBound])
                guard !head.isEmpty else { break }
                if provider == nil, asked == nil, Self.looksLikeService(tail) {
                    asked = tail
                    provider = musicProviders.first { Self.matches(service: tail, provider: $0) }
                    phrase = head
                    changed = true
                } else if let device = allDevices.first(where: { Self.squash($0.name) == Self.squash(tail) }) {
                    target = device
                    phrase = head
                    changed = true
                }
            }

            if let asked, provider == nil {
                let linked = musicProviders.map(\.name).joined(separator: ", ")
                message = "\(asked.capitalized) isn't linked to your Alexa account. Linked: \(linked.isEmpty ? "none" : linked)."
                return
            }
            guard let chosen = provider ?? musicProviders.first(where: \.isDefault) ?? musicProviders.first else {
                message = "No music service is linked to your Alexa account."
                return
            }
            message = "Asking Alexa to play \"\(phrase)\" on \(target.name)…"
            let before = nowPlaying(for: target)?.title
            do {
                try await withSession {
                    try await $0.playMusic(phrase, provider: chosen, on: target, customerID: self.saved?.customerID)
                }
            } catch AlexaError.signedOut {
                throw AlexaError.signedOut
            } catch where target.isGroup {
                // If Amazon won't take the group, play on its first speaker that's on instead.
                let members = speakerDevices(for: target)
                guard let speaker = members.first(where: { $0.online }) ?? members.first else { throw error }
                PlayLog.add("group refused (\(error.localizedDescription)); trying \(speaker.name)")
                try await withSession {
                    try await $0.playMusic(phrase, provider: chosen, on: speaker, customerID: self.saved?.customerID)
                }
                target = speaker
            }
            if target.isGroup {
                await checkGroupStarted(target, phrase: phrase, provider: chosen, before: before)
            } else {
                note("Alexa accepted \"\(phrase)\" from \(chosen.name) on \(target.name). If nothing plays, open ⋯ > Show play log.")
                refreshSoon()
            }
        } catch {
            PlayLog.add("couldn't play: \(error.localizedDescription)")
            message = "Couldn't play that: \(error.localizedDescription)"
        }
    }

    /// Amazon accepts music for a room even when the room doesn't start. If nothing new is
    /// playing a few seconds later, ask a speaker in the room the way you would by voice.
    private func checkGroupStarted(_ group: EchoDevice, phrase: String, provider: AlexaClient.MusicProvider, before: String?) async {
        message = "Starting \"\(phrase)\" on \(group.name)…"
        try? await Task.sleep(nanoseconds: 7_000_000_000)
        await refreshState()
        let after = nowPlaying(for: group)
        if let after, after.isPlaying, after.title != before {
            PlayLog.add("\(group.name) is playing \(after.title ?? "?")")
            note("Playing on \(group.name) from \(provider.name).")
            return
        }
        let members = speakerDevices(for: group)
        guard let speaker = members.first(where: { $0.online }) ?? members.first else {
            message = "None of the speakers in \(group.name) are on."
            return
        }
        let words = "play \(phrase) from \(provider.name) on \(group.name)".lowercased()
        PlayLog.add("\(group.name) didn't start; asking \(speaker.name): \"\(words)\"")
        do {
            try await withSession { try await $0.run([AlexaClient.textStep(speaker, words)], customerID: self.saved?.customerID) }
            note("Asked \(speaker.name) to play it on \(group.name). If nothing plays, open ⋯ > Show play log.")
            refreshSoon()
        } catch {
            PlayLog.add("couldn't ask \(speaker.name): \(error.localizedDescription)")
            message = "Couldn't play on \(group.name): \(error.localizedDescription)"
        }
    }

    /// Shows a short note under the speakers, then clears it.
    private func note(_ text: String) {
        message = text
        Task {
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            if self.message == text { self.message = nil }
        }
    }

    private static func cleaned(_ text: String) -> String {
        let kept = text.lowercased().unicodeScalars.map { scalar -> Character in
            CharacterSet.punctuationCharacters.contains(scalar) && scalar != "'" ? " " : Character(scalar)
        }
        return String(kept).split(separator: " ").joined(separator: " ")
    }

    private static func squash(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    private static func lastSeparator(in phrase: String) -> Range<String.Index>? {
        [" on ", " from ", " using ", " via ", " in "]
            .compactMap { phrase.range(of: $0, options: .backwards) }
            .max { $0.lowerBound < $1.lowerBound }
    }

    private static let serviceWords = [
        "amazon", "prime", "spotify", "apple", "saavn", "jio", "gaana", "youtube", "tunein",
        "iheart", "deezer", "pandora", "audible", "wynk", "hungama", "soundcloud", "tidal",
    ]

    private static func looksLikeService(_ tail: String) -> Bool {
        let key = squash(tail)
        return serviceWords.contains { key.contains($0) }
    }

    private static func matches(service tail: String, provider: AlexaClient.MusicProvider) -> Bool {
        let want = squash(tail).replacingOccurrences(of: "music", with: "")
        let have = squash(provider.name).replacingOccurrences(of: "music", with: "")
        guard !want.isEmpty, !have.isEmpty else { return false }
        if have.contains(want) || want.contains(have) { return true }
        // "prime" means Amazon Music; "saavn" means JioSaavn.
        if want.contains("prime") && have.contains("amazon") { return true }
        return false
    }

    private func perform(_ work: @escaping (AlexaClient) async throws -> Void) {
        Task {
            do {
                try await withSession(work)
                if message?.hasPrefix("Couldn't") == true { message = nil }
                refreshSoon()
            } catch {
                PlayLog.add("couldn't do that: \(error.localizedDescription)")
                message = "Couldn't do that: \(error.localizedDescription)"
            }
        }
    }
}
