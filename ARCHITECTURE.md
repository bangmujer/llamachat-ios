# Architecture

Technical design notes for LlamaChat. The user-facing overview is in
[README.md](README.md); build instructions are in [BUILDING.md](BUILDING.md).

## Engine

All llama.cpp state lives in `LlamaEngine`, a Swift actor
(`Sources/Core/LlamaEngine.swift`, generation loop in
`LlamaEngine+Generation.swift`). No C pointer ever escapes the actor:
views and view models communicate with it through
`AsyncStream<GenerationEvent>`.

Key decisions:

1. **Actor, not manual DispatchQueue.** All C state lives in
   `LlamaEngine`. The view model and views never hold pointers.
2. **Vocab-only probe before estimating.** Layer counts are unknown
   until metadata is read; guessing them from the file name is a bug.
3. **Batches are built from `llama_batch_init` and filled per chunk.**
   Prefill is chunked to at most 512 tokens (or the actual `n_batch`,
   whichever is smaller) so cancellation can interrupt long prompts.
   Position (`pos`) is tracked manually (`nPast`) — do not rely on
   automatic positions when a batch is partially filled.
4. **`llama_sampler_sample` already accepts.** Do not call
   `llama_sampler_accept` again; the repeat penalty would count the
   same token twice.
5. **Incremental detokenization with a byte buffer.** Pieces per token
   from `llama_token_to_piece` are accumulated; only a valid UTF-8
   prefix is emitted. Multi-byte characters split across tokens are
   held, not rendered as `�`.
6. **Context overflow stops with a message, it does not truncate
   silently.** A prompt exceeding `n_ctx` is rejected before decoding;
   a decode that runs out of KV slots (`llama_decode` returning 1)
   ends the stream with `.done(.contextOverflow)`. Context shift does
   not exist yet.
7. **Cancellation is not an error.** Stop produces
   `.done(.cancelled)`, not `.failed`. `AppError.cancelled` is only for
   cancellation during load.
8. **Templates are not parsed as Jinja in Swift.**
   `llama_chat_apply_template` in v1.0.0 "does not use a jinja parser"
   and only supports certain built-in templates, so `.auto` detects the
   template family from distinctive markers in the model's template
   metadata (`ChatTemplate.detect`) and renders with a Swift string
   builder. Users can override per model in Settings.

## Memory — how the engine decides whether a load is allowed

Before a full load, the engine runs a `vocab_only` probe to read
metadata, then computes:

```
KV     = n_ctx * n_layer * n_head_kv * (n_embd / n_head) * 2 (K+V) * 2 bytes (f16)
total  = GGUF file size + KV + 300 MB overhead
```

It refuses to load (`AppError.outOfMemory`, message in Indonesian)
when `total > available memory (os_proc_available_memory())` OR
`total > safe limit`: 3.8 GB on devices with ≤ 6 GB RAM (relaxed with
user approval 2026-11-25 for Qwen3-4B Q4_K_M; previously 2.6 GB),
3.5 GB on 8 GB devices. These numbers are logged to the console at
load time so they can be audited.

Illustrative example (not hardcoded; real numbers come from the
model): n_layer=36, n_head_kv=2, head_dim=128 → KV at 2048 context ≈
72 MB, KV at 4096 context ≈ 144 MB. A 3B Q4_K_M file is about 1.9 GB
+ 300 MB overhead, for a total around 2.3 GB — which is why the
default `n_ctx` on ≤ 6 GB devices (including iPhone 15, 6 GB) is
**2048**, not 4096. Raise it to 4096 per model only if the memory
guard allows it on your device.

On an iOS memory warning the app calls `handleMemoryWarning()`, which
clears the KV cache (`llama_memory_clear`). A generation in progress
still has to be stopped through its Task cancellation.

## Model downloads

`ModelDownloader` (`Sources/Core/ModelDownloader.swift`) downloads
GGUF files in parallel segments over a background `URLSession`, so
transfers continue while the app is in the background. Verified
parameters in code: up to 60 connections, at most 2 files at once, up
to 3 retries per failed segment, byte-accurate resume (pausing never
loses received bytes). A Live Activity (`LiveActivity/`) shows download
progress on the Dynamic Island and Lock Screen; on an unsigned /
TrollStore install the extension loading still needs on-device
verification. The Model Manager also shows a temporary diagnostics
panel (per-segment speed, negotiated HTTP protocol, HTTP status, TTFB,
retry/error counts) used to investigate download-speed differences —
it is a diagnostic aid, not a user feature.

## Agent tools

`ToolDefinitions` / `ToolExecutor` (`Sources/Core/`) implement nine
tools: current time, device info, calendar events, create calendar
event, create reminder, search contacts, run Shortcut, web search, and
web fetch. Tool calls are orchestrated in two steps, and write /
external tools always ask for confirmation first. The master Agent
Mode switch (Settings) disables the tool-decision step entirely —
with it off, the model answers directly. See [PRIVACY.md](PRIVACY.md)
for what each tool can access.

Web search is off by default. With a user-supplied Google Programmable
Search API key + Search Engine ID (stored in Keychain) it uses Google;
without a key it falls back to DuckDuckGo (two endpoints, three markup
patterns) and Wikipedia. The fallback scrapers depend on the search
engines' page markup and can break or be blocked without warning.

## Attachments and voice

- `AttachmentProcessor`: image OCR via Vision (`VNRecognizeTextRequest`,
  Indonesian + English), text and PDF content extraction, `.zip`
  archives read with ZIPFoundation (stored + deflate entries; text and
  source files are read as prompt context). All processing is on-device.
- `VoiceRecorder`: microphone recording with `AVAudioRecorder`,
  transcription with `SFSpeechRecognizer`.
- `SpeechReader`: read-aloud answers with `AVSpeechSynthesizer`
  (Indonesian voice, English fallback).

## Phase history

- **Phase A (done):** project + xcframework + `LlamaEngine` + a test
  harness. The harness was removed in Phase B; the engine is unchanged
  except for two compile fixes from CI run #1 logs.
- **Phase B (done):** ChatView + streaming (~20 fps throttle) + stop +
  system prompt (UserDefaults, applies to the next answer).
  Multi-turn = re-render the whole history each turn, because the
  engine clears the KV cache after every generation.
- **Phase C (done):** Settings (per-model sampling parameters in
  UserDefaults, template picker with auto-detect from model metadata,
  system prompt), Model Manager (list + sizes, delete, Files import,
  background URLSession download with progress/resume/size
  verification — only from user-entered URLs, HTTPS only). Fixes
  2026-11-26: the GGUF document type is declared in Info.plist
  (`org.ggml.gguf`, conforms to `public.data`) so Files offers "Open
  in LlamaChat" and the picker does not disable `.gguf` files; import
  validates the GGUF magic and deletes non-GGUF copies. Later the same
  day: the picker uses only `.data`, because custom `.gguf` UTI
  matching in the picker is unreliable; Settings shows the installed
  build's `.gguf` support status for diagnosis.
- **Phase D (done):** SwiftData persistence + multi-conversation
  (`Conversation` / `StoredMessage` models, conversation list in the
  ChatView sheet, restore last conversation, delete conversation;
  saved at discrete points, not per token flush).
- **Phase 2 + Agent (done):** regenerate / edit / copy (long-press
  menu), token counter + context bar (`.usage` events from the engine),
  dark mode (color scheme in Settings), haptics, lightweight Markdown
  (inline-only in assistant bubbles). Agent: 7 on-device tools (time,
  device info, calendar schedule, create event, create reminder, search
  contacts, run Shortcut) with a JSON tool-call parser, confirmation
  for write / external tools, and system permissions (Calendar /
  Reminders / Contacts) in `project.yml`. No access to other apps'
  contents and no direct system-settings changes — iOS sandbox limits.
- **Web Tools (done):** web search and web fetch tools, off by
  default (see "Agent tools" above).
- **Build 2 (done):** image attachments (on-device Vision OCR) and
  text / PDF file attachments (content extraction) attached as prompt
  context, voice notes (record + iOS speech-recognition transcription
  + playback), speaker TTS button on assistant answers, and turn-based
  voice mode (record → auto-send → spoken answer). File attachments
  also accept `.zip` archives: entries are extracted on-device
  (ZIPFoundation) and all text / source-code files are read as prompt
  context.

Each phase stopped for review before the next one started.

### Phase A verification checklist (historical record)

- [ ] App launch without a model: Idle status, "Load & Generate"
      shows a model-not-found error in Indonesian, no crash.
- [ ] Pick a `.gguf` model from Files: status shows name + file size.
- [ ] Load & Generate: log shows the memory estimate (file / KV /
      overhead / total / available / safe limit), actual `n_ctx`,
      actual `n_batch`, and the first 500 characters of the model's
      built-in chat template (or "does not carry a chat template").
- [ ] Generation output appears gradually in the result box (not all
      at once at the end), in Indonesian, one sentence about
      photosynthesis (or an equivalently coherent answer — answer
      quality is judged, not integration proof; what this proves is
      streaming + stopping at EOT).
- [ ] Speed shown as tokens/second, and the final log shows llama.cpp
      perf numbers (prompt tokens/ms, generation tokens/ms).
- [ ] Press **Stop** while generating: text stops near-instantly,
      status becomes "Stop requested" then "Done: cancelled", no crash,
      no tokens keep flowing.
- [ ] Run Load & Generate a second time without restarting the app:
      succeeds, no visible leak (no crash / jetsam).
- [ ] Delete the model from the Models folder (via Files; deleting
      from another app is not supported in Phase A — use the picker to
      overwrite) and run again: model-not-found error, not a crash.
- [ ] (Optional, Mac) local `xcodebuild` succeeds for `iphoneos`;
      the simulator is deliberately not tested.

## Planned

- **Full UI/UX redesign** — not done yet (deferred by user direction).
