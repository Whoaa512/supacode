# Upstream sync 2026-10-27 — selective ports

Upstream HEAD: `upstream/main` @ 1ffcc2e9 (#931). Gap since
`upstream-reviewed/2026-10-20`: 15 commits. Ported 11, skipped 4.

## Ported

- `0e2749d6` Build with Zig 0.16 and support Xcode 27 (#916). Big one. Zig
  0.16 can link the macOS 26.4+ SDK, so the fork's hermetic SDK overlay is
  gone: deleted `scripts/sdk-overlay.sh`, `scripts/sdk-stubs/` (1.9 MB of
  vendored tbds), `scripts/test-select-developer-dir.sh`,
  `patches/ghostty/ghostty-xcode-26.4.patch`, the overlay/shim blocks in
  `build-ghostty.sh` and `build-zmx.sh`, and the fallthrough in
  `select-developer-dir.sh` (upstream's selector now accepts any Xcode with
  the 26 SDK). Submodules: ghostty 6057f8d → 05dcf887, zmx repointed from
  supabitapp/zmx to neurosnap/zmx 2d23c0d. zmx 2d23c0d already carries
  `emit-lib-vt` in build.zig and no longer treats raw 0x9D as an OSC
  introducer, so `zmx-emit-lib-vt.patch` and `zmx-osc8-stripper-no-c1.patch`
  were deleted as redundant. `ghostty-scrollback-persistence.patch` (fork
  only) was rebased onto the new ghostty: `std.Io`-based file API,
  `lockUncancelable(global.io())`, `terminal.resize(alloc, .{cols, rows,
  cell_size_px})`, `terminal_stream = .init(.{...})`, new stream_replay
  switch arms (`print_slice`, `soft_reset`, kitty/apc no-ops); upstream
  ghostty already has `io_thr: ?std.Thread` and moved `Renderer.surfaceInit`
  into the realize flow, so those hunks were dropped. Swift conflicts:
  `TerminalClient.swift` (fork's `TabTransfer*` enums above upstream's
  `nonisolated struct`), `WorktreeRunStatus.swift` (fork's rename of
  `WorktreeTaskStatus`, took `nonisolated`/`Sendable`),
  `RemoteRepositorySidebarTests` (kept fork's TestClock version of the
  hanging-probe test; upstream's `AsyncStream<Never>` variant is the same
  fix). TCA 1.23.3, Sharing 2.8.1. Full `make test`: 4745/4745.
- `094f8ab3` Restore Finder file drops into the terminal (#917). Clean pick;
  new `PaneTabDragTests` built a `LayoutFeature.State` with a `WorktreeID`,
  changed to `LayoutID(task:)`. 5/5.
- `f691bf39` Refuse shortcuts on macOS menu built-in chords (#919). New
  exhaustive `isReachableFromTerminal` switch needed the fork's 14 extra
  `AppShortcut` cases (task search, sessions, settle, pane focus, grid
  overview) added to the `true` list. `AppShortcutsTests` +
  `SettingsFeatureTests`: 149/149.
- `ed1f4351` Fix agent integration rows stuck checking in Release (#920).
  Clean pick.
- `31ff3ae0` Show pull request review status on worktree badges (#922).
  Merged clean (merge-tree predicted a `ForgeCapabilities` conflict that
  did not materialize in sequence).
- `096a3794` Stop double-click link selection from swallowing words after a
  path (#923). New `surface-word-select-link-trim.patch`; applies on
  05dcf887 together with the fork chain.
- `feb2da17` Never delete folders a failed worktree creation did not create
  (#925). Semantic merge: upstream threads a `LicenseCreationPermit` through
  creation; the fork has no licensing, so every permit parameter,
  `claimCreationResource`, `rejectWorktreeCreation`, `cancelLicensePermit`,
  `completeLicensePermit`, `settleCreationPermit` and the `.license` cases in
  `AppFeature` were stripped, `LicenseTests.swift` stays deleted, and two
  license-only tests were dropped. Adopted upstream's cleanup-target model
  (`WorktreeCreationPreflight`, `reapFailedCreation`,
  `finishCreationCleanup`) and dropped the fork's own
  `deleteCancelledCreation` survived-directory check: upstream's
  `removeCreatedWorktree` has the identical FileManager check and alert
  text, now also on the failed-creation path. 496/496 across
  `RepositoriesFeatureTests`, `RepositoriesFeatureCreationDataLossTests`,
  `WorktreeCreationPreflightTests`, `GitClientTargetStateTests`,
  `GitClientSupacodeLockTests`, `AppFeatureCommandAckTests`,
  `WorktreeCreationPromptParentTests`.
- `602473d4` Focus the sidebar when clicking the selected worktree row
  (#926). Clean pick.
- `3b2bd26a` Transparent background toggle for the Supacode theme (#927).
  Clean pick.
- `88151a47` Route surface events through one app-level monitor (#930).
  `GhosttySurfaceView` conflicts: kept the fork's `isolated deinit` (with
  `freeSurfaceInline`) and added `LocalEventMonitor.surfaceClosed(self)`;
  git aligned upstream's `closeSurface` hunk against the fork-only
  `prepareForDeferredTeardown`, resolved by hand (invalidate cache, release
  the monitor, keep `passwordInput = false`). `hasLocalEventMonitor` (fork
  test seam) now reads `LocalEventMonitor.isTracking(self)`.
  `screenPreviewContents()` (fork) reads the new `screenContents` instead of
  the removed `CachedValue.get()`. `GhosttySurfaceViewTests` +
  `WorktreeTerminalManagerSurfaceTeardownTests`: 59/59.
- `1ffcc2e9` Keep window chrome on the terminal scheme across app switches
  (#931). Clean pick.

Final: `make lint` clean, `make build-app` ok, full `make test` 4874 tests,
5 failures all in `WindowAppearanceTests` `.light` arguments
(`initSeedsSchemeFromRuntimeBackground`, `windowAndChromeFollowTerminalScheme`,
`managedObserverPinsWindowToTerminalScheme`, `refreshFunnelFlipsSchemeOnRuntimeChange`,
`windowAndChromeTrackLiveTerminalFlips`). Cause: `~/.config/ghostty/config`
sets `background = 000000`, so a light-scheme runtime still reads a dark
background. Re-ran with that config moved aside: 8/8 pass. Same class as
`GhosttyRuntimeBundledOverridesTests` in the skill's known-flakes list.

## Skipped

- `14f2b223` Polish the License pane, View menu, full-screen chrome (#918):
  mostly `Features/License`, which the fork does not have. Small non-license
  bits (View menu dividers, full-screen titlebar transparency, avatar seed)
  are not worth untangling; revisit if the full-screen sidebar overlap shows
  up in dogfood.
- `9bd1245e` New Terminal Tab button on the empty worktree state (#921): 7
  conflicts across commands/views; the fork's empty state is task-based. See
  "Re-implement later".
- `8207ca17` Fix teardown crashes on macOS 26.3.x and earlier (#924): 56
  files, adds `scripts/check-isolated-deinits.sh` to `make build-app`/`make
  test` and a swiftlint rule rejecting isolated deinits. This machine is on
  26.7.1, and the fork relies on an `isolated deinit` in
  `GhosttySurfaceView`. See "Re-implement later".
- `fbc2a784` bump v0.11.6: the fork versions itself.

## Re-implement later

- **Isolated-deinit crash guard (#924).** cj sometimes builds on machines on
  macOS ≤ 26.3, where the Swift runtime aborts on an isolated deinit
  released inside a task-local scope (swiftlang/swift#88036, fixed in 26.4).
  Default MainActor isolation synthesizes one for every class. When that
  bites: port `8207ca17` by hand, giving every fork main-actor class
  (`GhosttySurfaceView` first, whose `isolated deinit` must become
  `nonisolated deinit { MainActor.assumeIsolated { ... } }`) an explicit
  nonisolated deinit, then adopt the check script and lint rule.
- **New Terminal Tab button on an empty task (#921).** Upstream also added
  `AppShortcut.helpText`/`display(of:)` so unbound chords never show in
  tooltips; both are nice but belong on the fork's task empty state, not a
  cherry-pick.
