import CryptoKit
import Foundation
import zlib

struct TinyASRPack: Hashable {
    let file: String
    let codes: [String]
    let bytes: Int
    let sha256: String

    static func languageName(_ code: String) -> String {
        let locale = Locale.current
        let parts = code.split(separator: "-", maxSplits: 1).map(String.init)
        let name = locale.localizedString(forLanguageCode: parts[0]) ?? LanguageDictionary.all[parts[0]] ?? code
        guard parts.count == 2 else { return name }
        let variant = parts[1]
        let label = variant.count == 2 ? locale.localizedString(forRegionCode: variant)
            : variant.count == 4 ? locale.localizedString(forScriptCode: variant) : nil
        return "\(name) (\(label ?? variant))"
    }

    var title: String {
        var seen = Set<Substring>()
        return codes.compactMap { code in
            guard let base = code.split(separator: "-").first, seen.insert(base).inserted else { return nil }
            return Self.languageName(String(base))
        }.joined(separator: ", ")
    }

    func readArchive<Stream: AsyncSequence>(_ stream: Stream, response: URLResponse) async throws -> Data where Stream.Element == UInt8 {
        guard response.expectedContentLength <= bytes else { throw URLError(.dataLengthExceedsMaximum) }
        var archive = Data(capacity: bytes)
        for try await byte in stream {
            guard archive.count < bytes else { throw URLError(.dataLengthExceedsMaximum) }
            archive.append(byte)
        }
        return archive
    }

    func unpack(_ data: Data) throws -> Data {
        guard data.count == bytes, data.count >= 18,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == sha256 else {
            throw URLError(.cannotDecodeContentData)
        }
        let size = data.suffix(4).withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
        guard size > 0, size <= 128 * 1024 * 1024 else { throw URLError(.dataLengthExceedsMaximum) }
        var stream = z_stream()
        guard inflateInit2_(&stream, 16 + MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw URLError(.cannotDecodeContentData)
        }
        defer { inflateEnd(&stream) }
        var output = Data(count: Int(size))
        let status = data.withUnsafeBytes { input in
            output.withUnsafeMutableBytes { destination in
                stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = UInt32(input.count)
                stream.next_out = destination.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = size
                return inflate(&stream, Z_FINISH)
            }
        }
        guard status == Z_STREAM_END, stream.avail_out == 0 else { throw URLError(.cannotDecodeContentData) }
        return output
    }
}

struct TinyASRModel: TranscriptionModel {
    let id = UUID()
    let name = "tinyasr"
    let displayName = "TinyASR"
    let description = String(localized: "Offline recognition in 75 languages. Auto-detect uses downloaded languages only.")
    let provider = ModelProvider.tinyASR
    let isMultilingualModel = true
    let directory: URL

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "com.prakashjoshipax.VoiceInk/TinyASR")) {
        self.directory = directory
    }

    var installed: [TinyASRPack] {
        let files = Set((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
        guard TinyASRPack.helpers.allSatisfy({ files.contains($0.file) }) else { return [] }
        return TinyASRPack.languages.filter { files.contains($0.file) }
    }

    var supportedLanguages: [String: String] {
        var names = ["auto": String(localized: "Auto-detect")]
        for code in installed.flatMap(\.codes) { names[code] = TinyASRPack.languageName(code) }
        return names
    }

    func download(_ pack: TinyASRPack) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for item in TinyASRPack.helpers + [pack] {
            let target = directory.appending(path: item.file)
            if FileManager.default.fileExists(atPath: target.path) { continue }
            let url = URL(string: "https://huggingface.co/TelegramMessenger/TinyASR/resolve/\(TinyASRPack.revision)/models/\(item.file).gz")!
            let (stream, response) = try await URLSession.shared.bytes(from: url)
            defer { stream.task.cancel() }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            let archive = try await item.readArchive(stream, response: response)
            let data = try item.unpack(archive)
            try Task.checkCancellation()
            try data.write(to: target, options: .atomic)
        }
    }

    func delete(_ pack: TinyASRPack) throws {
        try FileManager.default.removeItem(at: directory.appending(path: pack.file))
        if installed.isEmpty {
            for item in TinyASRPack.helpers {
                try FileManager.default.removeItem(at: directory.appending(path: item.file))
            }
        }
    }
}
