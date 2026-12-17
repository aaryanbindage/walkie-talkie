# Walkie-Talkie

A standalone watchOS replacement for Apple's **Walkie-Talkie** app, removed in watchOS 27. No iPhone needed, no account, no pairing handshake: pick a **channel** name (like a CB radio channel), and everyone who types the same name hears each other. Hold the mic button, talk, let go — your clip plays automatically on every other watch listening on that channel.

```
Watch A (hold Talk) ──AES-GCM──▶ ntfy.sh topic ──▶ Watch B (auto-plays)
```

## How it's different from pairing-based tools

Apple's original Walkie-Talkie needed a FaceTime-style invite accepted by both sides. This app skips that: a **channel** is just a string both people agree on out of band (text each other "channel: kitchen-7f2a" once). The app never sends the channel name anywhere — it's hashed locally into:

- an **AES-256 key** (HKDF-SHA256), so only people who know the name can decrypt what's sent, and
- a **relay topic**, so the relay operator never sees the channel name either.

That also means privacy here is exactly as good as a real walkie-talkie: anyone who knows or guesses your channel name can listen in. Pick something your group wouldn't guess, the same way you wouldn't broadcast your actual name as your CB handle.

## How it works

- **Relay**: [ntfy.sh](https://ntfy.sh), the same free, no-account relay [Hand-Off](https://github.com/maxvbuda/handoff) uses. No server to run yourself.
- **Transmit**: hold the mic button → records AAC audio → on release, encrypts and uploads it as a file attachment to the channel's topic.
- **Receive**: while the app is open, it polls the topic every 2 seconds, downloads and decrypts any new clip, and plays it immediately with a haptic buzz — half-duplex, like a real radio: it won't play something in while you're holding Talk.
- **Keep it open**: like leaving a real walkie-talkie switched on, you need the app open on your watch face to receive. It doesn't hold a persistent connection in the background (watchOS doesn't allow that for a third-party app without special entitlements), so this is closer to "walkie-talkie" than "phone call" — a clip typically arrives within a couple of seconds of being sent, not instantly mid-sentence.

## Build and install

Requirements: watchOS 26+, a Mac with Xcode 16+.

```sh
brew install xcodegen
cd watch
xcodegen generate
open WalkieTalkie.xcodeproj
```

Pick your watch (or a simulator) as the run destination and press Run. A free Apple ID works; the app expires after 7 days and needs re-running from Xcode. Put `DEVELOPMENT_TEAM` and your own `WATCH_BUNDLE_ID` in a git-ignored `watch/Local.xcconfig` to sign with your own team.

## Tests

CI (`.github/workflows/watch.yml`) generates the project, builds it for the watchOS simulator, runs the unit tests (channel → key/topic derivation), installs and launches the app, and takes a screenshot.

## Privacy

- Audio is end-to-end encrypted (AES-256-GCM) with a key derived from your channel name; the relay only ever sees ciphertext.
- The channel name itself never leaves the watch — only its hash (the topic) does.
- ntfy.sh keeps attachments for a few hours and has daily message limits per internet connection; if you hit them, the app tells you to wait.
- There's no account, no analytics, and nothing stored beyond the current channel name (in `UserDefaults`, on-device).

## License

MIT
