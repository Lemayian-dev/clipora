<div align="center">

<img src="static/logo.png" alt="Clipora" width="96" height="96" />

# Clipora

**Everything you copy, beautifully organized.**

A fast, local-first, privacy-focused clipboard manager, built with
[Tauri](https://tauri.app) (Rust) + [SvelteKit](https://kit.svelte.dev) + SQLite.

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![Platforms](https://img.shields.io/badge/platforms-macOS%20%7C%20Windows%20%7C%20Linux-blue.svg)](#supported-platforms)
[![Built with Tauri](https://img.shields.io/badge/built%20with-Tauri%20v2-24C8DB.svg)](https://tauri.app)
[![Release](https://img.shields.io/github/v/release/Lemayian-dev/clipora?sort=semver)](https://github.com/Lemayian-dev/clipora/releases)

[Features](#features) · [Install](#install) · [Build from source](#build-from-source) · [Documentation](docs/README.md) · [Contributing](CONTRIBUTING.md)

</div>

---

## What is Clipora?

Clipora remembers what you copy so you can paste it again later — instantly, from the keyboard, and **without sending anything to the cloud**. Everything lives in a local SQLite database on your machine.

It captures text, images, and files, sorts clips into groups automatically, masks anything that looks like a secret, and ships a **paste stack** for pasting several items in sequence across apps — built for people who copy and paste for a living.

> Local-first by design: no account, no telemetry, no cloud sync. Your clipboard stays on your device.

## Features

**Capture.** Text, images, and file selections are all recorded, with a background listener light enough to stay idle until something actually changes. Pause capture from the header whenever you want a break — the choice persists across restarts.

**Organize itself.** A rule-based classifier sorts clips into groups — URLs, code, JSON, shell commands, secrets, and more — with a confidence score, so you don't have to file anything by hand. You can still make your own groups and pin the items you always come back to.

**Find anything fast.** Full-text search runs on a SQLite FTS5 index with a fuzzy re-ranker, and `group:<name>` plus type filters narrow it further. Keyboard-first throughout: arrow keys to move, Enter to copy, number keys for instant copy by position.

**Paste stack.** Queue up several clips and paste them out one-by-one, in order, into any app — handy for filling out a form or stitching together a command from a few saved pieces.

**Sensitive data stays sensitive.** Detected secrets, keys, and tokens are masked and encrypted at rest with AES-256-GCM, decrypted only when you choose to reveal or paste them.

**Snippets & transforms.** Save reusable snippets with variables (`{{date}}`, `{{clipboard}}`, …), and reach for "Copy as" to pretty/minify JSON, Base64 encode, URL encode, change case, or slugify on the way to the clipboard.

**Quick-access popup.** A global hotkey summons a lightweight picker over whatever app you're in, so you never have to switch windows to paste something from history.

**Everything else you'd expect.** Rebindable global shortcuts, light/dark/system themes, flexible history retention (clear on reboot, keep forever, or age/count limits — pinned and grouped items are always kept), JSON backup/restore, and update notices that link straight to the right installer.

See the full breakdown in **[docs/FEATURES.md](docs/FEATURES.md)**.

## Screenshots

**Main window** — full clipboard history with search, type filters (URLs, text, files) and groups.

![Main window with clipboard history](docs/assets/1.png)

**Quick popup** — summon a lightweight picker over any app with a global hotkey.

![Quick-access popup over the desktop](docs/assets/2.png)

**Paste Stack** — queue items from any app and paste them back in order.

![Paste Stack panel](docs/assets/4.png)

**Settings** — themes, secret auto-masking, history retention and rebindable global shortcuts.

![Settings window](docs/assets/3.png)

## Supported Platforms

| Platform | Status | Notes |
|----------|--------|-------|
| macOS    | ✅ | Needs Accessibility permission for direct paste |
| Windows  | ✅ | Requires WebView2 runtime |
| Linux    | ✅ | X11/Wayland via WebKitGTK |

## Install

Download the latest installer for your OS from the **[Releases page](https://github.com/Lemayian-dev/clipora/releases/latest)**.

| Platform | Artifacts |
|----------|-----------|
| macOS    | `.dmg`, `.app` |
| Windows  | `.msi`, `.exe` (NSIS) |
| Linux    | `.AppImage`, `.deb` |

### macOS Gatekeeper note (unsigned builds)

If macOS reports the app is "damaged", clear the quarantine attribute:

```bash
xattr -dr com.apple.quarantine "/Applications/Clipora.app"
codesign --force --deep --sign - "/Applications/Clipora.app"
open "/Applications/Clipora.app"
```

This is expected for binaries that aren't notarized with an Apple Developer account. See [docs/PRIVACY_AND_SECURITY.md](docs/PRIVACY_AND_SECURITY.md#distribution--signing).

### Windows SmartScreen note

If Windows shows **"Windows protected your PC"**, click **More info** →
**Run anyway**. Clipora is open source, so you can review every line before
installing.

> Released builds are not yet code-signed on Windows for this fork — see
> **[Code Signing Policy](docs/CODE_SIGNING_POLICY.md)** for what that document
> covers and what's still pending.

## Keyboard shortcuts (defaults)

| Action | macOS | Windows / Linux |
|--------|-------|-----------------|
| Open quick popup | `⌥V` | `Alt+V` |
| Copy selection to stack (any app) | `⌘⇧C` | `Ctrl+Shift+C` |
| Paste next item from stack | `⌥⇧V` | `Alt+Shift+V` |
| Quick copy by position | `⌘1–9` | `Ctrl+1–9` |
| Pin / unpin | `⌘P` | `Ctrl+P` |
| Add to group | `⌘C` | `Ctrl+C` |
| Add selected item to stack | `⌘S` | `Ctrl+S` |

Global shortcuts are **rebindable** in Settings. Full reference: **[docs/SHORTCUTS.md](docs/SHORTCUTS.md)**.

## Build from source

### Prerequisites

- [Rust toolchain](https://www.rust-lang.org/tools/install) (stable)
- [Node.js](https://nodejs.org/) (LTS)
- Platform dependencies:
  - **macOS:** Xcode Command Line Tools
  - **Windows:** WebView2 Runtime + MSVC build tools
  - **Linux:** `libgtk-3-dev`, `libwebkit2gtk-4.1-dev`, `libayatana-appindicator3-dev`, `librsvg2-dev`, `patchelf`

### Run in development

```bash
git clone https://github.com/Lemayian-dev/clipora.git
cd clipora
npm install
npm run tauri dev
```

### Production build

```bash
npm run tauri build
```

More detail in **[docs/DEVELOPMENT.md](docs/DEVELOPMENT.md)** and **[docs/BUILD_AND_RELEASE.md](docs/BUILD_AND_RELEASE.md)**.

## Documentation

| Guide | Description |
|-------|-------------|
| [Overview](docs/README.md) | Documentation index |
| [Features](docs/FEATURES.md) | Everything Clipora can do |
| [Architecture](docs/ARCHITECTURE.md) | How the app is built |
| [Configuration](docs/CONFIGURATION.md) | Settings, retention, storage |
| [Shortcuts](docs/SHORTCUTS.md) | All keyboard shortcuts |
| [Development](docs/DEVELOPMENT.md) | Local dev & project layout |
| [Build & Release](docs/BUILD_AND_RELEASE.md) | Building & publishing |
| [Privacy & Security](docs/PRIVACY_AND_SECURITY.md) | Data, encryption, signing |
| [Code Signing Policy](docs/CODE_SIGNING_POLICY.md) | Who signs releases, and how to verify |
| [FAQ](docs/FAQ.md) | Common questions |
| [Roadmap](docs/ROADMAP.md) | What's planned |

## Tech stack

- **Frontend:** SvelteKit (SPA) + Tailwind CSS
- **Backend:** Rust + Tauri v2
- **Storage:** SQLite (WAL) via `rusqlite`, with a content-addressed blob store for images

## Versioning

Update the version across `package.json`, `tauri.conf.json`, and `Cargo.toml`:

```bash
npm run version-up <new_version>   # e.g. npm run version-up 2.1.1
```

Clipora follows [Semantic Versioning](https://semver.org). Notable changes are recorded in [CHANGELOG.md](CHANGELOG.md).

## Contributing

Contributions are welcome! Please read **[CONTRIBUTING.md](CONTRIBUTING.md)** and our **[Code of Conduct](CODE_OF_CONDUCT.md)** before opening a PR. Found a security issue? See **[SECURITY.md](SECURITY.md)**.

## Links

- Releases: <https://github.com/Lemayian-dev/clipora/releases>
- Source: <https://github.com/Lemayian-dev/clipora>

## Credits

Clipora is a rebrand and continuation of **Ortu**, originally created by
[Abhijith P Subash](https://abhijithpsubash.com). The project's origin story is
preserved in [docs/FOUNDER_STORY.md](docs/FOUNDER_STORY.md).

Maintained by [Lemayian-dev](https://isaaclemayian.com).

## License

[MIT](LICENSE) © 2025–2026 Abhijith P Subash, © 2026 Lemayian-dev
