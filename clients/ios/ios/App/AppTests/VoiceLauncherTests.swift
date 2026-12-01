import XCTest

@testable import App

/// Task 01a21e75 plan v2 stage 3: what a Voice surface's tap does, by
/// process. With the app's start hook the runner decides (background turn);
/// without it the tap opens Voice with the one-shot autoStart flag armed, so
/// the Voice tab listens with no second tap. The runner's own background
/// and hand-off paths are in VoiceTurnRunnerTests.
@MainActor
final class VoiceLauncherTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!
    private var savedStart: (@MainActor (VoicePartnerChoice?) async -> VoiceLaunchOutcome)?
    private var savedObserver: ((String) -> Void)?

    private let partner = VoicePartnerChoice(host: "app.example.test", agentID: "agent-1", name: "Alpha", lastUsedAt: nil)

    override func setUp() async throws {
        suiteName = "voice-launcher-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        savedStart = VoiceLauncher.start
        savedObserver = IntentLog.observer
    }

    override func tearDown() async throws {
        VoiceLauncher.start = savedStart
        IntentLog.observer = savedObserver
        defaults.removePersistentDomain(forName: suiteName)
    }

    private var autoStart: VoiceAutoStart { VoiceAutoStart(defaults: defaults) }

    private func emptyInstalls() -> InstallStore {
        InstallStore(defaults: defaults, tokenHosts: NoTokenHosts(), legacyHostHashes: [])
    }

    func testWithoutTheHookTheTapOpensVoiceWithAutoStartArmedOnce() async {
        let partners = VoicePartnerCache(defaults: defaults)
        partners.partner = partner
        let flag = autoStart
        let outcome = await VoiceLauncher.launch(
            nil, start: nil, fallback: { VoiceLauncher.fallback(installs: self.emptyInstalls(), partners: partners, autoStart: flag) })
        XCTAssertEqual(outcome, .openApp(DeepLink(host: "app.example.test", path: "/voice")))
        XCTAssertTrue(flag.take(), "the fallback armed autoStart, so the Voice tab listens at once")
        XCTAssertFalse(flag.take(), "consumed once: a second Voice load does not start the mic")
    }

    /// Device trace 2026-12-01: four Voice widget presses each ran
    /// `voice.perform process=app hook=true`, iOS refused the mic from the
    /// background ('!pla'), and the app the runner asked to open never came
    /// to the front, so the listening bar showed and went. The widget's tap
    /// therefore opens the app itself, before anything runs.
    func testTheVoiceWidgetTapOpensTheAppWhenRun() {
        XCTAssertTrue(VoiceWidgetTapIntent.openAppWhenRun, "the widget mic must bring Burrow to the front, not try a background turn")
    }

    /// The row the person tapped picks the install Voice opens on, ahead of
    /// the last partner; autoStart is armed so the mic is already on.
    func testTheWidgetOpenUsesTheChosenAgentsInstallAndArmsAutoStart() {
        let partners = VoicePartnerCache(defaults: defaults)
        partners.partner = partner
        let flag = autoStart
        let chosen = VoicePartnerChoice(host: "beta.example.test", agentID: "agent-2", name: "Beta", lastUsedAt: nil)
        let link = VoiceLauncher.fallback(chosen: chosen, installs: emptyInstalls(), partners: partners, autoStart: flag)
        XCTAssertEqual(link, DeepLink(host: "beta.example.test", path: "/voice"))
        XCTAssertTrue(flag.take())
        let lastUsed = VoiceLauncher.fallback(chosen: nil, installs: emptyInstalls(), partners: partners, autoStart: flag)
        XCTAssertEqual(lastUsed, DeepLink(host: "app.example.test", path: "/voice"))
    }

    func testWithTheHookTheTurnRunsInTheBackgroundAndNothingIsArmed() async {
        let flag = autoStart
        var asked: [VoicePartnerChoice?] = []
        var fellBack = false
        let outcome = await VoiceLauncher.launch(
            partner,
            start: { chosen in
                asked.append(chosen)
                return .background
            },
            fallback: {
                fellBack = true
                return VoiceLauncher.fallback(installs: self.emptyInstalls(), partners: VoicePartnerCache(defaults: self.defaults), autoStart: flag)
            })
        XCTAssertEqual(outcome, .background)
        XCTAssertEqual(asked, [partner], "the chosen agent reached the runner")
        XCTAssertFalse(fellBack)
        XCTAssertFalse(flag.take(), "a background turn never arms the open-listening flag")
    }

    func testTheRunnersOwnOpenIsPassedThrough() async {
        let link = DeepLink(host: "app.example.test", path: "/voice")
        let outcome = await VoiceLauncher.launch(nil, start: { _ in .openApp(link) }, fallback: { nil })
        XCTAssertEqual(outcome, .openApp(link))
    }

    func testWithNoInstallNothingOpensAndNothingIsArmed() async {
        let flag = autoStart
        let outcome = await VoiceLauncher.launch(
            nil, start: nil,
            fallback: { VoiceLauncher.fallback(installs: self.emptyInstalls(), partners: VoicePartnerCache(defaults: self.defaults), autoStart: flag) })
        XCTAssertNil(outcome)
        XCTAssertFalse(flag.take())
    }

    /// The intent itself, in the app process with a stand-in hook: it traces
    /// where it ran (ids and states only) and hands the turn to the hook.
    func testPerformInTheAppTracesProcessAndHookAndRunsTheTurn() async throws {
        guard #available(iOS 18, *) else { throw XCTSkip("StartVoiceTurnIntent is iOS 18+") }
        var lines: [String] = []
        IntentLog.observer = { lines.append($0) }
        var calls = 0
        VoiceLauncher.start = { _ in
            calls += 1
            return .background
        }
        _ = try await StartVoiceTurnIntent(agent: nil).perform()
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(lines.filter { $0.hasPrefix("step=voice.perform") }, ["step=voice.perform process=app hook=true agent=last"])
    }

    /// Where the hook is not installed (as in the widget extension), the
    /// trace says so. The fallback it then takes is covered above with
    /// injected stores; any flag it armed in the App Group is cleared here.
    func testPerformWithoutTheHookTracesHookFalse() async throws {
        guard #available(iOS 18, *) else { throw XCTSkip("StartVoiceTurnIntent is iOS 18+") }
        defer { _ = VoiceAutoStart().take() }
        var lines: [String] = []
        IntentLog.observer = { lines.append($0) }
        VoiceLauncher.start = nil
        _ = try await StartVoiceTurnIntent(agent: VoiceAgentEntity(partner)).perform()
        XCTAssertEqual(lines.filter { $0.hasPrefix("step=voice.perform") }, ["step=voice.perform process=app hook=false agent=chosen"])
    }

    #if DEBUG
        private func traceURL() -> URL {
            FileManager.default.temporaryDirectory.appendingPathComponent("voice-intent-trace-\(UUID().uuidString).log")
        }

        func testTheVoiceTraceKeepsOnlyVoiceStepsWithTheirPid() throws {
            let url = traceURL()
            defer { try? FileManager.default.removeItem(at: url) }
            let at = Date(timeIntervalSince1970: 1_800_000_000)
            VoiceIntentTrace.append("step=voice.perform process=extension hook=false agent=last", at: at, pid: 42, to: url)
            VoiceIntentTrace.append("route=widget_approve host=app.example.test status=200", at: at, pid: 42, to: url)
            VoiceIntentTrace.append("step=ask start", at: at, pid: 42, to: url)
            VoiceIntentTrace.append("step=voice.open process=app", at: at, pid: 43, to: url)
            let text = try String(contentsOf: url, encoding: .utf8)
            XCTAssertEqual(
                text,
                "2027-01-15T08:00:00Z pid=42 step=voice.perform process=extension hook=false agent=last\n"
                    + "2027-01-15T08:00:00Z pid=43 step=voice.open process=app\n")
            XCTAssertFalse(text.contains("app.example.test"))
        }

        func testTheVoiceTraceKeepsTheNewestLines() throws {
            let url = traceURL()
            defer { try? FileManager.default.removeItem(at: url) }
            for index in 0..<(VoiceIntentTrace.maxLines + 5) {
                VoiceIntentTrace.append("step=voice.send process=app hook=true n=\(index)", pid: 1, to: url)
            }
            let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
            XCTAssertEqual(lines.count, VoiceIntentTrace.maxLines)
            XCTAssertTrue(lines.last?.hasSuffix("n=\(VoiceIntentTrace.maxLines + 4)") == true)
            XCTAssertTrue(lines.first?.hasSuffix("n=5") == true)
        }
    #endif

    /// The Live Activity's Send passes the runner's answer through: the
    /// app opens only when the runner says so (the AI notice), and a
    /// process without the app's hooks does nothing.
    func testTheSendTapPassesTheRunnersOpenThrough() async {
        let link = DeepLink(host: "app.example.test", path: "/voice")
        let opened = await VoiceLauncher.sendTap { .openApp(link) }
        XCTAssertEqual(opened, .openApp(link))
        let stayed = await VoiceLauncher.sendTap { .background }
        XCTAssertEqual(stayed, .background)
        let none = await VoiceLauncher.sendTap(nil)
        XCTAssertEqual(none, .background)
    }
}

private struct NoTokenHosts: TokenHostListing {
    func storedHosts() -> [String] { [] }
}
