import AVFoundation
import CTinyASR
import TinyASR

public enum Recognizer {
    public enum Failure: Error {
        case invalidModel, unsupportedAudio, detectionFailed
    }

    public static func transcribe(_ audio: URL, language: String, model: URL, vad: URL) throws -> String {
        let engine = try TinyASR.Model(asrURL: model, vadURL: vad, threads: 4)
        return TinyASR.Word.render(try engine.transcribe(fileURL: audio, language: language))
    }

    public static func detect(_ url: URL, candidates: [String], vad: URL, lid: URL) throws -> String? {
        guard !candidates.isEmpty else { throw Failure.invalidModel }
        if candidates.count == 1 { return candidates.first }
        let data = try Data(contentsOf: lid)
        guard let detector = data.withUnsafeBytes({ tinylid_load($0.bindMemory(to: UInt8.self).baseAddress, $0.count) }) else {
            throw Failure.invalidModel
        }
        defer { tinylid_free(detector) }
        let voice = try Data(contentsOf: vad)
        guard voice.withUnsafeBytes({ tinylid_set_vad(detector, $0.bindMemory(to: UInt8.self).baseAddress, $0.count) }) == 0 else {
            throw Failure.invalidModel
        }
        tinylid_set_threads(detector, 4)
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        guard format.sampleRate == 16_000, format.channelCount == 1,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 60 * 16_000),
              let samples = buffer.floatChannelData?[0] else { throw Failure.unsupportedAudio }
        let languages = candidates.joined(separator: ",")
        var code = [CChar](repeating: 0, count: 32)
        while file.framePosition < file.length {
            try Task.checkCancellation()
            try file.read(into: buffer)
            guard buffer.frameLength > 0 else { break }
            switch tinylid_detect(detector, samples, Int(buffer.frameLength), languages, &code, code.count, nil) {
            case 1: return String(cString: code)
            case 0: continue
            default: throw Failure.detectionFailed
            }
        }
        return nil
    }
}
