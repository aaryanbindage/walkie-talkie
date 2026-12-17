import SwiftUI
import AVFoundation
import CryptoKit
import WatchKit
import Combine

// MARK: - App

@main
struct WalkieTalkieApp: App {
    @StateObject private var radio = Radio()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(radio)
        }
    }
}

// MARK: - Haptics

enum Haptic {
    static func play(_ type: WKHapticType) {
        WKInterfaceDevice.current().play(type)
    }
}

// MARK: - Channel

/// A "channel" is just a name both people type in, like a CB radio channel or the old Walkie-Talkie
/// app's Friends list. There's no account and no pairing handshake: anyone who knows (or guesses) the
/// channel name can hear it, exactly as realistic as a real walkie-talkie. Pick something unique if you
/// want it private — "kitchen" is a bad channel name, "kitchen-7f2a" is a fine one.
enum Channel {
    /// Deterministic 32-byte key, derived with HKDF so the channel name itself is never sent anywhere.
    static func key(for name: String) -> SymmetricKey {
        let salt = "io.github.aaryanbindage.walkietalkie.v1".data(using: .utf8)!
        let seed = SymmetricKey(data: SHA256.hash(data: Data(name.utf8)))
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: seed, salt: salt, info: Data("key".utf8), outputByteCount: 32)
    }

    /// The relay topic is a one-way hash of the channel name: the relay operator never sees the name,
    /// and can't link two channels even if they share a prefix.
    static func topic(for name: String) -> String {
        let digest = SHA256.hash(data: Data(("io.github.aaryanbindage.walkietalkie.topic.v1:" + name).utf8))
        return "wt-" + digest.compactMap { String(format: "%02x", $0) }.joined().prefix(32)
    }
}

// MARK: - Relay (ntfy.sh, like Hand-Off; no account needed)

enum Relay {
    static let base = "https://ntfy.sh"

    static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 60 // a held-down clip can run a while
        config.waitsForConnectivity = true
        return URLSession(configuration: config)
    }()

    struct Refused: Error {}
    struct DailyLimit: Error {}

    /// Seals the clip with AES-GCM and publishes it to the channel's topic as a file attachment
    /// (ntfy treats bodies over ~4 KB as attachments automatically; a few seconds of AAC audio
    /// almost always is). Returns once the relay has accepted it.
    static func send(_ clip: Data, key: SymmetricKey, topic: String) async throws {
        guard let sealed = try AES.GCM.seal(clip, using: key).combined else { throw Refused() }
        var req = URLRequest(url: URL(string: "\(base)/\(topic)")!, timeoutInterval: 30)
        req.httpMethod = "PUT"
        req.setValue("talk.bin", forHTTPHeaderField: "X-Filename")
        req.setValue("no", forHTTPHeaderField: "X-Cache")
        req.httpBody = sealed
        let (data, res) = try await session.data(for: req)
        let code = (res as? HTTPURLResponse)?.statusCode ?? 0
        if code == 429, String(decoding: data, as: UTF8.self).contains("42908") { throw DailyLimit() }
        if code == 413 { throw Refused() }
        guard code == 200 else { throw Refused() }
    }

    struct Event: Decodable {
        let id: String
        let time: Int
        var attachment: Attachment?
    }
    struct Attachment: Decodable {
        let url: String
    }

    /// Polls for messages newer than `since` on the channel. A short interval keeps this feeling
    /// close to live without holding a long-lived connection open on watch hardware.
    static func poll(topic: String, since: Int) async throws -> [Event] {
        let url = URL(string: "\(base)/\(topic)/json?poll=1&since=\(since)")!
        let (data, res) = try await session.data(for: URLRequest(url: url, timeoutInterval: 15))
        guard (res as? HTTPURLResponse)?.statusCode == 200 else { return [] }
        return String(decoding: data, as: UTF8.self)
            .split(separator: "\n")
            .compactMap { try? JSONDecoder().decode(Event.self, from: Data($0.utf8)) }
            .filter { $0.attachment != nil }
    }

    static func download(_ urlString: String) async throws -> Data {
        guard let url = URL(string: urlString) else { throw Refused() }
        let (data, _) = try await session.data(from: url)
        return data
    }
}

// MARK: - Radio (the app's one piece of state)

@MainActor
final class Radio: NSObject, ObservableObject {
    @Published var channelName: String {
        didSet { UserDefaults.standard.set(channelName, forKey: "channel") }
    }
    @Published var isTransmitting = false
    @Published var isReceiving = false
    @Published var lastError: String?
    /// "now" while you're still inside the ~1s grace window after releasing Talk, so the UI doesn't
    /// flicker back to idle while the clip is still uploading.
    @Published var isSending = false

    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?
    private var pollTask: Task<Void, Never>?
    private var since = Int(Date().timeIntervalSince1970)
    private var clipURL: URL { FileManager.default.temporaryDirectory.appendingPathComponent("talk.m4a") }

    override init() {
        channelName = UserDefaults.standard.string(forKey: "channel") ?? ""
        super.init()
        configureSession()
        startListening()
    }

    private func configureSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP])
        try? session.setActive(true)
    }

    // MARK: Transmit

    func startTalking() {
        guard !channelName.isEmpty, !isTransmitting else { return }
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
        ]
        do {
            recorder = try AVAudioRecorder(url: clipURL, settings: settings)
            recorder?.record()
            isTransmitting = true
            Haptic.play(.start)
        } catch {
            lastError = "Couldn't start the mic."
        }
    }

    func stopTalking() {
        guard isTransmitting else { return }
        recorder?.stop()
        isTransmitting = false
        isSending = true
        Haptic.play(.stop)
        let topic = Channel.topic(for: channelName)
        let key = Channel.key(for: channelName)
        let url = clipURL
        Task {
            defer { Task { @MainActor in self.isSending = false } }
            guard let clip = try? Data(contentsOf: url), clip.count > 300 else { return } // skip silence/taps
            do {
                try await Relay.send(clip, key: key, topic: topic)
            } catch is Relay.DailyLimit {
                await MainActor.run { self.lastError = "Relay is out of messages for today." }
            } catch {
                await MainActor.run { self.lastError = "Couldn't send. Check your connection." }
            }
        }
    }

    // MARK: Receive

    func changeChannel(to name: String) {
        channelName = name
        since = Int(Date().timeIntervalSince1970)
        startListening()
    }

    private func startListening() {
        pollTask?.cancel()
        guard !channelName.isEmpty else { return }
        let topic = Channel.topic(for: channelName)
        let key = Channel.key(for: channelName)
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.checkOnce(topic: topic, key: key)
                try? await Task.sleep(nanoseconds: 2_000_000_000) // 2s: close to live, kind to the battery
            }
        }
    }

    private func checkOnce(topic: String, key: SymmetricKey) async {
        guard let events = try? await Relay.poll(topic: topic, since: since) else { return }
        for event in events {
            since = max(since, event.time)
            guard let attachment = event.attachment,
                  let sealed = try? await Relay.download(attachment.url),
                  let box = try? AES.GCM.SealedBox(combined: sealed),
                  let plain = try? AES.GCM.open(box, using: key) else { continue }
            await MainActor.run { self.play(plain) }
        }
    }

    private func play(_ clip: Data) {
        guard !isTransmitting else { return } // half-duplex, like a real radio: don't talk over it
        do {
            try clip.write(to: clipURL.deletingLastPathComponent().appendingPathComponent("heard.m4a"))
            player = try AVAudioPlayer(contentsOf: clipURL.deletingLastPathComponent().appendingPathComponent("heard.m4a"))
            player?.delegate = self
            isReceiving = true
            Haptic.play(.notification)
            player?.play()
        } catch {
            isReceiving = false
        }
    }
}

extension Radio: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.isReceiving = false }
    }
}

// MARK: - Views

struct ContentView: View {
    @EnvironmentObject private var radio: Radio
    @State private var showingChannelPicker = false

    var body: some View {
        if radio.channelName.isEmpty {
            ChannelPickerView(name: "") { radio.changeChannel(to: $0) }
        } else {
            TalkView()
                .sheet(isPresented: $showingChannelPicker) {
                    ChannelPickerView(name: radio.channelName) {
                        radio.changeChannel(to: $0)
                        showingChannelPicker = false
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { showingChannelPicker = true } label: {
                            Image(systemName: "antenna.radiowaves.left.and.right")
                        }
                    }
                }
        }
    }
}

struct TalkView: View {
    @EnvironmentObject private var radio: Radio

    private var statusText: String {
        if radio.isTransmitting { return "Talking…" }
        if radio.isSending { return "Sending…" }
        if radio.isReceiving { return "Receiving…" }
        return "Listening on \(radio.channelName)"
    }

    private var buttonColor: Color {
        if radio.isTransmitting { return .red }
        if radio.isReceiving { return .green }
        return .accentColor
    }

    var body: some View {
        VStack(spacing: 8) {
            Text(radio.channelName)
                .font(.headline)
                .lineLimit(1)
            Text(statusText)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .animation(.default, value: statusText)

            Spacer(minLength: 4)

            Circle()
                .fill(buttonColor.opacity(0.9))
                .overlay(
                    Image(systemName: radio.isTransmitting ? "mic.fill" : "mic")
                        .font(.system(size: 34))
                        .foregroundStyle(.white)
                )
                .frame(width: 110, height: 110)
                .scaleEffect(radio.isTransmitting ? 1.06 : 1.0)
                .animation(.easeOut(duration: 0.15), value: radio.isTransmitting)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in radio.startTalking() }
                        .onEnded { _ in radio.stopTalking() }
                )
                .disabled(radio.isReceiving)

            Text("Hold to talk")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.top, 4)
        .alert("Walkie-Talkie", isPresented: Binding(
            get: { radio.lastError != nil },
            set: { if !$0 { radio.lastError = nil } }
        ), presenting: radio.lastError) { _ in
            Button("OK") { radio.lastError = nil }
        } message: { message in
            Text(message)
        }
    }
}

struct ChannelPickerView: View {
    @State var name: String
    let onJoin: (String) -> Void

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "antenna.radiowaves.left.and.right")
                .font(.title2)
                .foregroundStyle(.accent)
            Text("Channel")
                .font(.headline)
            Text("Everyone who types the same channel name hears each other — like a CB channel. Pick something only your group would guess.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            TextFieldLink(prompt: Text("Channel name")) {
                Text(name.isEmpty ? "Enter a channel…" : name)
                    .foregroundStyle(name.isEmpty ? .secondary : .primary)
            } onSubmit: { typed in
                name = typed
            }

            Button("Join") { onJoin(name.trimmingCharacters(in: .whitespacesAndNewlines)) }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 4)
    }
}
