import SwiftUI
import WidgetKit
import XCTest

/// Evidence only, not an assertion suite: renders the share sheet and the
/// widgets with ImageRenderer to PNGs for the stage evidence canvas. The
/// share sheet and widgets are hard to drive headlessly on a simulator.
/// Run with the Render scheme and `TEST_RUNNER_BURROW_RENDER_DIR=<dir>`.
@MainActor
final class ExtensionRenderTests: XCTestCase {
    private var outDir: URL!
    private let now = Date()

    override func setUpWithError() throws {
        let environment = ProcessInfo.processInfo.environment
        let dir = environment["BURROW_RENDER_DIR"].flatMap { $0.isEmpty ? nil : $0 }
        try XCTSkipIf(dir == nil, "BURROW_RENDER_DIR not set")
        outDir = URL(fileURLWithPath: dir!)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        defer { fitMisses = [] }
        guard !fitMisses.isEmpty else { return }
        // Also kept beside the PNGs, so a run's misses can be read by name.
        let log = outDir.appendingPathComponent("fit-misses.txt")
        let text = fitMisses.joined(separator: "\n") + "\n"
        if let handle = try? FileHandle(forWritingTo: log) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(text.utf8))
            try? handle.close()
        } else {
            try Data(text.utf8).write(to: log)
        }
        XCTFail("fit probes failed:\n" + fitMisses.joined(separator: "\n"))
    }

    /// Every render also runs the fit probes (task 01a21e75 stage 7):
    /// counts never truncate, install labels drop whole, rows stay inside.
    /// A render that breaks one is recorded here and fails the test.
    private var fitMisses: [String] = []

    @discardableResult
    private func save<V: View>(_ name: String, _ view: V, size: CGSize, dark: Bool = false) throws -> UIImage {
        FitProbe.isEnabled = true
        FitProbe.reset()
        defer {
            let misses = FitProbe.misses()
            if !misses.isEmpty { fitMisses.append("\(name): \(misses.joined(separator: "; "))") }
            FitProbe.isEnabled = false
        }
        let framed =
            view
            .frame(width: size.width, height: size.height)
            .environment(\.colorScheme, dark ? .dark : .light)
        let renderer = ImageRenderer(content: framed)
        renderer.scale = 3
        let image = try XCTUnwrap(renderer.uiImage, name)
        try XCTUnwrap(image.pngData()).write(to: outDir.appendingPathComponent("\(name).png"))
        return image
    }

    /// ImageRenderer draws neither ScrollView nor UIKit-backed controls
    /// (TextField, Menu), so the share sheet is snapshotted from a real
    /// window instead.
    private func snapshot<V: View>(_ name: String, _ view: V, size: CGSize, settle: TimeInterval = 0.6) throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.overrideUserInterfaceStyle = .light
        let host = UIHostingController(rootView: view)
        window.rootViewController = host
        window.isHidden = false
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(settle))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        window.isHidden = true
        try XCTUnwrap(image.pngData()).write(to: outDir.appendingPathComponent("\(name).png"))
    }

    // MARK: Share sheet

    private func sheet(_ configure: (ShareSheetModel) -> Void) -> some View {
        let model = ShareSheetModel(install: Install(host: "burrow.example.net"))
        configure(model)
        return ShareSheetView(model: model, onCancel: {}, onDone: {})
    }

    private let spaces = [
        try! JSONDecoder().decode(
            BurrowSpace.self,
            from: Data(
                """
                {"id":"s1","name":"Internal Legacy Globex","slug":"globex","kind":"channel","agents":[{"id":"a1","name":"Saru","slug":"saru"}]}
                """.utf8))
    ]

    func testShareSheetStates() throws {
        let size = CGSize(width: 402, height: 560)
        let url = SharePayload.url(URL(string: "https://example.com/launch-brief")!)
        try snapshot(
            "share-loading",
            sheet {
                $0.payload = url
                $0.debugSet(phase: .loadingSpaces)
            }, size: size)
        try snapshot("share-not-signed-in", sheet { $0.debugSet(phase: .notSignedIn) }, size: size)
        try snapshot(
            "share-sent",
            sheet {
                $0.payload = url
                $0.debugSet(phase: .ready, spaces: spaces)
                $0.selectedSpaceID = "s1"
                $0.debugSet(phase: .sent(spaceName: "Internal Legacy Globex"))
            }, size: size)
        try snapshot(
            "share-failed",
            sheet {
                $0.payload = url
                $0.debugSet(phase: .ready, spaces: spaces)
                $0.selectedSpaceID = "s1"
                $0.selectedAgentID = "a1"
                $0.message = "Can you check the dates?"
                $0.debugSet(phase: .ready, banner: .sendFailed)
            }, size: size)
    }

    // MARK: Large files (task 01a120be stage 4)

    /// A sparse file of `bytes` (no disk is used for the zeros).
    private func sparseFile(_ name: String, bytes: Int64) throws -> MultipartForm.FilePart {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(bytes))
        try handle.close()
        return MultipartForm.FilePart(filename: name, mimeType: "video/quicktime", url: url)
    }

    func testLargeFileShareStates() throws {
        let size = CGSize(width: 402, height: 560)
        let config = UploadConfig(maxUploadBytes: 1_073_741_824, maxUploadLabel: "1 GB", chunkBytes: 33_554_432, multipartMaxBytes: 8_000_000)
        let big = try sparseFile("launch-walkthrough.mov", bytes: 900_000_000)
        let tooBig = try sparseFile("quarterly-raw.mov", bytes: 1_153_433_600)
        try snapshot(
            "share-large-900mb",
            sheet {
                $0.debugSet(phase: .ready, spaces: spaces, uploadConfig: config)
                $0.payload = .file(big)
                $0.selectedSpaceID = "s1"
                $0.message = "Launch walkthrough, final cut"
            }, size: size)
        try snapshot(
            "share-too-large",
            sheet {
                $0.debugSet(phase: .ready, spaces: spaces, uploadConfig: config)
                $0.payload = .file(tooBig)
                $0.selectedSpaceID = "s1"
            }, size: size)
        try snapshot(
            "share-handed-off",
            sheet {
                $0.debugSet(phase: .ready, spaces: spaces, uploadConfig: config)
                $0.payload = .file(big)
                $0.selectedSpaceID = "s1"
                $0.debugSet(phase: .handedOff)
            }, size: size)
    }

    // MARK: iPad (task 01a10db6 stage 2)

    /// iPad Pro 13-inch (M5), in points.
    private let padPortrait = CGSize(width: 1032, height: 1376)
    private let padLandscape = CGSize(width: 1376, height: 1032)
    /// A 1/3 Split View column in landscape: compact width.
    private let padSplitThird = CGSize(width: 438, height: 1032)
    private let phone = CGSize(width: 402, height: 874)

    private func picker(_ sizeClass: UserInterfaceSizeClass) -> some View {
        let defaults = UserDefaults(suiteName: "ExtensionRenderTests.\(UUID().uuidString)")
        let model = InstallPickerModel(store: InstallStore(defaults: defaults))
        return InstallPickerView(model: model, onContinue: { _ in })
            .environment(\.horizontalSizeClass, sizeClass)
    }

    /// The share extension as the system presents it on iPad: a form sheet
    /// of `BurrowLayout.sheetWidth` x 620 centred over the host app.
    private func shareFormSheet<V: View>(_ sheet: V, in size: CGSize) -> some View {
        ZStack {
            BurrowColor.surfaceMuted.color
            sheet
                .environment(\.horizontalSizeClass, .regular)
                .frame(width: BurrowLayout.sheetWidth, height: 620)
                .clipShape(RoundedRectangle(cornerRadius: BurrowRadius.box, style: .continuous))
        }
        .frame(width: size.width, height: size.height)
    }

    private func readySheet() -> some View {
        sheet {
            $0.payload = SharePayload.url(URL(string: "https://example.com/launch-brief")!)
            $0.debugSet(phase: .ready, spaces: spaces)
            $0.selectedSpaceID = "s1"
            $0.message = "Can you check the dates?"
        }
    }

    func testInstallPickerOnIPadAndIPhone() throws {
        try snapshot("ipad-picker-portrait", picker(.regular), size: padPortrait, settle: 1.5)
        try snapshot("ipad-picker-landscape", picker(.regular), size: padLandscape, settle: 1.5)
        try snapshot("ipad-picker-split-third", picker(.compact), size: padSplitThird, settle: 1.5)
        try snapshot("iphone-picker", picker(.compact), size: phone, settle: 1.5)
    }

    func testShareSheetOnIPadAndIPhone() throws {
        try snapshot("ipad-share-portrait", shareFormSheet(readySheet(), in: padPortrait), size: padPortrait)
        try snapshot("ipad-share-landscape", shareFormSheet(readySheet(), in: padLandscape), size: padLandscape)
        try snapshot(
            "ipad-share-split-third", readySheet().environment(\.horizontalSizeClass, .compact),
            size: CGSize(width: padSplitThird.width, height: 620))
        try snapshot(
            "iphone-share", readySheet().environment(\.horizontalSizeClass, .compact),
            size: CGSize(width: phone.width, height: 560))
    }

    // MARK: Widgets

    private func widgetFrame<V: View>(_ view: V) -> some View {
        view
            .fitProbeRoot()
            .background(BurrowColor.surface.color)
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .padding(12)
            .background(BurrowColor.surfaceMuted.color)
    }

    // MARK: Siri and Shortcuts snippets (task 01a10db6 stage 3)

    /// The system card a snippet sits in: the spoken/printed dialog line on
    /// top, then the snippet, on the system material over a wallpaper. The
    /// card and the dialog line are iOS's; only the snippet is ours. iOS
    /// draws its own Confirm and Cancel under a confirmation, not shown here.
    private func siriCard<V: View>(dialog: String, _ snippet: V) -> some View {
        ZStack(alignment: .top) {
            LinearGradient(colors: [Color(white: 0.55), Color(white: 0.35)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            VStack(alignment: .leading, spacing: 0) {
                Text(dialog)
                    .font(.body)
                    .foregroundStyle(BurrowColor.onSurface.color)
                    .padding([.horizontal, .top], 16)
                snippet
            }
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
            .padding(12)
        }
    }

    func testSiriSnippets() throws {
        let size = CGSize(width: 402, height: 520)
        func row(_ n: Int, _ title: String, _ space: String) -> (id: String, approval: BurrowApproval) {
            (
                "burrow.example.net|ap\(n)",
                BurrowApproval(
                    id: "ap\(n)", kind: n == 1 ? "plan" : "review", title: title, spaceName: space, spacePathSegment: nil, taskID: nil,
                    insertedAt: nil, summary: nil)
            )
        }
        let summary = WaitingSummary(
            approvals: [row(1, "Burrow iOS intents plan", "Burrow iOS"), row(2, "Banner copy review", "Internal Legacy Globex")],
            tasks: [
                BurrowTask(id: "t1", title: "Ship the widget confirm strip", status: "in_progress", projectName: "Burrow iOS"),
                BurrowTask(id: "t2", title: "Rotate the APNs key", status: "todo", projectName: "Infrastructure"),
            ])
        try snapshot(
            "snippet-whats-waiting",
            siriCard(
                dialog: summary.dialog,
                WaitingSnippetView(summary: summary) { row in
                    if row.approvalID != nil {
                        HStack(spacing: 8) {
                            Button("Approve") {}.buttonStyle(BurrowApproveButtonStyle())
                            Button("Reject") {}.buttonStyle(BurrowRejectButtonStyle())
                        }
                    }
                }), size: size)
        try snapshot(
            "snippet-nothing-waiting",
            siriCard(dialog: IntentCopy.nothingWaiting, WaitingSnippetView(summary: WaitingSummary(approvals: [], tasks: []))),
            size: CGSize(width: 402, height: 200))
        try snapshot(
            "snippet-approve-confirm",
            siriCard(
                dialog: IntentCopy.approveConfirm(isPlan: true, title: "Burrow iOS: App Intents", space: "Burrow iOS", install: nil),
                ConfirmSnippetView.approve(isPlan: true, title: "Burrow iOS: App Intents", space: "Burrow iOS", install: nil)),
            size: CGSize(width: 402, height: 320))
        try snapshot(
            "snippet-approve-confirm-multi-install",
            siriCard(
                dialog: IntentCopy.approveConfirm(isPlan: true, title: "Burrow iOS: App Intents", space: "Burrow iOS", install: "Legacy Burrow"),
                ConfirmSnippetView.approve(isPlan: true, title: "Burrow iOS: App Intents", space: "Burrow iOS", install: "Legacy Burrow")),
            size: CGSize(width: 402, height: 340))
        let question = "Is the banner copy final?"
        try snapshot(
            "snippet-ask-working",
            siriCard(dialog: question, AskAgentSnippetView(agent: "Saru", question: question, state: .working)),
            size: CGSize(width: 402, height: 240))
        try snapshot(
            "snippet-ask-timed-out",
            siriCard(dialog: IntentCopy.agentTimedOut(agent: "Saru"), AskAgentSnippetView(agent: "Saru", question: question, state: .timedOut)),
            size: CGSize(width: 402, height: 300))
        let reply = "Yes. The copy is final and approved by marketing. I'll post the PR link once CI is green."
        try snapshot(
            "snippet-ask-reply",
            siriCard(dialog: IntentCopy.agentSays(agent: "Saru", reply: reply), AskAgentSnippetView(agent: "Saru", question: question, state: .reply(reply))),
            size: CGSize(width: 402, height: 340))
    }

    // MARK: Interactive approvals widget and controls (task 01a10db6 stage 4)

    private func approvalsEntry(
        _ displays: [ApprovalsEntry.Display], extra: Int = 0, signedIn: Bool = true, minutesOld: Double = 2, installName: String? = nil
    ) -> ApprovalsEntry {
        let titles = [
            ("Burrow iOS intents plan", "Burrow iOS", "Add App Intents, entities and Spotlight"),
            ("Banner copy review", "Internal Legacy Globex", "Final wording for the launch banner"),
            ("Rotate the APNs key", "Infrastructure", "Move to the new team key before expiry"),
            ("Android share target", "Burrow Android", "Share sheet and Glance widgets"),
            ("Meeting notes export", "Meetings", "Export transcripts as Markdown"),
            ("Quota alerts", "Control", "Warn at 80 percent of the monthly budget"),
        ]
        let host = "burrow.example.net"
        let all = displays + Array(repeating: ApprovalsEntry.Display.live, count: extra)
        let rows = all.enumerated().map { index, display in
            let t = titles[index % titles.count]
            let approval = BurrowApproval(
                id: "ap\(index)", kind: index == 1 ? "review" : "plan", title: t.0, spaceName: t.1, spacePathSegment: nil,
                taskID: "7a000000-0000-4000-8000-00000000000\(index)", insertedAt: nil, summary: t.2)
            return ApprovalsEntry.Row(id: "\(host)|ap\(index)", approval: approval, display: display)
        }
        return ApprovalsEntry(
            date: now, host: host, installName: installName, signedIn: signedIn,
            fetchedAt: signedIn ? now.addingTimeInterval(-minutesOld * 60) : nil, rows: signedIn ? rows : [])
    }

    func testApprovalsWidgetStates() throws {
        let states: [(String, ApprovalsEntry)] = [
            ("live", approvalsEntry([.live, .live], extra: 3)),
            ("confirming", approvalsEntry([.confirming, .live], extra: 3)),
            ("approving", approvalsEntry([.approving, .live], extra: 3)),
            ("approved", approvalsEntry([.approved, .live], extra: 3)),
            ("failed", approvalsEntry([.failed, .live], extra: 3)),
            ("already-handled", approvalsEntry([.alreadyHandled(by: "Alex Rivera"), .live], extra: 3)),
            ("stale", approvalsEntry([.stale, .stale], extra: 0, minutesOld: 47)),
            ("zero", approvalsEntry([])),
            ("signed-out", approvalsEntry([], signedIn: false)),
            ("multi-install", approvalsEntry([.live, .live], extra: 1, installName: "Legacy Burrow")),
        ]
        let sizes: [(String, WidgetFamily, CGSize)] = [
            ("medium", .systemMedium, CGSize(width: 364, height: 170)),
            ("large", .systemLarge, CGSize(width: 364, height: 382)),
        ]
        for (sizeName, family, size) in sizes {
            for (stateName, entry) in states {
                try save(
                    "approvals-\(sizeName)-\(stateName)",
                    widgetFrame(MyQueueWidgetView(entry: entry, family: family).frame(width: size.width, height: size.height)),
                    size: CGSize(width: size.width + 24, height: size.height + 24))
            }
        }
        try save(
            "approvals-medium-live-dark",
            widgetFrame(MyQueueWidgetView(entry: states[0].1, family: .systemMedium).frame(width: 364, height: 170)),
            size: CGSize(width: 388, height: 194), dark: true)
        try save(
            "approvals-small-live",
            widgetFrame(MyQueueWidgetView(entry: states[0].1, family: .systemSmall).frame(width: 170, height: 170)),
            size: CGSize(width: 194, height: 194))
    }

    // MARK: All installs (task 01a21e75 stage 3)

    private let fixtureInstalls = [
        Install(host: "app.example.test", name: "Alpha"), Install(host: "lab.example.test", name: "Lab"),
        Install(host: "home.example.test", name: nil),
    ]

    func testApprovalsWidgetAcrossInstalls() throws {
        let two = Array(fixtureInstalls.prefix(2))
        func approval(_ index: Int, _ host: String) -> BurrowApproval {
            BurrowApproval(
                id: "\(host.prefix(3))\(index)", kind: "plan", title: ["Release notes plan", "Calendar landscape fix", "Widget feed"][index % 3],
                spaceName: ["Release", "Calendar", "Mobile"][index % 3], spacePathSegment: nil, taskID: nil, insertedAt: nil, summary: nil)
        }
        func source(_ install: Install, _ n: Int, signedIn: Bool = true, unreachable: Bool = false, minutesOld: Double = 2) -> ApprovalsSource {
            ApprovalsSource(
                host: install.host, label: InstallLabel.name(for: install.host, installs: fixtureInstalls), signedIn: signedIn,
                unreachable: unreachable,
                cached: signedIn
                    ? CachedApprovals(approvals: (0..<n).map { approval($0, install.host) }, fetchedAt: now.addingTimeInterval(-minutesOld * 60))
                    : nil)
        }
        func entry(_ sources: [ApprovalsSource], installName: String? = nil) -> ApprovalsEntry {
            ApprovalsTimeline.merged(at: now, sources: sources, installName: installName, arm: nil, marks: [:])
        }
        let states: [(String, ApprovalsEntry)] = [
            ("empty", entry([source(two[0], 0)])),
            ("some", entry([source(two[0], 2)])),
            ("many", entry([source(two[0], 6)])),
            ("signed-out", entry([source(two[0], 0, signedIn: false)])),
            ("several", entry([source(two[0], 2), source(two[1], 3)])),
            ("one-failing", entry([source(two[0], 2), source(two[1], 1, unreachable: true, minutesOld: 120)])),
            ("one-signed-out", entry([source(two[0], 2), source(two[1], 0, signedIn: false)])),
            ("pinned", entry([source(two[1], 2)], installName: "Lab only")),
        ]
        for (state, e) in states {
            for dark in [false, true] {
                let suffix = dark ? "-dark" : ""
                try save(
                    "all-approvals-medium-\(state)\(suffix)",
                    widgetFrame(MyQueueWidgetView(entry: e, family: .systemMedium).frame(width: 364, height: 170)),
                    size: CGSize(width: 388, height: 194), dark: dark)
                try save(
                    "all-approvals-small-\(state)\(suffix)",
                    widgetFrame(MyQueueWidgetView(entry: e, family: .systemSmall).frame(width: 170, height: 170)),
                    size: CGSize(width: 194, height: 194), dark: dark)
            }
            try save(
                "all-approvals-large-\(state)",
                widgetFrame(MyQueueWidgetView(entry: e, family: .systemLarge).frame(width: 364, height: 382)),
                size: CGSize(width: 388, height: 406))
        }
    }

    /// My queue (device rev 5): approvals first, then open tasks, at every
    /// size, with one install and several, and at the largest text.
    func testMyQueue() throws {
        let two = Array(fixtureInstalls.prefix(2))
        let titles = ["Review the release notes", "Calendar landscape tab bar on iPad", "Rotate the APNs key", "Quota alerts", "Push relay", "Email privacy"]
        func tasks(_ n: Int, _ prefix: String) -> [BurrowTask] {
            (0..<n).map {
                BurrowTask(id: "0d000000-0000-4000-8000-0000000\(prefix)00\($0)", title: titles[$0 % titles.count], status: "in_progress", projectName: nil)
            }
        }
        func queue(_ approvals: ApprovalsEntry, _ perInstall: [(Install, Int)], counts: (Int, Int)?) -> ApprovalsEntry {
            var e = approvals
            e.tasks = ApprovalsEntry.queueTasks(
                perInstall.enumerated().map { i, item in
                    (host: item.0.host, label: InstallLabel.name(for: item.0.host, installs: fixtureInstalls), tasks: tasks(item.1, "\(i)"))
                })
            e.queueCounts = counts.map { c in
                CountsEntry(
                    date: now, host: two[0].host, signedIn: true, counts: BurrowCounts(approvals: c.0, tasks: c.1, fetchedAt: now.addingTimeInterval(-120)))
            }
            return e
        }
        let states: [(String, ApprovalsEntry)] = [
            ("approvals-and-tasks", queue(approvalsEntry([.live, .live]), [(two[0], 4)], counts: (2, 4))),
            ("one-approval", queue(approvalsEntry([.live]), [(two[0], 6)], counts: (1, 6))),
            ("tasks-only", queue(approvalsEntry([]), [(two[0], 6)], counts: (0, 6))),
            ("empty", queue(approvalsEntry([]), [(two[0], 0)], counts: (0, 0))),
            ("signed-out", queue(approvalsEntry([], signedIn: false), [], counts: nil)),
            ("several", queue(approvalsEntry([.live]), [(two[0], 3), (two[1], 2)], counts: (3, 12))),
            ("many", queue(approvalsEntry([.live, .live], extra: 3), [(two[0], 6)], counts: (48, 112))),
        ]
        let sizes: [(String, WidgetFamily, CGSize)] = [
            ("small", .systemSmall, CGSize(width: 170, height: 170)),
            ("medium", .systemMedium, CGSize(width: 364, height: 170)),
            ("large", .systemLarge, CGSize(width: 364, height: 382)),
        ]
        for (sizeName, family, size) in sizes {
            for (state, e) in states {
                for dark in [false, true] {
                    try save(
                        "queue-\(sizeName)-\(state)\(dark ? "-dark" : "")",
                        widgetFrame(MyQueueWidgetView(entry: e, family: family).frame(width: size.width, height: size.height)),
                        size: CGSize(width: size.width + 24, height: size.height + 24), dark: dark)
                }
            }
            try save(
                "queue-\(sizeName)-several-ax5",
                widgetFrame(
                    MyQueueWidgetView(entry: states[5].1, family: family).environment(\.dynamicTypeSize, .accessibility5)
                        .frame(width: size.width, height: size.height)),
                size: CGSize(width: size.width + 24, height: size.height + 24))
        }
    }

    func testControlsAcrossInstalls() throws {
        for (name, copy) in [
            ("waiting-two-installs", ControlCopy.waiting(signedIn: true, approvals: 7, install: InstallLabel.count(2))),
            ("meeting-several", ControlCopy.startMeeting(lastSpace: "Release", install: "Alpha")),
        ] {
            try save(
                "all-control-\(name)", controlTile(copy).padding(12).background(Color(white: 0.3)), size: CGSize(width: 244, height: 100), dark: true)
        }
    }

    // MARK: Feed widgets (task 01a21e75 stage 4)

    private func feed(
        waiting: Int, blocked: Int, recent: Int, shipped: Int, prefix: String = "a", unreadEvery: Int = 2, agents: Int? = 0
    ) -> WidgetFeed {
        let askers = ["Build agent", "Voice agent", "Test Person", "Release agent", "Calendar agent"]
        let summaries = [
            "Needs a yes on the release note", "Can you check the test inbox?",
            "The migration plan is ready for your review before tonight's deploy window opens", "Approve the copy", "One question",
        ]
        let titles = ["Android Voice parity", "Calendar landscape tab bar", "Widget feed", "Push relay"]
        let reasons = ["Waiting on a device test", "Needs a decision", nil, "Blocked by an upstream fix"]
        let names: [(String, String, String?)] = [
            ("Agents", "channel", nil), ("Test Person", "dm", "user"), ("Build agent", "dm", "agent"), ("Calendar mobile", "channel", nil),
            ("Release", "group", nil),
        ]
        let formatter = ISO8601DateFormatter()
        return WidgetFeed(
            asOf: nil,
            waiting: .init(
                count: waiting,
                rows: (0..<min(waiting, 5)).map { i in
                    .init(
                        itemID: "\(prefix)w\(i)", spacePathSegment: "seg\(prefix)\(i)", asker: askers[i % askers.count],
                        summary: summaries[i % summaries.count],
                        at: formatter.string(from: now.addingTimeInterval(TimeInterval(-60 * (4 + 18 * i)))), kind: "mention")
                }, counted: ["mention", "plan", "review", "sign_off"]),
            blocked: .init(
                count: blocked,
                rows: (0..<min(blocked, 3)).map { i in
                    .init(
                        id: "0b000000-0000-4000-8000-0000000000\(prefix == "a" ? "1" : "2")\(i)", title: titles[i % titles.count],
                        reason: reasons[i % reasons.count])
                }),
            recent: .init(
                rows: (0..<min(recent, 4)).map { i in
                    let n = names[i % names.count]
                    return .init(
                        spaceID: "\(prefix)s\(i)", pathSegment: "\(prefix)p\(i)", kind: n.1, name: n.0, counterpart: n.2.map { .init(type: $0, id: "c\(i)") },
                        unread: i % unreadEvery == 0)
                }),
            shipped: .init(count: shipped, newestTitle: shipped > 0 ? "Calendar mobile landscape fix for the tab bar" : nil),
            agents: agents.map { count in .init(rows: (0..<count).map { agentRow($0, prefix: prefix) }) })
    }

    /// An Agents now row: agent names and task titles from the fixtures,
    /// newest activity first.
    private func agentRow(_ i: Int, prefix: String) -> WidgetFeed.AgentRow {
        let agents = ["Brosnan", "Octavius", "Dalton", "Moore", "Higgins", "Release agent with a long name"]
        let titles = [
            ("iOS widgets: Waiting on…", "iOS widgets: Waiting on you, Voice mic, Blocked, Recent"),
            ("Calendar landscape tab…", "Calendar landscape tab bar on iPad"),
            ("Deploy gate refuses…", "Deploy gate refuses wrong-repo payloads"),
            ("Email privacy", "Email privacy"),
            ("Android briefing widget", "Android briefing widget"),
            ("Push relay retries", "Push relay retries"),
        ]
        let stages: [(Int, Int, String)?] = [(4, 5, "running"), (2, 3, "running"), nil, (1, 4, "running"), (3, 3, "running"), (5, 6, "running")]
        let status = ["in_progress", "in_progress", "in_review", "in_progress", "deploying", "in_progress"]
        let t = titles[i % titles.count]
        let stage = stages[i % stages.count]
        return .init(
            agentID: "\(prefix)g\(i)", agent: agents[i % agents.count], taskID: "0c000000-0000-4000-8000-00000000\(prefix == "a" ? "01" : "02")\(i)\(i)",
            label: t.0, title: t.1, taskStatus: status[i % status.count], stage: stage.map { .init(position: $0.0, total: $0.1) },
            stageStatus: stage?.2 ?? "review", brief: nil,
            activeAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(TimeInterval(-60 * (2 + 7 * i + (prefix == "a" ? 0 : 3))))))
    }

    private func feedStates() -> [(String, FeedEntry)] {
        let one = [fixtureInstalls[0]]
        let two = Array(fixtureInstalls.prefix(2))
        func fresh(_ f: WidgetFeed, minutesOld: Double = 1) -> InstallResult<CachedWidgetFeed> {
            .ok(CachedWidgetFeed(feed: f, fetchedAt: now.addingTimeInterval(-minutesOld * 60)))
        }
        func stale(_ f: WidgetFeed?, minutesOld: Double = 120) -> InstallResult<CachedWidgetFeed> {
            .unreachable(lastKnown: f.map { CachedWidgetFeed(feed: $0, fetchedAt: now.addingTimeInterval(-minutesOld * 60)) }, fetchedAt: nil)
        }
        func merged(_ saved: [Install], _ results: [InstallResult<CachedWidgetFeed>], scope: WidgetScope = .all) -> FeedEntry {
            FeedEntry.merged(date: now, results: zip(scope.installs(from: saved), results).map { (install: $0.0, result: $0.1) }, saved: saved, scope: scope)
        }
        let some = feed(waiting: 2, blocked: 2, recent: 3, shipped: 1)
        let many = feed(waiting: 23, blocked: 9, recent: 4, shipped: 12)
        let lab = feed(waiting: 2, blocked: 1, recent: 4, shipped: 3, prefix: "b", unreadEvery: 3)
        return [
            ("empty", merged(one, [fresh(feed(waiting: 0, blocked: 0, recent: 0, shipped: 0))])),
            ("some", merged(one, [fresh(some)])),
            ("many", merged(one, [fresh(many)])),
            ("signed-out", merged(one, [.signedOut])),
            ("not-loaded", merged(one, [stale(nil)])),
            ("couldnt-refresh", merged(one, [stale(some)])),
            ("several", merged(two, [fresh(some), fresh(lab)])),
            ("one-failing", merged(two, [fresh(some), stale(lab)])),
            ("one-failing-no-data", merged(two, [fresh(some), stale(nil)])),
            ("one-signed-out", merged(two, [fresh(some), .signedOut])),
            ("two-failing", merged(fixtureInstalls, [fresh(some), stale(lab), .signedOut])),
            ("all-failing", merged(two, [stale(some), stale(lab)])),
            ("pinned", merged(two, [fresh(lab)], scope: .pinned("lab.example.test"))),
        ]
    }

    func testFeedWidgets() throws {
        // iPhone 17 (6.3-inch) widget sizes, so the canvas height budget
        // (about 126pt inside 16pt margins) is what the render tests.
        let small = CGSize(width: 158, height: 158)
        let medium = CGSize(width: 338, height: 158)
        func framed<V: View>(_ name: String, _ view: V, _ size: CGSize, dark: Bool = false, type: DynamicTypeSize = .large) throws {
            try save(
                name, widgetFrame(view.environment(\.dynamicTypeSize, type).frame(width: size.width, height: size.height)),
                size: CGSize(width: size.width + 24, height: size.height + 24), dark: dark)
        }
        for (state, e) in feedStates() {
            for dark in [false, true] {
                let suffix = dark ? "-dark" : ""
                try framed("feed-waiting-medium-\(state)\(suffix)", WaitingWidgetView(entry: e, family: .systemMedium), medium, dark: dark)
                try framed("feed-blocked-small-\(state)\(suffix)", BlockedWidgetView(entry: e, family: .systemSmall), small, dark: dark)
                try framed("feed-blocked-medium-\(state)\(suffix)", BlockedWidgetView(entry: e, family: .systemMedium), medium, dark: dark)
                try framed("feed-recent-medium-\(state)\(suffix)", RecentWidgetView(entry: e), medium, dark: dark)
                try framed("feed-shipped-small-\(state)\(suffix)", ShippedWidgetView(entry: e), small, dark: dark)
            }
        }
        // Two rows that do not fit: the largest accessibility text size, and a
        // shorter widget (a smaller phone).
        let several = feedStates().first { $0.0 == "several" }!.1
        for (name, type) in [("ax5", DynamicTypeSize.accessibility5), ("xxl", DynamicTypeSize.xxxLarge)] {
            try framed("feed-waiting-medium-several-\(name)", WaitingWidgetView(entry: several, family: .systemMedium), medium, type: type)
            try framed("feed-blocked-medium-several-\(name)", BlockedWidgetView(entry: several, family: .systemMedium), medium, type: type)
            try framed("feed-recent-medium-several-\(name)", RecentWidgetView(entry: several), medium, type: type)
            try framed("feed-blocked-small-several-\(name)", BlockedWidgetView(entry: several, family: .systemSmall), small, type: type)
            try framed("feed-shipped-small-several-\(name)", ShippedWidgetView(entry: several), small, type: type)
        }
        let short = CGSize(width: 322, height: 148)
        try framed("feed-waiting-medium-many-short", WaitingWidgetView(entry: feedStates()[2].1, family: .systemMedium), short)
        try framed("feed-recent-medium-several-short", RecentWidgetView(entry: several), short)
    }

    // MARK: Waiting on you inventory (task 01a23870 stage 3, canvas 01a23874 rev 3)

    private let invSaved = [
        Install(host: "app.one.example.test", name: "Burrow"), Install(host: "app.two.example.test", name: "Burrow"),
        Install(host: "lab.example.test", name: "Lab"),
    ]

    private func invRow(_ kind: String, _ text: String, task: Int, minutesAgo: Double) -> WidgetFeed.WaitingRow {
        let at = ISO8601DateFormatter().string(from: now.addingTimeInterval(-minutesAgo * 60))
        if kind == "mention" {
            return .init(itemID: "m\(task)", spacePathSegment: "agents", asker: "Build agent", summary: text, at: at, kind: "mention")
        }
        return .init(
            itemID: "\(kind)\(task)", spacePathSegment: "", asker: WidgetFeed.WaitingKind(rawValue: kind)?.words, summary: text, at: at, kind: kind,
            taskID: String(format: "0a000000-0000-4000-8000-%012d", task), title: text)
    }

    private func invFeed(_ count: Int, _ rows: [WidgetFeed.WaitingRow] = [], counted: Bool = true) -> WidgetFeed {
        WidgetFeed(
            asOf: nil, waiting: .init(count: count, rows: rows, counted: counted ? ["mention", "plan", "review", "sign_off"] : nil),
            blocked: .init(count: 0, rows: []), recent: .init(rows: []), shipped: .init(count: 0, newestTitle: nil))
    }

    private func invEntry(_ results: [InstallResult<CachedWidgetFeed>]) -> FeedEntry {
        FeedEntry.merged(date: now, results: zip(invSaved, results).map { (install: $0.0, result: $0.1) }, saved: invSaved, scope: .all)
    }

    /// The canvas inventory, one entry per row (the accessories and the
    /// locked frame reuse row 1's data).
    private func waitingInventory() -> [(String, FeedEntry)] {
        func ok(_ f: WidgetFeed) -> InstallResult<CachedWidgetFeed> { .ok(CachedWidgetFeed(feed: f, fetchedAt: now.addingTimeInterval(-60))) }
        func failed(_ f: WidgetFeed?) -> InstallResult<CachedWidgetFeed> {
            .unreachable(lastKnown: f.map { CachedWidgetFeed(feed: $0, fetchedAt: now.addingTimeInterval(-7200)) }, fetchedAt: nil)
        }
        let fourPlans = invFeed(
            4,
            [
                invRow("plan", "Mac app: Start hides the window when the setup sheet is open", task: 1, minutesAgo: 180),
                invRow("plan", "iOS widget counts approvals", task: 2, minutesAgo: 60),
            ])
        return [
            ("01-four-plans", invEntry([ok(fourPlans), ok(invFeed(0)), ok(invFeed(0))])),
            (
                "02-approvals-and-mentions",
                invEntry([
                    ok(
                        invFeed(
                            2,
                            [
                                invRow("mention", "Can you check the test inbox?", task: 9, minutesAgo: 10),
                                invRow("plan", "Ship the fix", task: 3, minutesAgo: 300),
                            ])),
                    ok(invFeed(0)), ok(invFeed(1, [invRow("sign_off", "UI stage for the calendar", task: 4, minutesAgo: 120)])),
                ])
            ),
            ("03-nothing-waiting", invEntry([ok(invFeed(0)), ok(invFeed(0)), ok(invFeed(0))])),
            ("04-one-unreachable", invEntry([ok(invFeed(0)), ok(invFeed(0)), failed(invFeed(0))])),
            ("05-partial-count", invEntry([ok(fourPlans), ok(invFeed(0, counted: false)), failed(nil)])),
            ("06-couldnt-refresh-empty", invEntry([failed(invFeed(0)), failed(invFeed(0)), failed(invFeed(0))])),
            ("07-larger-text", invEntry([ok(fourPlans), ok(invFeed(0)), ok(invFeed(0))])),
            ("08-locked", invEntry([ok(fourPlans), ok(invFeed(0)), ok(invFeed(0))])),
            ("09-circular", invEntry([ok(fourPlans), ok(invFeed(0)), ok(invFeed(0))])),
            ("10-rectangular", invEntry([ok(fourPlans), ok(invFeed(0)), ok(invFeed(0))])),
        ]
    }

    /// Every canvas inventory row drawn, light and dark, at the default size
    /// and an accessibility size. The fit probes (kind words and the time
    /// never truncate, rows stay inside) fail the test on a miss.
    func testWaitingOnYouInventory() throws {
        let medium = CGSize(width: 338, height: 158)
        func framed<V: View>(_ name: String, _ view: V, dark: Bool, type: DynamicTypeSize) throws {
            try save(
                name, widgetFrame(view.environment(\.dynamicTypeSize, type).frame(width: medium.width, height: medium.height)),
                size: CGSize(width: medium.width + 24, height: medium.height + 24), dark: dark)
        }
        func lockScreen<V: View>(_ name: String, _ view: V, size: CGSize, dark: Bool, type: DynamicTypeSize) throws {
            try save(
                name,
                view.environment(\.dynamicTypeSize, type).foregroundStyle(.white).frame(width: size.width, height: size.height)
                    .padding(12).background(Color(white: 0.2)),
                size: CGSize(width: size.width + 24, height: size.height + 24), dark: dark)
        }
        for (name, entry) in waitingInventory() {
            for dark in [false, true] {
                for (typeName, type) in [("", DynamicTypeSize.large), ("-ax2", DynamicTypeSize.accessibility2)] {
                    let file = "waiting-inv-\(name)\(typeName)\(dark ? "-dark" : "")"
                    switch name {
                    case "07-larger-text":
                        try framed(
                            file, WaitingWidgetView(entry: entry, family: .systemMedium), dark: dark, type: typeName.isEmpty ? .xxxLarge : .accessibility1)
                    case "08-locked":
                        try framed(file, WaitingWidgetView(entry: entry, family: .systemMedium).redacted(reason: .privacy), dark: dark, type: type)
                    case "09-circular":
                        try lockScreen(
                            file,
                            WaitingCircular(model: WaitingWidgetModel(entry: entry)).frame(width: 72, height: 72).background(
                                Circle().fill(.white.opacity(0.18))),
                            size: CGSize(width: 72, height: 72), dark: dark, type: type)
                    case "10-rectangular":
                        try rectangular(file, WaitingRectangular(model: WaitingWidgetModel(entry: entry)), dark: dark, type: type)
                        try rectangular(
                            file + "-locked", WaitingRectangular(model: WaitingWidgetModel(entry: entry)).redacted(reason: .privacy), dark: dark,
                            type: type)
                    default:
                        try framed(file, WaitingWidgetView(entry: entry, family: .systemMedium), dark: dark, type: type)
                    }
                }
            }
        }
    }

    // MARK: Waiting on you, behavioural gate fixes (task 01a23870 stage 4)

    /// The rectangular Lock Screen accessory as measured on the iPhone 17
    /// simulator (iOS 27.2): widget 162x72, content 148x60. Stage 3 drew it
    /// at 172x76, where every layout fit, so mutant R1 survived.
    private let accessoryWidget = CGSize(width: 162, height: 72)
    private let accessoryContent = CGSize(width: 148, height: 60)
    @discardableResult
    private func rectangular<V: View>(_ name: String, _ view: V, dark: Bool, type: DynamicTypeSize) throws -> UIImage {
        try save(
            name,
            view.environment(\.dynamicTypeSize, type).foregroundStyle(.white)
                .frame(width: accessoryContent.width, height: accessoryContent.height).fitProbeRoot()
                .frame(width: accessoryWidget.width, height: accessoryWidget.height).background(Color(white: 0.2)),
            size: accessoryWidget, dark: dark)
    }

    /// The kind words of the rectangular accessory's row render whole at the
    /// real 162x72 size, at the default size and an accessibility size, with
    /// a long title and a host label to drop. Kills mutant R1 (kind words
    /// without fixedSize, the time kept).
    func testRectangularAccessoryKindWordsWholeAt162x72() throws {
        func ok(_ f: WidgetFeed) -> InstallResult<CachedWidgetFeed> { .ok(CachedWidgetFeed(feed: f, fetchedAt: now.addingTimeInterval(-60))) }
        let longTitle = "Mac app: Start hides the window when the setup sheet is open and the meeting starts"
        for (kind, words) in [("plan", "Plan to approve"), ("review", "Review requested"), ("sign_off", "Sign-off needed")] {
            let entry = invEntry([
                ok(invFeed(4, [invRow(kind, longTitle, task: 1, minutesAgo: 300), invRow(kind, "Second", task: 2, minutesAgo: 60)])),
                ok(invFeed(0)), ok(invFeed(0)),
            ])
            let model = WaitingWidgetModel(entry: entry)
            XCTAssertEqual(model.rows.first?.line1, words)
            for (typeName, type) in [("", DynamicTypeSize.large), ("-ax2", DynamicTypeSize.accessibility2)] {
                for dark in [false, true] {
                    let name = "waiting-rect-162x72-\(kind)\(typeName)\(dark ? "-dark" : "")"
                    try rectangular(name, WaitingRectangular(model: model), dark: dark, type: type)
                    let line = try XCTUnwrap(FitProbe.line("waiting.rect.kind"), "\(name): the kind words were not drawn")
                    XCTAssertLessThanOrEqual(
                        line.ideal.width, line.placed.width + 0.5,
                        "\(name): '\(words)' truncated (needs \(line.ideal.width), has \(line.placed.width))")
                    let frame = try XCTUnwrap(FitProbe.frame("waiting.rect.kind"), name)
                    XCTAssertTrue(
                        CGRect(origin: .zero, size: accessoryContent).insetBy(dx: -0.5, dy: -0.5).contains(frame),
                        "\(name): the kind words left the 148x60 content (\(frame))")
                }
            }
        }
    }

    /// Medium widget at accessibility text sizes: when only one row fits,
    /// the per-install breakdown is dropped whole and that row's kind words
    /// are whole (canvas 01a23874, Larger text). The default size is the
    /// positive control: two rows and the breakdown drawn.
    func testMediumAtAccessibilitySizeDropsBreakdownForOneRow() throws {
        func ok(_ f: WidgetFeed) -> InstallResult<CachedWidgetFeed> { .ok(CachedWidgetFeed(feed: f, fetchedAt: now.addingTimeInterval(-60))) }
        let fourPlans = invFeed(
            4,
            [
                invRow("plan", "Mac app: Start hides the window when the setup sheet is open", task: 1, minutesAgo: 180),
                invRow("plan", "iOS widget counts approvals", task: 2, minutesAgo: 60),
            ])
        let entry = invEntry([ok(fourPlans), ok(invFeed(0)), ok(invFeed(0))])
        let rowIDs = WaitingWidgetModel(entry: entry).rows.map(\.id)
        XCTAssertEqual(rowIDs.count, 2)
        XCTAssertNotNil(WaitingWidgetModel(entry: entry).summary.breakdown)
        // The fixture size the inventory uses, and the medium widget measured
        // on the iPhone 17 simulator (350x164).
        for size in [CGSize(width: 338, height: 158), CGSize(width: 350, height: 164)] {
            func render(_ type: DynamicTypeSize, _ name: String, dark: Bool = false) throws {
                try save(
                    name,
                    widgetFrame(
                        WaitingWidgetView(entry: entry, family: .systemMedium).environment(\.dynamicTypeSize, type).frame(
                            width: size.width, height: size.height)),
                    size: CGSize(width: size.width + 24, height: size.height + 24), dark: dark)
            }
            let tag = "\(Int(size.width))x\(Int(size.height))"
            try render(.large, "waiting-medium-\(tag)-default")
            XCTAssertNotNil(FitProbe.frame("feed.header.breakdown"), "\(tag) default: the breakdown should be drawn")
            XCTAssertNotNil(FitProbe.frame("waiting.row.\(rowIDs[1]).kind"), "\(tag) default: two rows should be drawn")
            for (typeName, type) in [("ax1", DynamicTypeSize.accessibility1), ("ax2", DynamicTypeSize.accessibility2), ("ax3", DynamicTypeSize.accessibility3)]
            {
                for dark in [false, true] {
                    let name = "waiting-medium-\(tag)-\(typeName)\(dark ? "-dark" : "")"
                    try render(type, name, dark: dark)
                    let drawn = rowIDs.filter { FitProbe.frame("waiting.row.\($0).kind") != nil }
                    XCTAssertLessThanOrEqual(drawn.count, 1, "\(name): more than one row at an accessibility size")
                    if type == .accessibility1 { XCTAssertEqual(drawn.count, 1, "\(name): one row should fit") }
                    XCTAssertNil(FitProbe.frame("feed.header.breakdown"), "\(name): the breakdown must be dropped whole when only one row fits")
                    if !drawn.isEmpty {
                        let line = try XCTUnwrap(FitProbe.line("waiting.row.kind"), name)
                        XCTAssertLessThanOrEqual(line.ideal.width, line.placed.width + 0.5, "\(name): 'Plan to approve' truncated")
                    }
                }
            }
        }
    }

    /// Forced redaction (`.redacted(reason: .privacy)`, what WidgetKit applies
    /// when locked): kind words stay pixel-identical, while the task title,
    /// the row's host label and the breakdown change. ImageRenderer, not the
    /// real Lock Screen: the simulator has no passcode, so WidgetKit's own
    /// locked redaction cannot be observed there.
    func testForcedRedactionKeepsKindWordsAndHidesTitlesAndHostLabels() throws {
        func ok(_ f: WidgetFeed) -> InstallResult<CachedWidgetFeed> { .ok(CachedWidgetFeed(feed: f, fetchedAt: now.addingTimeInterval(-60))) }
        let fourPlans = invFeed(
            4,
            [
                invRow("plan", "Mac app: Start hides the window when the setup sheet is open", task: 1, minutesAgo: 180),
                invRow("plan", "iOS widget counts approvals", task: 2, minutesAgo: 60),
            ])
        let entry = invEntry([ok(fourPlans), ok(invFeed(0)), ok(invFeed(0))])
        let model = WaitingWidgetModel(entry: entry)
        let row = try XCTUnwrap(model.rows.first)
        XCTAssertTrue(row.installLabelIsHost)
        let medium = CGSize(width: 338, height: 158)
        for dark in [false, true] {
            let suffix = dark ? "-dark" : ""
            func render(_ redacted: Bool) throws -> UIImage {
                let view = WaitingWidgetView(entry: entry, family: .systemMedium)
                return try save(
                    "waiting-redaction-medium\(redacted ? "-redacted" : "")\(suffix)",
                    widgetFrame(view.redacted(reason: redacted ? .privacy : []).frame(width: medium.width, height: medium.height)),
                    size: CGSize(width: medium.width + 24, height: medium.height + 24), dark: dark)
            }
            let plain = try render(false)
            let regions = [
                ("kind words", "waiting.row.\(row.id).kind"), ("title", "waiting.row.\(row.id).title"), ("host label", "waiting.row.\(row.id).install"),
                ("breakdown", "feed.header.breakdown"),
            ]
            let frames = try regions.map { (label, id) in (label, try XCTUnwrap(FitProbe.frame(id), "medium\(suffix): \(label) not drawn")) }
            let locked = try render(true)
            for (label, frame) in frames {
                let changed = changedFraction(plain, locked, frame)
                if label == "kind words" {
                    // Alignment check: the region really holds the words.
                    XCTAssertGreaterThan(inkFraction(plain, frame), 0.05, "medium\(suffix): no ink where the kind words should be")
                    XCTAssertLessThan(changed, 0.01, "medium\(suffix): the kind words changed under redaction (\(changed))")
                } else {
                    XCTAssertGreaterThan(changed, 0.05, "medium\(suffix): the \(label) is not redacted (\(changed) of its pixels changed)")
                }
            }

            let rectPlain = try rectangular("waiting-redaction-rect\(suffix)", WaitingRectangular(model: model), dark: dark, type: .large)
            let kind = try XCTUnwrap(FitProbe.frame("waiting.rect.kind"), "rect\(suffix): kind words not drawn")
            let title = try XCTUnwrap(FitProbe.frame("waiting.rect.title"), "rect\(suffix): title not drawn")
            let rectLocked = try rectangular(
                "waiting-redaction-rect-redacted\(suffix)", WaitingRectangular(model: model).redacted(reason: .privacy), dark: dark, type: .large)
            XCTAssertGreaterThan(inkFraction(rectPlain, kind), 0.05, "rect\(suffix): no ink where the kind words should be")
            XCTAssertLessThan(changedFraction(rectPlain, rectLocked, kind), 0.01, "rect\(suffix): kind words changed")
            XCTAssertGreaterThan(changedFraction(rectPlain, rectLocked, title), 0.05, "rect\(suffix): title not redacted")
        }
    }

    /// The share of pixels inside `rect` that differ from its top-left
    /// pixel (the ground): how much of the region is drawn on.
    private func inkFraction(_ image: UIImage, _ rect: CGRect) -> Double {
        let p = rgba(image, rect)
        guard p.count >= 4 else { return .nan }
        var ink = 0
        for i in stride(from: 0, to: p.count, by: 4) where (0..<4).contains(where: { abs(Int(p[i + $0]) - Int(p[$0])) > 8 }) {
            ink += 1
        }
        return Double(ink) / Double(p.count / 4)
    }

    /// The RGBA bytes of `rect` (points) in a render.
    /// Probe frames come back in the rendered image's own space under
    /// ImageRenderer (measured: the medium row's kind words at x 28 = the
    /// 12pt surround + 16pt padding), not relative to `fitProbeRoot`.
    private func rgba(_ image: UIImage, _ rect: CGRect) -> [UInt8] {
        let scale = image.scale
        let pixelRect = CGRect(
            x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale
        ).integral
        guard let crop = image.cgImage?.cropping(to: pixelRect) else { return [] }
        var bytes = [UInt8](repeating: 0, count: crop.width * crop.height * 4)
        let context = CGContext(
            data: &bytes, width: crop.width, height: crop.height, bitsPerComponent: 8, bytesPerRow: crop.width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
        return bytes
    }

    /// The share of pixels inside `rect` that differ between two renders of
    /// the same size.
    private func changedFraction(_ a: UIImage, _ b: UIImage, _ rect: CGRect) -> Double {
        let pa = rgba(a, rect)
        let pb = rgba(b, rect)
        guard !pa.isEmpty, pa.count == pb.count else { return .nan }
        var changed = 0
        for i in stride(from: 0, to: pa.count, by: 4) where (0..<4).contains(where: { abs(Int(pa[i + $0]) - Int(pb[i + $0])) > 8 }) {
            changed += 1
        }
        return Double(changed) / Double(pa.count / 4)
    }

    /// Agents now (device rev 5): medium and large, every state, the
    /// on-device summary in place of the cut title, and the largest text.
    func testAgentsNowWidget() throws {
        let medium = CGSize(width: 338, height: 158)
        let large = CGSize(width: 338, height: 354)
        func framed<V: View>(_ name: String, _ view: V, _ size: CGSize, dark: Bool = false, type: DynamicTypeSize = .large) throws {
            try save(
                name, widgetFrame(view.environment(\.dynamicTypeSize, type).frame(width: size.width, height: size.height)),
                size: CGSize(width: size.width + 24, height: size.height + 24), dark: dark)
        }
        let one = [fixtureInstalls[0]]
        let two = Array(fixtureInstalls.prefix(2))
        func entry(_ saved: [Install], _ results: [InstallResult<CachedWidgetFeed>], labels: [String: String] = [:]) -> FeedEntry {
            var e = FeedEntry.merged(date: now, results: zip(saved, results).map { (install: $0.0, result: $0.1) }, saved: saved, scope: .all)
            e.agentLabels = labels
            return e
        }
        func ok(_ f: WidgetFeed) -> InstallResult<CachedWidgetFeed> { .ok(CachedWidgetFeed(feed: f, fetchedAt: now.addingTimeInterval(-60))) }
        let some = feed(waiting: 0, blocked: 0, recent: 0, shipped: 0, agents: 3)
        let many = feed(waiting: 0, blocked: 0, recent: 0, shipped: 0, agents: 6)
        let lab = feed(waiting: 0, blocked: 0, recent: 0, shipped: 0, prefix: "b", agents: 2)
        let summaries = Dictionary(
            uniqueKeysWithValues: zip(many.agents!.rows.map(\.taskID), ["widgets", "calendar tab bar", "deploy gate payloads", "email privacy"]))
        let states: [(String, FeedEntry)] = [
            ("signed-out", entry(one, [.signedOut])),
            ("not-loaded", entry(one, [.unreachable(lastKnown: nil, fetchedAt: nil)])),
            ("unsupported", entry(one, [ok(feed(waiting: 0, blocked: 0, recent: 0, shipped: 0, agents: nil))])),
            ("empty", entry(one, [ok(feed(waiting: 0, blocked: 0, recent: 0, shipped: 0))])),
            ("some", entry(one, [ok(some)])),
            ("many", entry(one, [ok(many)])),
            ("summaries", entry(one, [ok(many)], labels: summaries)),
            ("several", entry(two, [ok(some), ok(lab)])),
        ]
        for (state, e) in states {
            for dark in [false, true] {
                let suffix = dark ? "-dark" : ""
                try framed("agents-now-medium-\(state)\(suffix)", AgentsNowWidgetView(entry: e, family: .systemMedium), medium, dark: dark)
                try framed("agents-now-large-\(state)\(suffix)", AgentsNowWidgetView(entry: e, family: .systemLarge), large, dark: dark)
            }
        }
        for (name, e) in [("summaries", states[6].1), ("several", states[7].1)] {
            try framed("agents-now-medium-\(name)-ax5", AgentsNowWidgetView(entry: e, family: .systemMedium), medium, type: .accessibility5)
            try framed("agents-now-large-\(name)-ax5", AgentsNowWidgetView(entry: e, family: .systemLarge), large, type: .accessibility5)
        }
    }

    /// Stand-in for the system's control tile: iOS draws the tile and its
    /// tint; Burrow supplies the symbol, label and value line.
    private func controlTile(_ copy: ControlCopy) -> some View {
        HStack(spacing: 12) {
            Image(systemName: copy.symbol)
                .font(.system(size: 20, weight: .semibold))
                .frame(width: 44, height: 44)
                .background(Circle().fill(Color.white.opacity(0.25)))
            VStack(alignment: .leading, spacing: 2) {
                Text(copy.label).font(.system(size: 15, weight: .semibold))
                if !copy.value.isEmpty { Text(copy.value).font(.system(size: 13)).opacity(0.8) }
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(.white)
        .padding(12)
        .frame(width: 220, height: 76)
        .background(RoundedRectangle(cornerRadius: 24, style: .continuous).fill(Color.black.opacity(0.55)))
    }

    func testControls() throws {
        let copies: [(String, ControlCopy)] = [
            ("waiting-live", .waiting(signedIn: true, approvals: 3, install: nil)),
            ("waiting-zero", .waiting(signedIn: true, approvals: 0, install: nil)),
            ("waiting-signed-out", .waiting(signedIn: false, approvals: nil, install: nil)),
            ("waiting-multi-install", .waiting(signedIn: true, approvals: 2, install: "Legacy Burrow")),
            ("start-meeting", .startMeeting(lastSpace: "Burrow iOS", install: nil)),
            ("start-meeting-first", .startMeeting(lastSpace: nil, install: nil)),
        ]
        for (name, copy) in copies {
            try save(
                "control-\(name)", controlTile(copy).padding(12).background(Color(white: 0.3)), size: CGSize(width: 244, height: 100), dark: true)
        }
    }

    // MARK: Voice (task 01a21e75 stage 5)

    func testVoiceSurfaces() throws {
        guard #available(iOS 18, *) else { throw XCTSkip("the Voice Live Activity needs iOS 18") }
        let small = CGSize(width: 158, height: 158)
        func tile(_ name: String, _ model: VoiceTileModel, partner: String? = "Test Agent", dark: Bool = false, type: DynamicTypeSize = .large) throws {
            let view = VoiceTileContent(model: model).environment(\.dynamicTypeSize, type).frame(width: small.width, height: small.height)
            try save("voice-tile-\(name)\(dark ? "-dark" : "")", widgetFrame(view), size: CGSize(width: 182, height: 182), dark: dark)
        }
        for dark in [false, true] {
            try tile("rest", .make(signedIn: true, partner: "Test Agent", install: nil, listening: false), dark: dark)
            try tile("rest-several", .make(signedIn: true, partner: "Test Agent", install: "Lab", listening: false), dark: dark)
            try tile("listening", .make(signedIn: true, partner: "Test Agent", install: nil, listening: true), dark: dark)
            try tile("signed-out", .make(signedIn: false, partner: nil, install: nil, listening: false), dark: dark)
        }
        try tile("rest-several-ax5", .make(signedIn: true, partner: "Test Agent", install: "Lab", listening: false), type: .accessibility5)

        // The turn's state on the tile and the medium widget (device rev 4),
        // with the Cancel (x) beside the disc, at the default and largest text.
        let recentPartner = VoicePartnerChoice(
            host: "app.example.test", agentID: "a0000000-0000-4000-8000-000000000001", name: "Build agent", lastUsedAt: nil)
        for phase in VoiceWidgetPhase.allCases where phase != .idle {
            for (suffix, type) in [("", DynamicTypeSize.large), ("-ax5", .accessibility5)] {
                let entry = VoiceTileEntry(
                    date: now, model: .make(signedIn: true, partner: "Test Agent", install: nil, phase: phase), partner: "Test Agent",
                    rows: [VoiceRecentRow(partner: recentPartner, installLabel: nil)])
                try save(
                    "voice-small-\(phase.rawValue)\(suffix)",
                    widgetFrame(VoiceTileView(entry: entry, family: .systemSmall).environment(\.dynamicTypeSize, type).frame(width: 158, height: 158)),
                    size: CGSize(width: 182, height: 182))
                try save(
                    "voice-medium-\(phase.rawValue)\(suffix)",
                    widgetFrame(VoiceTileView(entry: entry, family: .systemMedium).environment(\.dynamicTypeSize, type).frame(width: 338, height: 158)),
                    size: CGSize(width: 362, height: 182))
            }
        }

        // The medium Voice widget (device rev 3): the big mic and up to three
        // recent agents, each its own tap target.
        let medium = CGSize(width: 338, height: 158)
        func recent(_ n: Int, _ host: String) -> VoicePartnerChoice {
            VoicePartnerChoice(
                host: host, agentID: "a0000000-0000-4000-8000-00000000000\(n)", name: ["Build agent", "Release agent", "Test Agent"][n - 1],
                lastUsedAt: nil)
        }
        let sameInstall = [recent(1, "app.example.test"), recent(2, "app.example.test"), recent(3, "app.example.test")]
        let mixedInstalls = [recent(1, "app.example.test"), recent(2, "lab.example.test"), recent(3, "app.example.test")]
        let labels = ["app.example.test": "Alpha", "lab.example.test": "Lab"]
        let mediumCases: [(String, [VoiceRecentRow], String?, DynamicTypeSize)] = [
            ("none", [], nil, .large),
            ("one-row", Array(sameInstall.prefix(1)).map { VoiceRecentRow(partner: $0, installLabel: nil) }, nil, .large),
            ("three", sameInstall.map { VoiceRecentRow(partner: $0, installLabel: nil) }, nil, .large),
            ("three-several", mixedInstalls.map { VoiceRecentRow(partner: $0, installLabel: labels[$0.host]) }, "Alpha", .large),
            ("three-several-ax5", mixedInstalls.map { VoiceRecentRow(partner: $0, installLabel: labels[$0.host]) }, "Alpha", .accessibility5),
        ]
        for (name, rows, install, type) in mediumCases {
            for dark in [false, true] where !(dark && type != .large) {
                let entry = VoiceTileEntry(
                    date: now, model: .make(signedIn: true, partner: "Test Agent", install: install, listening: false), partner: "Test Agent",
                    rows: rows)
                let view = VoiceTileView(entry: entry, family: .systemMedium).environment(\.dynamicTypeSize, type)
                    .frame(width: medium.width, height: medium.height)
                try save("voice-medium-\(name)\(dark ? "-dark" : "")", widgetFrame(view), size: CGSize(width: 362, height: 182), dark: dark)
            }
        }

        let one = VoiceActivityAttributes(partnerName: "Test Agent", installLabel: nil, host: "app.example.test")
        let several = VoiceActivityAttributes(partnerName: "Test Agent", installLabel: "Legacy Lab Install", host: "app.example.test")
        let heard = "can you check what is left on the release list for today"
        let reply = "Two items are left: the changelog and the store screenshots."
        let states: [(String, VoiceActivityState)] = [
            ("listening", .make(.listening, partner: "Test Agent", transcript: heard)),
            ("sending", .make(.sending, partner: "Test Agent", transcript: heard)),
            ("thinking", .make(.thinking, partner: "Test Agent", transcript: heard)),
            ("speaking", .make(.speaking, partner: "Test Agent", transcript: heard, reply: reply)),
            ("finished", .make(.finished, partner: "Test Agent", transcript: heard, reply: reply)),
            ("no-words", .make(.noWords, partner: "Test Agent")),
            ("not-sent", .make(.notSent, partner: "Test Agent", transcript: heard)),
            ("ended", .make(.ended, partner: "Test Agent", transcript: heard, reply: reply)),
        ]
        func lock<V: View>(_ view: V, width: CGFloat = 364) -> some View {
            view.frame(width: width).background(BurrowColor.surface.color).clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .padding(12).background(Color(white: 0.25))
        }
        for (name, state) in states {
            for dark in [false, true] {
                try save(
                    "voice-lock-\(name)\(dark ? "-dark" : "")", lock(VoiceLockScreenView(attributes: one, state: state)),
                    size: CGSize(width: 388, height: 190), dark: dark)
            }
        }
        let speaking = states[3].1
        try save(
            "voice-lock-speaking-locked", lock(VoiceLockScreenView(attributes: one, state: speaking).redacted(reason: .privacy)),
            size: CGSize(width: 388, height: 190))
        try save(
            "voice-lock-listening-several", lock(VoiceLockScreenView(attributes: several, state: states[0].1)), size: CGSize(width: 388, height: 190))
        try save(
            "voice-lock-thinking-ax5",
            lock(VoiceLockScreenView(attributes: several, state: states[2].1).environment(\.dynamicTypeSize, .accessibility5)),
            size: CGSize(width: 388, height: 420))

        // The Dynamic Island, always dark on black: stand-ins for the system's
        // pill with Burrow's regions in place.
        for (name, state) in [("listening", states[0].1), ("speaking", speaking), ("thinking", states[2].1)] {
            let compact = HStack {
                VoiceIslandGlyph(attributes: one, state: state)
                Spacer()
            }
            .padding(.horizontal, 14).frame(width: 250, height: 37).background(Capsule().fill(.black)).environment(\.colorScheme, .dark)
            try save("voice-island-compact-\(name)", compact.padding(8).background(Color(white: 0.5)), size: CGSize(width: 266, height: 53), dark: true)
            let minimal = VoiceIslandGlyph(attributes: one, state: state).frame(width: 37, height: 37).background(Circle().fill(.black))
                .environment(\.colorScheme, .dark)
            try save("voice-island-minimal-\(name)", minimal.padding(8).background(Color(white: 0.5)), size: CGSize(width: 53, height: 53), dark: true)
            for (label, attributes) in [("", one), ("-several", several)] {
                let expanded = VStack(spacing: 8) {
                    HStack(alignment: .top) {
                        VoicePartnerMarker(name: attributes.partnerName, ringing: state.phase == .speaking)
                        Spacer()
                        VoiceIslandCaption(attributes: attributes, state: state)
                    }
                    VoiceTranscriptLine(state: state, partner: attributes.partnerName, lines: 1)
                    VoiceControlsRow(attributes: attributes, state: state)
                }
                .padding(18).frame(width: 371).background(RoundedRectangle(cornerRadius: 44, style: .continuous).fill(.black))
                .environment(\.colorScheme, .dark)
                try save(
                    "voice-island-expanded-\(name)\(label)", expanded.padding(8).background(Color(white: 0.5)), size: CGSize(width: 387, height: 180),
                    dark: true)
            }
        }
    }

    // MARK: In-call screen (task 01a10db7 stage 4)

    /// Snapshots through the app's own `InCallHostingController` in a
    /// LIGHT window: the PNG is dark only because the host forces it.
    private func callSnapshot<V: View>(_ name: String, _ view: V, size: CGSize) throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.overrideUserInterfaceStyle = .light
        let host = InCallHostingController(rootView: view)
        window.rootViewController = host
        window.isHidden = false
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        window.isHidden = true
        try XCTUnwrap(image.pngData()).write(to: outDir.appendingPathComponent("\(name).png"))
    }

    private func call(
        _ phase: CallPhase, _ people: [CallParticipant], muted: Bool = false, hostMuted: Bool = false,
        elapsed: TimeInterval? = 754, note: String? = nil, ended: EndedModel? = nil,
        sizeClass: UserInterfaceSizeClass = .compact, typeSize: DynamicTypeSize = .large
    ) -> some View {
        var s = CallState()
        s.phase = phase
        s.meetingName = "Design review: Burrow v2 native meetings"
        s.participants = people
        s.isMuted = muted || hostMuted
        s.mutedByHost = hostMuted
        s.route = "iPhone"
        s.hasConnected = elapsed != nil
        return InCallView(
            model: InCallModel.make(state: s, elapsed: elapsed), ended: ended, note: note, showsRoutePicker: false
        )
        .environment(\.horizontalSizeClass, sizeClass)
        .environment(\.dynamicTypeSize, typeSize)
    }

    private func person(_ id: String, _ name: String, agent: Bool = false, speaking: Bool = false) -> CallParticipant {
        CallParticipant(id: id, name: name, isAgent: agent, isSpeaking: speaking)
    }

    func testInCallScreenStates() throws {
        let saru = person("agent:saru", "Saru", agent: true, speaking: true)
        let quiet = person("agent:saru", "Saru", agent: true)
        let room = [person("user:ada", "Ada Okafor"), person("user:bo", "Bo Lindqvist")]
        try callSnapshot("call-connected-agent-speaking", call(.connected, [saru] + room), size: phone)
        try callSnapshot(
            "call-person-speaking",
            call(.connected, [quiet, person("user:ada", "Ada Okafor"), person("user:bo", "Bo Lindqvist", speaking: true)]), size: phone)
        try callSnapshot("call-muted", call(.connected, [quiet] + room, muted: true), size: phone)
        try callSnapshot("call-muted-by-host", call(.connected, [quiet] + room, hostMuted: true), size: phone)
        try callSnapshot("call-connecting", call(.connecting, [], elapsed: nil), size: phone)
        try callSnapshot("call-reconnecting", call(.reconnecting, [quiet] + room), size: phone)
        try callSnapshot("call-could-not-reconnect", call(.couldNotReconnect, [quiet] + room), size: phone)
        try callSnapshot("call-on-hold", call(.onHold, [quiet] + room, muted: true), size: phone)
        try callSnapshot("call-poor-connection", call(.poorConnection, [quiet] + room), size: phone)
        try callSnapshot("call-alone", call(.alone, [], elapsed: 41), size: phone)
        try callSnapshot("call-route-moved", call(.connected, [quiet] + room, note: InCallCopy.routeMoved("AirPods Pro")), size: phone)
        try callSnapshot(
            "call-ended", call(.ended(.remoteEnded), [], ended: EndedModel.make(reason: .remoteEnded, elapsed: 1_234)), size: phone)
        try callSnapshot(
            "call-removed", call(.ended(.removed), [], ended: EndedModel.make(reason: .removed, elapsed: 312)), size: phone)
        try callSnapshot(
            "ipad-call-two-column", call(.connected, [saru, person("agent:kit", "Kit", agent: true)] + room, sizeClass: .regular),
            size: padLandscape)
        try callSnapshot(
            "ipad-call-portrait", call(.connected, [saru] + room, sizeClass: .regular), size: padPortrait)
    }

    /// Dynamic Type AX5 with a long agent name: the name wraps and the mic
    /// glyph keeps its own column (stage 4 check, read off the PNG).
    func testInCallScreenAtAX5WithALongAgentName() throws {
        let long = person(
            "agent:long", "Saru the Quarterly Planning and Research Assistant", agent: true, speaking: true)
        try callSnapshot(
            "call-ax5-long-agent-name", call(.connected, [long, person("user:ada", "Ada Okafor")], typeSize: .accessibility5),
            size: phone)
    }

    // MARK: Per-install unread pills and the switch banner (task 01a1261e stage 4)

    /// Answers the picker's probes for the two rig hosts so their rows read
    /// as reachable: `/health` ok, `/manifest.json` named `Acme` / `B launch`.
    /// Icons 404, so the rows show their letter.
    private final class RigHosts: URLProtocol {
        static let names = ["burrow-a.localhost": "Acme", "burrow-b.localhost": "B launch"]

        override class func canInit(with request: URLRequest) -> Bool {
            names.keys.contains(request.url?.host ?? "")
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let url = request.url!
            let (status, body): (Int, String) =
                switch url.path {
                case "/health": (200, #"{"status":"ok"}"#)
                case "/manifest.json": (200, #"{"name":"\#(Self.names[url.host!]!)"}"#)
                default: (404, "")
                }
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private func unreadPicker(_ counts: [String: (Int, Bool)], dark: Bool = false) -> some View {
        let defaults = UserDefaults(suiteName: "ExtensionRenderTests.unread.\(UUID().uuidString)")!
        let store = InstallStore(defaults: defaults)
        for host in ["burrow.example.net", "burrow.example.org", "burrow.example.test"] { store.remove(host: host) }
        store.add(host: "burrow-a.localhost", name: "Acme")
        store.add(host: "burrow-b.localhost", name: "B launch")
        store.select("burrow-a.localhost")
        let unread = InstallUnreadStore(defaults: defaults)
        for (host, (count, stale)) in counts {
            unread.write(count: count, asOf: Date(), for: host)
            if stale { unread.markStale(host) }
        }
        return InstallPickerView(model: InstallPickerModel(store: store, unreadStore: unread), onContinue: { _ in })
            .environment(\.horizontalSizeClass, .compact)
            .environment(\.colorScheme, dark ? .dark : .light)
    }

    func testInstallPickerUnreadPills() throws {
        URLProtocol.registerClass(RigHosts.self)
        defer { URLProtocol.unregisterClass(RigHosts.self) }
        try snapshot("unread-b3-a-none", unreadPicker(["burrow-b.localhost": (3, false)]), size: phone, settle: 1.5)
        try snapshot(
            "unread-both", unreadPicker(["burrow-a.localhost": (2, false), "burrow-b.localhost": (3, false)]), size: phone,
            settle: 1.5)
        try snapshot(
            "unread-both-dark", unreadPicker(["burrow-a.localhost": (2, false), "burrow-b.localhost": (3, false)], dark: true),
            size: phone, settle: 1.5)
        try snapshot("unread-99plus", unreadPicker(["burrow-b.localhost": (122, false)]), size: phone, settle: 1.5)
        try snapshot(
            "unread-stale", unreadPicker(["burrow-a.localhost": (1, false), "burrow-b.localhost": (2, true)]), size: phone,
            settle: 1.5)
    }

    func testSwitchBanner() throws {
        for dark in [false, true] {
            let view = ZStack(alignment: .top) {
                BurrowColor.surfaceMuted.color
                SwitchBannerView(text: SwitchBanner.message("B launch")).padding(.top, 60)
            }
            try save(dark ? "switch-banner-dark" : "switch-banner-light", view, size: CGSize(width: 402, height: 160), dark: dark)
        }
    }
}
