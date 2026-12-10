import Foundation
import Testing
@testable import VoiceInk

struct AppSearchTests {
    @Test func blankQueryClearsResults() {
        #expect(AppSearchIndex.results(for: " \n\t", pages: [.settings], models: [], modes: []).isEmpty)
    }

    @Test func localizedKeywordsAndMultipleTokens() {
        let results = AppSearchIndex.results(for: "ГРОМКОСТЬ звук", pages: [.settings], models: [], modes: [])
        #expect(results.contains { $0.destination == .page(.settings) })
        #expect(AppSearchIndex.results(for: "несуществующая настройка", pages: [.settings], models: [], modes: []).isEmpty)
    }

    @Test func volumeQueryDoesNotMatchUnrelatedControlsOnTheSamePage() {
        let results = AppSearchIndex.results(for: "volume", pages: [.settings], models: [], modes: [])
        #expect(results.contains { $0.id == "setting-\(ViewType.settings.rawValue)-Start sound volume" })
        #expect(!results.contains { $0.id == "setting-\(ViewType.settings.rawValue)-Shortcuts" })
    }

    @Test func actualCustomModelsAndModesKeepTheirDestinations() {
        let model = CustomCloudModel(name: "custom-engine", displayName: "Моя модель Ёж", description: "", apiEndpoint: "https://example.invalid/transcribe", modelName: "test", supportedLanguages: [:])
        let mode = PowerModeConfig(name: "Рабочий режим Ёж", emoji: "🦔", isAIEnhancementEnabled: false)
        let models = AppSearchIndex.results(for: "МОЯ модель еж", pages: [], models: [model], modes: [])
        #expect(models.count == 1)
        #expect(models.first?.destination == .model("custom-engine"))
        let modes = AppSearchIndex.results(for: "рабочий ЕЖ", pages: [], models: [], modes: [mode])
        #expect(modes.count == 1)
        #expect(modes.first?.destination == .mode(mode.id))
        #expect(AppSearchIndex.results(for: "рабочий", pages: [], models: [], modes: []).isEmpty)
    }
}
