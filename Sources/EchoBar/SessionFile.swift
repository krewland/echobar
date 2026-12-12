import Foundation

/// Keeps EchoBar's Amazon sign-in in a file only your Mac account can read
/// (~/Library/Application Support/EchoBar/session.json). Unlike the Keychain, it
/// stays readable after EchoBar updates itself, so updates don't sign you out.
enum SessionFile {
    private static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("EchoBar", isDirectory: true)
    }

    private static var file: URL { folder.appendingPathComponent("session.json") }

    static func load() -> SavedSession? {
        if let data = try? Data(contentsOf: file),
           let session = try? JSONDecoder().decode(SavedSession.self, from: data) {
            return session
        }
        // Earlier builds kept it in the Keychain: move it over once.
        if let old = Keychain.load() {
            save(old)
            return old
        }
        return nil
    }

    static func save(_ session: SavedSession) {
        guard let data = try? JSONEncoder().encode(session) else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        try? data.write(to: file, options: [.atomic])
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    static func delete() {
        try? FileManager.default.removeItem(at: file)
        Keychain.delete()
    }
}
