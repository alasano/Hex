//
//  TranscriptionFeature.swift
//  Hex
//
//  Created by Kit Langton on 1/24/25.
//

import ComposableArchitecture
import CoreGraphics
import Foundation
import HexCore
import Inject
import SwiftUI
import WhisperKit

private let transcriptionFeatureLogger = HexLog.transcription

@Reducer
struct TranscriptionFeature {
  @ObservableState
  struct State {
    var isRecording: Bool = false
    var isTranscribing: Bool = false
    var isPrewarming: Bool = false
    var isTransformingAI: Bool = false
    var isAITransformRecording: Bool = false
    var isShowingAIPromptWarning: Bool = false
    /// The AI key is down for a Local press that started no recording: its disk check is still
    /// running, or it was rejected because the model is missing. Its release must not stop another
    /// recording.
    var isLocalAIPressUnstarted: Bool = false
    var error: String?
    var recordingStartTime: Date?
    var meter: Meter = .init(averagePower: 0, peakPower: 0)
    var sourceAppBundleID: String?
    var sourceAppName: String?
    @Shared(.hexSettings) var hexSettings: HexSettings
    @Shared(.isRemappingScratchpadFocused) var isRemappingScratchpadFocused: Bool = false
    @Shared(.modelBootstrapState) var modelBootstrapState: ModelBootstrapState
    @Shared(.transcriptionHistory) var transcriptionHistory: TranscriptionHistory
  }

  enum Action {
    case task
    case audioLevelUpdated(Meter)

    // Hotkey actions
    case hotKeyPressed
    case hotKeyReleased

    // AI hotkey actions
    case aiHotKeyPressed
    case aiHotKeyReleased

    // Recording flow
    case startRecording
    case stopRecording

    // Cancel/discard flow
    case cancel   // Explicit cancellation with sound
    case discard  // Silent discard (too short/accidental)

    // Transcription result flow
    case transcriptionResult(String, URL)
    case transcriptionError(Error, URL?)

    // AI Transform result flow
    case aiTransformResult(String, URL, TimeInterval)
    case aiTransformError(Error, String, URL, TimeInterval)  // (error, originalText, audioURL, duration)

    // Model availability
    case modelMissing

    // AI hotkey with a local model
    case aiLocalModelChecked(modelID: String, isDownloaded: Bool)
    case startLocalAIRecording(modelID: String)
    /// Local AI Transforms is chosen but its model is missing. `AppFeature` opens the Local list.
    case localAIModelMissing
  }

  enum CancelID {
    case metering
    case transcription
    /// The disk check between the AI hotkey press and the start of a local AI recording.
    case localModelCheck
    /// Loading the local model while the user speaks. Kept apart from `transcription`, which
    /// Escape and `.cancel` cancel, so a cancelled recording leaves the load alone.
    case localModelPreload
  }

  @Dependency(\.transcription) var transcription
  @Dependency(\.recording) var recording
  @Dependency(\.pasteboard) var pasteboard
  @Dependency(\.keyEventMonitor) var keyEventMonitor
  @Dependency(\.soundEffects) var soundEffect
  @Dependency(\.sleepManagement) var sleepManagement
  @Dependency(\.date.now) var now
  @Dependency(\.transcriptPersistence) var transcriptPersistence
  @Dependency(\.openAI) var openAI
  @Dependency(\.localLLM) var localLLM

  var body: some ReducerOf<Self> {
    Reduce { state, action in
      switch action {
      // MARK: - Lifecycle / Setup

      case .task:
        // Starts two concurrent effects:
        // 1) Observing audio meter
        // 2) Monitoring hot key events
        // 3) Priming the recorder for instant startup
        return .merge(
          startMeteringEffect(),
          startHotKeyMonitoringEffect(),
          warmUpRecorderEffect()
        )

      // MARK: - Metering

      case let .audioLevelUpdated(meter):
        state.meter = meter
        return .none

      // MARK: - HotKey Flow

      case .hotKeyPressed:
        // If we're transcribing, send a cancel first. Otherwise start recording immediately.
        // We'll decide later (on release) whether to keep or discard the recording.
        return handleHotKeyPressed(isTranscribing: state.isTranscribing)

      case .hotKeyReleased:
        // If we're currently recording, then stop. Otherwise, just cancel
        // the delayed "startRecording" effect if we never actually started.
        return handleHotKeyReleased(isRecording: state.isRecording)

      // MARK: - AI HotKey Flow

      case .aiHotKeyPressed:
        return handleAIHotKeyPressed(&state)

      case .aiHotKeyReleased:
        return handleAIHotKeyReleased(&state)

      case let .aiLocalModelChecked(modelID, isDownloaded):
        guard isDownloaded else {
          // The press stays marked unstarted, so its release only clears the mark.
          return localAIModelMissingEffect(modelID: modelID)
        }
        state.isLocalAIPressUnstarted = false
        state.isAITransformRecording = true
        let maybeCancel = state.isTranscribing ? Effect.send(Action.cancel) : .none
        return .merge(maybeCancel, .send(.startLocalAIRecording(modelID: modelID)))

      case let .startLocalAIRecording(modelID):
        return handleStartRecording(&state, preloadLocalModelID: modelID)

      case .localAIModelMissing:
        return .none

      // MARK: - Recording Flow

      case .startRecording:
        return handleStartRecording(&state)

      case .stopRecording:
        return handleStopRecording(&state)

      // MARK: - Transcription Results

      case let .transcriptionResult(result, audioURL):
        return handleTranscriptionResult(&state, result: result, audioURL: audioURL)

      case let .transcriptionError(error, audioURL):
        return handleTranscriptionError(&state, error: error, audioURL: audioURL)

      case let .aiTransformResult(transformedText, audioURL, duration):
        return handleAITransformResult(&state, transformedText: transformedText, audioURL: audioURL, duration: duration)

      case let .aiTransformError(error, originalText, audioURL, duration):
        return handleAITransformError(&state, error: error, originalText: originalText, audioURL: audioURL, duration: duration)

      case .modelMissing:
        return .none

      // MARK: - Cancel/Discard Flow

      case .cancel:
        // Only cancel if we're in the middle of recording, transcribing, or post-processing.
        // A local AI recording that hasn't started yet is dropped either way.
        guard state.isRecording || state.isTranscribing else {
          return .cancel(id: CancelID.localModelCheck)
        }
        return .merge(.cancel(id: CancelID.localModelCheck), handleCancel(&state))

      case .discard:
        // Silent discard for quick/accidental recordings
        guard state.isRecording else {
          return .cancel(id: CancelID.localModelCheck)
        }
        return handleDiscard(&state)
      }
    }
  }
}

// MARK: - Effects: Metering & HotKey

private extension TranscriptionFeature {
  /// Effect to begin observing the audio meter.
  func startMeteringEffect() -> Effect<Action> {
    .run { send in
      for await meter in await recording.observeAudioLevel() {
        await send(.audioLevelUpdated(meter))
      }
    }
    .cancellable(id: CancelID.metering, cancelInFlight: true)
  }

  /// Effect to start monitoring hotkey events through the `keyEventMonitor`.
  func startHotKeyMonitoringEffect() -> Effect<Action> {
    .run { send in
      var hotKeyProcessor: HotKeyProcessor = .init(hotkey: HotKey(key: nil, modifiers: [.option]))
      var aiHotKeyProcessor: HotKeyProcessor = .init(hotkey: HotKey(key: nil, modifiers: []))
      @Shared(.isSettingHotKey) var isSettingHotKey: Bool
      @Shared(.isSettingAITransformHotkey) var isSettingAITransformHotkey: Bool
      @Shared(.hexSettings) var hexSettings: HexSettings

      // Handle incoming input events (keyboard and mouse)
      let token = keyEventMonitor.handleInputEvent { inputEvent in
        // Skip if the user is currently setting any hotkey
        if isSettingHotKey || isSettingAITransformHotkey {
          return false
        }

        // Always keep hotKeyProcessor in sync with current user hotkey preference
        hotKeyProcessor.hotkey = hexSettings.hotkey
        hotKeyProcessor.useDoubleTapOnly = hexSettings.useDoubleTapOnly
        hotKeyProcessor.minimumKeyTime = hexSettings.minimumKeyTime

        // Keep AI hotkey processor in sync
        let hasAIHotkey = hexSettings.aiTransformHotkey != nil
        if let aiHotkey = hexSettings.aiTransformHotkey {
          aiHotKeyProcessor.hotkey = aiHotkey
          aiHotKeyProcessor.minimumKeyTime = hexSettings.minimumKeyTime
        }

        switch inputEvent {
        case .keyboard(let keyEvent):
          // If Escape is pressed with no modifiers while idle, let's treat that as `cancel`.
          if keyEvent.key == .escape, keyEvent.modifiers.isEmpty,
             hotKeyProcessor.state == .idle, aiHotKeyProcessor.state == .idle
          {
            Task { await send(.cancel) }
            return false
          }

          // Process both hotkey processors so they maintain internal state
          let aiResult = hasAIHotkey ? aiHotKeyProcessor.process(keyEvent: keyEvent) : nil
          let mainResult = hotKeyProcessor.process(keyEvent: keyEvent)

          // AI hotkey takes priority if it produced an action
          if let aiResult, hasAIHotkey {
            switch aiResult {
            case .startRecording:
              if aiHotKeyProcessor.state == .doubleTapLock {
                Task { await send(.aiHotKeyPressed) }
              } else {
                Task { await send(.aiHotKeyPressed) }
              }
              return keyEvent.key != nil

            case .stopRecording:
              Task { await send(.aiHotKeyReleased) }
              return false

            case .cancel:
              Task { await send(.cancel) }
              return true

            case .discard:
              Task { await send(.discard) }
              return false
            }
          }

          // Fall through to main hotkey
          if let mainResult {
            switch mainResult {
            case .startRecording:
              if hotKeyProcessor.state == .doubleTapLock {
                Task { await send(.startRecording) }
              } else {
                Task { await send(.hotKeyPressed) }
              }
              return hexSettings.useDoubleTapOnly || keyEvent.key != nil

            case .stopRecording:
              Task { await send(.hotKeyReleased) }
              return false

            case .cancel:
              Task { await send(.cancel) }
              return true

            case .discard:
              Task { await send(.discard) }
              return false
            }
          }

          // Neither processor produced an action
          if let pressedKey = keyEvent.key,
             pressedKey == hotKeyProcessor.hotkey.key,
             keyEvent.modifiers == hotKeyProcessor.hotkey.modifiers
          {
            return true
          }
          return false

        case .mouseClick:
          // Process mouse clicks for both processors
          let aiMouseResult = hasAIHotkey ? aiHotKeyProcessor.processMouseClick() : nil
          let mainMouseResult = hotKeyProcessor.processMouseClick()

          // Check AI hotkey first
          if let aiMouseResult, hasAIHotkey {
            switch aiMouseResult {
            case .cancel:
              Task { await send(.cancel) }
              return false
            case .discard:
              Task { await send(.discard) }
              return false
            default:
              break
            }
          }

          // Then main hotkey
          switch mainMouseResult {
          case .cancel:
            Task { await send(.cancel) }
            return false
          case .discard:
            Task { await send(.discard) }
            return false
          case .startRecording, .stopRecording, .none:
            return false
          }
        }
      }

      defer { token.cancel() }

      await withTaskCancellationHandler {
        while !Task.isCancelled {
          try? await Task.sleep(for: .seconds(60))
        }
      } onCancel: {
        token.cancel()
      }
    }
  }

  func warmUpRecorderEffect() -> Effect<Action> {
    .run { _ in
      await recording.warmUpRecorder()
    }
  }
}

// MARK: - HotKey Press/Release Handlers

private extension TranscriptionFeature {
  func handleHotKeyPressed(isTranscribing: Bool) -> Effect<Action> {
    // If already transcribing, cancel first. Otherwise start recording immediately.
    let maybeCancel = isTranscribing ? Effect.send(Action.cancel) : .none
    let startRecording = Effect.send(Action.startRecording)
    return .merge(maybeCancel, startRecording)
  }

  func handleHotKeyReleased(isRecording: Bool) -> Effect<Action> {
    // Always stop recording when hotkey is released
    return isRecording ? .send(.stopRecording) : .none
  }

  func handleAIHotKeyPressed(_ state: inout State) -> Effect<Action> {
    let prompt = state.hexSettings.aiTransformPrompt
    if prompt.isEmpty {
      // No prompt configured — show warning and play error sound
      state.isShowingAIPromptWarning = true
      return .run { _ in soundEffect.play(.cancel) }
    }

    switch AITransformRoute(
      runLocation: state.hexSettings.aiRunLocation,
      localModelID: state.hexSettings.aiLocalModelID
    ) {
    case .api:
      // Prompt is set — mark this as an AI transform recording and start normally
      state.isLocalAIPressUnstarted = false
      state.isAITransformRecording = true
      return handleHotKeyPressed(isTranscribing: state.isTranscribing)

    case .localModelMissing:
      state.isLocalAIPressUnstarted = true
      return localAIModelMissingEffect(modelID: state.hexSettings.aiLocalModelID)

    case let .local(modelID):
      // Recording starts only once the model is known to be on disk (`aiLocalModelChecked`).
      state.isLocalAIPressUnstarted = true
      return .run { [localLLM] send in
        let isDownloaded = await localLLM.isDownloaded(modelID)
        await send(.aiLocalModelChecked(modelID: modelID, isDownloaded: isDownloaded))
      }
      .cancellable(id: CancelID.localModelCheck, cancelInFlight: true)
    }
  }

  func handleAIHotKeyReleased(_ state: inout State) -> Effect<Action> {
    if state.isShowingAIPromptWarning {
      state.isShowingAIPromptWarning = false
      return .none
    }
    if state.isLocalAIPressUnstarted {
      // This press recorded nothing, so there is nothing of its own to stop. A recording that is
      // running belongs to another press. If the disk check is still running, it starts nothing.
      state.isLocalAIPressUnstarted = false
      return .cancel(id: CancelID.localModelCheck)
    }
    return .merge(
      .cancel(id: CancelID.localModelCheck),
      handleHotKeyReleased(isRecording: state.isRecording)
    )
  }

  func localAIModelMissingEffect(modelID: String) -> Effect<Action> {
    HexLog.ai.notice("AI hotkey pressed but the local model isn't downloaded: '\(modelID, privacy: .public)'")
    return .merge(
      .send(.localAIModelMissing),
      .run { _ in soundEffect.play(.cancel) }
    )
  }
}

// MARK: - Recording Handlers

private extension TranscriptionFeature {
  func handleStartRecording(_ state: inout State, preloadLocalModelID: String? = nil) -> Effect<Action> {
    guard state.modelBootstrapState.isModelReady else {
      // No recording starts, so an AI press must not leave its mark for the next dictation.
      state.isAITransformRecording = false
      return .merge(
        .send(.modelMissing),
        .run { _ in soundEffect.play(.cancel) }
      )
    }
    state.isRecording = true
    let startTime = Date()
    state.recordingStartTime = startTime
    
    // Capture the active application
    if let activeApp = NSWorkspace.shared.frontmostApplication {
      state.sourceAppBundleID = activeApp.bundleIdentifier
      state.sourceAppName = activeApp.localizedName
    }
    transcriptionFeatureLogger.notice("Recording started at \(startTime.ISO8601Format())")

    // Prevent system sleep during recording
    let startRecording: Effect<Action> = .run { [sleepManagement, preventSleep = state.hexSettings.preventSystemSleep] send in
      // Play sound immediately for instant feedback
      soundEffect.play(.startRecording)

      if preventSleep {
        await sleepManagement.preventSleep(reason: "Hex Voice Recording")
      }
      await recording.startRecording()
    }

    guard let preloadLocalModelID else { return startRecording }
    // Load the local model while the user speaks, so the transform doesn't wait for it.
    let preload: Effect<Action> = .run { [localLLM] _ in
      do {
        try await localLLM.preload(preloadLocalModelID)
      } catch is CancellationError {
        // A later AI press replaced this preload (`cancelInFlight`); that one loads the model.
        HexLog.ai.debug("Local model preload cancelled")
      } catch {
        HexLog.ai.error("Local model preload failed: \(error.localizedDescription, privacy: .public)")
      }
    }
    .cancellable(id: CancelID.localModelPreload, cancelInFlight: true)
    return .merge(startRecording, preload)
  }

  func handleStopRecording(_ state: inout State) -> Effect<Action> {
    state.isRecording = false
    
    let stopTime = now
    let startTime = state.recordingStartTime
    let duration = startTime.map { stopTime.timeIntervalSince($0) } ?? 0

    let decision = RecordingDecisionEngine.decide(
      .init(
        hotkey: state.hexSettings.hotkey,
        minimumKeyTime: state.hexSettings.minimumKeyTime,
        recordingStartTime: state.recordingStartTime,
        currentTime: stopTime
      )
    )

    let startStamp = startTime?.ISO8601Format() ?? "nil"
    let stopStamp = stopTime.ISO8601Format()
    let minimumKeyTime = state.hexSettings.minimumKeyTime
    let hotkeyHasKey = state.hexSettings.hotkey.key != nil
    transcriptionFeatureLogger.notice(
      "Recording stopped duration=\(String(format: "%.3f", duration))s start=\(startStamp) stop=\(stopStamp) decision=\(String(describing: decision)) minimumKeyTime=\(String(format: "%.2f", minimumKeyTime)) hotkeyHasKey=\(hotkeyHasKey)"
    )

    guard decision == .proceedToTranscription else {
      // If the user recorded for less than minimumKeyTime and the hotkey is modifier-only,
      // discard the audio to avoid accidental triggers.
      transcriptionFeatureLogger.notice("Discarding short recording per decision \(String(describing: decision))")
      // Nothing is transcribed, so an AI press must not leave its mark for the next dictation.
      state.isAITransformRecording = false
      return .run { _ in
        let url = await recording.stopRecording()
        try? FileManager.default.removeItem(at: url)
      }
    }

    // Otherwise, proceed to transcription
    state.isTranscribing = true
    state.error = nil
    let model = state.hexSettings.selectedModel
    let language = state.hexSettings.outputLanguage

    state.isPrewarming = true

    return .run { [sleepManagement] send in
      // Stop recording FIRST so the actor call arrives before any
      // subsequent startRecording from a rapid re-press. Pre-work
      // (sleep/sound) delays the call and causes out-of-order arrival.
      var audioURL: URL?
      do {
        let capturedURL = await recording.stopRecording()
        audioURL = capturedURL

        await sleepManagement.allowSleep()
        soundEffect.play(.stopRecording)

        // Create transcription options with the selected language
        // Note: cap concurrency to avoid audio I/O overloads on some Macs
        let decodeOptions = DecodingOptions(
          language: language,
          detectLanguage: language == nil, // Only auto-detect if no language specified
          chunkingStrategy: .vad,
        )
        
        let result = try await transcription.transcribe(capturedURL, model, decodeOptions) { _ in }
        
        transcriptionFeatureLogger.notice("Transcribed audio from \(capturedURL.lastPathComponent) to text length \(result.count)")
        await send(.transcriptionResult(result, capturedURL))
      } catch {
        transcriptionFeatureLogger.error("Transcription failed: \(error.localizedDescription)")
        await send(.transcriptionError(error, audioURL))
      }
    }
    .cancellable(id: CancelID.transcription)
  }
}

// MARK: - Transcription Handlers

private extension TranscriptionFeature {
  func handleTranscriptionResult(
    _ state: inout State,
    result: String,
    audioURL: URL
  ) -> Effect<Action> {
    state.isTranscribing = false
    state.isPrewarming = false

    // Check for force quit command (emergency escape hatch)
    if ForceQuitCommandDetector.matches(result) {
      transcriptionFeatureLogger.fault("Force quit voice command recognized; terminating Hex.")
      return .run { _ in
        try? FileManager.default.removeItem(at: audioURL)
        await MainActor.run {
          NSApp.terminate(nil)
        }
      }
    }

    // If empty text, nothing else to do
    guard !result.isEmpty else {
      return .none
    }

    let duration = state.recordingStartTime.map { Date().timeIntervalSince($0) } ?? 0

    transcriptionFeatureLogger.info("Raw transcription: '\(result)'")
    let remappings = state.hexSettings.wordRemappings
    let removalsEnabled = state.hexSettings.wordRemovalsEnabled
    let removals = state.hexSettings.wordRemovals
    let modifiedResult: String
    if state.isRemappingScratchpadFocused {
      modifiedResult = result
      transcriptionFeatureLogger.info("Scratchpad focused; skipping word modifications")
    } else {
      var output = result
      if removalsEnabled {
        let removedResult = WordRemovalApplier.apply(output, removals: removals)
        if removedResult != output {
          let enabledRemovalCount = removals.filter(\.isEnabled).count
          transcriptionFeatureLogger.info("Applied \(enabledRemovalCount) word removal(s)")
        }
        output = removedResult
      }
      if state.hexSettings.convertSpokenYearsToDigits {
        let convertedYearResult = YearWordConverter.apply(output)
        if convertedYearResult != output {
          transcriptionFeatureLogger.info("Applied spoken year to digit conversion")
        }
        output = convertedYearResult
      }
      if state.hexSettings.convertNumberWordsToDigits {
        let convertedResult = NumberWordConverter.apply(output)
        if convertedResult != output {
          transcriptionFeatureLogger.info("Applied number word to digit conversion")
        }
        output = convertedResult
      }
      let remappedResult = WordRemappingApplier.apply(output, remappings: remappings)
      if remappedResult != output {
        transcriptionFeatureLogger.info("Applied \(remappings.count) word remapping(s)")
      }
      modifiedResult = remappedResult
    }

    guard !modifiedResult.isEmpty else {
      return .none
    }

    // Check if this recording was triggered by the AI hotkey
    let shouldApplyAITransform = state.isAITransformRecording
    let aiTransformPrompt = state.hexSettings.aiTransformPrompt

    if shouldApplyAITransform && !aiTransformPrompt.isEmpty {
      state.isTransformingAI = true
      let provider = state.hexSettings.aiProviderType
      let baseURL = state.hexSettings.aiCompatibleBaseURL
      let modelName = state.hexSettings.activeAIModelName
      let reasoningEffort = state.hexSettings.activeAIReasoningEffort
      let serviceTier = state.hexSettings.activeAIServiceTier
      let maxOutputTokens = state.hexSettings.aiMaxOutputTokens
      let runLocation = state.hexSettings.aiRunLocation
      let localModelID = state.hexSettings.aiLocalModelID

      switch runLocation {
      case .local:
        transcriptionFeatureLogger.info("Starting AI transformation (local model: \(localModelID))")
      case .api:
        transcriptionFeatureLogger.info("Starting AI transformation (provider: \(provider.rawValue), model: \(modelName))")
      }

      return .run { [openAI, localLLM] send in
        do {
          let transformedText: String
          switch runLocation {
          case .local:
            transformedText = try await localLLM.transform(modifiedResult, aiTransformPrompt, localModelID)
          case .api:
            transformedText = try await openAI.transformText(modifiedResult, aiTransformPrompt, provider, baseURL, modelName, reasoningEffort, serviceTier, maxOutputTokens)
          }
          await send(.aiTransformResult(transformedText, audioURL, duration))
        } catch {
          HexLog.ai.error("AI transformation failed: \(error.localizedDescription, privacy: .public)")
          await send(.aiTransformError(error, modifiedResult, audioURL, duration))
        }
      }
      .cancellable(id: CancelID.transcription)
    }

    // No AI transform - proceed with normal finalization
    state.isAITransformRecording = false
    let sourceAppBundleID = state.sourceAppBundleID
    let sourceAppName = state.sourceAppName
    let transcriptionHistory = state.$transcriptionHistory

    return .run { send in
      do {
        try await finalizeRecordingAndStoreTranscript(
          result: modifiedResult,
          duration: duration,
          sourceAppBundleID: sourceAppBundleID,
          sourceAppName: sourceAppName,
          audioURL: audioURL,
          transcriptionHistory: transcriptionHistory
        )
      } catch {
        await send(.transcriptionError(error, audioURL))
      }
    }
    .cancellable(id: CancelID.transcription)
  }

  func handleTranscriptionError(
    _ state: inout State,
    error: Error,
    audioURL: URL?
  ) -> Effect<Action> {
    state.isTranscribing = false
    state.isPrewarming = false
    state.error = error.localizedDescription

    if let audioURL {
      try? FileManager.default.removeItem(at: audioURL)
    }

    return .none
  }

  func handleAITransformResult(
    _ state: inout State,
    transformedText: String,
    audioURL: URL,
    duration: TimeInterval
  ) -> Effect<Action> {
    state.isTransformingAI = false
    state.isAITransformRecording = false

    transcriptionFeatureLogger.info("AI transformation complete: '\(transformedText.prefix(100), privacy: .private)...'")

    let sourceAppBundleID = state.sourceAppBundleID
    let sourceAppName = state.sourceAppName
    let transcriptionHistory = state.$transcriptionHistory

    return .run { send in
      do {
        try await finalizeRecordingAndStoreTranscript(
          result: transformedText,
          duration: duration,
          sourceAppBundleID: sourceAppBundleID,
          sourceAppName: sourceAppName,
          audioURL: audioURL,
          transcriptionHistory: transcriptionHistory
        )
      } catch {
        await send(.transcriptionError(error, audioURL))
      }
    }
    .cancellable(id: CancelID.transcription)
  }

  func handleAITransformError(
    _ state: inout State,
    error: Error,
    originalText: String,
    audioURL: URL,
    duration: TimeInterval
  ) -> Effect<Action> {
    state.isTransformingAI = false
    state.isAITransformRecording = false

    // Fall back to original text on AI transform failure
    transcriptionFeatureLogger.warning("AI transformation failed, using original text: \(error.localizedDescription)")

    let sourceAppBundleID = state.sourceAppBundleID
    let sourceAppName = state.sourceAppName
    let transcriptionHistory = state.$transcriptionHistory

    return .run { send in
      do {
        try await finalizeRecordingAndStoreTranscript(
          result: originalText,
          duration: duration,
          sourceAppBundleID: sourceAppBundleID,
          sourceAppName: sourceAppName,
          audioURL: audioURL,
          transcriptionHistory: transcriptionHistory
        )
      } catch {
        await send(.transcriptionError(error, audioURL))
      }
    }
    .cancellable(id: CancelID.transcription)
  }

  /// Move file to permanent location, create a transcript record, paste text, and play sound.
  func finalizeRecordingAndStoreTranscript(
    result: String,
    duration: TimeInterval,
    sourceAppBundleID: String?,
    sourceAppName: String?,
    audioURL: URL,
    transcriptionHistory: Shared<TranscriptionHistory>
  ) async throws {
    @Shared(.hexSettings) var hexSettings: HexSettings

    if hexSettings.saveTranscriptionHistory {
      let transcript = try await transcriptPersistence.save(
        result,
        audioURL,
        duration,
        sourceAppBundleID,
        sourceAppName
      )

      transcriptionHistory.withLock { history in
        history.history.insert(transcript, at: 0)

        if let maxEntries = hexSettings.maxHistoryEntries, maxEntries > 0 {
          while history.history.count > maxEntries {
            if let removedTranscript = history.history.popLast() {
              Task {
                 try? await transcriptPersistence.deleteAudio(removedTranscript)
              }
            }
          }
        }
      }
    } else {
      try? FileManager.default.removeItem(at: audioURL)
    }

    await pasteboard.paste(result)
    soundEffect.play(.pasteTranscript)
  }
}

// MARK: - Cancel/Discard Handlers

private extension TranscriptionFeature {
  func handleCancel(_ state: inout State) -> Effect<Action> {
    state.isTranscribing = false
    state.isRecording = false
    state.isPrewarming = false
    state.isTransformingAI = false
    state.isAITransformRecording = false

    return .merge(
      .cancel(id: CancelID.transcription),
      .run { [sleepManagement] _ in
        // Stop recording FIRST so the actor call arrives before any
        // subsequent startRecording from a rapid re-press.
        let url = await recording.stopRecording()
        try? FileManager.default.removeItem(at: url)
        await sleepManagement.allowSleep()
        soundEffect.play(.cancel)
      }
    )
  }

  func handleDiscard(_ state: inout State) -> Effect<Action> {
    state.isRecording = false
    state.isPrewarming = false
    state.isAITransformRecording = false

    // Silently discard - no sound effect
    return .run { [sleepManagement] _ in
      // Stop recording FIRST so the actor call arrives before any
      // subsequent startRecording from a rapid re-press.
      let url = await recording.stopRecording()
      try? FileManager.default.removeItem(at: url)
      await sleepManagement.allowSleep()
    }
  }
}

// MARK: - View

struct TranscriptionView: View {
  @Bindable var store: StoreOf<TranscriptionFeature>
  @ObserveInjection var inject

  var status: TranscriptionIndicatorView.Status {
    if store.isShowingAIPromptWarning {
      return .aiPromptWarning
    } else if store.isTransformingAI {
      return .transformingAI
    } else if store.isTranscribing {
      return .transcribing
    } else if store.isRecording {
      return .recording
    } else if store.isPrewarming {
      return .prewarming
    } else {
      return .hidden
    }
  }

  var body: some View {
    TranscriptionIndicatorView(
      status: status,
      meter: store.meter
    )
    .task {
      await store.send(.task).finish()
    }
    .enableInjection()
  }
}

// MARK: - Force Quit Command

private enum ForceQuitCommandDetector {
  static func matches(_ text: String) -> Bool {
    let normalized = normalize(text)
    return normalized == "force quit hex now" || normalized == "force quit hex"
  }

  private static func normalize(_ text: String) -> String {
    text
      .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
      .components(separatedBy: CharacterSet.alphanumerics.inverted)
      .filter { !$0.isEmpty }
      .joined(separator: " ")
  }
}
