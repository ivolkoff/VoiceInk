import Foundation

struct AppSearchResult: Identifiable {
    enum Destination: Equatable {
        case page(ViewType)
        case model(String)
        case mode(UUID)
    }

    let id: String
    let title: String
    let page: ViewType
    let destination: Destination
    let keywords: String
}

/// Searches navigation and current libraries, never transcript or dictionary contents.
enum AppSearchIndex {
    static func results(for query: String, pages: [ViewType], models: [any TranscriptionModel], modes: [PowerModeConfig]) -> [AppSearchResult] {
        let tokens = fold(query).split(whereSeparator: \.isWhitespace)
        guard !tokens.isEmpty else { return [] }
        var entries = pages.map { page in
            AppSearchResult(id: "page-\(page.rawValue)", title: localized(page.rawValue), page: page,
                            destination: .page(page), keywords: page.rawValue + " " + keywords(for: page))
        }
        let settings: [(ViewType, [String])] = [
            (.settings, ["Shortcuts", "Primary Shortcut", "Secondary Shortcut", "Additional Shortcuts", "Cancel Recording", "Recording Feedback", "Interface Language", "Recorder Style", "Hide Dock Icon", "Launch at Login", "Show Announcements", "Export Settings", "Import Settings", "Diagnostics", "Auto-check Updates", "Automatically Download Updates", "Check for Updates", "Keep Clipboard Content", "Paste in Chunks", "Paste Method", "Sound Feedback", "Start sound volume", "Stop sound volume", "Mute Audio While Recording", "Audio Cleanup"]),
            (.audioInput, ["Input Mode", "Available Devices", "Prioritized Devices"]),
            (.models, ["Default Model", "Model Settings", "Language"]),
            (.dictionary, ["Word Replacements", "Auto Learn"]),
            (.enhancement, ["AI Provider", "Enhancement Prompts", "Enable Enhancement", "Edit selection by voice"])
        ]
        for (page, titles) in settings {
            for title in titles {
                entries.append(AppSearchResult(id: "setting-\(page.rawValue)-\(title)", title: localized(title), page: page,
                                               destination: .page(page), keywords: title))
            }
        }
        for model in models {
            entries.append(AppSearchResult(id: "model-\(model.name)", title: model.displayName, page: .models,
                                           destination: .model(model.name), keywords: "\(model.name) \(model.provider.rawValue) model transcription модель распознавание"))
        }
        for mode in modes {
            let apps = (mode.appConfigs ?? []).map(\.appName).joined(separator: " ")
            entries.append(AppSearchResult(id: "mode-\(mode.id)", title: mode.name, page: .powerMode,
                                           destination: .mode(mode.id), keywords: "power mode режим \(apps)"))
        }
        return entries.filter { entry in
            let haystack = fold(entry.title + " " + entry.keywords)
            return tokens.allSatisfy { haystack.contains($0) }
        }.sorted { lhs, rhs in
            let leftTitleMatch = tokens.allSatisfy { fold(lhs.title).contains($0) }
            let rightTitleMatch = tokens.allSatisfy { fold(rhs.title).contains($0) }
            if leftTitleMatch != rightTitleMatch { return leftTitleMatch }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }

    private static func localized(_ key: String) -> String {
        NSLocalizedString(key, comment: "")
    }

    private static func fold(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
    }

    private static func keywords(for page: ViewType) -> String {
        switch page {
        case .settings: return "preferences hotkey keyboard clipboard sound volume настройки сочетания клавиши буфер вставка звук громкость язык интерфейс"
        case .audioInput: return "microphone audio input cleanup микрофон аудио вход шум"
        case .models: return "model whisper parakeet cloud local language модели распознавание язык"
        case .powerMode: return "power mode automation режим автоматизация"
        case .enhancement: return "AI prompt provider enhancement улучшение промпт провайдер"
        case .dictionary: return "dictionary replacement auto learn словарь замены автообучение"
        case .layoutSwitcher: return "layout keyboard раскладка клавиатура"
        default: return ""
        }
    }
}
