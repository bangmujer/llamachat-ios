# Changelog

All notable changes to LlamaChat are documented here. The format is
based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [0.1.0] — 2026-11-25

First public development version. The app is built in phases; each
phase stopped for review before the next started (see
[ARCHITECTURE.md](ARCHITECTURE.md) for the phase history).

### Added

- Local LLM chat on iOS: llama.cpp `v1.0.0` as `llama.xcframework`
  (arm64 device, Metal acceleration), streaming generation with stop
- GGUF model support with a memory guard (vocab-only probe, KV-cache
  estimate, safe-load limit per device)
- Model Manager with a curated catalog of 15 GGUF models and a
  parallel segmented downloader (background session, per-segment retry,
  byte-accurate resume, Live Activity progress)
- Files import for `.gguf` models with GGUF magic validation
- Multi-conversation library persisted with SwiftData
- Token counter, context bar, Markdown rendering, regenerate / edit /
  copy, dark mode, haptics
- Agent mode with 9 tools (7 on-device: time, device info, calendar,
  reminders, contacts, Shortcuts; 2 web: search, fetch), two-step
  tool-call orchestration, confirmation for write / external actions
- Attachments: on-device Vision OCR for images, text / PDF extraction,
  `.zip` archive reading
- Voice notes (record, transcribe, play back), read-aloud answers,
  turn-based voice mode
- Per-model system prompt, sampling settings, and chat-template
  auto-detection with override
- Unsigned IPA builds via GitHub Actions with a rolling `latest`
  release (install with TrollStore)

[0.1.0]: https://github.com/bangmujer/llamachat-ios/releases/tag/latest
