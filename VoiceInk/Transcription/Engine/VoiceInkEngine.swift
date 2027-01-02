import Foundation
import SwiftUI
import AVFoundation
import SwiftData
import AppKit
import os

@MainActor
class VoiceInkEngine: NSObject, ObservableObject {
    @Published var recordingState: RecordingState = .idle
    @Published var shouldCancelRecording = false
    // @Published: the recorder panels render the live preview from this; a plain stored
    // property never invalidated SwiftUI, so the live transcript never appeared.
    @Published var partialTranscript: String = ""
    var currentSession: TranscriptionSession?
    private var activeRecordingStartID: UUID?
    private var activePipelineTranscriptionID: UUID?
    private var canceledPipelineTranscriptionIDs = Set<UUID>()

    let recorder = Recorder()
    var recordedFile: URL? = nil
    var pendingSelectionEditTask: Task<SelectionEditCapture?, Never>?
    private var recordingTargetApp: NSRunningApplication?
    private var pendingModelSelection: Task<Bool, Never>?
    /// Model preload + context capture at recording start; cancelled at session end so a
    /// late capture can't repopulate contexts the teardown just cleared.
    private var sessionPreloadTask: Task<Void, Never>?
    let recordingsDirectory: URL

    // Injected managers
    let whisperModelManager: WhisperModelManager
    let transcriptionModelManager: TranscriptionModelManager
    weak var recorderUIManager: RecorderUIManager?

    let modelContext: ModelContext
    internal let serviceRegistry: TranscriptionServiceRegistry
    let enhancementService: AIEnhancementService?
    private let pipeline: TranscriptionPipeline

    let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "VoiceInkEngine")

    init(
        modelContext: ModelContext,
        whisperModelManager: WhisperModelManager,
        transcriptionModelManager: TranscriptionModelManager,
        enhancementService: AIEnhancementService? = nil
    ) {
        self.modelContext = modelContext
        self.whisperModelManager = whisperModelManager
        self.transcriptionModelManager = transcriptionModelManager
        self.enhancementService = enhancementService

        let appSupportDirectory = (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSTemporaryDirectory()))
            .appendingPathComponent("com.prakashjoshipax.VoiceInk")
        self.recordingsDirectory = appSupportDirectory.appendingPathComponent("Recordings")

        self.serviceRegistry = TranscriptionServiceRegistry(
            modelProvider: whisperModelManager,
            modelsDirectory: whisperModelManager.modelsDirectory,
            modelContext: modelContext
        )
        self.pipeline = TranscriptionPipeline(
            modelContext: modelContext,
            serviceRegistry: serviceRegistry,
            enhancementService: enhancementService
        )

        super.init()

        if let enhancementService {
            PowerModeSessionManager.shared.configure(engine: self, enhancementService: enhancementService)
        }

        setupNotifications()
        createRecordingsDirectoryIfNeeded()

        recorder.onRecordingFailed = { [weak self] _ in
            // The recorder already stopped itself and notified the user; the engine
            // must leave .recording or the next stop transcribes the truncated WAV
            // as if it were complete, over a dead capture the whole time.
            Task { @MainActor in
                guard let self, self.recordingState == .recording || self.recordingState == .starting else { return }
                self.logger.error("Recording failed mid-flight (hardware); cancelling session")
                await self.cancelRecording()
                // cancelRecording does not own the recorder panels.
                self.recorderUIManager?.isMiniRecorderVisible = false
            }
        }
    }

    private func createRecordingsDirectoryIfNeeded() {
        do {
            try FileManager.default.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true, attributes: nil)
        } catch {
            logger.error("❌ Error creating recordings directory: \(error.localizedDescription, privacy: .public)")
        }
    }

    func getEnhancementService() -> AIEnhancementService? {
        return enhancementService
    }

    // MARK: - Toggle Record

    func toggleRecord(powerModeId: UUID? = nil) async {
        logger.notice("toggleRecord called – state=\(String(describing: self.recordingState), privacy: .public)")

        if recordingState == .starting {
            logger.notice("toggleRecord: cancelling in-flight recording start")
            await cancelRecording()
            return
        }

        if recordingState == .recording {
            let targetApp = recordingTargetApp
            let selection = pendingModelSelection
            pendingModelSelection = nil
            activeRecordingStartID = nil
            partialTranscript = ""
            recordingState = .transcribing
            await recorder.recordReleaseTail { self.shouldCancelRecording }
            await recorder.stopRecording()
            if await selection?.value == false {
                shouldCancelRecording = true
                recorder.onAudioChunk = nil
                await recorderUIManager?.dismissMiniRecorder()
            }

            if let recordedFile {
                if !shouldCancelRecording {
                    let transcription = makeRecordingTranscription(
                        for: recordedFile,
                        text: "",
                        duration: 0,
                        transcriptionStatus: .pending
                    )
                    modelContext.insert(transcription)
                    do {
                        try modelContext.save()
                        NotificationCenter.default.post(name: .transcriptionCreated, object: transcription)
                    } catch {
                        logger.error("❌ Failed to save pending transcription: \(error.localizedDescription, privacy: .public)")
                    }

                    let selectionEdit = await pendingSelectionEditTask?.value
                    pendingSelectionEditTask = nil
                    await runPipeline(on: transcription, audioURL: recordedFile, selectionEdit: selectionEdit, targetApp: targetApp)
                } else {
                    // Cancel landed while stopRecording() was suspended. Mirror the cancelRecording
                    // .recording path: finishActiveRecorderCancellation() alone doesn't restore the
                    // power-mode session or clear captured contexts, so pair it with finishRecorderSession().
                    pendingSelectionEditTask = nil
                    await finishActiveRecorderCancellation()
                    await finishRecorderSession()
                }
            } else {
                cancelCurrentSession()
                if !shouldCancelRecording {
                    logger.error("❌ No recorded file found after stopping recording")
                }
                pendingSelectionEditTask = nil
                recordingState = .idle
                await cleanupResources()
            }
        } else {
            logger.notice("toggleRecord: entering start-recording branch")
            // Capture the keyboard layout now, while the target app still owns the input
            // source, so language-matching reflects what the user is typing in.
            KeyboardLayoutLanguageService.captureCurrentLayout()
            recordingTargetApp = NSWorkspace.shared.frontmostApplication
            guard transcriptionModelManager.currentTranscriptionModel != nil else {
                NotificationManager.shared.showNotification(title: String(localized: "No AI Model Selected"), type: .error)
                return
            }
            activePipelineTranscriptionID = nil
            shouldCancelRecording = false
            partialTranscript = ""

            requestRecordPermission { [self] granted in
                if granted {
                    Task { @MainActor [self] in
                        let startID = UUID()
                        self.activeRecordingStartID = startID

                        do {
                            let fileName = "\(UUID().uuidString).wav"
                            let permanentURL = self.recordingsDirectory.appendingPathComponent(fileName)
                            self.recordedFile = permanentURL

                            let chunkRouter = AudioChunkRouter()
                            self.recorder.onAudioChunk = { data in
                                chunkRouter.handle(data)
                            }

                            self.recordingState = .starting
                            self.logger.notice("toggleRecord: state=starting, starting audio hardware")
                            self.recorder.scheduleSystemMute()

                            try await self.recorder.startRecording(toOutputFile: permanentURL)

                            guard self.activeRecordingStartID == startID,
                                  self.recorderUIManager?.isMiniRecorderVisible ?? false,
                                  !self.shouldCancelRecording else {
                                let shouldKeepRecordingFile = self.shouldCancelRecording
                                if self.activeRecordingStartID == startID {
                                    await self.recorder.stopRecording()
                                    if !shouldKeepRecordingFile {
                                        self.recordedFile = nil
                                    }
                                    self.recordingState = .idle
                                    self.activeRecordingStartID = nil
                                }
                                return
                            }

                            let selection = Task { @MainActor in
                                await ActiveWindowService.shared.applyConfiguration(powerModeId: powerModeId)
                                return self.transcriptionModelManager.currentTranscriptionModel != nil
                            }
                            self.pendingModelSelection = selection
                            self.recordingState = .recording
                            self.logger.notice("toggleRecord: recording started successfully, state=recording")

                            // Retire the previous paste's observation only once recording really started;
                            // not awaited so the Accessibility read does not delay the streaming session.
                            if AutoLearnSettings.isEnabled {
                                Task { await AutoLearnService.shared.recordingDidStart() }
                            }

                            // The target app still owns focus for the whole recording, so the
                            // AX read happens now — the microphone is already recording, and the
                            // start no longer waits for it. runPipeline awaits the result.
                            pendingSelectionEditTask = enhancementService.map { service in
                                Task { SelectionEditService.capture(isProviderConfigured: service.isConfigured) }
                            }

                            let selected = await selection.value
                            guard self.activeRecordingStartID == startID else {
                                if self.shouldCancelRecording { await self.finishRecorderSession() }
                                return
                            }
                            self.pendingModelSelection = nil
                            guard selected else {
                                self.recorder.onAudioChunk = nil
                                await self.cancelRecording()
                                await self.recorderUIManager?.dismissMiniRecorder()
                                return
                            }

                            if self.recordingState == .recording,
                               let model = self.transcriptionModelManager.currentTranscriptionModel {
                                let session = self.serviceRegistry.createSession(
                                    for: model,
                                    onPartialTranscript: { [weak self] partial in
                                        Task { @MainActor in
                                            self?.partialTranscript = partial
                                        }
                                    }
                                )
                                self.currentSession = session
                                let realCallback = try await session.prepare(model: model)

                                if let realCallback {
                                    // Drain the backlog into realCallback and switch to
                                    // forwarding atomically, so a chunk delivered by the audio
                                    // thread during the hand-off can't jump ahead of the backlog.
                                    chunkRouter.activate(realCallback)
                                } else {
                                    self.recorder.onAudioChunk = nil
                                    chunkRouter.discard()
                                }
                            }

                            self.sessionPreloadTask = Task { @MainActor [weak self] in
                                guard let self else { return }

                                if let model = self.transcriptionModelManager.currentTranscriptionModel,
                                   model.provider == .whisper {
                                    if let localWhisperModel = self.whisperModelManager.availableModels.first(where: { $0.name == model.name }),
                                       self.whisperModelManager.whisperContext == nil {
                                        do {
                                            try await self.whisperModelManager.loadModel(localWhisperModel)
                                        } catch {
                                            self.logger.error("❌ Model loading failed: \(error.localizedDescription, privacy: .public)")
                                        }
                                    }
                                } else if let fluidAudioModel = self.transcriptionModelManager.currentTranscriptionModel as? FluidAudioModel {
                                    try? await self.serviceRegistry.fluidAudioTranscriptionService.loadModel(for: fluidAudioModel)
                                }

                                if let enhancementService = self.enhancementService, !Task.isCancelled {
                                    enhancementService.captureClipboardContext()
                                    await enhancementService.captureScreenContext()
                                }
                            }

                        } catch {
                            self.logger.error("❌ Failed to start recording: \(error.localizedDescription, privacy: .public)")
                            self.recordingState = .idle
                            self.recordedFile = nil
                            self.activeRecordingStartID = nil
                            self.pendingSelectionEditTask = nil
                            if (error as? Recorder.RecorderError) == .audioSystemNotRunning {
                                NotificationManager.shared.showNotification(
                                    title: String(localized: "macOS audio stopped responding. Restart audio, then try recording again."),
                                    type: .error,
                                    duration: 15,
                                    actionButton: (label: String(localized: "Restart Audio"), action: Recorder.restartCoreAudio)
                                )
                            } else {
                                NotificationManager.shared.showNotification(title: String(localized: "Recording failed to start"), type: .error)
                            }
                            self.logger.notice("toggleRecord: calling dismissMiniRecorder from error handler")
                            await self.recorderUIManager?.dismissMiniRecorder()
                        }
                    }
                } else {
                    logger.error("❌ Recording permission denied.")
                }
            }
        }
    }

    private func requestRecordPermission(response: @escaping (Bool) -> Void) {
        response(true)
    }

    // MARK: - Pipeline Dispatch

    private func runPipeline(on transcription: Transcription, audioURL: URL, selectionEdit: SelectionEditCapture?, targetApp: NSRunningApplication?) async {
        guard let model = transcriptionModelManager.currentTranscriptionModel else {
            transcription.text = "Transcription Failed: No model selected"
            transcription.transcriptionStatus = TranscriptionStatus.failed.rawValue
            try? modelContext.save()
            // Tear down like every other terminal path: without this the already-
            // created session (a live streaming session for cloud/fluid models) is
            // never cancelled and the loaded model is left resident.
            cancelCurrentSession()
            await finishRecorderSession()
            await cleanupResources()
            recordedFile = nil
            recordingState = .idle
            return
        }

        let session = currentSession
        let transcriptionID = transcription.id
        activePipelineTranscriptionID = transcriptionID

        await pipeline.run(
            transcription: transcription,
            audioURL: audioURL,
            model: model,
            session: session,
            selectionEdit: selectionEdit,
            targetApp: targetApp,
            onStateChange: { [weak self] state in
                guard let self, self.activePipelineTranscriptionID == transcriptionID else { return }
                self.recordingState = state
            },
            shouldCancel: { [weak self] in
                guard let self else { return false }
                return self.canceledPipelineTranscriptionIDs.contains(transcriptionID)
                    || (self.activePipelineTranscriptionID == transcriptionID && self.shouldCancelRecording)
            },
            onCancel: { [weak self, session] in
                guard let self else { return }
                self.cancelPipelineSession(transcriptionID: transcriptionID, session: session)
            },
            onDismiss: { [weak self] in
                guard let self, self.activePipelineTranscriptionID == transcriptionID else { return }
                await self.recorderUIManager?.dismissMiniRecorder()
            }
        )

        let didFinishActivePipeline = activePipelineTranscriptionID == transcriptionID
        if didFinishActivePipeline {
            await finishRecorderSession()
            await cleanupResources()
            activePipelineTranscriptionID = nil
            currentSession = nil
            recordedFile = nil
            pendingSelectionEditTask = nil
            shouldCancelRecording = false
        }
        canceledPipelineTranscriptionIDs.remove(transcriptionID)

        if didFinishActivePipeline &&
            (recordingState == .transcribing || recordingState == .enhancing || recordingState == .busy) {
            recordingState = .idle
        }
    }

    // MARK: - Cancellation

    func cancelRecording() async {
        logger.notice("cancelRecording called – state=\(String(describing: self.recordingState), privacy: .public)")

        let shouldFinishSessionImmediately: Bool
        switch recordingState {
        case .starting, .recording:
            requestRecordingCancellation()
            pendingSelectionEditTask = nil
            await finishActiveRecorderCancellation()
            shouldFinishSessionImmediately = true
        case .transcribing, .enhancing:
            // Keep shouldCancelRecording set by requestRecordingCancellation():
            // if cancel lands before the pipeline registers its transcription ID
            // (the toggleRecord stop branch is suspended at recorder.stopRecording),
            // this flag is the only cancellation signal its resume can observe —
            // clearing it here would let the pipeline run and paste text anyway.
            // A running pipeline is cancelled via canceledPipelineTranscriptionIDs,
            // and the flag is reset when that pipeline finishes.
            requestRecordingCancellation()
            partialTranscript = ""
            recordingState = .idle
            shouldFinishSessionImmediately = false
        case .idle, .busy:
            // Keep shouldCancelRecording as requestRecordingCancellation() left it: a stop
            // branch may still be suspended at recorder.stopRecording() and observes only
            // this flag — clearing it here (a second cancel inside that window) would let
            // the cancelled audio be transcribed and pasted. The next start resets it.
            partialTranscript = ""
            recordingState = .idle
            shouldFinishSessionImmediately = true
        }

        if shouldFinishSessionImmediately {
            await finishRecorderSession()
        }
    }

    func resetRecordingSession() async {
        cancelCurrentSession()
        activeRecordingStartID = nil
        activePipelineTranscriptionID = nil
        canceledPipelineTranscriptionIDs.removeAll()
        shouldCancelRecording = false
        partialTranscript = ""
        await recorder.stopRecording()
        recordedFile = nil
        recordingState = .idle
        await cleanupResources()
        await finishRecorderSession()
    }

    private func requestRecordingCancellation() {
        shouldCancelRecording = true

        if (recordingState == .transcribing || recordingState == .enhancing),
           let activePipelineTranscriptionID {
            canceledPipelineTranscriptionIDs.insert(activePipelineTranscriptionID)
        }

        cancelCurrentSession()
    }

    private func finishActiveRecorderCancellation() async {
        activeRecordingStartID = nil
        await recorder.stopRecording()
        await saveCanceledRecording()
        recordedFile = nil
        partialTranscript = ""
        recordingState = .idle
        await cleanupResources()
    }

    private func saveCanceledRecording() async {
        guard let recordedFile,
              FileManager.default.fileExists(atPath: recordedFile.path)
        else { return }

        let duration = await AudioFileMetadata.duration(for: recordedFile)
        let transcription = makeRecordingTranscription(
            for: recordedFile,
            text: Transcription.canceledTranscriptionText,
            duration: duration,
            transcriptionStatus: .canceled
        )

        modelContext.insert(transcription)

        do {
            try modelContext.save()
            NotificationCenter.default.post(name: .transcriptionCreated, object: transcription)
        } catch {
            logger.error("Failed to save canceled recording: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func makeRecordingTranscription(
        for audioURL: URL,
        text: String,
        duration: TimeInterval,
        transcriptionStatus: TranscriptionStatus
    ) -> Transcription {
        let powerModeMetadata = currentPowerModeMetadata()

        return Transcription(
            text: text,
            duration: duration,
            audioFileURL: audioURL.absoluteString,
            transcriptionModelName: transcriptionModelManager.currentTranscriptionModel?.displayName,
            powerModeName: powerModeMetadata.name,
            powerModeEmoji: powerModeMetadata.emoji,
            transcriptionStatus: transcriptionStatus
        )
    }

    private func currentPowerModeMetadata() -> (name: String?, emoji: String?) {
        guard let powerMode = PowerModeManager.shared.currentActiveConfiguration,
              powerMode.isEnabled else {
            return (nil, nil)
        }

        return (powerMode.name, powerMode.emoji)
    }

    // MARK: - Resource Cleanup

    private func cancelPipelineSession(transcriptionID: UUID, session: TranscriptionSession?) {
        session?.cancel()

        guard activePipelineTranscriptionID == transcriptionID else {
            logger.notice("Skipping stale pipeline cleanup")
            return
        }

        currentSession = nil
    }

    private func cancelCurrentSession() {
        currentSession?.cancel()
        currentSession = nil
    }

    private func finishRecorderSession() async {
        sessionPreloadTask?.cancel()
        sessionPreloadTask = nil
        enhancementService?.clearCapturedContexts()
        await restorePowerModeIfNeeded()
    }

    private func restorePowerModeIfNeeded() async {
        guard !UserDefaults.standard.bool(forKey: "powerModePersistConfig") else { return }

        await PowerModeSessionManager.shared.endSession()
        PowerModeManager.shared.setActiveConfiguration(nil)
    }

    func cleanupResources() async {
        logger.notice("cleanupResources: releasing model resources")
        activeRecordingStartID = nil
        await whisperModelManager.cleanupResources()
        await serviceRegistry.cleanup()
        logger.notice("cleanupResources: completed")
    }

    deinit {
        NotificationCenter.default.removeObserver(self, name: .licenseStatusChanged, object: nil)
        NotificationCenter.default.removeObserver(self, name: .promptDidChange, object: nil)
    }

    // MARK: - Notification Handling

    func setupNotifications() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleLicenseStatusChanged),
            name: .licenseStatusChanged,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePromptChange),
            name: .promptDidChange,
            object: nil
        )
    }

    @objc func handleLicenseStatusChanged() {
        pipeline.licenseViewModel = LicenseViewModel()
    }

    @objc func handlePromptChange() {
        Task {
            let currentPrompt = UserDefaults.standard.string(forKey: "TranscriptionPrompt")
                ?? whisperModelManager.whisperPrompt.transcriptionPrompt
            if let context = whisperModelManager.whisperContext {
                await context.setPrompt(currentPrompt)
            }
        }
    }
}

/// Routes real-time audio chunks during the hand-off from buffering to the live
/// streaming callback. `handle` runs on the audio thread, `activate` on the main
/// actor; the lock keeps the backlog drain and the switch to forwarding atomic, so
/// a chunk delivered mid-hand-off is never reordered ahead of the buffered backlog
/// (and the closure reference is never torn between threads).
private final class AudioChunkRouter {
    private let lock = NSLock()
    private var forward: ((Data) -> Void)?
    private var backlog: [Data] = []

    /// Called on the real-time audio thread for every chunk.
    func handle(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        if let forward {
            forward(data)
        } else {
            backlog.append(data)
        }
    }

    /// Called once from the main actor when the streaming callback is ready. Drains
    /// the backlog and starts forwarding under the same lock, so ordering is total.
    func activate(_ callback: @escaping (Data) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        for chunk in backlog { callback(chunk) }
        backlog = []
        forward = callback
    }

    func discard() {
        lock.lock()
        defer { lock.unlock() }
        backlog = []
        forward = nil
    }
}

enum AudioFileMetadata {
    static func duration(for url: URL) async -> TimeInterval {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration) else { return 0 }
        let seconds = CMTimeGetSeconds(duration)
        return seconds.isFinite ? seconds : 0
    }
}
