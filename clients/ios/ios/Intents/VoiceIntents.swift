import AppIntents
import Foundation

// What each Voice surface does (task 01a21e75 plan v2 stage 3). The Lock
// Screen Voice control was removed in device rev 5 and is not here.
//
// | Surface                         | Does                     | Why (trace line)                                   |
// |---------------------------------|--------------------------|----------------------------------------------------|
// | Home Screen Voice widget button | opens Voice listening    | step=voice.open process=app (device, see below)    |
// | Action button / Shortcuts       | background turn          | step=voice.perform process=app hook=true           |
// | Live Activity Send / Cancel     | acts on the running turn | step=voice.send|voice.cancel process=app hook=true |
//
// Device trace 2026-12-01 (stage 4): four widget presses each ran
// `voice.perform process=app hook=true`, then iOS refused the audio session
// from the background ('!pla', 561015905) and the runner's `.openApp`
// returned from a widget button never brought the app forward: the bar
// showed and went. So the widget's mic and rows now run OpenVoiceIntent
// (`openAppWhenRun`), which opens Voice already listening on every iOS.
//
// The Action button and Shortcuts run StartVoiceTurnIntent, a
// LiveActivityIntent, so iOS runs `perform` in the app's process, where
// IntentAppHooks installed
// `VoiceLauncher.start`. The turn then runs in the background with its Live
// Activity. When it cannot (speech not ready, Live Activities off, no mic
// permission, a call on the mic, no partner yet) the runner opens Voice
// with the one-shot autoStart flag armed, so the Voice tab listens with no
// second tap. When iOS refuses the mic from the background, the app opens
// on Voice and the runner starts the turn the moment it is in front.
// A perform with no hook (`hook=false`, a process without the app's hooks)
// takes that same open-listening fallback (`VoiceLauncher.launch`).
// A send the server refuses with `ai_disclosure_required` (the person has
// not seen the AI notice, task 01a1934d) ends the Live Activity, keeps
// nothing to resend, and opens Voice so the notice shows in the app.

/// How a Voice surface's tap ended.
enum VoiceLaunchOutcome: Equatable {
    /// The turn runs in the background with its Live Activity.
    case background
    /// The app must open, to Voice already listening (`VoiceAutoStart`).
    case openApp(DeepLink)
}

/// The one-tap Voice mic (task 01a21e75 stage 5). The app installs these in
/// `IntentAppHooks.install` (VoiceTurnRunner); the widget extension compiles
/// this file and installs nothing, so a tap that lands in the extension
/// falls back to opening Voice already listening. Mirrors `MeetingLauncher`.
enum VoiceLauncher {
    /// The agent chosen in the widget or control's configuration, or nil
    /// for the last one used.
    static var start: (@MainActor (VoicePartnerChoice?) async -> VoiceLaunchOutcome)?
    /// The send tap. `.openApp` when the server asks for the app first
    /// (the AI notice, task 01a1934d).
    static var send: (@MainActor () async -> VoiceLaunchOutcome)?
    static var cancel: (@MainActor () async -> Void)?

    /// `/voice` on the chosen agent's install (else the last partner's,
    /// else the selected one), with the one-shot autoStart flag armed. Nil
    /// with no install.
    static func fallback(
        chosen: VoicePartnerChoice? = nil, installs: InstallStore = .shared, partners: VoicePartnerCache = VoicePartnerCache(),
        autoStart: VoiceAutoStart = VoiceAutoStart()
    ) -> DeepLink? {
        guard let host = chosen?.host ?? partners.partner?.host ?? installs.selectedHost else { return nil }
        autoStart.arm()
        return DeepLink(host: host, path: "/voice")
    }

    /// What one Voice surface's tap does (plan v2 stage 3). With `start`
    /// installed (the app's process) the runner decides: a background turn,
    /// or the app opening on Voice. Without it (a process where the app's
    /// hooks are not installed) the tap takes the fallback: the app opens on
    /// Voice with the one-shot autoStart flag armed. Nil only when no install
    /// is saved.
    @MainActor
    static func launch(
        _ chosen: VoicePartnerChoice?, start: (@MainActor (VoicePartnerChoice?) async -> VoiceLaunchOutcome)?,
        fallback: () -> DeepLink?
    ) async -> VoiceLaunchOutcome? {
        if let start { return await start(chosen) }
        return fallback().map { .openApp($0) }
    }

    /// What the Live Activity's Send does: the runner's answer, or nothing
    /// in a process without the app's hooks.
    @MainActor
    static func sendTap(_ send: (@MainActor () async -> VoiceLaunchOutcome)?) async -> VoiceLaunchOutcome {
        await send?() ?? .background
    }

    /// Opens the app at `link` (iOS 18.2: in the result; 18.0-18.1: parked
    /// for the app's next launch).
    @available(iOS 18, *)
    @MainActor
    static func open(_ link: DeepLink) -> IntentResultContainer<Never, Never, Never, Never> {
        if #available(iOS 18.2, *) { return .result(opensIntent: OpenURLIntent(link.url)) }
        IntentNavigator.open(link)
        return .result()
    }
}

/// Starts a Voice turn with the last partner without bringing the app to
/// the foreground (iOS 18 `AudioRecordingIntent`; a Live Activity starts
/// with it, or the recording stops). A `LiveActivityIntent` too, so it runs
/// in the APP's process, where the launcher is. Used by the Home Screen
/// Voice widget (the Voice control was removed in device rev 5).
@available(iOS 18, *)
struct StartVoiceTurnIntent: AudioRecordingIntent, LiveActivityIntent {
    static var title: LocalizedStringResource = "Talk to Burrow"
    static var description = IntentDescription("Starts a Voice turn with an agent: the one you talked to last, or the one you pick.")
    /// Never opens the app to run: the turn runs in the background with its
    /// Live Activity (iOS only foregrounds it for the fallback).
    static var openAppWhenRun = false

    /// "Last used" by default (device rev 3).
    @Parameter(title: "Agent")
    var agent: VoiceAgentEntity?

    init() {}

    init(agent: VoiceAgentEntity?) {
        self.agent = agent
    }

    @MainActor
    func perform() async throws -> IntentResultContainer<Never, Never, Never, Never> {
        // Which process ran perform: ids and states only, never words.
        let chosen = agent?.choice
        let process = InstallQuery.isAppExtension ? "extension" : "app"
        let agentKind = chosen == nil ? "last" : "chosen"
        IntentLog.step("voice.perform", "process=\(process) hook=\(VoiceLauncher.start != nil) agent=\(agentKind)")
        switch await VoiceLauncher.launch(chosen, start: VoiceLauncher.start, fallback: { VoiceLauncher.fallback() }) {
        case .openApp(let link)?: return VoiceLauncher.open(link)
        case .background?, nil: return .result()
        }
    }
}

/// The Live Activity's send disc: ends the turn and sends it (or Retry).
@available(iOS 18, *)
struct SendVoiceTurnIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Send to Burrow"
    static var isDiscoverable = false

    @MainActor
    func perform() async throws -> IntentResultContainer<Never, Never, Never, Never> {
        IntentLog.step("voice.send", "process=\(InstallQuery.isAppExtension ? "extension" : "app") hook=\(VoiceLauncher.send != nil)")
        switch await VoiceLauncher.sendTap(VoiceLauncher.send) {
        case .openApp(let link): return VoiceLauncher.open(link)
        case .background: return .result()
        }
    }
}

/// The Live Activity's Cancel: ends the turn at once, sending nothing.
@available(iOS 18, *)
struct CancelVoiceTurnIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Cancel Voice"
    static var isDiscoverable = false

    @MainActor
    func perform() async throws -> some IntentResult {
        IntentLog.step("voice.cancel", "process=\(InstallQuery.isAppExtension ? "extension" : "app") hook=\(VoiceLauncher.cancel != nil)")
        await VoiceLauncher.cancel?()
        return .result()
    }
}

/// The intent behind the Voice widget's mic and its recent-agent rows.
typealias VoiceWidgetTapIntent = OpenVoiceIntent

/// The Voice widget's mic and rows, on every iOS version: opens Voice
/// already listening (the one-shot autoStart flag) on the chosen agent's
/// install. Device trace 2026-12-01: a background start from the widget was
/// refused by iOS with '!pla' on 4 of 4 presses, and the app the runner then
/// asked to open never came to the front, so the turn ended at once.
struct OpenVoiceIntent: AppIntent {
    static var title: LocalizedStringResource = "Open Voice"
    static var description = IntentDescription("Opens Voice, already listening.")
    static var openAppWhenRun = true
    static var isDiscoverable = false

    @Parameter(title: "Agent")
    var agent: VoiceAgentEntity?

    init() {}

    init(agent: VoiceAgentEntity?) {
        self.agent = agent
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        let chosen = agent?.choice
        IntentLog.step("voice.open", "process=\(InstallQuery.isAppExtension ? "extension" : "app") agent=\(chosen == nil ? "last" : "chosen")")
        if let link = VoiceLauncher.fallback(chosen: chosen) { IntentNavigator.open(link) }
        return .result()
    }
}

// MARK: - The agent a Voice surface talks to (device rev 3)

/// "Last used", or one agent on one install: the Voice widget's
/// configuration parameter. Its id is `last` or an agent
/// `EntityRef` (`<host>|<uuid>`); the host is never shown.
struct VoiceAgentEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Agent"
    static var defaultQuery = VoiceAgentQuery()
    static let lastUsedID = "last"
    static let lastUsed = VoiceAgentEntity(id: lastUsedID, name: "Last used", subtitle: "The agent you talked to last")

    let id: String
    let name: String
    let subtitle: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(name)", subtitle: "\(subtitle)", image: .init(systemName: id == Self.lastUsedID ? "clock.arrow.circlepath" : "cpu"))
    }

    init(id: String, name: String, subtitle: String) {
        self.id = id
        self.name = name
        self.subtitle = subtitle
    }

    init(_ agent: AgentEntity) {
        self.init(id: agent.id, name: agent.name, subtitle: agent.subtitle)
    }

    /// A recent partner, as a widget button's agent.
    init(_ partner: VoicePartnerChoice, subtitle: String = "Agent") {
        self.init(id: EntityRef(host: partner.host, uuid: partner.agentID).id, name: partner.name, subtitle: subtitle)
    }

    /// The partner the turn talks to; nil for "Last used".
    var choice: VoicePartnerChoice? {
        guard id != Self.lastUsedID, let ref = EntityRef(id) else { return nil }
        return VoicePartnerChoice(host: ref.host, agentID: ref.uuid, name: name, lastUsedAt: nil)
    }
}

struct VoiceAgentQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [VoiceAgentEntity] {
        let agents = identifiers.filter { $0 != VoiceAgentEntity.lastUsedID }
        let resolved = agents.isEmpty ? [] : try await AgentQuery().entities(for: agents).map(VoiceAgentEntity.init)
        return (identifiers.contains(VoiceAgentEntity.lastUsedID) ? [.lastUsed] : []) + resolved
    }

    func suggestedEntities() async throws -> [VoiceAgentEntity] {
        [.lastUsed] + (try await AgentQuery().suggestedEntities()).map(VoiceAgentEntity.init)
    }

    func entities(matching string: String) async throws -> [VoiceAgentEntity] {
        try await suggestedEntities().filter { $0.name.localizedCaseInsensitiveContains(string) }
    }

    func defaultResult() async -> VoiceAgentEntity? { .lastUsed }
}

/// The Voice widget's configuration: which agent the big mic talks to.
struct VoiceWidgetIntent: WidgetConfigurationIntent {
    static var title: LocalizedStringResource = "Voice"
    static var description = IntentDescription("Pick the agent the mic talks to.")

    @Parameter(title: "Agent")
    var agent: VoiceAgentEntity?

    init() {}
}
