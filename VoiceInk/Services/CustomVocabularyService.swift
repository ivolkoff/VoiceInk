import Foundation
import SwiftUI
import SwiftData

class CustomVocabularyService {
    static let shared = CustomVocabularyService()

    private init() {}

    func getCustomVocabulary(from context: ModelContext, for prompt: CustomPrompt?) -> String {
        guard prompt?.includeVocabulary != false else { return "" }
        guard let customWords = getCustomVocabularyWords(from: context), !customWords.isEmpty else {
            return ""
        }

        let wordsText = customWords.joined(separator: ", ")
        return "Important Vocabulary: \(wordsText)"
    }

    private func getCustomVocabularyWords(from context: ModelContext) -> [String]? {
        var descriptor = FetchDescriptor<VocabularyWord>(sortBy: [
            SortDescriptor(\VocabularyWord.dateAdded, order: .reverse),
            SortDescriptor(\VocabularyWord.word)
        ])
        descriptor.fetchLimit = 500

        do {
            let items = try context.fetch(descriptor)
            let words = items.map { $0.word }
            return words.isEmpty ? nil : words
        } catch {
            return nil
        }
    }
}
