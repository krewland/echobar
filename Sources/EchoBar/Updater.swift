import AppKit
import Foundation

/// Checks GitHub for a newer EchoBar, then swaps it in place and relaunches.
@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()

    private static let base = "https://github.com/krewland/echobar/releases/download/latest/"
    private static let feedURL = URL(string: base + "version.json")!
    private static let zipURL = URL(string: base + "EchoBar.zip")!

    @Published private(set) var availableVersion: String?
    @Published private(set) var status: String?
    @Published private(set) var busy = false

    private var availableBuild = 0
    private var started = false

    var currentBuild: Int { Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 0 }
    var currentVersion: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?" }

    /// Looks for updates shortly after launch, then once a day.
    func start() {
        guard !started else { return }
        started = true
        Task {
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            while true {
                await check(quietly: true)
                try? await Task.sleep(nanoseconds: 24 * 3600 * 1_000_000_000)
            }
        }
    }

    func check(quietly: Bool) async {
        guard !busy else { return }
        if !quietly { status = "Checking for updates…" }
        do {
            var request = URLRequest(url: Self.feedURL, cachePolicy: .reloadIgnoringLocalCacheData)
            request.timeoutInterval = 20
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let build = (json["build"] as? Int) ?? Int(json["build"] as? String ?? "")
            else { throw URLError(.badServerResponse) }
            if build > currentBuild {
                availableBuild = build
                availableVersion = json["version"] as? String ?? "build \(build)"
                status = nil
            } else {
                availableVersion = nil
                if !quietly { status = "EchoBar \(currentVersion) is the newest version." }
            }
        } catch {
            if !quietly { status = "Couldn't reach the update server. Try again later." }
        }
    }

    func install() async {
        guard !busy else { return }
        let target = Bundle.main.bundleURL
        let parent = target.deletingLastPathComponent()
        if target.path.contains("/AppTranslocation/") || target.path.hasPrefix("/Volumes/") {
            status = "Move EchoBar into your Applications folder first, then open it from there."
            return
        }
        guard FileManager.default.isWritableFile(atPath: parent.path) else {
            status = "EchoBar can't write to \(parent.path), so it can't update itself there."
            return
        }

        busy = true
        status = "Downloading the update…"
        do {
            let work = FileManager.default.temporaryDirectory
                .appendingPathComponent("EchoBar-update-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

            let (downloaded, response) = try await URLSession.shared.download(from: Self.zipURL)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            let zip = work.appendingPathComponent("EchoBar.zip")
            try FileManager.default.moveItem(at: downloaded, to: zip)

            status = "Installing…"
            let unpacked = work.appendingPathComponent("unpacked", isDirectory: true)
            try Self.run("/usr/bin/ditto", ["-x", "-k", zip.path, unpacked.path])
            let newApp = unpacked.appendingPathComponent("EchoBar.app")
            guard let info = Bundle(url: newApp)?.infoDictionary,
                  info["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier,
                  let newBuild = Int(info["CFBundleVersion"] as? String ?? ""), newBuild > currentBuild
            else { throw URLError(.cannotDecodeContentData) }
            try Self.run("/usr/bin/codesign", ["--verify", newApp.path])

            // A tiny script waits for EchoBar to quit, swaps the app and opens the new one.
            let script = work.appendingPathComponent("swap.sh")
            try """
            #!/bin/sh
            while /bin/kill -0 "$1" 2>/dev/null; do /bin/sleep 0.2; done
            /bin/rm -rf "$3.previous"
            if /bin/mv "$3" "$3.previous" && /bin/mv "$2" "$3"; then
              /bin/rm -rf "$3.previous"
            elif [ -d "$3.previous" ] && [ ! -d "$3" ]; then
              /bin/mv "$3.previous" "$3"
            fi
            /usr/bin/xattr -dr com.apple.quarantine "$3" 2>/dev/null
            /usr/bin/open "$3"
            /bin/rm -rf "$4"
            """.write(to: script, atomically: true, encoding: .utf8)

            let swap = Process()
            swap.executableURL = URL(fileURLWithPath: "/bin/sh")
            swap.arguments = [script.path, String(ProcessInfo.processInfo.processIdentifier),
                              newApp.path, target.path, work.path]
            try swap.run()
            NSApplication.shared.terminate(nil)
        } catch {
            busy = false
            status = "The update didn't install: \(error.localizedDescription)"
        }
    }

    private static func run(_ tool: String, _ args: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = args
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw URLError(.cannotDecodeContentData) }
    }
}
