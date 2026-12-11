import Foundation
import Testing
@testable import VoiceInk

struct UpdaterConfigurationTests {
    @Test func updateFeedUsesOnlyForkReleasesAndRequiresSignatures() {
        let info = Bundle.main.infoDictionary ?? [:]
        #expect(info["SUFeedURL"] as? String == "https://github.com/ivolkoff/VoiceInk/releases/latest/download/appcast.xml")
        let publicKey = (info["SUPublicEDKey"] as? String).flatMap { Data(base64Encoded: $0) }
        #expect(publicKey?.count == 32)
        #expect(info["SUVerifyUpdateBeforeExtraction"] as? Bool == true)
        #expect(info["SURequireSignedFeed"] as? Bool == true)
        #expect(info["SUEnableAutomaticChecks"] as? Bool == true)
        #expect(info["SUAutomaticallyUpdate"] as? Bool == true)
    }
}
