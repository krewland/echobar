import AppKit
import SwiftUI

@main
struct EchoBarApp: App {
    @StateObject private var store = EchoStore()

    init() {
        // Menu bar only: no Dock icon, no main window.
        NSApplication.shared.setActivationPolicy(.accessory)
        Updater.shared.start()
    }

    var body: some Scene {
        MenuBarExtra {
            ContentView()
                .environmentObject(store)
        } label: {
            MenuBarIcon()
        }
        .menuBarExtraStyle(.window)
    }
}

/// EchoBar's logo in the menu bar. It's a template image, so macOS draws it black or
/// white to match the menu bar, the same as Apple's own menu bar icons.
struct MenuBarIcon: View {
    private static let image: NSImage? = {
        guard let image = NSImage(named: "MenuBarIcon") else { return nil }
        image.size = NSSize(width: 18, height: 18)
        image.isTemplate = true
        return image
    }()

    var body: some View {
        if let image = Self.image {
            Image(nsImage: image)
        } else {
            Image(systemName: "hifispeaker.2")
        }
    }
}
