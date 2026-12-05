import SwiftUI
import WidgetKit

/// The extension entry point. Kept apart from the views so the render
/// tests (ExtensionRenderTests) can compile the views without an `@main`.
/// The controls need iOS 18; the widgets target stays on 17.
@main
struct BurrowWidgetBundle: WidgetBundle {
    var body: some Widget {
        // Gallery order (device rev 5): Waiting on you, Agents now, My
        // queue, Voice, then the other feed widgets.
        WaitingWidget()
        AgentsNowWidget()
        MyQueueWidget()
        VoiceWidget()
        BlockedWidget()
        RecentWidget()
        ShippedWidget()
        if #available(iOS 18, *) {
            WhatsWaitingControl()
            StartMeetingControl()
            VoiceLiveActivity()
        }
    }
}
