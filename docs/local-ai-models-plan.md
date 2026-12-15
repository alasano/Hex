# Local AI models for AI Transforms

**Status (2026-12-15):** Phases 0-4 are implemented on branch `feat/local-ai-models`. Phase 5's manual checks are pending. The Debug measurement harness was removed and the direct swift-huggingface link dropped (phase 0 text stays as history).

Known follow-ups:

- Swift Testing crashes with signal 11 in HexCore (inherited from before this branch); XCTest passes.
- The app target has no runnable test target. The reducer tests ran in scratch packages outside the repo.
- FluidAudio still tracks `main`.
- Parakeet Unified and Ultra are worth evaluating.
- The Gemma 4 license question is still open.

## Goal

Let AI Transforms run on a model downloaded to the Mac, picked and downloaded from the AI Transforms screen the same way the Transcription Model list works. The existing API setup stays available.

What the user asked for:

- A switch in place of "API Configuration": run a local model, or use the API configuration as today.
- In the local option, pick a model from a list and download it from there, like Parakeet, including Parakeet's "you need a model" prompt.
- Nothing extra running in the background, and nothing online except the one-time download.
- Only safe models from trusted sources.
- Start with Gemma 4 E4B plus one stronger model: Mistral Small 3.2 24B or gpt-oss 20B.
- Faster than the current gateway path (about 7 s per transform).

## Approach

Run the model inside Hex with Apple's MLX library (`ml-explore/mlx-swift-lm`). Models come from Hugging Face, the same host Hex already uses for Whisper and Parakeet. No Ollama, no helper process, no server. The model is loaded only when a transform needs it and is released after a period of no use. Transforms load from a local folder, so the transform path never touches the network.

### Facts this plan relies on (checked 2026-12-14)

- mlx-swift-lm 3.33.0 (latest release, commit `ca661dc`) registers `gemma4` / `gemma4_text`, `mistral3`, and `gpt_oss`. Its own Package.swift depends only on `mlx-swift` and `swift-syntax 602..<604`. Hugging Face downloading and tokenizers are separate: the README pairs it with `swift-transformers` 1.3.0+ and `swift-huggingface`.
- **Dependency conflict:** WhisperKit 0.15.0 requires `swift-transformers` `.upToNextMinor(from: "1.1.2")`, so below 1.2.0. That can't coexist with the 1.3.0+ the README asks for. WhisperKit has since moved to `argmaxinc/argmax-oss-swift` (1.x), which no longer depends on `swift-transformers`.
- Adding mlx-swift-lm lowers Hex's `swift-syntax` from 604 to 603.x. TCA accepts that.
- MLX's Metal shaders only build through Xcode (`xcodebuild`), not `swift build`.
- Hugging Face publishes SHA-256 only for large (LFS) files: the `.safetensors` weights and `tokenizer.json`. Small files (config, tokenizer config, chat template) only have a git SHA-1.
- Repos, all safetensors, no gate notice:

| Model | Repo | Size | License | Notes |
|---|---|---|---|---|
| Gemma 4 E4B | `mlx-community/gemma-4-e4b-it-4bit` @ `475b9088…` | 5.15 GB | Tagged `license:gemma`; no LICENSE file in the repo. Google's own card says Apache 2.0 | Carries audio and vision weights, which MLXLLM's `Gemma4.sanitize` skips. Thinking is off unless the template gets `enable_thinking`. Needs `extraEOSTokens ["<turn\|>"]` |
| Mistral Small 3.2 24B | `mlx-community/Mistral-Small-3.2-24B-Instruct-2506-4bit` @ `2a1d5eab…` | 13.3 GB | Apache 2.0 | Text weights only. No thinking |
| gpt-oss 20B | `mlx-community/gpt-oss-20b-MXFP4-Q4` @ `f356f274…` | 11.2 GB | Apache 2.0 | Reasoning can't be turned off; the template defaults to medium. mlx-swift-lm's preset is the Q8 version, so Q4 is untested upstream |

## Phase 0: dependencies and measurements (feature branch)

Done on the feature branch the rest of the work builds on. The WhisperKit migration and the MLX dependency are real commits that stay. Only the measurement code is temporary: it lives in a `#if DEBUG` path and is removed before merging. Build with `xcodebuild` only.

1. Move WhisperKit from `argmaxinc/WhisperKit` 0.15.0 to its successor `argmaxinc/argmax-oss-swift` 1.x (approved by the user). Update `TranscriptionClient.swift` where the API changed (it calls `WhisperKit.download` at line 369 and `WhisperKit.fetchAvailableModels()`). Then add mlx-swift-lm 3.33.0 (`MLXLLM`, `MLXLMCommon`, `MLXHuggingFace`) with `swift-transformers` 1.3+ and `swift-huggingface`, and resolve. argmax-oss-swift vendors its own copies of `Hub` and `Tokenizers` (from swift-transformers 1.1.6) under `ArgmaxCore`; check they don't clash with `swift-transformers` 1.3+ module names in the same app. Fallback if the migration breaks transcription in ways that can't be fixed quickly: keep WhisperKit 0.15.0 and write a small tokenizer loader and downloader on `swift-transformers` 1.1.6.
2. Confirm the built, sandboxed app includes MLX's Metal library, and that transcription still works with every curated speech model: download, transcribe, delete, and the existing downloaded Whisper and Parakeet models are still detected.
3. From the temporary debug path, download each of the three models at its pinned commit into the app container, load it from that folder, and run the user's current prompt on a short, medium and long dictation.
4. Record for each model: size on disk, cold load time, warm transform time, peak memory (MLX `Memory.peakMemory`), and whether the output is usable.

Decision gate:

- Neither the WhisperKit migration nor the fallback works: stop and bring options to the user (for example the Ollama guided-install route).
- Pick the stronger model from the measurements. Expectation: Mistral Small 3.2, since gpt-oss can't turn reasoning off.
- Gemma 4 E4B warm transforms aren't clearly faster than the gateway's ~7 s: stop and report.
- Cold load takes longer than a typical recording, so preload can't hide it: note it, and decide whether the first transform after an idle period is acceptable.

### Phase 0 results (2026-12-15)

- The WhisperKit move needed no Hex code changes. All five curated speech models download, transcribe and delete, and models written by WhisperKit 0.15.0 are still detected. No module clash: argmax-oss-swift compiles its Hub and Tokenizers copies into `ArgmaxCore`.
- Measured in the sandboxed dev build with optimization on (warm runs, user's prompt):

| Model | Short | Medium | Long | Cold load | Peak memory | Result |
|---|---|---|---|---|---|---|
| Gemma 4 E4B | 0.31 s | 1.03 s | 2.58 s | 0.6 s | 5.0 GB | Clean, but keeps some self-corrections and openers |
| Mistral Small 3.2 | 1.08 s | 3.33 s | 9.33 s | 2.6 s | 13.8 GB | Best edits (lists, applies corrections) |
| gpt-oss 20B (Q4) | 1.82 s | 21.4 s (runaway) | 4.92 s | 0.9 s | 11.8 GB | Unreliable: garbled or truncated output |

- Decisions: Gemma 4 E4B passes the speed gate. **Mistral Small 3.2 is the stronger model.** gpt-oss is dropped, so the gpt-oss handling in phase 2 is not needed.
- The first generation after a load is slower (Gemma short: 3.7 s first, 0.3 s warm), so `preload` also runs a one-token warm-up generation.
- Downloads from inside the app ran at 2.3-3.7 MB/s, while `curl` from the terminal got 29 MB/s from the same URL. Phase 2 finds and fixes the cause.
- Debug builds compile MLX unoptimized (Gemma about 4x slower). Measure speed on optimized builds only. Swift's `-O` crashes the compiler when `DEBUG` is defined (in `swift-issue-reporting`); `-Osize` works.

## Phase 1: settings and model catalog (HexCore)

1. `HexSettings`:
   - `aiRunLocation`: `local` or `api`, default `api` so existing users see no change.
   - `aiLocalModelID`: catalog ID of the chosen local model, default empty.
   - Add both to the settings schema so old settings files decode with the defaults.
2. `LocalModelCatalog`: a fixed list of two models, Gemma 4 E4B and Mistral Small 3.2. Each entry has ID, display name, repo, pinned commit, the exact file list, SHA-256 for every file, total size, accuracy and speed stars, and any extra end-of-turn tokens. Weights and `tokenizer.json` checksums come from Hugging Face's metadata. The small files are hashed once when the commit is pinned.
3. Move the prompt wording that `OpenAIClient` builds today ("Transform the following text according to these instructions...") into one HexCore helper, so API and local transforms send the same instructions.
4. Tests: defaults, decoding an old settings file, catalog entries are complete (commit set, at least one `.safetensors` file, every file has a checksum).

## Phase 2: `LocalLLMClient` (app target)

A TCA dependency client next to `OpenAIClient`.

Downloads:

- `isDownloaded(modelID)`: every catalog file present with the right size.
- `download(modelID, progress)`: fetches only the catalog's files at the pinned commit into a temporary folder in the app container, checks each file's SHA-256, then moves the folder to `Application Support/com.alasano.Hex/llm/<repo>/`. Any mismatch deletes the temporary folder and reports an error. Cancellable, and a cancelled download leaves nothing behind. No shared Hugging Face cache, which uses symlinks that break when moved.
- `delete(modelID)`.

Loading and generating:

- `transform(text, prompt, modelID)` loads from the model's folder if needed, then generates. Limits for local runs: at most 2,048 output tokens and a 60 s timeout. Output that is empty or whitespace throws, so the existing fallback pastes the original text.
- `preload(modelID)` loads the model and runs a one-token warm-up generation, so the first real transform isn't slowed by one-time setup.
- Loading is single-flight: a `transform` that arrives during a `preload` waits for that load instead of starting a second one.
- The model is unloaded after 10 minutes without a transform, timed from when the last transform finishes. Unloading also clears MLX's buffer cache (`Memory.clearCache()`) so the memory is actually returned. Fixed value, no setting.

Logging through `HexLog.ai`, with transcript text marked private.

## Phase 3: routing

In `TranscriptionFeature`:

1. Preload: in `handleStartRecording`, after the speech-model check (around line 380), when the recording came from the AI hotkey and `aiRunLocation` is `local`, call `preload` under its own cancel ID. It must not use `CancelID.transcription`, which `.cancel` and Escape cancel.
2. When transcription finishes, send the text to `LocalLLMClient.transform` if `local`, otherwise to `OpenAIClient` as today.
3. Missing model: if `local` is chosen and the selected model isn't downloaded, don't record an AI transform. Instead, open AI Transforms and briefly highlight the Local list, the same way `.modelMissing` opens Settings and flashes the Transcription Model section (`AppFeature.swift:99-110`).
4. Load or generation errors go through the existing `aiTransformError` path, which pastes the original text.

## Phase 4: AI Transforms screen

The "API Configuration" section becomes one section with a two-option segmented control, Local and API.

- API: today's rows, unchanged.
- Local: a list of the two catalog models in the same style as the Transcription Model list: radio button, name, accuracy and speed stars, size, and a download icon that turns into a progress ring, then a checkmark. Clicking a row selects it. The download icon starts the download, as in the Transcription Model list. Right-click offers Cancel Download, Show in Finder and Delete. Max Output Tokens is hidden for Local, which uses the fixed limit. No badges, no helper text (see the design rules).
- One download at a time: starting a second download cancels the first and removes its temporary files, as `ModelDownloadFeature` does with `activeDownloadID`.
- State lives in a new reducer that is a child of `SettingsFeature`, like `modelDownload`. `SettingsFeature.isAIProviderConfigured` takes it into account: for Local, "configured" means the selected model is downloaded. `ModelDownloadFeature` and the Transcription Model UI are untouched.

## Phase 5: verification

- HexCore tests pass (`cd HexCore && swift test`).
- The app builds with `xcodebuild` on Xcode 27.2 and runs on the user's Mac.
- Manual checks: download both models with progress; cancel a download and confirm nothing is left behind; delete; switch Local and API; a local transform pastes the result; pressing the AI hotkey with no model downloaded opens the Local list; Escape during preload doesn't break the next transform; the model unloads after the idle period and memory drops; a corrupted file (edit one byte in the temporary folder during download) is rejected.
- Compare transform times with the gateway's ~7 s using the log lines.
- Add a changeset with `bun run changeset:add-ai minor "..."`, as the repo's CLAUDE.md requires.

## Out of scope

- Ollama, Apple's built-in model, and any helper process.
- A field for arbitrary Hugging Face repos.
- More than two local models.
- Hiding models based on the Mac's memory. Both models show their size.
- Pinning or checksumming the existing Whisper and Parakeet downloads.
- Streaming text into the target app while generating.
- Per-model options (temperature, reasoning effort) for local models.
- Changes to `ModelDownloadFeature` or the Transcription Model UI.
- The existing bug where `handleAIHotKeyPressed` sets `isAITransformRecording` and `.cancel` then clears it (around line 738). Noted, not fixed here.

## Known limitations

- Mistral Small 3.2 needs about 13 GB of GPU memory. On a 16 GB Mac, macOS allows roughly 10–11 GB for the GPU, so loading will fail and the transform falls back to the original text.

## Open questions

1. Gemma 4 license: the mlx-community repo is tagged `license:gemma` with no LICENSE file, while Google's card says Apache 2.0. Confirm before shipping.
2. IT approval for running local models on company Macs.
