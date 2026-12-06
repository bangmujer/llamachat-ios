<div align="center">

<img src="Sources/Assets.xcassets/AppIcon.appiconset/icon-1024.png" alt="LlamaChat app icon" width="128">

# LlamaChat

**A local LLM chat app for iOS. No accounts, no servers, no API keys — the model runs on your iPhone.**

[![iOS 17.0+](https://img.shields.io/badge/iOS-17.0%2B-lightgrey)](https://github.com/bangmujer/llamachat-ios)
[![Swift 5.9](https://img.shields.io/badge/Swift-5.9-orange)](https://github.com/bangmujer/llamachat-ios)

</div>

## Overview

LlamaChat is a native SwiftUI chat app that runs a large language model entirely on-device using [llama.cpp](https://github.com/ggml-org/llama.cpp). Inference uses Metal for GPU acceleration, and chats work fully offline once a model is downloaded.

Models are GGUF files. The app ships a curated catalog of 15 models (Qwen3, Llama 3.2, Gemma 3, Dolphin, SmolLM3, DeepSeek R1 Distill) with a parallel segmented downloader, or you can import your own `.gguf` file from the Files app. Before loading, the engine reads the model's metadata and refuses to load if the estimated memory does not fit the device.

LlamaChat is built for people who want a private AI chat on iOS: everything — inference, attachments, voice notes — is processed on the device. An optional agent mode lets the model use on-device tools (calendar, reminders, contacts, Shortcuts) and web search, always with confirmation for actions that write or leave the device.

## Screenshots

No screenshots are bundled in this repository yet. The screens to capture are listed in [docs/SCREENSHOTS.md](docs/SCREENSHOTS.md) (chat, Model Manager, Settings, voice mode).

## Features

### Chat

- Streaming responses with stop, regenerate, edit, and copy
- Multi-turn conversations with per-message Markdown rendering (tables, code blocks, collapsible long messages)
- Token counter and context bar, with a clear message when the context is full
- Per-model system prompt and sampling settings; chat-template auto-detection with per-model override
- Multi-conversation library persisted with SwiftData; restore the last conversation
- Dark mode (system, light, or dark), haptics

### Local inference

- llama.cpp `v1.0.0`, built as `llama.xcframework` for `iphoneos` (arm64 devices, no simulator)
- Metal GPU acceleration (`GGML_METAL=ON`)
- Memory guard: vocab-only metadata probe, KV-cache estimate, and a safe-load limit per device (see [ARCHITECTURE.md](ARCHITECTURE.md))
- `/no_think` switch for Qwen3-style models to skip the reasoning block

### Models

- Curated catalog of 15 GGUF models from Hugging Face, with usage notes
- Parallel segmented downloader: 1–60 connections, up to 2 files at once, per-segment retry, byte-accurate resume, background session so downloads continue while the app is in the background
- Live Activity download progress (Dynamic Island and Lock Screen)
- Import any `.gguf` file from Files; the app validates the GGUF magic before copying

### Agent mode

- On-device tools: current time, device info, calendar events, create calendar event, create reminder, search contacts, run Shortcut
- Web tools (off by default): web search and fetch page content
- Two-step tool-call orchestration; write and external actions always ask for confirmation
- A master Agent Mode switch — off, the model answers directly with no tool step

### Attachments and voice

- Image attachments with on-device OCR (Vision), text and PDF extraction, `.zip` archives (text and source files read as prompt context)
- Voice notes: record, transcribe with iOS speech recognition, play back
- Read-aloud answers (text-to-speech) and a turn-based voice mode (record → auto-send → spoken reply)

## Platform Compatibility

| Platform | Minimum | Notes |
| --- | --- | --- |
| iPhone | iOS 17.0 | arm64 device; SwiftData requires iOS 17+ |
| iPad | iOS 17.0 | Same build (`TARGETED_DEVICE_FAMILY: 1,2`); phone-first UI |
| Simulator | — | Not supported; the xcframework is built for `iphoneos` only |

## Installation

1. Open the [releases page](https://github.com/bangmujer/llamachat-ios/releases) and download the IPA from the latest build.
2. Install the unsigned IPA with TrollStore.
3. Open LlamaChat, go to Model Manager, and download a model from the catalog (or import a `.gguf` file from Files).

No account or sign-in is required. The first model download needs internet; chatting afterwards is fully offline.

## Development

Prerequisites: Xcode (see the workflow for the version used in CI), CMake, and XcodeGen. The Xcode project is generated from `project.yml` — do not edit the generated `.xcodeproj` (it is not committed).

```sh
brew install cmake xcodegen
./scripts/build-xcframework.sh   # clones llama.cpp v1.0.0, builds ios-device, copies to ThirdParty/
xcodegen generate
xcodebuild -project LlamaChat.xcodeproj -scheme LlamaChat -configuration Release -sdk iphoneos build CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=""
```

The `llama.xcframework` and `.gguf` model files are git-ignored and never committed. Full build instructions, the Xcode configuration table, and the llama.cpp pin notes are in [BUILDING.md](BUILDING.md). Engine design and memory model are in [ARCHITECTURE.md](ARCHITECTURE.md).

## Privacy & Security

See [PRIVACY.md](PRIVACY.md) for the full statement. In short:

- Inference runs on-device; chats, models, and attachments never leave the phone.
- No accounts, no analytics, no telemetry.
- Network is used only for model downloads (URLs you enter or the catalog) and, if you enable it, web search.
- Web search is off by default. Without a key it falls back to DuckDuckGo and Wikipedia; with your own Google Programmable Search key and Search Engine ID (stored in Keychain) it uses Google.
- Calendar, reminders, contacts, microphone, and speech recognition are requested only when you use the agent or voice features that need them.

## Documentation

- [BUILDING.md](BUILDING.md) — building the app and the llama.cpp xcframework
- [ARCHITECTURE.md](ARCHITECTURE.md) — engine design, memory guard, and phase history
- [PRIVACY.md](PRIVACY.md) — data handling and permissions
- [CHANGELOG.md](CHANGELOG.md) — version history
- [docs/SCREENSHOTS.md](docs/SCREENSHOTS.md) — screenshots to capture

## License

No license file is present in this repository yet. All rights reserved until a license is added — see [CHANGELOG.md](CHANGELOG.md) for the current version (0.1.0).

---

Maintained by Bang Mujer — MJR LABS.
