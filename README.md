# Hex AI

A macOS menu bar app for voice to text. Hold a hotkey, speak, and the transcript is pasted wherever you're typing. Transcription runs on your Mac.

Fork of [kitlangton/Hex](https://github.com/kitlangton/Hex) that adds AI Transforms.

## What it does

- Transcription on your Mac with Parakeet (TDT v2 for English, TDT v3 multilingual, Ultra, Unified for English) or Whisper. You pick and download a model in Settings.
- AI Transforms: a second hotkey rewrites the transcript with your own prompt before pasting. It runs either on a local model downloaded to your Mac (Gemma 4 E4B or Mistral Small 3.2) or through an API (OpenAI, or any OpenAI-compatible endpoint).
- Press-and-hold or double-tap hotkey modes.

## Requirements

- An Apple Silicon Mac (local AI models run on MLX, which needs Apple Silicon).
- macOS 26 or later.
- Xcode 27.2 or later. Builds were tested with 27.2 and 27.3; older versions weren't tried.
- Disk space for models: Parakeet models are about 450-650 MB each, Gemma 4 E4B is 5.2 GB, Mistral Small 3.2 is 13.3 GB. Mistral needs about 14 GB of free memory to run, so it suits Macs with 32 GB or more.

## Set up Xcode

These are the steps that are easy to miss on a fresh Mac:

1. Install Xcode from the App Store or developer.apple.com, open it once, and let it install its components.
2. Accept the license and finish first-launch setup:
   ```bash
   sudo xcodebuild -license accept
   xcodebuild -runFirstLaunch
   ```
3. Make sure the command line tools point at Xcode, not the standalone Command Line Tools:
   ```bash
   xcode-select -p   # should print /Applications/Xcode.app/Contents/Developer
   sudo xcode-select -s /Applications/Xcode.app
   ```
4. Install the Metal Toolchain, which MLX needs to compile its GPU shaders. It isn't installed by default, and **Xcode updates remove it**, so run this again after every Xcode update:
   ```bash
   xcodebuild -downloadComponent MetalToolchain
   xcodebuild -showComponent MetalToolchain   # Status: installed
   ```

## Build

Build with `xcodebuild` (MLX's shaders don't build with `swift build`). Without an Apple developer team, sign ad hoc:

```bash
xcodebuild -project Hex.xcodeproj -scheme Hex -configuration Release \
  -derivedDataPath build/DerivedData \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= \
  -skipMacroValidation -skipPackagePluginValidation build
```

With a team, replace the signing settings with `DEVELOPMENT_TEAM=<your_team_id>`. The `-skip...Validation` flags let the command line use the Swift macros the packages ship (Xcode asks about these in its UI instead).

The app is at `build/DerivedData/Build/Products/Release/Hex AI.app`. Quit Hex, copy it to `/Applications`, and open it.

If a build fails right after an Xcode update with "Unable to resolve Swift module dependency" or "missing Metal Toolchain", reinstall the Metal Toolchain (step 4) and delete `build/DerivedData` before building again.

## Permissions

Grant Microphone, Accessibility and Input Monitoring when asked. An ad hoc signed build counts as a new app to macOS each time you rebuild, so permissions have to be granted again after installing a new build. If the hotkey stops responding or Input Monitoring won't stay on, reset Hex's permissions and grant them again:

```bash
tccutil reset All com.alasano.Hex
```

## Tests

```bash
cd HexCore && swift test
```

## License

MIT License. See `LICENSE` for details.
