import Foundation
import Testing
@testable import VoiceInk

struct TinyASRTests {
    @Test func catalogIncludesAllVariantsWithoutDuplicateRoutes() {
        let packs = TinyASRPack.languages
        let codes = packs.flatMap(\.codes)
        #expect(packs.count == 37)
        #expect(codes.count == 94)
        #expect(Set(codes).count == codes.count)
        #expect(packs.first { $0.codes.contains("ru") }?.codes == ["en", "ru", "uk"])
        #expect(packs.first { $0.codes.contains("es") }?.file == "en-es-it-pt.tzf")
        #expect(codes.contains("zh-Hant"))
        #expect(codes.contains("sr-Latn"))
        #expect(codes.contains("no-Bokmål"))
    }

    @Test func partialDownloadIsNotSelectableAndDeletingLastPackRemovesHelpers() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = TinyASRModel(directory: folder)
        let pack = try #require(TinyASRPack.languages.first { $0.codes.contains("ru") })
        try Data([1]).write(to: folder.appending(path: pack.file))
        #expect(model.installed.isEmpty)
        for helper in TinyASRPack.helpers {
            try Data([1]).write(to: folder.appending(path: helper.file))
        }
        #expect(Set(model.supportedLanguages.keys) == ["auto", "en", "ru", "uk"])
        let other = try #require(TinyASRPack.languages.first { $0.codes.contains("de") })
        try Data([1]).write(to: folder.appending(path: other.file))
        try model.delete(pack)
        #expect(Set(model.supportedLanguages.keys) == ["auto", "de", "fr"])
        #expect(TranscriptionLanguageSupport.validLanguageOrFallback("ru", for: model) == "auto")
        try model.delete(other)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test @MainActor func powerModeDoesNotFallBackToAnotherProvider() throws {
        let cloud = try #require(TranscriptionModelRegistry.models.first { $0.provider == .groq })
        let local = TinyASRModel()
        let request = RecordingModelRequest.configured(local.name)
        let available: (any TranscriptionModel) -> Bool = { _ in true }
        #expect(request.resolve(defaultModel: cloud, current: cloud, isUsable: available) == nil)
        #expect(request.resolve(defaultModel: cloud, current: local, isUsable: { _ in false }) == nil)
        #expect(request.resolve(defaultModel: cloud, current: local, isUsable: available)?.id == local.id)
        #expect(RecordingModelRequest.unavailable.resolve(defaultModel: cloud, current: cloud, isUsable: available) == nil)
        #expect(RecordingModelRequest.useDefault.resolve(defaultModel: local, current: cloud, isUsable: available)?.id == local.id)
    }

    @Test @MainActor func unavailableLocalModelCannotLeaveCloudSelected() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let manager = TranscriptionModelManager(whisperModelManager: WhisperModelManager(modelsDirectory: folder),
                                                fluidAudioModelManager: FluidAudioModelManager())
        let key = "CurrentTranscriptionModel"
        let previous = UserDefaults.standard.string(forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }
        let cloud = try #require(manager.allAvailableModels.first { $0.provider == .groq })
        manager.currentTranscriptionModel = cloud
        UserDefaults.standard.set(cloud.name, forKey: key)
        manager.setDefaultTranscriptionModel(TinyASRModel(directory: folder))
        #expect(manager.currentTranscriptionModel == nil)
        #expect(UserDefaults.standard.string(forKey: key) == nil)
    }

    @Test func rejectsOversizeBeforeUnpacking() async throws {
        let pack = TinyASRPack(file: "sample", codes: [], bytes: 2, sha256: "")
        let url = URL(filePath: "/")
        for length in [-1, 3] {
            let response = URLResponse(url: url, mimeType: nil, expectedContentLength: length, textEncodingName: nil)
            let stream = AsyncStream<UInt8> { continuation in
                if length < 0 { for byte in UInt8(0)...2 { continuation.yield(byte) } }
                continuation.finish()
            }
            await #expect(throws: URLError(.dataLengthExceedsMaximum)) {
                try await pack.readArchive(stream, response: response)
            }
        }
    }

    @Test func refusesCorruptDownload() throws {
        let pack = try #require(TinyASRPack.languages.first)
        #expect(throws: Error.self) { try pack.unpack(Data([0, 1, 2])) }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["TINYASR_FIXTURES"] != nil))
    func offlineRecognitionWithTwoPacks() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["TINYASR_FIXTURES"])
        let folder = URL(filePath: path)
        let model = TinyASRModel(directory: folder.appending(path: "models"))
        let service = TinyASRTranscriptionService()
        for code in ["ru", "de"] {
            let pack = try #require(TinyASRPack.languages.first { $0.codes.contains(code) })
            try await model.download(pack)
        }
        for (code, word) in [("ru", "погода"), ("de", "wetter")] {
            let audio = folder.appending(path: "\(code).wav")
            for choice in [code, "auto"] {
                let text = try await service.transcribe(audioURL: audio, model: model, language: choice)
                #expect(text.lowercased().contains(word))
            }
        }
        await #expect(throws: VoiceInkEngineError.self) {
            try await service.transcribe(audioURL: folder.appending(path: "ru.wav"), model: model, language: "es")
        }
    }

    @Test @MainActor func oneLocalModelInCatalog() throws {
        let models = TranscriptionModelRegistry.models.filter { $0.name == "tinyasr" }
        #expect(models.count == 1)
        let model = try #require(models.first)
        #expect(model.provider.rawValue == "TinyASR")
        #expect(!model.supportsStreaming)
    }
}
