import BackgroundTasks
import Foundation
import UIKit
import WidgetKit
import os

/// Keeps Agents now's on-device labels current (device rev 5): reads the
/// widget feed for every signed-in install (through the shared cache, so a
/// fresh read costs nothing), summarises the tasks it names, and reloads
/// the widget. Runs when the app becomes active and on a background app
/// refresh. Logs counts and outcomes only.
@MainActor
final class AgentsNowRefresh {
    static let shared = AgentsNowRefresh()
    static let taskIdentifier = "com.kobo-ai.burrow.agents-now"
    /// Ask iOS for a refresh about this often (it decides when).
    static let interval: TimeInterval = 15 * 60

    private let log = Logger(subsystem: "com.kobo-ai.burrow", category: "agents-now")
    private var running = false

    /// Before launch finishes (BGTaskScheduler requires it).
    func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.taskIdentifier, using: nil) { task in
            guard let task = task as? BGAppRefreshTask else { return task.setTaskCompleted(success: false) }
            Task { @MainActor in
                self.schedule()
                let work = Task { await self.refresh() }
                task.expirationHandler = { work.cancel() }
                await work.value
                task.setTaskCompleted(success: true)
            }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                AgentsNowRefresh.shared.schedule()
                await AgentsNowRefresh.shared.refresh()
            }
        }
    }

    func schedule() {
        let request = BGAppRefreshTaskRequest(identifier: Self.taskIdentifier)
        request.earliestBeginDate = Date().addingTimeInterval(Self.interval)
        try? BGTaskScheduler.shared.submit(request)
    }

    func refresh(
        client: BurrowAPIClient = .shared, installs: InstallStore = .shared, cache: WidgetFeedCache = WidgetFeedCache(),
        model: TaskSummaryModel = TaskSummarizer.systemModel(), summaries: TaskSummaryCache = TaskSummaryCache()
    ) async {
        guard !running else { return }
        running = true
        defer { running = false }
        let signedIn = installs.installs.filter { client.isSignedIn(host: $0.host) }
        guard !signedIn.isEmpty else { return }
        let results = await WidgetFeedLoader.load(installs: signedIn, client: client, cache: cache)
        let inputs = Self.inputs(
            results.compactMap { result -> WidgetFeed? in
                switch result.result {
                case .ok(let cached): return cached.feed
                case .unreachable(let known, _): return known?.feed
                case .signedOut: return nil
                }
            })
        let outcome = await TaskSummarizer(model: model, cache: summaries).run(inputs)
        log.info(
            "agents-now rows=\(inputs.count) cached=\(outcome.cached) written=\(outcome.written) failed=\(outcome.failed) unavailable=\(outcome.unavailable)"
        )
        if outcome.written > 0 { WidgetCenter.shared.reloadTimelines(ofKind: WidgetKinds.agentsNow) }
    }

    /// The tasks the feeds' Agents now rows name, once each.
    nonisolated static func inputs(_ feeds: [WidgetFeed]) -> [TaskSummaryInput] {
        var seen = Set<String>()
        return feeds.flatMap { $0.agents?.rows ?? [] }.compactMap { row in
            guard let title = row.title, !title.isEmpty, seen.insert(row.taskID).inserted else { return nil }
            return TaskSummaryInput(taskID: row.taskID, title: title, brief: row.brief)
        }
    }
}
