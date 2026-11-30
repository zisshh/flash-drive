# 11 — Menu bar managers (Bartender) and how FlashDrive builds its menu bar item

Researched 2026-11-28 from public sources only. No app code was changed and no app was built or launched. Bartender
was not started, quit or scripted, and none of its local files were read. The owner's report is the only local
observation: with Bartender 7.0.1 on macOS 27.0, the FlashDrive item works while Bartender is quit and can't be used
while Bartender runs. That build was the ad-hoc-signed Debug bundle, started from Terminal out of `build/DerivedData`.

Every claim carries a label:
- **DOCUMENTED**: Apple's or Bartender's own pages, or the source code of an open-source project.
- **REPORTED**: issue reports, pull-request write-ups or forum posts.
- **INFERENCE**: our own reasoning.

Several of the most specific macOS 27 reports are GitHub pull requests that say they were written with AI coding
agents. Ice PR #995 and the voicelayer PR are two. Their measurements are precise, but nobody has reviewed them, and
§2 marks them that way. Bartender is closed source, so nothing about how it works inside is DOCUMENTED beyond its
release notes.

## 1. Summary in plain words

- **macOS 27 changed the menu bar underneath every menu bar manager.**
  - All status items are now drawn by one system process, `MenuBarAgent`, instead of one small window per item.
  - Managers can no longer slide items off screen. Bartender 7 hides a whole app through a system "visibility
    restriction" with an allow-list.
  - To use a hidden item, Bartender shows it for a moment and replays a click on it.
- **Three things in how FlashDrive is built or run each fit "works with Bartender quit, unusable inside it".**
  1. **Where the app runs from.** Three independent sources report that while a manager hides anything on macOS 27,
     the system withdraws status items of apps not run from `/Applications` (one source says: not Developer ID
     signed). The items come back when the manager quits. The owner's trial build ran from `build/DerivedData`.
     **This is the cheapest thing to rule out, and it should be ruled out before any code is written.**
  2. **The window style of `MenuBarExtra`.**
     - On macOS 27.0 to 27.2, a `.menuBarExtraStyle(.window)` item opens only from a real mouse click that the system
       itself turns into an "expanded interface session".
     - An accessibility press, `performClick` and synthetic clicks all report success and open nothing. The same tests
       open a `.menu`-style extra and an AppKit `NSStatusItem` with an `NSPopover` every time.
     - That is exactly the kind of click a manager sends. The press case is reported fixed in the macOS 27.3 beta.
  3. **Identity.** `MenuBarExtra` gives its item no accessibility identifier. One report says Bartender 7 then can't
     index, move or click the item.
- **What is reported to work.** An app that owns its item: an AppKit `NSStatusItem` with a stable autosave name and
  a constant accessibility identifier and title. It shows its own panel under the item, takes part in macOS 27's
  expanded interface sessions, and runs from `/Applications`. One app is reported to work under Bartender 7 on
  macOS 27 that way.
- **Ranking of the four ways to build the item** (§4). How likely each is to work under Bartender comes first, then
  size and risk:
  1. **(d)** `NSStatusItem` plus our own panel under the item.
  2. **(b)** `NSStatusItem` plus an `NSPopover`.
  3. **(c)** `NSStatusItem` plus an `NSMenu` with one custom view.
  4. **(a)** `MenuBarExtra` in `.menu` style.
- **What we would do:**
  - **Step 0, no code:** copy the Debug app into `/Applications`, quit the trial copy and start that one. Check that
    FlashDrive is switched on in System Settings → Menu Bar. Then repeat the owner's test.
  - **Step 1, if it still fails:** build (d).
  - **The catch with (d), (b) and (c):** removing `MenuBarExtra` removes the SwiftUI view that captures `openWindow`,
    the opener every other window uses. Plan on an AppKit window host for the eight `Window` scenes (§3.2). Swapping
    only the status item is not enough.

## 2. Findings, with sources

### 2.1 How managers show and trigger a hidden item

**Before macOS 27 (macOS 26 Tahoe and earlier):**
- **Moving the real item off screen.** DOCUMENTED (Ice source).
  - Ice hides items by growing a separator item to length 10 000, which pushes everything to its left off screen.
    https://github.com/jordanbaird/Ice/blob/main/Ice/MenuBar/ControlItem/ControlItem.swift
  - Hidden Bar works the same way with separator items.
    https://github.com/dwarvesf/hidden/blob/master/hidden/Features/StatusBar/StatusBarController.swift
- **Synthetic clicks.** DOCUMENTED (Ice source). Ice builds a `CGEvent` mouse event aimed at the item's window and the
  owning process and posts it to the session event tap.
  https://github.com/jordanbaird/Ice/blob/main/Ice/MenuBar/MenuBarItems/MenuBarItemManager.swift
- **A secondary bar.** DOCUMENTED (Ice source).
  - The Ice Bar draws captured images of the hidden items.
  - A click on one moves the real item into view, clicks it, then moves it back.
    https://github.com/jordanbaird/Ice/blob/main/Ice/UI/IceBar/IceBar.swift
  - REPORTED failures of that approach: the click landed while the item sat behind the app menus (Ice #236,
    https://github.com/jordanbaird/Ice/issues/236). On Tahoe a frame lookup failed, so clicking a hidden item "appeared
    to do nothing" (Ice PR #911, 2026-04-07, macOS 26.3.1, https://github.com/jordanbaird/Ice/pull/911).
- **Bartender 6 on Tahoe.** DOCUMENTED.
  - Its support page says it "periodically moves your mouse".
  - Its release notes fix items that were "instantly hidden" after a click from the Bartender Bar (6.1.3). They also
    "prevent some apps … from opening their menu when moved" (6.3.0).
  - Sources: https://macbartender.com/Bartender6/release_notes/ and https://macbartender.com/Bartender6/support

**macOS 27:**
- **Apple rebuilt the menu bar.** REPORTED.
  - BetterTouchTool's developer: "all of the menu bar items are represented by only one window."
    https://community.folivora.ai/t/macos-27-golden-gate-menu-bar-management-broken-solutions-ice-thaw-bartender-barbee-etc/47232
  - Ice PR #995 (2026-09-16, open; measured on 27.0, AI-assisted):
    - Items are drawn by `MenuBarAgent`. Hiding works only through a private assessment-mode assertion that carries an
      allow-list.
    - "While an assertion is live, `MenuBarAgent` ignores clicks on its own items."
    - Accessibility keeps reporting hidden items at their last drawn frames.
    - https://github.com/jordanbaird/Ice/pull/995
- **How Bartender 7 works.**
  - DOCUMENTED (Golden Gate preview notes): "Bartender no longer touches your mouse to move items"; it uses the mouse
    only when you activate an item from the Bartender Bar. https://www.macbartender.com/goldengate/releases/
  - REPORTED (TokenMeter PR #1, 2026-10-20, from Bartender's debug log): Bartender 7 hides apps with a `MenuBarAgent`
    visibility restriction that has an allow-list of bundle IDs. It "reveals the item and replays that click."
    https://github.com/dylanhhu/tokenmeter/pull/1
  - DOCUMENTED (7.0.0 known issues): it hides whole apps, not single items. An app with several items hides all of
    them together. https://www.macbartender.com/Bartender7/release_notes/
- **Timing.** REPORTED, Ice PR #995 and Ice #1014.
  - Lifting the restriction for less than about 60–80 ms loses clicks.
  - The bar reflows 50–150 ms later, so a replayed click can land on the wrong item.
  - https://github.com/jordanbaird/Ice/issues/1014
- **Accessibility press.**
  - DOCUMENTED: Bartender 7 offers left-, right- and Option-click actions on items to AppleScript and App Intents
    (Golden Gate notes).
  - Not documented: whether its own paths use `AXPress` or a real posted click. We could not find out.

### 2.2 What is reported to go wrong with window-style extras under managers

- **Accessibility press does nothing for `.window` on 27.0–27.2.** REPORTED, strongest evidence; we read the issue.
  - Issue: jizhi0v0/macos27-beta-issues #34, opened 2026-10-21, Apple feedback FB25269767.
    https://github.com/jizhi0v0/macos27-beta-issues/issues/34
  - An `AXPress` on a `MenuBarExtra(.window)` item "returns kAXErrorSuccess and opens nothing"; a mouse click opens it.
  - Their table on 27.2 RC1: `.window` opened 0/3, `.menu` 3/3, AppKit `NSStatusItem` → `NSPopover` 3/3. On 26.7,
    all three opened 3/3.
  - Closed 2026-11-04: it opens 5/5 on the 27.3 beta (26C5035r) and still fails on the 27.2 release.
  - The same result is in voicelayer PR #223 on 27.0: https://github.com/EtanHey/voicelayer/pull/223
- **Synthetic clicks and `performClick` don't open it either.** REPORTED.
  - SimpleSimulatorManager #125 (Darwin 27.2): `performClick` "only toggles `button.state`. No session starts". A
    synthesized click and `accessibilityPerformPress()` "do the same."
    https://github.com/Heckscheibe/SimpleSimulatorManager/issues/125
  - muselet PR #67: https://github.com/ardahk/muselet/pull/67
- **How the window style opens on 27.** REPORTED, with source (MenuBarExtraAccess #25, closed, and its source file).
  - A click "begins an `NSStatusItemExpandedInterfaceSession`", which calls SwiftUI's handler for the window style.
  - A session that starts before the previous one has ended is silently dropped.
  - https://github.com/orchetect/MenuBarExtraAccess/issues/25 and
    https://github.com/orchetect/MenuBarExtraAccess/blob/main/Sources/MenuBarExtraAccess/NSStatusItem+ExpandedInterfaceSession.swift
- **Bartender 7 can't identify a `MenuBarExtra` item.** REPORTED (TokenMeter PR #1, one report, specific; we read it).
  - `MenuBarExtra` never sets an accessibility identifier: reading `AXIdentifier` fails with -25200. Bartender then
    couldn't index, move or click the item.
  - Bartender also derives identity keys from the accessibility title, so a title that changes with state changes the
    item's identity.
  - The fix replaced `MenuBarExtra(.window)` with `NSStatusItem` plus a borderless panel.
  - Related: jolene PR #7 (Bartender 7.0.3): items with no identifier get positional keys, and new keys are filed
    under Hidden. https://github.com/johncarmack1984/jolene/pull/7
- **Builds outside `/Applications` stay hidden while Bartender hides anything.** REPORTED; three sources that differ
  on the condition.
  - TokenMeter PR #1: "`MenuBarAgent` only honours that list for apps in `/Applications`." Copies were drawn when in
    `/Applications`. Copies in a worktree `build/`, in `~/Applications` and elsewhere in the home folder stayed hidden.
    That PR rules out ad-hoc signing and the launch method as causes.
  - Ice PR #995: "The allowlist is only honoured for Developer ID-signed applications."
  - Hidden Bar 1.13.3 (2026-11-22) lists "running outside Applications" as a reason hiding fails.
    https://github.com/dwarvesf/hidden/releases
- **The panel opens in the wrong place or closes at once.** REPORTED.
  - AlDente #1832 (macOS 27.0.1, with Bartender 7): when macOS doesn't show the icon, "the popover ends up with a size
    of zero and closes again". The cause there was the app being switched off in *Allow in the Menu Bar*.
    https://github.com/AppHouseKitchen/AlDente-Battery_Care_and_Monitoring/issues/1832
  - ai-secretary-alarm #11: a `MenuBarExtra(.window)` panel drawn about 150 px below the bar; a manager was suspected.
    https://github.com/t-boris/ai-secretary-alarm/issues/11
  - DOCUMENTED, Bartender 7 beta notes: "Raycast no longer opens and immediately closes from a second click";
    "Command Bar no longer takes focus back after opening an item."
  - Older (Bartender 3): apps that "do not take the vertical location of the menu bar item into account" put their
    popups in the wrong place. Archived page:
    http://web.archive.org/web/20250529051922/https://www.macbartender.com/knowledge/menu-bar-items-popup-displaying-wrong/
- **Not found.** We found no Stats, MeetingBar, Itsycal or Maccy issue tying a window-style item to Bartender or Ice,
  and no Ice issue specifically about `MenuBarExtra`.

### 2.3 What is reported to work

- **`.menu` style and `NSStatusItem` → `NSPopover`.** REPORTED: both open from an accessibility press on 27.2, where
  `.window` does not (jizhi0v0 #34, voicelayer #223).
- **`NSStatusItem` plus our own panel.** REPORTED to work under Bartender 7 on macOS 27, once installed in
  `/Applications` (TokenMeter PR #1).
  - The item carries a constant accessibility identifier and title.
  - The panel takes part in expanded interface sessions on 27, and the item uses target/action on older systems.
  - Its placement falls back to the mouse position when the button's window frame is "a stub at the origin" on 27.
- **`NSStatusItem` with an `NSMenu`.** DOCUMENTED: such items "don't receive expanded interface callbacks — the system
  handles the expanded menu interface automatically."
  https://developer.apple.com/documentation/appkit/nsstatusitem/expandedinterfacedelegate
- **A stable `autosaveName`.** REPORTED: managers key on it, and Bartender keys look like `status:<bundleID>::Item-0`.
  https://github.com/timmattison/tools/issues/719
- **Bartender's guidance for developers.** The only page we found is the Bartender 5 page on items that can't be
  moved. It says to check that the app doesn't override `sendEvent:` in a way that blocks ⌘-drag.
  https://www.macbartender.com/Bartender5/menu-bar-item-not-movable/
  We found no developer or compatibility page for Bartender 6 or 7.

### 2.4 Bartender 7, macOS 26 and macOS 27

- **Bartender 7 timeline.** DOCUMENTED.
  - Announced 2026-09-14: https://www.macbartender.com/Bartender7/Blog/
  - 7.0.0 targets macOS 27. Tahoe support came in 7.1.0.
  - Screen Recording is optional (7.0.0), and Full Disk Access is not needed (7.0.4).
  - Known issues include apps with several items hiding together, and "New items appear here" being unreliable.
  - https://www.macbartender.com/Bartender7/release_notes/
- **Allow in the Menu Bar.** DOCUMENTED: macOS has a per-app switch in System Settings → Menu Bar.
  https://support.apple.com/guide/mac-help/mchlad96d366/mac
  Bartender "cannot show/hide any item you've hidden in Control Center" (Golden Gate notes).
- **Other status item changes on macOS 27.** REPORTED, Apple Developer Forums.
  - `button.highlight(true)` has no effect.
  - Interaction is "strictly scoped to a single left-click to expanded interface session".
  - An Apple engineer: local event monitors "are no longer the recommended way" to watch status item events.
  - https://developer.apple.com/forums/thread/836113 and https://developer.apple.com/forums/thread/832823
  - There is no API to start a session from code (FB23688090):
    https://github.com/feedback-assistant/reports/issues/821
- **macOS 26 Tahoe.** REPORTED, jizhi0v0 #34. `.window` still opens from an accessibility press there (26.7: 3/3), so
  the macOS 27 session mechanism doesn't apply. Failures on 26 would more likely come from moving and positioning
  (Ice #236, #911). INFERENCE: we found no direct report.

### 2.5 Apple documentation

All DOCUMENTED:
- **`MenuBarExtra`**: "a persistent control in the system menu bar".
  https://developer.apple.com/documentation/swiftui/menubarextra
  - `.window` "displays a popover-like window from the menu bar icon".
    https://developer.apple.com/documentation/swiftui/menubarextrastyle/window
  - `.menu` is "a menu that pulls down from the icon".
    https://developer.apple.com/documentation/swiftui/menubarextrastyle/menu
  - The style pages say nothing about where the window goes, and there is no binding or call that opens or closes the
    window from code. MenuBarExtraAccess does that with private introspection.
- **`NSStatusItem.expandedInterfaceDelegate`, `expandedInterfaceSession`, `NSStatusItemExpandedInterfaceSession`**
  (macOS 27.0+).
  - The delegate shows "an NSWindow positioned beneath the status item" when a session begins.
  - WWDC26 session 289: the session "might be canceled for you, if focus naturally moves somewhere else", and "SwiftUI
    menu bar extras do a lot of this work for you". https://developer.apple.com/videos/play/wwdc2026/289/
- **Other `NSStatusItem` properties.**
  - `autosaveName`: "Applications with multiple status items should set an autosave name".
  - `isVisible` stays true when the item is hidden for lack of space.
  - `behavior` `.removalAllowed` lets the user remove the item.
- **SwiftUI `openWindow` outside a scene.** REPORTED (Apple Developer Forums, no Apple reply).
  - macOS 26 offers `NSHostingSceneRepresentation`, which lets AppKit code reach SwiftUI scenes.
  - Through it, `openWindow(id:)` opens `WindowGroup` and `Settings` scenes, but `Window(_:id:)` and
    `UtilityWindow(_:id:)` "just fail to open… no error message" (FB20432458).
  - https://developer.apple.com/forums/thread/802435 (Sep–Oct 2025) and
    https://developer.apple.com/forums/thread/793180 (Jul 2025)
  - No source we found confirms that `@Environment(\.openWindow)` read inside an `NSHostingView` (in a status button or
    popover) opens our `Window(_:id:)` scenes. §3.2 depends on this.

### 2.6 Most likely mechanism for the owner's report

INFERENCE throughout, ranked by how well each fits the evidence. "Can't use it" doesn't say whether the icon is
missing, a click does nothing, or the panel flashes. §5 lists the questions that would tell them apart.

1. **The item is withdrawn because the build runs from `build/DerivedData`.**
   - The trial copy sat outside `/Applications` and was ad-hoc signed.
   - Three sources report that such items disappear while Bartender holds a restriction and come back when it quits.
     That is the owner's symptom.
   - It needs no code to test (step 0), so test it first.
2. **Bartender's click never starts an expanded interface session for the `.window` style.**
   - On 27.0–27.2, accessibility presses and synthetic clicks open nothing for `.window`, while `.menu` and
     AppKit-driven items open.
   - Bartender replays a click after revealing the item. If that click is posted before the item is drawn, after a
     reflow, inside the "debounce" of a previous session, or through an accessibility press, the window style stays
     shut.
   - Against: Bartender is said to replay a *real* click, which should start a session.
3. **Bartender can't identify the item.** `MenuBarExtra` sets no accessibility identifier (one specific report).
4. **The panel is placed from a stale or zero frame, or closes when focus moves.**
   - On 27 the button's window frame is reported to be a stub at the origin.
   - Sessions are cancelled when focus moves, and Bartender's own bar can take focus.
   - This fits "opens off screen" or "closes at once", but no report pairs it directly with `MenuBarExtra` and
     Bartender.

## 3. Our code, and what each candidate costs

### 3.1 What exists today

- **`App/Sources/FlashDriveApp.swift` (181 lines).**
  - Lines 15–21 declare the menu bar item: `MenuBarExtra { MenuRoot(env:) } label: { MenuBarLabel(...)
    .modifier(WindowOpenerCapture(env:)) }` with `.menuBarExtraStyle(.window)`.
  - Lines 23–98 declare eight `Window(_:id:)` scenes, all `.defaultLaunchBehavior(.suppressed)`: checklist, add
    storage, settings, activity, NFS consent, quit, clear cache and sign in again.
  - `WindowOpenerCapture` (104–115) copies the scene's `openWindow` and `dismissWindow` into `AppEnvironment` in
    `.onAppear`.
  - The label is on screen from launch, so it is the anchor. `MenuRoot` (139) and the checklist (31) capture again.
  - `MenuBarLabel` (118–130) is an SF Symbol plus a badge, with a constant accessibility label "FlashDrive".
- **`App/Sources/AppEnvironment.swift` (520 lines).**
  - `openWindow`'s `didSet` (49–51) feeds `WindowOpenScheduler.openerArrived()`.
  - `show(_:)` and `open(_:)` (169–183) activate the app and call `openWindow(id:)`.
  - `close(_:)` calls `dismissWindow`.
  - `askToQuit` (399–408) treats "no opener" as "no way to ask", so it uploads first and then quits.
  - `notify`, `confirmQuarantineFix` and the open panels use `NSAlert` and `NSOpenPanel` with `runModal()`.
- **`FlashDriveCore/.../Presentation/WindowOpenScheduler.swift` (32 lines).**
  - This is the review fix: windows asked for before the opener exists are owed, not lost.
  - It is pure, and tested in `Tests/FlashDriveCoreTests/ReviewFollowUpTests.swift` (`WindowOpenSchedulerTests`,
    line 368).
- **`App/Sources/AppDelegate.swift` (101 lines) and `App/Sources/Entry.swift` (67 lines).**
  - `AppDelegate` is the quit gate; `applicationDidFinishLaunching` calls `AppEnvironment.live.start`.
  - `Entry.swift` decides the mode, then calls `FlashDriveApp.main()`.
  - Neither touches the menu bar item.
- **The panel's views.**
  - `Views/MenuContentView.swift` (248 lines) is the panel: banner, rows, cache line and footer, 360 pt wide. Its
    footer `.keyboardShortcut`s are ⌘, and ⌘Q.
  - `RemoteRowView.swift` (147 lines) has chips, wrapping action buttons, a `DisclosureGroup` upload list and progress
    bars.
  - All of it renders `MenuModel` from `MenuPresenter` in Core and holds no logic.
- **`Views/SnapshotRenderer.swift` (206 lines).**
  - It renders `MenuContentView`, the checklist, rows, banners, `MenuBarLabel` ("menubar-icons") and the windows
    directly, either through `ImageRenderer` or an off-screen `NSHostingView`.
  - It never starts the scenes, so the way the item is built doesn't reach it.
- **Tests.** All tests are in FlashDriveCore, and no test touches the menu bar item. `MenuPresenterTests` and
  `WindowOpenSchedulerTests` are pure.

### 3.2 The shared problem: a window opener without `MenuBarExtra`

Candidates (b), (c) and (d) remove the `MenuBarExtra` scene, and with it the label view that captures `openWindow` at
launch. There are two ways to keep the windows working:

- **Anchor 1, a hosted label (small, unverified).**
  - Put `MenuBarLabel` with `WindowOpenerCapture` in an `NSHostingView` inside the status button (or anywhere on
    screen from launch).
  - It costs about 15 lines, and `WindowOpenScheduler` and its tests stay as they are.
  - **Risk:** no source confirms that `openWindow` from a plain `NSHostingView` opens `Window(_:id:)` scenes. The
    nearest reports, through `NSHostingSceneRepresentation` on macOS 26, say `Window(_:id:)` fails silently (§2.5).
  - If it fails, every window, the quit sheet included, is "owed" forever. The quit path already degrades to "upload
    first, then quit".
  - An `NSHostingView` inside the status button may also work against managers, which capture and identify the button.
    That is INFERENCE; an image and title set on the button are the safest. The anchor can sit in the panel's or
    popover's hosting controller instead, but that only appears after the first open, which is too late for the
    first-run checklist.
- **Anchor 2, an AppKit window host (larger, certain).**
  - Replace the eight `Window` scenes with a `WindowHost` in `App/Sources/WindowHost.swift`, about 130–170 lines.
  - It keeps one `NSWindow` per ID with `contentViewController = NSHostingController(rootView:)`. Sizing uses
    `sizingOptions = .preferredContentSize` and a style mask that can't be resized, which replaces
    `.windowResizability(.contentSize)`.
  - It provides `open(id)`, `close(id)` and a close callback.
  - The views' `.onDisappear` (quit, clear cache, activity, sign in again) still fires when the hosting window closes.
    INFERENCE, standard SwiftUI behaviour; check it once.
  - `AppEnvironment.openWindow` and `dismissWindow` become closures onto the host, set in `start(delegate:)`.
    `WindowOpenScheduler.openerArrived()` is then called once at start, so the scheduler, its owed-window rule and
    its tests stay unchanged.
  - `FlashDriveApp.body` keeps one placeholder scene, `Settings { EmptyView() }`, because an `App` needs a scene.
    Alternatively, `Entry` can run `NSApplication` with the delegate directly.
  - This removes about 75 lines from `FlashDriveApp.swift`, and `WindowOpenerCapture` goes away.
  - **Risk:** low, and it can be tested on its own. Every window then opens the same way whatever the menu bar item is
    built from.

Recommendation: start with Anchor 1 if a quick check shows it opens a `Window(_:id:)` scene. Otherwise use Anchor 2.
The checklist opening at first launch is the case to check.

### 3.3 What all three AppKit candidates share

This is a `StatusItemController` in `App/Sources/StatusItemController.swift`, about 90–120 lines without the
presenter:
- **Creation.** `NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)`, created in
  `AppEnvironment.start` (+5 lines) and retained there.
- **Identity.** A stable `autosaveName`, a constant `button.setAccessibilityIdentifier(...)`, and a constant
  accessibility title "FlashDrive". The state goes in the accessibility *value*, never the title (§2.2).
- **The icon changing with state.** In `received(_:)` (+3 lines), set:
  - `button.image = NSImage(systemSymbolName: StatusText.symbolName(for:))` with `isTemplate`, and
  - `button.title = StatusText.badge(for:) ?? ""` with `imagePosition = .imageLeading`.

  These are the same two Core functions `MenuBarLabel` uses, so the "menubar-icons" snapshot stays faithful. A plain
  image and title on the button is also what managers capture best (INFERENCE).
- **Opening.** On macOS 27, the controller sets `expandedInterfaceDelegate` and shows the content in
  `statusItem(_:didBegin:)`. It ends the session when the content closes, behind `if #available(macOS 27, *)`,
  because the deployment target is 26.0. On 26 it uses `button.target` and `action`.

  The sources mix the two cases. TokenMeter uses the delegate on 27, and on 27.2 the popover test item that opened
  3/3 used target/action. The probe should show which of the two Bartender's click starts.
- **Before opening any window,** close the content: popover `performClose`, menu `cancelTracking`, or panel `orderOut`.
  Do this in `AppEnvironment.show(_:)` and in front of `notify`, `chooseFolder` and `chooseFile`. That is about 6
  lines, in one helper.
- **Delete** `MenuBarExtra` from `FlashDriveApp.swift` (−7 lines).
- **Live updates.** `MenuRoot` observes `AppEnvironment` (`@ObservedObject`), so content hosted in an
  `NSHostingController` or `NSHostingView` updates while open, as it does today. In (c) that holds only partly; see
  below.
- **Snapshots** need no change for (b), (c) or (d), because they render the views, not the item.
- **Tests:** none break. Core has nothing to change. A pure placement function for (d) can be unit-tested.

### 3.4 Per-candidate cost table

Line counts are estimates from reading the code; none of this has been built.

| | (a) `MenuBarExtra` `.menu` style | (b) `NSStatusItem` + `NSPopover` | (c) `NSStatusItem` + `NSMenu`, one custom-view item | (d) `NSStatusItem` + our own panel |
|---|---|---|---|---|
| **Files** | `FlashDriveApp.swift` (1 line, plus swap content). New `Views/MenuItemsView.swift`. | New `StatusItemController.swift`. `AppEnvironment.swift`. `FlashDriveApp.swift`. Anchor (§3.2). | Same as (b). | Same as (b), plus `MenuPanel.swift` (NSPanel subclass and placement). |
| **Lines** | About +120–150 new, −2. | About +130 (controller and popover) +10 in `AppEnvironment`, −7. Anchor: +15, or +150/−75. | About +140, similar. Anchor the same. | About +250 (controller, panel and placement, macOS 27 session) +10, −7. Anchor the same. |
| **Window opener** | Unchanged. The label is still rendered, so `WindowOpenerCapture` and `WindowOpenScheduler` stay as they are. | Anchor 1 or 2 (§3.2). The scheduler is unchanged either way. | Anchor 1 or 2. | Anchor 1 or 2. |
| **What the user sees** | A plain menu: rows become sections with text, actions become items and submenus. No progress bars, chips, wrapping buttons or disclosure. Departs from 01 §6.2. | Today's panel in a popover with an arrow. | Today's panel inside a menu. | Today's panel, borderless, under the item, as now. |
| **Live updates while open** | SwiftUI rebuilds the menu items. Whether an open menu redraws is not documented (INFERENCE: partly). | Yes (`@ObservedObject` through `NSHostingController`). | Partly. Updates arrive (the main queue runs in menu tracking mode), but a row that changes height, such as an opening upload list, needs the menu to re-lay out, which an open `NSMenu` does poorly (INFERENCE). | Yes. The panel resizes to `fittingSize`, pinned under the item. |
| **Keyboard focus** | Native menu keys. ⌘, and ⌘Q only as item key equivalents. | The popover is key once the app is activated (LSUIElement: `NSApp.activate()` before `show`). Tab moves between buttons; Esc closes. | Menu tracking owns the keyboard. Arrow keys don't reach the SwiftUI buttons, and the footer's `.keyboardShortcut`s most likely don't fire (INFERENCE). | We decide: `canBecomeKey` true, activate, Esc closes, closes on resign-key. About 20 more lines. |
| **VoiceOver** | Native menu: best. | Popover content is reachable; standard. | A custom view inside a menu: reachable but awkward (INFERENCE). | Needs a panel role and label set; the content is standard SwiftUI. |
| **Icon changing with state** | Unchanged (SwiftUI label). | Button image and title (§3.3). | Same. | Same. |
| **Snapshots** | The menu snapshots no longer show what users see, and an `NSMenu` can't be rendered by `ImageRenderer`. They would need a new text dump or must be dropped. | Unchanged. | Unchanged. | Unchanged. |
| **Existing tests** | Unchanged. | Unchanged. | Unchanged. | Unchanged; add placement tests. |
| **Main risk** | A product regression (no progress, a long menu with many remotes). It still has no accessibility identifier, which is reported to stop Bartender 7 indexing the item. | The popover anchors on the button's window frame, which on 27 is reported to be a stub at the origin, so it may open in the wrong place (INFERENCE from TokenMeter). A transient popover closes when Bartender's bar takes focus. | Modal alerts and panels from inside menu tracking must cancel tracking first. SwiftUI controls in menu items are fragile (hover, resize, buttons not closing the menu). | The most new code: panel placement, outside-click and Esc dismissal, multiple screens, the macOS 27 session tie-in. Each part is ordinary AppKit. |

## 4. Ranking

**How likely each is to work under Bartender 7 on macOS 27.** Assume step 0 has been done; none of these fixes a
build that runs from `build/DerivedData`.

1. **(d) `NSStatusItem` + our own panel.**
   - It is the only shape with a direct report of working under Bartender 7 on macOS 27 (TokenMeter PR #1; one report,
     AI-assisted, read by us).
   - It fixes every suspected cause in §2.6: identity, the session, and placement from a stale frame (fallback to the
     pointer). It also keeps the app's item open "until the panel is gone", which is what managers wait for.
2. **(b) `NSStatusItem` + `NSPopover`, tied with (c) `NSStatusItem` + `NSMenu`.**
   - Both get a real identity and autosave name.
   - Both are reported to open from an accessibility press on 27.2: the popover 3/3 (REPORTED), and the menu path is
     "handled automatically" by the system (DOCUMENTED; `.menu` opened 3/3, REPORTED).
   - Neither has a Bartender-specific report.
   - (b) carries the placement risk on 27. (c) carries the UI risk.
3. **(a) `.menu` style.**
   - It fixes the accessibility-press case (3/3 on 27.2), but it is still a `MenuBarExtra` with no accessibility
     identifier.
   - It is the cheapest test, not a fix we would ship, because it gives up the panel that §6.2 requires.

**Then by size and risk:** (a) is smallest but a regression. (b) is the smallest that keeps the panel. (d) costs
about 120 lines more than (b). (c) is about the size of (b), with the most behaviour we can't control.

**Build first: (d).**
- Build the `StatusItemController` (§3.3) once. Use Anchor 2 (the AppKit window host) unless a 10-minute check shows
  Anchor 1 opens a `Window(_:id:)` scene. Then add the panel.
- If the owner's probe trial shows the popover item working inside Bartender and placed correctly, (b) is an
  acceptable smaller substitute on the same controller. Only the presenter differs: about 40 lines against about 160.
- Whichever ships, test it from a copy in `/Applications`.

## 5. What would confirm or overturn this

- **Step 0, owner, no code.**
  - Copy the Debug `FlashDrive.app` to `/Applications`, quit the trial copy and start the copy.
  - Check that FlashDrive is switched on in System Settings → Menu Bar.
  - Retry inside Bartender.
  - If it now works, cause 1 was the whole story. The change is then to the dev workflow (an install step), not the
    item.
- **Questions for the owner.** Inside Bartender:
  - Is the icon shown at all (in the bar or in the Bartender Bar)?
  - Does a click do nothing?
  - Or does the panel flash, or open somewhere else?
  - And how was it clicked: the Bartender Bar, the Command Bar or a hotkey?
- **The probe trial.** It decides between (b), (c) and (d) on this Mac. It is only comparable with FlashDrive if the
  probe also runs from `/Applications` (§2.2).
- **The macOS 27.3 update** is reported to fix the accessibility-press case for `.window`. A retest after updating
  would separate cause 2 from causes 1 and 3.

## 6. Outcome (2026-11-28)

- **Candidate (d) is confirmed by the owner's run.** The owner installed the rebuilt item (an `NSStatusItem` with
  our own panel; design 01 §6.1) in `/Applications`, started it on macOS 27, started the same Bartender 7 as in the
  failed trial fourteen seconds later, and reported that the item now works inside Bartender. The build was the
  Command Line Tools fallback build (Debug, Swift 6.2, SDK 26.0).
- **What the app's own log shows** (subsystem `com.example.flashdrive`, category `menubar`):
  - The item ran as a plain target-and-action item; the expanded-interface-session delegate was not installed.
  - Every click, before and after Bartender started, opened the panel through target and action.
  - After Bartender started, three of the four clicks arrived with the pointer away from the item's reported frame,
    and the panel opened under the pointer. INFERENCE: these are the clicks Bartender replays from its own bar.
- **What it does not settle.** The run changed the item's identity, its opening path and its placement at once, and
  it ran from `/Applications`, so it does not tell which of the causes in §2.6 was at work. The session path was
  never turned on, so it remains untested under a manager. Other managers, and builds with the full Xcode, were not
  tried. The labels on the public claims in §2 are unchanged.
