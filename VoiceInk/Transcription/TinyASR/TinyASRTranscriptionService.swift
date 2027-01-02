import Foundation
import TinyASRRuntime

struct TinyASRTranscriptionService: TranscriptionService {
    func transcribe(audioURL: URL, model: any TranscriptionModel, language: String?) async throws -> String {
        guard let model = model as? TinyASRModel else { throw VoiceInkEngineError.modelLoadFailed }
        let packs = model.installed
        guard !packs.isEmpty else { throw VoiceInkEngineError.modelLoadFailed }
        let vad = model.directory.appending(path: "silero_vad.onnx")
        var code = language ?? TranscriptionLanguagePreference.resolvedLanguage(for: model) ?? "auto"
        if code == "auto" {
            let lid = model.directory.appending(path: "tinylid.bin")
            guard let detected = try Recognizer.detect(audioURL, candidates: packs.flatMap(\.codes), vad: vad, lid: lid) else {
                return ""
            }
            code = detected
        }
        guard let pack = packs.first(where: { $0.codes.contains(code) }) else {
            throw VoiceInkEngineError.modelLoadFailed
        }
        try Task.checkCancellation()
        return try Recognizer.transcribe(audioURL, language: code, model: model.directory.appending(path: pack.file), vad: vad)
    }
}
