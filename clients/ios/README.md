# Burrow: the iOS app (Capacitor shell)

Burrow (listed under its publisher's name in App Store Connect) is a native shell around the
Burrow web UI (task 01a10882). The web UI runs in a
WKWebView pointed at the install the person picked; native code exists only
where the web cannot reach: sign-in, push, the install picker and the Home
Screen quick action.

**Out of scope for v1:** native meetings (LiveKit Swift SDK, CallKit, PushKit
VoIP, PushToTalk), native game streaming, Apple Watch, Siri / App Intents.

**The seam:** every native capability the web UI calls goes through ONE
Capacitor plugin, `SuiteNative` (`ios/App/App/Plugins/BurrowNativePlugin.swift`,
JS name `SuiteNative`). A v2 meetings plugin registers beside it in
`BurrowBridgeViewController.capacitorDidLoad`; it does not grow this one.

## Layout

| Path | What |
| --- | --- |
| `package.json`, `capacitor.config.ts` | Capacitor 8 (`com.kobo-ai.burrow`, `Burrow`, `webDir: www`, no `server.url`) |
| `www/index.html` | Bundled boot page; the shell replaces it with the selected install |
| `ios/App/project.yml` | xcodegen spec. The `.xcodeproj` is generated from it; commit both |
| `ios/App/CapApp-SPM` | Capacitor's SPM glue (managed by `cap sync`) |
| `ios/App/App/BurrowBridgeViewController.swift` | Edge-to-edge web view, navigation policy, pull-to-refresh, status bar |
| `ios/Shared/` | Compiled into the app AND both extensions: `InstallStore` (installs + selection in App Group `group.com.kobo-ai.burrow`), `KeychainTokenStore`, `BurrowAPIClient`, `SlabState`, the share sheet model, colour slots (`Colors.xcassets`) |
| `ios/ShareExtension/` | Share to Burrow (`com.kobo-ai.burrow.share`), see Share sheet below |
| `ios/BurrowWidgets/` | My approvals / My tasks widgets (`com.kobo-ai.burrow.widgets`, iOS 17+), see Widgets below |
| `ios/App/App/InstallPickerView.swift` | SwiftUI picker (canvas 01a10887) |
| `ios/App/App/AuthSession.swift` | PKCE S256 + ASWebAuthenticationSession + `POST /api/app/session` |
| `ios/Shared/KeychainTokenStore.swift` | Bearer per install host, Keychain only, access group `$(AppIdentifierPrefix)com.kobo-ai.burrow.shared` |
| `ios/App/App/NavigationPolicy.swift` | Install host stays in view, every other host opens in Safari |
| `ios/App/AppTests` | XCTest unit tests (the App scheme) |
| `ios/App/EvidenceUITests` | Screenshot driver (the Evidence scheme), not an assertion suite |
| `ios/App/ExtensionRenderTests` | Renders the share sheet and widgets to PNGs (the Render scheme, `TEST_RUNNER_BURROW_RENDER_DIR=<dir>`), not an assertion suite |
| `scripts/generate_assets.py` | Regenerates colour sets and the launch mark (from the committed icons) |
| `scripts/testflight.sh`, `scripts/set_testflight_notes.py`, `ExportOptions.plist`, `WHATSNEW.md` | TestFlight build, see TestFlight below |

## Build and test (mac-host only)

```bash
cd clients/ios
npm ci
npx cap sync ios              # copies www into ios/App/App/public (gitignored)
security unlock-keychain -p "$(cat ~/.config/cloudplay-tv-build/passphrase)" ~/Library/Keychains/login.keychain-db
xcodebuild test -project ios/App/App.xcodeproj -scheme App \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  -derivedDataPath ~/Dev/build/suite-ios/DerivedData
```

macOS has no `timeout(1)`; wrap long runs with a perl `alarm` wrapper or run
them in the background. Never run `xcodebuild -runFirstLaunch`. No CocoaPods.

After adding or moving a Swift file: `cd ios/App && xcodegen generate`.

The app is universal (iPhone and iPad, iOS 17+). Run the App scheme on both
`name=iPhone 17` and `name=iPad Pro 13-inch (M5)`. Lint a Swift file you
create or edit with `xcrun swift-format lint --strict <file>` from
`clients/ios` (config: `.swift-format`, 4-space indent, 160 columns); do not
reformat files you did not touch.

## Native tab bar

The app's bottom tabs (Chat, Voice, Tasks, Meetings, More) are the system's
own `UITabBar` over the web view, so iOS 26+ draws real Liquid Glass (task
01a1557b; design direction canvas 01a1724a). Code: `ios/App/App/NativeTabBar.swift`.
The web drives it through `SuiteNative.tabBarState`, and taps come back as the
window event `burrowNativeTab`.

**Contract (stage 2).**

- Web to native: `SuiteNative.tabBarState({items, selected, inbox_dot, inbox_badge, visible, ink, scheme})`.
  `items` is the list of tab keys in the web bar's order. Native holds only
  a key to {label, glyph} map for `chat`, `calendar`, `meetings`,
  `inbox` and `more` (since task 01a18d9f stage 5). It draws exactly the keys sent, in order, drops
  unknown or repeated keys, and keeps the first five (logging the cut), so
  iOS never adds its own More. A missing or empty `items`, or one with no
  known key, keeps the previous items. Native never invents a tab: with no
  items yet, the bar stays hidden. `selected` is a key or `null`;
  `inbox_badge` (task 01a1b673 stage 3) is the Inbox count label the web
  badge shows (`"1"` to `"9"`, then `"9+"`), or `null` at 0, and becomes the
  Inbox tab's badge value in the system badge colours (red, white text);
  `inbox_dot` is true exactly when the count is above 0 and stays for older
  web builds: sent alone it shows the system red dot (badge `""`). At 0 the
  Inbox tab has no badge; `visible` slides the bar
  out and back. A missing or wrong-typed field leaves that field as it was.
  The method's existence is the web's feature test; old builds keep the web bar.
- Native to web: window event `burrowNativeTab`, `detail: {key, reselect}`.
  `reselect` is true when the tapped key is the selected one. A tap never
  moves the selection; the web's next state does.
- Back and Close on the iPhone Duo (task 01a1fa7c stages 3 and 4): web to
  native `SuiteNative.navBarState({back: {kind: "back" | "close", label} | null})`
  (apps/platform/assets/js/hooks/native_back.js), native to web the window
  event `burrowNativeBack`, on which the web clicks its own marked control.
  Only the Duo draws it; every other device resolves the call and draws
  nothing. See "iPhone Duo: Back and Close in the side strip" below.
- Document start: a main-frame `WKUserScript` per install host sets
  `<html data-native-tab-bar>` and `--native-tab-bar-height` (the bar's
  height above the bottom safe area, 49px on an iPhone 18 Pro on iOS 27:
  the glass platter is 62pt but floats down into the safe area). The shell
  updates the variable on layout and rotation. The same script pings native
  (`burrowNativeDocument`) on every new document; a document that sends no
  state within 2.5s of didFinish hides the bar.
- Minimise on scroll is not wired: a standalone `UITabBar` has no
  minimise behaviour (that API is on `UITabBarController`).

**Web side (stage 3).** `apps/platform/assets/js/hooks/native_tab_bar.js`
(the `NativeTabBar` hook) mounts on `#native-tab-bridge`, a hidden span in
the web bar (`IconRail.bottom_rail/1`). The items are
`IconRail.mobile_tab_keys/0 ++ [:more]` (`chat,calendar,meetings,inbox,more`),
sent from the span's `data-items`; `data-active-key` and
`data-inbox-unread` give `selected` and `inbox_dot`, and `data-inbox-badge`
(`IconRail.badge_text/1` of the count, absent at 0) gives `inbox_badge`. A tap clicks the
matching `#bottom-nav [data-destination]` element, so it reuses the web
bar's links and the More button. A reselect scrolls the page to the top,
or at the top goes to the tab's root; More always toggles its sheet.
In the app, `app.css` hides the web bar under `:root[data-native-tab-bar]`
and pads the page with `--native-tab-bar-height`.

- Hide predicate: `visible` is false wherever the web bar itself would be
  hidden (a focused `ComposeInput`, a full-screen viewer, the in-call room),
  at `(min-width: 1024px)` (Tailwind `lg`, where the web shows its desktop
  rail instead: a 13-inch iPad in portrait, any iPad in landscape), and
  while a sheet other than More is open (a native bar cannot be covered).
  Leaving the page sends `visible: false` after a 300ms grace that a new
  mount cancels, so switching tabs never blinks the bar.
- Old builds: the hook is active only when `Capacitor.isNativePlatform()`,
  the plugin has `tabBarState`, and `<html data-native-tab-bar>` is set.
  A browser, a PWA and an app build from before the native bar fail that
  test, so the hook does nothing and the web bar shows as before.
- Contract tests, one per side, so a rename on either side fails CI:
  `ios/App/AppTests/NativeTabBarContractTests.swift` reads the hook,
  `app.css` and `icon_rail.ex` from the checkout;
  `apps/platform/assets/test/hooks/native_tab_bar_contract.test.js` reads
  `NativeTabBar.swift`, `BurrowBridgeViewController.swift` and
  `Plugins/BurrowNativePlugin.swift`. The hook's behaviour is in
  `apps/platform/assets/test/hooks/native_tab_bar.test.js`.

**Fixture (Debug only).** `-BurrowTabBarFixture YES` loads the bundled
`www/tabbar-fixture.html` in place of an install: a fake web side whose
buttons send `tabBarState` and which lists every `burrowNativeTab` it gets.
`-BurrowTabBarFixtureAppearance light|dark` pins the appearance. Release
builds compile the seam out (the page itself is still bundled but nothing
loads it). `TabBarUITests` (App scheme) drives it and writes PNGs to
`TEST_RUNNER_EVIDENCE_DIR`.

**Hosting: measured 2026-10-25, stage 1 spike.** The spike ran on the CI
simulator, an iPhone 18 Pro on iOS 27.0 (Xcode 27.1), in light and dark. It
compared a standalone `UITabBar` pinned to the bottom of the web view with a
`UITabBarController` child (five empty clear pages in a touch-passthrough
container). Both drew the same floating glass platter with nothing set:
`_UITabBarItemPlatterView` 360x62 inset 21pt from each side, with a
`_UILiquidLensView` under the selected tab. The standalone bar was kept
because:

- it stays a bottom bar at every width. On the image's iOS 27.1 foldable
  (iPhone Duo, regular width) the controller became a trailing sidebar.
  **Superseded on the Duo by task 01a1fa7c (2026-11-20).** The system puts
  only a `UITabBarController`'s tabs in the closed Duo's vertical side strip
  (Tech Talk 111462: a custom `UITabBar` "won't be considered"). So on the
  Duo only, the window root is `DuoShellController` (`mode = .tabBar`, never
  the sidebar), with one `UITab` per web key. Each tab's
  `UINavigationController` root is a `TabSlotViewController`, and the one
  live `BurrowBridgeViewController` is re-parented into the selected slot.
  `ControllerTabBarHost` drives it from the same `tabBarState`:
  - a tap forwards its key and never selects;
  - `visible:false` calls `setTabBarHidden`;
  - badges go through `UITab.badgeValue`.
  Two Duo-only differences: `selected: null` keeps the previous selection
  (a tab bar controller always has one), and `--native-tab-bar-height` is 0
  while `verticalBarEdge` is set. The content's sides stop at the slot's
  safe area, so nothing web-drawn sits under the strip. Web-load recovery
  swaps only the shell's content. The Duo test is `DuoDevice`: model
  identifier `iPhone19,4` (`SIMULATOR_MODEL_IDENTIFIER` on the simulator)
  on iOS 27.1+, decided once per launch. `verticalBarEdge` cannot decide it
  (it is unspecified on the open inner display in portrait), and the
  public `UIHingeInteraction` reports the hinge only asynchronously, after a
  view is on screen, which is too late to pick the window root. Every other
  iPhone and iPad keeps the standalone bar below;
- it can show no selection (`selected: null`), while the controller always
  holds one;
- it needs no child view controller, dummy pages or hit-test passthrough
  over the web view.

**iPhone Duo postures: task 01a1fa7c stage 2, 2026-11-20.**

Measured widths. These come from the iOS 27.2 Duo simulator profile
(`capabilities.plist`, displays `primary` and `primary-1`, both @3x):

| Display | Pixels | Points |
| --- | --- | --- |
| outer | 1398 px wide | 466x678 pt |
| inner, portrait | 2007x2853 px | 669x951 pt |
| inner, landscape | 2853x2007 px | 951x669 pt |

Both inner widths are under 1024. That is the `DESKTOP_QUERY` in
`native_tab_bar.js`, and the web's own desktop nav breakpoint
(`.bottom-nav lg:hidden`) is also 1024. So the web desktop rail and sidebar
never show beside the native tabs, and app.css has no `data-native-duo` rule
(the attribute exists from stage 5, but only to gate native_back.js).

Inner landscape (951) is above 768. There the shared bottom sheet already
floats as a centred card, a dialog rather than a bottom sheet. Inner
portrait (669) keeps the bottom sheet.

Layout per posture:

| Posture | Layout |
| --- | --- |
| closed | the system's side strip (stage 1) |
| open, portrait | B': iPad-style regular width |
| open, landscape | B': iPad-style regular width |

The open layout comes from photos of a real Duo on the stage-1 reference
board. Apple's apps show a split view or a full-width view with a sidebar
toggle, and no phone-style bottom bar. `DuoShellController` keeps
`mode = .tabBar` and does not override the bar placement.

At regular width the system draws the tabs at the top. While the bar is
not along the bottom (`DuoLayout.barAtBottom`, decided from the bar's frame
in the window), the bridge pushes `--native-tab-bar-height` 0.

The open posture could not be produced on the build Mac. Xcode 27.2 has no
Simulator.app, DeviceHub has no fold control reachable from `simctl`,
`devicectl` or AppleScript (assistive access refused), and toggling display
power crashes SpringBoard. So the open B' rendering is inferred from the
board, not screenshotted from Burrow.

Orientation. The plist's iPhone list now carries Portrait, LandscapeLeft and
LandscapeRight; there is no per-model key, and `~ipad` is unchanged.
`AppDelegate.application(_:supportedInterfaceOrientationsFor:)` and
`BurrowBridgeViewController.supportedInterfaceOrientations` narrow that
list through `OrientationPolicy.mask`:

- iPad: all four orientations.
- The Duo, open (the window's shorter side is at least 600 pt): portrait
  and both landscapes.
- Every other iPhone, and the closed Duo: portrait only.

The app-level mask also caps any controller presented full screen.
`DuoShellController` re-reads the mask after every size transition and
size-class change.

**iPhone Duo: Back and Close in the side strip (task 01a1fa7c stage 4, 2026-11-20).**
`navBarState` puts one leading item in the selected tab's
`TabSlotViewController.navigationItem.leadingItemGroups`: a
`chevron.backward` item titled with the web label for `back`, the system
`.close` item for `close`, nothing for `null`
(`leftItemsSupplementBackButton` stays false, per Tech Talk 111462). Its
tap fires `burrowNativeBack`. The tab navigation controllers show their
(titleless) bar only while the side strip is in use, read from the shell
and window as for the bottom reservation (the content reports no edge on
iOS 27.2), and only while the strip shows (since stage 5 the web hiding its own
bar no longer hides the strip; see below).
Open, the bars are hidden and the web header keeps its own control. On
every edge change, tab show or hide, and new document the shell sets or
clears `<html data-native-vertical-bar>` in the same main-thread turn as
the bar, so app.css hides the web control exactly while the native one
shows. Never set off the Duo.

**The Duo gate on the web side (task 01a1fa7c stage 5, 2026-11-21).**
`BurrowNativePlugin` registers `navBarState` on every iPhone, because a
Capacitor method cannot be Duo-only, so the method alone does not tell
native_back.js it is on a Duo. On the Duo only (`DuoDevice.current`), each
new main-frame document gets `<html data-native-duo>` from
`NativeNavBarDocument.duoScript`, evaluated in `tabBarDocumentStarted`,
which then dispatches the window event `burrowNativeDuo`.
`navBarPlugin()` requires the attribute. Without it there is no
MutationObserver, no `burrowNativeBack` listener and no call; a native
build that passes every other check adds one `burrowNativeDuo` listener, so
a hook that installed before the attribute arrived still activates. On the
Duo, mutations, navigation and width changes only schedule a push, and the
push runs at most once per animation frame. The script is nil off the Duo
(`DuoShellTests.testTheDuoMarkerScriptIsProducedOnlyOnTheDuo`).

**The open-Duo posture on the web side (task 01a1fc7f stage 1, 2026-11-21).**
On the Duo only, native sets `<html data-native-duo-open>` while the Duo is
open (the inner display) and removes it while it is closed, then dispatches
the window event `burrowNativeDuoPosture` after every change. Open and
closed come from the one rule, `OrientationPolicy.isOpen` (the window's
shorter side is at least 600 pt), so the web never measures posture itself:
its viewport on the open Duo sits under the iPad-style top tab bar, and
`data-native-duo` alone does not say which display is in use.
`BurrowBridgeViewController.duoPostureScript` yields
`NativeNavBarDocument.postureScript` on every new main-frame document, on
`viewDidLayoutSubviews` and after every size transition, so it flips live
on fold and unfold; it yields nothing when the posture did not change,
and nothing at all off the Duo (the script is nil there,
`DuoShellTests.testThePostureScriptIsProducedOnlyOnTheDuo`). On layout and
after a size transition, `syncLayoutToWeb` sends the
`--native-tab-bar-height` update and the posture as ONE script, height
first, so a `burrowNativeDuoPosture` listener already reads the new height
and the web never renders half of the change (task 01a20618 stage 2). A
rotation within the open posture sends no posture event; the web
re-evaluates on window `resize` for that.

**The strip never hides with the web's bar; a tap animates once (stage 5, 2026-11-21).**
Two bugs seen on a real closed Duo at e71a56de8, reproduced on the closed
simulator with the fixture's "Web tab mode" (the state sequence
native_tab_bar.js sends when a tab's new LiveView mounts after the 300 ms
destroy grace: the old view's last state with `visible: false` and the OLD
selection, then the new view's state):
- Switching to Chat hid the whole strip. Chat reopens a conversation whose
  composer has focus, so the web sends `visible: false`, and stage 4 hid
  the strip with it. Now the Duo strip follows
  `NativeTabBarState.stripShown`: shown on every page whose web sends
  state, whatever `visible` says. It hides only on a page that sends none
  (sign-in, guest pages; the bridge clears `webSentState`). The standalone
  bar on every other iPhone still follows `shown`. **In a call** (#243,
  `[data-in-call]`) the strip stays too: it is a system region beside the
  content and overlaps none of the call controls, and it is the closed
  Duo's only navigation. The Back stays with it, so the web's own control
  stays hidden.
- A tap began to animate and then snapped. `shouldSelectTab` refused the
  tap and the web's echo set `selectedTab` in code (no animation). Now a
  tap on another tab lets the system select it (one animation), the content
  moves in `didSelectTab`, and `ControllerTabBarHost.pendingKey` holds that
  tab until the web names it: a state naming another tab (the grace hide)
  does not move the selection. If the web never confirms within 2 s its own
  selection is restored. A reselect changes nothing natively.
Measured (fixture DEBUG `selection:` line, calendar then Chat): before,
`programmatic=2 native=0`, strip hidden after Chat; after,
`programmatic=0 native=2`, strip shown, and still shown after a web hide.

**Selected-tab tint on the Duo: decision, stage 5.** The strip keeps
today's selected tint, unchanged from main: `--color-primary` #ad4b07 in
light, about #ff8b36 in dark. The design canvas's palette rule says the
strip carries over today's selected tint, and main's selected tab already
is the brand primary. A neutral selected ink would read the same as the
near-black unselected glyphs, so selection would vanish, and a Duo-only
colour would make the Duo disagree with every other iPhone. The fidelity
clause "not brand orange" rested on a wrong premise about main. Recorded
as a design deviation, with one more: the Inbox tab root keeps its
existing "Back to More", mirrored natively, because that is web behaviour
on main (a regular iPhone shows it on the Inbox root too).

**The strip's selected tint is the web's ink (stage 5 round 2, 2026-11-21).**
The paragraph above records the decision to keep today's tint. Review then
found the Duo strip did not draw the web's ink at all. With web theme
System, light: the web probe (`.bottom-nav [data-native-ink=selected]`) and
the regular iPhone bar were both #8b3b04, but the strip drew #ad4b07, the
asset primary. With web theme Dark and the system light, the probe and the
iPhone bar became #f47721 and the strip stayed #ad4b07. The cause is that
the closed Duo's side strip does not read `UITabBar.tintColor`. It draws
in the tint of the tab bar controller's view, and when that is unset the
view inherits the app's global accent (`ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME:
primary`). `NativeTabBarFactory.paint` now also puts the selected ink on
the shell's view (`strip:`), from `ControllerTabBarHost.repaint`, which is
the same adapted path the iPhone bar uses. Everything inside the shell
inherits that ink, including the native Back. Measured on the closed Duo
simulator with the fixture's light inks, the dominant selected pixel was
#ad4b07 before and #8b3b04 after. Pinned by
`DuoShellTests.testTheStripTakesTheWebsSelectedInkNotTheAssetPrimary`. An
earlier test fed the ink #ad4b07, the same value as the asset, so it could
not tell the two apart. It now feeds #8b3b04.

**A content move ends editing first (stage 5 round 2, 2026-11-21).** On
a physical closed Duo, after a notification deep link and one reply, a
later composer tap showed the keyboard's accessory bar with no keys until
the app was relaunched. The one web view is re-parented between tab slots
on every selection change: a web-driven `selectedTab`, a strip tap, and
recovery. Measured in `DuoShellTests`: with no guard, UIKit resigns the
web view's first responder inside the `selectedTab` setter, after the
selection has already moved and in the middle of the transition. The text
input session is torn down while its view is being moved.

Two approaches were considered:
- Keep the web view in one persistent container and move only that
  container. UIKit owns each tab's view hierarchy and the strip, so a view
  floated over the tab container has to track the selected page's safe
  area, the navigation bar and the strip's reserved region by hand.
- End editing before the move. This was chosen: it is small, and it keeps
  the stage 1 hosting.

Implementation: `DuoShellController.endEditingBeforeMove` resigns whatever
in the content is first responder (`endEditing(true)`, and WebKit blurs the
focused field) while the content is still in its old, on-screen slot. It
runs from:
- the `selectedTab` override's `willSet`;
- `ControllerTabBarHost.tabBarController(_:shouldSelectTab:)`, because the
  system's tap path does not go through the setter;
- `placeContent`, as a backstop;
- `replaceContent`.

No `reloadInputViews` is needed, because nothing is first responder after
the move. The next tap on a field starts a fresh input session in the new
slot. A state that does not move the content (the same tab, a badge, a web
hide) leaves the keyboard alone. Pinned by:
- `testAWebDrivenMoveEndsEditingBeforeTheContentLeavesItsSlot`;
- `testATapOnAnotherTabEndsEditingBeforeTheSystemSelects`;
- `testNoMoveLeavesEditingAlone`.

Measured on the iOS 27.2 Duo simulator, closed (466x678 pt), with the
tab-bar fixture's Nav buttons: the titleless visible navigation bar takes
NO horizontal band. XCUITest reports no navigation bar element, the web
view stays at y 0 to 678 on root and pushed screens, and the item is drawn
in the strip under the vertical status bar (38x38 pt at 399,179). The
system shows the chevron alone, without the title; the label still reaches
VoiceOver. The tabs keep the same frames (396,444 to 396,594) on root and
pushed screens, so there is no reserved placeholder slot. Accessibility
order: the web content, then Back or Close, then the tabs top to bottom.
The web view's trailing edge is 382 pt over the whole height, header row
included, so nothing in the web header sits under the strip.

Neither hosting minimised on scroll. iOS can only minimise a bar that
tracks a scroll view, and neither tracks the web view's. The behaviour is
left at the system default and not asserted. On iOS 17 to 25,
`NativeTabBarMaterial` gives both bar appearances the system default
background (a bar with no tracked scroll view would otherwise use its
transparent scroll-edge look). That is still the stock material.
`NativeTabBarTests` covers both branches. No pre-26 runtime has been
screenshotted.

**Inks and contrast: measured 2026-10-27, task 01a174e8 stage 3.** The
web resolves the two tab inks from the token layer in `app.css`
(`--native-tab-selected`, `--native-tab-unselected`) and sends them as
`#rrggbbaa`; native paints them as `tintColor` and
`unselectedItemTintColor` and never holds a colour of its own. The first
measurement sent the web bar's own inks (`--color-primary`, and `--tab-ink`
= base-content at 55%). The light selected label measured 4.22:1 on its lens
over white, and the unselected ink failed over the opposite backdrop. Under
the design direction's substitution rules the token layer then moved light
selected to `--color-interactive` (dark keeps `--color-primary`) and
unselected to opaque `--color-base-content`. The web bar itself is
unchanged.

`TabBarUITests.testContrastOverBackdrops` loads the fixture with
`?backdrop=white` or `?backdrop=black` (a flat page behind the bar). It
selects each tab with the More dot on, takes XCUIScreen shots, and for each
item frame (`native-tab-<key>`) separates the ink pixels from the glass. It
then composites the sent ink over every glass pixel around the label and
the glyph, and asserts the 5th-percentile WCAG 2.x ratio: label >= 4.5,
glyph >= 3. Everything goes to `contrast.json` in the artifact's `shots/`.
iOS 26 glass draws its own vibrant ink for unselected items when the tint
has alpha. Those cells are then measured with the ink the system drew; with
the opaque base-content ink, drawn and sent agree. Results on the CI iPhone
(iOS 27), after the substitution (run 40434027232; the iPad leg agrees to
within 0.2):

- light over white: selected 5.89 label / 6.17 glyph, unselected 18.3 / 19.4. Passes.
- dark over black: selected 6.73 / 6.90, unselected 12.0 / 13.3. Passes.
- light over black: selected 1.25 / 1.23. FAILS. Unselected 5.10 / 5.39.
- dark over white: selected 1.16 / 1.16, unselected 1.67 / 1.71. FAILS.

The failing cells are glass, not ink. Over the opposite extreme the glass
shifts toward the backdrop: light glass over black reads #636363 under the
lens and #858585 elsewhere, and dark glass over white reads #8f8f8f and
#b9b9b9. Meanwhile the bar's
inks stay pinned to the web's scheme (`overrideUserInterfaceStyle`). No
orange reaches 4.5:1 on that mid grey, so these cells are open, and the
thresholds were not lowered.

Reduce Transparency is measured, not computed: the test switches it on in
Settings, and the fill reads the same over both backdrops (#ffffff and
#fafafa light, #141414 dark). All four combinations pass. Light: selected
6.20 / 6.58 over white and 6.12 / 6.17 over black, unselected 17.8 or
better. Dark: selected 6.41 / 6.41 over white and 7.29 / 7.35 over black,
unselected 14.0 or better. `contrast.json` also keeps the values
computed against `UITabBarAppearance`'s opaque fill (light 7.71 selected,
21 unselected; dark 7.51 and 18.3) for comparison.

At the largest text size (`-UIPreferredContentSizeCategoryName
UICTContentSizeCategoryAccessibilityXXXL`, the category's raw value), the
labels draw in Public Sans 13 (the cap) and the probe's `truncated=none`
holds for all five. A device check of the bar in light and dark follows on
TestFlight.

**CI.** `.github/workflows/ios.yml` runs on GitHub's `xcode-27` macOS image
for pushes to `main` and `task/**` that touch `clients/ios/**`. It runs
`npm ci`, `npx cap sync ios` and `xcodegen generate`, then runs `xcodebuild
test -scheme App` (AppTests + TabBarUITests) twice, as a matrix: on an iPhone
Pro and on a 13-inch iPad Pro simulator, each created on the newest iOS
runtime that has one. On the iPad, `testViewportAgainstTheDesktopBreakpoint`
asserts the web view is at least 1024px wide, so the web's desktop rail
shows and the hook keeps the native bar hidden. The xcresult, the summaries, the
PNGs and the generated `project.pbxproj` are uploaded as the run's artifact.
It is unsigned (`CODE_SIGNING_ALLOWED=NO`, placeholder
`AppIdentifierPrefix`), so these tests need a real Keychain access group or
the team prefix and are skipped there. Run them on the mac host:

- `KeychainTokenStoreTests`: `testAccessGroupIsTheTeamPrefixedSharedGroup`,
  `testOneSessionPerHost`, `testStoringATokenWritesNothingToTheAppGroupDefaults`
- `InstallSessionTests`: `testHandoffOnAnotherHostIsRefused`,
  `testRevokedBearerFallsBackToSignInAndIsRemoved`,
  `testSignOutDeletesTheDeviceThenTheSessionAndForgetsTheBearer`,
  `testSignOutForgetsTheBearerEvenWhenTheServerFails`,
  `testStoredBearerLoadsTheHandoffWithoutTheAuthSession`
- `PushRelayTests`: `testNativeSignOutForgetsThePushKey`,
  `testOneKeyPerHostInTheSharedKeychainAndSignOutDeletesIt`

**The application-state channel lag, detection only (task 01a27fa2).**
XCUIApplication gets the app's PID and state only from testmanagerd's pushed
state snapshots, and XCTest waits a fixed 60 s for them. In about 1.6% of CI
jobs that push stream stalls for 46-117 s and a UI test fails with the app up.
The "XCUITest app-state channel lag" step in `ios.yml` prints one line per job
from `scripts/xctest-channel-lag.sh`, whose fixtures
`scripts/xctest-channel-lag-test.sh` checks before the build:
`xctest-channel: runner_state_lag_s first_app_pid_lag_s first_pid_wait_timed_out max_app_pid_lag_s runner_state_src`.
`runner_state_lag_s` is the delay to the first pushed snapshot after the
runner starts its tests; `first_app_pid_lag_s` is the delay from xcodebuild's
first launch of the app to the snapshot carrying that PID, and
`max_app_pid_lag_s` the largest such delay over every launch in the session.
`runner_state_src` says where `runner_state_lag_s` came from: `runner` (the
runner's own snapshot), `app` (no runner snapshot was pushed, so it falls back
to `first_app_pid_lag_s`) or `none`. A value that cannot be computed prints as
`na`. `first_pid_wait_timed_out=1` marks the 60 s "does not have a process ID"
failure of the session's first launch. The step also repeats the
`fixture-launch:` lines from `app-tests.log` and saves the testmanagerd,
runningboardd and diagnosticd unified log as `xctest-channel.log`. The stall
itself is NOT fixed: research ticket 01a288f8-64e1-7000-af89-7075d1c80927
tracks its root cause.

`project.yml` sets `settingPresets: none`, so CI's Homebrew xcodegen and the
mac host's preset-less one generate the same project.

## TestFlight (mac-host only)

```bash
clients/ios/scripts/testflight.sh                 # archive, upload, What to Test, group
clients/ios/scripts/testflight.sh --archive-only
```

Adapted from cloudplay's `apple-tv/scripts/` (archive, altool upload, notes).
The script unlocks the keychain, regenerates the xcodeproj, increments
`~/.config/suite-ios-build/buildnumber` (CFBundleVersion; the marketing
version stays at project.yml's `1.0`), archives to
`~/Dev/build/suite-ios/Suite-<n>.xcarchive`, and exports with
`ExportOptions.plist` (`app-store-connect`, destination `upload`, so the export
IS the upload). Archive and export authenticate with the ASC API key in
`~/.config/suite-ios-build/asc.env` (mode 600, names only:
`ASC_API_KEY_ID`, `ASC_API_ISSUER`; the key is
`~/private_keys/AuthKey_<id>.p8`). mac-host has no Apple Distribution certificate,
so distribution signing is cloud-managed and `-allowProvisioningUpdates`
registers the App, share and widgets bundle IDs with Push Notifications and App
Groups. That needs an Admin-role key and an in-effect Program License
Agreement.

`set_testflight_notes.py` then waits (up to 30 min) for the build to finish
processing, sets the en-US What to Test from `WHATSNEW.md`'s top `## v<version>`
section, and adds the build to the internal group `Burrow internal` (created if
missing). It needs `/usr/bin/python3` (pyjwt); Homebrew's python3 lacks it.
`--check <version>` validates WHATSNEW.md offline; the build runs it before
spending a build number.

**Measured 2026-10-05 on mac-host:** archive fails on every target with
`PLA Update available: You currently don't have access to this membership
resource. To resolve this issue, your team's Account Holder, the product owner,
must agree to the latest Program License Agreement.`, followed by
`Provisioning profile "iOS Team Provisioning Profile: *" doesn't include the
App Groups capability` (and Push Notifications on App). The ASC API returns 403
`FORBIDDEN.REQUIRED_AGREEMENTS_MISSING_OR_EXPIRED` on `/v1/apps` and
`/v1/bundleIds`. Nothing reached Apple; the counter was reset to 0.

## Export compliance

`ITSAppUsesNonExemptEncryption` is `false` in `ios/App/App/Info.plist`. The
reasoning, recorded by task 01a1934d stage 1 (the attestation itself belongs to
the account holder, in App Store Connect):

- **TLS through the OS.** Every request to a Burrow server, from the app, the
  web view and the extensions, goes through `URLSession` or `WKWebView`, so the
  TLS is Apple's.
- **DTLS-SRTP inside LiveKit's WebRTC.** Meeting and call media is encrypted by
  the WebRTC build bundled with the LiveKit SDK (`webrtc-xcframework`), not by
  the OS. It is the standard DTLS-SRTP of the WebRTC specification, used only to
  protect the call, and is mass-market.
- **CryptoKit HPKE for sealed push previews.** `Shared/PushSeal.swift` opens a
  push preview with HPKE (RFC 9180; X25519, HKDF-SHA256, AES-128-GCM) through
  CryptoKit, which is the OS's crypto. SHA-256 elsewhere is hashing only
  (PKCE, cache keys, model checksums).

All of it is standard, published algorithms; none is proprietary. The one
part that is not the OS's own crypto is WebRTC's DTLS-SRTP, so in App Store
Connect's encryption questions the accurate answer is "standard encryption
algorithms in addition to the encryption within Apple's operating system", and
distribution in France needs Apple's French encryption declaration.

## Privacy manifests

Each bundle carries a `PrivacyInfo.xcprivacy` next to its sources (`App/`,
`../ShareExtension/`, `../BurrowWidgets/`, `../NotificationService/`), picked
up as a resource by XcodeGen. A target declares the required-reason APIs its
own compiled sources call, which includes `../Shared` (all four) and
`../Intents` (App, widgets, notifications): UserDefaults `CA92.1` and `1C8F.1`
(the App Group suite), file timestamp `C617.1` and `3B52.1` (`attributesOfItem`
on a shared file), and, in the App only, system boot time `35F9.1`
(`App/WebLoadTrace.swift`). The App manifest's `NSPrivacyCollectedDataTypes`
is the list the App Store privacy labels copy. `PrivacyManifestTests` in
`AppTests` pins all of it; add a reason code there when a new call lands.

## Colour slots

Named colour assets only (Any + Dark); no hex or RGB literal in Swift.
Values are the Burrow palette (project page `design/burrow-redesign.md`: dark
decided 2026-10-03, light step 2026-10-05), the same values Android uses.
`scripts/generate_assets.py` holds the sRGB values.

| Slot | Burrow token | Light | Dark |
| --- | --- | --- | --- |
| `primary` | orange (primary actions only) | #AD4B07 | #F47721 |
| `onPrimary` | label on a filled accent | #FBFAF9 | #202124 |
| `accent` | follows primary | #AD4B07 | #F47721 |
| `info` | info (teal-cyan): the live widget count ONLY | #0E7382 | #22D3EE |
| `onInfo` | label on info | #FBFAF9 | #202124 |
| `surface` | surface / base-100 | #FBFAF9 | #191B20 |
| `surfaceMuted` | ground / base-200 | #F6F4F1 | #111214 |
| `onSurface` | ink / base-content | #221F1B | #EEEFF1 |
| `muted` | muted text | #635B53 | #A9ABB2 |
| `border` | edge | #D9D3C9 | #383B42 |
| `destructive` | error, unchanged | #F1383E | #F1383E |
| tab bar selected ink (not an asset; sent by the web in `tabBarState.ink`) | `--native-tab-selected`: `--color-interactive` light, `--color-primary` dark | #8B3B04 | #F47721 |
| tab bar unselected ink (same) | `--native-tab-unselected`: `--color-base-content`, opaque | #000000 | #EEEFF1 |

Cyan still means live: the count slab and the approvals widget's header
count fill with `info` only when `slabState` is `.live`. Approve is the only
`primary` colour in a widget row. The web app's `app.css` on `origin/main`
is still cyan primary; the native slots follow the Burrow palette, as
Android's do.
Contrast ratios are WCAG 2.x relative luminance, computed from the sRGB values.

The icon is the Burrow arch: cream on an orange gradient (Any), orange on
charcoal (Dark), white on black (Tinted), committed as finished art. The launch
screen is the `surface` colour with the arch in its orange gradient, cut from
those icons by `generate_assets.py` (no cyan). Type is Public Sans (OFL, bundled), scaled with Dynamic Type via
`relativeTo:`. Appearance follows the system (canvas Q8).

## Login

**The web view does NOT sign in by itself.** pocket-id is passkey-first, and a
WKWebView inside a third-party app cannot complete WebAuthn for a relying party
the app has no associated domain for.

**Measured 2026-10-04** on mac-host, iPhone 17 simulator (iOS 26.3), Debug build
with `-BurrowLoginProbe burrow.example.com` (loads `/auth/login` with no
navigation policy), driven by `EvidenceUITests.test2LoginProbe`:

1. `/auth/login` redirected to pocket-id, and its "Sign in to Burrow" page
   rendered in the WKWebView ("Do you want to sign in to Burrow with your <install>
   account?", Sign in / Cancel / Sign in with login code).
2. Tapping **Sign in** produced no passkey sheet. Within 8 s pocket-id showed
   **"The operation was not allowed or timed out."** with a Try again button,
   which is WebAuthn's `NotAllowedError`. No system alert appeared.

Only the simulator was measured, not a device. The "Sign in with login code"
path was not tried.

So the shell signs in natively:

1. `ASWebAuthenticationSession` opens
   `https://<host>/auth/login?app_challenge=<S256>` with callback scheme
   `burrow` (Safari's cookie jar, where passkeys work);
2. the server redirects to `burrow://auth/callback?code=...`;
3. `POST /api/app/session` with `code`, `code_verifier`, `app_install_id`,
   `device_name` returns `{token, handoff_url}`;
4. the bearer goes to the Keychain (service `com.kobo-ai.burrow.session`,
   account = host, access group = the App Group) and the web view loads
   `handoff_url` as returned (`GET /auth/app/handoff?code=...`).

A main-frame load of the install's own `/auth/login` (the web app asking for a
sign-in) is cancelled by `NavigationPolicy` and runs the native flow instead.

**Opening again.** WKWebView drops the session cookie with the app process, so
every cold start asks `POST /api/app/handoff` with the bearer for a new one-time
URL. ONLY a 401 forgets the bearer and signs in. Anything else (offline, a
timeout after 15 s, a 5xx, an error answer to the one-time URL) keeps it:
`InstallOpener` asks again after 1, 2, 4, 8, 15 and then every 30 s, at once
when the app comes back to the front, and shows "Can't reach ..." from the
second failure on. It asks for the same page each time, a notification's too,
and after a lost cookie for the page that was showing.

**Emailed code, end to end.** On an install with the bundled sign-in service
the sheet's `/auth/login?app_challenge=` shows the emailed-code page; the
person asks for a code, reads it in Mail and submits it, and
`POST /auth/email/complete` signs them in with the identity provider, which
returns to `GET /auth/oidc/callback`. Because the session still holds the app
challenge, that callback answers 302 to `burrow://auth/callback`, the sheet
closes by itself, and steps 3 and 4 above follow (`GET /auth/app/handoff`).
The session cookie lives only as long as the sheet's browser, so while the
person is in Mail the system can reclaim it and take the challenge and the
CSRF token with it; the code submit then failed with a 403 whose way forward
was a plain web sign-in inside the sheet, and the app stayed signed out. Since
task 01a29473 every form on that page carries the challenge in a hidden
`app_challenge` field, its "use another sign-in option" link goes to
`/auth/login?app_challenge=`, and a stale-form 403 that carries a challenge
shows "This sign-in page expired" with a link back to the same place, so the
person asks for a new code and the sheet still ends at `burrow://`.

Never logged anywhere: the APNs device token, the bearer, login codes, the
PKCE verifier.

## Push

`SuiteNative.enablePush()` asks for permission, registers with APNs and POSTs
`/api/app/devices` (`environment` = `sandbox` for Debug, `production` for
Release, matching the `aps-environment` entitlement). It resolves
`{registered: true}` ONLY when that POST succeeded; `push_subscribe.js` reports
granted only on that.

Categories: `SUITE_MENTION` / `BURROW_MENTION` (text-input Reply + Open),
`SUITE_OPEN` / `BURROW_OPEN` (Open) and `SUITE_RING_WAITING` /
`BURROW_RING_WAITING` (no actions; the in-call invite banner). Both sets are
registered; the app reports `push_category_scheme: "burrow"` when it registers
its device, and the server sends SUITE_* to any device that did not.
Reply posts `/api/app/spaces/:space_id/messages` with `reply_to`, using the
bearer for the payload's `install_host`, without foregrounding. Open and a tap
switch to `install_host` and load `url` (a URL on any other host falls back to
the install root).

Simulator push:

```bash
xcrun simctl push <device> com.kobo-ai.burrow payload.apns
```

## Install picker

No built-in installs: add yours by URL (a list made only of the old
built-in hosts is cleared once). Add probes `/health` and `/manifest.json`; swipe to remove.
Switch install is the long-press Home Screen quick action (canvas Q7).

## Shared Keychain

The bearer for each install lives in ONE Keychain item: service
`com.kobo-ai.burrow.session`, account = install host, access group
`$(AppIdentifierPrefix)com.kobo-ai.burrow.shared` (each target's
`keychain-access-groups` entitlement, passed to Swift through the
`BurrowKeychainAccessGroup` Info.plist key). Never UserDefaults, never the App
Group container, never logged. `BurrowAPIClient.authorizedRequest` is the only
place a bearer is attached, looked up by the host the request is built for;
a host with no token fails before any request exists.

## Share sheet

Activation: one image, one file, one web URL, or text. The sheet uses the
install selected in the app and its Keychain bearer, never web-view cookies.
Two paths, chosen from the server's `GET /api/app/upload_config`
(`max_upload_bytes`, `max_upload_label`, `chunk_bytes`,
`multipart_max_bytes`); the client holds no per-file limit of its own
(task 01a120be):

- **Multipart body at or under `multipart_max_bytes` (8_000_000):** today's
  `POST /api/app/spaces/:id/messages` multipart, body written to a temp file
  and uploaded from it. The threshold is the WHOLE request body (Plug's
  multipart `:length`), so routing measures the body, not just the file.
- **Larger, up to `max_upload_bytes` (1 GB by default, per install):**
  `POST /api/app/spaces/:id/uploads` reserves the file (the message text and
  agent ride along). While the sheet is still in the foreground,
  `BackgroundUploader` cuts the file into one slice file per `chunk_bytes`
  chunk in the App Group and queues an `uploadTask(with:fromFile:)` PATCH for
  EVERY chunk at once (`Upload-Offset = i * chunk_bytes`, exactly
  `min(chunk_bytes, total - offset)` bytes) on a background URLSession shared
  with the App Group; the server accepts aligned chunks out of order. Tasks
  created later by a suspended, relaunched app are rate-limited by iOS (the
  review saw gaps of 70 s doubling to 962 s, past the server's 900 s
  reservation TTL), so nothing waits on that. A slice is deleted on its 2xx;
  only a chunk whose task failed is re-created. After a relaunch the app
  rebuilds which chunks have live tasks from the session's task list, HEADs
  for the contiguous offset and queues only missing chunks at or past it.
  The server posts the message on the PATCH that completes coverage (200),
  and the device shows "Sent to #<space>"; if every chunk is acknowledged but
  that 200 was lost, a zero-length PATCH at `total` fetches it. A 404 or 410 (reservation
  expired) cancels the rest and shows "Couldn't send <file> to #<space>: the
  upload expired after the connection was lost too long. Share it again.";
  any other terminal failure also notifies.
- **Over `max_upload_bytes`:** refused before any byte moves, with the
  server's label: "<name> is 1.2 GB. This Burrow accepts files up to 1 GB."
  Sizes everywhere use one decimal rule (`ByteLabel`): 1 MB = 1_000_000 bytes.

Against a server without `upload_config`, only the multipart path exists and
its 8_000_000 cap applies. HEIC photos are re-encoded as JPEG. States and copy
follow canvases 01a10887 and 01a120be-f336.

## Widgets

`GET /api/app/counts`, 15-minute timeline, plus the app refreshing the App
Group counts and calling `WidgetCenter.shared.reloadAllTimelines()` on every
foreground. `slabState(count:fetchedAt:now:signedIn:)`: info fill ONLY for
`.live`; zero and stale (older than 30 minutes, measured on the device clock)
use `surfaceMuted`. Each timeline carries a second entry at the stale
boundary, so a widget that cannot refresh still loses its cyan on time. Deep
links `burrow://open?host=<host>&path=/inbox|/tasks` (allow-listed paths)
open in BurrowBridgeViewController. StaticConfiguration only, SF Pro Heavy
numeral, no bundled font in the widget.

## History: the Burrow rename

Before stage 6 (task 01a10882) the app shipped under an earlier
reverse-domain bundle ID (with `.share` and `.widgets` extensions), a matching
App Group and Keychain group, and URL scheme `suiteapp://`. All of them became `com.kobo-ai.burrow` / `burrow://`, on the
server too (AuthController's hard-coded app callback). Nothing migrates
Keychain items or App Group data from the old IDs: sign in again.
