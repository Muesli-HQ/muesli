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

- **Dictation anywhere** — Hold a hotkey, double-tap for hands-free recording, or use Press to toggle. Text is pasted at your cursor, with optional filler removal and cleanup.
- **Failed dictation recovery** — When dictation captures audio but transcription or buffered streaming finalization fails, keep the recording and any available partial text locally for playback and retry from Dictations. Retry uses your selected local model and saves text to history. Failed recordings remain until recovered or discarded; successful dictations keep no recovery audio.
- **Microphone capture health** — Standard dictation, Quill, and voice-command capture show an advisory warning after 3 seconds while startup remains pending. Core Audio events report confirmed capture failures; slow startup and silent audio alone do not fail a session. Startup telemetry contains only fixed status labels and timing, never recording content or device identifiers.
- **Custom vocabulary and dictionary** — Add names, technical terms, phrase matches, and replacement pairs to improve recognition. Import and export your dictionary as JSON for reuse in the app and CLI.
- **Meeting transcription** — Capture microphone and system audio with speaker labels. Enable live captions, import MP3/MP4/M4A/WAV files, or re-transcribe saved meetings with retained audio.
- **Meeting video recording** — Record a selected window or display with meeting audio and play it back locally. Requires macOS Screen Recording and Microphone permissions; obtain permission from meeting participants before recording. See [meeting screen recording](docs/meeting-screen-recording.md).
- **Vidshot (experimental)** — Record a selected window or screen region with microphone narration, then play the saved or recovered capture locally. Enable it in Experimental settings. See [Vidshot](docs/feedback-capture.md).
- **Meeting notes** — Use templates, re-summarize with another model, and export notes, transcripts, and answers as Markdown or PDF.
- **Ask Meetings** — Chat with your meeting notes and transcripts directly beneath a saved meeting or from the Ask Meetings workspace. Use `@` to attach saved meetings, continue with follow-up questions, and open cited passages to check the sources.
- **Your choice of AI** — Generate summaries with OpenAI or Anthropic API keys, OpenRouter, ChatGPT sign-in, Claude Code, Ollama, LM Studio, or a custom endpoint. Hosted providers receive the transcript for the requested task.
- **Multilingual speech** — Choose among Parakeet, Nemotron, Whisper, Qwen3 ASR, SenseVoice, Cohere, Bodhan, and Apple Speech. Bodhan Flex offers Native, Mixed, and Romanized output for Indic languages and English.
- **Calendar and meeting detection** — Show upcoming events from macOS Calendar accounts, choose calendars and time windows, and join or record from reminders. Optional camera and microphone activity detection recognizes meeting apps.
- **Shortcuts and Siri** — Start or stop dictation and meetings, retrieve the last dictation or meeting notes, and connect these actions to your own automations.
- **Text sync with iPhone** — Sync transcripts, notes, summaries, and dictation text through your private iCloud account. Audio stays on the recording device.
- **Native Mac interface** — Follow progress at the notch or in a floating indicator, browse meeting and dictation history, and manage models, shortcuts, and appearance in one app.

Hotkey dictation works while a meeting is recording or paused, producing the usual pasted text or voice-note output according to the selected mode. The meeting's local microphone track is silenced from an admitted explicit dictation start attempt until stopping, cancellation, or startup failure completes, including attempts that capture no dictation audio. Meetings that are recording continue to capture system audio; paused meetings stay paused. Refused requests remain meeting audio. If models need preparation, the indicators explain progress or failure; after “Ready”, retry dictation to begin recording.
### Experimental features

Opt in under **Settings → Experimental**; availability depends on your build and model setup.

- **[Time Turner](docs/visual-memory.md)** — Search local screen history by text, app, and date, generate source-linked daily recaps with your selected meeting model, and retrieve OCR and screenshots through `muesli-cli time-turner`.
- **Computer Use voice commands** — Control apps, browsers, and supported muesli settings with on-device Gemma on macOS 15+ or a connected ChatGPT account; AI prompt settings remain manual-only.
- **Quill voice writing** — Rewrite selected text, create text at the cursor, or ask a question using a local or hosted model.
- **AutoType typeahead** — Enable AutoType in Settings for on-device inline writing suggestions through the muesli input source; Tab accepts a suggestion and ⌥→ accepts one word. Off by default. Accepted suggestions appear in your local Timeline with the preceding text and app name.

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

Use the bundled CLI from the same running app to configure muesli. The CLI uses the app’s live Settings catalog, including installed models, microphones, and app-specific formatting rules. Option IDs and explanations for unavailable choices are available through `get`.

```sh
muesli-cli settings list
muesli-cli settings list --filter "activation delay"
muesli-cli settings get dictation_hotkey
muesli-cli settings set dictation_hotkey control+option+space
muesli-cli settings set dictation_activation_delay_ms 350
muesli-cli settings set open_dashboard on
muesli-cli settings set summary_retries 2
muesli-cli settings add formatting_apps com.apple.TextEdit
muesli-cli settings get dictation_format_preset_com.apple.TextEdit
muesli-cli settings open meeting_hook_path
```

Dictation, Computer Use, Quill, and meeting recording each have a hold delay of 50–2,000 milliseconds. Search for `activation_delay_ms` to see all four IDs. The separate `computer_use_timeout` setting measures execution time in seconds. Use `settings open shortcuts` to see the native controls or `settings reset shortcuts --help` to see what restoring defaults changes. Every Settings subcommand includes examples in `--help` and `muesli-cli spec`.

`configure` is an alias for `settings`. Use `settings get openai_api_key` to check whether a key is configured and `settings open openai_api_key` to edit it in the app. Provider keys, custom authentication headers, credential commands, the custom provider endpoint and API format, and the Anthropic workspace require native Settings. Shortening a history retention limit requires `--confirm-deletion`.

Use `settings open <id>` for meeting hooks, the Claude Code executable, credential commands, cleanup prompts, and interactive setup such as iCloud pairing and macOS permissions. Use `muesli-cli mcp` to manage MCP connections.

All transcription models in the app are also available through `transcribe --model`, including `apple-speech` (macOS 26 and compatible hardware), `muesli-pro`, `muesli-lite`, `cohere-transcribe`, `cohere-transcribe-nano`, `bodhan-core`, `bodhan-core-int8`, `bodhan-flex`, `bodhan-flex-int8`, `gemma4-e2b`, and `gemma4-e4b` (macOS 15+). The FluidAudio catalog also exposes `fluid-speech-pro`, `nemotron-unified`, `nemotron-3.5-transcribe-lite`, `bark-3.0-clean`, `canary-1b-v2`, `lfm3-audio-2b`. Use `--canary-pair cs-en` with Canary for Czech-to-English translation, or `--diarize` with Transcribe Lite for speaker labels. Use `muesli-cli transcribe --help` for the full list. Downloads reuse the app’s model caches; Apple manages its own language assets. Apple Speech uses the system language, Cohere defaults to automatic language detection, and Bodhan defaults to Hindi. Gemma retains its experimental status.

Data commands return JSON; file transcription returns plain text unless another format is requested. The `meetings update-notes` command replaces formatted notes while preserving the raw transcript. Use `spec` to check commands supported by your installed version.

See the [CLI quickstart](https://muesli.works/docs/), [coding agent guide](https://muesli.works/docs/agents/), and [full CLI reference](https://muesli.works/docs/cli/) for write-back, dictionaries, output formats, and troubleshooting. The repository's [agent skill](skills/muesli-agent/SKILL.md) provides reusable instructions.

### Custom vocabulary and dictionary

In **Vocabulary → Words**, add a preferred spelling or accept a suggested correction to save its mishearing as an alias. muesli skips a suggested alias when that spoken form is already a preferred word. In **Shortcuts**, add a spoken phrase and its expansion. Choose **+ Add alias**, enter one mishearing or alternate phrase, and click the checkmark. **Save** keeps the entry and its aliases. On a shortcut row, the left arrow (**Move to Words**) uses its expansion as the preferred spelling and its spoken phrase as an alias. Import and Export include both tabs. Imports merge words by preferred spelling and shortcuts by spoken trigger. The same file can be used for CLI transcription:

```bash
muesli-cli transcribe interview.m4a --dictionary dictionary.json
```

After an upgrade, **Vocabulary → Words** offers a one-time review of older mappings that insert a phrase, email address, URL, or bare domain. Choose **Add to Shortcuts** for a deliberate expansion or **Add to Words** to keep the spoken form as a spelling alias.

Vocabulary words correct close spellings. Each token must pass the saved similarity threshold for both Jaro–Winkler similarity and edit agreement (one minus the number of spelling edits divided by the combined length of both words). An adjacent transposition counts as one edit. Optional aliases match a listed mishearing exactly. Shortcuts expand their exact spoken phrase, ignoring capitalization and preserving surrounding punctuation. For older spelling pairs, the replacement becomes the preferred word and the original spelling becomes an exact alias. Choose **Add shortcut** for a deliberate expansion. Legacy empty replacements still remove the exact phrase.

When the same phrase is saved in more than one place, its use as a shortcut’s primary spoken phrase takes priority, followed by a preferred word, then an alias. For example, with the preferred word `Mail` and the shortcut `my email → person@example.org`, adding `mail` as an alternate phrase still leaves “mail” as `Mail`. Say “my email” to expand the address.

```json
[
  { "word": "TypeScript", "kind": "vocabulary", "aliases": ["type script"] },
  { "word": "my email", "kind": "shortcut", "replacement": "person@example.org" }
]
```

---

## Models

Choose and download models in the **Models** tab. English defaults to Parakeet Unified; multilingual options include Parakeet v3 and the families below.

| Model family | Options | Approximate download |
|---|---|---|
| Muesli Pro ASR | One-pass English dictation and cleanup with key-term and app context; Muesli Pro (MLX 8-bit) or Muesli Lite (MLX 4-bit); macOS 15+ | 2.1 GB / 1.2 GB |
| Apple Speech | System-managed dictation and live meeting transcription; macOS 26+ | Managed by macOS |
| Parakeet | Unified, v2, v3, Redux, and Realtime EOU | 220–565 MB |
| Nemotron 3.5 Multilingual | Multilingual live and final transcripts | 665 MB |
| Nemotron Unified | Dictation and meetings in 25 European languages | 626 MB |
| Nemotron 3.5 Transcribe Lite | Meeting transcripts with speaker labels | 1.57 GB |
| Fluid Speech Pro (Clean) | Dictation in 25 languages with fewer fillers and repetitions | 806 MB |
| Bark 3.0 Clean | English dictation with fewer fillers and false starts | 447 MB |
| Canary 1B v2 | Transcription in 25 languages and translation to and from English | 570 MB |
| LFM3 Audio 2B | Dictation with punctuation | 2.62 GB |
| Cohere Transcribe 2 (2B / Nano 450M) | Multilingual transcription (14 languages, auto-detect, word timestamps) | 2.2 GB / 480 MB |
| SenseVoice Small | Multilingual transcription | 240 MB |
| Qwen3 ASR | Multilingual transcription | 1.3 GB |
| Bodhan Core / Flex | Indic languages and English; Pro or Lite; macOS 15+ | 2.46 GB / 1.27 GB weights |
| Whisper | Tiny and Small in English or multilingual variants, Medium English, Large Turbo Multilingual | 153 MB–1.5 GB |
| Gemma 4 E2B / E4B | On-device dictation, cleanup, Quill and Computer Use; macOS 15+ | 3.6 GB / 5.2 GB |
| Muesli Cleanup Lite | Qwen 3.5 0.8B with extended fine-tuning and app and screen context; MLX 8-bit | 820 MB |
| Muesli Pro Cleanup | Fine-tuned LFM3, Qwen 3.5 or Gemma 4 with app and screen context | 1.86 GB / 2.02 GB / 2.6 GB |
| AutoType | Qwen 3.5 0.8B base (default), Qwen 3.5 2B base, or Gemma 4 E2B base; MLX 4-bit | 424 MB / 1.06 GB / 3.6 GB |

Download sizes are storage estimates, not RAM requirements. Gemma's optional MTP assistant adds about 190 MB per model family; E2B and Gemma Pro Cleanup share an assistant. Gemma cannot be selected for transcription and cleanup simultaneously.

Gemma uses MLX Swift LM for generation and a native Swift/MLX audio encoder. Multi-token prediction (MTP) is on by default when verified assistant weights are available. If those weights cannot be downloaded or loaded, the main model remains usable with ordinary decoding. Computer Use keeps its tool-call grammar and validation in either mode. The app no longer packages LiteRT.

Gemma models prepare before recording, with progress shown in the recording indicator. First use and long idle periods can still take longer; further latency optimization is ongoing. Muesli Pro ASR (8-bit) and Muesli Lite (4-bit) run one-pass English dictation and cleanup directly on Apple Silicon via Core ML (`AudioEncoder-fp16`) and MLX Swift LM, reusing your Dictionary terms and optional Screen Context without requiring a separate cleanup pass. Cleanup Lite, Qwen Pro Cleanup and LFM Pro Cleanup use MLX Swift LM with 8-bit weights. AutoType uses 4-bit base models on the same runtime. S1-mini, general Qwen and existing LFM 2.5 installs use llama.cpp. Updating LFM replaces the installed GGUF file with the MLX model and preserves the user's selection.

Live transcription is off by default. Apple Speech and Nemotron 3.5 Multilingual provide live and final transcripts; Parakeet Realtime EOU provides an English preview alongside a separate final meeting model. Enable it under **Settings → Meetings → Transcription**.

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

For calendars, add Google, Exchange, or other accounts in **System Settings → Internet Accounts** with Calendars enabled. Grant Muesli Calendar access, then choose calendars under **Settings → Meetings → Calendars**. Muesli uses macOS Calendar through EventKit; direct Google Calendar sign-in is not available. Hiding a calendar in Muesli does not delete its events. See [calendar menu behaviour and links from the invite](docs/calendar-menu.md).

See [Help and troubleshooting](https://muesli.works/help) for setup and permission issues.

---

## Tech stack

| Component | Technology |
|---|---|
| Native app | Swift, AppKit, SwiftUI |
| Local inference | CoreML / Apple Neural Engine, MLX Swift / MLX Swift LM, Metal, LLM.swift / llama.cpp, WhisperKit |
| Audio and speakers | CoreAudio process tap, ScreenCaptureKit fallback, Silero VAD, pyannote diarization |
| Storage and sync | SQLite in WAL mode; CloudKit private database for text sync |
| Calendar | Apple EventKit |
| Automation | App Intents, Shortcuts, Computer Use planner, post-meeting executable hooks |
| Export | Markdown and PDF |

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for development builds and tests, [AGENTS.md](AGENTS.md) for agent workflows, and the [SQLite database guide](database-schema.md) before changing persistence or sync fields. Please open an issue before submitting a large PR.

Contributions require a DCO sign-off and disclosure of material AI assistance, as described in the contribution guide.

For manual watchdog and failed-streaming recovery QA, see [Dev C failure simulations](docs/dictation-recovery-dev-testing.md). The one-shot controls are Debug-only and do not alter microphone permissions or CoreAudio.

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
- [Core Audio](https://developer.apple.com/documentation/coreaudio) by Apple — system audio process taps
- [ScreenCaptureKit](https://developer.apple.com/documentation/screencapturekit) by Apple — system audio fallback capture
- [Parakeet Redux by Moondream](https://huggingface.co/moondream/parakeet-redux), based on NVIDIA Parakeet v3, with the [Core ML conversion by FluidInference](https://huggingface.co/FluidInference/parakeet-redux-coreml) — model weights under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). Muesli uses the converted weights without further modification.
- [Phonon-2.5 by Fermion Research](https://huggingface.co/FermionResearch/Phonon-2.5), with the [Muesli Core ML conversion](https://huggingface.co/Muesli-HQ/phonon-2.5-coreml) — [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). Uses the GPU encoder on macOS 15+; original notices and conversion attribution are included.
- [MedASR by Google](https://huggingface.co/google/medasr), with the [Muesli Core ML conversion](https://huggingface.co/Muesli-HQ/medasr-coreml) — English medical dictation under the HAI-DEF terms; see [setup and runtime details](docs/medasr.md).
- [NVIDIA Parakeet](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) — FastConformer TDT speech recognition model
- [Cohere Transcribe 2](https://huggingface.co/CohereLabs/cohere-transcribe-2.0) and [Nano](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano) — 2B / 450M multilingual ASR with auto-detect and word timestamps; Muesli Swift MLX 8-bit conversions ([2B](https://huggingface.co/Muesli-HQ/cohere-transcribe-2.0-mlx-8bit), [Nano](https://huggingface.co/Muesli-HQ/cohere-transcribe-2.0-nano-mlx-8bit))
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
- [Use Muesli meeting notes in ChatGPT and Codex](https://muesli.works/blog/muesli-chatgpt-codex-plugin/) — install the plugin and turn transcripts into notes and implementation plans.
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
