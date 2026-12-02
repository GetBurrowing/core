import Foundation
import WidgetKit

/// `GET /api/app/widgets` (task 01a21e75 stage 1): the Waiting on you,
/// Blocked for you, Recent and Shipped today data for one install, in ONE
/// response. `summary` is the server's one-line cut of a message, never the
/// body. Nothing here is logged.
struct WidgetFeed: Codable, Equatable {
    /// What a Waiting on you row is (task 01a23870). An older core sends
    /// no `kind`: its rows are all mentions.
    enum WaitingKind: String, Equatable, CaseIterable {
        case plan
        case review
        case signOff = "sign_off"
        case mention

        /// Line 1 of an approval row: "Plan to approve". Nil for a mention,
        /// whose line 1 is the agent's name.
        var words: String? {
            switch self {
            case .plan: return "Plan to approve"
            case .review: return "Review requested"
            case .signOff: return "Sign-off needed"
            case .mention: return nil
            }
        }
    }

    struct WaitingRow: Codable, Equatable {
        let itemID: String
        let spacePathSegment: String
        let asker: String?
        let summary: String
        /// ISO-8601 with microseconds, as the server sends it.
        let at: String?
        /// `plan`, `review`, `sign_off` or `mention`; nil from an older core.
        var kind: String? = nil
        /// The task a plan, review or sign-off row is about; nil for a mention.
        var taskID: String? = nil
        /// The task title of an approval row; nil for a mention.
        var title: String? = nil

        var date: Date? { InstallUnreadStore.parseDate(at) }

        /// The row's kind; absent (an older core) or unknown reads as a mention.
        var rowKind: WaitingKind { kind.flatMap(WaitingKind.init(rawValue:)) ?? .mention }

        var isApproval: Bool { rowKind != .mention }

        enum CodingKeys: String, CodingKey {
            case itemID = "item_id"
            case spacePathSegment = "space_path_segment"
            case asker, summary, at, kind, title
            case taskID = "task_id"
        }
    }

    struct Waiting: Codable, Equatable {
        let count: Int
        let rows: [WaitingRow]
        /// The kinds the server counted (task 01a23870). Absent from an older
        /// core, which counted mentions only.
        var counted: [String]? = nil

        /// Every kind this build shows was counted: only then is `count` a
        /// fact rather than a lower bound.
        var countsEveryKind: Bool {
            guard let counted else { return false }
            return Set(WaitingKind.allCases.map(\.rawValue)).isSubset(of: Set(counted))
        }
    }

    struct BlockedRow: Codable, Equatable {
        let id: String
        let title: String
        let reason: String?
    }

    struct Blocked: Codable, Equatable {
        let count: Int
        let rows: [BlockedRow]
    }

    struct Counterpart: Codable, Equatable {
        /// `user` or `agent`.
        let type: String
        let id: String
    }

    struct RecentRow: Codable, Equatable {
        let spaceID: String
        let pathSegment: String
        /// `channel`, `dm` or `group`.
        let kind: String
        let name: String
        let counterpart: Counterpart?
        let unread: Bool

        enum CodingKeys: String, CodingKey {
            case spaceID = "space_id"
            case pathSegment = "path_segment"
            case kind, name, counterpart, unread
        }
    }

    struct Recent: Codable, Equatable {
        let rows: [RecentRow]
    }

    struct Shipped: Codable, Equatable {
        let count: Int
        let newestTitle: String?

        enum CodingKeys: String, CodingKey {
            case count
            case newestTitle = "newest_title"
        }
    }

    /// Agents now (device rev 5): work moving right now, one row per agent.
    struct AgentRow: Codable, Equatable {
        struct Stage: Codable, Equatable {
            let position: Int
            let total: Int
        }

        let agentID: String
        let agent: String
        let taskID: String
        /// The server's short label: the title cut to 24 characters.
        let label: String
        /// The whole title: on-device summary input and its cache key.
        let title: String?
        let taskStatus: String
        let stage: Stage?
        let stageStatus: String
        /// The first 300 characters of the description: on-device summary
        /// input only, never shown and never logged.
        let brief: String?
        let activeAt: String?

        var date: Date? { InstallUnreadStore.parseDate(activeAt) }

        enum CodingKeys: String, CodingKey {
            case agentID = "agent_id"
            case agent
            case taskID = "task_id"
            case label, title
            case taskStatus = "task_status"
            case stage
            case stageStatus = "stage_status"
            case brief
            case activeAt = "active_at"
        }
    }

    struct Agents: Codable, Equatable {
        let rows: [AgentRow]
    }

    let asOf: String?
    let waiting: Waiting
    let blocked: Blocked
    let recent: Recent
    let shipped: Shipped
    /// Nil from a server without the section (before the Agents now PR).
    var agents: Agents? = nil

    enum CodingKeys: String, CodingKey {
        case asOf = "as_of"
        case waiting, blocked, recent, shipped, agents
    }
}

/// One install's feed as this device received it.
struct CachedWidgetFeed: Codable, Equatable {
    let feed: WidgetFeed
    /// When THIS device received it (the phone's clock, as `BurrowCounts`).
    let fetchedAt: Date
}

/// The last feed per install host, in the App Group, so a failed refresh
/// shows the last data ("Updated 2h ago") and four placed feed widgets share
/// one request per install (`WidgetFeedLoader.reuseAfter`).
struct WidgetFeedCache {
    private static let keyPrefix = "burrow.widgetfeed.v1."
    let defaults: UserDefaults

    init(defaults: UserDefaults? = UserDefaults(suiteName: InstallStore.appGroup)) {
        self.defaults = defaults ?? .standard
    }

    func feed(for host: String) -> CachedWidgetFeed? {
        defaults.data(forKey: Self.keyPrefix + host).flatMap { try? Self.decoder.decode(CachedWidgetFeed.self, from: $0) }
    }

    func write(_ value: CachedWidgetFeed, for host: String) {
        if let data = try? Self.encoder.encode(value) { defaults.set(data, forKey: Self.keyPrefix + host) }
    }

    func remove(for host: String) {
        defaults.removeObject(forKey: Self.keyPrefix + host)
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }()
}

extension BurrowAPIClient {
    /// `GET /api/app/widgets` with `host`'s own bearer.
    func widgetFeed(host: String) async throws -> WidgetFeed {
        try await fetch(WidgetFeed.self, host: host, path: "/api/app/widgets")
    }
}

/// Fetches the feed of every install a widget covers through
/// `InstallFanout` (each with its own bearer, at most 3 at once). A feed
/// younger than `reuseAfter` is reused with no request, so the four feed
/// widgets, refreshed together, cost one request per install.
enum WidgetFeedLoader {
    static let reuseAfter: TimeInterval = 5 * 60

    static func load(
        installs: [Install], client: BurrowAPIClient, cache: WidgetFeedCache, reuseAfter: TimeInterval = WidgetFeedLoader.reuseAfter,
        diagnosis: WidgetDiagnosisStore = WidgetDiagnosisStore(), now: @escaping @Sendable () -> Date = Date.init
    ) async -> [(install: Install, result: InstallResult<CachedWidgetFeed>)] {
        await InstallFanout.fetch(
            installs: installs, client: client,
            lastKnown: { host in cache.feed(for: host).map { ($0, $0.fetchedAt) } },
            fetch: { host in
                if let cached = cache.feed(for: host), now().timeIntervalSince(cached.fetchedAt) < reuseAfter { return cached }
                do {
                    let fresh = CachedWidgetFeed(feed: try await client.widgetFeed(host: host), fetchedAt: now())
                    cache.write(fresh, for: host)
                    diagnosis.record(nil, for: host)
                    return fresh
                } catch {
                    // Which step failed, for the widget's "Not loaded yet" line.
                    diagnosis.record(WidgetDiagnosis.code(for: error), for: host)
                    throw error
                }
            })
    }
}

// MARK: - The merged entry

/// One install's part of a feed widget.
struct FeedInstall: Equatable {
    let host: String
    /// `InstallLabel.name(for:installs:signedIn:)`: the display name, or a
    /// host label when two signed-in installs share it.
    let label: String
    let status: InstallCounts.Status
    let cached: CachedWidgetFeed?
    /// The label is a host label: this install shares its display name
    /// with another signed-in one (task 01a23870). Host labels are redacted
    /// when locked and protected on a Waiting on you row.
    var hostLabeled: Bool = false
}

/// Which section of the feed a widget shows.
enum FeedSection {
    case waiting, blocked, shipped
}

/// One rendered moment of the four feed widgets, across the installs a
/// widget covers (task 01a21e75 stage 4). Counts are summed, a failed
/// install's last-known feed stays in (marked stale in the breakdown), and
/// every row keeps its own host so a tap opens its install.
struct FeedEntry: TimelineEntry {
    let date: Date
    let installs: [FeedInstall]
    /// "<install> only" for a widget pinned to one of several installs.
    var pinnedLabel: String? = nil
    /// Agents now: the on-device summaries by task id (`TaskSummaryCache`).
    var agentLabels: [String: String] = [:]
    /// Which step failed when there is nothing to show
    /// (`WidgetDiagnosis`): "HTTP 404", "no token", "no install"…
    var diagnosis: String? = nil

    struct Waiting: Equatable, Identifiable {
        let host: String
        /// Install label, only with several installs signed in.
        let installLabel: String?
        let row: WidgetFeed.WaitingRow
        /// `installLabel` is a host label (`FeedInstall.hostLabeled`).
        var hostLabeled: Bool = false
        var id: String { "\(host)|\(row.itemID)" }
        /// A plan, review or sign-off opens its task on its own install (the
        /// plan review with Approve, and every review lives on the task
        /// page); a mention opens its thread.
        var link: URL {
            if row.isApproval, let taskID = row.taskID, let task = DeepLink.task(host: host, id: taskID) { return task.url }
            return DeepLink.space(host: host, pathSegment: row.spacePathSegment)?.url ?? DeepLink(host: host, path: "/").url
        }
    }

    struct Blocked: Equatable, Identifiable {
        let host: String
        let installLabel: String?
        let row: WidgetFeed.BlockedRow
        var id: String { "\(host)|\(row.id)" }
        var link: URL { DeepLink.task(host: host, id: row.id)?.url ?? DeepLink(host: host, path: "/tasks").url }
    }

    struct Recent: Equatable, Identifiable {
        let host: String
        let installLabel: String?
        let row: WidgetFeed.RecentRow
        var id: String { "\(host)|\(row.spaceID)" }
        var link: URL { DeepLink.space(host: host, pathSegment: row.pathSegment)?.url ?? DeepLink(host: host, path: "/").url }
    }

    // MARK: Installs

    var signedInInstalls: [FeedInstall] { installs.filter { $0.status != .signedOut } }
    var signedIn: Bool { !signedInInstalls.isEmpty }
    var isMultiInstall: Bool { signedInInstalls.count > 1 }
    /// Some install is labelled by its host (same display names): those
    /// labels are redacted when locked (canvas 01a23874).
    var hasHostLabels: Bool { isMultiInstall && signedInInstalls.contains(where: \.hostLabeled) }

    /// Feeds to show: fresh or last-known, in saved order.
    private var feeds: [(FeedInstall, WidgetFeed)] { signedInInstalls.compactMap { install in install.cached.map { (install, $0.feed) } } }

    /// The newest time any install answered.
    var newestFetch: Date? { signedInInstalls.compactMap(\.cached?.fetchedAt).max() }

    /// Signed in, with last data but nothing fresh: no install answered this
    /// round, or the newest data is past `SlabState.staleAfter`. The widget
    /// keeps the last data and says "Updated 2h ago", never blank.
    var couldNotRefresh: Bool {
        guard signedIn, let newest = newestFetch else { return false }
        let anyFresh = signedInInstalls.contains { $0.status == .ok }
        return !anyFresh || date.timeIntervalSince(newest) > SlabState.staleAfter
    }

    /// "Updated 2h ago".
    var updatedLine: String? {
        guard couldNotRefresh, let newest = newestFetch else { return nil }
        return "Updated \(CountsEntry.ago(newest, now: date))"
    }

    /// Signed in and nothing ever loaded.
    var notLoaded: Bool { signedIn && newestFetch == nil }

    private func label(_ install: FeedInstall) -> String? { isMultiInstall ? install.label : nil }

    // MARK: Sections

    func count(_ section: FeedSection) -> Int {
        feeds.map { _, feed in
            switch section {
            case .waiting: return feed.waiting.count
            case .blocked: return feed.blocked.count
            case .shipped: return feed.shipped.count
            }
        }.reduce(0, +)
    }

    /// Approvals before mentions (they hold up work for others); approvals
    /// oldest-waiting first, mentions newest first, across installs.
    var waitingRows: [Waiting] {
        let all = feeds.flatMap { install, feed in
            feed.waiting.rows.map {
                Waiting(host: install.host, installLabel: label(install), row: $0, hostLabeled: isMultiInstall && install.hostLabeled)
            }
        }
        let approvals = all.filter(\.row.isApproval).sorted { ($0.row.date ?? .distantFuture) < ($1.row.date ?? .distantFuture) }
        let mentions = all.filter { !$0.row.isApproval }.sorted { ($0.row.date ?? .distantPast) > ($1.row.date ?? .distantPast) }
        return approvals + mentions
    }

    /// Each install's own order (most recently updated first), interleaved.
    var blockedRows: [Blocked] {
        interleave(feeds.map { install, feed in feed.blocked.rows.map { Blocked(host: install.host, installLabel: label(install), row: $0) } })
    }

    var recentRows: [Recent] {
        interleave(feeds.map { install, feed in feed.recent.rows.map { Recent(host: install.host, installLabel: label(install), row: $0) } })
    }

    /// Agents now rows from every install, the most recent sign of life
    /// first.
    var agentRows: [AgentNow] {
        feeds.flatMap { install, feed in
            (feed.agents?.rows ?? []).map {
                AgentNow(host: install.host, installLabel: label(install), row: $0, summary: agentLabels[$0.taskID])
            }
        }
        .sorted { ($0.row.date ?? .distantPast) > ($1.row.date ?? .distantPast) }
    }

    /// Every loaded install answered without an `agents` section: the server
    /// predates Agents now.
    var agentsUnsupported: Bool {
        let loaded = feeds.map(\.1)
        return !loaded.isEmpty && loaded.allSatisfy { $0.agents == nil }
    }

    struct AgentNow: Equatable, Identifiable {
        let host: String
        let installLabel: String?
        let row: WidgetFeed.AgentRow
        /// The on-device summary, when one is cached for this title.
        let summary: String?
        var id: String { "\(host)|\(row.agentID)" }
        var link: URL { DeepLink.task(host: host, id: row.taskID)?.url ?? DeepLink(host: host, path: "/tasks").url }
        /// "widgets", or the server's cut title without a summary.
        var label: String { summary ?? row.label }
        /// "3/5", or the state with no plan: the progress at large text.
        var shortProgress: String { row.stage.map { "\($0.position)/\($0.total)" } ?? row.stageStatus }
        /// "3/5 running", or "review" with no plan.
        var progress: String {
            guard let stage = row.stage else { return row.stageStatus }
            return "\(stage.position)/\(stage.total) \(row.stageStatus)"
        }
    }

    /// The first install's newest shipped title (the server has no time on it).
    var newestShipped: String? { feeds.lazy.compactMap { $0.1.shipped.newestTitle }.first }

    private func interleave<T>(_ lists: [[T]]) -> [T] {
        var out: [T] = []
        let longest = lists.map(\.count).max() ?? 0
        for index in 0..<longest {
            for list in lists where index < list.count { out.append(list[index]) }
        }
        return out
    }

    // MARK: All installs lines

    /// "Alpha 5 · Lab 2 (2h ago)", or "Lab —" for an install with no data.
    func breakdown(_ section: FeedSection) -> String? {
        if section == .waiting { return waitingSummary.breakdown }
        guard isMultiInstall else { return nil }
        return signedInInstalls.map { install in
            guard let cached = install.cached else { return "\(install.label) —" }
            let part = "\(install.label) \(Self.count(section, in: cached.feed))"
            return install.status == .unreachable ? "\(part) (\(CountsEntry.ago(cached.fetchedAt, now: date)))" : part
        }.joined(separator: " · ")
    }

    /// "Waiting on you, 7: Alpha 5, Lab 2, last updated 2 hours ago."
    func spokenBreakdown(_ section: FeedSection) -> String? {
        if section == .waiting { return waitingSummary.spokenBreakdown }
        guard isMultiInstall else { return nil }
        return signedInInstalls.map { install in
            guard let cached = install.cached else { return "\(install.label), no count yet" }
            let part = "\(install.label) \(Self.count(section, in: cached.feed))"
            return install.status == .unreachable ? "\(part), last updated \(CountsEntry.agoSpoken(cached.fetchedAt, now: date))" : part
        }.joined(separator: ", ")
    }

    var installCountLine: String? { isMultiInstall ? InstallLabel.count(signedInInstalls.count) : nil }

    var failures: [InstallFailure] {
        guard installs.count > 1 else { return [] }
        return installs.compactMap { install in
            switch install.status {
            case .unreachable: return InstallFailure(text: "Can't reach \(install.label)", unreachable: true)
            case .signedOut: return InstallFailure(text: "Signed out of \(install.label)", unreachable: false)
            case .ok: return nil
            }
        }
    }

    private static func count(_ section: FeedSection, in feed: WidgetFeed) -> Int {
        switch section {
        case .waiting: return feed.waiting.count
        case .blocked: return feed.blocked.count
        case .shipped: return feed.shipped.count
        }
    }

    // MARK: Waiting on you: never a zero it didn't count (task 01a23870)

    /// One install's Waiting on you count as this entry knows it.
    enum WaitingCount: Equatable {
        /// Answered, and counted every kind.
        case known(Int)
        /// No answer this round: the fetch failed.
        case unreachable
        /// Answered, but an older core that did not count every kind.
        case partial
    }

    /// Waiting on you, as the widget, the Lock Screen accessories and
    /// VoiceOver all read it (canvas 01a23874 "States"). A count is drawn
    /// only when it is a fact.
    struct WaitingSummary: Equatable {
        struct Part: Equatable {
            let host: String
            let label: String
            let count: WaitingCount
        }

        /// Signed-in installs, saved order.
        let parts: [Part]
        /// Drawn only when every install is known (or, when every install
        /// failed, the last data was complete and not empty); never 0 beside
        /// a dash.
        let total: Int?
        /// "Nothing waiting on you": only when every signed-in install
        /// answered and counted every kind, and the total is 0.
        let nothingWaiting: Bool
        /// "Couldn't refresh · Updated 2h ago": every install failed and the
        /// last data was empty or incomplete. A cached zero is never redrawn
        /// as a fact.
        let couldNotRefreshLine: String?
        /// "one 4 · two 0 · Lab —", with several installs signed in.
        let breakdown: String?
        /// "one 4, two 0, Lab, not counted".
        let spokenBreakdown: String?
        /// "Some items on <install> weren't counted", one per partial install.
        let partialLines: [String]

        /// "Waiting on you, 4: one 4, two 0, Lab 0"; an unknown count is
        /// read as not counted, never as zero.
        var spokenHeader: String {
            var line = "Waiting on you"
            if let total { line += ", \(total)" }
            if let spokenBreakdown { line += ": \(spokenBreakdown)" }
            return line
        }
    }

    var waitingSummary: WaitingSummary {
        let signed = signedInInstalls
        let complete: (FeedInstall) -> Int? = { install in
            guard let waiting = install.cached?.feed.waiting, waiting.countsEveryKind else { return nil }
            return waiting.count
        }
        let allFailed = !signed.isEmpty && !signed.contains { $0.status == .ok }
        let staleTotal = signed.map(complete).reduce(Optional(0)) { sum, next in sum.flatMap { s in next.map { s + $0 } } }

        var parts: [WaitingSummary.Part]
        var total: Int?
        var couldNotRefreshLine: String?
        if allFailed, let stale = staleTotal, stale > 0 {
            // Every install failed: the last data, marked "Updated 2h ago".
            parts = signed.map { .init(host: $0.host, label: $0.label, count: .known(complete($0) ?? 0)) }
            total = stale
        } else {
            parts = signed.map { install in
                guard install.status == .ok, let waiting = install.cached?.feed.waiting else {
                    return .init(host: install.host, label: install.label, count: .unreachable)
                }
                return .init(host: install.host, label: install.label, count: waiting.countsEveryKind ? .known(waiting.count) : .partial)
            }
            let known = parts.compactMap { part -> Int? in if case .known(let n) = part.count { return n } else { return nil } }
            total = !parts.isEmpty && known.count == parts.count ? known.reduce(0, +) : nil
            if allFailed, let newest = newestFetch {
                couldNotRefreshLine = "Couldn't refresh · Updated \(CountsEntry.ago(newest, now: date))"
            }
        }
        let nothingWaiting = !allFailed && total == 0
        let multi = signed.count > 1
        let shown = parts.map { part -> (String, String) in
            switch part.count {
            case .known(let n): return ("\(part.label) \(n)", "\(part.label) \(n)")
            case .unreachable, .partial: return ("\(part.label) —", "\(part.label), not counted")
            }
        }
        let partialLines = parts.filter { $0.count == .partial }.map { "Some items on \($0.label) weren't counted" }
        return WaitingSummary(
            parts: parts, total: total, nothingWaiting: nothingWaiting, couldNotRefreshLine: couldNotRefreshLine,
            breakdown: multi ? shown.map(\.0).joined(separator: " · ") : nil,
            spokenBreakdown: multi ? shown.map(\.1).joined(separator: ", ") : (total == nil && !parts.isEmpty ? shown.first?.1 : nil),
            partialLines: partialLines)
    }

    // MARK: Links

    /// The install a tap on a widget with no row opens.
    var primaryHost: String? { signedInInstalls.first { $0.status == .ok }?.host ?? signedInInstalls.first?.host ?? installs.first?.host }

    /// Just the app: signed out, or no install saved.
    static let appURL = URL(string: "\(DeepLink.scheme)://\(DeepLink.action)")!

    func link(path: String) -> URL {
        guard signedIn, let host = primaryHost else { return Self.appURL }
        return DeepLink(host: host, path: path).url
    }

    /// "4m", "2h", "3d"; "now" under a minute.
    static func shortAgo(_ then: Date?, now: Date) -> String {
        guard let then else { return "" }
        let minutes = Int(now.timeIntervalSince(then) / 60)
        if minutes < 1 { return "now" }
        if minutes < 60 { return "\(minutes)m" }
        if minutes < 24 * 60 { return "\(minutes / 60)h" }
        return "\(minutes / (24 * 60))d"
    }

    // MARK: Building

    static func merged(
        date: Date, results: [(install: Install, result: InstallResult<CachedWidgetFeed>)], saved: [Install], scope: WidgetScope
    ) -> FeedEntry {
        let signedIn = Set(results.filter { if case .signedOut = $0.result { return false } else { return true } }.map(\.install.host))
        let parts = results.map { (install, result) -> FeedInstall in
            let label = InstallLabel.name(for: install.host, installs: saved, signedIn: signedIn)
            let hostLabeled = label != InstallLabel.name(for: install.host, installs: saved, signedIn: [install.host])
            switch result {
            case .ok(let cached): return FeedInstall(host: install.host, label: label, status: .ok, cached: cached, hostLabeled: hostLabeled)
            case .unreachable(let known, _):
                return FeedInstall(host: install.host, label: label, status: .unreachable, cached: known, hostLabeled: hostLabeled)
            case .signedOut: return FeedInstall(host: install.host, label: label, status: .signedOut, cached: nil, hostLabeled: hostLabeled)
            }
        }
        let pinned = scope.resolved(saved: saved).pinnedHost.flatMap { host in
            saved.count > 1 ? "\(InstallLabel.name(for: host, installs: saved, signedIn: signedIn)) only" : nil
        }
        return FeedEntry(date: date, installs: parts, pinnedLabel: pinned)
    }

    func at(_ date: Date) -> FeedEntry {
        FeedEntry(date: date, installs: installs, pinnedLabel: pinnedLabel, agentLabels: agentLabels, diagnosis: diagnosis)
    }

    /// "Not loaded yet · HTTP 404": the placeholder with the failed step.
    var notLoadedLine: String { diagnosis.map { "Not loaded yet · \($0)" } ?? "Not loaded yet" }

    /// "Sign in to Burrow · no token".
    var signInLine: String { diagnosis.map { "Sign in to Burrow · \($0)" } ?? "Sign in to Burrow" }

    /// The entry now, plus one just past the stale boundary of its newest
    /// data, so a widget whose refresh never comes switches to "Updated …".
    static func timeline(from entry: FeedEntry, now: Date) -> Timeline<FeedEntry> {
        var entries = [entry]
        if let newest = entry.newestFetch {
            let staleAt = newest.addingTimeInterval(SlabState.staleAfter + 1)
            if staleAt > now { entries.append(entry.at(staleAt)) }
        }
        return Timeline(entries: entries, policy: .after(now.addingTimeInterval(CountsEntry.refreshInterval)))
    }

    static let preview = FeedEntry(
        date: Date(),
        installs: [
            FeedInstall(
                host: "yourteam.example.com", label: "Burrow", status: .ok,
                cached: CachedWidgetFeed(
                    feed: WidgetFeed(
                        asOf: nil,
                        waiting: .init(
                            count: 2,
                            rows: [
                                .init(itemID: "p1", spacePathSegment: "p1", asker: "Build agent", summary: "Needs a yes on the release note", at: nil)
                            ]),
                        blocked: .init(count: 1, rows: [.init(id: "p2", title: "Widget feed", reason: "Waiting on a device test")]),
                        recent: .init(rows: [
                            .init(spaceID: "s1", pathSegment: "agents", kind: "channel", name: "Agents", counterpart: nil, unread: true)
                        ]),
                        shipped: .init(count: 3, newestTitle: "Calendar landscape fix"),
                        agents: .init(rows: [
                            .init(
                                agentID: "g1", agent: "Build agent", taskID: "t1", label: "Widget feed", title: "Widget feed", taskStatus: "in_progress",
                                stage: .init(position: 3, total: 5), stageStatus: "running", brief: nil, activeAt: nil)
                        ])),
                    fetchedAt: Date()))
        ])
}
