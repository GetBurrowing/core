import AppIntents
import Foundation
import UIKit

/// Wires the shared intent code to the app process: Spotlight indexing
/// (proactive per host after sign-in and on foreground, PersonalIndex);
/// App Shortcut parameters refreshed when the app's scene goes to the
/// background, only if the agents or spaces changed
/// (ShortcutParameterRefresh), never from a fetch; and, after an Ask, a
/// recipients-only donation of the agent (DonationPolicy).
enum IntentAppHooks {
    static func install() {
        IntentHooks.indexesSpotlight = true
        IntentHooks.didSucceed = { intent in didSucceed(intent) }
        ShortcutParameterRefresh.shared.update = { BurrowShortcuts.updateAppShortcutParameters() }
        IntentHooks.didFetchEntities = { route, host, keys in
            ShortcutParameterRefresh.shared.record(route: route, host: host, keys: keys)
        }
        InstallStore.didRemove = { host in forget(host: host) }
        // Joining a meeting from Siri, Shortcuts or Spotlight starts a native
        // call in this process (task 01a10db7 stage 3). The widget process
        // never sets this, so a widget keeps opening the web page. An intent
        // run is not donated again (`donates: false`).
        MeetingLauncher.start = { host, meetingID in
            Task { @MainActor in CallController.shared.start(host: host, meetingID: meetingID, donates: false) }
        }
        // The one-tap Voice mic (task 01a21e75 stage 5): the Voice control,
        // the Action button and the Voice widget run StartVoiceTurnIntent in
        // THIS process (it is a LiveActivityIntent), where the native turn
        // lives. The widget process never sets these, so a tap that lands
        // there opens Voice already listening instead.
        VoiceLauncher.start = { chosen in await VoiceTurnRunner.shared.start(with: chosen) }
        VoiceLauncher.send = { await VoiceTurnRunner.shared.send() }
        VoiceLauncher.cancel = { VoiceTurnRunner.shared.cancel() }
        // A turn iOS would not start in the background (device rev 4)
        // starts natively the moment the app it opened is in front. Only a
        // runner a tap already built can hold one: an ordinary launch or
        // foreground does not build it.
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in await VoiceTurnRunner.existing?.appDidBecomeActive() }
        }
    }

    /// A successful intent run. It is NOT donated whole (task 01a111bb
    /// stage 4): the system already knows about a Siri or Shortcuts run,
    /// and a whole intent would donate its message, question or note. The
    /// one exception is an Ask, whose AGENT (only) is donated as a recipient.
    @discardableResult
    static func didSucceed(_ intent: Any, donations: Donations = .shared) -> Task<Void, Never>? {
        guard let ask = intent as? AskAgentIntent, let ref = EntityRef(ask.agent.id) else { return nil }
        return donations.donate(.askedAgent(host: ref.host, agentID: ref.uuid))
    }

    /// A sign-in to `host` completed (task 01a111bb stage 7): index its
    /// people and conversations for Siri, and publish its agents to the App
    /// Shortcut phrases now.
    @discardableResult
    static func didSignIn(host: String, refresh: PersonalIndexRefresh = PersonalIndexRefresh()) -> Task<PersonalIndexCounts, Never> {
        Task { await refresh.didSignIn(host: host) }
    }

    /// The app came to the foreground: on the first launch after an index
    /// schema change, rebuild Burrow's Spotlight items
    /// (SpotlightIndexMigration); then re-index installs not refreshed in
    /// the last 15 minutes. In that order, so the rebuild's delete never
    /// lands after the refresh.
    @discardableResult
    static func didBecomeActive(
        refresh: PersonalIndexRefresh = PersonalIndexRefresh(), migration: SpotlightIndexMigration = SpotlightIndexMigration()
    ) -> Task<[String: PersonalIndexCounts], Never> {
        Task {
            await migration.runIfNeeded()
            return await refresh.refreshStale()
        }
    }

    /// Sign-out or removal of an install: its titles stop being searchable,
    /// its donations are deleted, and its remembered meeting space is
    /// forgotten. Another install's entries and donations are untouched.
    @discardableResult
    static func forget(host: String, donations: Donations = .shared) -> Task<Void, Never> {
        SpotlightIndex.removeAll(host: host)
        PersonalIndexRefresh().forget(host: host)
        ShortcutParameterRefresh.shared.forget(host: host)
        EntityCatalog.spaceIDsBySegment[host] = nil
        LastMeetingSpaceStore().remove(for: host)
        if #available(iOS 27, *) { PeopleCache.shared.removeAll(host: host) }
        return Task { await donations.forget(host: host) }
    }
}
