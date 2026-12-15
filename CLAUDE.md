# Hex: notes for coding agents

Hex is a macOS menu bar app for voice to text. It transcribes on the Mac (Parakeet via FluidAudio, Whisper via WhisperKit), pastes the result into the active app, and can rewrite it first with AI Transforms, running either a local model (MLX) or an OpenAI-compatible API.

## Setup, build and tests

Read `README.md` first. It lists the requirements (Apple Silicon, macOS 26, Xcode 27.2+), the Xcode setup that's easy to miss (license, first launch, `xcode-select`, the Metal Toolchain that Xcode updates remove), and the exact build, install and test commands.

Things that matter when working here:

- Build the app with `xcodebuild` only. MLX's Metal shaders don't build with `swift build`.
- Unit tests live in HexCore: `cd HexCore && swift test`. The app target has no runnable test target, so put logic that needs tests in HexCore. The Swift Testing part of the run currently crashes (signal 11) in the hotkey tests; the XCTest results are reliable.
- After an Xcode update, reinstall the Metal Toolchain and use a fresh DerivedData folder.
- When running the app for testing, use a different bundle ID (`PRODUCT_BUNDLE_IDENTIFIER=com.alasano.Hex.dev`) so it doesn't touch the user's installed Hex, its downloaded models or its permissions.

## Architecture

The app uses The Composable Architecture (TCA).

- Features: `AppFeature` (root), `TranscriptionFeature` (recording, transcription, AI transform routing), `SettingsFeature`, `ModelDownloadFeature` (speech models), `LocalModelsFeature` (local AI models), `HistoryFeature`.
- Clients: `TranscriptionClient` (routes to WhisperKit or `ParakeetClient`), `OpenAIClient` (API transforms), `LocalLLMClient` (local transforms with MLX), `RecordingClient`, `PasteboardClient`, `KeyEventMonitorClient`.
- HexCore holds settings, catalogs and the MLX-free rules, with tests.
- Hotkey behavior (press-and-hold, double-tap, thresholds) is specified in `docs/hotkey-semantics.md` and implemented in `HotKeyProcessor.swift`.

## Models

- Speech models: the curated list is `Hex/Resources/Data/models.json`; Parakeet ids are in `ParakeetModel`. FluidAudio is pinned to a release; it stores models under the container's `Application Support/FluidAudio/Models/<folder>` (folder names dropped `-coreml` in FluidAudio 0.18, and `ParakeetClient` moves older folders). Whisper models live under `Application Support/com.alasano.Hex/models/argmaxinc/whisperkit-coreml/`.
- Local AI models: the catalog is `LocalModelCatalog` (pinned Hugging Face revisions with SHA-256 for every file). They download to `Application Support/com.alasano.Hex/llm/<repo>/` and load only from there.
- Plans and measurements behind these choices are in `docs/local-ai-models-plan.md` and `docs/parakeet-models-plan.md`.

## Conventions

- Logging goes through `HexLog` (`HexCore/Sources/HexCore/Logging.swift`) with an existing category; mark transcript text and paths `privacy: .private`. No `print`.
- User-facing changes need a changeset in `.changeset/` (`bun run changeset:add-ai minor "..."`, or write the file by hand in the same format). Don't run `changeset version`; the release tool does.
- Commit subjects describe the user-facing change (about 50-70 characters); the body explains why.
