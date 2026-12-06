# Building LlamaChat

This document covers building the app and the llama.cpp framework. The
user-facing install instructions are in [README.md](README.md).

## How builds work

The Xcode project is generated from `project.yml` with XcodeGen. Do not
edit the generated `.xcodeproj` — it is not committed and will be
overwritten on the next generate.

The main pattern is CI: every push to `main` runs
`.github/workflows/build-ipa.yml`, which builds the llama.cpp
xcframework, generates the project, archives unsigned, and publishes the
IPA as an artifact (`llamachat-ios-unsigned-ipa`, 30-day retention) and
to the rolling `latest` release. No local Mac is required for this
pattern.

## llama.cpp pin — read first

- **Tag: `v1.0.0`** (first stable llama.cpp release).
  Tag commit: `b1b770d90d94cad9e9ea5b993bdbc383a522fb28`.
- Integration: `llama.xcframework` produced by `build-xcframework.sh`
  from `ggml-org/llama.cpp`, argument `ios-device` only (arm64 device,
  no simulator slice). The upstream script builds with `GGML_METAL=ON`
  and `GGML_METAL_EMBED_LIBRARY=ON` as defaults — no extra flags are
  hidden in the workflow.
- **No** third-party SwiftPM wrapper or CocoaPod.
- **No** `llama-sampling.h` file in v1.0.0. The sampling API
  (`llama_sampler_chain_*`, `llama_sampler_init_*`,
  `llama_sampler_sample`) lives in `include/llama.h`, "Sampling API"
  section. Do not add `#import "llama-sampling.h"` — the file does not
  exist and the build will fail. All C function names in the code were
  checked directly against `include/llama.h` v1.0.0 before being
  written; places still depending on Swift's C-import spelling are
  marked `VERIFY AGAINST GENERATED INTERFACE` in code comments.
- `llama.h` v1.0.0 removed long-deprecated APIs (including
  `llama_set_warmup`). Do not follow old tutorials that call
  `llama_sample_*` — those functions do not exist; sampling must go
  through `llama_sampler_chain`.

The tag is pinned in two places — `scripts/build-xcframework.sh` and
`.github/workflows/build-ipa.yml`. Change both together.

## CI build (main pattern, no Mac)

1. Push to `main`.
2. The workflow runs:
   - clone `llama.cpp` at tag `v1.0.0` (shallow, `--depth 1`),
   - `./build-xcframework.sh ios-device` → `build-apple/llama.xcframework`,
   - copy to `ThirdParty/llama.xcframework`,
   - `xcodegen generate`,
   - `xcodebuild ... -sdk iphoneos archive` unsigned,
   - package the IPA and upload the artifact.
3. Download the artifact from the run page, unzip, and share the `.ipa`
   to TrollStore.

Building the xcframework takes far longer than an ordinary app build
(C++ llama.cpp + Metal compilation). Do not assume the workflow is stuck
before the log shows a failure; read the log for the exact error.

## Local Mac build (optional)

```sh
brew install cmake xcodegen
./scripts/build-xcframework.sh   # clones v1.0.0, builds ios-device, copies to ThirdParty/
xcodegen generate
xcodebuild -project LlamaChat.xcodeproj -scheme LlamaChat -configuration Release -sdk iphoneos build CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=""
```

`ThirdParty/` and `*.gguf` are git-ignored: the xcframework and models
are never committed.

## Xcode configuration

| Setting | Value | Notes |
| --- | --- | --- |
| Deployment target | iOS 17.0 | `IPHONEOS_DEPLOYMENT_TARGET: 17.0`; SwiftData requires iOS 17+ |
| Swift | 5.9 | `SWIFT_VERSION: 5.9` |
| Bundle ID | `com.bangmujer.llamachat` | `bundleIdPrefix: com.bangmujer` |
| Product name | LlamaChat | — |
| Signing | None | `CODE_SIGNING_ALLOWED: NO`, `CODE_SIGNING_REQUIRED: NO`, `CODE_SIGN_IDENTITY: ""`. Unsigned IPA for TrollStore. |
| Bridging header | None | `llama.xcframework` carries a module map (`framework module llama`, umbrella Headers, links c++/Accelerate/Metal/Foundation). Swift only needs `import llama`. No `SWIFT_OBJC_BRIDGING_HEADER`. |
| Framework Search Paths | Automatic via XcodeGen | Declared as `dependencies: - framework: ThirdParty/llama.xcframework, embed: true` in `project.yml`. No manual search paths. |
| Embed framework | Yes | `embed: true`, so `llama.framework` ships inside the `.app` / IPA. |
| Background modes | `fetch` | For background model downloads. |
| App Transport Security | Default (strict) | Not relaxed. Model downloads use standard HTTPS. |

XcodeGen overwrites the `Info.plist` at `info.path` on every generate,
so custom keys must be declared in `info.properties` in `project.yml`,
not only in the handwritten `Info.plist` file.

## Project structure

```
Sources/
  App/          LlamaChatApp.swift (@main)
  Core/         LlamaEngine (+Generation), ModelLoader, ModelCatalog,
                ModelDownloader, ModelSettings, Sampler, ChatTemplate,
                ToolDefinitions, ToolExecutor, ToolCallParser,
                AttachmentProcessor, ChatAttachment, VoiceRecorder,
                SpeechReader, BackgroundSupport, Haptics, ThinkBlock,
                WebSearchSettings
  Features/
    Chat/       ChatView, ChatViewModel, MessageBubble, ComposerBar,
                ConversationListView, EditMessageView, MarkdownContent,
                AttachmentViews
    Settings/   SettingsView, ModelManagerView, PromptEditorView
  Models/       ChatMessage, Conversation, StoredMessage, ModelDescriptor
  Resources/    Info.plist (regenerated by XcodeGen; keys in project.yml)
LiveActivity/   DownloadActivityAttributes, DownloadLiveActivityWidget
project.yml     Source of truth for the project (XcodeGen)
scripts/build-xcframework.sh
.github/workflows/build-ipa.yml
```

## Requirements

- iOS 17.0+ (deployment target 17.0).
- Swift 5.9+. No Storyboard. arm64 device only (iPhone and iPad);
  the simulator is not supported — the xcframework is built for
  `iphoneos` only.
- CI: `macos-15` runner, latest available Xcode on the runner,
  XcodeGen via Homebrew.
- Models: GGUF files. The reference model family is Qwen3 (the catalog
  lists exact Hugging Face URLs; see `Sources/Core/ModelCatalog.swift`).
  The engine does not hardcode a file name, layer count, or file size:
  it reads runtime metadata (`llama_model_n_layer`, `n_head_kv`,
  `n_ctx_train`, etc.) and estimates memory from that metadata.
