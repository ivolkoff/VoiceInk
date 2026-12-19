import Foundation
import SwiftData
import AppKit
import os
import LLMkit

enum EnhancementPrompt {
    case transcriptionEnhancement
    case aiAssistant
}

@MainActor
class AIEnhancementService: ObservableObject {
    private let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "AIEnhancementService")

    @Published var isEnhancementEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnhancementEnabled, forKey: "isAIEnhancementEnabled")
            if isEnhancementEnabled {
                healSelectedPromptId()
            }
            NotificationCenter.default.post(name: .AppSettingsDidChange, object: nil)
            NotificationCenter.default.post(name: .enhancementToggleChanged, object: nil)
        }
    }

    @Published var useClipboardContext: Bool {
        didSet {
            UserDefaults.standard.set(useClipboardContext, forKey: "useClipboardContext")
        }
    }

    @Published var useScreenCaptureContext: Bool {
        didSet {
            UserDefaults.standard.set(useScreenCaptureContext, forKey: "useScreenCaptureContext")
            NotificationCenter.default.post(name: .AppSettingsDidChange, object: nil)
        }
    }

    @Published var customPrompts: [CustomPrompt] {
        didSet {
            if let encoded = try? JSONEncoder().encode(customPrompts) {
                UserDefaults.standard.set(encoded, forKey: "customPrompts")
            }
        }
    }

    @Published var selectedPromptId: UUID? {
        didSet {
            UserDefaults.standard.set(selectedPromptId?.uuidString, forKey: "selectedPromptId")
            NotificationCenter.default.post(name: .AppSettingsDidChange, object: nil)
            NotificationCenter.default.post(name: .promptSelectionChanged, object: nil)
        }
    }

    @Published var lastSystemMessageSent: String?
    @Published var lastUserMessageSent: String?

    var activePrompt: CustomPrompt? {
        guard let prompt = allPrompts.first(where: { $0.id == selectedPromptId }), prompt.isActive else {
            return nil
        }
        return prompt
    }

    var allPrompts: [CustomPrompt] {
        return customPrompts
    }

    var enabledPrompts: [CustomPrompt] {
        customPrompts.filter { $0.isActive }
    }

    func isPromptEnabled(_ id: UUID) -> Bool {
        customPrompts.first(where: { $0.id == id })?.isActive ?? false
    }

    func togglePromptEnabled(_ prompt: CustomPrompt) {
        guard let index = customPrompts.firstIndex(where: { $0.id == prompt.id }) else { return }
        customPrompts[index].isActive.toggle()

        if !customPrompts[index].isActive, selectedPromptId == prompt.id {
            selectedPromptId = enabledPrompts.first?.id
        }
    }

    private let aiService: AIService
    private let screenCaptureService: ScreenCaptureService
    private let customVocabularyService: CustomVocabularyService
    private var baseTimeout: TimeInterval {
        let stored = UserDefaults.standard.integer(forKey: "EnhancementTimeoutSeconds")
        return stored > 0 ? TimeInterval(stored) : 7
    }
    private let rateLimitInterval: TimeInterval = 1.0
    private var lastRequestTime: Date?
    private let modelContext: ModelContext
    
    @Published var lastCapturedClipboard: String?

    init(aiService: AIService = AIService(), modelContext: ModelContext) {
        self.aiService = aiService
        self.modelContext = modelContext
        self.screenCaptureService = ScreenCaptureService()
        self.customVocabularyService = CustomVocabularyService.shared

        self.isEnhancementEnabled = UserDefaults.standard.bool(forKey: "isAIEnhancementEnabled")
        self.useClipboardContext = UserDefaults.standard.bool(forKey: "useClipboardContext")
        self.useScreenCaptureContext = UserDefaults.standard.bool(forKey: "useScreenCaptureContext")
        if let savedPromptsData = UserDefaults.standard.data(forKey: "customPrompts") {
            self.customPrompts = Self.decodePromptsLossily(savedPromptsData)
        } else {
            self.customPrompts = []
        }

        if let savedPromptId = UserDefaults.standard.string(forKey: "selectedPromptId") {
            self.selectedPromptId = UUID(uuidString: savedPromptId)
        }


        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAPIKeyChange),
            name: .aiProviderKeyChanged,
            object: nil
        )

        initializePredefinedPrompts()
        // After the predefined list exists: an id dangling from a deleted prompt, a
        // restored Power Mode baseline or an import used to degrade every dictation
        // to the Default prompt with a toast until the user clicked a prompt.
        if isEnhancementEnabled {
            healSelectedPromptId()
        }
    }

    /// Resolves a selectedPromptId that points at nothing (or nothing enabled) to the
    /// first enabled prompt. Disabled prompts are never auto-selected: the fallbacks in
    /// togglePromptEnabled/deletePrompt and the Default fallback all honor isActive now.
    func healSelectedPromptId() {
        if let id = selectedPromptId, customPrompts.contains(where: { $0.id == id && $0.isActive }) {
            return
        }
        selectedPromptId = enabledPrompts.first?.id
    }

    /// One malformed element used to discard the whole saved prompt list; drop only the
    /// bad elements instead.
    private static func decodePromptsLossily(_ data: Data) -> [CustomPrompt] {
        if let prompts = try? JSONDecoder().decode([CustomPrompt].self, from: data) {
            return prompts
        }
        guard let raw = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        let decoder = JSONDecoder()
        return raw.compactMap { try? decoder.decode(CustomPrompt.self, from: JSONSerialization.data(withJSONObject: $0)) }
    }

    /// Title of another prompt already owning one of `words`, for save-time validation.
    func conflictingTriggerOwner(for words: [String], excluding excludedId: UUID?) -> String? {
        let lowered = Set(words.map { $0.lowercased() })
        return customPrompts.first(where: {
            $0.id != excludedId && !$0.triggerWords.filter({ lowered.contains($0.lowercased()) }).isEmpty
        })?.title
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func handleAPIKeyChange() {
        DispatchQueue.main.async {
            self.objectWillChange.send()
            if !self.aiService.isAPIKeyValid {
                self.isEnhancementEnabled = false
            }
        }
    }

    func getAIService() -> AIService? {
        return aiService
    }

    var isConfigured: Bool {
        aiService.isAPIKeyValid
    }

    private func waitForRateLimit() async throws {
        if let lastRequest = lastRequestTime {
            let timeSinceLastRequest = Date().timeIntervalSince(lastRequest)
            if timeSinceLastRequest < rateLimitInterval {
                try await Task.sleep(nanoseconds: UInt64((rateLimitInterval - timeSinceLastRequest) * 1_000_000_000))
            }
        }
        lastRequestTime = Date()
    }

    private func getSystemMessage(for mode: EnhancementPrompt) async -> String {
        let selectedTextContext: String
        if AXIsProcessTrusted() {
            if let selectedText = await SelectedTextService.fetchSelectedText(), !selectedText.isEmpty {
                selectedTextContext = "\n\n<CURRENTLY_SELECTED_TEXT>\n\(selectedText)\n</CURRENTLY_SELECTED_TEXT>"
            } else {
                selectedTextContext = ""
            }
        } else {
            selectedTextContext = ""
        }

        let clipboardContext = if useClipboardContext,
                              let clipboardText = lastCapturedClipboard,
                              !clipboardText.isEmpty {
            "\n\n<CLIPBOARD_CONTEXT>\n\(clipboardText)\n</CLIPBOARD_CONTEXT>"
        } else {
            ""
        }

        let screenCaptureContext = if useScreenCaptureContext,
                                   let capturedText = screenCaptureService.lastCapturedText,
                                   !capturedText.isEmpty {
            "\n\n<CURRENT_WINDOW_CONTEXT>\n\(capturedText)\n</CURRENT_WINDOW_CONTEXT>"
        } else {
            ""
        }

        let prompt = activePrompt
            ?? allPrompts.first(where: { $0.id == PredefinedPrompts.defaultPromptId && $0.isActive })
            ?? allPrompts.first(where: { $0.isActive })
        let customVocabulary = customVocabularyService.getCustomVocabulary(from: modelContext, for: prompt)

        let allContextSections = selectedTextContext + clipboardContext + screenCaptureContext

        let customVocabularySection = if !customVocabulary.isEmpty {
            """


            The following are important vocabulary words, proper nouns, and technical terms. When these words or similar-sounding words appear in the <TRANSCRIPT>, ensure they are spelled EXACTLY as shown below:
            <CUSTOM_VOCABULARY>
            \(customVocabulary)
            </CUSTOM_VOCABULARY>
            """
        } else {
            ""
        }

        let finalContextSection = allContextSections + customVocabularySection

        if let prompt, prompt.id == PredefinedPrompts.assistantPromptId {
            return prompt.promptText + finalContextSection
        }
        return (prompt?.finalPromptText ?? "Improve the following transcript.") + finalContextSection
    }

    private func makeRequest(text: String, mode: EnhancementPrompt) async throws -> String {
        guard isConfigured else {
            throw EnhancementError.notConfigured
        }

        guard !text.isEmpty else {
            return ""
        }

        let formattedText = "\n<TRANSCRIPT>\n\(text)\n</TRANSCRIPT>"
        let systemMessage = await getSystemMessage(for: mode)

        await MainActor.run {
            self.lastSystemMessageSent = systemMessage
            self.lastUserMessageSent = formattedText
        }

        if aiService.selectedProvider == .ollama {
            do {
                let result = try await aiService.enhanceWithOllama(
                    text: formattedText,
                    systemPrompt: systemMessage,
                    timeout: baseTimeout
                )
                return AIEnhancementOutputFilter.filter(result)
            } catch {
                if let localError = error as? LocalAIError {
                    switch localError {
                    case .timeout:
                        throw EnhancementError.timeout
                    default:
                        throw EnhancementError.customError(localError.errorDescription ?? "An unknown Ollama error occurred.")
                    }
                } else {
                    throw EnhancementError.customError(error.localizedDescription)
                }
            }
        }

        if aiService.selectedProvider == .localCLI {
            do {
                let result = try await aiService.enhanceWithLocalCLI(systemPrompt: systemMessage, userPrompt: formattedText)
                return AIEnhancementOutputFilter.filter(result)
            } catch {
                if let localError = error as? LocalCLIError {
                    throw EnhancementError.customError(localError.errorDescription ?? "An unknown Local CLI error occurred.")
                } else {
                    throw EnhancementError.customError(error.localizedDescription)
                }
            }
        }

        try await waitForRateLimit()

        do {
            let result: String
            switch aiService.selectedProvider {
            case .anthropic:
                result = try await AnthropicLLMClient.chatCompletion(
                    apiKey: aiService.apiKey,
                    model: aiService.currentModel,
                    messages: [.user(formattedText)],
                    systemPrompt: systemMessage,
                    timeout: baseTimeout
                )
            default:
                guard let baseURL = URL(string: aiService.selectedProvider.baseURL) else {
                    throw EnhancementError.customError("\(aiService.selectedProvider.rawValue) has an invalid API endpoint URL. Please update it in AI settings.")
                }
                let temperature = aiService.currentModel.lowercased().hasPrefix("gpt-5") ? 1.0 : 0.3
                let reasoningEffort = ReasoningConfig.getReasoningParameter(
                    for: aiService.selectedProvider,
                    modelName: aiService.currentModel
                )
                let extraBody = ReasoningConfig.getExtraBodyParameters(
                    for: aiService.selectedProvider,
                    modelName: aiService.currentModel
                )
                let extraHeaders: [String: String]? = (aiService.selectedProvider == .custom && !aiService.customHeaders.isEmpty)
                    ? aiService.customHeaders
                    : nil
                result = try await openAICompatibleChatCompletion(
                    baseURL: baseURL,
                    apiKey: aiService.apiKey,
                    model: aiService.currentModel,
                    systemPrompt: systemMessage,
                    userContent: formattedText,
                    temperature: temperature,
                    reasoningEffort: reasoningEffort,
                    extraBody: extraBody,
                    extraHeaders: extraHeaders,
                    timeout: baseTimeout
                )
            }
            return AIEnhancementOutputFilter.filter(result.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch let error as LLMKitError {
            throw mapLLMKitError(error)
        } catch let error as EnhancementError {
            throw error
        } catch {
            throw EnhancementError.customError(error.localizedDescription)
        }
    }

    /// Shared transport for requests that pick their own provider and model
    /// (Auto Learn review, selection edit) and cannot reuse `makeRequest`,
    /// which is bound to the enhancement selection and prompt.
    func chatCompletion(
        systemPrompt: String,
        userContent: String,
        provider: AIProvider,
        modelName: String,
        timeout: TimeInterval
    ) async throws -> String {
        let apiKey = APIKeyManager.shared.getAPIKey(forProvider: provider.rawValue) ?? ""

        do {
            let result: String
            switch provider {
            case .ollama:
                result = try await aiService.enhanceWithOllama(
                    text: userContent,
                    systemPrompt: systemPrompt,
                    model: modelName,
                    timeout: timeout
                )
            case .localCLI:
                result = try await aiService.enhanceWithLocalCLI(systemPrompt: systemPrompt, userPrompt: userContent)
            case .anthropic:
                result = try await AnthropicLLMClient.chatCompletion(
                    apiKey: apiKey,
                    model: modelName,
                    messages: [.user(userContent)],
                    systemPrompt: systemPrompt,
                    timeout: timeout
                )
            default:
                guard let baseURL = URL(string: provider.baseURL) else {
                    throw EnhancementError.notConfigured
                }
                result = try await openAICompatibleChatCompletion(
                    baseURL: baseURL,
                    apiKey: apiKey,
                    model: modelName,
                    systemPrompt: systemPrompt,
                    userContent: userContent,
                    temperature: modelName.lowercased().hasPrefix("gpt-5") ? 1.0 : 0.3,
                    reasoningEffort: ReasoningConfig.getReasoningParameter(for: provider, modelName: modelName),
                    extraBody: ReasoningConfig.getExtraBodyParameters(for: provider, modelName: modelName),
                    extraHeaders: provider == .custom && !aiService.customHeaders.isEmpty ? aiService.customHeaders : nil,
                    timeout: timeout
                )
            }
            return AIEnhancementOutputFilter.filter(result)
        } catch let error as LLMKitError {
            throw mapLLMKitError(error)
        }
    }

    /// Background-grade timeout shared by Auto Learn review and selection edit;
    /// the short dictation timeout would fail long requests repeatedly.
    var backgroundTimeout: TimeInterval {
        max(baseTimeout, 30)
    }

    /// Applies a spoken instruction to (or replaces) the selected text, using the
    /// enhancement provider and model so a Power Mode per-app provider applies.
    func editSelection(selectedText: String, spokenText: String) async throws -> String {
        let systemMessage = AIPrompts.selectionEdit
        let userMessage = SelectionEditService.makeUserMessage(selectedText: selectedText, spokenText: spokenText)
        let result = try await chatCompletion(
            systemPrompt: systemMessage,
            userContent: userMessage,
            provider: aiService.selectedProvider,
            modelName: aiService.currentModel,
            timeout: backgroundTimeout
        )
        guard !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw EnhancementError.enhancementFailed
        }
        lastSystemMessageSent = systemMessage
        lastUserMessageSent = userMessage
        return result
    }

    /// OpenAI-compatible chat completion built in-repo so that custom HTTP
    /// headers can be injected for the Custom provider. LLMkit's
    /// `OpenAILLMClient.chatCompletion` does not expose an `extraHeaders`
    /// parameter, so this mirrors its behaviour (endpoint, body, parsing) and
    /// throws `EnhancementError` so retry/error handling stays consistent.
    private func openAICompatibleChatCompletion(
        baseURL: URL,
        apiKey: String,
        model: String,
        systemPrompt: String?,
        userContent: String,
        temperature: Double,
        reasoningEffort: String?,
        extraBody: [String: Any]?,
        extraHeaders: [String: String]?,
        timeout: TimeInterval
    ) async throws -> String {
        var request = URLRequest(url: baseURL)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        // Custom headers applied last so the user can override defaults.
        if let extraHeaders = extraHeaders {
            for (key, value) in extraHeaders {
                request.setValue(value, forHTTPHeaderField: key)
            }
        }

        var messages: [[String: String]] = []
        if let systemPrompt = systemPrompt, !systemPrompt.isEmpty {
            messages.append(["role": "system", "content": systemPrompt])
        }
        messages.append(["role": "user", "content": userContent])

        var bodyDict: [String: Any] = [
            "model": model,
            "messages": messages,
            "temperature": temperature,
            "stream": false
        ]
        if let reasoningEffort = reasoningEffort {
            bodyDict["reasoning_effort"] = reasoningEffort
        }
        if let extraBody = extraBody {
            for (key, value) in extraBody {
                bodyDict[key] = value
            }
        }
        guard let body = try? JSONSerialization.data(withJSONObject: bodyDict) else {
            throw EnhancementError.customError("Failed to encode request body.")
        }
        request.httpBody = body

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            // Distinguish a request timeout (request.timeoutInterval elapsed) from a
            // generic connectivity failure so the caller can surface / retry it as a
            // timeout instead of a misleading "network error".
            if let urlError = error as? URLError, urlError.code == .timedOut {
                throw EnhancementError.timeout
            }
            throw EnhancementError.networkError
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            throw EnhancementError.networkError
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            if httpResponse.statusCode == 429 { throw EnhancementError.rateLimitExceeded }
            if (500...599).contains(httpResponse.statusCode) { throw EnhancementError.serverError }
            let message = String(data: data, encoding: .utf8) ?? ""
            throw EnhancementError.customError("HTTP \(httpResponse.statusCode): \(message)")
        }
        guard
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let choices = json["choices"] as? [[String: Any]],
            let first = choices.first,
            let message = first["message"] as? [String: Any],
            let content = message["content"] as? String
        else {
            throw EnhancementError.enhancementFailed
        }
        return content
    }

    private func mapLLMKitError(_ error: LLMKitError) -> EnhancementError {
        switch error {
        case .missingAPIKey:
            return .notConfigured
        case .httpError(let statusCode, let message):
            if statusCode == 429 { return .rateLimitExceeded }
            if (500...599).contains(statusCode) { return .serverError }
            return .customError("HTTP \(statusCode): \(message)")
        case .noResultReturned:
            return .enhancementFailed
        case .networkError:
            return .networkError
        case .timeout:
            return .timeout
        case .invalidURL, .decodingError, .encodingError:
            return .customError(error.localizedDescription ?? "An unknown error occurred.")
        }
    }

    private var retryOnTimeout: Bool {
        UserDefaults.standard.bool(forKey: "EnhancementRetryOnTimeout")
    }

    private func makeRequestWithRetry(text: String, mode: EnhancementPrompt, maxRetries: Int = 3, initialDelay: TimeInterval = 1.0) async throws -> String {
        var retries = 0
        var currentDelay = initialDelay

        while retries < maxRetries {
            do {
                return try await makeRequest(text: text, mode: mode)
            } catch let error as EnhancementError {
                switch error {
                case .networkError, .serverError, .rateLimitExceeded:
                    retries += 1
                    if retries < maxRetries {
                        logger.warning("Request failed, retrying in \(currentDelay, privacy: .public)s... (Attempt \(retries, privacy: .public)/\(maxRetries, privacy: .public))")
                        try await Task.sleep(nanoseconds: UInt64(currentDelay * 1_000_000_000))
                        currentDelay *= 2
                    } else {
                        logger.error("Request failed after \(maxRetries, privacy: .public) retries.")
                        throw error
                    }
                case .timeout:
                    if retryOnTimeout {
                        retries += 1
                        if retries < maxRetries {
                            logger.warning("Request timed out, retrying immediately... (Attempt \(retries, privacy: .public)/\(maxRetries, privacy: .public))")
                        } else {
                            logger.error("Request timed out after \(maxRetries, privacy: .public) retries.")
                            throw error
                        }
                    } else {
                        logger.error("Request timed out, failing immediately (retry disabled).")
                        throw error
                    }
                default:
                    throw error
                }
            } catch {
                let nsError = error as NSError
                if nsError.domain == NSURLErrorDomain && [NSURLErrorNotConnectedToInternet, NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost].contains(nsError.code) {
                    retries += 1
                    if retries < maxRetries {
                        logger.warning("Request failed with network error, retrying in \(currentDelay, privacy: .public)s... (Attempt \(retries, privacy: .public)/\(maxRetries, privacy: .public))")
                        try await Task.sleep(nanoseconds: UInt64(currentDelay * 1_000_000_000))
                        currentDelay *= 2
                    } else {
                        logger.error("Request failed after \(maxRetries, privacy: .public) retries with network error.")
                        throw EnhancementError.networkError
                    }
                } else {
                    throw error
                }
            }
        }

        throw EnhancementError.enhancementFailed
    }

    func enhance(_ text: String) async throws -> (String, TimeInterval, String?) {
        let startTime = Date()
        let enhancementPrompt: EnhancementPrompt = .transcriptionEnhancement

        if activePrompt == nil {
            await MainActor.run {
                NotificationManager.shared.showNotification(
                    title: String(localized: "No active prompts enabled. Using default prompt for this enhancement."),
                    type: .warning,
                    duration: 3,
                    isLoading: false
                )
            }
        }

        let promptName = activePrompt?.title

        do {
            let result = try await makeRequestWithRetry(text: text, mode: enhancementPrompt)
            // A reasoning-only or empty 200 response filters down to "". Treat that as a failure so
            // callers fall back to the raw transcript instead of pasting an empty string at the cursor.
            // Only when there was real input, though — an empty input (silent clip) legitimately
            // yields "" and must not surface a spurious "Enhancement failed" notification.
            if result.isEmpty, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw EnhancementError.enhancementFailed
            }
            let endTime = Date()
            let duration = endTime.timeIntervalSince(startTime)
            return (result, duration, promptName)
        } catch {
            throw error
        }
    }

    func captureScreenContext() async {
        guard CGPreflightScreenCaptureAccess() else {
            return
        }

        if let capturedText = await screenCaptureService.captureAndExtractText() {
            await MainActor.run {
                self.objectWillChange.send()
            }
        }
    }

    func captureClipboardContext() {
        lastCapturedClipboard = NSPasteboard.general.string(forType: .string)
    }
    
    func clearCapturedContexts() {
        lastCapturedClipboard = nil
        screenCaptureService.lastCapturedText = nil
    }

    func addPrompt(title: String, promptText: String, icon: PromptIcon = "doc.text.fill", description: String? = nil,
                   triggerWords: [String] = [], useSystemInstructions: Bool = true, includeVocabulary: Bool = true) {
        let newPrompt = CustomPrompt(title: title, promptText: promptText, icon: icon, description: description,
                                     triggerWords: triggerWords, useSystemInstructions: useSystemInstructions,
                                     includeVocabulary: includeVocabulary)
        // The old count==1 guard never fired: the predefined prompts are always present.
        let isFirstCustomPrompt = !customPrompts.contains(where: { !$0.isPredefined })
        customPrompts.append(newPrompt)
        if isFirstCustomPrompt {
            selectedPromptId = newPrompt.id
        }
    }

    func updatePrompt(_ prompt: CustomPrompt) {
        if let index = customPrompts.firstIndex(where: { $0.id == prompt.id }) {
            customPrompts[index] = prompt
        }
    }

    func deletePrompt(_ prompt: CustomPrompt) {
        customPrompts.removeAll { $0.id == prompt.id }
        if selectedPromptId == prompt.id {
            // Enabled only: a disabled fallback overrode the user's OFF state.
            selectedPromptId = enabledPrompts.first?.id
        }
    }

    func setActivePrompt(_ prompt: CustomPrompt) {
        // Selecting a disabled prompt from the menu is an explicit ask: enable it, or the
        // selection silently yields "Prompt: None" and dictations fall back to Default.
        if let index = customPrompts.firstIndex(where: { $0.id == prompt.id }), !customPrompts[index].isActive {
            customPrompts[index].isActive = true
        }
        selectedPromptId = prompt.id
    }

    private func initializePredefinedPrompts() {
        let predefinedTemplates = PredefinedPrompts.createDefaultPrompts()

        for template in predefinedTemplates {
            if let existingIndex = customPrompts.firstIndex(where: { $0.id == template.id }) {
                var updatedPrompt = customPrompts[existingIndex]
                updatedPrompt = CustomPrompt(
                    id: updatedPrompt.id,
                    title: template.title,
                    promptText: template.promptText,
                    isActive: updatedPrompt.isActive,
                    icon: template.icon,
                    description: template.description,
                    isPredefined: true,
                    triggerWords: updatedPrompt.triggerWords,
                    useSystemInstructions: template.useSystemInstructions,
                    includeVocabulary: updatedPrompt.includeVocabulary
                )
                customPrompts[existingIndex] = updatedPrompt
            } else {
                customPrompts.append(template)
            }
        }
    }
}

enum EnhancementError: Error {
    case notConfigured
    case invalidResponse
    case enhancementFailed
    case networkError
    case serverError
    case rateLimitExceeded
    case timeout
    case customError(String)
}

extension EnhancementError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return String(localized: "AI provider not configured. Please check your API key.")
        case .invalidResponse:
            return String(localized: "Invalid response from AI provider.")
        case .enhancementFailed:
            return String(localized: "AI enhancement failed to process the text.")
        case .networkError:
            return String(localized: "Network connection failed. Check your internet.")
        case .serverError:
            return String(localized: "The AI provider's server encountered an error. Please try again later.")
        case .rateLimitExceeded:
            return String(localized: "Rate limit exceeded. Please try again later.")
        case .timeout:
            return String(localized: "Enhancement request timed out. Check your connection or increase the timeout duration.")
        case .customError(let message):
            return message
        }
    }
}
