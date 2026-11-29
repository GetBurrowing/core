import XCTest
@testable import App

/// iOS kills the app (TCC SIGABRT, "attempted to access privacy-sensitive data
/// without a usage description") the moment it asks for a capture device whose
/// usage key is missing from Info.plist. The web view asks too: a meeting page's
/// getUserMedia reaches TCC on behalf of the app. v1.1 (3) had no microphone key
/// and crashed on joining a meeting.
final class PrivacyUsageDescriptionTests: XCTestCase {
    private let info = Bundle(for: BurrowBridgeViewController.self).infoDictionary ?? [:]

    func testEveryCaptureTheWebViewCanRequestHasAUsageDescription() {
        // Meetings (LiveKit in the web view) use the microphone and the camera;
        // the chat composer uses the camera and the photo library.
        for key in ["NSMicrophoneUsageDescription", "NSCameraUsageDescription", "NSPhotoLibraryUsageDescription"] {
            let text = (info[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            XCTAssertFalse(text.isEmpty, "Info.plist has no \(key); iOS terminates the app when that capture is requested")
        }
    }

    /// The Voice tab (task 01a20dc5): the microphone text covers it, and the
    /// speech-recognition key is there in case the on-device transcriber asks.
    func testVoiceTabUsageDescriptions() {
        let mic = info["NSMicrophoneUsageDescription"] as? String ?? ""
        XCTAssertTrue(mic.contains("meeting") && mic.contains("Voice"), "the microphone text names meetings and the Voice tab")
        let speech = (info["NSSpeechRecognitionUsageDescription"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        XCTAssertFalse(speech.isEmpty, "Info.plist has no NSSpeechRecognitionUsageDescription; a speech request would terminate the app")
    }

    /// A LAN or .local install (task 01a1934d stage 1): iOS shows the local
    /// network prompt with this text, and without it the request is refused.
    func testLocalNetworkUsageDescription() {
        let text = (info["NSLocalNetworkUsageDescription"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        XCTAssertFalse(text.isEmpty, "Info.plist has no NSLocalNetworkUsageDescription; a server on the local network is unreachable")
    }
}

/// App Store privacy manifests (task 01a1934d stage 1). Each bundle declares
/// the required-reason APIs its own compiled sources call: ../Shared (every
/// target) reads standard and App Group defaults and a file's size through
/// attributesOfItem; App/WebLoadTrace.swift reads systemUptime. A deleted
/// manifest, an extra code or a dropped code fails here.
final class PrivacyManifestTests: XCTestCase {
    private static let shared: [String: Set<String>] = [
        "NSPrivacyAccessedAPICategoryUserDefaults": ["CA92.1", "1C8F.1"],
        "NSPrivacyAccessedAPICategoryFileTimestamp": ["C617.1", "3B52.1"],
    ]

    /// Bundle name to its expected reason codes, by API category.
    private static let expected: [String: [String: Set<String>]] = [
        "App": shared.merging(["NSPrivacyAccessedAPICategorySystemBootTime": ["35F9.1"]]) { $1 },
        "ShareExtension": shared,
        "BurrowWidgets": shared,
        "NotificationService": shared,
    ]

    private var appBundle: Bundle { Bundle(for: BurrowBridgeViewController.self) }

    private func bundles() -> [String: URL] {
        var found = ["App": appBundle.bundleURL]
        let plugIns = appBundle.builtInPlugInsURL
        let appexes = plugIns.flatMap { try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) } ?? []
        for url in appexes where url.pathExtension == "appex" {
            found[url.deletingPathExtension().lastPathComponent] = url
        }
        return found
    }

    private func manifest(in bundle: URL, file: StaticString = #filePath, line: UInt = #line) -> [String: Any]? {
        let url = bundle.appendingPathComponent("PrivacyInfo.xcprivacy")
        guard let data = try? Data(contentsOf: url) else {
            XCTFail("\(bundle.lastPathComponent) carries no PrivacyInfo.xcprivacy", file: file, line: line)
            return nil
        }
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            XCTFail("\(bundle.lastPathComponent)/PrivacyInfo.xcprivacy does not parse as a dictionary", file: file, line: line)
            return nil
        }
        return plist
    }

    func testEveryBundleEmbedsAManifest() {
        let found = bundles()
        XCTAssertEqual(Set(found.keys), Set(Self.expected.keys), "the app and its three extensions are all built in")
        for (name, url) in found.sorted(by: { $0.key < $1.key }) {
            XCTAssertNotNil(manifest(in: url), "\(name) has a parseable privacy manifest")
        }
    }

    func testEachManifestDeclaresExactlyItsTargetsReasonCodes() {
        for (name, url) in bundles().sorted(by: { $0.key < $1.key }) {
            guard let plist = manifest(in: url), let want = Self.expected[name] else { continue }
            let entries = plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]] ?? []
            var got: [String: Set<String>] = [:]
            for entry in entries {
                let type = entry["NSPrivacyAccessedAPIType"] as? String ?? ""
                got[type, default: []].formUnion(entry["NSPrivacyAccessedAPITypeReasons"] as? [String] ?? [])
            }
            XCTAssertEqual(got, want, "\(name) declares exactly the required-reason codes its sources need")
        }
    }

    func testNoBundleTracks() {
        for (name, url) in bundles().sorted(by: { $0.key < $1.key }) {
            guard let plist = manifest(in: url) else { continue }
            XCTAssertEqual(plist["NSPrivacyTracking"] as? Bool, false, "\(name) declares NSPrivacyTracking false")
            XCTAssertEqual((plist["NSPrivacyTrackingDomains"] as? [String])?.count, 0, "\(name) lists no tracking domains")
        }
    }

    /// The single list App Store Connect's nutrition labels copy: everything
    /// linked to the user, for app functionality only, never for tracking.
    func testAppDeclaresWhatItCollects() {
        guard let plist = manifest(in: appBundle.bundleURL) else { return }
        let types = plist["NSPrivacyCollectedDataTypes"] as? [[String: Any]] ?? []
        let names = Set(types.compactMap { $0["NSPrivacyCollectedDataType"] as? String })
        let want: Set<String> = [
            "NSPrivacyCollectedDataTypeName", "NSPrivacyCollectedDataTypeEmailAddress", "NSPrivacyCollectedDataTypeEmailsOrTextMessages",
            "NSPrivacyCollectedDataTypePhotosorVideos", "NSPrivacyCollectedDataTypeAudioData", "NSPrivacyCollectedDataTypeDeviceID",
        ]
        XCTAssertEqual(names, want)
        XCTAssertEqual(types.count, want.count, "each collected type is listed once")
        for type in types {
            let name = type["NSPrivacyCollectedDataType"] as? String ?? "?"
            XCTAssertEqual(type["NSPrivacyCollectedDataTypeLinked"] as? Bool, true, "\(name) is linked to the user")
            XCTAssertEqual(type["NSPrivacyCollectedDataTypeTracking"] as? Bool, false, "\(name) is not used for tracking")
            let purposes = type["NSPrivacyCollectedDataTypePurposes"] as? [String]
            XCTAssertEqual(purposes, ["NSPrivacyCollectedDataTypePurposeAppFunctionality"], "\(name) is for app functionality")
        }
    }
}
