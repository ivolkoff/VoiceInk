import Foundation
import SwiftData
import Testing
@testable import VoiceInk

@MainActor
struct AutoLearnTests {
    // MARK: - CorrectionDiffEngine

    @Test func singleWordFixYieldsOneCandidateWithContext() {
        let candidates = CorrectionDiffEngine.candidates(from: AutoLearnRevision(
            original: "Please call Jon Smith tomorrow",
            corrected: "Please call John Smith tomorrow"
        ))

        #expect(candidates == [DetectedCorrectionCandidate(
            originalText: "Please call Jon Smith tomorrow",
            correctedText: "Please call John Smith tomorrow"
        )])
    }

    @Test func sourceSpanningACommaIsRejected() {
        let candidates = CorrectionDiffEngine.candidates(from: AutoLearnRevision(
            original: "alpha, beta gamma",
            corrected: "delta gamma"
        ))

        #expect(candidates.isEmpty)
    }

    @Test func hunkOverSegmentLimitIsRejected() {
        let count = AutoLearnLimits.maximumCandidateSegments + 1
        let original = (0..<count).map { "old\($0)" }.joined(separator: " ")
        let corrected = (0..<count).map { "new\($0)" }.joined(separator: " ")

        let candidates = CorrectionDiffEngine.candidates(from: AutoLearnRevision(
            original: "Start \(original) end",
            corrected: "Start \(corrected) end"
        ))

        #expect(candidates.isEmpty)
    }

    // MARK: - FinalSnapshotDiffEngine

    private func snapshot(pasted: String, finalText: String) -> AutoLearnFieldSnapshot {
        let baseline = "Header text. \(pasted) Footer text"
        return AutoLearnFieldSnapshot(
            baselineFieldText: baseline,
            finalFieldText: finalText,
            pastedRange: (baseline as NSString).range(of: pasted),
            originalPastedText: pasted
        )
    }

    @Test func locatesTheEditedPastedSpanBetweenAnchors() {
        let revision = FinalSnapshotDiffEngine.revision(from: snapshot(
            pasted: "Please call Jon Smith tomorrow.",
            finalText: "Header text. Please call John Smith tomorrow. Footer text"
        ))

        #expect(revision?.original == "Please call Jon Smith tomorrow.")
        #expect(revision?.corrected == "Please call John Smith tomorrow.")
    }

    @Test func returnsNilWhenTheFieldWasReplacedBeyondRecognition() {
        let revision = FinalSnapshotDiffEngine.revision(from: snapshot(
            pasted: "Please call Jon Smith tomorrow.",
            finalText: "Something completely different was typed here instead"
        ))

        #expect(revision == nil)
    }

    @Test func onlySubmitKeysEndObservation() {
        #expect(AutoLearnObservedEvent.isSubmitKey(36, flags: [], isRepeat: false))
        #expect(AutoLearnObservedEvent.isSubmitKey(76, flags: .maskCommand, isRepeat: false))
        #expect(!AutoLearnObservedEvent.isSubmitKey(36, flags: .maskShift, isRepeat: false))
        #expect(!AutoLearnObservedEvent.isSubmitKey(36, flags: [], isRepeat: true))
        #expect(!AutoLearnObservedEvent.isSubmitKey(0, flags: [], isRepeat: false))
    }

    // MARK: - Live field tracking

    private func tracker(_ text: String = "Позвони Маше завтра") -> AutoLearnFieldTracker {
        AutoLearnFieldTracker(
            baselineFieldText: text,
            pastedRange: NSRange(location: 0, length: text.utf16.count),
            originalPastedText: text
        )
    }

    @Test func valueChangeSnapshotSurvivesClearingBeforeFocusLoss() {
        var capture = tracker()
        let ended1 = capture.record("Позвони Мише завтра", at: 1)
        #expect(!ended1)
        let ended2 = capture.record("", at: 2)
        #expect(ended2)
        #expect(capture.snapshot(currentText: "Следующее сообщение", at: 3)?.finalFieldText
            == "Позвони Мише завтра")
    }

    @Test func clearingUneditedTextDoesNotLearnTheNextMessage() {
        var capture = tracker()
        let ended3 = capture.record("", at: 1)
        #expect(ended3)
        #expect(capture.snapshot(currentText: "Совсем новый текст", at: 2) == nil)
    }

    @Test func duplicateValueNotificationDoesNotResetSettleTime() {
        var capture = tracker()
        _ = capture.record("Позвони Мише завтра", at: 1)
        _ = capture.record("Позвони Мише завтра", at: 1.99)
        _ = capture.record("", at: 2)
        #expect(capture.snapshot(currentText: nil, at: 2)?.finalFieldText == "Позвони Мише завтра")
    }

    @Test func enterFinishesSessionBeforeNewMessageArrives() {
        var capture = tracker()
        _ = capture.record("Позвони Мише завтра", at: 1)
        let ended4 = capture.record("Позвони Мише завтра", at: 2, committing: true)
        #expect(ended4)
        _ = capture.record("Следующее сообщение", at: 3)
        #expect(capture.snapshot(currentText: "Следующее сообщение", at: 4)?.finalFieldText
            == "Позвони Мише завтра")
    }

    @Test func wholeMessageReplacementKeepsOnlyPreviousIntactCorrection() {
        var capture = tracker()
        _ = capture.record("Позвони Мише завтра", at: 1)
        let ended5 = capture.record("Совсем другой текст", at: 2, committing: true)
        #expect(ended5)
        #expect(capture.snapshot(currentText: nil, at: 3)?.finalFieldText == "Позвони Мише завтра")
        #expect(CorrectionDiffEngine.candidates(from: AutoLearnRevision(
            original: "Позвони Маше завтра", corrected: "Совсем другой текст"
        )).isEmpty)
    }

    @Test func unsettledCorrectionIsRejectedAtEverySessionEnd() {
        for ending in ["Позвони Мише завтра", "", "Другой текст"] {
            var capture = tracker()
            _ = capture.record("Позвони Мише завтра", at: 1)
            _ = capture.record(ending, at: 1.1, committing: true)
            #expect(capture.snapshot(currentText: ending, at: 2) == nil)
        }
        var focusCapture = tracker()
        _ = focusCapture.record("Позвони Мише завтра", at: 1)
        #expect(focusCapture.snapshot(currentText: "Позвони Мише завтра", at: 1.1) == nil)
    }

    @Test func unseenFinalEditIsNotAssumedToBeSettled() {
        var capture = tracker()
        #expect(capture.snapshot(currentText: "Позвони Мише завтра", at: 10) == nil)
    }

    @Test func anchorLossPreservesLastIntactSnapshot() {
        let baseline = "Заголовок. Позвони Маше завтра. Конец"
        var capture = AutoLearnFieldTracker(
            baselineFieldText: baseline,
            pastedRange: (baseline as NSString).range(of: "Позвони Маше завтра."),
            originalPastedText: "Позвони Маше завтра."
        )
        _ = capture.record("Заголовок. Позвони Мише завтра. Конец", at: 1)
        let ended6 = capture.record("Новый заголовок и текст", at: 2)
        #expect(ended6)
        #expect(capture.snapshot(currentText: nil, at: 3)?.finalFieldText
            == "Заголовок. Позвони Мише завтра. Конец")
    }

    @Test func shortAndSingleWordCyrillicCorrectionsAreLearnable() {
        for (original, corrected) in [("Маша", "Миша"), ("кот", "код"), ("Привет Маша", "Привет Миша")] {
            #expect(CorrectionDiffEngine.keepsMostWords(original: original, corrected: corrected))
            #expect(!CorrectionDiffEngine.candidates(from: AutoLearnRevision(
                original: original, corrected: corrected
            )).isEmpty)
            var capture = tracker(original)
            let ended7 = capture.record(corrected, at: 1)
            #expect(!ended7)
            let ended8 = capture.record("", at: 2)
            #expect(ended8)
            #expect(capture.snapshot(currentText: nil, at: 3)?.finalFieldText == corrected)
        }
        #expect(!CorrectionDiffEngine.keepsMostWords(original: "Маша", corrected: "другой"))
    }

    @Test func retypingOneWordKeepsObservingIntermediateKeystrokes() {
        var capture = tracker("Маша")
        let intermediateEnded = capture.record("М", at: 1)
        #expect(!intermediateEnded)
        _ = capture.record("Ми", at: 1.1)
        _ = capture.record("Миш", at: 1.2)
        _ = capture.record("Миша", at: 1.3)
        _ = capture.record("", at: 2)
        #expect(capture.snapshot(currentText: nil, at: 3)?.finalFieldText == "Миша")
    }

    @Test func sampledFieldSupportsEditorsWithoutValueNotifications() {
        var capture = tracker()
        _ = capture.record("Позвони Мише завтра", at: 1)
        _ = capture.record("Позвони Мише завтра", at: 1.25)
        #expect(capture.snapshot(currentText: "Позвони Мише завтра", at: 2)?.finalFieldText == "Позвони Мише завтра")
    }

    @Test func mixedScriptsStillRejectWholesaleSpacedWordReplacement() {
        #expect(!CorrectionDiffEngine.keepsMostWords(
            original: "Позвони Маше завтра 東京", corrected: "Напиши Петру сегодня 東京"
        ))
    }

    // MARK: - AutoLearnAIReviewer response validation

    private let candidate = AutoLearnReviewCandidate(
        candidateID: UUID(),
        originalText: "Please call Jon Smith tomorrow",
        correctedText: "Please call John Smith tomorrow"
    )

    @Test func validDecisionIsAccepted() throws {
        let response = #"[{"candidateID":0,"learningAction":"addReplacementAndVocabulary","incorrectTextToReplace":"Jon Smith","correctedVocabularyTerm":"John Smith"}]"#

        let result = try AutoLearnAIReviewer.reviewResult(from: response, for: [candidate])

        #expect(result.unresolvedReviews.isEmpty)
        #expect(result.reviewDecisions.count == 1)
        let decision = try #require(result.reviewDecisions.first)
        #expect(decision.candidateID == candidate.candidateID)
        #expect(decision.learningAction == .addReplacementAndVocabulary)
        #expect(decision.incorrectTextToReplace == "Jon Smith")
        #expect(decision.correctedVocabularyTerm == "John Smith")
    }

    @Test func replacementSourceMissingFromOriginalTextIsRejected() throws {
        let response = #"[{"candidateID":0,"learningAction":"addReplacementOnly","incorrectTextToReplace":"Jan Smith","correctedVocabularyTerm":"John Smith"}]"#

        let result = try AutoLearnAIReviewer.reviewResult(from: response, for: [candidate])

        #expect(result.reviewDecisions.isEmpty)
        #expect(result.unresolvedReviews.map(\.reason) == [.invalidRequiredActionValues])
    }

    @Test func codeFencedResponseIsInvalid() {
        #expect(throws: AutoLearnAIReviewer.ReviewError.self) {
            try AutoLearnAIReviewer.reviewResult(from: "```json\n[]\n```", for: [candidate])
        }
    }

    // MARK: - WordReplacementStore

    private func makeContainer() throws -> ModelContainer {
        try ModelContainer(
            for: VocabularyWord.self, WordReplacement.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
    }

    private func decision(
        _ action: AutoLearnReviewAction,
        _ source: String?,
        _ destination: String
    ) -> AutoLearnReviewDecision {
        AutoLearnReviewDecision(
            candidateID: candidate.candidateID,
            learningAction: action,
            incorrectTextToReplace: source,
            correctedVocabularyTerm: destination
        )
    }

    @Test func applyCreatesReplacementAndVocabularyAndUndoRemovesThem() async throws {
        let container = try makeContainer()
        let store = WordReplacementStore(modelContainer: container)

        let summary = try await store.apply(
            [decision(.addReplacementAndVocabulary, "Jon Smith", "John Smith")],
            candidates: [candidate]
        )

        #expect(summary.createdCount == 1)
        #expect(summary.vocabularyCount == 1)
        let context = ModelContext(container)
        let rules = try context.fetch(FetchDescriptor<WordReplacement>())
        #expect(rules.map(\.originalText) == ["Jon Smith"])
        #expect(rules.map(\.replacementText) == ["John Smith"])
        #expect(try context.fetch(FetchDescriptor<VocabularyWord>()).map(\.word) == ["John Smith"])

        try await store.undo(try #require(summary.learnedCorrections.first))

        let afterUndo = ModelContext(container)
        #expect(try afterUndo.fetch(FetchDescriptor<WordReplacement>()).isEmpty)
        #expect(try afterUndo.fetch(FetchDescriptor<VocabularyWord>()).isEmpty)
    }

    @Test func applyAddsSourceToExistingRuleAndSkipsCycles() async throws {
        let container = try makeContainer()
        let seed = ModelContext(container)
        seed.insert(WordReplacement(originalText: "Jhon Smith", replacementText: "John Smith"))
        try seed.save()
        let store = WordReplacementStore(modelContainer: container)

        let summary = try await store.apply(
            [
                decision(.addReplacementOnly, "Jon Smith", "John Smith"),
                // "John Smith" → "Jhon Smith" would loop with the seeded rule.
                decision(.addReplacementOnly, "John Smith", "Jhon Smith"),
            ],
            candidates: [candidate]
        )

        #expect(summary.createdCount == 0)
        #expect(summary.updatedCount == 1)
        #expect(summary.vocabularyCount == 0)
        let rules = try ModelContext(container).fetch(FetchDescriptor<WordReplacement>())
        #expect(rules.map(\.originalText) == ["Jhon Smith, Jon Smith"])
    }
}
