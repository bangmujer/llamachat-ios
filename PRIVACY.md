# Privacy & Security

## Summary

LlamaChat is designed so that your conversations never leave your
device. Inference runs locally with llama.cpp; there are no accounts,
no analytics, and no telemetry. The app only uses the network for
things you explicitly ask for: downloading a model, or web search when
the agent tools are enabled.

## What stays on-device

- Chat history and conversations (SwiftData, on-device).
- Models (GGUF files in `Application Support/Models/`).
- Attachments: images are OCR'd with on-device Vision, text and PDF
  content is extracted on-device, `.zip` archives are read on-device.
- Voice notes: recorded and transcribed with iOS speech recognition.
- Sampling settings, system prompts, and per-model preferences
  (UserDefaults, on-device).

## Network use

| Use | Destination | When |
| --- | --- | --- |
| Model download | The URL you enter, or Hugging Face (`huggingface.co`) for catalog models | Only when you start a download |
| Web search (Google) | `www.googleapis.com/customsearch/v1` | Only when the agent's web search runs and you have entered a Google Programmable Search API key + Search Engine ID |
| Web search (fallback) | DuckDuckGo and Wikipedia | Only when the agent's web search runs without a Google key |
| Web fetch | The public HTTPS page you ask for | Only when the agent's web fetch runs |

Web search and web fetch are **off by default**. When they run, your
search query is sent to the search engine — that is inherent to web
search. Inference itself never sends your messages anywhere.

## Credentials

- Google Programmable Search API key and Search Engine ID (optional,
  entered by you in Settings) are stored in the iOS Keychain.
- No other credentials are stored. There is no login and no server
  component.

## Permissions

iOS asks for each permission only when the feature that needs it is
first used. Nothing is accessed in the background.

| Permission | Used for | When requested |
| --- | --- | --- |
| Calendar | Agent: view schedule, create events | Only when you ask the agent for a calendar action |
| Reminders | Agent: create reminders | Only when you ask the agent to create a reminder |
| Contacts | Agent: search contacts | Only when you ask the agent to search contacts |
| Microphone | Voice notes | Only when you tap the microphone in the composer |
| Speech recognition | Transcribing voice notes | Only when you record a voice note |
| Local notifications | "Download finished" / "generation finished" alerts | Only when a download or generation finishes while the app is in the background |

The agent has no access to other apps' contents and cannot change
system settings directly (iOS sandbox limits).

## App Transport Security

ATS is not relaxed. Model downloads and web tools use standard HTTPS.
