import Testing
@testable import VoiceInk

@MainActor
struct MainWindowNavigationTests {
    @Test func settingsSurvivesWindowCreation() {
        let navigation = MainWindowNavigation()
        var requestedScene: String?

        navigation.navigate(to: .settings, showExisting: { false }) { scene in
            requestedScene = scene
        }

        #expect(requestedScene == MainWindowNavigation.sceneID)
        #expect(navigation.pendingDestination == .settings)
    }

    @Test func existingWindowReceivesLatestDestinationWithoutOpeningAnother() {
        let navigation = MainWindowNavigation()
        for destination in [ViewType.models, .meetings] {
            navigation.navigate(to: destination, showExisting: { true }) { _ in
                Issue.record("Unexpected duplicate window")
            }
        }

        #expect(navigation.pendingDestination == .meetings)
    }
}
