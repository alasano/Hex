# Parakeet Ultra and Parakeet Unified

## Goal

Add two newer Parakeet speech models to the Transcription Model list, next to Parakeet TDT v2 and v3, and move FluidAudio from an untracked `main` commit to a pinned release.

- **Parakeet Ultra** (`FluidInference/parakeet-ultra-coreml`, about 630 MB): a post-training of v3 by moondream, 25 languages. FluidAudio's docs call it more accurate than v3 at the same speed and recommend it for new integrations.
- **Parakeet Unified** (`FluidInference/parakeet-unified-en-0.6b-coreml`): NVIDIA's April 2026 English model. On NVIDIA's benchmark set it averages 5.91% WER against v2's 6.05%.

## Facts (checked 2026-12-15)

- Hex links FluidAudio on the `main` branch, resolved to `47552dd` (December 26, 2025, the v0.8.x line). The latest release is **v0.18.7** (`a4a2679`, December 12, 2026).
- In v0.18.7, `AsrModelVersion` (`Sources/FluidAudio/ASR/Parakeet/SlidingWindow/TDT/AsrModels.swift`) has `.v2`, `.v3`, `.ultra` and others. Ultra uses the same architecture and decode path as v3, so it loads through the same `AsrModels.downloadAndLoad(version:)` and `AsrManager` Hex already uses.
- Parakeet Unified is a different engine: `UnifiedAsrManager` (`Sources/FluidAudio/ASR/Parakeet/Unified/`), with `loadModels(to:)` / `loadModels(from:)` and `transcribe(_ samples: [Float])` or `transcribe(_ buffer:)`. Hex needs a second transcription path for it.
- Hex's speech code: `Hex/Clients/ParakeetClient.swift`, `Hex/Clients/TranscriptionClient.swift` (routes Parakeet ids to the Parakeet client), `HexCore/Sources/HexCore/Models/ParakeetModel.swift` (the id enum), `Hex/Resources/Data/models.json` (curated list), `ModelDownloadFeature` (lists, downloads, detects).
- The license of NVIDIA's Unified checkpoint is listed differently on NVIDIA's card (NVIDIA Open Model License) and FluidInference's card (CC-BY-4.0).

## Phase 1: FluidAudio v0.18.7

1. Pin FluidAudio to the v0.18.7 release in the project (exact version), replacing the `main` branch reference.
2. Update Hex's Parakeet code for API changes between v0.8.x and v0.18.7, keeping behavior the same: same models listed, same storage location (`Application Support/FluidAudio/Models/<id>` in the container, via `XDG_CACHE_HOME`), same progress reporting, same delete.
3. Models already downloaded with the old FluidAudio must still be detected and transcribe without re-downloading. If v0.18.7 changed the folder layout or file names, handle it so existing downloads keep working.
4. Turn off FluidAudio package traits Hex doesn't use only if Xcode allows it; otherwise leave the defaults.

## Phase 2: Parakeet Ultra

1. Add Ultra to `ParakeetModel` and to `models.json` ("Parakeet Ultra", Multilingual, accuracy 5, speed 5, size from the repo).
2. Route it through the existing Parakeet path with `AsrModelVersion.ultra`, with download, progress, detection, transcription and delete working like v3.

## Phase 3: Parakeet Unified

1. Add Unified to `ParakeetModel` (or a sibling id the Parakeet routing understands) and to `models.json` ("Parakeet Unified", English, accuracy 5, speed 5, size from the repo).
2. A second Parakeet path using `UnifiedAsrManager`: download into the same container location, with progress, detection, load, transcription of Hex's recorded audio file, and delete. Offline (batch) mode only; streaming is out of scope.

## Out of scope

- Changing which model is recommended, selected by default, or shown with a badge. v2 keeps "Best for English", v3 keeps "Best for multilingual", and the default stays as it is.
- Streaming transcription, vocabulary boosting, the other FluidAudio models (Redux, Phonon, Bark, Nemotron, Cohere).
- Local AI model work (the branch below this one).

## Verification

- `cd HexCore && swift test` (XCTest; the Swift Testing crash in hotkey tests is inherited) and Debug and Release `xcodebuild` builds.
- In a sandboxed dev build (bundle id `com.alasano.Hex.dev`, never `com.alasano.Hex`): each of the four Parakeet models and the three curated Whisper models downloads with progress, is detected, transcribes a test clip, and deletes. A Parakeet model downloaded by the old FluidAudio is detected and transcribes without re-downloading.
- Changeset for the release notes.
