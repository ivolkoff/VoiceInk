import Foundation
import SwiftUI

@MainActor
class SoundManager: ObservableObject {
    static let shared = SoundManager()

    deinit {
        NotificationCenter.default.removeObserver(self, name: NSNotification.Name("CustomSoundsChanged"), object: nil)
    }

    private let playbackEngine = SoundPlaybackEngine()
    @AppStorage("isSoundFeedbackEnabled") private var isSoundFeedbackEnabled = true

    private init() {
        setupSounds()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(reloadCustomSounds),
            name: NSNotification.Name("CustomSoundsChanged"),
            object: nil
        )
    }

    private func setupSounds() {
        let customSoundManager = CustomSoundManager.shared
        playbackEngine.setup(
            defaultStartURL: customSoundManager.builtInSoundURL(for: .start),
            defaultStopURL: customSoundManager.builtInSoundURL(for: .stop),
            defaultEscURL: CustomSoundManager.BuiltInSound.sound7.bundleURL,
            customStartURL: customSoundManager.getCustomSoundURL(for: .start),
            customStopURL: customSoundManager.getCustomSoundURL(for: .stop)
        )
    }

    @objc private func reloadCustomSounds() {
        setupSounds()
    }

    func playStartSound() {
        guard isSoundFeedbackEnabled else { return }
        playbackEngine.playStartSound(level: CustomSoundManager.shared.volume(for: .start))
    }

    func playStopSound() {
        guard isSoundFeedbackEnabled else { return }
        playbackEngine.playStopSound(level: CustomSoundManager.shared.volume(for: .stop))
    }
    
    func playEscSound() {
        guard isSoundFeedbackEnabled else { return }
        let sounds = CustomSoundManager.shared
        playbackEngine.playEscSound(level: Self.cancelVolume(start: sounds.volume(for: .start), stop: sounds.volume(for: .stop)))
    }
    
    // A zero Stop level mutes that sound; Cancel then follows Start.
    nonisolated static func cancelVolume(start: Double, stop: Double) -> Double {
        stop > 0 ? stop : start
    }

    var isEnabled: Bool {
        get { isSoundFeedbackEnabled }
        set {
            objectWillChange.send()
            isSoundFeedbackEnabled = newValue
        }
    }
} 
