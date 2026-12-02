# LearnHarness for iPad

A native iPad client for [LearnHarness](https://github.com/amosblomqvist/learnharness). It shows
the LearnHarness app running on your Mac, live: the same window, sessions, knowledge graph, keys and
settings. Start a lesson on the Mac and continue it on the iPad.

LearnHarness is a Next.js + Node app (agent runs, background workers, filesystem storage, native
PDF/SVG rendering). iPadOS can't run that, so the app keeps running on your Mac and this iPad app
displays it. The design follows T3 Code's remote access: a small host service on the Mac, pairing
with a code or QR code, and automatic reconnection.

```
iPad app (SwiftUI + WKWebView)                       Mac
┌──────────────────────────────┐   TLS, pinned cert  ┌──────────────────────────────────┐
│ LearnHarness web UI          │   + pairing token   │ bridge (background, port 47300)  │
│   ↕ http://127.0.0.1:47301   │ ──────────────────▶ │   ↕                              │
│ loopback tunnel (in the app) │                     │ LearnHarness.app, unmodified,    │
│ window.lh bridge: uploads,   │                     │ on its own loopback port         │
│ folders, theme, downloads    │                     │                                  │
└──────────────────────────────┘                     └──────────────────────────────────┘
```

> **This repository contains only the iPad app.** It needs a companion bridge running on the Mac,
> which isn't included here. The protocol is described below.

## Build and run

1. Set your signing team once. It stays on your machine; git ignores it:
   ```sh
   cp ios/Signing.local.xcconfig.example ios/Signing.local.xcconfig   # then set DEVELOPMENT_TEAM in it
   ```
2. Open `ios/LearnHarness.xcodeproj` in Xcode and run on an iPad with iPadOS 17 or later.

Pair in one of two ways:
- **Scan QR Code** in the app, pointed at the pairing QR code your Mac shows (or scan it with the
  Camera app and tap the banner).
- **Pick** the Mac under *Macs nearby* (or enter its address) and type its pairing code.

Allow *Local Network* access, and *Camera* access if you scan, when iPadOS asks.

## What the app does

The web UI and server are the Mac app's own. The iPad app supplies the parts the desktop shell
normally provides:

- **Attachments.** The paperclip *Files* option (Photos, Camera, Files) and drag-and-drop copy
  files to an uploads folder on the Mac. LearnHarness then attaches their Mac paths, as it does on
  the desktop. *Folder* copies a whole folder.
- **Dictation.** The page is served from `127.0.0.1`, a secure context, so the microphone and
  audio worklets work.
- **Theme.** The native chrome follows the LearnHarness theme.
- **Downloads** (SVGs, exports) open the share sheet.
- **External links** open in Safari.
- **Mac app closed?** The iPad shows *LearnHarness isn't open* with an **Open on Mac** button. It
  switches back on its own once the app is running again, including after a quit, restart or update.
- **Connection menu.** Swipe down from the top for the iPad menu bar, or press ⇧⌘K or ⇧⌘R to
  reload, reconnect or unpair.

Limits: the Mac must be on, awake, logged in and on the same network. File paths you type refer to
the Mac's disk.

## Bridge protocol

The iPad finds the Mac over Bonjour (`_lharness._tcp`) or at a saved address. It opens TLS 1.3
connections and pins the Mac's self-signed certificate. Each connection starts with one line:

```
LH1 <token> <command> [args]\n
  PING                         → OK <b64 name> <version> <ready 0|1> <state> <mode>
                                 state: ready | starting | app-closed
  TUNNEL                       → OK, then raw HTTP bytes are relayed to LearnHarness
  LAUNCH                       → opens the LearnHarness app on the Mac → OK
  PUT <batch> <b64 path> <n>   → n raw bytes follow, saved in the uploads folder → OK <b64 abs path>
  MKDIR <batch> <b64 path>     → creates a folder in the uploads folder → OK <b64 abs path>
```

The pairing code is 20 Crockford base32 characters: a 12-character token, then the first 8
characters of the certificate's SHA-256 fingerprint. A typed code therefore also authenticates the
Mac. The QR link (`lharness://pair?...&code=…&fp=<sha256 hex>`) carries the full fingerprint.

## Security

- The tunnel inside the app binds to `127.0.0.1` only, and each WebKit connection becomes its own
  authenticated TLS session to the Mac.
- The paired Mac's certificate is pinned, and the pairing lives in the iPad's Keychain
  (this device only).
- Only the LearnHarness page may use the native bridge (uploads, folders, microphone).

## Layout

```
ios/Signing.xcconfig     signing settings; includes your git-ignored Signing.local.xcconfig
ios/LearnHarness/
  Bridge/                pairing, TLS connections, loopback tunnel, Bonjour browsing
  Web/                   WKWebView host and the injected window.lh bridge script
  Views/                 pairing (with QR scanner), connection states, settings
```

## Credits

All of the learning experience is [**LearnHarness**](https://github.com/amosblomqvist/learnharness)
by Eero Alvar ([@amosblomqvist](https://github.com/amosblomqvist)) and its contributors: the lessons, practice, knowledge graph, plugins and the
entire web UI this app displays. This project is an independent iPad client. It is not affiliated
with or endorsed by LearnHarness, contains none of its code, and shows the official app unmodified
from your own Mac. The app icon is LearnHarness's own. LearnHarness is licensed under AGPL-3.0; see its repository for details.

Pairing and connection design inspired by [T3 Code](https://github.com/pingdotgg/t3code).
