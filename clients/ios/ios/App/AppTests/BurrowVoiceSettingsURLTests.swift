import UIKit
import XCTest

@testable import App

/// Task 01a23377 review round 1: "Open iOS Settings" beside blocked
/// notifications landed on the Settings root. The notification target opens
/// the app's notification settings; any other caller (the microphone card)
/// keeps the app's page in Settings.
final class BurrowVoiceSettingsURLTests: XCTestCase {
    func testTheNotificationsTargetOpensTheNotificationSettingsURL() {
        XCTAssertEqual(
            BurrowVoicePlugin.settingsURLString(target: "notifications"),
            UIApplication.openNotificationSettingsURLString)
        XCTAssertNotEqual(UIApplication.openNotificationSettingsURLString, UIApplication.openSettingsURLString)
    }

    func testOtherCallersKeepTheAppSettingsURL() {
        XCTAssertEqual(BurrowVoicePlugin.settingsURLString(target: nil), UIApplication.openSettingsURLString)
        XCTAssertEqual(BurrowVoicePlugin.settingsURLString(target: "microphone"), UIApplication.openSettingsURLString)
    }
}
