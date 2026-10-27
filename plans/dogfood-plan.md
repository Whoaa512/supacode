# Dogfood implementation plan

Source: DOGFOOD.md. Order: #5 → #4 → #1 → #2 → #3. One commit per task. TCA TestStore + TestClock, never Task.sleep.

## Grounding

| Item | Where it lives |
|---|---|
| Settle flow | `AppFeature+Sessions.swift`: `settleTask` → `.terminals(.layouts(.element(id, .closeAllTabsRequested)))`; `taskClosedForSettle` marks primary once tabs are gone; `handleSettleSessionAndAdvance` + `pendingSettleAdvance`. Sidebar ctx menu → `.repositories(.delegate(.settleAndCloseSession / .settleTask))`. |
| Close confirm dialog | `LayoutFeature.swift` `reduceCloseAllTabsRequested` sets `state.alert` on that layout; presented only by `LayoutAlertHost` in `WorktreeLayoutView.swift`, mounted only for the shown layout. `GlobalSettings.confirmCloseTab` (`.always/.busy/.never`) exists. |
| Surface teardown | `LayoutFeature.reduceCloseTab` → `reap(contentID, layout:)`; manager sends `.closeTab`. |
| Palette | `CommandPaletteFeature` modes `.commands/.taskSearch(⌘P)/.worktreeSwitcher/.branchSearch/.browse`. ⌘⇧N = `AppFeature.newSessionInDirectory` → `enterBrowseMode(purpose: .newSession)` → `CommandPaletteBrowseView`. Keys routed by `CommandPalettePanel.installKeyMonitorIfNeeded`. |
| Implicit tasks | `SessionsSidebarStructure.swift` `reconcileSessionItems` → `appendImplicitDrafts`: a summary not in `groups.tasksBySession` becomes `.implicit(key)`; `tasksBySession` built from `taskSessions` (= `terminals.members`) + live agent keys on known layouts. |
| Task search items | `CommandPaletteFeature.taskSearchItems`: active rows + `recentlySettledTasks(limit: 30)`; `.resumeTask(rowID)` already resumes. |

---

## #5 — Arrow keys dead in ⌘⇧N picker after typing

**Root cause.** `CommandPalettePanel` key monitor: in `.browse` mode only Tab/⇧Tab/⌘↵/⌘↑ are mapped (`browseKeyAction`). ↑/↓/⌃P/⌃N fall through to `panel.performKeyEquivalent` (hidden `.keyboardShortcut(.upArrow)` buttons in `CommandPaletteBrowseView.hiddenKeyboardButtons`); when that fails (field editor active), `paletteMoveIsUp` calls `movePaletteSelection` → `.moveSelection(...)` which mutates the commands `selectedIndex`, not `browse.selectedIndex`, and swallows the event.

**Fix.** Route ↑/↓/⌃P/⌃N to `.browseMoveSelection` in the monitor; delete the hidden buttons.

**Tasks**
1. `CommandPalettePanel.swift`: in `browseKeyAction(for:)` add keyCode 126 (↑) / 125 (↓) with empty modifiers → `.browseMoveSelection(.upSelection/.downSelection)`; ⌃P/⌃N → same. Make it `static func browseKeyAction(for:) -> CommandPaletteFeature.Action?` internal for testing.
2. `CommandPaletteBrowseView.swift`: remove `hiddenKeyboardButtons` and its `ZStack` wrapper.
3. Test `supacodeTests/CommandPalettePanelBrowseKeysTests.swift`: `NSEvent.keyEvent` for ↑, ↓, ⌃P, ⌃N, Tab, ⌘↑; assert actions; ↑+⌘ still `.browseNavigateUp`.
4. Commit.

**Validation**
- [ ] `browseKeyAction(↑, [])` == `.browseMoveSelection(.upSelection)`; `(↓, [])` == down; `(⌃N)` == down; `(⌘↑)` == `.browseNavigateUp`.
- [ ] Manual: ⌘⇧N, type, ↓ moves highlight.
- [ ] Existing `CommandPaletteSessionDirectoryTests` green.

---

## #4 — Duplicate settled row beside the active session

**Analysis.** Same-key duplicates impossible by construction. Duplicate is a different key with same title, settled, listed by no task's `members`. Most likely producer: session replacement (`/clear`, resume fork) where `old` is settled (`replaceSession` sends `.settleSession(old)`) but not kept as a member:
- `TerminalsFeature.sessionReplaced`: `TaskMembership.replacing` returns nil when `old` isn't listed → nothing recorded → `old` orphaned → implicit settled row.
- `replaceSession` skips `.sessionReplaced` when `surfaceIndex[surfaceID]` is nil.

Uncertainty: medium. Fix is defensive; log makes next occurrence diagnosable.

**Tasks**
1. `Domain/TaskRecord.swift` `TaskMembership.replacing`: when `old` unlisted, return members with `.session(new)` kept/added followed by `.session(old)`; never nil for that case. Keep nil for `old == new` and "new already ahead".
2. Unit tests: `replacing(K1, with: K2, in: [K2])` → `[K2, K1]`; `in: []` → `[K2, K1]`; `in: [K1, K3]` → `[K2, K1, K3]`.
3. TestStore test (file name must land in `supacodeTerminalTests`, e.g. `LayoutsSessionReplacedTests.swift`): `.sessionReplaced(layout, old: K1, new: K2)` with `members[layout] == [K2]` → `[K2, K1]`.
4. Sidebar regression test in `SessionsSidebarTaskRowsTests.swift`: members `[K2, K1]`, K1 settled "Foo", K2 active "Foo" → exactly one `.task(layout)` row, no `.implicit(K1)`. Also assert pre-fix shape (members `[K2]`) yields duplicate.
5. Diagnostic: in `reconcileSessionItems`, `SupaLogger` warning when an `.implicit` settled draft shares `title` and `cwd` with an active `.task` draft: log keys, task id, `taskSessions[task]`.
6. Commit per step.

**Validation**
- [ ] `replacing` tests pass.
- [ ] Sidebar test: no `.implicit(K1)` when members = `[K2, K1]`.
- [ ] `recentlySettledTasks` ordering tests unchanged.

---

## #1 — Settle from sidebar context menu stalls on off-screen confirm

**Root cause.** Alert is `LayoutFeature.State.alert`, rendered only for the shown layout. Settling B while viewing A sets B's alert nobody presents. "Don't warn" already exists (`confirmCloseTab = .never`).

**Design.** When target layout is not shown and close needs confirmation, present an AppFeature alert (`ContentView` already hosts `$store.scope(state: \.alert)`); on confirm close tabs without asking again.

**Tasks**
1. `LayoutFeature.swift`: add `closeAllTabsConfirmed` (no confirmation; clears alert, closes all tabs). Add to same action lists as `.closeAllTabsRequested` (LayoutFeature + TerminalsFeature).
2. `AppFeature.swift` `enum Alert`: add `confirmSettleTask(LayoutID)`. Handle presented → send `.closeAllTabsConfirmed` to that layout. `taskClosedForSettle` matches `.closeAllTabsConfirmed` too; `.alert(.dismiss)` while `pendingSettleAdvance` names that task → cancelled.
3. `settleTask` → `inout State`. If layout has tabs, `layoutID != state.shownTerminal?.layoutID`, and `settleNeedsConfirmation` → `state.alert = AlertState { "Close N Tabs?" }` destructive confirm + cancel. `settleNeedsConfirmation`: `.never` → false, `.always` → true, `.busy` → check session snapshots for busy status (fallback: true, note in commit). Update callers.
4. Tests in `AppFeatureSessionsTaskSettleTests.swift`: (a) settle off-screen with `.always` → alert set, no `.closeAllTabsRequested`; (b) confirm → `.closeAllTabsConfirmed`, tabs empty, `.settleSession(primary)`; (c) dismiss → nothing settled, `pendingSettleAdvance == nil`; (d) `.never` → straight close; (e) shown task → existing layout alert path.
5. Commits: layout action; app alert.

**Validation**
- [ ] Right-click non-shown task → Settle → alert in main window immediately; Close settles, view stays; Cancel no-op.
- [ ] Settling shown task uses layout alert (no double dialog).
- [ ] `.never` → no dialog.
- [ ] `make lint`, `make build-app` clean.

---

## #2 — Undo settle (grace period, max 15 s)

**Design.** Defer the close, not the teardown. On settle: mark primary settled, hide task's tabs from sidebar, schedule real close via cancellable clock effect. Undo cancels and unsettles. Grace > 0 skips confirm dialog.

State: `AppFeature.State.pendingSettleCloses: [LayoutID]` (ordered). Setting: `GlobalSettings.settleGraceSeconds: Int` default 5, clamp 0…15 (0 = off). Shortcut: `AppShortcuts.undoSettle` default ⌘⇧T (check conflicts).

**Tasks**
1. Settings: `GlobalSettings.settleGraceSeconds` + `SettingsFeature` + `AppearanceSettingsView` picker next to confirm-close. Persistence test in `SettingsFilePersistenceTests.swift`. Commit.
2. `AppFeature`: `pendingSettleCloses`, actions `undoSettle`, `settleGraceExpired(LayoutID)`, `CancelID.settleGrace(LayoutID)`. In `settleTask`: if grace > 0 and tabs → append id, merge `.send(.repositories(.settleSession(primary)))` with `.run { clock.sleep; send(.settleGraceExpired) }.cancellable`. Expired → remove, `.closeAllTabsConfirmed`. `undoSettle` → pop last, `.cancel`, `.unsettleSession(primary)`, `handleActivateTask`. Activating/resuming a pending row → same as undo.
3. Sidebar hiding: `taskSnapshots`/`sessionSnapshots` drop entries with layout in `pendingSettleCloses` (row shows Settled).
4. `TerminalCommands.swift` + `AppShortcuts`: "Undo Settle" via `FocusedAction` per AGENTS.md. Palette item `.undoSettle`.
5. Tests (TestClock): settle grace 5 → settled received, tabs present, pending == [task], row settled; advance 5s → expired, confirmed, tabs empty. Undo at 3s → unsettle, pending empty, no close (advance 10s, finish). Grace 0 → old path. `pendingSettleAdvance` advances immediately with grace.
6. Commits: settings; reducer+tests; sidebar; menu/palette.

**Validation**
- [ ] Grace 5: settle → row Settled instantly, no dialog; ⌘⇧T within 5s → task back, tabs intact.
- [ ] After 5s → tabs closed, layout `allContentIDs.isEmpty`.
- [ ] Clicking settled row within window revives, no new process.
- [ ] Grace 0 → #1 behaviour exactly.

---

## #3 — Native session search → quick resume (minimal)

**Finding.** ⌘P already lists active then settled, fuzzy ranks, ↵ resumes. Gap: settled capped at 30 most recent.

**Tasks**
1. `taskSearchItems`: settled from `recentlySettledTasks(limit: .max)`. `taskSearchRows`: empty query → first 30 settled; non-empty → rank full set.
2. Placeholder: "Go to or resume session… (w: for worktrees)".
3. Tests in `CommandPaletteFeatureTests.swift`: 35 settled → empty query shows 30; query matching 35th's title returns `.resumeTask` row.
4. Commit.
5. Out of scope: transcript search, sidebar filter.

**Validation**
- [ ] ⌘P empty → ≤30 settled.
- [ ] Old session title fragment → appears; ↵ resumes.
- [ ] `taskSearchRows_groupsActiveThenSettledThenWorktrees` green.

---

## Risks
- Test bundle routing by filename glob: verify `totalTestCount > 0`; `make generate-project` after new files.
- #1 `.busy` detection fallback = ask.
- #2 touches snapshot derivation read by auto-settle and `pendingSettleAdvance`; run full `AppFeatureSessions*` suites.
- #2 ⌘⇧T may collide; check `AppShortcuts`.
- `settleTask` → inout ripples ~5 call sites; one commit.

## Open questions
1. Undo-settle shortcut ⌘⇧T ok?
2. Grace for auto-settle? Plan: no.
