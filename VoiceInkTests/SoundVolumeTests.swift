import Foundation
import Testing
@testable import VoiceInk

struct SoundVolumeTests {
    @Test func levelsClampAndRejectNonfiniteValues() {
        for (input, expected) in [(0.0, 0.0), (0.6, 0.6), (-1.0, 0.0), (2.0, 1.0), (.nan, 1.0), (.infinity, 1.0), (-.infinity, 1.0)] {
            #expect(CustomSoundManager.clampedVolume(input) == expected)
        }
    }

    @Test func savedLevelsDefaultToOneAndStayIndependent() throws {
        let suite = "SoundVolumeTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(CustomSoundManager.savedVolume(for: .start, defaults: defaults) == 1)
        #expect(CustomSoundManager.savedVolume(for: .stop, defaults: defaults) == 1)
        defaults.set(0.25, forKey: CustomSoundManager.SoundType.start.volumeKey)
        defaults.set(2.0, forKey: CustomSoundManager.SoundType.stop.volumeKey)
        #expect(CustomSoundManager.savedVolume(for: .start, defaults: defaults) == 0.25)
        #expect(CustomSoundManager.savedVolume(for: .stop, defaults: defaults) == 1)
        defaults.set(-1.0, forKey: CustomSoundManager.SoundType.stop.volumeKey)
        #expect(CustomSoundManager.savedVolume(for: .stop, defaults: defaults) == 0)
    }

    @Test func playbackPreservesDefaultLoudnessAndScalesLevel() {
        #expect(SoundPlaybackEngine.playbackVolume(level: 1, isCancel: false) == 0.4)
        #expect(SoundPlaybackEngine.playbackVolume(level: 1, isCancel: true) == 0.3)
        #expect(SoundPlaybackEngine.playbackVolume(level: 0.5, isCancel: false) == 0.1)
        #expect(SoundPlaybackEngine.playbackVolume(level: .nan, isCancel: true) == 0.3)
        #expect(SoundPlaybackEngine.playbackVolume(level: -1, isCancel: false) == 0)
    }

    @Test func cancelFollowsStopUnlessMuted() {
        #expect(SoundManager.cancelVolume(start: 0.2, stop: 0.7) == 0.7)
        #expect(SoundManager.cancelVolume(start: 0.2, stop: 0) == 0.2)
        #expect(SoundManager.cancelVolume(start: 0, stop: 0) == 0)
    }

    @Test func oldBackupsDecodeWithoutVolumeAndNewVolumesRoundTrip() throws {
        let old = try JSONDecoder().decode(GeneralBackup.self, from: Data("{}".utf8))
        #expect(old.startSoundVolume == nil)
        #expect(old.stopSoundVolume == nil)
        let backup = try JSONDecoder().decode(GeneralBackup.self, from: Data(#"{"startSoundVolume":0.25,"stopSoundVolume":0.75}"#.utf8))
        let restored = try JSONDecoder().decode(GeneralBackup.self, from: JSONEncoder().encode(backup))
        #expect(restored.startSoundVolume == 0.25)
        #expect(restored.stopSoundVolume == 0.75)
    }
}
