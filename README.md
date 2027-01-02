<p align="center">
  <img src="assets/muesli-readme-og.jpg" alt="Muesli - Speech that is free, Speech that is yours" width="900" />
</p>

<h1 align="center">Muesli</h1>

<p align="center">
<a href="https://trendshift.io/repositories/25442?utm_source=repository-badge&amp;utm_medium=badge&amp;utm_campaign=badge-repository-25442" target="_blank" rel="noopener noreferrer"><img src="https://trendshift.io/api/badge/repositories/25442" alt="Muesli-HQ%2Fmuesli | Trendshift" width="250" height="55"/></a>
</p>

<p align="center">
  <strong>Local-by-default dictation & meeting transcription for macOS</strong><br>
  On-device speech-to-text by default · Optional OpenAI or OpenRouter dictation · Privacy by default
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="MIT License" /></a>
  <a href="https://buymeacoffee.com/phequals7"><img src="https://img.shields.io/badge/Buy%20Me%20A%20Coffee-support-yellow?logo=buymeacoffee&logoColor=white" alt="Buy Me A Coffee" /></a>
  <img src="https://img.shields.io/badge/platform-macOS%2014.2%2B-lightgrey?logo=apple" alt="macOS 14.2+" />
  <img src="https://img.shields.io/badge/Apple%20Silicon-optimized-green" alt="Apple Silicon" />
</p>

<p align="center">
  <a href="https://chatgpt.com/plugins/plugins_6abe2bb24af081919ea718e221cfdafa">Get the muesli plugin for ChatGPT and Codex</a> · <a href="https://muesli.works/blog/muesli-chatgpt-codex-plugin/">Setup guide</a>
</p>

---

## What is Muesli?

Muesli is a **native macOS app for dictation and meeting transcription**, built for Apple Silicon. Speak into any text field, capture a meeting without a bot, and turn transcripts into notes or a plan for your next task.

Speech recognition runs on your Mac by default. Hosted transcription and AI features are optional and send the content needed for the selected task to your provider. iCloud sync transfers text and sync metadata, never audio. See [Muesli's privacy policy](https://muesli.works/privacy).

<p align="center">
  <img src="assets/muesli-github-ss.png" alt="muesli Timeline with illustrative activity, meeting folders, and feature navigation" width="900" />
</p>


## Features

- **Dictation anywhere** — Hold a hotkey, double-tap for hands-free recording, or use Press to toggle (including while a meeting is recording). Text is pasted at your cursor, with optional [filler removal and cleanup](https://muesli.works/blog/dictation-cleanup-models/).
- **[Dictation audio retention & recovery](https://muesli.works/blog/recover-lost-dictation-mac/)** — Optionally keep long dictation recordings for playback and re-transcription (`Retranscribe with…`), and recover failed dictations locally without losing captured audio.
- **[Custom vocabulary and dictionary](https://muesli.works/blog/dictation-dictionary-mac-iphone/)** — Add preferred spellings, aliases, and spoken shortcuts (phrase expansions). Import and export your dictionary as JSON for reuse in the app and CLI.
- **Meeting transcription** — Capture microphone and system audio with speaker labels, enable live captions, batch-import [MP3/MP4/M4A/WAV files](https://muesli.works/blog/transcribe-audio-file-mac/) as separate meetings, or re-transcribe saved meetings with any downloaded model (including Muesli Pro ASR and Muesli Lite).
- **Automatic speaker identification (Meeting Context)** — Opt in under **Settings → Meetings** to match speakers with names from your call window, Calendar, and Contacts, and click any speaker label to rename, revert, or link to **People**.
- **[Meeting video recording](https://muesli.works/blog/record-meeting-screen-mac/)** — Record a selected window or display with meeting audio and play it back locally. Requires macOS Screen Recording and Microphone permissions; obtain permission from meeting participants before recording.
- **Vidshot (experimental)** — Record a selected window or screen region with microphone narration and annotations, then play or export locally. Enable it in Experimental settings. [Show a coding agent how to reproduce a bug](https://muesli.works/blog/vidshot-bug-report-mac/).
- **Meeting notes** — Use templates, paste and resize images directly in notes, re-summarize with another model, and export notes, transcripts, and answers as Markdown or PDF. You can also [import your Granola history](https://muesli.works/blog/import-granola-notes/).
- **Ask Meetings & Chat** — Chat with your meeting notes and transcripts beneath a saved meeting or from Chat. Use `@` to attach saved meetings, ask Chat to change app settings, import MCP servers from Codex or Claude Code (`@mention` a server per message), and [check answers against the original transcript](https://muesli.works/blog/ask-meeting-transcripts-mac/).
- **Your choice of AI** — Generate summaries with OpenAI or Anthropic API keys, OpenRouter, ChatGPT sign-in, Claude Code, Ollama, LM Studio, or a custom endpoint. Hosted providers receive the transcript for the requested task.
- **Multilingual speech** — Choose among Parakeet, Nemotron, Whisper, Qwen3 ASR, SenseVoice, Cohere Transcribe 2 and Nano, Bodhan, Phonon-2.5, TinyASR, MedASR, and Apple Speech, and search the library by language or dialect. Bodhan Flex offers Native, Mixed, and Romanized output for Indic languages and English.
- **Calendar and meeting detection** — Show upcoming events from macOS Calendar accounts, join meetings or open invite links from the menu bar, and optionally detect active meeting apps.
- **Shortcuts and Siri** — Start or stop dictation and meetings, retrieve the last dictation or meeting notes, and connect these actions to your own automations.
- **Text sync with iPhone** — Sync transcripts, notes, summaries, and dictation text through your private iCloud account. Audio stays on the recording device.
- **Native Mac interface** — Follow progress at the notch or floating indicator, resize or collapse the sidebar into an icon rail, manage models and shortcuts, and receive quiet background updates.

### Experimental features

Opt in under **Settings → Experimental**; availability depends on your build and model setup.

- **[Time Turner](https://muesli.works/blog/time-turner-local-screen-history/)** — Search local screen history by text, app, and date, generate source-linked daily recaps with Timeline to-dos, exclude domains from capture, and query history through `muesli-cli time-turner`.
- **Computer Use voice commands** — Control apps, browsers, and supported muesli settings with on-device Gemma on macOS 15+ or a connected ChatGPT account; AI prompt settings remain manual-only.
- **Quill voice writing** — Rewrite selected text, create text at the cursor, or ask a question using a local or hosted model.
- **[AutoType typeahead](https://muesli.works/blog/offline-autocomplete-mac/)** — Enable AutoType in Settings for on-device inline writing suggestions through the muesli input source (`Tab` accepts a suggestion; `⌥→` accepts one word). Off by default.

---

## Install

Download the latest `.dmg` from [Releases](https://github.com/Muesli-HQ/muesli/releases), open it, and move Muesli to Applications. Or install with Homebrew:

```bash
brew install --cask muesli
```

Muesli requires an Apple Silicon Mac running macOS 14.2 or later. Individual models may require a newer macOS version. Speech models download when selected and can be managed in the **Models** tab.

<details>
<summary>Build from source</summary>

Use Xcode 26.6 (Swift 6.3) on macOS 26, matching CI. The app deployment target remains macOS 14.2.

```bash
git clone https://github.com/Muesli-HQ/muesli.git
cd muesli
./scripts/build_localvqe.sh
MUESLI_SKIP_SIGN=1 ./scripts/dev-test.sh
```

This installs an unsigned `MuesliDev.app` with a separate bundle ID and app data directory. Signed packages require a complete LocalVQE runtime in addition to the committed model. See [CONTRIBUTING.md](CONTRIBUTING.md) for build, signing, cache, and test instructions.

</details>

---

## ChatGPT and Codex plugin

[Install the official muesli plugin](https://chatgpt.com/plugins/plugins_6abe2bb24af081919ea718e221cfdafa) to extract decisions and action items or turn a meeting into an implementation plan.

Install from GitHub with **Codex CLI**:

```sh
codex plugin marketplace add Muesli-HQ/muesli --sparse .agents/plugins --sparse plugins/muesli
codex plugin add muesli@muesli
```

Install the same skill with **Claude Code**:

```sh
claude plugin marketplace add Muesli-HQ/muesli --sparse .claude-plugin plugins/muesli
claude plugin install muesli@muesli
```

- **With local shell access on your Mac:** The agent can use muesli's bundled CLI to find meetings and dictations, read transcripts, transcribe audio, and save revised notes when requested.
- **Without local access:** Export a meeting as Markdown and attach it to your conversation. Installing the plugin alone does not expose your Mac's meeting database.

Transcripts shared with ChatGPT or a hosted Codex model become part of that assistant's context and may be processed by its provider. Read the [plugin setup guide and example prompts](https://muesli.works/blog/muesli-chatgpt-codex-plugin/) for the full workflow.

## Agent CLI

The CLI ships inside Muesli.app and works with Codex, Claude Code, and other agents with local shell access. The agent can analyze transcripts using its own model without a separate Muesli summary API key.

```bash
export PATH="/Applications/Muesli.app/Contents/MacOS:$PATH"
muesli-cli spec
muesli-cli meetings list --limit 10
muesli-cli meetings get 42 # Replace 42 with an ID from the list
muesli-cli transcribe interview.m4a --format json
```

To configure the running app, use its bundled CLI. For example, `muesli-cli settings set dictation_activation_delay_ms 350` [changes how long you hold the dictation key](https://muesli.works/blog/dictation-hotkey-delay-mac/). Use `settings list --filter "activation delay"` to find related controls and `settings set --help` for examples. Edit credentials in native Settings. [Settings and Shortcuts CLI guide](skills/muesli-agent/references/cli-contract.md#settings-and-shortcuts)

All transcription models in the app are also available through `transcribe --model`, including `apple-speech` (macOS 26 and compatible hardware), `muesli-pro`, `muesli-lite`, `cohere-transcribe`, `cohere-transcribe-nano`, `bodhan-core`, `bodhan-core-int8`, `bodhan-flex`, `bodhan-flex-int8`, `tinyasr`, `gemma4-e2b`, and `gemma4-e4b` (macOS 15+). The FluidAudio catalog also exposes `fluid-speech-pro`, `nemotron-unified`, `nemotron-3.5-transcribe-lite`, `bark-3.0-clean`, `canary-1b-v2`, `lfm3-audio-2b`. Use `--tinyasr-pack <id> --tinyasr-language <code|auto>` with TinyASR to choose a regional pack or language, `--canary-pair cs-en` with Canary for Czech-to-English translation, or `--diarize` with Transcribe Lite for speaker labels. Use `muesli-cli transcribe --help` for the full list. Downloads reuse the app’s model caches; Apple manages its own language assets. Apple Speech uses the system language, Cohere defaults to automatic language detection, and Bodhan defaults to Hindi. Gemma retains its experimental status.

Data commands return JSON; file transcription returns plain text unless another format is requested. The `meetings update-notes` command replaces formatted notes while preserving the raw transcript. Use `spec` to check commands supported by your installed version.

See the [CLI quickstart](https://muesli.works/docs/), [coding agent guide](https://muesli.works/docs/agents/), and [full CLI reference](https://muesli.works/docs/cli/) for write-back, dictionaries, output formats, and troubleshooting. The repository's [agent skill](skills/muesli-agent/SKILL.md) provides reusable instructions.

### Custom vocabulary and dictionary

Manage preferred spellings and aliases in **Vocabulary → Words**, and phrase expansions in **Shortcuts**. Import and export include both tabs and can be reused directly in CLI transcription:

```bash
muesli-cli transcribe interview.m4a --dictionary dictionary.json
```

```json
[
  { "word": "TypeScript", "kind": "vocabulary", "aliases": ["type script"] },
  { "word": "my email", "kind": "shortcut", "replacement": "person@example.org" }
]
```

---

## Models

Choose and download models in the **Models** tab. English defaults to Parakeet Unified; multilingual options include Parakeet v3 and the families below. See [model language support](docs/model-language-support.md) for the full language matrix.

For [English medical dictation](https://muesli.works/blog/medical-dictation-mac-medasr/), pair **MedASR** in **Models → Dictation** with **MedGemma 2 E4B** in **Models → Cleanup** and enable **AI transcript cleanup** in **Settings → Dictations**.

| Model family | Options | Approximate download |
|---|---|---|
| Muesli Pro ASR | [One-pass English dictation](https://muesli.works/blog/one-pass-dictation-mac/), cleanup, and final meeting transcription with key-term and app context; Muesli Pro (8-bit) or Muesli Lite (4-bit); macOS 15+ | 2.1 GB / 1.2 GB |
| Cohere Transcribe 2 (2B / Nano 450M) | Multilingual transcription (14 languages, auto-detect, word timestamps) | 2.2 GB / 480 MB |
| Parakeet | Unified, v2, v3, Redux, and Realtime EOU | 220–565 MB |
| Phonon-2.5 | Compact multilingual transcription in 25 languages; macOS 15+ | 290 MB |
| Apple Speech | System-managed dictation and live meeting transcription; macOS 26+ | Managed by macOS |
| Nemotron 3.5 Multilingual | Multilingual live and final transcripts | 665 MB |
| Nemotron Unified | Dictation and meetings in 25 European languages | 626 MB |
| Nemotron 3.5 Transcribe Lite | Meeting transcripts with speaker labels | 1.57 GB |
| Fluid Speech Pro (Clean) | Dictation in 25 languages with fewer fillers and repetitions | 806 MB |
| Bark 3.0 Clean | English dictation with fewer fillers and false starts | 447 MB |
| Canary 1B v2 | Transcription in 25 languages and translation to and from English | 570 MB |
| [TinyASR](https://muesli.works/blog/tinyasr-offline-dictation-mac/) | Telegram's compact offline ASR — native streaming dictation, live captions, and meeting transcripts across 75 languages in 38 regional INT4 packs | ~35–44 MB |
| MedASR | English medical dictation from Google (HAI-DEF terms) | 212 MB |
| SenseVoice Small | Multilingual transcription | 240 MB |
| Qwen3 ASR | Multilingual transcription | 1.3 GB |
| Bodhan Core / Flex | Indic languages and English; Pro or Lite; macOS 15+ | 2.46 GB / 1.27 GB weights |
| Whisper | Tiny and Small in English or multilingual variants, Medium English, Large Turbo Multilingual | 153 MB–1.5 GB |
| Gemma 4 E2B / E4B | On-device dictation, multilingual cleanup, Quill, and Computer Use; macOS 15+ | 3.6 GB / 5.2 GB |
| MedGemma 2 E4B | On-device English medical text cleanup from Google (HAI-DEF terms); macOS 15+ | 5.2 GB |
| Muesli Cleanup Lite | English-only Qwen 3.5 0.8B fine-tuned with app and screen context; 8-bit | 820 MB |
| Muesli Pro Cleanup | English-only fine-tuned LFM3, Qwen 3.5, or Gemma 4 with app and screen context | 1.86 GB / 2.02 GB / 2.6 GB |
| AutoType | Qwen 3.5 0.8B base (default), Qwen 3.5 2B base, or Gemma 4 E2B base; 4-bit | 424 MB / 1.06 GB / 3.6 GB |

Download sizes are storage estimates, not RAM requirements. Native Apple Silicon **Metal** engines accelerate Bodhan, Cleanup Lite, Pro Cleanup, and Pro Cleanup LFM3; on macOS 26+, Muesli Pro ASR, Muesli Lite, and Cohere Transcribe 2 use native **[Metal 4](https://muesli.works/blog/metal-4-dictation-apple-silicon/)** with lower memory usage and speculative prompt-lookup decoding. You can [update dictation and cleanup models](https://muesli.works/blog/update-dictation-cleanup-models-mac/) independently of the app in **Models**.

Gemma uses MLX Swift LM with a native Swift/MLX audio encoder and optional multi-token prediction (~190 MB per family; cannot be selected for transcription and cleanup simultaneously). Live transcription is off by default; enable it under **Settings → Meetings → Transcription** using Apple Speech, Nemotron 3.5 Multilingual, Parakeet Realtime EOU, or TinyASR (when selected as the meeting model).

For background on the local runtimes, see [Apple Neural Engine speech-to-text on Mac](https://muesli.works/apple-neural-engine-speech-to-text-mac) and the [speech-to-text glossary](https://muesli.works/local-speech-to-text-glossary).

---

## Permissions and calendars

Onboarding guides you through the macOS permissions needed for the features you use.

| Permission | Purpose |
|---|---|
| Microphone | Record dictation and meetings |
| System Audio Recording | Capture audio from meeting apps |
| Accessibility | Paste transcribed text |
| Input Monitoring | Detect global hotkeys |
| Camera activity detection | Recognize webcam activation for optional meeting detection |
| Calendar (optional) | Show upcoming meetings and reminders |

For calendars, add Google, Exchange, or other accounts in **System Settings → Internet Accounts** with Calendars enabled. Grant Muesli Calendar access, then choose calendars under **Settings → Meetings → Calendars**. Muesli uses macOS Calendar through EventKit; direct Google Calendar sign-in is not available. Hiding a calendar in Muesli does not delete its events. See [how to join a meeting and open the agenda from the menu bar](https://muesli.works/blog/calendar-meetings-mac-menu-bar/).

See [Help and troubleshooting](https://muesli.works/help) for setup and permission issues.

---

## Tech stack

| Component | Technology |
|---|---|
| Native app | Swift, AppKit, SwiftUI |
| Local inference | CoreML / Apple Neural Engine, MLX Swift / MLX Swift LM, Metal, TinyASR (Rust/C FFI), LLM.swift / llama.cpp, WhisperKit |
| Audio and speakers | CoreAudio process tap, ScreenCaptureKit fallback, Silero VAD, pyannote diarization |
| Storage and sync | SQLite in WAL mode; CloudKit private database for text sync |
| Calendar | Apple EventKit |
| Automation | App Intents, Shortcuts, Computer Use planner, post-meeting executable hooks |
| Export | Markdown and PDF |

## Documentation & architecture

- [SQLite database & sync schema](database-schema.md) — local persistence tables, WAL storage, and CloudKit sync boundaries
- [Meeting Chat architecture](docs/meeting-chat-architecture.md) — provider adapters, tool contracts, memory budgets, and source validation
- [Model language support](docs/model-language-support.md), [MedASR](docs/medasr.md), and [Phonon-2.5](docs/phonon-2.5.md) — language coverage, runtime requirements, and model terms
- [Dictation model updates](docs/dictation-model-updates.md) and [Cleanup model updates](docs/cleanup-model-updates.md) — signed over-the-air model catalogs
- [Credential storage](docs/credential-storage.md) — Keychain handling and local secret boundaries
- [Time Turner](docs/visual-memory.md), [Meeting screen recording](docs/meeting-screen-recording.md), [Vidshot](docs/feedback-capture.md), and [Calendar menu](docs/calendar-menu.md) — feature architecture and privacy notes
- [Design system](design-system/README.md) and [CI runner routing](docs/ci-runner-routing.md) — UI tokens and build/CI workflow policy

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for development builds and tests, [AGENTS.md](AGENTS.md) for agent workflows, and the [SQLite database guide](database-schema.md) before changing persistence or sync fields. Please open an issue before submitting a large PR.

Contributions require a DCO sign-off and disclosure of material AI assistance, as described in the contribution guide.

---

## Support

For help, use the [support guide](https://muesli.works/help) or [open an issue](https://github.com/Muesli-HQ/muesli/issues). If Muesli saves you time, consider supporting development:

<a href="https://buymeacoffee.com/phequals7"><img src="https://img.shields.io/badge/Buy%20Me%20A%20Coffee-support-yellow?style=for-the-badge&logo=buymeacoffee&logoColor=white" alt="Buy Me A Coffee" /></a>

---

## Acknowledgements

[Screenpipe](https://github.com/screenpipe/screenpipe) informed Time Turner’s local visual-memory architecture. Muesli implements capture, OCR, and media storage independently in Swift using Apple frameworks.

Muesli has been possible because of the generosity of companies such as:

<p>
  <a href="https://www.greptile.com"><img src="assets/sponsors/greptile.svg" alt="Greptile" height="44" /></a>
  &nbsp;&nbsp;&nbsp;
  <a href="https://openai.com/codex/"><img src="assets/OpenAI_Logo.svg.png" alt="OpenAI Codex" height="44" /></a>
  &nbsp;&nbsp;&nbsp;
  <a href="https://telemetrydeck.com"><img src="assets/sponsors/telemetrydeck.svg" alt="TelemetryDeck" height="44" /></a>
  &nbsp;&nbsp;&nbsp;
  <a href="https://www.coderabbit.ai"><img src="assets/sponsors/coderabbit.svg" alt="CodeRabbit" height="44" /></a>
  &nbsp;&nbsp;&nbsp;
  <a href="https://jarvislabs.ai"><img src="assets/sponsors/jarvislabs.png" alt="JarvisLabs.ai" height="44" /></a>
</p>

- [FluidAudio](https://github.com/FluidInference/FluidAudio) — CoreML speech models for Apple devices (Parakeet TDT, Qwen3 ASR, Silero VAD, speaker diarization)
- [localai-org/LocalVQE](https://github.com/localai-org/LocalVQE) — on-device acoustic echo cancellation for meeting transcription
- [WhisperKit](https://github.com/argmaxinc/WhisperKit) — Swift Whisper inference on CoreML/ANE
- [TinyASR by Telegram](https://huggingface.co/TelegramMessenger/TinyASR) ([dkaraush/tinyasr](https://github.com/dkaraush/tinyasr)) — ultra-compact offline speech recognition across 75 languages in 38 regional INT4 packs (Apache 2.0; Silero VAD under MIT)
- [Core Audio](https://developer.apple.com/documentation/coreaudio) by Apple — system audio process taps
- [ScreenCaptureKit](https://developer.apple.com/documentation/screencapturekit) by Apple — system audio fallback capture
- [Parakeet Redux by Moondream](https://huggingface.co/moondream/parakeet-redux), based on NVIDIA Parakeet v3, with the [Core ML conversion by FluidInference](https://huggingface.co/FluidInference/parakeet-redux-coreml) — model weights under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). Muesli uses the converted weights without further modification.
- [Phonon-2.5 by Fermion Research](https://huggingface.co/FermionResearch/Phonon-2.5), with the [Muesli Core ML conversion](https://huggingface.co/Muesli-HQ/phonon-2.5-coreml) — [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). Uses the GPU encoder on macOS 15+; original notices and conversion attribution are included.
- [MedASR by Google](https://huggingface.co/google/medasr), with the [Muesli Core ML conversion](https://huggingface.co/Muesli-HQ/medasr-coreml) — English medical dictation under the HAI-DEF terms; see [setup and runtime details](docs/medasr.md).
- [NVIDIA Parakeet](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) — FastConformer TDT speech recognition model
- [Cohere Transcribe 2](https://huggingface.co/CohereLabs/cohere-transcribe-2.0) and [Nano](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano) — 2B / 450M multilingual ASR with auto-detect and word timestamps; Muesli Metal 4 ([2B](https://huggingface.co/Muesli-HQ/cohere-transcribe-2.0-metal-q8q4), [Nano](https://huggingface.co/Muesli-HQ/cohere-transcribe-2.0-nano-metal-q8q4)) and Swift MLX 8-bit ([2B](https://huggingface.co/Muesli-HQ/cohere-transcribe-2.0-mlx-8bit), [Nano](https://huggingface.co/Muesli-HQ/cohere-transcribe-2.0-nano-mlx-8bit)) conversions
- [cohere-metal](https://github.com/BradleyFarquharson/cohere-metal) by Bradley Farquharson — native Apple Metal 4 inference engine and hand-written kernels powering Cohere Transcribe 2 and Nano on macOS 26+ (MIT), whose kernel architecture also inspired Muesli's custom Metal backends
- [cohere-transcribe-2.0-dflash](https://github.com/pycxxx/cohere-transcribe-2.0-dflash) and [tsplash](https://github.com/pycxxx/tsplash) — DFlash 2 speculative decoding draft weights and Metal speculative-decoding format accelerating Cohere Transcribe 2 and Nano on Apple Silicon (Apache 2.0)
- [Qwen3-ASR](https://huggingface.co/Qwen/Qwen3-ASR-0.6B) — Multilingual speech recognition (52 languages)
- [Bodhan AI Core](https://huggingface.co/bodhan-ai/indic-transcribe-core) and [Flex](https://huggingface.co/bodhan-ai/indic-transcribe-flex) — multilingual Indic/English ASR; community [Core](https://huggingface.co/Muesli-HQ/indic-transcribe-core-coreml) and [Flex](https://huggingface.co/Muesli-HQ/indic-transcribe-flex-coreml) CoreML/MLX conversions
- [MLX Swift](https://github.com/ml-explore/mlx-swift) — native Apple-silicon inference for Gemma and the Bodhan Pro/Lite hybrid runtimes
- [MLX Swift LM](https://github.com/ml-explore/mlx-swift-lm) — Gemma language-model inference and speculative decoding in native Swift
- [Hugging Face Swift Transformers](https://github.com/huggingface/swift-transformers) — native Swift tokenization for the MLX models
- [LLM.swift](https://github.com/obra/LLM.swift) and [llama.cpp](https://github.com/ggml-org/llama.cpp) — local GGUF inference for S1-mini, general Qwen and legacy LFM installs
- [Gemma 4 E2B](https://huggingface.co/mlx-community/gemma-4-e2b-it-4bit) and [E4B](https://huggingface.co/mlx-community/gemma-4-e4b-it-4bit) — MLX Community conversions used for on-device audio and text tasks
- [pyannote](https://github.com/pyannote/pyannote-audio) — Speaker diarization (via FluidAudio CoreML conversion)

---

## License

[MIT](LICENSE) — free and open source.

---

## Resources

- [Apple Neural Engine speech-to-text on Mac](https://muesli.works/apple-neural-engine-speech-to-text-mac) — how Muesli uses Apple Silicon, CoreML, and local ASR for fast dictation.
- [Local speech-to-text glossary](https://muesli.works/local-speech-to-text-glossary) — ASR, VAD, diarization, acoustic echo cancellation, Parakeet, Whisper, and Qwen3 ASR.
- [Best dictation apps for Mac](https://muesli.works/best-dictation-apps-mac) — a practical comparison of Mac dictation tools.
- [Offline dictation for Mac](https://muesli.works/offline-dictation-mac) — why local-first voice typing matters.
- [Local meeting transcription for Mac](https://muesli.works/local-meeting-transcription-mac) — meeting notes without adding a bot.
- [muesli models on Hugging Face](https://muesli.works/blog/muesli-models-hugging-face/) · Download cleanup models and Apple Silicon ports.
- [Hinglish and Indic language meeting notes on Mac](https://muesli.works/blog/hinglish-indic-meeting-notes-mac/) — capture and review multilingual conversations with Muesli.
- [Hinglish dictation on Mac](https://muesli.works/blog/hinglish-dictation-mac/) — Hindi-English voice typing with Muesli.
- [Bodhan Indic speech-to-text on Mac](https://muesli.works/blog/bodhan-indic-transcription-mac/) — Bodhan Core and Flex for multilingual dictation and transcription.
- [Dictate in Hindi, Tamil, and other Indian languages](https://muesli.works/blog/indian-language-dictation-mac/) — set up Indic language dictation on your Mac.
- [Running Bodhan on Apple Silicon with CoreML and MLX Swift](https://muesli.works/blog/bodhan-coreml-mlx-apple-silicon/) — how Muesli runs Bodhan locally.
- [Muesli website](https://muesli.works/) · [Documentation](https://muesli.works/docs/) · [Release history](https://github.com/Muesli-HQ/muesli/releases)
- [Privacy policy](https://muesli.works/privacy) · [Terms of service](https://muesli.works/terms)

---

## Star History

<a href="https://www.star-history.com/?repos=Muesli-HQ%2Fmuesli&type=date&legend=top-left">
   <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=Muesli-HQ/muesli&type=date&theme=dark&legend=top-left" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=Muesli-HQ/muesli&type=date&legend=top-left" />
   <img alt="Star History Chart" src="https://api.star-history.com/chart?repos=Muesli-HQ/muesli&type=date&legend=top-left" />
   </picture>
</a>
