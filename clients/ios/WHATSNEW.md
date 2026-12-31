# Burrow iOS: TestFlight "What to Test"

The top `## v<version>` section is sent as the build's "What to Test" by
`scripts/set_testflight_notes.py`. It must match project.yml's
MARKETING_VERSION, and it is capped at 4000 characters.

## v1.5: theme and call fixes
New in this build:
- The clock area, the app's own screens and the side strip on an unfolded iPhone Duo now follow the light or dark theme you chose in Burrow, even when the iPhone uses the other one.
- After "Open full meeting" or "Open chat" in a call, leaving Burrow and coming back while the call's page is open no longer brings the full-screen call view back on top of it.

Please try:
1. On an unfolded iPhone Duo, set Burrow to dark and the iPhone to light. The side strip, its clock and its Close button should be dark and readable. Then try it the other way round.
2. Close Burrow completely, switch the iPhone between light and dark, and open Burrow again. It should start in the theme you chose in Burrow.
3. In a call, tap "Open full meeting", go to the Home Screen, wait a few seconds and return to Burrow. You should still see the meeting page, and the call should keep its audio.
4. Do the same from a one-to-one call with "Open chat".
Tell us your iPhone model and iOS version if something looks wrong.

## v1.4: signing in by emailed code
New in this build:
- On the page where you enter your emailed code, "Use another sign-in option" now opens the sign-in sheet, so you can pick another way in instead of being stuck on the code page.
- After you sign out and back in, calls to this iPhone ring again.
- Signing in with an emailed code now finishes in the app. You land in your Burrow signed in, not just signed in on the web page inside the sign-in sheet.
- The sign-in and code pages scroll on short screens (a folded phone, or with the keyboard up), so you can always reach the code field and the Continue button.
- If the sign-in sheet loses its place, for example after you switch to Mail for the code, you get a "This sign-in page expired" page with a "Start sign-in again" button instead of a dead end.

Please try:
1. If the emailed-code page opens inside the app (from a link in chat, for example), tap "Use another sign-in option". The sign-in sheet should open, and you should stay in Burrow.
2. Sign in, then have someone call you from a direct message. Your iPhone should ring.
3. Sign in to a hosted install with an emailed code using the normal sign-in button. The app should open signed in.
4. Do it again, but switch to Mail to fetch the code and leave the app in the background for more than 40 seconds before entering it. You should still end up signed in to the app.

## v1.4: Pocket TTS reads replies on this iPhone
New in this build:
- Reply voice can now be Pocket TTS, a natural-sounding voice that runs entirely on this iPhone. It is offered on iPhones with iOS 27 and enough memory; on others the list is unchanged.
- The first time you pick it, the iPhone downloads about 437 MB, once, with the progress shown under Reply voice ("Downloading Pocket TTS · N%"). Wi-Fi is best. Until it finishes, your usual system voice reads the replies, so nothing goes quiet.
- The reply is read sentence by sentence, so speech starts as soon as the first sentence is ready rather than after the whole reply.
- Twenty Pocket TTS voices to choose from, listed as "Pocket TTS (Name)". Marius comes with the first download; each other voice downloads (about 4 to 8 MB) when you pick it, and your system voice reads until it is ready.
- Pressing the mic stops the reply at once, and taking your AirPods out pauses it instead of moving it to the loudspeaker, just as before.
- If a podcast or music is playing, it pauses or dips while you talk or a reply plays, and carries on afterwards.
- In a call with one person from a direct message, the button under the call reads "Open chat" and opens your conversation with them, instead of a page that said the meeting was not found. The call keeps its audio while you read and type.
- Pocket TTS by Kyutai · CC BY 4.0. Voices Alba (Alba MacKenna) and Anna, Vera, Fantine, Charles, Paul, Eponine, Azelma, George, Mary, Jane, Michael and Eve (VCTK corpus, CSTR, University of Edinburgh) are CC BY 4.0; the others are CC0.

Please try:
1. Open the Voice tab, pick Pocket TTS under Reply voice, and ask the agent something straight away. The reply should be read by your system voice while the percentage rises.
2. When the download finishes, ask again. The reply should now be read by Pocket TTS, without picking it again, and still after you close and reopen the app.
3. Ask for a longer answer (four to six sentences). Speech should begin after the first sentence, not after the whole reply.
4. While Pocket TTS is speaking, press the mic and start talking. Speech should stop at once and not continue later.
5. With AirPods in, take them out while it speaks. It should pause, not move to the loudspeaker.
6. Pick another Pocket TTS voice and ask again. The first reply may be read by your system voice while it downloads; the next should be in the new voice.
7. Start a podcast, switch to Burrow and tap the mic. The podcast should pause, your turn should stay open, and the podcast should resume after the reply.
Tell us your iPhone model, your iOS version, and how Pocket TTS sounds next to the system voice.

## v1.3: talk to an agent on this iPhone
New in this build:
- On an iPhone that supports on-device speech, the Voice tab now listens on the phone itself. Your words appear as you speak, are sent to the agent as an ordinary message when you let go, and the agent's answer is read aloud in the phone's own voice.
- Other phones, older iOS versions and the web keep the Voice tab you already know. Nothing is hidden.
- This only works once your install has the matching web update. Until then the Voice tab behaves as before.

Please try:
1. Hold the mic, speak, and let go. Watch the words grow while you speak, then "Sending", then your message settles and the agent answers out loud.
2. Tap the mic once, speak, and tap again to send.
3. Hold the mic and slide your finger off it. Nothing should be sent.
4. While the agent is speaking, press the mic. The speech should stop at once.
5. Turn on airplane mode, hold the mic and speak. The words should still appear; sending should show "Not sent" with Retry. Turn airplane mode off and tap Retry: the message is sent once.
6. With AirPods in, take them out while the agent is speaking. Speech should pause, not move to the loudspeaker.
7. Leave the Voice tab, lock the phone, or switch apps while holding the mic or while the agent speaks. The orange microphone dot at the top of the screen should go away each time.
Tell us your iPhone model and iOS version, and whether iOS asked for speech recognition permission.

## v1.2: Siri Ask and the "which one?" check
New in this build:
- Siri Ask now reaches the agent. Say "Ask Burrow" or "Ask Dalton in Burrow", then say your question when Siri asks for it. Siri reads back a short spoken reply instead of a long text answer.
- When you send a message with Siri and a person with the same name exists on another of your installs, Siri now asks which one you mean, every time.

Please try:
1. Say "Ask <agent> in Burrow", answer with a question, and check that the agent gets it and Siri reads a short reply.
2. If you are signed in to two installs that both have someone with the same name, say "Message <name> in Burrow" and check that Siri asks which one.

## v1.2: iPhone Duo and call controls
New in this build:
- iPhone Duo: with the phone closed, the tab bar and Back/Close move into the side strip; unfolded, More opens as a page.
- In a call, the tab bar no longer covers the camera controls.
- Fixed: the keyboard could fail to appear after switching chats.

## v1.2: voice tab microphone fix
New in this build: the app now records every microphone permission request and releases the phone's audio when a call ends. Together with the web update already on your install, the Voice tab can no longer fail silently. If it can't get the microphone, it says "Couldn't start the microphone. Hold to try again."

Please try:
1. Open the Voice tab, hold the button and speak. Tell us whether it works, or the exact line it shows if it doesn't.
2. Join a meeting or call, hang up, then use the Voice tab again. The microphone should still work.
3. Play music or a video, then use the Voice tab. Audio should come back afterwards.

Also in this build: the rebuilt Calendar with a four-item phone tab bar, links to your own install stay inside the app, fixes for the tab bar sometimes disappearing, and recovery when the app hangs on load.

## v1.2: native tab bar
New in this build: the tabs at the bottom of the app (Chat, Voice, Tasks, Meetings, More) are now the system's own tab bar, so on iOS 26 and later they are drawn in Liquid Glass and feel like the rest of the phone. The tabs still come from your install: the app only draws them.

Please try:
1. Move between Chat, Voice, Tasks and Meetings. The selected tab should follow the page, and the bar should not blink when you switch.
2. Scroll down a long list and tap the tab you are on: the page scrolls back to the top. Tap it again at the top: it goes back to that tab's first page.
3. Tap More: the More sheet opens and closes. When something under More is unread, More shows a red dot.
4. Start typing a message, open a picture full screen, or join a call: the bar slides away, and comes back when you are done. A sheet other than More also hides it.
5. Light and dark mode both.
6. On an iPad held so the app is wide (a 13-inch iPad, or any iPad in landscape), the app shows its sidebar instead and the bottom bar stays hidden.

Also in this build: the tab bar now looks like the rest of the app. It keeps Apple's glass, but the icons are the app's own, the labels are in the app's typeface, and the tabs use the app's colours: a deeper orange for the selected tab in light mode, the app's orange in dark mode, and full-strength text for the others. Labels grow with larger text sizes up to a cap. Past it, press and hold a tab to see its name.

7. Check the bar in light and dark mode over a light page and a dark page (a photo works well), and with Settings > Accessibility > Display & Text Size > Reduce Transparency on. Tell us if a tab's icon or name is hard to read. On a page whose brightness is the opposite of the app's mode, the selected orange tab is known to be faint.
8. Set the largest text size and check that no tab name is cut off.

Known gaps: the bar needs the matching web update on your install. An install that does not have it yet keeps the old bottom bar inside the page, which still works.

## v1.2
New in build 9: meetings show when you are talking. On the call screen, your own "You" row now lights up while you speak and are not muted. Your voice always reached the others; only the indicator was missing. The meeting page inside the app can now mute and unmute the call: tap its mic and it shows the call's confirmed state. Camera and screen share are not in the app yet, so the page reads "Audio only in the app".

Please try: join a meeting with someone on a computer, talk, and check that your "You" row lights up. Open the full meeting and mute and unmute from the page, then from Control Centre, and check the button follows. (The page side arrives with the next web update. Until it does, mute from the call screen.)

New in build 8: Siri messaging. Say "Message <name> saying ..." and Siri sends it from Burrow after one confirmation. Messages to agents are sent and done: Siri does not wait, and the agent's reply arrives as a notification. If the same name exists on two of your installs, Siri asks which one. "Ask <agent>" still waits and reads the answer.

New in build 7:
1. One app, many installs. Burrow now gets notifications from every install you are signed in to. Each notification names its install, and unread counts are kept per install (the app icon badge adds them up). Tap a notification from another install and Burrow switches to it.
2. Pictures on notifications. Notifications show the agent's or person's picture, or their initial if they have none.
3. Add your install. Burrow no longer comes with built-in installs: a new user starts on Add your install and types their own address. If you already use Burrow, your saved installs and sign-ins are kept.
4. In the install switcher, an install that is down shows "Could not update" instead of an old count.
5. Large files. Share sheet uploads now take files up to 1 GB, uploaded in the background.

Please try:
1. Sign in to two installs, have someone mention you on each, and check each notification names the right install and shows the sender's picture.
2. Check the unread badge per install in the switcher, and that reading the messages clears it.
3. Share a large video (over 8 MB) to a space from Photos.

Also in v1.2: native meetings. Joining a meeting runs it as a real phone call: audio keeps going when you leave the app or lock the phone, the Lock Screen and AirPods control it, and it shows in the phone app's Recents. If someone invites you while their meeting is live, or a meeting you were invited to starts, your phone rings like a call. A second invite during a call shows a banner with Not now and Switch. "Start a meeting in Burrow" (Siri and Shortcuts) starts the call natively.

Known gaps in this build:
- Video works in Open full meeting: you can turn your camera on, and you see others' video and screen shares there. The native call screen itself stays audio only, and your camera turns off when you leave the app (tap Camera again when you come back). Not yet: sharing your own screen from the app, and live captions.
- iPad: Burrow asks for Local Network access only to reach a server on your own network; for internet servers you can decline it.
- Not built: PushToTalk, a custom ringtone, native game streaming, Apple Watch.

## v1.2, builds up to 6
Meetings are now native. Joining a meeting from Burrow runs it as a real phone call: audio keeps going when you leave the app or lock the phone, the Lock Screen and AirPods control it, and a call shows in the phone app's Recents. If someone invites you while their meeting is live, or a meeting you were invited to starts, your phone rings like a call.

Please try:
1. Join natively. Open a meeting in Burrow and join. You get Burrow's own call screen (dark): agents first, then people; a cyan ring shows who is speaking. Mute, Audio and Leave are at the bottom.
2. Background and lock. During a call, go to the Home Screen, then lock the phone. You should keep hearing everyone, and the Lock Screen shows the call controls. Tap the Burrow button there to come back.
3. Open full meeting. On the call screen, tap Open full meeting: the web meeting page opens and the call keeps its audio (you should not hear anyone twice).
4. Ringing. Ask someone to invite you to a meeting that is live right now (meeting page, Invite). Your phone rings with "{Name} in {Meeting}". Answer joins you; Decline tells them you declined; leaving it 30 seconds counts as missed. A scheduled meeting you are invited to rings everyone invited when it starts, except whoever started it. A meeting nobody was invited to rings nobody (members still get the usual notification).
5. A second invite during a call. While you are in a call, have someone invite you to another live meeting: instead of ringing, a banner says "Invites you to join" with Not now and Switch. Switch leaves this call and joins the other.
6. Siri and Shortcuts. "Start a meeting in Burrow" now starts the call natively.

Known gaps in this build:
- Native calls are audio only. There is no video, no screen share and no live captions in the native call, and Open full meeting does not add them (it keeps chat and canvases). Native video, screen-share viewing, camera and captions are a follow-up.
- iPad: Burrow asks for Local Network access only to reach a server on your own network (LAN); for burrow.example.com and other internet servers you can decline it.
- PushToTalk (walkie-talkie style talk) is not built; it is a separate follow-up.
- No custom ringtone or call-screen icon yet; the system defaults are used.
- Not built: native game streaming, Apple Watch.
- Share uploads are capped at 8 MB per file; larger files fail.

## v1.1
Burrow now works with Siri, Shortcuts, Spotlight and Control Center, the My approvals widget can approve, and Burrow runs natively on iPad. The app is recoloured to the Burrow palette: orange for actions, cyan only for a live count.

Fixed: the app crashed when joining a meeting. Burrow now asks for the microphone the first time you join one.

Please try:
1. Siri. Say "What's waiting for me in Burrow". Siri reads your approvals and tasks and shows up to three. "Approve a plan in Burrow" always asks you to confirm and needs the phone unlocked; saying no sends nothing.
2. Ask an agent. "Ask an agent in Burrow", pick an agent and ask a question. If the agent answers within about 20 seconds Siri reads the reply; otherwise Burrow tells you it will notify you.
3. Shortcuts. In the Shortcuts app, find Burrow's actions: What's Waiting, My Approvals, Ask an Agent, Send Message, Start Meeting, My Tasks, Approve Plan. Send Message asks before it sends.
4. Spotlight. Search for a space, task, meeting or agent by name; tapping a result opens it in Burrow. Sign out of an install and check its results disappear.
5. Approvals widget. Add My approvals at medium or large size (extra-large on iPad). Tap Approve: the row asks "Approve {title}?". Tap Confirm within 8 seconds to approve, or wait and it goes back. Reject opens the task so you can write a note. Long-press the widget to pick which install it shows.
6. Control Center (iOS 18). Add Burrow's What's waiting and Start meeting controls.
7. iPad. The install picker and share sheet are centred sheets; rotate, use Split View and Slide Over, and check nothing is cut off.

Known gaps in this build:
- Meetings run in the web view only. Meeting audio stops when the app is backgrounded or the phone is locked; there is no CallKit or ringing.
- Not built: native meetings, native game streaming, Apple Watch.
- Share uploads are capped at 8 MB per file; larger files fail.

## v1.0
First internal build of Burrow, the Suite iPhone app: the Suite web app in a native shell, with native push, a share sheet and widgets.

Please try:
1. Pick an install. The first screen lists the built-in installs. Pick yours and check the choice is remembered after quitting the app.
2. Log in. Sign-in opens in a system sheet (passkey or password), then returns you to Burrow already signed in.
3. Mention push. Have someone @-mention you, then lock the phone. Long-press the notification: Reply should post your answer without opening the app, and Open should land on that message.
4. Review and plan push. A review request or a plan awaiting you should arrive as a notification whose Open lands on it.
5. Share to Burrow. From Photos, Files, Safari or Notes, share a photo, a PDF, a link or some text to Burrow, pick a space, and send. Check it appears in that space.
6. Widgets. Add My approvals and My tasks to the home screen, and the small widgets to the lock screen. Counts should match Suite and tapping should open the right page.

Known gaps in this build:
- Meetings run in the web view only. Meeting audio stops when the app is backgrounded or the phone is locked; there is no CallKit or ringing.
- Not built: native meetings, native game streaming, Apple Watch.
- Share uploads are capped at 8 MB per file; larger files fail.
