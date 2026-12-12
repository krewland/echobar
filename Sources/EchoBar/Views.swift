import AppKit
import SwiftUI

struct ContentView: View {
    @EnvironmentObject var store: EchoStore
    @ObservedObject private var updater = Updater.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            updateBanner
            switch store.phase {
            case .signedOut:
                SignInView(error: nil)
            case .failed(let why):
                SignInView(error: why)
            case .signingIn:
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Finish signing in in the Amazon window. Close that window to cancel.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            case .connecting:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Finding your speakers…").foregroundStyle(.secondary)
                }
            case .ready:
                devicesView
            }
            if let message = store.message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(width: 370)
        .onAppear { store.menuOpen = true }
        .onDisappear { store.menuOpen = false }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("Echo speakers").font(.headline)
            Spacer()
            if store.phase == .ready {
                Button { Task { await store.refreshAll() } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless)
                    .help("Refresh")
            }
            Menu {
                if store.phase == .ready || store.phase == .connecting {
                    Button("Sign out of Amazon") { store.signOut() }
                }
                Button("Show play log") { PlayLog.show() }
                Button("Check for updates") { Task { await updater.check(quietly: false) } }
                Divider()
                Button("Quit EchoBar") { NSApplication.shared.terminate(nil) }
                Text("EchoBar \(updater.currentVersion)")
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }

    @ViewBuilder private var updateBanner: some View {
        if let version = updater.availableVersion {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(.tint)
                Text("EchoBar \(version) is ready").font(.callout)
                Spacer()
                Button(updater.busy ? "Updating…" : "Update now") { Task { await updater.install() } }
                    .disabled(updater.busy)
                    .controlSize(.small)
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.12)))
        }
        if let status = updater.status {
            Text(status)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var devicesView: some View {
        if store.speakers.isEmpty && store.groups.isEmpty {
            Text("No Echo speakers found on this Amazon account.")
                .foregroundStyle(.secondary)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if !store.speakers.isEmpty {
                        AllSpeakersRow()
                        ForEach(store.speakers) { DeviceRow(device: $0) }
                    }
                    if !store.groups.isEmpty {
                        Text("Groups").font(.subheadline.bold()).padding(.top, 4)
                        ForEach(store.groups) { DeviceRow(device: $0) }
                    }
                }
            }
            .frame(maxHeight: 470)
            Divider()
            AskAlexaBar()
        }
    }
}

struct SignInView: View {
    @EnvironmentObject var store: EchoStore
    let error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Sign in with the Amazon account your Echos use. Amazon's own page opens in a window; EchoBar never sees your password.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Picker("Amazon site", selection: $store.country) {
                ForEach(AmazonCountry.all) { Text($0.name).tag($0) }
            }
            Button("Sign in with Amazon") { Task { await store.signIn() } }
                .buttonStyle(.borderedProminent)
            if let error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Turns every speaker up or down one step together.
struct AllSpeakersRow: View {
    @EnvironmentObject var store: EchoStore

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "speaker.wave.2.fill").foregroundStyle(.secondary)
            Text("All speakers").font(.subheadline.bold())
            Spacer()
            Button { store.stepAllSpeakers(by: -5) } label: { Image(systemName: "minus") }
                .help("Every speaker a step quieter")
            Button { store.stepAllSpeakers(by: 5) } label: { Image(systemName: "plus") }
                .help("Every speaker a step louder")
        }
    }
}

struct DeviceRow: View {
    @EnvironmentObject var store: EchoStore
    let device: EchoDevice
    @State private var level: Double = 0
    @State private var dragging = false

    var body: some View {
        let np = store.nowPlaying(for: device)
        let current = store.volume(of: device)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                artwork(np)
                VStack(alignment: .leading, spacing: 1) {
                    Text(device.name).font(.body.weight(.medium)).lineLimit(1)
                    Text(subtitle(np)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                if let np, np.hasTrack {
                    transport(np)
                }
            }
            HStack(spacing: 6) {
                Image(systemName: "speaker.fill").font(.caption).foregroundStyle(.secondary)
                Slider(value: $level, in: 0...100, onEditingChanged: { editing in
                    dragging = editing
                    if !editing { store.setVolume(device, to: Int(level.rounded())) }
                })
                .disabled(!device.online || current == nil)
                Text(current == nil ? "–" : "\(Int(level.rounded()))")
                    .font(.caption.monospacedDigit())
                    .frame(width: 28, alignment: .trailing)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
        .opacity(device.online ? 1 : 0.5)
        .onAppear { level = Double(current ?? 0) }
        .onChange(of: current) { newValue in
            // Follow changes made by voice or the Alexa app, but not while you're dragging.
            if !dragging, let newValue { level = Double(newValue) }
        }
    }

    private func subtitle(_ np: NowPlaying?) -> String {
        if !device.online { return "Offline" }
        if let np, np.hasTrack {
            let parts = [np.title, np.line1].compactMap { $0 }.filter { !$0.isEmpty }
            return parts.joined(separator: " · ")
        }
        if device.isGroup { return "\(device.members.count) speakers" }
        return "Nothing playing"
    }

    @ViewBuilder private func artwork(_ np: NowPlaying?) -> some View {
        Group {
            if let url = np?.artURL {
                AsyncImage(url: url) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Color.primary.opacity(0.08)
                }
            } else {
                Image(systemName: device.isGroup ? "hifispeaker.2" : "hifispeaker")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.primary.opacity(0.06))
            }
        }
        .frame(width: 34, height: 34)
        .clipShape(RoundedRectangle(cornerRadius: 5))
    }

    private func transport(_ np: NowPlaying) -> some View {
        HStack(spacing: 2) {
            Button { store.previous(device) } label: { Image(systemName: "backward.fill") }
                .disabled(!np.canPrevious)
                .help("Previous")
            Button { store.playPause(device) } label: {
                Image(systemName: np.isPlaying ? "pause.fill" : "play.fill")
            }
            .help(np.isPlaying ? "Pause" : "Play")
            Button { store.next(device) } label: { Image(systemName: "forward.fill") }
                .disabled(!np.canNext)
                .help("Next")
        }
        .buttonStyle(.borderless)
    }
}

/// Type anything you'd say to Alexa, such as "play lo-fi beats", and pick where.
struct AskAlexaBar: View {
    @EnvironmentObject var store: EchoStore
    @State private var text = ""
    @State private var targetID = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                TextField("Song, artist or playlist, e.g. Power Trip on Spotify", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(send)
                Button(action: send) { Image(systemName: "paperplane.fill") }
                    .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty || target == nil)
            }
            Picker("On", selection: $targetID) {
                ForEach(store.allDevices) { Text($0.name).tag($0.id) }
            }
            .labelsHidden()
        }
        .onAppear {
            if target == nil { targetID = store.speakers.first?.id ?? store.groups.first?.id ?? "" }
        }
    }

    private var target: EchoDevice? {
        store.allDevices.first { $0.id == targetID } ?? store.speakers.first ?? store.groups.first
    }

    private func send() {
        guard let target else { return }
        store.ask(text, on: target)
        text = ""
    }
}
