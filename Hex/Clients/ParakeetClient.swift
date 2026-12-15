import Foundation
import HexCore

#if canImport(FluidAudio)
import FluidAudio

actor ParakeetClient {
  // TDT models (v2, v3, Ultra)
  private var asr: AsrManager?
  private var models: AsrModels?
  // Parakeet Unified (offline batch)
  private var unified: UnifiedAsrManager?
  /// The loaded model. Exactly one engine slot (`asr` or `unified`) is filled, the one its
  /// `engine` uses; nil while nothing is loaded or a load is in progress.
  private var currentVariant: ParakeetModel?
  /// Loads, and load-then-transcribe steps, run one at a time. The actor is reentrant at its
  /// `await`s, so without this a second load could start while the first downloads (say Ultra
  /// from Settings while dictating with Unified), leave both engines loaded, or swap the model
  /// between a dictation's load and its transcription.
  private let loadGate = SerialGate()
  private let logger = HexLog.parakeet
  private let vendorDirs = [
    // Our app-specific cache path convention (under XDG or com.alasano.Hex/cache)
    "fluidaudio/Models",
    "FluidAudio/Models",
    // FluidAudio default under Application Support root
    "FluidAudio/Models"
  ]

  func isModelAvailable(_ modelName: String) async -> Bool {
    guard let variant = ParakeetModel(rawValue: modelName) else {
      logger.error("Unknown Parakeet variant requested: \(modelName)")
      return false
    }
    if currentVariant == variant, hasEngine(for: variant) { return true }

    logger.debug("Checking Parakeet availability variant=\(variant.identifier)")
    for dir in modelDirectories(variant) {
      if directoryContainsMLModelC(dir) {
        logger.notice("Found Parakeet cache at \(dir.path)")
        return true
      }
    }
    logger.debug("No Parakeet cache detected variant=\(variant.identifier)")
    return false
  }

  private func directoryContainsMLModelC(_ dir: URL) -> Bool {
    let fm = FileManager.default
    guard fm.fileExists(atPath: dir.path) else { return false }
    if let en = fm.enumerator(at: dir, includingPropertiesForKeys: nil) {
      for case let url as URL in en {
        if url.pathExtension == "mlmodelc" || url.lastPathComponent.hasSuffix(".mlmodelc") { return true }
      }
    }
    return false
  }

  /// Downloads and loads a model (Settings downloads).
  func ensureLoaded(modelName: String, progress: @escaping (Progress) -> Void) async throws {
    let variant = try Self.variant(modelName)
    // A caller that arrives during another load waits for it, then checks again what's loaded.
    // A caller cancelled while waiting doesn't load.
    try await loadGate.run { try await self.load(variant, progress: progress) }
  }

  /// Transcribes `url` with `modelName`, loading it first if needed. Loading and transcribing
  /// happen in one turn of the gate, so a load of another model (from Settings) can't take its
  /// place in between: it waits until this transcription ends.
  func transcribe(_ url: URL, modelName: String, progress: @escaping (Progress) -> Void) async throws -> String {
    let variant = try Self.variant(modelName)
    return try await loadGate.run {
      try await self.load(variant, progress: progress)
      return try await self.transcribeLoaded(url, variant: variant)
    }
  }

  private static func variant(_ modelName: String) throws -> ParakeetModel {
    guard let variant = ParakeetModel(rawValue: modelName) else {
      throw NSError(
        domain: "Parakeet",
        code: -4,
        userInfo: [NSLocalizedDescriptionKey: "Unsupported Parakeet variant: \(modelName)"]
      )
    }
    return variant
  }

  private func load(_ variant: ParakeetModel, progress: @escaping (Progress) -> Void) async throws {
    if currentVariant == variant, hasEngine(for: variant) { return }
    // Only one Parakeet model stays in memory: drop whatever is loaded before loading another.
    unloadModels()
    let t0 = Date()
    logger.notice("Starting Parakeet load variant=\(variant.identifier)")
    let p = Progress(totalUnitCount: 100)
    p.completedUnitCount = 1
    progress(p)

    adoptLegacyDownload(variant)

    // Best-effort progress polling while FluidAudio downloads
    let faDir = currentDirectory(variant)
    let target = Double(variant.expectedDownloadBytes)
    let pollTask = Task {
      while p.completedUnitCount < 95 {
        try? await Task.sleep(nanoseconds: 250_000_000)
        if let size = directorySize(faDir) {
          let frac = max(0.0, min(1.0, Double(size) / target))
          p.completedUnitCount = Int64(5 + frac * 90)
          progress(p)
        }
        if Task.isCancelled { break }
      }
    }
    defer { pollTask.cancel() }

    // Download + load the requested variant (returns when all assets are present)
    switch variant.engine {
    case let .tdt(version):
      let models = try await AsrModels.downloadAndLoad(version: version)
      let manager = AsrManager(config: .init())
      try await manager.loadModels(models)
      self.unified = nil
      self.models = models
      self.asr = manager
    case .unified:
      // int8 is FluidAudio's default encoder and the one it verifies on M-series Macs:
      // the same WER as fp16 at half the download. Offline (15 s window) batch mode.
      let manager = UnifiedAsrManager(encoderPrecision: .int8)
      try await manager.loadModels(to: faDir.deletingLastPathComponent())
      self.asr = nil
      self.models = nil
      self.unified = manager
    }
    self.currentVariant = variant
    logger.notice("Parakeet loaded \(variant.identifier, privacy: .public); engines held: tdt=\(self.asr != nil, privacy: .public) unified=\(self.unified != nil, privacy: .public)")
    p.completedUnitCount = 100
    progress(p)
    logger.notice("Parakeet ensureLoaded completed in \(String(format: "%.2f", Date().timeIntervalSince(t0)))s")
  }

  private func directorySize(_ dir: URL) -> UInt64? {
    let fm = FileManager.default
    guard let en = fm.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: .skipsHiddenFiles) else { return nil }
    var total: UInt64 = 0
    for case let url as URL in en {
      if let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), vals.isRegularFile == true {
        total &+= UInt64(vals.fileSize ?? 0)
      }
    }
    return total
  }

  /// Transcribes with the engine of `variant`, which must be the loaded model. Throws otherwise;
  /// never uses the other engine. Callers hold the gate, so the model can't change meanwhile.
  private func transcribeLoaded(_ url: URL, variant: ParakeetModel) async throws -> String {
    guard currentVariant == variant else { throw Self.notInitialized }
    switch variant.engine {
    case .unified:
      guard let unified else { throw Self.notInitialized }
      let t0 = Date()
      logger.notice("Transcribing with Parakeet engine=unified variant=\(variant.identifier, privacy: .public) file=\(url.lastPathComponent)")
      // UnifiedAsrManager takes 16 kHz mono samples; FluidAudio's converter reads and resamples the file.
      let samples = try AudioConverter().resampleAudioFile(url)
      let text = try await unified.transcribe(samples)
      logger.info("Parakeet Unified transcription finished in \(String(format: "%.2f", Date().timeIntervalSince(t0)))s")
      return text
    case .tdt:
      guard let asr else { throw Self.notInitialized }
      let t0 = Date()
      logger.notice("Transcribing with Parakeet engine=tdt variant=\(variant.identifier, privacy: .public) file=\(url.lastPathComponent)")
      // FluidAudio 0.18 takes the decoder state from the caller. A fresh state per call keeps
      // each transcription independent, as the old API did by resetting its internal state.
      var decoderState = TdtDecoderState.make(decoderLayers: await asr.decoderLayerCount)
      let result = try await asr.transcribe(url, decoderState: &decoderState)
      logger.info("Parakeet transcription finished in \(String(format: "%.2f", Date().timeIntervalSince(t0)))s")
      return result.text
    }
  }

  private static let notInitialized = NSError(
    domain: "Parakeet", code: -1, userInfo: [NSLocalizedDescriptionKey: "Parakeet not initialized"]
  )

  // Delete cached Parakeet models from known locations and reset state
  func deleteCaches(modelName: String) async throws {
    guard let variant = ParakeetModel(rawValue: modelName) else { return }
    let fm = FileManager.default

    var removedAny = false
    for dir in modelDirectories(variant) {
      if fm.fileExists(atPath: dir.path) {
        try? fm.removeItem(at: dir)
        removedAny = true
      }
    }

    // Reset live objects so a future download can proceed cleanly
    if removedAny {
      unloadModels()
    }
  }

  private func hasEngine(for variant: ParakeetModel) -> Bool {
    switch variant.engine {
    case .tdt: return asr != nil
    case .unified: return unified != nil
    }
  }

  private func unloadModels() {
    asr = nil
    models = nil
    unified = nil
    currentVariant = nil
  }

  /// Where FluidAudio 0.18 downloads and loads this variant: `Application Support/FluidAudio/Models/<folder>`.
  private func currentDirectory(_ variant: ParakeetModel) -> URL {
    MLModelConfigurationUtils.defaultModelsDirectory(for: variant.repo)
  }

  /// Returns all candidate directories where a Parakeet model might be cached.
  /// Includes both exact matches and prefixed directories (e.g. versioned folders).
  private func modelDirectories(_ variant: ParakeetModel) -> [URL] {
    let fm = FileManager.default
    var result: [URL] = []

    for root in candidateRoots() {
      for vendor in vendorDirs {
        let base = root.appendingPathComponent(vendor, isDirectory: true)
        for name in folderNames(variant) {
          // Exact match directory
          let direct = base.appendingPathComponent(name, isDirectory: true)
          if !result.contains(direct) { result.append(direct) }
          // Prefixed directories (e.g. versioned folders)
          if let items = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles) {
            for item in items where item.lastPathComponent.hasPrefix(name) && !result.contains(item) {
              result.append(item)
            }
          }
        }
      }
    }
    return result
  }

  /// Folder names a variant's download can have: FluidAudio's current one, then Hex's model id.
  /// FluidAudio 0.18 stores Parakeet under the repo name without "-coreml"
  /// (`parakeet-tdt-0.6b-v3`); older FluidAudio used the full repo name, which is the id
  /// (`parakeet-tdt-0.6b-v3-coreml`).
  private func folderNames(_ variant: ParakeetModel) -> [String] {
    let current = currentDirectory(variant).lastPathComponent
    return current == variant.identifier ? [current] : [current, variant.identifier]
  }

  /// Moves a model downloaded by FluidAudio before 0.18 into the folder FluidAudio now loads from,
  /// so it isn't downloaded again. Does nothing when the current folder already exists.
  private func adoptLegacyDownload(_ variant: ParakeetModel) {
    let fm = FileManager.default
    let current = currentDirectory(variant)
    let legacy = current.deletingLastPathComponent().appendingPathComponent(variant.identifier, isDirectory: true)
    guard legacy.lastPathComponent != current.lastPathComponent,
          fm.fileExists(atPath: legacy.path),
          !fm.fileExists(atPath: current.path)
    else { return }
    do {
      try fm.moveItem(at: legacy, to: current)
      logger.notice("Moved Parakeet download from \(legacy.lastPathComponent) to \(current.lastPathComponent)")
    } catch {
      logger.error("Failed to move legacy Parakeet download: \(error.localizedDescription)")
    }
  }

  private func candidateRoots() -> [URL] {
    let fm = FileManager.default
    let xdg = ProcessInfo.processInfo.environment["XDG_CACHE_HOME"].flatMap { URL(fileURLWithPath: $0, isDirectory: true) }
    let appSupport = try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
    let appCache = appSupport?.appendingPathComponent("com.alasano.Hex/cache", isDirectory: true)
    let userCache = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache", isDirectory: true)
    return [xdg, appCache, appSupport, userCache].compactMap { $0 }
  }
}

/// Which FluidAudio engine transcribes a Parakeet model.
private enum ParakeetEngine {
  /// `AsrManager` with this TDT model version.
  case tdt(AsrModelVersion)
  /// `UnifiedAsrManager` (FastConformer-RNNT), offline batch mode.
  case unified
}

private extension ParakeetModel {
  var engine: ParakeetEngine {
    switch self {
    case .englishV2: return .tdt(.v2)
    case .multilingualV3: return .tdt(.v3)
    case .ultra: return .tdt(.ultra)
    case .unifiedEnglish: return .unified
    }
  }

  /// FluidAudio's Hugging Face repo for the model; its `folderName` is the download folder.
  var repo: Repo {
    switch self {
    case .englishV2: return .parakeetV2
    case .multilingualV3: return .parakeetV3
    case .ultra: return .parakeetUltra
    case .unifiedEnglish: return .parakeetUnified
    }
  }

  /// Bytes FluidAudio downloads for the model: the Hugging Face sizes of the files it fetches
  /// (checked 2026-12-15). The download progress bar fills against this.
  var expectedDownloadBytes: Int64 {
    switch self {
    case .englishV2: return 464_413_250
    case .multilingualV3: return 483_257_242 // int8 encoder, JointDecisionv3
    case .ultra: return 632_314_500
    case .unifiedEnglish: return 614_082_275 // offline int8 encoder, decoder, joint, vocab
    }
  }
}

#else

actor ParakeetClient {
  func isModelAvailable(_ modelName: String) async -> Bool { false }
  func ensureLoaded(modelName: String, progress: @escaping (Progress) -> Void) async throws {
    throw NSError(
      domain: "Parakeet",
      code: -2,
      userInfo: [NSLocalizedDescriptionKey: "Parakeet support not linked. Add Swift Package: https://github.com/FluidInference/FluidAudio.git and link FluidAudio to Hex."]
    )
  }
  func transcribe(_ url: URL, modelName: String, progress: @escaping (Progress) -> Void) async throws -> String {
    throw NSError(domain: "Parakeet", code: -3, userInfo: [NSLocalizedDescriptionKey: "Parakeet not available"])
  }
  func deleteCaches(modelName: String) async throws {}
}

#endif
