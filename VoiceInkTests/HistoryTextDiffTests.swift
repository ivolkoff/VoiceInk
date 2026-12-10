import Foundation
import Testing
@testable import VoiceInk

struct HistoryTextDiffTests {
    @Test func preservesBlankLinesWhitespaceAndCyrillic() {
        let original = "Привет\n\n  мир\n"
        let enhanced = "Привет!\n\n  мир\nЕщё строка\n"
        let lines = HistoryTextDiff.lines(original: original, enhanced: enhanced)
        #expect(lines.filter { $0.kind != .added }.map(\.text).joined(separator: "\n") == original)
        #expect(lines.filter { $0.kind != .removed }.map(\.text).joined(separator: "\n") == enhanced)
        #expect(lines.contains(.init(kind: .removed, text: "Привет")))
        #expect(lines.contains(.init(kind: .added, text: "Привет!")))
    }

    @Test func identicalAndEmptyText() {
        #expect(HistoryTextDiff.lines(original: "", enhanced: "") == [.init(kind: .same, text: "")])
        #expect(HistoryTextDiff.lines(original: "a\n\n", enhanced: "a\n\n").allSatisfy { $0.kind == .same })
    }

    @Test func repeatedLinesMovesAndTerminalBreakRoundTrip() {
        for (original, enhanced) in [("a\nb\na", "a\na\nb"), ("\n", ""), ("", "\n"), ("a\n", "a"), ("x\ny", "z")] {
            let lines = HistoryTextDiff.lines(original: original, enhanced: enhanced)
            #expect(lines.filter { $0.kind != .added }.map(\.text).joined(separator: "\n") == original)
            #expect(lines.filter { $0.kind != .removed }.map(\.text).joined(separator: "\n") == enhanced)
        }
    }

    @Test func failedEnhancementIsNotComparable() {
        let transcription = Transcription(text: "Текст", duration: 1, enhancedText: Transcription.enhancementFailurePrefix + "offline")
        #expect(transcription.successfulEnhancedText == nil)
    }
}
