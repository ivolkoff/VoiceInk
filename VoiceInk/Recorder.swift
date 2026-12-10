import Foundation
import AVFoundation
import CoreAudio
import os

@MainActor
class Recorder: NSObject, ObservableObject {
    private var recorder: CoreAudioRecorder?
    private let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "Recorder")
    private let deviceManager = AudioDeviceManager.shared
    private var deviceSwitchObserver: NSObjectProtocol?
    private var isReconfiguring = false
    private let mediaController = MediaController.shared
    private let playbackController = PlaybackController.shared
    /// Dedicated serial queue for hardware setup.
    private let audioSetupQueue = DispatchQueue(label: "com.prakashjoshipax.voiceink.audioSetup", qos: .userInitiated)
    private var audioMuteTask: Task<Void, Never>?
    private var audioRestorationTask: Task<Void, Never>?
    private let smoothedValuesLock = NSLock()
    private var smoothedAverage: Float = 0
    private var smoothedPeak: Float = 0

    /// Audio chunk callback for streaming. Can be updated while recording;
    /// changes are forwarded to the live CoreAudioRecorder.
    var onAudioChunk: ((_ data: Data) -> Void)? {
        didSet { recorder?.onAudioChunk = onAudioChunk }
    }

    /// Set by the engine. A mid-recording hardware failure (e.g. a failed device
    /// switch) tears the capture down here; without this callback the engine keeps
    /// recordingState == .recording over a dead recorder and the next stop pastes
    /// the truncated WAV as if it were complete.
    var onRecordingFailed: ((_ error: Error) -> Void)?
    
    enum RecorderError: Error {
        case couldNotStartRecording
        case audioSystemNotRunning

        init(startFailure error: Error) {
            let status = (error as? CoreAudioRecorderError)?.status
            self = status == kAudioHardwareNotRunningError ? .audioSystemNotRunning : .couldNotStartRecording
        }
    }

    // Relaunching VoiceInk doesn't help: the broken state lives in coreaudiod, and only an admin can restart it.
    nonisolated static func restartCoreAudio() {
        let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "Recorder")
        let prompt = String(localized: "VoiceInk needs to restart macOS audio. Sound in all apps will cut out for a moment.")
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = [
            "-e", "do shell script \"killall coreaudiod\" with administrator privileges with prompt \"\(prompt)\"",
        ]
        process.terminationHandler = { process in
            guard process.terminationStatus != 0 else { return }
            logger.error("Restarting coreaudiod failed or was cancelled, osascript exit \(process.terminationStatus, privacy: .public)")
        }
        do {
            try process.run()
        } catch {
            logger.error("Could not launch osascript to restart coreaudiod: \(error.localizedDescription, privacy: .public)")
        }
    }


    override init() {
        super.init()
        setupDeviceSwitchObserver()
    }

    private func setupDeviceSwitchObserver() {
        deviceSwitchObserver = NotificationCenter.default.addObserver(
            forName: .audioDeviceSwitchRequired,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            Task {
                await self?.handleDeviceSwitchRequired(notification)
            }
        }
    }

    private func handleDeviceSwitchRequired(_ notification: Notification) async {
        guard !isReconfiguring else { return }
        guard let recorder = recorder else { return }
        guard let userInfo = notification.userInfo,
              let newDeviceID = userInfo["newDeviceID"] as? AudioDeviceID else {
            logger.error("Device switch notification missing newDeviceID")
            return
        }

        // Prevent concurrent device switches and handleDeviceChange() interference
        isReconfiguring = true
        defer { isReconfiguring = false }

        logger.notice("🎙️ Device switch required: switching to device \(newDeviceID, privacy: .public)")

        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                audioSetupQueue.async {
                    do {
                        try recorder.switchDevice(to: newDeviceID)
                        continuation.resume()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }

            // Notify user about the switch
            if let deviceName = deviceManager.availableDevices.first(where: { $0.id == newDeviceID })?.name {
                await MainActor.run {
                    NotificationManager.shared.showNotification(
                        title: String.localizedStringWithFormat(String(localized: "Switched to: %@"), deviceName),
                        type: .info
                    )
                }
            }

            logger.notice("🎙️ Successfully switched recording to device \(newDeviceID, privacy: .public)")
        } catch {
            logger.error("❌ Failed to switch device: \(error.localizedDescription, privacy: .public)")

            // If switch fails, stop recording and notify user
            await handleRecordingError(error)
        }
    }

    func scheduleSystemMute(afterDelayNanoseconds delay: UInt64 = 250_000_000) {
        audioMuteTask?.cancel()
        audioMuteTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled, let self else { return }
            _ = await self.mediaController.muteSystemAudio()
        }
    }

    func startRecording(toOutputFile url: URL) async throws {
        logger.notice("startRecording called – deviceID=\(self.deviceManager.getCurrentDevice(), privacy: .public), file=\(url.lastPathComponent, privacy: .public)")
        deviceManager.isRecordingActive = true

        let currentDeviceID = deviceManager.getCurrentDevice()
        // Compare by device UID, not the session-scoped AudioDeviceID: IDs are reassigned
        // at every launch, so an ID comparison showed "Using: X" after every restart.
        if let currentDevice = deviceManager.availableDevices.first(where: { $0.id == currentDeviceID }) {
            if currentDevice.uid != UserDefaults.standard.string(forKey: "lastUsedMicrophoneUID") {
                NotificationManager.shared.showNotification(title: String.localizedStringWithFormat(String(localized: "Using: %@"), currentDevice.name), type: .info)
            }
            UserDefaults.standard.set(currentDevice.uid, forKey: "lastUsedMicrophoneUID")
        }

        let deviceID = currentDeviceID

        audioRestorationTask?.cancel()
        audioRestorationTask = nil

        let coreAudioRecorder = CoreAudioRecorder()
        coreAudioRecorder.onAudioChunk = onAudioChunk
        recorder = coreAudioRecorder

        ScreenSleepPreventer.shared.startPreventingSleep()

        do {
            // Offload initialization to avoid shortcut lag.
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                audioSetupQueue.async {
                    do {
                        try coreAudioRecorder.startRecording(toOutputFile: url, deviceID: deviceID)
                        continuation.resume()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
            logger.notice("startRecording: CoreAudioRecorder started successfully")

            resetAudioMeter()
            Task { [weak self] in
                guard let self else { return }
                await self.playbackController.pauseMedia()
            }
        } catch {
            logger.error("Failed to start recording: \(error.localizedDescription, privacy: .public)")
            await stopRecording()
            throw RecorderError(startFailure: error)
        }
    }

    func recordReleaseTail(isCancelled: () -> Bool) async {
        var frames: [Bool] = []
        while let recorder, !isCancelled(), ReleaseTailPolicy.shouldKeepRecording(frames) {
            try? await Task.sleep(nanoseconds: UInt64(ReleaseTailPolicy.frameDuration * 1_000_000_000))
            frames.append(recorder.averagePower > ReleaseTailPolicy.speechThresholdDBFS)
        }
        logger.notice("release tail: \(frames.count * 20, privacy: .public) ms")
    }

    func stopRecording() async {
        logger.notice("stopRecording called")
        audioMuteTask?.cancel()
        audioMuteTask = nil

        // Capture current recorder to stop it on the serial hardware queue
        let currentRecorder = self.recorder
        recorder = nil
        onAudioChunk = nil

        await withCheckedContinuation { continuation in
            audioSetupQueue.async {
                currentRecorder?.stopRecording()
                continuation.resume()
            }
        }

        resetAudioMeter()

        // Restore only when this call actually stopped a recorder: the cancel-during-stop
        // path stops twice, and a second unmute/resume can restart media the user paused.
        if currentRecorder != nil {
            audioRestorationTask = Task {
                await mediaController.unmuteSystemAudio()
                await playbackController.resumeMedia()
            }
        }
        ScreenSleepPreventer.shared.stopPreventingSleep()
        deviceManager.isRecordingActive = false
    }

    private func handleRecordingError(_ error: Error) async {
        logger.error("❌ Recording error occurred: \(error.localizedDescription, privacy: .public)")

        // Stop the recording
        await stopRecording()

        // Notify the user about the recording failure
        await MainActor.run {
            if RecorderError(startFailure: error) == .audioSystemNotRunning {
                NotificationManager.shared.showNotification(
                    title: String(localized: "macOS audio stopped responding. Restart audio, then try recording again."),
                    type: .error,
                    duration: 15,
                    actionButton: (label: String(localized: "Restart Audio"), action: Recorder.restartCoreAudio)
                )
            } else {
                NotificationManager.shared.showNotification(
                    title: String.localizedStringWithFormat(String(localized: "Recording Failed: %@"), error.localizedDescription),
                    type: .error
                )
            }
            onRecordingFailed?(error)
        }
    }

    /// Reads the current meter level. Called from the visualizer's TimelineView on
    /// each frame instead of being pushed from a timer, so `Recorder` publishes
    /// nothing and the recorder views are not invalidated 60 times a second.
    func audioMeterSnapshot() -> AudioMeter {
        guard let recorder else {
            return AudioMeter(averagePower: 0, peakPower: 0)
        }

        // Sample audio levels (thread-safe read)
        let averagePower = recorder.averagePower
        let peakPower = recorder.peakPower

        // Normalize values
        let minVisibleDb: Float = -60.0
        let maxVisibleDb: Float = 0.0

        let normalizedAverage: Float
        if averagePower < minVisibleDb {
            normalizedAverage = 0.0
        } else if averagePower >= maxVisibleDb {
            normalizedAverage = 1.0
        } else {
            normalizedAverage = (averagePower - minVisibleDb) / (maxVisibleDb - minVisibleDb)
        }

        let normalizedPeak: Float
        if peakPower < minVisibleDb {
            normalizedPeak = 0.0
        } else if peakPower >= maxVisibleDb {
            normalizedPeak = 1.0
        } else {
            normalizedPeak = (peakPower - minVisibleDb) / (maxVisibleDb - minVisibleDb)
        }

        // Apply EMA smoothing with thread-safe access
        smoothedValuesLock.lock()
        smoothedAverage = smoothedAverage * 0.6 + normalizedAverage * 0.4
        smoothedPeak = smoothedPeak * 0.6 + normalizedPeak * 0.4
        let meter = AudioMeter(averagePower: Double(smoothedAverage), peakPower: Double(smoothedPeak))
        smoothedValuesLock.unlock()

        return meter
    }

    private func resetAudioMeter() {
        smoothedValuesLock.lock()
        smoothedAverage = 0
        smoothedPeak = 0
        smoothedValuesLock.unlock()
    }

    // MARK: - Cleanup

    deinit {
        audioRestorationTask?.cancel()
        if let observer = deviceSwitchObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}

struct AudioMeter: Equatable {
    let averagePower: Double
    let peakPower: Double
}
