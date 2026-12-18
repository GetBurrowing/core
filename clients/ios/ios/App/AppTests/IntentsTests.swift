import XCTest

@testable import App

/// Virtual time for ask-an-agent: `sleep` advances `now` and returns.
final class VirtualClock: IntentSleeper {
    var now = Date(timeIntervalSince1970: 1_000_000)
    private(set) var sleeps = 0

    func sleep(seconds: Double) async throws {
        sleeps += 1
        now = now.addingTimeInterval(seconds)
    }
}

/// A virtual clock that cancels the running task once `after` seconds pass.
/// `hook` runs after each sleep, with the virtual seconds elapsed, before
/// the cancel check.
final class CancellingClock: IntentSleeper {
    let virtual = VirtualClock()
    private let start: Date
    private let after: TimeInterval
    private let hook: ((TimeInterval) async -> Void)?

    init(after: TimeInterval, hook: ((TimeInterval) async -> Void)? = nil) {
        self.after = after
        self.hook = hook
        start = virtual.now
    }

    func sleep(seconds: Double) async throws {
        try await virtual.sleep(seconds: seconds)
        let elapsed = virtual.now.timeIntervalSince(start)
        await hook?(elapsed)
        if elapsed >= after { withUnsafeCurrentTask { $0?.cancel() } }
    }
}

private struct Declined: Error {}

/// Log lines captured through `IntentLog.observer`.
private final class AskStepLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func add(_ line: String) {
        lock.lock()
        lines.append(line)
        lock.unlock()
    }

    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }
}

final class IntentsTests: XCTestCase {
    private let a = "a.example.com"
    private let b = "b.example.com"
    private let agentID = "0a0a0a0a-0000-4000-8000-000000000001"
    private let dmID = "0d0d0d0d-0000-4000-8000-000000000001"
    private var defaultsName = ""
    private var saved: (IntentEnvironment, Bool, ((String, String, [String]) -> Void)?)!

    override func setUp() {
        super.setUp()
        StubURLProtocol.begin(self)
        defaultsName = "IntentsTests.\(UUID().uuidString)"
        saved = (IntentEnvironment.current, IntentHooks.indexesSpotlight, IntentHooks.didFetchEntities)
        IntentHooks.indexesSpotlight = false
        IntentHooks.didFetchEntities = nil
    }

    override func tearDown() {
        IntentEnvironment.current = saved.0
        IntentHooks.indexesSpotlight = saved.1
        IntentHooks.didFetchEntities = saved.2
        UserDefaults().removePersistentDomain(forName: defaultsName)
        super.tearDown()
    }

    /// An environment whose install list is exactly `hosts`, with the given
    /// bearers, a stubbed network and virtual time.
    private func env(
        tokens: [String: String], hosts: [String], clock: VirtualClock = VirtualClock(), sleeper: IntentSleeper? = nil
    ) -> IntentEnvironment {
        let defaults = UserDefaults(suiteName: defaultsName)!
        let store = InstallStore(defaults: defaults)
        let removeHook = InstallStore.didRemove
        InstallStore.didRemove = nil
        defer { InstallStore.didRemove = removeHook }
        for host in hosts { store.add(host: host) }
        XCTAssertEqual(store.installs.map(\.host), hosts)
        return IntentEnvironment(
            client: BurrowAPIClient(session: StubURLProtocol.session(), tokens: MemoryTokenStore(tokens: tokens)),
            installs: store, sleeper: sleeper ?? clock, now: { clock.now }, lastMeetingSpaces: LastMeetingSpaceStore(defaults: defaults))
    }

    private func json(_ text: String) -> Data { Data(text.utf8) }

    private func spacesBody(_ id: String, _ name: String) -> Data {
        json(#"{"spaces":[{"id":"\#(id)","name":"\#(name)","slug":null,"kind":"channel","agents":[]}]}"#)
    }

    private func approval(_ host: String, plan: Bool = true) -> ApprovalEntity {
        ApprovalEntity(
            id: EntityRef(host: host, uuid: "ab000000-0000-4000-8000-000000000001").id, title: "Burrow iOS: App Intents", isPlan: plan,
            spaceName: "Burrow iOS", subtitle: "")
    }

    private func space(_ host: String) -> SpaceEntity {
        SpaceEntity(
            id: EntityRef(host: host, uuid: "5a000000-0000-4000-8000-000000000001").id, name: "Internal Legacy Globex", isDirectMessage: false,
            pathSegment: "globex", subtitle: "Space")
    }

    private func agent(_ host: String) -> AgentEntity {
        AgentEntity(id: EntityRef(host: host, uuid: agentID).id, name: "Saru", subtitle: "Agent")
    }

    // MARK: Install isolation

    /// Install A is used FIRST, so anything that remembered "the" bearer or
    /// "the" host (the e03cc922 lesson) would have A's in hand when B's
    /// entity is resolved and acted on. B's requests must carry only B's.
    func testEntityResolutionUsesTheEntitysOwnHostBearerAfterAnotherInstall() async throws {
        IntentEnvironment.current = env(tokens: [a: "token-for-a", b: "token-for-b"], hosts: [a, b])
        StubURLProtocol.respond = { request in
            let host = request.url?.host ?? ""
            switch request.url?.path {
            case "/api/app/spaces": return (200, self.spacesBody(host == self.a ? "sa" : "sb", "Space on \(host)"))
            default: return (200, self.json(#"{"status":"approved"}"#))
            }
        }

        let fromA = try await SpaceQuery().entities(for: ["\(a)|sa"])
        XCTAssertEqual(fromA.map(\.id), ["\(a)|sa"])
        let usedA = StubURLProtocol.requests.count
        XCTAssertEqual(usedA, 1)

        let fromB = try await SpaceQuery().entities(for: ["\(b)|sb"])
        XCTAssertEqual(fromB.map(\.name), ["Space on \(b)"])
        let text = try await IntentActions().approve(approval(b)) { _ in }
        XCTAssertEqual(text, "Approved. Agents are starting.")

        let afterA = Array(StubURLProtocol.requests.dropFirst(usedA))
        XCTAssertEqual(afterA.count, 2)
        for request in afterA {
            XCTAssertEqual(request.url?.host, b)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer token-for-b")
        }
        XCTAssertEqual(afterA.last?.url?.path, "/api/app/approvals/ab000000-0000-4000-8000-000000000001/approve")
    }

    /// A mixed batch resolves each id on its own host, once per host.
    func testMixedBatchResolvesEachIdOnItsOwnHost() async throws {
        IntentEnvironment.current = env(tokens: [a: "token-for-a", b: "token-for-b"], hosts: [a, b])
        StubURLProtocol.respond = { request in
            let host = request.url?.host ?? ""
            return (200, self.spacesBody(host == self.a ? "sa" : "sb", host))
        }
        let found = try await SpaceQuery().entities(for: ["\(b)|sb", "\(a)|sa", "\(a)|missing"])
        XCTAssertEqual(found.map(\.id), ["\(b)|sb", "\(a)|sa"])
        let byHost = Dictionary(grouping: StubURLProtocol.requests, by: { $0.url?.host ?? "" })
        XCTAssertEqual(byHost[a]?.count, 1)
        XCTAssertEqual(byHost[b]?.count, 1)
        XCTAssertEqual(byHost[a]?.first?.value(forHTTPHeaderField: "Authorization"), "Bearer token-for-a")
        XCTAssertEqual(byHost[b]?.first?.value(forHTTPHeaderField: "Authorization"), "Bearer token-for-b")
    }

    func testUnknownHostIdIsNotFoundWithNoRequest() async throws {
        IntentEnvironment.current = env(tokens: [a: "token-for-a", "evil.example.com": "token-evil"], hosts: [a])

        let spaces = try await SpaceQuery().entities(for: ["evil.example.com|sa", "no-separator", "\(a)|", "|sa"])
        XCTAssertEqual(spaces.count, 0)
        let tasks = try await TaskQuery().entities(for: ["evil.example.com|t1"])
        XCTAssertEqual(tasks.count, 0)

        var asked = false
        do {
            _ = try await IntentActions().approve(approval("evil.example.com")) { _ in asked = true }
            XCTFail("an unknown host must not resolve")
        } catch let failure as IntentFailure {
            XCTAssertEqual(failure, .notFound)
        }
        XCTAssertFalse(asked, "nothing to confirm for an entity that does not resolve")
        XCTAssertEqual(StubURLProtocol.requests.count, 0)
    }

    // MARK: Confirmation before any request

    func testDeclinedConfirmationMakesZeroRequests() async throws {
        let environment = env(tokens: [a: "token-for-a", b: "token-for-b"], hosts: [a, b])
        let actions = IntentActions(env: environment)
        var prompts: [String] = []
        let decline: IntentActions.Confirm = { prompt in
            prompts.append(prompt)
            throw Declined()
        }

        await assertThrowsAsync(try await actions.approve(self.approval(a), confirm: decline))
        await assertThrowsAsync(try await actions.reject(self.approval(a, plan: false), note: "Tighten the copy", confirm: decline))
        await assertThrowsAsync(try await actions.send(self.space(a), message: "On my way", confirm: decline))

        XCTAssertEqual(StubURLProtocol.requests.count, 0, "a declined confirmation sends nothing")
        // Two installs saved: the install is named in confirmations.
        XCTAssertEqual(
            prompts,
            [
                "Approve the plan Burrow iOS: App Intents in Burrow iOS on a.example.com? Agents start building as soon as you approve.",
                "Reject the review Burrow iOS: App Intents in Burrow iOS on a.example.com? It goes back to the agent with your note.",
                "Send \"On my way\" to Internal Legacy Globex on a.example.com?",
            ])
    }

    func testRejectWithABlankNoteIsRefusedBeforeConfirmationOrRequest() async throws {
        let actions = IntentActions(env: env(tokens: [a: "token-for-a"], hosts: [a]))
        var asked = false
        do {
            _ = try await actions.reject(approval(a, plan: false), note: "  \n ") { _ in asked = true }
            XCTFail("a blank note must be refused")
        } catch let failure as IntentFailure {
            XCTAssertEqual(failure, .emptyNote)
        }
        XCTAssertFalse(asked)
        XCTAssertEqual(StubURLProtocol.requests.count, 0)
    }

    func testSingleInstallConfirmationOmitsTheInstall() async throws {
        let actions = IntentActions(env: env(tokens: [a: "token-for-a"], hosts: [a]))
        StubURLProtocol.respond = { _ in (201, self.json(#"{"message":{"id":"m1"}}"#)) }
        var prompt = ""
        let text = try await actions.send(space(a), message: "On my way") { prompt = $0 }
        XCTAssertEqual(prompt, "Send \"On my way\" to Internal Legacy Globex?")
        XCTAssertEqual(text, "Sent to Internal Legacy Globex.")
        XCTAssertEqual(StubURLProtocol.requests.first?.url?.path, "/api/app/spaces/5a000000-0000-4000-8000-000000000001/messages")
        XCTAssertEqual(StubURLProtocol.requests.first?.httpMethod, "POST")
    }

    /// Task 01a1934d: a Siri send to an agent before the person has seen the
    /// AI disclosure is refused by the server; Siri says to open the app.
    func testASendRefusedForTheAIDisclosureSaysOpenTheApp() async throws {
        let actions = IntentActions(env: env(tokens: [a: "token-for-a"], hosts: [a]))
        StubURLProtocol.respond = { _ in (403, self.json(#"{"error":"ai_disclosure_required"}"#)) }
        do {
            _ = try await actions.send(space(a), message: "On my way") { _ in }
            XCTFail("a refused send must throw")
        } catch let failure as IntentFailure {
            XCTAssertEqual(failure, .openAppFirst)
            XCTAssertEqual(
                failure.message,
                "Open Burrow to continue. Before your first message to an agent, Burrow shows how agents use what you send.")
        }
    }

    // MARK: Already handled

    func testConflictMapsToAlreadyHandled() async throws {
        let actions = IntentActions(env: env(tokens: [a: "token-for-a"], hosts: [a]))
        StubURLProtocol.respond = { _ in (409, self.json(#"{"error":"already_handled","by":"Alex Rivera"}"#)) }
        let named = try await actions.approve(approval(a)) { _ in }
        XCTAssertEqual(named, "Already approved by Alex Rivera.")

        StubURLProtocol.respond = { _ in (409, self.json(#"{"error":"already_handled","by":null}"#)) }
        let unnamed = try await actions.reject(approval(a), note: "No", confirm: { _ in })
        XCTAssertEqual(unnamed, "Already handled.")
    }

    func testFailuresMapToSpokenCopy() async throws {
        let actions = IntentActions(env: env(tokens: [a: "token-for-a"], hosts: [a]))
        StubURLProtocol.respond = { _ in (503, Data()) }
        do {
            _ = try await actions.approve(approval(a)) { _ in }
            XCTFail("expected a failure")
        } catch let failure as IntentFailure {
            XCTAssertEqual(failure.message, "Burrow couldn't reach a.example.com. Try again in a moment.")
        }
        StubURLProtocol.respond = { _ in (401, Data()) }
        do {
            _ = try await actions.approve(approval(a)) { _ in }
            XCTFail("expected a failure")
        } catch let failure as IntentFailure {
            XCTAssertEqual(failure.message, "You're signed out of Burrow. Open the app to sign in.")
        }
    }

    // MARK: Start a meeting

    func testStartMeetingNoProjectIsSpokenAndSuccessRemembersTheSpace() async throws {
        let environment = env(tokens: [a: "token-for-a"], hosts: [a])
        let actions = IntentActions(env: environment)
        StubURLProtocol.respond = { _ in (422, self.json(#"{"error":"no_project"}"#)) }
        do {
            _ = try await actions.startMeeting(host: a, spaceID: "s1")
            XCTFail("expected no_project")
        } catch let failure as IntentFailure {
            XCTAssertEqual(failure, .noProject(install: a))
        }
        XCTAssertNil(environment.lastMeetingSpaces.spaceID(for: a))

        StubURLProtocol.respond = { _ in (201, self.json(#"{"id":"m1","slug":"standup-1","path":"/meetings/standup-1"}"#)) }
        let link = try await actions.startMeeting(host: a, spaceID: "s1")
        XCTAssertEqual(link, DeepLink(host: a, path: "/meetings/standup-1"))
        XCTAssertEqual(environment.lastMeetingSpaces.spaceID(for: a), "s1")
        XCTAssertNil(environment.lastMeetingSpaces.spaceID(for: b), "remembered per host")
    }

    // MARK: Ask an agent

    private func askResponder(polls: [String]) -> (URLRequest) -> (Int, Data) {
        var pollIndex = 0
        let lock = NSLock()
        return { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/dm") {
                return (200, self.json(#"{"space_id":"\#(self.dmID)","path_segment":"\#(self.dmID)"}"#))
            }
            if request.httpMethod == "POST" {
                return (201, self.json(#"{"message":{"id":"q0"}}"#))
            }
            lock.lock()
            defer { lock.unlock() }
            let body = pollIndex < polls.count ? polls[pollIndex] : "[]"
            pollIndex += 1
            return (200, self.json(#"{"messages":\#(body)}"#))
        }
    }

    func testAskAgentReturnsThatAgentsReplyAtPollThreeIgnoringOthers() async throws {
        let clock = VirtualClock()
        let actions = IntentActions(env: env(tokens: [a: "token-for-a"], hosts: [a], clock: clock))
        StubURLProtocol.respond = askResponder(polls: [
            "[]",
            #"[{"id":"m1","author_type":"user","author_id":"u1","content":"Following."},"#
                + #"{"id":"m2","author_type":"agent","author_id":"0a0a0a0a-0000-4000-8000-000000000999","content":"Not me."}]"#,
            #"[{"id":"m3","author_type":"agent","author_id":"\#(agentID)","content":"Yes. The copy is final. Ship it today."}]"#,
        ])

        let outcome = try await actions.askAgent(agent(a), question: "Is the banner copy final?")

        XCTAssertEqual(outcome, .reply("Yes. The copy is final. Ship it today."))
        XCTAssertEqual(
            IntentCopy.agentSays(agent: "Saru", reply: "Yes. The copy is final. Ship it today."), "Saru says: Yes. The copy is final. Ship it today.")
        let requests = StubURLProtocol.requests
        XCTAssertEqual(requests.count, 5, "dm, post, three polls")
        guard requests.count == 5 else { return }
        XCTAssertEqual(requests[0].url?.path, "/api/app/agents/\(agentID)/dm")
        XCTAssertEqual(requests[1].url?.path, "/api/app/spaces/\(dmID)/messages")
        let posted = String(decoding: try XCTUnwrap(StubURLProtocol.bodies[1]), as: UTF8.self)
        XCTAssertTrue(
            posted.contains(IntentCopy.voiceQuestion("Is the banner copy final?")), "the question, then the ask for a short spoken reply")
        XCTAssertEqual(requests[2].url?.query, "after=q0")
        XCTAssertEqual(requests[4].url?.query, "after=m2", "the cursor moves past messages already seen")
        XCTAssertEqual(clock.sleeps, 3)
    }

    // MARK: What Siri speaks for a reply (task 01a13c1d)

    func testTheVoiceQuestionIsTheQuestionThenTheSpokenReplyRequest() {
        XCTAssertEqual(
            IntentCopy.voiceQuestion("What's deployed today?"),
            "What's deployed today?\n\n(Asked by voice through Siri, which reads the reply aloud: please answer in one to three "
                + "short plain sentences, with no markdown, lists, links, code or tables.)")
    }

    func testAnAlreadyPlainShortReplyIsSpokenUnchanged() {
        let reply = "Yes. The copy is final and approved. I'll post the link once CI is green."
        XCTAssertEqual(SpokenReply.text(reply), reply)
        XCTAssertEqual(IntentCopy.agentSays(agent: "Saru", reply: reply), "Saru says: \(reply)")
    }

    func testHeadingsBoldItalicAndInlineCodeLoseTheirMarks() {
        let reply = "## Deployed today\n\n**core** shipped the *new* `ask` route and __two__ fixes, not ~~three~~."
        XCTAssertEqual(SpokenReply.text(reply), "Deployed today. core shipped the new ask route and two fixes, not three.")
    }

    func testAnUnderscoreInsideAWordIsKept() {
        XCTAssertEqual(SpokenReply.text("The ask_outcome line is logged."), "The ask_outcome line is logged.")
    }

    func testALinkOrImageKeepsOnlyItsText() {
        let reply = "See [the PR](https://github.com/example/core/pull/1) and ![the chart](https://example.com/c.png) for details."
        XCTAssertEqual(SpokenReply.text(reply), "See the PR and the chart for details.")
    }

    func testBulletsAndNumberedItemsBecomeSentences() {
        let reply = "Deployed today:\n- core 1.4 to production\n* the iOS build\n\u{2022} the web app\n+ [x] the voice worker!\n1. a fix\n2) another fix"
        XCTAssertEqual(
            SpokenReply.text(reply),
            "Deployed today: core 1.4 to production. the iOS build. the web app. the voice worker! a fix. another fix.")
    }

    func testACodeFenceIsDroppedWithItsContents() {
        let reply = "Run this:\n```sh\nmix test --only voice\n```\nThen it passes."
        XCTAssertEqual(SpokenReply.text(reply), "Run this: Then it passes.")
    }

    func testAURLOnlyLineAndBareURLsAreDropped() {
        let reply = "The deploy finished.\n\nhttps://example.com/deploys/42\n\nLogs are at <https://example.com/logs> (https://example.com/x) now."
        XCTAssertEqual(SpokenReply.text(reply), "The deploy finished. Logs are at now.")
    }

    func testTablePipesAndSeparatorRowsAreDropped() {
        let reply = "| Service | Version |\n|---|:---:|\n| core | 1.4 |"
        XCTAssertEqual(SpokenReply.text(reply), "Service, Version. core, 1.4.")
    }

    func testWhitespaceCollapsesAndABlockquoteLosesItsMark() {
        XCTAssertEqual(SpokenReply.text("  > Two   spaces\n>  and a\twrapped line  "), "Two spaces and a wrapped line.")
    }

    func testAReplyWithNothingSpeakableSaysTheReplyIsInBurrow() {
        XCTAssertEqual(SpokenReply.text("```\ncode only\n```\nhttps://example.com"), "")
        XCTAssertEqual(IntentCopy.agentSays(agent: "Saru", reply: "https://example.com"), "Saru replied. The full reply is in Burrow.")
    }

    func testALongReplyIsCutAtTheLastWholeSentenceThatFits() {
        let first = String(repeating: "a", count: 140) + "."
        let second = String(repeating: "b", count: 150) + "."
        let third = "This sentence would pass the cap."
        // 141 + 1 + 151 = 293 fits; adding the third does not.
        XCTAssertEqual(SpokenReply.text("\(first) \(second) \(third)"), "\(first) \(second) The full reply is in Burrow.")
        XCTAssertEqual(SpokenReply.cap, 300)
    }

    func testAReplyExactlyAtTheCapIsNotCut() {
        let reply = String(repeating: "a", count: 299) + "."
        XCTAssertEqual(SpokenReply.text(reply), reply)
        XCTAssertEqual(SpokenReply.text(reply + " More."), "\(reply) The full reply is in Burrow.")
    }

    func testAFirstSentenceLongerThanTheCapIsCutAtAWord() {
        let reply = Array(repeating: "word", count: 100).joined(separator: " ") + "."
        let spoken = SpokenReply.text(reply)
        XCTAssertTrue(spoken.hasSuffix("word\u{2026} The full reply is in Burrow."), spoken)
        XCTAssertLessThanOrEqual(spoken.count, SpokenReply.cap + 1 + IntentCopy.fullReplyInBurrow.count + 1)
    }

    func testAskAgentTimesOutAfterTheWindowWithNoExtraRequest() async throws {
        let clock = VirtualClock()
        let start = clock.now
        let actions = IntentActions(env: env(tokens: [a: "token-for-a"], hosts: [a], clock: clock))
        StubURLProtocol.respond = askResponder(polls: [])

        // The pre-27 window (iOS 27's 90 s window has its own tests below).
        let outcome = try await actions.askAgent(agent(a), question: "Is the banner copy final?", window: AskAgent.window(longRunning: false))

        XCTAssertEqual(outcome, .timedOut)
        let polls = Int(AskAgent.replyWindow / AskAgent.pollInterval)
        XCTAssertEqual(polls, 10)
        XCTAssertEqual(StubURLProtocol.requests.count, 2 + polls, "no request once the window has passed")
        XCTAssertEqual(clock.now.timeIntervalSince(start), AskAgent.replyWindow + AskAgent.pollInterval)
        XCTAssertEqual(IntentCopy.agentTimedOut(agent: "Saru"), "Saru is still working on it. Burrow will notify you.")
    }

    // MARK: Ask an agent with no question yet (task 01a13c1d stage 3)

    /// "Ask Saru in Burrow" carries no question (a phrase cannot hold a
    /// String), so the Ask asks for one by the agent's name, once, and then
    /// posts the answer and waits for the reply.
    func testAnAskWithNoQuestionAsksForOneByTheAgentsNameAndThenWaitsForTheReply() async throws {
        let lines = AskStepLines()
        IntentLog.observer = { lines.add($0) }
        defer { IntentLog.observer = nil }
        var prompts: [String] = []
        let question = try await AskAgentIntent.resolvedQuestion(nil, agent: "Saru") { prompt in
            prompts.append(prompt)
            return "  Is the banner copy final?  "
        }
        XCTAssertEqual(prompts, ["What should I ask Saru?"], "asked once, by the agent's name")
        XCTAssertEqual(question, "Is the banner copy final?")

        let actions = IntentActions(env: env(tokens: [a: "token-for-a"], hosts: [a]))
        StubURLProtocol.respond = askResponder(polls: [
            #"[{"id":"m3","author_type":"agent","author_id":"\#(agentID)","content":"Yes, final."}]"#
        ])
        let outcome = try await actions.askAgent(agent(a), question: question)

        XCTAssertEqual(outcome, .reply("Yes, final."))
        let posts = StubURLProtocol.requests.filter { $0.httpMethod == "POST" && $0.url?.path == "/api/app/spaces/\(dmID)/messages" }
        XCTAssertEqual(posts.count, 1, "the question is posted exactly once")
        let steps = lines.all.filter { $0.hasPrefix("step=ask ") }.map {
            $0.replacingOccurrences(of: #"\d+$"#, with: "N", options: .regularExpression)
        }
        XCTAssertEqual(steps, ["step=ask question=requested", "step=ask outcome=answered seconds=N"])
        for line in lines.all {
            for banned in ["banner", "final", "Saru"] {
                XCTAssertFalse(line.contains(banned), "a log line carries the question, reply or name: \(line)")
            }
        }
    }

    func testAnAskThatAlreadyHasAQuestionDoesNotAskAgain() async throws {
        var asked = 0
        let question = try await AskAgentIntent.resolvedQuestion(" What's deployed? ", agent: "Saru") { _ in
            asked += 1
            return "other"
        }
        XCTAssertEqual(question, "What's deployed?")
        XCTAssertEqual(asked, 0)
    }

    func testABlankQuestionIsAskedForAndABlankAnswerIsRefusedBeforeAnyRequest() async throws {
        StubURLProtocol.respond = { _ in (500, Data()) }
        var asked = 0
        do {
            _ = try await AskAgentIntent.resolvedQuestion("   ", agent: "Saru") { _ in
                asked += 1
                return " "
            }
            XCTFail("a blank answer must not become a question")
        } catch IntentFailure.emptyMessage {
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertEqual(asked, 1, "a blank question is asked for, once")
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }

    // MARK: Ask an agent, iOS 27 long-running window (task 01a111bb stage 5)

    private func emptyPolls(_ count: Int) -> [String] { Array(repeating: "[]", count: count) }

    private var replyAt46s: [String] {
        // Poll k runs at 2k s; the reply first shows at the poll at 46 s.
        emptyPolls(22) + [#"[{"id":"m9","author_type":"agent","author_id":"\#(agentID)","content":"Done."}]"#]
    }

    func testTheWindowIs90SecondsOnIOS27And20Below() {
        XCTAssertEqual(AskAgent.window(longRunning: true), 90)
        XCTAssertEqual(AskAgent.window(longRunning: false), 20)
        XCTAssertEqual(AskAgent.window(longRunning: false), AskAgent.replyWindow, "below 27 the window is unchanged")
        if #available(iOS 27, *) {
            XCTAssertEqual(AskAgent.currentWindow, 90)
        } else {
            XCTAssertEqual(AskAgent.currentWindow, 20)
        }
    }

    func testAReplyAt45SecondsAnswersOnIOS27AndTimesOutBelow() async throws {
        let long = IntentActions(env: env(tokens: [a: "token-for-a"], hosts: [a], clock: VirtualClock()))
        StubURLProtocol.respond = askResponder(polls: replyAt46s)
        let answered = try await long.askAgent(agent(a), question: "Done?", window: AskAgent.window(longRunning: true))
        XCTAssertEqual(answered, .reply("Done."))
        XCTAssertEqual(StubURLProtocol.requests.count, 2 + 23)

        StubURLProtocol.reset()
        let short = IntentActions(env: env(tokens: [a: "token-for-a"], hosts: [a], clock: VirtualClock()))
        StubURLProtocol.respond = askResponder(polls: replyAt46s)
        let timedOut = try await short.askAgent(agent(a), question: "Done?", window: AskAgent.window(longRunning: false))
        XCTAssertEqual(timedOut, .timedOut)
        XCTAssertEqual(StubURLProtocol.requests.count, 2 + 10, "exactly the old 20 s polling")
    }

    func testCancellingAt30SecondsSendsNoFurtherRequest() async throws {
        let clock = VirtualClock()
        let start = clock.now
        let actions = IntentActions(env: env(tokens: [a: "token-for-a"], hosts: [a], clock: clock))
        StubURLProtocol.respond = askResponder(polls: [])
        do {
            _ = try await actions.askAgent(
                agent(a), question: "Done?", window: AskAgent.window(longRunning: true),
                isCancelled: { clock.now.timeIntervalSince(start) >= 30 })
            XCTFail("a cancelled ask must not return an outcome")
        } catch is CancellationError {}
        XCTAssertEqual(StubURLProtocol.requests.count, 2 + 14, "polls at 2..28 s only")
        XCTAssertEqual(clock.now.timeIntervalSince(start), 30)
    }

    func testACancelledTaskStopsPolling() async throws {
        let clock = CancellingClock(after: 30)
        let actions = IntentActions(env: env(tokens: [a: "token-for-a"], hosts: [a], clock: clock.virtual, sleeper: clock))
        StubURLProtocol.respond = askResponder(polls: [])
        let task = Task { try await actions.askAgent(agent(a), question: "Done?", window: AskAgent.window(longRunning: true)) }
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(StubURLProtocol.requests.count, 2 + 14)
    }

    /// The 17-for-16 CI failure of the test above (task 01a285d6): a request
    /// an earlier test started on its own stub session and never awaited
    /// lands while this ask polls. It must not count as one of the ask's
    /// requests, and it is reported as a stray instead of hidden.
    func testAStrayRequestFromAnEarlierTestDoesNotShiftTheAskCount() async throws {
        let old = StubURLProtocol.session()
        StubURLProtocol.reset()
        let strayURL = URL(string: "https://\(a)/api/app/counts")!
        let clock = CancellingClock(after: 30) { elapsed in
            if elapsed == 10 { _ = try? await old.data(from: strayURL) }
        }
        let actions = IntentActions(env: env(tokens: [a: "token-for-a"], hosts: [a], clock: clock.virtual, sleeper: clock))
        StubURLProtocol.respond = askResponder(polls: [])
        let task = Task { try await actions.askAgent(agent(a), question: "Done?", window: AskAgent.window(longRunning: true)) }
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(StubURLProtocol.requests.count, 2 + 14)
        XCTAssertEqual(StubURLProtocol.strays.map(\.path), ["/api/app/counts"])
        XCTAssertEqual(StubURLProtocol.strays.count, 1)
        StubURLProtocol.clearStrays()
    }

    /// A stray is red, not hidden: the stray check fails the test it lands
    /// in, naming the request's method and path.
    func testAStrayFailsTheTestItLandsInNamingItsMethodAndPath() async {
        let old = StubURLProtocol.session()
        StubURLProtocol.reset()
        _ = try? await old.data(from: URL(string: "https://\(a)/api/app/counts")!)
        XCTAssertEqual(StubURLProtocol.requests.count, 0)
        XCTExpectFailure("the stray is reported") { $0.compactDescription.contains("GET /api/app/counts") }
        StubURLProtocol.failOnStrays()
        XCTAssertTrue(StubURLProtocol.strays.isEmpty, "reported once, then forgotten")
    }

    func testNoRequestAfterThe90SecondWindowAndProgressIsMonotonic() async throws {
        let clock = VirtualClock()
        let start = clock.now
        let actions = IntentActions(env: env(tokens: [a: "token-for-a"], hosts: [a], clock: clock))
        StubURLProtocol.respond = askResponder(polls: [])
        var fractions: [Double] = []
        let outcome = try await actions.askAgent(agent(a), question: "Done?", window: AskAgent.window(longRunning: true)) {
            fractions.append($0)
        }
        XCTAssertEqual(outcome, .timedOut)
        XCTAssertEqual(StubURLProtocol.requests.count, 2 + 45, "dm, post, 45 polls, nothing after 90 s")
        XCTAssertEqual(clock.now.timeIntervalSince(start), 92)
        XCTAssertEqual(fractions.count, 45, "progress on every poll")
        XCTAssertEqual(fractions, fractions.sorted())
        XCTAssertEqual(Set(fractions).count, fractions.count, "strictly increasing")
        XCTAssertEqual(fractions.last, 1)
        XCTAssertTrue(fractions.allSatisfy { $0 > 0 && $0 <= 1 })
    }

    /// The timeout fallback: the agent's later reply is an ordinary chat
    /// push (stage 2: author_id, author_type, mutable-content), which the
    /// NSE (stage 4) turns into a communication notification naming the
    /// message and conversation. No new server push.
    func testTheFallbackReplyPushNamesItsEntities() throws {
        let info: [AnyHashable: Any] = [
            "aps": ["alert": ["title": "Saru in Saru", "body": "Done."], "mutable-content": 1, "category": "SUITE_MESSAGE"],
            "kind": "chat_message", "install_host": a, "space_id": dmID, "message_id": "3e000000-0000-4000-8000-000000000002",
            "author_id": agentID, "author_type": "agent", "author_name": "Saru", "space_name": "Saru",
        ]
        let payload = try XCTUnwrap(CommunicationPayload(userInfo: info))
        XCTAssertEqual(payload.authorType, "agent")
        XCTAssertEqual(payload.senderID, "\(a)|\(agentID)")
        XCTAssertEqual(payload.messageEntityID, "\(a)|3e000000-0000-4000-8000-000000000002")
        XCTAssertEqual(payload.conversationEntityID, "\(a)|\(dmID)")
        let intent = CommunicationNotification.sendMessageIntent(payload)
        XCTAssertEqual(intent.sender?.displayName, "Saru")
        XCTAssertNil(intent.speakableGroupName, "an agent DM is one-to-one")
        if #available(iOS 27, *) {
            XCTAssertEqual(CommunicationNotification.entityIdentifiers(payload).map { $0.identifier }, [payload.messageEntityID, payload.conversationEntityID])
        }
        XCTAssertEqual(
            PushPayload(userInfo: info).replyDonation(), .messageSent(host: a, spaceID: dmID, recipients: [DonationRecipient(type: "agent", id: agentID)]))
        XCTAssertEqual(IntentCopy.agentReplyWillNotify(agent: "Saru"), "Saru is still working on it. The reply will arrive as a notification.")
    }

    // MARK: Copy and entities

    func testWaitingSummaryRowsAndDialog() {
        func approvalRow(_ n: Int) -> (id: String, approval: BurrowApproval) {
            (
                "\(a)|ap\(n)",
                BurrowApproval(
                    id: "ap\(n)", kind: "plan", title: "Plan \(n)", spaceName: "Burrow iOS", spacePathSegment: nil, taskID: nil, insertedAt: nil,
                    summary: nil)
            )
        }
        let tasks = (1...3).map { BurrowTask(id: "t\($0)", title: "Task \($0)", status: "in_progress", projectName: "Core") }
        let summary = WaitingSummary(approvals: [approvalRow(1), approvalRow(2)], tasks: tasks)
        XCTAssertEqual(summary.rows.map(\.title), ["Plan 1", "Plan 2", "Task 1"])
        XCTAssertEqual(summary.rows.map(\.symbol), ["checkmark.seal", "checkmark.seal", "checklist"])
        XCTAssertEqual(summary.more, 2)
        XCTAssertEqual(IntentCopy.andMore(summary.more), "And 2 more")
        XCTAssertEqual(summary.dialog, "You have 2 approvals and 3 tasks. The first is Plan 1.")
        XCTAssertEqual(WaitingSummary(approvals: [], tasks: []).dialog, "Nothing is waiting for you.")
        XCTAssertEqual(WaitingSummary(approvals: [approvalRow(1)], tasks: []).dialog, "You have 1 approval. The first is Plan 1.")
    }

    func testSubtitlesLeadWithTheTypeAndNameTheInstallOnlyWhenSeveral() {
        let single = env(tokens: [:], hosts: [a])
        let space = BurrowSpace(id: "s1", name: "Saru", kind: "dm")
        XCTAssertEqual(SpaceEntity(space, host: a, env: single).subtitle, "Direct message")
        XCTAssertEqual(SpaceEntity(space, host: a, env: single).pathSegment, "s1", "no path_segment: the id, never a slug")
        let task = BurrowTask(id: "t1", title: "Ship", status: "in_progress", projectName: "Core")
        XCTAssertEqual(TaskEntity(task, host: a, env: single).subtitle, "Task in Core, in_progress")

        UserDefaults().removePersistentDomain(forName: defaultsName)
        let multi = env(tokens: [:], hosts: [a, b])
        multi.installs.updateName("Legacy Burrow", for: b)
        XCTAssertEqual(
            AgentEntity(BurrowAgent(id: "g1", name: "Saru", slug: nil, role: "historian"), host: b, env: multi).subtitle, "Agent, historian, Legacy Burrow")
        XCTAssertEqual(SpaceEntity(BurrowSpace(id: "s2", name: "Globex", kind: "channel"), host: b, env: multi).id, "\(b)|s2")
    }

    func testEntityRefParsesOnlyHostPipeUUID() {
        XCTAssertEqual(EntityRef("a.example.com|abc"), EntityRef(host: "a.example.com", uuid: "abc"))
        XCTAssertNil(EntityRef("abc"))
        XCTAssertNil(EntityRef("a.example.com|"))
        XCTAssertNil(EntityRef("|abc"))
        XCTAssertNil(EntityRef("A.Example.com|abc"), "hosts are stored normalised")
        XCTAssertNil(EntityRef("a.example.com/x|abc"))
        XCTAssertNil(EntityRef("a.example.com|abc|def"))
    }

    func testWebViewPagesNameTheirEntity() {
        let id = "5a000000-0000-4000-8000-000000000001"
        let page = { (path: String) in URL(string: "https://\(self.a)\(path)") }
        XCTAssertEqual(EntityActivity.target(for: page("/chat/\(id)"), host: a, spaceIDsBySegment: [:]), .space(id: "\(a)|\(id)"))
        XCTAssertEqual(EntityActivity.target(for: page("/chat/globex"), host: a, spaceIDsBySegment: ["globex": id]), .space(id: "\(a)|\(id)"))
        XCTAssertNil(EntityActivity.target(for: page("/chat/unknown"), host: a, spaceIDsBySegment: [:]))
        XCTAssertEqual(EntityActivity.target(for: page("/tasks/\(id)"), host: a, spaceIDsBySegment: [:]), .task(id: "\(a)|\(id)"))
        XCTAssertNil(EntityActivity.target(for: page("/tasks"), host: a, spaceIDsBySegment: [:]))
        XCTAssertNil(EntityActivity.target(for: URL(string: "https://\(b)/tasks/\(id)"), host: a, spaceIDsBySegment: [:]))
    }

    func testDeepLinksForEntitiesUseThePathSegment() {
        XCTAssertEqual(DeepLink.space(host: a, pathSegment: "0d0d0d0d-0000-4000-8000-000000000001")?.path, "/chat/0d0d0d0d-0000-4000-8000-000000000001")
        XCTAssertNil(DeepLink.space(host: a, pathSegment: "../admin"))
    }
}

/// `XCTAssertThrowsError` for async expressions.
func assertThrowsAsync<T>(_ expression: @autoclosure () async throws -> T, file: StaticString = #filePath, line: UInt = #line) async {
    do {
        _ = try await expression()
        XCTFail("expected an error", file: file, line: line)
    } catch {}
}
