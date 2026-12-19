import SwiftUI
import AppKit

@MainActor
class NotchWindowManager: ObservableObject {
    @Published var isVisible = false
    private var windowController: NSWindowController?
    private var panel: NotchRecorderPanel?

    private let makeView: (NotchWindowManager, NotchRecorderScreenMetrics) -> AnyView
    private let enhancementService: AIEnhancementService

    init(engine: VoiceInkEngine, recorder: Recorder) {
        guard let enhancementService = engine.enhancementService else {
            preconditionFailure("VoiceInkEngine.enhancementService must be non-nil when creating NotchWindowManager")
        }
        self.enhancementService = enhancementService
        self.makeView = { manager, screenMetrics in
            AnyView(
                NotchRecorderView(stateProvider: engine, recorder: recorder, screenMetrics: screenMetrics)
                    .environmentObject(manager)
                    .environmentObject(enhancementService)
            )
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleHideNotification),
            name: NSNotification.Name("HideNotchRecorder"),
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func handleHideNotification() {
        hide()
    }

    func show() {
        if isVisible { return }
        if panel == nil { initializeWindow() }
        isVisible = true
        panel?.show()
    }

    func hide() {
        guard isVisible else { return }
        isVisible = false
        panel?.orderOut(nil)
    }

    func destroyWindow() {
        isVisible = false
        deinitializeWindow()
    }

    private func initializeWindow() {
        deinitializeWindow()
        let metrics = NotchRecorderPanel.calculateWindowMetrics(on: RecorderScreenResolver.resolve())
        let newPanel = NotchRecorderPanel(contentRect: metrics.frame)
        let hostingView = NSHostingView(rootView: makeView(self, newPanel.screenMetrics))
        // The panel owns its frame. SwiftUI sizing can cause a layout loop on show.
        hostingView.sizingOptions = []
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        newPanel.contentView = hostingView
        panel = newPanel
        windowController = NSWindowController(window: newPanel)
        newPanel.orderFrontRegardless()
    }

    private func deinitializeWindow() {
        panel?.orderOut(nil)
        windowController?.close()
        windowController = nil
        panel = nil
    }

    func toggle() {
        isVisible ? hide() : show()
    }
}
