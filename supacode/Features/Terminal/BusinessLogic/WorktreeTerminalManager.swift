import AppKit
import ComposableArchitecture
import Foundation
import GhosttyKit
import Observation
import Sharing
import SupacodeSettingsShared
import SwiftUI

private let terminalLogger = SupaLogger("Terminal")

@MainActor
@Observable
final class WorktreeTerminalManager {
  private let runtime: GhosttyRuntime
  @ObservationIgnored private let surfaceBindingActionPerformer: ((GhosttySurfaceView, String) -> Void)?
  private(set) var socketServer: AgentHookSocketServer?
  private var hosts: [LayoutID: WorktreeContentHost] = [:]
  /// The windowed-pane windows, reconciled after every layout change.
  @ObservationIgnored let paneWindows = PaneWindowManager()
  /// The app store; topology commands route into `TerminalsFeature` through it.
  /// Set once from the app shell right after store creation.
  weak var appStore: Store<AppFeature.State, AppFeature.Action>?
  /// Sessions an unexpected-close probe decided to spare; the session killer
  /// consumes an entry to skip the zmx kill for that content.
  private var sessionsToSpare: Set<UUID> = []
  /// Sessions closing without an explicit user action; the session killer
  /// consumes an entry to spare the remote host-side session.
  private var sessionsToKillLocalOnly: Set<UUID> = []
  private var suppressedHarnessEndSurfaceIDs: Set<UUID> = []
  private var isEndingAllSessions = false
  /// Worktrees with a deferred activity re-assert already queued, so a burst
  /// of layout actions (a divider drag) coalesces into one pass per tick.
  private var pendingActivityReasserts: Set<LayoutID> = []
  @ObservationIgnored
  @Shared(.settingsFile) private var settingsFile: SettingsFile
  private var notificationsEnabled = true
  private var lastNotificationIndicatorCount: Int?
  // Cached so views read one Bool instead of iterating sidebarItems.
  private var lastEmittedHasAnyTerminalSurface: Bool?
  /// Per-worktree dedup of `worktreeProjectionChanged`; identical projections
  /// (common on hook storms) are dropped before they hit the AsyncStream.
  private var lastEmittedProjections: [Worktree.ID: WorktreeRowProjection] = [:]
  /// Directories whose setup script has yet to run. Per directory, not per
  /// layout, so a second task on a directory never runs it again.
  private var pendingSetupScriptDirectories: Set<Worktree.ID> = []
  private var eventContinuation: AsyncStream<TerminalClient.Event>.Continuation?
  private var pendingEvents: [TerminalClient.Event] = []
  /// Latest-wins events deduped by identity: drops a value equal to the
  /// immediately-previous one per key (a burst of distinct values still passes),
  /// so per-tab projection / progress / task-status / focus repeats don't flood
  /// the stream. Cleared on resubscribe and purged on tab / worktree teardown.
  private var lastEmittedCoalescable: [CoalesceKey: TerminalClient.Event] = [:]
  /// Worktrees whose projection was shed under backpressure, awaiting next-tick
  /// redelivery. Coalesced so a shed storm replays each id at most once per tick.
  private var pendingShedProjectionReplays: Set<Worktree.ID> = []
  /// True while a replay drain is emitting, so a replay that itself sheds can't
  /// schedule another and spin the buffer.
  private var isDrainingShedProjectionReplays = false
  /// Hard cap on the live event buffer. Source coalescing keeps it near-empty in
  /// practice; this backstops a wedged consumer so memory stays bounded instead
  /// of growing without limit.
  static let defaultEventBufferCap = 2048
  /// Injectable so tests can force buffer shedding without 2k+ events.
  let eventBufferCap: Int
  /// Cap for lifecycle events buffered before the first subscriber attaches.
  /// Coalescable state collapses per key and doesn't count, so this only bounds
  /// one-shot events; the sole consumer attaches at launch, well under the cap.
  static let pendingEventCap = 1024
  @ObservationIgnored
  private var pendingIdleHookEvents: [IdleDebounceKey: Task<Void, Never>] = [:]
  @ObservationIgnored
  private let hookEventSleep: @Sendable (Duration) async throws -> Void
  /// Injected clock, handed to each content host so its OSC hold and dedupe
  /// windows run on the same time source as the manager.
  @ObservationIgnored private let clock: any Clock<Duration>
  @ObservationIgnored @Dependency(\.zmxClient) private var zmxClient
  @ObservationIgnored @Dependency(\.analyticsClient) private var analyticsClient
  /// Serialized off-main writer that merges per-worktree layout changes into
  /// `layouts.json` without clobbering keys it isn't carrying. Built from the
  /// dependency context at init so async flushes use the same storage the test
  /// or app configured, not whatever context happens to be current at flush.
  ///
  /// Every layout write is built from the app's state and put on the writer's
  /// serial queue in the same main-actor turn (`enqueue`, or `flushSync` at
  /// quit). Nothing built ever waits on this side, in a task or behind
  /// another write, so the queue's order is the order the states existed in
  /// and a later state can never be overwritten by an earlier one. The only
  /// thing that waits here is a debounce timer, which carries no record.
  @ObservationIgnored let layoutsWriter: LayoutsIncrementalWriter
  /// Per-worktree debounce timers for incremental layout saves.
  @ObservationIgnored private var layoutDirtyTasks: [LayoutID: Task<Void, Never>] = [:]
  /// Sleeps the incremental-save debounce window; injected so tests drive it.
  @ObservationIgnored private let layoutDebounceSleep: @Sendable (Duration) async throws -> Void
  /// Debounce window before an incremental layout snapshot is flushed.
  private static let layoutDebounceDuration: Duration = .seconds(1)
  private static let scrollbackPersistInterval: Duration = .seconds(30)
  @ObservationIgnored private var scrollbackPersistTask: Task<Void, Never>?
  @ObservationIgnored private(set) var liveZmxSessionNames: Set<String>?
  private(set) var hasResolvedLiveZmxSessions: Bool
  @ObservationIgnored private var fullyPrunedRestoreIDs: Set<LayoutID> = []
  /// Input asked for a surface that was not live then, typed when it spawns.
  @ObservationIgnored private var pendingSurfaceInput: [UUID: String] = [:]
  /// Remote hosts of tasks removed when their last tab closed. The close's
  /// session kill runs after the host is gone and still has to reach it.
  @ObservationIgnored private var remoteHostsOfEmptiedTasks: [LayoutID: RemoteHost] = [:]
  /// Tasks whose debounce timer a quit cancelled before it fired. The
  /// quit-time save writes them as they are now, hosted or not.
  @ObservationIgnored private var cancelledSaves: Set<LayoutID> = []
  /// Reads the freshest `agentsBySurface` at flush time so incremental captures
  /// embed live badge records instead of the empty default.
  var currentAgentsBySurface: (() -> [UUID: [TerminalLayoutSnapshot.SurfaceAgentRecord]])?
  /// Holds `.idle` long enough to collapse PostToolUse/PreToolUse busy/idle alternation
  /// into a sustained busy; stays sub-perceptible for the badge clearing at end-of-session.
  private static let idleHookDebounceDuration: Duration = .milliseconds(400)

  private struct IdleDebounceKey: Hashable {
    let surfaceID: UUID
    let agent: SkillAgent
  }

  /// Identity for a latest-wins event. Two events sharing a key carry the same
  /// piece of state, so an identical repeat is a no-op and is dropped.
  private enum CoalesceKey: Hashable {
    case worktreeProjection(Worktree.ID)
    case runStatus(Worktree.ID)
    case focus(LayoutID)
    case notificationIndicator
    case hasAnySurface
  }

  /// Non-nil for state events that are safe to coalesce by identity. Lifecycle /
  /// one-shot events (tab create / close / remove, notifications, script
  /// completion, command-palette, teardown) return nil and are never dropped.
  private static func coalesceKey(for event: TerminalClient.Event) -> CoalesceKey? {
    switch event {
    case .worktreeProjectionChanged(let worktreeID, _): .worktreeProjection(worktreeID)
    case .runStatusChanged(let worktreeID, _): .runStatus(worktreeID)
    case .focusChanged(let worktreeID, _): .focus(worktreeID)
    case .notificationIndicatorChanged: .notificationIndicator
    case .terminalHasAnySurfaceChanged: .hasAnySurface
    default: nil
    }
  }

  /// Compact identity for a backpressure-drop log. Strips the payload-heavy
  /// cases (projections / notification bodies) to their key ids so a drop storm
  /// can't flood the log; the rest carry small payloads and describe themselves.
  private static func label(for event: TerminalClient.Event) -> String {
    switch event {
    case .worktreeProjectionChanged(let worktreeID, _): "worktreeProjectionChanged(\(worktreeID))"
    case .notificationReceived(let worktreeID, let surfaceID, _, _, _):
      "notificationReceived(\(worktreeID), surface: \(surfaceID))"
    default: String(describing: event)
    }
  }

  var selectedLayoutID: LayoutID?
  /// The resolved background of the focused surface in the selected worktree
  /// (OSC 11 override or theme fallback). Single source for the window tint,
  /// `window.appearance`, and the toolbar title's color scheme.
  private(set) var focusedSurfaceBackground: NSColor {
    didSet {
      let scheme = Self.colorScheme(for: focusedSurfaceBackground)
      guard scheme != focusedSurfaceColorScheme else { return }
      focusedSurfaceColorScheme = scheme
    }
  }
  /// Light/Dark of `focusedSurfaceBackground`; SwiftUI scheme readers observe
  /// this instead of the color so same-scheme shade changes skip them.
  private(set) var focusedSurfaceColorScheme: ColorScheme
  /// Bumped on every Ghostty config reload. Views that read config-derived
  /// colors (split divider, unfocused-split overlay) observe this so they
  /// re-render even when the focused background is unchanged and its dedup
  /// suppresses a background post.
  private(set) var configGeneration = 0
  @ObservationIgnored
  private nonisolated(unsafe) var runtimeObservers: [NSObjectProtocol] = []
  /// Deeplink URL received from the CLI via socket. Second parameter is the client FD for response.
  var onDeeplinkCommand: ((URL, Int32) -> Void)?
  /// Query received from the CLI via socket. Parameters: resource name, params, client FD.
  var onQuery: ((String, [String: String], Int32) -> Void)?

  init<C: Clock<Duration>>(
    runtime: GhosttyRuntime,
    socketServer: AgentHookSocketServer? = nil,
    clock: C = ContinuousClock(),
    eventBufferCap: Int = WorktreeTerminalManager.defaultEventBufferCap,
    surfaceBindingActionPerformer: ((GhosttySurfaceView, String) -> Void)? = nil
  ) {
    self.eventBufferCap = eventBufferCap
    self.runtime = runtime
    self.surfaceBindingActionPerformer = surfaceBindingActionPerformer
    let background = runtime.backgroundColor()
    self.focusedSurfaceBackground = background
    self.focusedSurfaceColorScheme = Self.colorScheme(for: background)
    self.hookEventSleep = { duration in try await clock.sleep(for: duration) }
    self.layoutDebounceSleep = { duration in try await clock.sleep(for: duration) }
    self.clock = clock
    @Dependency(\.zmxClient) var initialZmxClient
    let zmxBundled = initialZmxClient.isBundled()
    self.hasResolvedLiveZmxSessions = !zmxBundled
    self.liveZmxSessionNames = zmxBundled ? nil : []
    @Dependency(\.defaultAppStorage) var defaultAppStorage
    self.layoutsWriter = LayoutsIncrementalWriter(
      store: LayoutsUserDefaultsStore(defaults: defaultAppStorage)
    )
    self.scrollbackPersistTask = Task { [weak self] in
      while !Task.isCancelled {
        try? await clock.sleep(for: Self.scrollbackPersistInterval)
        guard !Task.isCancelled else { return }
        await self?.saveScrollbackFilesCooperatively()
      }
    }
    paneWindows.terminalManager = self
    // A theme reload changes the fallback and every non-OSC surface background.
    runtimeObservers.append(
      NotificationCenter.default.addObserver(
        forName: .ghosttyRuntimeConfigDidChange,
        object: runtime,
        queue: .main
      ) { [weak self] _ in
        Task { @MainActor [weak self] in
          guard let self else { return }
          self.configGeneration &+= 1
          self.refreshFocusedSurfaceBackground()
        }
      }
    )
    let resolvedServer = socketServer ?? AgentHookSocketServer()
    guard resolvedServer.socketPath != nil else {
      self.socketServer = nil
      terminalLogger.warning("Agent hook socket server unavailable")
      return
    }
    self.socketServer = resolvedServer
    configureSocketServer(resolvedServer)
  }

  isolated deinit {
    scrollbackPersistTask?.cancel()
    for task in pendingIdleHookEvents.values { task.cancel() }
    for task in layoutDirtyTasks.values { task.cancel() }
    for observer in runtimeObservers {
      NotificationCenter.default.removeObserver(observer)
    }
  }

  private func configureSocketServer(_ server: AgentHookSocketServer) {
    server.onCommand = { [weak self] deeplinkURL, clientFD in
      guard let handler = self?.onDeeplinkCommand else {
        AgentHookSocketServer.sendCommandResponse(clientFD: clientFD, ok: false, error: "Not ready.")
        return
      }
      handler(deeplinkURL, clientFD)
    }
    server.onQuery = { [weak self] resource, params, clientFD in
      guard let handler = self?.onQuery else {
        AgentHookSocketServer.sendCommandResponse(clientFD: clientFD, ok: false, error: "Not ready.")
        return
      }
      handler(resource, params, clientFD)
    }
  }

  /// Holds `.idle` for a debounce window so PostToolUse / PreToolUse storms don't flap downstream UI.
  /// Applies the idle debounce before the OSC-sourced event lands in TCA.
  private func dispatchHookEvent(_ event: AgentHookEvent) {
    guard let agent = SkillAgent(rawValue: event.agent) else {
      applyHookEvent(event)
      return
    }
    let key = IdleDebounceKey(surfaceID: event.surfaceID, agent: agent)
    pendingIdleHookEvents.removeValue(forKey: key)?.cancel()
    guard event.eventName == .idle else {
      applyHookEvent(event)
      return
    }
    let sleep = hookEventSleep
    pendingIdleHookEvents[key] = Task { [weak self] in
      try? await sleep(Self.idleHookDebounceDuration)
      // MainActor serializes the resume; this task can't race with another
      // dispatch on the same key (cancel-on-new-event is the only way to
      // interleave, and it sets isCancelled before we get here).
      guard !Task.isCancelled, let self else { return }
      self.applyHookEvent(event)
      self.pendingIdleHookEvents.removeValue(forKey: key)
    }
  }

  private func cancelPendingIdleHooks(forSurfaceIDs surfaceIDs: Set<UUID>) {
    let stale = pendingIdleHookEvents.keys.filter { surfaceIDs.contains($0.surfaceID) }
    for key in stale {
      pendingIdleHookEvents.removeValue(forKey: key)?.cancel()
    }
  }

  private func applyHookEvent(_ event: AgentHookEvent) {
    emit(.agentHookEventReceived(event))
  }

  #if DEBUG
    /// Count of idle-hook debounce tasks still scheduled (test-only). A clock-awoken
    /// resume removes its key only after it emits, so a non-zero count means a
    /// pending idle event has not yet landed in the stream.
    var pendingIdleHookCountForTesting: Int { pendingIdleHookEvents.count }

    /// Directories for layouts no task, mint or removal names (test-only).
    /// The app mints every first tab, so a manager test that opens a layout
    /// without going through the reducer seeds it here instead; the delivery
    /// rule reads it as state, never from the command.
    @ObservationIgnored private var seededDirectoriesForTesting: [LayoutID: DirectoryContext] = [:]

    func seedDirectoryForTesting(_ layoutID: LayoutID, context: DirectoryContext) {
      seededDirectoriesForTesting[layoutID] = context
    }
  #endif

  /// The directory a creating command on a layout that no task, mint or
  /// removal names may use. None in the app: every first tab is minted.
  private func unmintedDirectory(_ layoutID: LayoutID) -> DirectoryContext? {
    #if DEBUG
      return seededDirectoriesForTesting[layoutID]
    #else
      return nil
    #endif
  }

  // MARK: - CLI queries.

  // Each takes the layout the app layer resolved the command to: which task a
  // directory, task or tab id means is decided there, in one place.

  func listTabs(layoutID: LayoutID) -> [[String: String]]? {
    guard let layoutState = layoutState(for: layoutID) else { return nil }
    let layout = layoutState.layout
    let focusedTabID = layout.focusedPaneID.flatMap { layout.panes[id: $0]?.selectedTabID }
    return layout.panes.flatMap { pane in
      pane.tabs.map { tab in
        var entry = ["id": tab.id.rawValue.uuidString]
        if tab.id == focusedTabID { entry["focused"] = "1" }
        return entry
      }
    }
  }

  func listSurfaces(layoutID: LayoutID, tabID tabUUID: UUID) -> [[String: String]]? {
    guard let layoutState = layoutState(for: layoutID),
      let tab = layoutState.layout.pane(containingTab: TabID(rawValue: tabUUID))?
        .tabs[id: TabID(rawValue: tabUUID)]
    else { return nil }
    // One content per tab; it is always the focused one.
    return [["id": tab.content.id.rawValue.uuidString, "focused": "1"]]
  }

  func handleCommand(_ command: TerminalClient.Command) {
    if handleTabCommand(command) {
      return
    }
    if handleBindingActionCommand(command) {
      return
    }
    if handleSearchCommand(command) {
      return
    }
    handleManagementCommand(command)
  }

  // swiftlint:disable:next function_parameter_count
  private func scheduleTabCreation(  // swiftlint:disable:this function_parameter_count
    in layoutID: LayoutID,
    runSetupScriptIfNew: Bool,
    input: String?,
    tabID: UUID?,
    customTitle: String?,
    focusing: Bool,
    anchor: UUID? = nil
  ) {
    Task {
      // Decided in the turn the creation runs, after the hop: a task closed
      // or merged away meanwhile is not brought back by its own new tab.
      guard
        let context = deliveryContext(for: layoutID, creating: true, command: "createTab")
      else {
        emitTabCreationFailure(for: layoutID, attemptedID: tabID ?? UUID(), isInitialTab: false)
        return
      }
      createTabAsync(
        in: layoutID, context: context,
        runSetupScriptIfNew: runSetupScriptIfNew,
        initialInput: input,
        tabID: tabID,
        customTitle: customTitle,
        focusing: focusing,
        anchor: anchor
      )
    }
  }

  /// What a command's layout is when the command lands, read from the store
  /// now, never from the context the command carried (that was computed
  /// before the boundary). A task that exists answers with its own directory
  /// as it is now; a non-creating command also needs it to hold a tab, and a
  /// creating one needs that directory to still be live when the roster lists
  /// it (an archived, missing or terminating row gets no new tab; an orphan
  /// keeps its recorded directory), the same rule a new task's launch applies.
  /// A creating command on a layout that is no task yet is a first tab: the
  /// mint it was asked for must still name a live roster row. Every first
  /// tab the app sends is minted, so a layout the app never heard of (no
  /// task, no mint, not removed) has nothing current to decide against and
  /// is refused; only a test seed answers for it. A blocking script names its kind:
  /// the delete and archive scripts run inside the row phase a plain creation
  /// would refuse as terminating, so they are permitted in exactly that phase
  /// and refused in any other. Nil refuses: no host, layout or tab.
  private func deliveryContext(
    for layoutID: LayoutID, creating: Bool, script: BlockingScriptKind? = nil, command: StaticString
  ) -> DirectoryContext? {
    guard let appStore else {
      terminalLogger.info("\(command): no store to decide \(layoutID) against; nothing attached.")
      return nil
    }
    let context: DirectoryContext? = appStore.withState { state in
      guard !state.terminals.removedLayoutIDs.contains(layoutID) else { return nil }
      if AppFeature.hasTask(layoutID, state: state) {
        if let script { return AppFeature.scriptTaskDirectory(layoutID, kind: script, state: state) }
        if creating { return AppFeature.liveTaskDirectory(layoutID, state: state) }
        guard taskHoldsTabs(layoutID) else { return nil }
        return AppFeature.taskContext(layoutID, state: state)
      }
      guard creating else { return nil }
      if let pending = state.pendingTaskLaunches.first(where: { $0.layoutID == layoutID }) {
        if let script { return AppFeature.scriptDirectory(pending.directoryID, kind: script, state: state) }
        return AppFeature.rosterDirectory(pending.directoryID, state: state)
      }
      return unmintedDirectory(layoutID)
    }
    if context == nil {
      terminalLogger.info("\(command): \(layoutID) is no live target any more; nothing attached or created.")
    }
    return context
  }

  /// Decided here, in the turn the command lands, not when the directory was
  /// picked: the source is resolved again by its own rule (a roster row must
  /// still be a live roster entry, a task's directory is re-read while the
  /// task exists) and anything else gets nothing, no host, layout or tab.
  /// The destination is decided too: a layout removed since the command was
  /// sent (a minted first tab closed before its sibling landed) is never
  /// brought back, and a task that exists takes the tab only on its own
  /// directory. A fresh mint has no record and is created. No further hop
  /// follows, so nothing can change between this check and the creation.
  /// With no store to ask, nothing is created.
  private func createTaskTab(
    in layoutID: LayoutID, source: NewTaskSource, input: String?, runSetupScriptIfNew: Bool, focusing: Bool
  ) {
    let context: DirectoryContext? = appStore?.withState { state in
      guard !state.terminals.removedLayoutIDs.contains(layoutID),
        let context = AppFeature.launchDirectory(for: source, state: state)
      else { return nil }
      guard AppFeature.hasTask(layoutID, state: state) else { return context }
      guard let own = AppFeature.taskContext(layoutID, state: state),
        own.worktreeID == context.worktreeID, own.host == context.host
      else { return nil }
      return context
    }
    guard let context else {
      terminalLogger.info(
        "createTaskTab: \(String(describing: source)) into \(layoutID) is not live any more; nothing created.")
      return
    }
    createTabAsync(
      in: layoutID, context: context, runSetupScriptIfNew: runSetupScriptIfNew, initialInput: input, focusing: focusing)
  }

  // swiftlint:disable:next cyclomatic_complexity
  private func handleTabCommand(_ command: TerminalClient.Command) -> Bool {
    switch command {
    case .createTab(let layoutID, _, let runSetupScriptIfNew, let id, let title, let focusing, let anchor):
      scheduleTabCreation(
        in: layoutID, runSetupScriptIfNew: runSetupScriptIfNew, input: nil,
        tabID: id, customTitle: title, focusing: focusing, anchor: anchor)
    case .createTabWithInput(
      let layoutID, _, let input, let runSetupScriptIfNew, let id, let title, let focusing, let anchor
    ):
      scheduleTabCreation(
        in: layoutID, runSetupScriptIfNew: runSetupScriptIfNew, input: input,
        tabID: id, customTitle: title, focusing: focusing, anchor: anchor)
    case .createTaskTab(let layoutID, let source, let input, let runSetupScriptIfNew, let focusing):
      createTaskTab(
        in: layoutID, source: source, input: input, runSetupScriptIfNew: runSetupScriptIfNew, focusing: focusing)
    case .openFileWithScript(let layoutID, _, let input):
      openFileWithScript(in: layoutID, input: input)
    case .ensureInitialTab(let layoutID, _, let runSetupScriptIfNew, let focusing):
      ensureInitialTab(in: layoutID, runSetupScriptIfNew: runSetupScriptIfNew, focusing: focusing)
    case .showTask(let layoutID, let context, let focusing):
      showTask(layoutID, context: context, focusing: focusing)
    case .stopRunScript(let layoutID, let context, let focusing):
      stopBlockingScripts(in: layoutID, context: context) { host in
        self.closeBlockingTabs(in: layoutID, context: context, host: host, focusing: focusing) { $0.isRunKind }
      }
    case .stopScript(let layoutID, let context, let definitionID, let focusing):
      stopBlockingScripts(in: layoutID, context: context) { host in
        self.closeBlockingTabs(in: layoutID, context: context, host: host, focusing: focusing) { kind in
          guard case .script(let definition) = kind else { return false }
          return definition.id == definitionID
        }
      }
    case .runBlockingScript(let layoutID, _, let kind, let script, let focusing):
      runBlockingScript(in: layoutID, kind: kind, script: script, focusing: focusing)
    case .closeFocusedTab(let layoutID, _), .closeFocusedSurface(let layoutID, _):
      guard let tab = existingHost(for: layoutID, command: "close")?.focusedTab else { break }
      markUserCloseIntent(worktreeID: layoutID, surfaceIDs: [tab.content.id.rawValue])
      sendLayout(layoutID, .contentRequestedClose(content: tab.content.id, scope: .tab))
    case .beginTabRename(let layoutID, _, let tabID):
      guard let host = existingHost(for: layoutID, command: "beginTabRename"),
        let target = tabID ?? host.focusedTab?.id
      else { break }
      sendLayout(layoutID, .beginTabRename(id: target))
    case .renameTab(let layoutID, let tabID, let title):
      let tab = layoutState(for: layoutID)?.layout.pane(containingTab: tabID)?.tabs[id: tabID]
      let applied = tab != nil && tab?.isLocked != true
      if applied {
        sendLayout(layoutID, .renameTab(id: tabID, title: title))
      }
      emit(.tabRenamed(layoutID: layoutID, tabID: tabID, applied: applied))
    case .selectTab(let layoutID, _, let tabID):
      guard existingTask(layoutID, command: "selectTab") else { break }
      sendLayout(layoutID, .wakeTab(id: tabID))
      sendLayout(layoutID, .selectTab(id: tabID))
      existingHost(for: layoutID, command: "selectTab")?.focusSelectedTab()
    case .selectTabAtIndex(let layoutID, let index):
      selectTab(atIndex: index, in: layoutID)
    case .selectRelativeTab(let layoutID, let forward):
      selectRelativeTab(forward: forward, in: layoutID)
    case .focusSurface(let layoutID, let context, let tabID, let surfaceID, let input):
      focusSurface(in: layoutID, context: context, tabID: tabID, surfaceID: surfaceID, input: input)
    case .splitSurface(
      let layoutID, let context, let tabID, let surfaceID, let direction, let input, let id, let focusing
    ):
      splitSurface(
        in: layoutID, context: context, tabID: tabID, surfaceID: surfaceID, direction: direction,
        input: input, id: id, focusing: focusing)
    case .destroyTab(let layoutID, let tabID, let focusing):
      guard layoutState(for: layoutID)?.layout.pane(containingTab: tabID) != nil else {
        terminalLogger.warning("destroyTab: tab \(tabID.rawValue) not found in worktree \(layoutID).")
        // Already gone, so the close goal is met: resolve the ack instead of timing out.
        emit(.tabRemoved(layoutID: layoutID, tabID: tabID))
        break
      }
      _ = focusing
      markUserCloseIntent(worktreeID: layoutID, tabID: tabID)
      sendLayout(layoutID, .closeTab(id: tabID))
      emit(.tabRemoved(layoutID: layoutID, tabID: tabID))
    case .destroySurface(let layoutID, _, let tabID, let surfaceID, let focusing):
      guard let host = existingHost(for: layoutID, command: "destroySurface") else { break }
      // Surface-first: the surface's actual owner wins over the tab hint.
      guard let owningTab = host.tabID(containing: surfaceID) ?? presentTab(tabID, in: layoutID) else {
        terminalLogger.warning("destroySurface: surface \(surfaceID) not found in worktree \(layoutID).")
        // Don't synthesize a `surfacesClosed` here: it drives global presence
        // cleanup keyed by surface id, which would drop a duplicate id live in
        // another worktree. The rare validated-then-vanished race falls to the
        // ack watchdog instead.
        break
      }
      markUserCloseIntent(worktreeID: layoutID, surfaceIDs: [surfaceID])
      sendLayout(layoutID, .wakeTab(id: owningTab))
      if focusing {
        sendLayout(layoutID, .selectTab(id: owningTab))
      }
      sendLayout(layoutID, .closeTab(id: owningTab))
      emit(.tabRemoved(layoutID: layoutID, tabID: owningTab))
    default:
      return false
    }
    return true
  }

  /// Selects the tab at a 1-based index, clamped to the strip, matching Ghostty
  /// goto_tab semantics.
  private func selectTab(atIndex index: Int, in layoutID: LayoutID) {
    guard let layout = layoutState(for: layoutID)?.layout,
      let focusedPane = layout.focusedPaneID.flatMap({ layout.panes[id: $0] }),
      !focusedPane.tabs.isEmpty
    else { return }
    let target = focusedPane.tabs[min(max(index, 1), focusedPane.tabs.count) - 1]
    sendLayout(layoutID, .wakeTab(id: target.id))
    sendLayout(layoutID, .selectTab(id: target.id))
  }

  /// Selects the next (or previous) tab in the focused pane, wrapping around.
  private func selectRelativeTab(forward: Bool, in layoutID: LayoutID) {
    guard let layout = layoutState(for: layoutID)?.layout,
      let focusedPane = layout.focusedPaneID.flatMap({ layout.panes[id: $0] }),
      focusedPane.tabs.count > 1,
      let selectedID = focusedPane.selectedTabID,
      let index = focusedPane.tabs.index(id: selectedID)
    else { return }
    let count = focusedPane.tabs.count
    let targetIndex = forward ? (index + 1) % count : (index - 1 + count) % count
    let target = focusedPane.tabs[targetIndex]
    sendLayout(layoutID, .wakeTab(id: target.id))
    sendLayout(layoutID, .selectTab(id: target.id))
  }

  /// Focuses the next (or previous) pane in visual tree order, wrapping around.
  /// Windowed panes are placeholders in the tree, so they are skipped like `focusSplit` does.
  private func focusRelativePane(forward: Bool, in layoutID: LayoutID) {
    guard let state = layoutState(for: layoutID) else { return }
    let layout = state.layout
    let leaves = layout.tree.leaves().filter { !state.windowedPaneIDs.contains($0) }
    guard leaves.count > 1,
      let focusedID = layout.focusedPaneID,
      let index = leaves.firstIndex(of: focusedID)
    else { return }
    let count = leaves.count
    let target = leaves[forward ? (index + 1) % count : (index - 1 + count) % count]
    if let selectedTab = layout.panes[id: target]?.selectedTabID {
      sendLayout(layoutID, .wakeTab(id: selectedTab))
    }
    sendLayout(layoutID, .focusPane(.pane(target)))
  }

  /// The tab ID when it exists in the worktree's layout, else nil.
  private func presentTab(_ tabID: TabID, in worktreeID: LayoutID) -> TabID? {
    layoutState(for: worktreeID)?.layout.pane(containingTab: tabID) != nil ? tabID : nil
  }

  private func owningTab(of surfaceID: UUID, in layoutID: LayoutID) -> TabID? {
    layoutState(for: layoutID)?.layout.tab(containingContent: ContentID(rawValue: surfaceID))?.tab.id
  }

  private func handleSearchCommand(_ command: TerminalClient.Command) -> Bool {
    switch command {
    case .startSearch(let layoutID, _):
      existingHost(for: layoutID, command: "startSearch")?
        .performBindingActionOnFocusedSurface("start_search")
    case .searchSelection(let layoutID, _):
      existingHost(for: layoutID, command: "searchSelection")?
        .performBindingActionOnFocusedSurface("search_selection")
    case .navigateSearchNext(let layoutID, _):
      existingHost(for: layoutID, command: "navigateSearchNext")?
        .navigateSearchOnFocusedSurface(.next)
    case .navigateSearchPrevious(let layoutID, _):
      existingHost(for: layoutID, command: "navigateSearchPrevious")?
        .navigateSearchOnFocusedSurface(.previous)
    case .createTab, .createTabWithInput, .createTaskTab, .openFileWithScript, .ensureInitialTab, .showTask,
      .stopRunScript,
      .stopScript,
      .runBlockingScript, .closeFocusedTab, .closeFocusedSurface, .performBindingAction,
      .performBindingActionOnSurface, .selectTab, .selectTabAtIndex, .selectRelativeTab, .focusSurface, .splitSurface,
      .destroyTab, .destroySurface, .renameTab, .setImagePasteAgents, .prune, .removeLayouts,
      .setNotificationsEnabled, .enforceNotificationRetentionLimit, .setSelectedLayoutID, .selectLayout,
      .followFirstTab,
      .beginTabRename,
      .setTerminalHibernationEnabled, .toggleWindowModeForFocusedPane,
      .splitFocusedPane, .focusSplit, .focusRelativePane, .toggleSplitZoom, .equalizeSplits,
      .splitPane, .focusPane, .closePane, .toggleZoomPane, .toggleWindowModeForPane, .moveTabToSplit,
      .transferTabs:
      return false
    }
    return true
  }

  private func handleBindingActionCommand(_ command: TerminalClient.Command) -> Bool {
    switch command {
    case .splitFocusedPane(let layoutID, let direction):
      sendFocusedContentLayoutAction(layoutID) {
        .contentRequestedSplit(content: $0, direction: direction.newSplitDirection)
      }
    case .focusSplit(let layoutID, let direction):
      sendFocusedContentLayoutAction(layoutID) {
        .contentRequestedFocusSplit(content: $0, direction: direction.focusSplitDirection)
      }
    case .focusRelativePane(let layoutID, let forward):
      focusRelativePane(forward: forward, in: layoutID)
    case .toggleSplitZoom(let layoutID):
      sendFocusedContentLayoutAction(layoutID) { .contentRequestedToggleZoom(content: $0) }
    case .equalizeSplits(let layoutID):
      sendLayout(layoutID, .equalizePanes)
    case .splitPane(let layoutID, let context, let token, let direction, let input, let id, let focusing):
      splitPane(
        in: layoutID, context: context, paneToken: token, direction: direction, input: input, id: id, focusing: focusing
      )
    case .focusPane(let layoutID, let paneToken):
      focusPane(in: layoutID, paneToken: paneToken)
    case .closePane(let layoutID, let token):
      closePane(in: layoutID, paneToken: token)
    case .toggleZoomPane(let layoutID, let token):
      toggleZoomPane(in: layoutID, paneToken: token)
    case .toggleWindowModeForPane(let layoutID, let token):
      toggleWindowModeForPane(in: layoutID, paneToken: token)
    case .moveTabToSplit(let layoutID, let tabID, let direction, let focusing):
      moveTabToSplit(in: layoutID, tabID: tabID, direction: direction, focusing: focusing)
    case .performBindingAction(let layoutID, _, let action):
      existingHost(for: layoutID, command: "performBindingAction")?
        .performBindingActionOnFocusedSurface(action)
    case .performBindingActionOnSurface(let layoutID, _, let surfaceID, let action):
      existingHost(for: layoutID, command: "performBindingActionOnSurface")?
        .performBindingAction(action, onSurfaceID: surfaceID)
    case .setImagePasteAgents(let surfaceID, let agents):
      setImagePasteAgents(agents, onSurfaceID: surfaceID)
    case .createTab, .createTabWithInput, .createTaskTab, .openFileWithScript, .ensureInitialTab, .showTask,
      .stopRunScript,
      .stopScript,
      .runBlockingScript, .closeFocusedTab, .closeFocusedSurface, .startSearch, .searchSelection,
      .navigateSearchNext, .navigateSearchPrevious, .selectTab, .selectTabAtIndex, .selectRelativeTab,
      .focusSurface, .splitSurface, .destroyTab, .destroySurface, .renameTab, .prune, .removeLayouts,
      .setNotificationsEnabled, .enforceNotificationRetentionLimit, .setSelectedLayoutID, .selectLayout,
      .followFirstTab,
      .beginTabRename,
      .setTerminalHibernationEnabled, .toggleWindowModeForFocusedPane, .transferTabs:
      return false
    }
    return true
  }

  private func setImagePasteAgents(_ agents: Set<SkillAgent>, onSurfaceID surfaceID: UUID) {
    for host in hosts.values where host.setImagePasteAgents(agents, onSurfaceID: surfaceID) {
      return
    }
  }

  private func handleManagementCommand(_ command: TerminalClient.Command) {
    switch command {
    case .prune:
      prune()
    case .removeLayouts(let directoryID):
      removeLayouts(forDirectory: directoryID)
    case .transferTabs(let from, let target, let context, let request):
      transferTabs(from: from, into: target, context: context, request: request)
    case .setNotificationsEnabled(let enabled):
      setNotificationsEnabled(enabled)
    case .enforceNotificationRetentionLimit:
      enforceNotificationRetentionLimit()
    case .setTerminalHibernationEnabled:
      sendTerminals(.hibernationPolicyChanged)
    case .toggleWindowModeForFocusedPane(let layoutID):
      toggleWindowModeForFocusedPane(of: layoutID)
    case .setSelectedLayoutID(let id):
      // Decided here, not when the task was picked: one removed or emptied
      // since must not be selected back over the task that took its tabs,
      // nor re-enter the selection history its removal cleared.
      if let id, appStore?.withState({ AppFeature.taskHoldsTabs(id, state: $0) }) == false {
        terminalLogger.info("setSelectedLayoutID: task \(id) holds no tab any more; nothing selected.")
        return
      }
      selectLayout(id)
    case .followFirstTab(let id, let directoryID):
      // Decided here, not when the tab appeared: the user may have selected
      // another directory or picked a task since.
      let follows =
        appStore?.withState { state in
          state.repositories.selectedWorktreeID == directoryID && state.repositories.selectedTaskID == nil
            && AppFeature.taskHoldsTabs(id, onDirectory: directoryID, state: state)
        } ?? false
      guard follows else {
        terminalLogger.info("followFirstTab: \(directoryID) is not the bare selection any more; nothing shown.")
        return
      }
      selectLayout(id)
    case .selectLayout(let id, let directoryID):
      selectLayout(selection(id, forDirectory: directoryID))
    case .createTab, .createTabWithInput, .createTaskTab, .openFileWithScript, .ensureInitialTab, .showTask,
      .stopRunScript,
      .stopScript,
      .runBlockingScript, .closeFocusedTab, .closeFocusedSurface, .performBindingAction,
      .performBindingActionOnSurface, .setImagePasteAgents, .startSearch, .searchSelection, .navigateSearchNext,
      .navigateSearchPrevious, .selectTab, .selectTabAtIndex, .selectRelativeTab, .focusSurface,
      .splitSurface, .destroyTab, .destroySurface, .renameTab, .beginTabRename,
      .splitFocusedPane, .focusSplit, .focusRelativePane, .toggleSplitZoom, .equalizeSplits,
      .splitPane, .focusPane, .closePane, .toggleZoomPane, .toggleWindowModeForPane, .moveTabToSplit:
      assertionFailure("Unhandled terminal command reached management handler: \(command)")
    }
  }

  /// The layout a directory's selection means at delivery, by the rule the
  /// reducer picked it with: the task named while it still holds a tab on
  /// the directory, else what the directory shows now, which is a task that
  /// holds tabs or, when none does, the layout its first tab lands in (the
  /// own key, or an emptied task that still lists a session). A task that
  /// lost its tabs since the pick is never selected over the one that took
  /// them, whether it was removed or kept as a dormant layout.
  private func selection(_ layoutID: LayoutID?, forDirectory directoryID: Worktree.ID) -> LayoutID? {
    guard let appStore else { return layoutID }
    return appStore.withState { state in
      if let layoutID, AppFeature.taskHoldsTabs(layoutID, onDirectory: directoryID, state: state) { return layoutID }
      let shown =
        state.shownTask(forDirectory: directoryID) ?? state.terminals.landingLayoutID(forDirectory: directoryID)
      if shown != layoutID {
        let asked = layoutID?.description ?? "nil"
        terminalLogger.info(
          "selectLayout: \(asked) is no task on \(directoryID) any more; it shows \(shown?.description ?? "nothing").")
      }
      return shown
    }
  }

  /// Moves the selection, occluding the layout left and waking the one shown.
  private func selectLayout(_ id: LayoutID?) {
    if let id { provisionHydratedTask(id) }
    guard id != selectedLayoutID else { return }
    if let previousID = selectedLayoutID, let previousHost = hosts[previousID] {
      rememberFocusedZoom(of: previousHost)
      previousHost.setAllSurfacesOccluded()
      previousHost.forgetLastEmittedFocus()
      previousHost.setWorktreeSelected(false)
      lastEmittedCoalescable.removeValue(forKey: .focus(previousID))
      markLayoutDirty(worktreeID: previousID)
    }
    selectedLayoutID = id
    id.flatMap { hosts[$0] }?.setWorktreeSelected(true)
    // Deselecting arms grace timers, selecting wakes the visible tabs; the
    // reducer owns both through the selection action.
    sendTerminals(.selectedLayoutChanged(id))
    // A sidebar click never hands AppKit focus to the terminal, so no focus
    // event fires; refresh here or the window keeps the previous tint.
    refreshFocusedSurfaceBackground()
    terminalLogger.info("Selected layout \(id?.description ?? "nil")")
  }

  /// Toggles window mode for the worktree's focused pane. A key pane window
  /// (or its palette child) wins over the selected worktree, so the command
  /// returns THAT pane inline.
  private func toggleWindowModeForFocusedPane(of layoutID: LayoutID) {
    let keyPaneWindow = (NSApp.keyWindow as? PaneWindow) ?? (NSApp.keyWindow?.parent as? PaneWindow)
    if let keyPaneWindow, let worktreeID = keyPaneWindow.hostedWorktreeID,
      let paneID = keyPaneWindow.hostedPaneID
    {
      sendLayout(worktreeID, .exitWindowMode(paneID: paneID))
      return
    }
    guard let layout = layoutState(for: layoutID) else {
      terminalLogger.warning("toggleWindowMode: no layout state for \(layoutID).")
      return
    }
    guard let paneID = layout.layout.focusedPaneID else {
      terminalLogger.debug("toggleWindowMode: no focused pane in \(layoutID).")
      return
    }
    let action: LayoutFeature.Action =
      layout.windowedPaneIDs.contains(paneID)
      ? .exitWindowMode(paneID: paneID)
      : .enterWindowMode(paneID: paneID)
    sendLayout(layoutID, action)
  }

  /// The content's OSC 11 background, nil when unset or unmounted.
  func surfaceBackground(forContent contentID: ContentID) -> NSColor? {
    guard let surface = ContentRuntime.liveValue.renderer(for: contentID) as? GhosttySurfaceView else {
      return nil
    }
    let state = surface.bridge.state
    return Self.osc11BackgroundColor(
      kind: state.colorChangeKind,
      red: state.colorChangeR,
      green: state.colorChangeG,
      blue: state.colorChangeB
    )
  }

  func eventStream() -> AsyncStream<TerminalClient.Event> {
    eventContinuation?.finish()
    let (stream, continuation) = AsyncStream.makeStream(
      of: TerminalClient.Event.self,
      bufferingPolicy: .bufferingNewest(eventBufferCap)
    )
    eventContinuation = continuation
    lastNotificationIndicatorCount = nil
    // Reset dedup state before replaying so the replay re-seeds both caches; a
    // fresh subscriber then has the latest value recorded for every key.
    lastEmittedProjections.removeAll()
    lastEmittedCoalescable.removeAll()
    pendingShedProjectionReplays.removeAll()
    if !pendingEvents.isEmpty {
      let bufferedEvents = pendingEvents
      pendingEvents.removeAll()
      for event in bufferedEvents {
        // Re-emitted fresh below, so drop the buffered copy.
        if case .notificationIndicatorChanged = event {
          continue
        }
        // Route through emit() (not a raw yield) so a coalescable buffered event
        // seeds lastEmittedCoalescable and the first identical live event dedups.
        emit(event)
      }
    }
    emitNotificationIndicatorCountIfNeeded()
    // Seed hasAny so a new subscriber starts at the correct value.
    lastEmittedHasAnyTerminalSurface = false
    emitHasAnyTerminalSurfaceIfNeeded()
    // Seed each worktree's projection so rows attached after the stream start
    // pick up the current snapshot (otherwise they'd stay default until the
    // next mutation).
    for directoryID in Set(hosts.values.map(\.worktreeID)) { emitProjection(forDirectory: directoryID) }
    return stream
  }

  /// The app-layer seam, for the entry points that still arrive with a
  /// directory id: the task the directory means, nil when it has none.
  private func layoutID(forDirectory directoryID: Worktree.ID) -> LayoutID? {
    appStore?.withState { $0.layoutID(forDirectory: directoryID) }
  }

  func layoutState(for worktreeID: LayoutID) -> LayoutFeature.State? {
    appStore?.withState { $0.terminals.layouts[id: worktreeID] }
  }

  /// Routes an action into the worktree's `LayoutFeature`.
  func sendLayout(_ worktreeID: LayoutID, _ action: LayoutFeature.Action) {
    appStore?.send(.terminals(.layouts(.element(id: worktreeID, action: action))))
  }

  /// Routes a layout action targeting the focused pane's selected content.
  private func sendFocusedContentLayoutAction(
    _ worktreeID: LayoutID,
    _ action: (ContentID) -> LayoutFeature.Action
  ) {
    guard
      let layout = layoutState(for: worktreeID)?.layout,
      let contentID = layout.focusedPaneID
        .flatMap({ layout.panes[id: $0]?.selectedTab?.content.id })
    else { return }
    sendLayout(worktreeID, action(contentID))
  }

  private func sendTerminals(_ action: TerminalsFeature.Action) {
    appStore?.send(.terminals(action))
  }

  func hostIfExists(for worktreeID: LayoutID) -> WorktreeContentHost? {
    hosts[worktreeID]
  }

  /// Whether a non-creating command may act on the task now: it exists, is
  /// not removed and holds a tab. Decided at delivery, so a task removed by
  /// transfer or close since the command was sent is refused.
  private func existingTask(_ layoutID: LayoutID, command: StaticString) -> Bool {
    deliveryContext(for: layoutID, creating: false, command: command) != nil
  }

  /// The host of a task that holds tabs now, when it has one. For the
  /// commands that act on what exists (select, focus, rename, search, close,
  /// binding actions, splits of a surface or pane): never attaches, so a
  /// task hydrated at launch and not shown yet gets no host, layout or tab
  /// from a queued command; `provisionHydratedTask` is the one path that
  /// gives it its host, and the creating commands keep `host(for:context:)`.
  private func existingHost(for layoutID: LayoutID, command: StaticString) -> WorktreeContentHost? {
    guard existingTask(layoutID, command: command) else { return nil }
    guard let host = hosts[layoutID] else {
      terminalLogger.info("\(command): \(layoutID) has no host yet (not shown this run); nothing attached.")
      return nil
    }
    return host
  }

  /// Gives a task hydrated at launch its host, from its own record as it is
  /// now. Only the selection landing on the task calls this: the user picked
  /// it and the detail view mounts it next, so the host is what its surfaces
  /// wire to. A task with a host, with no tab, or removed is left as it is.
  private func provisionHydratedTask(_ layoutID: LayoutID) {
    guard hosts[layoutID] == nil, taskHoldsTabs(layoutID),
      let context = appStore?.withState({ state -> DirectoryContext? in
        guard !state.terminals.removedLayoutIDs.contains(layoutID) else { return nil }
        return AppFeature.taskContext(layoutID, state: state)
      })
    else { return }
    _ = host(for: layoutID, context: context)
  }

  /// The worktree's cross-feature host, created and wired on first use. Also
  /// ensures the layout exists in the store so commands have a target.
  func host(
    for layoutID: LayoutID,
    context: DirectoryContext,
    runSetupScriptIfNew: () -> Bool = { false }
  ) -> WorktreeContentHost {
    if hosts[layoutID] == nil {
      pruneBareSurfacesOnRestore(for: layoutID, context: context)
    }
    // Unconditional: attach is idempotent and a hydrated layout still needs
    // its minted-title prefix stamped.
    sendTerminals(
      .attachLayout(
        worktreeID: layoutID,
        directory: TaskRecord.Directory(worktreeID: context.worktreeID, host: context.host),
        titlePrefix: context.name))
    if let existing = hosts[layoutID] {
      if runSetupScriptIfNew() {
        armSetupScriptIfNeeded(forDirectory: existing.worktreeID, ignoring: nil)
      }
      return existing
    }
    let host = WorktreeContentHost(
      context: context,
      runtime: ContentRuntime.liveValue,
      clock: clock
    )
    let directoryID = context.worktreeID
    // Hosted again: the quit-time save writes it, and must not delete it.
    if runSetupScriptIfNew() {
      // A new host arms whatever its own layout holds, as it always has.
      armSetupScriptIfNeeded(forDirectory: directoryID, ignoring: layoutID)
    }
    host.socketPath = socketServer?.socketPath
    host.notificationsEnabled = notificationsEnabled
    host.layout = { [weak self] in self?.layoutState(for: layoutID)?.layout }
    host.windowedPaneIDs = { [weak self] in self?.layoutState(for: layoutID)?.windowedPaneIDs ?? [] }
    host.sendLayoutAction = { [weak self] action in self?.sendLayout(layoutID, action) }
    host.setWorktreeSelected(selectedLayoutID == layoutID)
    host.hibernationAgentsBySurface = { [weak self] in self?.currentAgentsBySurface?() ?? [:] }
    host.isSelected = { [weak self] in
      self?.selectedLayoutID == layoutID
    }
    host.onUserClosedSurfaces = { [weak self] ids in
      self?.emit(.userClosedSurfaces(layoutID: layoutID, ids))
    }
    host.onSurfacesClosed = { [weak self] ids in
      self?.suppressedHarnessEndSurfaceIDs.subtract(ids)
      self?.handleSurfacesClosed(layoutID: layoutID, surfaceIDs: ids)
      // The last surface closing leaves no focus target, so no focus event
      // follows; fall back to the theme background here.
      self?.refreshFocusedSurfaceBackground()
    }
    // Hibernation keeps the zmx sessions and presence records; only the pending
    // idle-debounce tasks for the torn-down surfaces need cancelling.
    host.onSurfacesHibernated = { [weak self] ids in self?.cancelPendingIdleHooks(forSurfaceIDs: ids) }
    // A hibernate / wake leaves the surface set unchanged, so re-emit the row
    // projection here or the sidebar sleep marker never tracks dormancy.
    host.onDormancyChanged = { [weak self] in self?.emitProjection(for: layoutID) }
    // OSC-sourced presence events go through the existing idle-debounce funnel.
    host.onAgentHookEvent = { [weak self] event in
      self?.dispatchHookEvent(event)
    }
    host.onNotificationReceived = { [weak self] surfaceID, title, body, isViewed in
      self?.emit(
        .notificationReceived(
          worktreeID: directoryID,
          surfaceID: surfaceID,
          title: title,
          body: body,
          isViewed: isViewed
        )
      )
      self?.emitProjection(for: layoutID)
    }
    host.onNotificationIndicatorChanged = { [weak self] in
      self?.emitNotificationIndicatorCountIfNeeded()
      self?.emitProjection(for: layoutID)
    }
    // Only the debounce: the title itself is read back off the chrome when the
    // snapshot is built, so a title storm costs one coalesced write, not one
    // store send per report.
    host.onReportedTitleChanged = { [weak self] in
      self?.markLayoutDirty(worktreeID: layoutID)
    }
    host.onFocusChanged = { [weak self] surfaceID in
      self?.emit(.focusChanged(layoutID: layoutID, surfaceID: surfaceID))
      self?.refreshFocusedSurfaceBackground()
    }
    host.onFocusedSurfaceColorChanged = { [weak self] in
      self?.refreshFocusedSurfaceBackground()
    }
    host.onRunStatusChanged = { [weak self] _ in
      self?.emitRunStatus(forDirectory: directoryID)
      self?.emitProjection(for: layoutID)
    }
    host.onBlockingScriptCompleted = { [weak self] kind, exitCode, tabId in
      self?.emit(.blockingScriptCompleted(worktreeID: directoryID, kind: kind, exitCode: exitCode, tabId: tabId))
    }
    host.onRunningScriptsChanged = { [weak self] in
      // Force past the projection dedupe: an archived-strip can clear the row while
      // the cache still holds running, so a plain emit would dedupe and strand it (#573).
      self?.forceEmitProjection(for: layoutID)
    }
    host.onCommandPaletteToggle = { [weak self] in
      self?.emit(.commandPaletteToggleRequested(layoutID: layoutID, worktreeID: directoryID))
    }
    hosts[layoutID] = host
    // Seed the lifecycle baseline from the hydrated layout, or the first
    // close would diff against an empty set and skip its cleanup; this also
    // starts the dormant watchers for restored contents.
    host.reconcileContentLifecycle()
    terminalLogger.info("Created content host for worktree \(layoutID)")
    return host
  }

  /// Fires the layout-changed side effects the reducer cannot: persistence,
  /// content lifecycle, surface activity, the pane windows, and the sidebar
  /// projection. Called for every layout action, not only topology changes.
  func handleLayoutChanged(for worktreeID: LayoutID) {
    let heldTabs = hosts[worktreeID]?.heldContentAtLastSweep == true
    defer { if heldTabs { removeTaskIfEmptied(worktreeID) } }
    markLayoutDirty(worktreeID: worktreeID)
    hosts[worktreeID]?.reconcileContentLifecycle()
    pruneUserCloseIntentsAfterLayoutChange(worktreeID: worktreeID)
    // Zoom and selection changes flip which surfaces render; re-derive
    // occlusion and focus so hidden panes stop drawing.
    hosts[worktreeID]?.reassertSurfaceActivity()
    scheduleDeferredActivityReassert(for: worktreeID)
    paneWindows.reconcile(worktreeID: worktreeID)
    emitProjection(for: worktreeID)
    emitHasAnyTerminalSurfaceIfNeeded()
  }

  /// A task whose last tab just closed and that lists no session is gone:
  /// nothing is left to show or resume. One with sessions keeps its empty
  /// layout, host and record, so its members can still be resumed. Nothing is
  /// killed here: the closed tabs' sessions went with the tabs.
  private func removeTaskIfEmptied(_ layoutID: LayoutID) {
    guard let host = hosts[layoutID], let appStore else { return }
    let isEmptied = appStore.withState { state in
      state.terminals.layouts[id: layoutID]?.layout.panes.isEmpty == true
        && !state.terminals.layoutsAreReadOnly
        && state.terminals.members[layoutID]?.contains { $0.sessionKey != nil } != true
    }
    // The stored record as the writer will find it, not the launch-time
    // file: the writer keeps a record that lists a session, and a task kept
    // there must not be detached here. Unreadable counts as kept.
    guard isEmptied, layoutsWriter.storedSessions(of: layoutID)?.isEmpty == true else { return }
    // Written now, while the layout still exists to be read. The record goes
    // with it: no session is listed here or in the store.
    layoutDirtyTasks[layoutID]?.cancel()
    flushLayoutSnapshot(worktreeID: layoutID)
    let directoryID = host.worktreeID
    remoteHostsOfEmptiedTasks[layoutID] = host.context.host
    paneWindows.closeAll(for: layoutID)
    hosts.removeValue(forKey: layoutID)
    host.tearDown()
    sendTerminals(.detachLayout(worktreeID: layoutID))
    emit(.worktreeStateTornDown(worktreeID: directoryID, layoutID: layoutID))
    emitNotificationIndicatorCountIfNeeded()
    emitHasAnyTerminalSurfaceIfNeeded()
    // The directory is still on screen: show what it resolves to now.
    if selectedLayoutID == layoutID {
      selectLayout(self.layoutID(forDirectory: directoryID))
    }
    refreshFocusedSurfaceBackground()
    terminalLogger.info("Removed task \(layoutID): its last tab closed and it lists no session")
  }

  // MARK: - Tabs moving between tasks.

  private func refuseTransfer(from: LayoutID, into target: LayoutID, _ reason: TabTransferRefusal) {
    terminalLogger.warning("Refused to move tabs from \(from) to \(target): \(reason.rawValue)")
    emit(.tabsTransferFailed(from: from, into: target, reason: reason))
  }

  /// Resolves a request against the app state as it is now, in the same turn
  /// that moves the tabs: the members riding on the tab, the primary and
  /// only-tab rules and a launch pending into the source are all read here,
  /// not where the request was made. The effect that delivered the request
  /// may have been overtaken by an agent starting, a tab closing or a resume.
  private func transferTabs(
    from: LayoutID, into target: LayoutID, context: DirectoryContext, request: TabTransferRequest
  ) {
    guard !isEndingAllSessions else { return refuseTransfer(from: from, into: target, .quitting) }
    let destination = TaskRecord.Directory(worktreeID: context.worktreeID, host: context.host)
    guard
      let plan = appStore?.withState({
        AppFeature.transferPlan(from: from, into: target, request: request, destination: destination, state: $0)
      })
    else { return refuseTransfer(from: from, into: target, .notReady) }
    switch plan {
    case .failure(let reason): refuseTransfer(from: from, into: target, reason)
    case .success(let scope): transferTabs(from: from, into: target, context: context, scope: scope)
    }
  }

  /// Moves tabs from one task to another without closing them. One turn on
  /// the main actor: the source host forgets the tabs before the store moves
  /// them, so no sweep finds them missing and nothing reports them closed.
  /// Kills no session and tombstones no content; the runtime holds the same
  /// content objects before and after. A refusal changes nothing. `scope`
  /// is trusted as resolved from the current state; `transferTabs(request:)`
  /// is the way in for anything that crossed an effect.
  func transferTabs(from: LayoutID, into target: LayoutID, context: DirectoryContext, scope: TabTransferScope) {
    func refuse(_ reason: TabTransferRefusal) { refuseTransfer(from: from, into: target, reason) }
    guard !isEndingAllSessions else { return refuse(.quitting) }
    guard let terminals = appStore?.withState(\.terminals) else { return refuse(.notReady) }
    let destination = TaskRecord.Directory(worktreeID: context.worktreeID, host: context.host)
    if let reason = terminals.transferRefusal(from: from, into: target, scope: scope, destination: destination) {
      return refuse(reason)
    }
    guard let moving = terminals.tabsToTransfer(from: from, scope: scope) else { return refuse(.unknownTab) }
    // A running script is reported under its host's directory: moved, its
    // end could archive or delete the wrong worktree; left, it looks cancelled.
    let source = hosts[from]
    guard !moving.contains(where: { source?.blockingScriptKind(for: $0.id) != nil }) else {
      return refuse(.scriptRunning)
    }
    let sourceDirectoryID = source?.worktreeID ?? terminals.directories[from]?.worktreeID
    let sessionsBefore = (terminals.members[from] ?? []).compactMap(\.sessionKey)

    // The source's host is never created for a transfer: creating one runs
    // the restore prune, which can kill.
    let destinationHost = host(for: target, context: context)
    let baggage = source?.relinquish(moving) ?? WorktreeContentHost.bare(moving, runtime: ContentRuntime.liveValue)
    sendTerminals(.transferTabs(from: from, into: target, scope: scope))

    let landed = layoutState(for: target)?.layout
    let sourceLayout = layoutState(for: from)?.layout
    let moved =
      moving.allSatisfy { landed?.pane(containingTab: $0.id) != nil }
      && moving.allSatisfy { sourceLayout?.pane(containingTab: $0.id) == nil }
      && (scope != .all || sourceLayout?.panes.isEmpty == true)
    guard moved else {
      // The reducer moved nothing; put the bookkeeping back where it was.
      source?.adopt(baggage)
      if scope != .all {
        hosts.removeValue(forKey: target)?.tearDown()
        sendTerminals(.detachLayout(worktreeID: target))
      }
      return refuse(.layoutRejected)
    }

    // Before the destination starts watching the same hibernated sessions.
    source?.reconcileDormantWatchers()
    destinationHost.adopt(baggage)
    // A live surface's callbacks hold the host they were wired to.
    for tab in moving {
      guard let view = ContentRuntime.liveValue.renderer(for: tab.content.id) as? GhosttySurfaceView else { continue }
      wireSurface(view, contentID: tab.content.id, layoutID: target)
    }

    let after = appStore?.withState(\.terminals)
    let sessionsAfter = (after?.members[from] ?? []).compactMap(\.sessionKey)
    let sourceRemoved = sourceLayout?.panes.isEmpty == true && sessionsAfter.isEmpty
    let removal: LayoutsIncrementalWriter.RecordChange? =
      sourceRemoved ? (scope == .all ? .mergedInto(target) : .delete) : nil
    persistTransfer(
      from: from, into: target, removal: removal,
      released: sessionsBefore.filter { !sessionsAfter.contains($0) })

    if let removal {
      // While the emptied host is still there to say its row is empty.
      emitProjection(for: from)
      if let sourceDirectoryID { emitRunStatus(forDirectory: sourceDirectoryID) }
      paneWindows.closeAll(for: from)
      // Only stops watchers and timers for what the source still held.
      hosts.removeValue(forKey: from)?.tearDown()
      sendTerminals(.detachLayout(worktreeID: from))
      if let sourceDirectoryID {
        emit(.worktreeStateTornDown(worktreeID: sourceDirectoryID, layoutID: from))
      }
      lastEmittedCoalescable.removeValue(forKey: .focus(from))
      if selectedLayoutID == from {
        selectLayout(target)
      }
    } else {
      // The sweep finds nothing missing: the host already forgot the tabs.
      handleLayoutChanged(for: from)
    }
    handleLayoutChanged(for: target)
    emit(.tabsTransferred(from: from, into: target, tabIDs: moving.map(\.id), sourceRemoved: sourceRemoved))
    terminalLogger.info("Moved \(moving.count) tab(s) from \(from) to \(target)")
  }

  /// Writes both tasks in one flush, so no stored state holds a moved tab in
  /// neither task or in both. Queued now, behind every write already made
  /// and ahead of every later one, and stands in for their debounced saves.
  private func persistTransfer(
    from: LayoutID, into target: LayoutID, removal: LayoutsIncrementalWriter.RecordChange?, released: [SessionKey]
  ) {
    guard appStore?.withState({ $0.terminals.layoutsAreReadOnly }) != true else { return }
    func record(_ layoutID: LayoutID, releasing: [SessionKey] = []) -> LayoutsIncrementalWriter.RecordChange? {
      guard let layout = layoutState(for: layoutID)?.layout else { return nil }
      let stored = LayoutPersistence.record(
        for: layout, runtime: ContentRuntime.liveValue, agentsBySurface: currentAgentsBySurface?() ?? [:])
      return recordChange(for: layoutID, layout: stored.layout, releasing: releasing)
    }
    var changes: [LayoutID: LayoutsIncrementalWriter.RecordChange] = [:]
    changes[target] = record(target)
    changes[from] = removal ?? record(from, releasing: released)
    for layoutID in [from, target] {
      layoutDirtyTasks[layoutID]?.cancel()
      layoutDirtyTasks[layoutID] = nil
    }
    layoutsWriter.enqueue(records: changes)
  }

  /// Re-derives surface activity once more on the next tick: a structural
  /// rebuild detaches and re-mounts the surviving surfaces, whose detach
  /// clears their local focus, so activity derived against the old hierarchy
  /// must not be the last word.
  private func scheduleDeferredActivityReassert(for worktreeID: LayoutID) {
    guard pendingActivityReasserts.insert(worktreeID).inserted else { return }
    Task { @MainActor [weak self] in
      guard let self else { return }
      self.pendingActivityReasserts.remove(worktreeID)
      self.hosts[worktreeID]?.reassertSurfaceActivity()
    }
  }

  func markUserCloseIntent(worktreeID: LayoutID, surfaceIDs: Set<UUID>) {
    hosts[worktreeID]?.markUserCloseIntent(for: surfaceIDs)
  }

  private func markUserCloseIntent(worktreeID: LayoutID, tabID: TabID) {
    guard
      let contentID = layoutState(for: worktreeID)?.layout.pane(containingTab: tabID)?
        .tabs[id: tabID]?.content.id.rawValue
    else { return }
    markUserCloseIntent(worktreeID: worktreeID, surfaceIDs: [contentID])
  }

  func beginEndingAllSessions() {
    isEndingAllSessions = true
    suppressHarnessEnd(for: hosts.values.flatMap(\.allSurfaceIDs))
  }

  func isHarnessEndSuppressed(surfaceID: UUID) -> Bool {
    isEndingAllSessions || suppressedHarnessEndSurfaceIDs.contains(surfaceID)
  }

  func suppressHarnessEnd(surfaceID: UUID) {
    suppressedHarnessEndSurfaceIDs.insert(surfaceID)
  }

  func allowHarnessEnd(surfaceID: UUID) {
    suppressedHarnessEndSurfaceIDs.remove(surfaceID)
  }

  private func suppressHarnessEnd(for surfaceIDs: some Sequence<UUID>) {
    suppressedHarnessEndSurfaceIDs.formUnion(surfaceIDs)
  }

  private func pruneUserCloseIntentsAfterLayoutChange(worktreeID: LayoutID) {
    guard let host = hosts[worktreeID], let state = layoutState(for: worktreeID) else { return }
    guard state.alert != nil else {
      host.pruneStaleUserCloseIntents(retaining: [])
      return
    }
    // A confirmation with no owning pane covers every tab of the layout.
    let pending =
      state.alertPaneID.map { state.layout.panes[id: $0]?.tabs.elements ?? [] }
      ?? state.layout.panes.flatMap(\.tabs)
    host.pruneStaleUserCloseIntents(retaining: Set(pending.map(\.content.id.rawValue)))
  }

  enum SessionKillLimit {
    case nothing
    case localOnly
  }

  /// Narrows what the next close of this content may kill. A close the user
  /// did not ask for must not take a session someone may still want.
  func limitSessionKill(of surfaceID: UUID, to limit: SessionKillLimit) {
    switch limit {
    case .nothing: sessionsToSpare.insert(surfaceID)
    case .localOnly: sessionsToKillLocalOnly.insert(surfaceID)
    }
  }

  /// Consumes a spare decision for an unexpected-close content; the session
  /// killer skips the zmx kill when this returns true.
  func consumeSpareSession(for contentID: ContentID) -> Bool {
    sessionsToSpare.remove(contentID.rawValue) != nil
  }

  /// Tears down the zmx sessions behind a closed content unless a prior
  /// unexpected-close probe decided to spare them. `isBundled` (not
  /// `executableURL`) gates the local kill so sessions from a previous
  /// under-budget launch still tear down.
  func killSession(for contentID: ContentID, layoutID: LayoutID) async {
    guard !consumeSpareSession(for: contentID) else { return }
    suppressHarnessEnd(surfaceID: contentID.rawValue)
    let killLocal = zmxClient.isBundled()
    // A non-explicit end (clean remote exit, deliberate host-side detach)
    // spares the host session; only explicit closes tear it down.
    let localOnly = sessionsToKillLocalOnly.remove(contentID.rawValue) != nil
    let remoteHost =
      localOnly
      ? nil
      : hosts[layoutID]?.context.host
        ?? remoteHostsOfEmptiedTasks[layoutID]
        ?? appStore?.withState { $0.worktree(forLayout: layoutID)?.host }
    guard killLocal || remoteHost != nil else { return }
    analyticsClient.capture(
      "terminal_persistence_session_killed",
      [
        "reason": "user_close", "count": killLocal ? 1 : 0,
        "remote_count": remoteHost == nil ? 0 : 1,
      ]
    )
    await zmxClient.killSurfaceSessions(
      sessionID: ZmxSessionID.make(surfaceID: contentID.rawValue),
      remoteHost: remoteHost,
      killLocal: killLocal
    )
  }

  /// Hands the content's last reported title back to the layout. The title is
  /// carried by the content's chrome alone, so every teardown that keeps the tab
  /// (a reattach rebuild, quit-time termination) must commit it first or the tab
  /// falls back to its creation-time name.
  private func commitReportedTitle(of contentID: ContentID, worktreeID: LayoutID) {
    guard let title = ContentRuntime.liveValue.content(for: contentID)?.chrome?.reportedTitle,
      !title.isEmpty
    else { return }
    sendLayout(worktreeID, .runtime(.titleCommitted(id: contentID, title: title)))
  }

  /// The task whose layout holds a content now. A tab can move between
  /// tasks, so anything that acts on a content later asks here instead of
  /// remembering the task it was created in.
  func owningLayoutID(of contentID: ContentID) -> LayoutID? {
    appStore?.withState { $0.terminals.layoutID(holdingContent: contentID) }
  }

  /// Points a live surface's callbacks at `layoutID`'s host. Run when a
  /// surface is built, and again when its tab moves to another task.
  func wireSurface(_ view: GhosttySurfaceView, contentID: ContentID, layoutID: LayoutID) {
    let existing = hosts[layoutID]
    let created =
      existing == nil
      ? appStore?.withState { $0.worktree(forLayout: layoutID) }
        .map { host(for: layoutID, context: DirectoryContext(worktree: $0)) }
      : nil
    guard let host = existing ?? created else { return }
    LayoutSurfaceConduit(
      host: host,
      runtime: ContentRuntime.liveValue,
      handleUnexpectedZmxClose: { [weak self] view, processAlive in
        guard !processAlive else { return }
        self?.handleUnexpectedZmxClose(view, worktreeID: layoutID)
      }
    ).wire(view, contentID: contentID)
  }

  /// An unexpected zmx exit: probe the session, then spare, kill, or reattach.
  func handleUnexpectedZmxClose(_ view: GhosttySurfaceView, worktreeID wiredLayoutID: LayoutID) {
    let surfaceID = view.id
    suppressHarnessEnd(for: [surfaceID])
    Task { @MainActor [weak self] in
      let probe = await self?.zmxClient.listSessionsWithClients()
      guard let self else { return }
      // The tab may have moved to another task while the probe ran.
      let worktreeID = self.owningLayoutID(of: ContentID(rawValue: surfaceID)) ?? wiredLayoutID
      guard let host = self.hosts[worktreeID], host.liveSurface(surfaceID) === view else { return }
      guard let tabID = host.tabID(containing: surfaceID) else { return }
      let sessionID = ZmxSessionID.make(surfaceID: surfaceID)
      let session = probe?.first { $0.name == sessionID }
      guard let probe else {
        // Failed probe: never destroy on no signal; close but spare the session.
        self.limitSessionKill(of: surfaceID, to: .nothing)
        host.removeUserCloseIntent(for: surfaceID)
        self.sendLayout(worktreeID, .closeTab(id: tabID))
        return
      }
      _ = probe
      guard let session else {
        // Session already dead; the close's kill is local cleanup. The end
        // was not user-initiated, so a remote host-side session survives.
        self.limitSessionKill(of: surfaceID, to: .localOnly)
        host.removeUserCloseIntent(for: surfaceID)
        self.sendLayout(worktreeID, .closeTab(id: tabID))
        return
      }
      if session.clients == 0 {
        // Reattachable: rebuild the same content at its persisted geometry.
        self.liveZmxSessionNames?.insert(sessionID)
        self.commitReportedTitle(of: ContentID(rawValue: surfaceID), worktreeID: worktreeID)
        self.suppressHarnessEnd(for: [surfaceID])
        if let content = ContentRuntime.liveValue.content(for: ContentID(rawValue: surfaceID))
          as? TerminalContent
        {
          // The old child is already gone and the replacement uses the same
          // session. A session-wide detach after wake would boot the newcomer.
          content.tearDown(detachClients: false)
        }
        ContentRuntime.liveValue.remove(ContentID(rawValue: surfaceID), tombstone: false)
        self.sendLayout(worktreeID, .wakeTab(id: tabID))
        return
      }
      // Another client attached (or unknown count): close without killing.
      self.limitSessionKill(of: surfaceID, to: .nothing)
      host.removeUserCloseIntent(for: surfaceID)
      self.sendLayout(worktreeID, .closeTab(id: tabID))
    }
  }

  private func createTabAsync(
    in layoutID: LayoutID,
    context: DirectoryContext,
    runSetupScriptIfNew: Bool,
    initialInput: String? = nil,
    tabID: UUID? = nil,
    customTitle: String? = nil,
    focusing: Bool = true,
    anchor: UUID? = nil,
    isInitialTab: Bool = false
  ) {
    let host = host(for: layoutID, context: context) { runSetupScriptIfNew }
    // Mint upfront so a title-only request still has a rename target, keeping
    // the documented initial-surface-equals-tab-ID invariant either way.
    let mintedID = tabID ?? UUID()
    guard let layout = layoutState(for: layoutID)?.layout else {
      // Drain a waiting CLI ack now instead of stranding it until the timeout.
      emitTabCreationFailure(for: layoutID, attemptedID: mintedID, isInitialTab: isInitialTab)
      return
    }
    let setupInput = consumeSetupScriptInput(for: layoutID, context: context)
    // Route the user command through the terminator too; #786 joined it raw, so it sat unterminated at the prompt.
    let combinedInput = BlockingScriptRunner.combinedInitialInput(setupInput: setupInput, command: initialInput)
    let launch: LaunchOverride? = combinedInput.map { LaunchOverride(initialInput: $0) }
    // A pane-addressed create anchors on the resolved pane (a pane id, or a tab
    // or content it hosts) and inherits its selected content; otherwise the
    // focused pane and surface anchor as before.
    let anchorPane = anchor.flatMap { layout.pane(forToken: $0) }
    let anchorContent = anchorPane.flatMap { pane in
      pane.selectedTabID.flatMap { pane.tabs[id: $0]?.content.id }
    }
    let inheritedFrom = anchorContent ?? host.focusedTab?.content.id
    let paneID = anchorPane?.id ?? layout.focusedPaneID ?? layout.panes.first?.id ?? PaneID()
    let spec = NewTabSpec(
      tabID: TabID(rawValue: mintedID),
      contentID: ContentID(rawValue: mintedID),
      title: "\(context.name) \(nextTabIndex(in: layout, prefix: context.name))",
      content: .terminal(TerminalContentState(workingDirectory: nil, launch: launch)),
      geometry: ContentRuntime.liveValue.spawnGeometry(near: inheritedFrom, fallback: inheritedFrom),
      select: focusing,
      inheritedFrom: inheritedFrom
    )
    sendLayout(layoutID, .newTab(inPane: paneID, spec: spec))
    if let customTitle {
      sendLayout(layoutID, .renameTab(id: TabID(rawValue: mintedID), title: customTitle))
    }
    // A grown strip AND a tab-addressed match: an explicit id colliding with
    // an EXISTING tab or content would otherwise match the old tab and ack a
    // creation that was refused.
    let after = layoutState(for: layoutID)?.layout
    let created =
      Self.tabCount(in: after) == Self.tabCount(in: layout) + 1
      && after?.panes
        .first { $0.tabs[id: TabID(rawValue: mintedID)] != nil }?
        .tabs[id: TabID(rawValue: mintedID)]?.content.id.rawValue == mintedID
    guard created else {
      // Drain a waiting CLI ack now instead of stranding it until the timeout.
      emitTabCreationFailure(for: layoutID, attemptedID: mintedID, isInitialTab: isInitialTab)
      return
    }
    emit(.tabCreated(layoutID: layoutID))
    if tabID != nil {
      emit(.surfaceCreated(layoutID: layoutID, id: mintedID))
    }
  }

  // Below this pane width a horizontal split leaves each half too narrow, so open in a tab.
  private static let minimumHorizontalSplitWidth: CGFloat = 600

  /// Where an open-file request lands: a new tab in a pane, or a horizontal split of one.
  enum OpenFilePlacement: Equatable {
    case tab(paneToken: UUID)
    case splitRight(paneToken: UUID)
  }

  /// Pure placement, split out to be testable without a live layout: zoomed pane -> tab in it;
  /// multi-pane -> tab in the top-right; lone pane -> split if there's room, else tab. Nil = no pane.
  static func openFilePlacement(
    zoomedLeaf: PaneID?,
    leafCount: Int,
    topRightLeaf: PaneID?,
    focusedPane: PaneID?,
    hasRoomForSplit: Bool
  ) -> OpenFilePlacement? {
    if let zoomedLeaf {
      return .tab(paneToken: zoomedLeaf.rawValue)
    }
    if leafCount > 1 {
      guard let target = topRightLeaf ?? focusedPane else { return nil }
      return .tab(paneToken: target.rawValue)
    }
    guard let only = topRightLeaf ?? focusedPane else { return nil }
    return hasRoomForSplit ? .splitRight(paneToken: only.rawValue) : .tab(paneToken: only.rawValue)
  }

  /// Runs the open-file script in a terminal, placed per `openFilePlacement`.
  private func openFileWithScript(in layoutID: LayoutID, input: String) {
    Task {
      guard
        let context = deliveryContext(for: layoutID, creating: true, command: "openFileWithScript")
      else { return }
      guard let layout = layoutState(for: layoutID)?.layout else {
        // A minted task with no tab yet: the editor is its first tab.
        createTabAsync(in: layoutID, context: context, runSetupScriptIfNew: false, initialInput: input, anchor: nil)
        return
      }
      let zoomedLeaf: PaneID?
      if case .leaf(let leaf) = layout.tree.zoomed { zoomedLeaf = leaf } else { zoomedLeaf = nil }
      let leafCount = layout.tree.leaves().count
      let topRight = layout.tree.topRightmostLeaf()
      let placement = Self.openFilePlacement(
        zoomedLeaf: zoomedLeaf,
        leafCount: leafCount,
        topRightLeaf: topRight,
        focusedPane: layout.focusedPaneID,
        hasRoomForSplit: leafCount <= 1
          && paneHasRoomForHorizontalSplit(topRight ?? layout.focusedPaneID, in: layout)
      )
      switch placement {
      case .tab(let paneToken):
        createTabAsync(
          in: layoutID, context: context, runSetupScriptIfNew: false, initialInput: input, anchor: paneToken)
      case .splitRight(let paneToken):
        splitPane(
          in: layoutID, context: context, paneToken: paneToken, direction: .horizontal, input: input, id: UUID(),
          focusing: true)
      case nil:
        // No existing pane (a tab-less layout is valid): bootstrap the first tab; createTabAsync mints one.
        createTabAsync(in: layoutID, context: context, runSetupScriptIfNew: false, initialInput: input, anchor: nil)
      }
    }
  }

  /// Whether the pane's live-renderer width leaves each half wide enough to edit in.
  /// An unmeasurable or missing pane prefers a new tab.
  private func paneHasRoomForHorizontalSplit(_ paneID: PaneID?, in layout: PaneLayout) -> Bool {
    guard let paneID,
      let pane = layout.panes[id: paneID],
      let selectedTab = pane.selectedTabID,
      let contentID = pane.tabs[id: selectedTab]?.content.id,
      let renderer = ContentRuntime.liveValue.renderer(for: contentID)
    else { return false }
    return renderer.bounds.width >= Self.minimumHorizontalSplitWidth
  }

  private static func tabCount(in layout: PaneLayout?) -> Int {
    layout?.panes.reduce(0) { $0 + $1.tabs.count } ?? 0
  }

  /// The next "<prefix> N" suffix, scanning every strip like the tab manager did.
  private func nextTabIndex(in layout: PaneLayout, prefix: String) -> Int {
    var maxIndex = 0
    for pane in layout.panes {
      for tab in pane.tabs {
        guard tab.title.hasPrefix("\(prefix) "), let value = Int(tab.title.dropFirst(prefix.count + 1)) else {
          continue
        }
        maxIndex = max(maxIndex, value)
      }
    }
    return maxIndex + 1
  }

  /// Arms the directory's setup script while none of its layouts holds a tab,
  /// so only the directory's first task ever runs it. Idempotent when armed.
  private func armSetupScriptIfNeeded(forDirectory directoryID: Worktree.ID, ignoring ignored: LayoutID?) {
    let hasTabs = layoutIDs(onDirectory: directoryID).contains { layoutID in
      layoutID != ignored && layoutState(for: layoutID)?.layout.panes.isEmpty == false
    }
    guard !hasTabs else { return }
    pendingSetupScriptDirectories.insert(directoryID)
  }

  /// Resolves and consumes the directory's pending setup script, if any.
  private func consumeSetupScriptInput(for layoutID: LayoutID, context: DirectoryContext) -> String? {
    guard pendingSetupScriptDirectories.remove(context.worktreeID) != nil else { return nil }
    @SharedReader(.repositorySettings(context.repositoryRootURL, host: context.host))
    var settings = RepositorySettings.default
    let script = settings.setupScript
    guard !script.isEmpty else { return nil }
    emit(.setupScriptConsumed(layoutID: layoutID))
    return BlockingScriptRunner.makeCommandInput(script: script)
  }

  /// Creates the first tab when the layout is empty, matching the legacy
  /// ensure-initial-tab semantics; restored layouts already have tabs.
  private func ensureInitialTab(
    in layoutID: LayoutID, runSetupScriptIfNew: Bool, focusing: Bool
  ) {
    guard
      let context = deliveryContext(for: layoutID, creating: true, command: "ensureInitialTab")
    else {
      // A first tab that cannot be: the worktree-new ack waiting on it fails now.
      emitTabCreationFailure(for: layoutID, attemptedID: UUID(), isInitialTab: true)
      return
    }
    let host = host(for: layoutID, context: context) { runSetupScriptIfNew }
    // Arm terminal focus on the host; it claims first responder immediately
    // when the surface is live and keyed, else once it becomes so.
    if focusing { host.focusSelectedTab() }
    if fullyPrunedRestoreIDs.contains(layoutID) {
      emit(.tabCreated(layoutID: layoutID))
      return
    }
    guard layoutState(for: layoutID)?.layout.panes.isEmpty != false else {
      // A hydrated layout already has its tabs; a waiting worktree-new ack
      // still needs the signal or it strands until the watchdog.
      emit(.tabCreated(layoutID: layoutID))
      return
    }
    createTabAsync(
      in: layoutID, context: context, runSetupScriptIfNew: runSetupScriptIfNew, focusing: focusing, isInitialTab: true)
  }

  private func focusSurface(
    in layoutID: LayoutID, context: DirectoryContext, tabID: TabID, surfaceID: UUID, input: String?
  ) {
    // Decided here, not when the row was activated: a task removed since
    // must not come back as an empty layout with a host.
    guard existingTask(layoutID, command: "focusSurface") else { return }
    // Surface-first: the tab ID is a hint; the surface's actual owner wins.
    let surfaceTab = owningTab(of: surfaceID, in: layoutID)
    guard let owningTab = surfaceTab ?? presentTab(tabID, in: layoutID) else {
      terminalLogger.warning("focusSurface: surface \(surfaceID) not found in worktree \(layoutID).")
      return
    }
    sendLayout(layoutID, .wakeTab(id: owningTab))
    sendLayout(layoutID, .selectTab(id: owningTab))
    // The input is for the surface asked for. One that is not live (its task
    // not shown this run, its tab hibernated) types it when it spawns.
    if let input, !input.isEmpty, surfaceTab != nil, hosts[layoutID]?.liveSurface(surfaceID) == nil {
      pendingSurfaceInput[surfaceID] = input + "\n"
    }
    // A task not shown this run has no host to focus: the tab is picked, and
    // the selection that provisions the task shows it on that tab.
    guard let host = existingHost(for: layoutID, command: "focusSurface") else { return }
    host.liveSurface(surfaceID)?.requestFocus()
    // A hibernated or not yet mounted surface has nothing to ask: latch the
    // request so it lands once the renderer is live and its window is key.
    host.focusSelectedTab()
    guard let input, !input.isEmpty, pendingSurfaceInput[surfaceID] == nil else { return }
    guard let surface = host.liveSurface(surfaceID) else {
      // Only the tab was found: the input goes to whatever it has focused.
      host.focusAndInsertText(input + "\r")
      return
    }
    surface.sendText(input + "\r")
  }

  /// The input held for a surface that was not live when it was asked for,
  /// handed over once: the spawning surface types it as its initial input.
  func takePendingInput(for surfaceID: UUID) -> String? {
    pendingSurfaceInput.removeValue(forKey: surfaceID)
  }

  /// Whether the task still owns a tab, read from the store now.
  private func taskHoldsTabs(_ layoutID: LayoutID) -> Bool {
    layoutState(for: layoutID)?.layout.panes.contains { !$0.tabs.isEmpty } == true
  }

  /// Shows a task that holds tabs: attaches its host when the task was not
  /// opened this run and carries the focus, nothing more. The check runs at
  /// delivery, so a task merged away, closed or emptied since the request
  /// gets no host, no layout and no tab; `ensureInitialTab` is the
  /// bootstrap for a fresh directory and never a way to show a task.
  private func showTask(_ layoutID: LayoutID, context: DirectoryContext, focusing: Bool) {
    guard let host = existingHost(for: layoutID, command: "showTask") else { return }
    guard focusing else { return }
    host.focusSelectedTab()
  }

  /// Emits the right failure event for a refused tab creation: the initial-tab
  /// bootstrap gets its own event so only it settles the worktree-new ack and
  /// creation-progress state, never an ordinary tab / split failure.
  private func emitTabCreationFailure(for layoutID: LayoutID, attemptedID: UUID, isInitialTab: Bool) {
    let message = "Could not create the tab."
    emit(
      isInitialTab
        ? .initialTabCreationFailed(layoutID: layoutID, message: message)
        : .surfaceCreationFailed(layoutID: layoutID, attemptedID: attemptedID, message: message))
  }

  /// Launches a blocking script in a locked, ephemeral tab.
  private func runBlockingScript(
    in layoutID: LayoutID,
    kind: BlockingScriptKind,
    script: String,
    focusing: Bool
  ) {
    guard
      let context = deliveryContext(for: layoutID, creating: true, script: kind, command: "runBlockingScript")
    else { return }
    let host = host(for: layoutID, context: context)
    // User-script dedup: a still-running script keeps its tab.
    if case .script = kind, let active = host.trackedBlockingScriptTab(for: kind) {
      _ = active
      sendLayout(layoutID, .selectTab(id: active))
      return
    }
    let command: String?
    let initialInput: String?
    let launchDirectory: URL?
    if let remoteHost = context.host {
      guard
        let remote = BlockingScriptRunner.remoteCommand(
          host: remoteHost,
          script: script,
          remoteWorktreePath: context.workingDirectory.path(percentEncoded: false),
          environment: [:]
        )
      else {
        host.reportBlockingScriptLaunchFailure(kind, "Could not build the remote script command.")
        return
      }
      command = remote
      initialInput = nil
      launchDirectory = nil
    } else {
      let prepared: BlockingScriptRunner.LaunchArtifacts?
      do {
        prepared = try BlockingScriptRunner.makeLaunch(script: script, shellPath: Self.defaultShellPath())
      } catch {
        host.reportBlockingScriptLaunchFailure(kind, "\(error)")
        return
      }
      guard let prepared else {
        host.reportBlockingScriptLaunchFailure(kind, "The script is empty.")
        return
      }
      command = Self.defaultShellPath()
      initialInput = prepared.commandInput
      launchDirectory = prepared.directoryURL
    }
    // Replace a lingering completed/cancelled tab of this kind.
    if let lingering = host.lingeringBlockingScriptTab(for: kind) {
      host.untrackBlockingScript(tabID: lingering)
      sendLayout(layoutID, .closeTab(id: lingering))
    }
    let layout = layoutState(for: layoutID)?.layout
    let paneID = layout?.focusedPaneID ?? layout?.panes.first?.id ?? PaneID()
    let tabID = TabID()
    let contentID = ContentID()
    // Tracking must exist BEFORE the surface builds so the env markers resolve.
    host.trackBlockingScript(kind: kind, tabID: tabID, launchDirectory: launchDirectory)
    let spec = NewTabSpec(
      tabID: tabID,
      contentID: contentID,
      title: kind.tabTitle,
      icon: kind.tabIcon,
      tintColor: kind.tabColor,
      isLocked: true,
      content: .terminal(
        TerminalContentState(
          workingDirectory: nil,
          launch: LaunchOverride(command: command, initialInput: initialInput, bypassZmx: true)
        )
      ),
      geometry: ContentRuntime.liveValue.spawnGeometry(near: host.focusedTab?.content.id),
      select: focusing
    )
    sendLayout(layoutID, .newTab(inPane: paneID, spec: spec))
    guard layoutState(for: layoutID)?.layout.pane(containingTab: tabID) != nil else {
      host.untrackBlockingScript(tabID: tabID)
      host.reportBlockingScriptLaunchFailure(kind, "Could not create the script tab.")
      return
    }
    host.emitRunStatusIfChanged()
    terminalLogger.info("Started \(kind.tabTitle) for worktree \(layoutID)")
  }

  /// Closes every tracked blocking tab matching `predicate`; false when none.
  private func closeBlockingTabs(
    in layoutID: LayoutID,
    context: DirectoryContext,
    host: WorktreeContentHost,
    focusing: Bool,
    matching predicate: (BlockingScriptKind) -> Bool
  ) -> Bool {
    _ = focusing
    var closed = false
    for tabID in host.blockingScriptTabs(matching: predicate) {
      host.handleBlockingScriptTabClosed(tabID: tabID)
      sendLayout(layoutID, .closeTab(id: tabID))
      closed = true
    }
    return closed
  }

  private static func defaultShellPath() -> String {
    ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
  }

  /// CLI / deeplink split: opens a fresh pane next to the surface's pane.
  private func splitSurface(  // swiftlint:disable:this function_parameter_count
    in layoutID: LayoutID,
    context: DirectoryContext,
    tabID: TabID,
    surfaceID: UUID,
    direction: SplitDirection,
    input: String?,
    id: UUID?,
    focusing: Bool
  ) {
    guard let host = existingHost(for: layoutID, command: "splitSurface") else {
      if let id {
        emit(.surfaceCreationFailed(layoutID: layoutID, attemptedID: id, message: "Task not found."))
      }
      return
    }
    // Surface-first: the surface's actual owner wins over the tab hint.
    guard let owningTab = host.tabID(containing: surfaceID) ?? presentTab(tabID, in: layoutID) else {
      terminalLogger.warning("splitSurface: surface \(surfaceID) not found in worktree \(layoutID).")
      if let id {
        emit(
          .surfaceCreationFailed(
            layoutID: layoutID, attemptedID: id,
            message: "Could not create the split surface."))
      }
      return
    }
    // The wake runs even when not focusing: splitting a dormant tab would
    // otherwise land in a frozen layout.
    sendLayout(layoutID, .wakeTab(id: owningTab))
    if focusing {
      sendLayout(layoutID, .selectTab(id: owningTab))
    }
    guard let layout = layoutState(for: layoutID)?.layout,
      let anchorPane = layout.pane(containingTab: owningTab),
      let anchorContent = anchorPane.tabs[id: owningTab]?.content.id
    else {
      if let id {
        emit(
          .surfaceCreationFailed(
            layoutID: layoutID, attemptedID: id,
            message: "Could not create the split surface."))
      }
      return
    }
    let resolvedInput = BlockingScriptRunner.makeCommandInput(script: input ?? "")
    let launch: LaunchOverride? = resolvedInput.map { LaunchOverride(initialInput: $0) }
    let spec = NewTabSpec(
      tabID: id.map(TabID.init(rawValue:)),
      contentID: id.map(ContentID.init(rawValue:)),
      title: "\(context.name) \(nextTabIndex(in: layout, prefix: context.name))",
      content: .terminal(TerminalContentState(workingDirectory: nil, launch: launch)),
      geometry: ContentRuntime.liveValue.spawnGeometry(near: anchorContent),
      select: focusing,
      inheritedFrom: anchorContent
    )
    sendLayout(
      layoutID,
      .splitPane(id: anchorPane.id, direction: direction == .vertical ? .down : .right, spec: spec)
    )
    guard let id else { return }
    guard layoutState(for: layoutID)?.layout.tab(containingContent: ContentID(rawValue: id)) != nil else {
      terminalLogger.warning("splitSurface: failed for surface \(surfaceID) in worktree \(layoutID).")
      emit(
        .surfaceCreationFailed(
          layoutID: layoutID, attemptedID: id,
          message: "Could not create the split surface."))
      return
    }
    emit(.surfaceCreated(layoutID: layoutID, id: id))
  }

  // MARK: - Pane-addressed layout ops.

  /// Resolves a CLI / deeplink pane token: a pane's own id, or the id of a
  /// tab or content the pane hosts.
  private func resolvePane(_ token: UUID, in worktreeID: LayoutID) -> PaneID? {
    layoutState(for: worktreeID)?.layout.pane(forToken: token)?.id
  }

  /// Whether a pane token (a pane, tab, or content id) resolves to a pane.
  func paneExists(worktreeID: LayoutID, token: UUID) -> Bool {
    resolvePane(token, in: worktreeID) != nil
  }

  /// Whether `tab move` is permitted: the tab's pane holds more than one tab
  /// and is not windowed, matching the reducer's `moveTabToSplit` guard.
  func canMoveTabToNewSplit(worktreeID: LayoutID, tabID: UUID) -> Bool {
    guard let layoutState = layoutState(for: worktreeID),
      let pane = layoutState.layout.pane(containingTab: TabID(rawValue: tabID))
    else { return false }
    return pane.tabs.count > 1 && !layoutState.windowedPaneIDs.contains(pane.id)
  }

  private func splitPane(  // swiftlint:disable:this function_parameter_count
    in layoutID: LayoutID,
    context: DirectoryContext,
    paneToken: UUID,
    direction: SplitDirection,
    input: String?,
    id: UUID?,
    focusing: Bool
  ) {
    func fail() {
      guard let id else { return }
      emit(
        .surfaceCreationFailed(
          layoutID: layoutID, attemptedID: id, message: "Could not split the pane."))
    }
    guard existingHost(for: layoutID, command: "splitPane") != nil else {
      fail()
      return
    }
    // Panes are never empty, so a resolved pane always has a selected content.
    guard let paneID = resolvePane(paneToken, in: layoutID),
      let layout = layoutState(for: layoutID)?.layout,
      let anchorPane = layout.panes[id: paneID],
      let selectedTab = anchorPane.selectedTabID,
      let anchorContent = anchorPane.tabs[id: selectedTab]?.content.id
    else {
      terminalLogger.warning("splitPane: pane token \(paneToken) not found in worktree \(layoutID).")
      fail()
      return
    }
    // The wake runs even when not focusing: splitting a dormant pane would
    // otherwise land in a frozen layout.
    sendLayout(layoutID, .wakeTab(id: selectedTab))
    let resolvedInput = BlockingScriptRunner.makeCommandInput(script: input ?? "")
    let launch: LaunchOverride? = resolvedInput.map { LaunchOverride(initialInput: $0) }
    let spec = NewTabSpec(
      tabID: id.map(TabID.init(rawValue:)),
      contentID: id.map(ContentID.init(rawValue:)),
      title: "\(context.name) \(nextTabIndex(in: layout, prefix: context.name))",
      content: .terminal(TerminalContentState(workingDirectory: nil, launch: launch)),
      geometry: ContentRuntime.liveValue.spawnGeometry(near: anchorContent),
      select: focusing,
      inheritedFrom: anchorContent
    )
    sendLayout(
      layoutID,
      .splitPane(id: paneID, direction: direction == .vertical ? .down : .right, spec: spec)
    )
    guard let id else { return }
    guard layoutState(for: layoutID)?.layout.tab(containingContent: ContentID(rawValue: id)) != nil else {
      terminalLogger.warning("splitPane: failed for pane \(paneID) in worktree \(layoutID).")
      fail()
      return
    }
    emit(.surfaceCreated(layoutID: layoutID, id: id))
  }

  private func focusPane(in layoutID: LayoutID, paneToken: UUID) {
    guard let paneID = resolvePane(paneToken, in: layoutID),
      let state = layoutState(for: layoutID),
      let pane = state.layout.panes[id: paneID]
    else {
      terminalLogger.warning("focusPane: pane token \(paneToken) not found in worktree \(layoutID).")
      return
    }
    if let selectedTab = pane.selectedTabID {
      sendLayout(layoutID, .wakeTab(id: selectedTab))
    }
    sendLayout(layoutID, .focusPane(.pane(paneID)))
    // A windowed pane lives in its own window; bring it forward and make it key,
    // or the CLI / deeplink reports success while the pane stays hidden.
    if state.windowedPaneIDs.contains(paneID) {
      paneWindows.orderFront(worktreeID: layoutID, paneID: paneID)
    }
  }

  private func closePane(in layoutID: LayoutID, paneToken: UUID) {
    guard let paneID = resolvePane(paneToken, in: layoutID) else {
      terminalLogger.warning("closePane: pane token \(paneToken) not found in worktree \(layoutID).")
      return
    }
    if let pane = layoutState(for: layoutID)?.layout.panes[id: paneID] {
      markUserCloseIntent(worktreeID: layoutID, surfaceIDs: Set(pane.tabs.map(\.content.id.rawValue)))
    }
    sendLayout(layoutID, .closePane(id: paneID))
  }

  private func toggleZoomPane(in layoutID: LayoutID, paneToken: UUID) {
    guard let paneID = resolvePane(paneToken, in: layoutID) else {
      terminalLogger.warning("toggleZoomPane: pane token \(paneToken) not found in worktree \(layoutID).")
      return
    }
    sendLayout(layoutID, .toggleZoom(paneID: paneID))
  }

  private func toggleWindowModeForPane(in layoutID: LayoutID, paneToken: UUID) {
    guard let layout = layoutState(for: layoutID),
      let paneID = resolvePane(paneToken, in: layoutID)
    else {
      terminalLogger.warning("toggleWindowMode: pane token \(paneToken) not found in worktree \(layoutID).")
      return
    }
    let action: LayoutFeature.Action =
      layout.windowedPaneIDs.contains(paneID)
      ? .exitWindowMode(paneID: paneID)
      : .enterWindowMode(paneID: paneID)
    sendLayout(layoutID, action)
  }

  private func moveTabToSplit(
    in layoutID: LayoutID, tabID: UUID, direction: TerminalSplitMenuDirection, focusing: Bool
  ) {
    let tab = TabID(rawValue: tabID)
    guard let anchorPane = layoutState(for: layoutID)?.layout.pane(containingTab: tab) else {
      terminalLogger.warning("moveTab: tab \(tabID) not found in worktree \(layoutID).")
      return
    }
    sendLayout(layoutID, .wakeTab(id: tab))
    sendLayout(
      layoutID,
      .moveTabToSplit(id: tab, anchor: anchorPane.id, direction: direction.newSplitDirection, select: focusing)
    )
  }

  /// Pane UUIDs in the worktree, flagging the focused one.
  func listPanes(layoutID: LayoutID) -> [[String: String]]? {
    guard let layoutState = layoutState(for: layoutID) else { return nil }
    let layout = layoutState.layout
    return layout.panes.map { pane in
      var entry = ["id": pane.id.rawValue.uuidString]
      if pane.id == layout.focusedPaneID { entry["focused"] = "1" }
      return entry
    }
  }

  /// Explicit worktree deletion: drop every layout on that directory, with
  /// its sessions, whether or not a host exists (a hydrated worktree the user
  /// never selected has none). Roster prune reaches a hostless layout only on
  /// a directory named as archived, since one merely missing from the kept
  /// set could belong to a repository that failed to load. Decided here, in
  /// the turn the command lands: the deletion is done only once the roster no
  /// longer lists the directory, so a directory the roster lists (re-created
  /// or re-registered under the same id since the deletion was queued) keeps
  /// every task on it whatever its row's phase; `.deletingScript` in
  /// particular is a running delete script, which keeps all tasks (A12), not
  /// a finished one. Each task's remote host is its own record's, not one
  /// computed before the boundary. With no store to ask, nothing is removed.
  func removeLayouts(forDirectory directoryID: Worktree.ID) {
    guard let appStore else {
      terminalLogger.warning("removeLayouts: no store to confirm \(directoryID) is gone; nothing removed.")
      return
    }
    let listedPhase: SidebarItemFeature.State.Lifecycle? = appStore.withState { state in
      guard state.repositories.worktree(for: directoryID) != nil else { return nil }
      return state.repositories.sidebarItems[id: directoryID]?.lifecycle ?? .idle
    }
    if let listedPhase {
      terminalLogger.info("removeLayouts: \(directoryID) is a roster entry again (\(listedPhase)); its tasks stay.")
      return
    }
    for layoutID in layoutIDs(onDirectory: directoryID) {
      removeLayout(layoutID, directoryID: directoryID, remoteHost: remoteHost(of: layoutID))
    }
    removeStoredLayouts(forDirectory: directoryID)
    pendingSetupScriptDirectories.remove(directoryID)
  }

  /// The host a task's directory lives on, from its own record: the hosted
  /// context, else the hydrated or stored task record.
  private func remoteHost(of layoutID: LayoutID) -> RemoteHost? {
    if let host = hosts[layoutID] { return host.context.host }
    return appStore?.withState { state in
      state.terminals.directories[layoutID]?.host ?? AppFeature.storedTask(layoutID, state: state)?.directory.host
    }
  }

  /// Tasks the stored file puts on this directory that nothing at runtime
  /// names (not hydrated yet, or dropped at hydration). Named by their
  /// record, never guessed from the directory: a key shaped like this
  /// directory's path whose record names another directory is that
  /// directory's task and stays.
  private func removeStoredLayouts(forDirectory directoryID: Worktree.ID) {
    let known = Set(layoutIDs(onDirectory: directoryID))
    let stored =
      appStore?.withState { state in
        AppFeature.storedTasks(state: state).filter { $0.directory.worktreeID == directoryID }
      } ?? []
    for record in stored.sorted(by: { $0.id.persistenceKey < $1.id.persistenceKey })
    where !known.contains(record.id) {
      removeLayout(record.id, directoryID: directoryID, remoteHost: record.directory.host, fromStoredRecord: true)
    }
  }

  private func layoutIDs(hostedOn directoryID: Worktree.ID) -> [LayoutID] {
    hosts.filter { $0.value.worktreeID == directoryID }.map(\.key)
      .sorted { $0.persistenceKey < $1.persistenceKey }
  }

  /// Every task on a directory: the hosted ones, and the hydrated ones whose
  /// record names it (a task the user never opened has no host).
  private func layoutIDs(onDirectory directoryID: Worktree.ID) -> [LayoutID] {
    var layoutIDs = layoutIDs(hostedOn: directoryID)
    let recorded = appStore?.withState { $0.terminals.layoutIDs(onDirectory: directoryID) } ?? []
    for layoutID in recorded where hosts[layoutID] == nil {
      layoutIDs.append(layoutID)
    }
    return layoutIDs
  }

  private func removeLayout(
    _ layoutID: LayoutID, directoryID: Worktree.ID, remoteHost: RemoteHost?, fromStoredRecord: Bool = false
  ) {
    let surfaceIDs =
      hosts[layoutID]?.allSurfaceIDs
      ?? layoutState(for: layoutID)?.layout.allContentIDs.map(\.rawValue) ?? []
    paneWindows.closeAll(for: layoutID)
    deleteLayoutSnapshot(worktreeID: layoutID, onlyIfStoredOn: fromStoredRecord ? directoryID : nil)
    if let host = hosts.removeValue(forKey: layoutID) {
      // Watchers stop before the kill.
      host.tearDown()
    }
    // Tombstone until the async kill lands, so reusing an id elsewhere can't be
    // provisioned into a session this teardown would then kill.
    for surfaceID in surfaceIDs {
      ContentRuntime.liveValue.remove(ContentID(rawValue: surfaceID), tombstone: true)
    }
    // Global agent presence is keyed by surface id; retract these or the
    // removed worktree's agents linger in the presence UI.
    let closedSurfaceIDs = Set(surfaceIDs)
    if !closedSurfaceIDs.isEmpty {
      handleSurfacesClosed(layoutID: layoutID, surfaceIDs: closedSurfaceIDs)
    }
    sendTerminals(.detachLayout(worktreeID: layoutID))
    emit(.worktreeStateTornDown(worktreeID: directoryID, layoutID: layoutID))
    cancelPendingIdleHooks(forSurfaceIDs: closedSurfaceIDs)
    invalidateCaches(forPrunedLayout: layoutID, directoryID: directoryID)
    emitNotificationIndicatorCountIfNeeded()
    emitHasAnyTerminalSurfaceIfNeeded()
    refreshFocusedSurfaceBackground()
    let remoteSessions = remoteHost.map { host in
      surfaceIDs.map { (host: host, sessionID: ZmxSessionID.make(surfaceID: $0)) }
    }
    killZmxSessions(
      surfaceIDs.map(ZmxSessionID.make(surfaceID:)), remoteSessions: remoteSessions ?? [],
      clearingTombstones: surfaceIDs.map { ContentID(rawValue: $0) })
  }

  /// Decided here, from the store as it is now: a host goes only when its
  /// directory is one the store calls archived at delivery, so an archive
  /// reversed since the roster changed costs nothing, and a task on a
  /// directory the roster does not list (deleted outside the app, its
  /// repository removed or not loaded) is an orphan and keeps its sessions.
  /// The host's directory decides, never its key: a layout id need not be
  /// the directory id. With no store to ask, nothing goes.
  func prune() {
    let (prunable, shielded) =
      appStore?.withState { ($0.archivedDirectories, $0.pruneShieldedRepositoryIDs) } ?? ([], [])
    let shouldKeep: (WorktreeContentHost) -> Bool = { host in
      !prunable.contains(host.worktreeID) || shielded.contains(host.repositoryID)
    }
    var removed: [(LayoutID, WorktreeContentHost)] = []
    for (id, host) in hosts where !shouldKeep(host) {
      removed.append((id, host))
    }
    let prunedSurfaceIDs = Set(removed.flatMap { _, host in host.allSurfaceIDs })
    let prunedSessionIDs = removed.flatMap { _, host in
      host.allSurfaceIDs.map { ZmxSessionID.make(surfaceID: $0) }
    }
    let prunedRemoteSessions = Self.remoteSessions(in: removed.map(\.1))
    for (id, host) in removed {
      // Clear instead of resaving: archived / deleted worktrees should leave
      // no trace in `layouts.json`. The explicit delete bypasses the debounce
      // and cancels any queued positive save so a pruned worktree can't be
      // resurrected by an in-flight snapshot.
      paneWindows.closeAll(for: id)
      deleteLayoutSnapshot(worktreeID: id)
      let closedSurfaceIDs = Set(host.allSurfaceIDs)
      // Watchers stop before the kill; the contents drop from the runtime.
      host.tearDown()
      // Tombstone until the async kill lands, so reusing an id elsewhere can't be
      // provisioned into a session this teardown would then kill.
      for surfaceID in closedSurfaceIDs {
        ContentRuntime.liveValue.remove(ContentID(rawValue: surfaceID), tombstone: true)
      }
      // Global agent presence is keyed by surface id; retract the pruned
      // surfaces or archived / deleted agents linger in the presence UI.
      if !closedSurfaceIDs.isEmpty {
        handleSurfacesClosed(layoutID: id, surfaceIDs: closedSurfaceIDs)
      }
      // Signals the reducer to drop the pruned layout and bookkeeping.
      sendTerminals(.detachLayout(worktreeID: id))
      emit(.worktreeStateTornDown(worktreeID: host.worktreeID, layoutID: id))
    }
    if !removed.isEmpty {
      terminalLogger.info("Pruned \(removed.count) terminal host(s)")
    }
    hosts = hosts.filter { shouldKeep($0.value) }
    pendingSetupScriptDirectories.subtract(removed.map(\.1.worktreeID))
    cancelPendingIdleHooks(forSurfaceIDs: prunedSurfaceIDs)
    for (id, host) in removed { invalidateCaches(forPrunedLayout: id, directoryID: host.worktreeID) }
    emitNotificationIndicatorCountIfNeeded()
    emitHasAnyTerminalSurfaceIfNeeded()
    refreshFocusedSurfaceBackground()
    killZmxSessions(
      prunedSessionIDs, remoteSessions: prunedRemoteSessions,
      clearingTombstones: prunedSurfaceIDs.map { ContentID(rawValue: $0) })
    pruneHostlessLayouts(in: prunable)
  }

  /// A hydrated task the user never opened has no host, so the roster pass
  /// above cannot see it. It goes only when its recorded directory is
  /// archived now; one with no recorded directory is never guessed at.
  private func pruneHostlessLayouts(in directoryIDs: Set<Worktree.ID>) {
    guard !directoryIDs.isEmpty else { return }
    let recorded = appStore?.withState { $0.terminals.directories } ?? [:]
    let hostless =
      recorded
      .filter { hosts[$0.key] == nil && directoryIDs.contains($0.value.worktreeID) }
      .sorted { $0.key.persistenceKey < $1.key.persistenceKey }
    for (layoutID, directory) in hostless {
      removeLayout(layoutID, directoryID: directory.worktreeID, remoteHost: directory.host)
    }
    guard !hostless.isEmpty else { return }
    terminalLogger.info("Pruned \(hostless.count) never-opened layout(s)")
  }

  /// Host-side zmx sessions owned by the given states, one entry per surface
  /// of each remote worktree. Unconditional on the persistence toggle: a host
  /// session may exist from an earlier launch, and the kill invocation is a
  /// silent no-op when nothing exists.
  private static func remoteSessions(
    in hosts: [WorktreeContentHost]
  ) -> [(host: RemoteHost, sessionID: String)] {
    hosts.flatMap { host -> [(host: RemoteHost, sessionID: String)] in
      guard let remoteHost = host.context.host else { return [] }
      return host.allSurfaceIDs.map { (remoteHost, ZmxSessionID.make(surfaceID: $0)) }
    }
  }

  /// Schedules a debounced incremental layout save for `worktreeID`. Coalesces
  /// a burst of mutations into one write; the snapshot is captured at fire time
  /// (freshest tree + agent records), mutated into the in-memory `@Shared` dict
  /// on main, then merged into `layouts.json` off main.
  func markLayoutDirty(worktreeID: LayoutID) {
    layoutDirtyTasks[worktreeID]?.cancel()
    layoutDirtyTasks[worktreeID] = Task { [weak self, layoutDebounceSleep] in
      try? await layoutDebounceSleep(Self.layoutDebounceDuration)
      guard !Task.isCancelled else { return }
      self?.flushLayoutSnapshot(worktreeID: worktreeID)
    }
  }

  /// Fires after the debounce window: builds the freshest record for
  /// `worktreeID` (live-grid + agent overlay), then queues the off-main
  /// per-key merge. Its only caller is `markLayoutDirty`.
  private func flushLayoutSnapshot(worktreeID: LayoutID) {
    layoutDirtyTasks[worktreeID] = nil
    guard let layoutState = layoutState(for: worktreeID) else { return }
    // A file written by a newer schema is served read-only; never write back.
    guard appStore?.withState({ $0.terminals.layoutsAreReadOnly }) != true else { return }
    let record = LayoutPersistence.record(
      for: layoutState.layout,
      runtime: ContentRuntime.liveValue,
      agentsBySurface: currentAgentsBySurface?() ?? [:]
    )
    layoutsWriter.enqueue(records: [worktreeID: recordChange(for: worktreeID, layout: record.layout)])
  }

  /// Persists which task a directory resolves to, so a relaunch reopens the
  /// one last selected. Queued now, in order with the record writes: one
  /// that removes the task also clears this entry, and must not be undone.
  /// The value is read here, not carried from the reducer turn that changed
  /// it: the reducer's effects can land in any order, and the last one to
  /// land must store what the state says now.
  func handleActiveTaskChanged(directoryID: Worktree.ID) {
    guard let terminals = appStore?.withState(\.terminals), !terminals.layoutsAreReadOnly else { return }
    layoutsWriter.enqueue(activeTask: terminals.activeTasks[directoryID], forDirectory: directoryID)
  }

  /// Upserts the task with its layout and sessions. The writer drops a task
  /// left with no tab only when the stored record lists no session either,
  /// so an empty layout is sent as is, never as a delete decided here. The
  /// directory only matters for a task not persisted yet: the host's, or for
  /// a hostless layout the one its legacy key spells.
  private func recordChange(
    for layoutID: LayoutID, layout: PaneLayout, releasing: [SessionKey] = []
  ) -> LayoutsIncrementalWriter.RecordChange {
    let directory =
      hosts[layoutID].map { TaskRecord.Directory(worktreeID: $0.worktreeID, host: $0.context.host) }
      ?? LayoutsTaskSplitter.directory(forLegacyKey: layoutID.persistenceKey)
    let terminals = appStore?.withState(\.terminals)
    let sessions = (terminals?.members[layoutID] ?? []).compactMap(\.sessionKey)
    return .record(
      layout: layout, directory: directory,
      sessions: sessions,
      storedSessions: terminals?.storedSessions ?? .pending,
      // A session that came back since is a member again: never released.
      createdAt: Date(), releasing: releasing.filter { !sessions.contains($0) })
  }

  /// Removes `worktreeID` from the store, bypassing the debounce and dropping
  /// its pending debounced save. Queued now, so it lands after every record
  /// already written for the task and before any written if it is created
  /// again.
  private func deleteLayoutSnapshot(worktreeID: LayoutID, onlyIfStoredOn directoryID: Worktree.ID? = nil) {
    layoutDirtyTasks[worktreeID]?.cancel()
    layoutDirtyTasks[worktreeID] = nil
    layoutsWriter.enqueue(records: [worktreeID: directoryID.map { .deleteIfOn($0) } ?? .delete])
  }

  /// Cancels every debounce timer still waiting. Called before the on-quit
  /// synchronous flush, with no suspension in between; that flush writes the
  /// tasks named here as they are now. Writes already made are not cancelled:
  /// they are on the writer's serial queue, and the quit write runs behind
  /// them on the same queue.
  func cancelPendingLayoutSaves() {
    cancelledSaves.formUnion(layoutDirtyTasks.keys)
    for task in layoutDirtyTasks.values { task.cancel() }
    layoutDirtyTasks.removeAll()
  }

  /// Tears down persistent zmx sessions for worktrees that just left the keep
  /// set. Parallel across surfaces; within one surface the remote kill precedes
  /// the local one (see `ZmxClient.killSurfaceSessions`), so the bound is one
  /// remote (15s) plus one local (5s) timeout regardless of N. Detached and
  /// unbudgeted; a quit inside that window leaves local survivors to the
  /// next-launch orphan reap (a host-side survivor has no reaper).
  /// `clearingTombstones` ids stay blocked from re-provisioning until this kill
  /// lands (so a reused id can't land in a session this then kills); confirmed on
  /// every path so a tombstone never leaks.
  private func killZmxSessions(
    _ sessionIDs: [String],
    remoteSessions: [(host: RemoteHost, sessionID: String)] = [],
    clearingTombstones contentIDs: [ContentID] = []
  ) {
    guard !sessionIDs.isEmpty || !remoteSessions.isEmpty else {
      for id in contentIDs { ContentRuntime.liveValue.confirmKill(id) }
      return
    }
    let client = zmxClient
    analyticsClient.capture(
      "terminal_persistence_session_killed",
      ["reason": "worktree_pruned", "count": sessionIDs.count, "remote_count": remoteSessions.count]
    )
    let plan = Self.killPlan(localSessionIDs: sessionIDs, remoteSessions: remoteSessions)
    Task.detached {
      await withTaskGroup(of: Void.self) { group in
        for entry in plan {
          group.addTask {
            await client.killSurfaceSessions(
              sessionID: entry.sessionID, remoteHost: entry.host, killLocal: entry.killLocal)
          }
        }
      }
      // The sessions are provably dead; clear the tombstones so the ids can be
      // reused without a late kill hitting a freshly provisioned session.
      await MainActor.run {
        for id in contentIDs { ContentRuntime.liveValue.confirmKill(id) }
      }
    }
  }

  /// One surface's session teardown: the host-side session (when remote) and the
  /// local session, run remote-first via `ZmxClient.killSurfaceSessions`.
  struct SurfaceSessionKill: Sendable {
    let sessionID: String
    let host: RemoteHost?
    let killLocal: Bool
  }

  /// Merges the local and remote kill lists into one entry per session so each
  /// surface's remote+local teardown runs in the safe order (see
  /// `ZmxClient.killSurfaceSessions`). A session present in only one list keeps
  /// that side; a session in both is torn down remote-first then local.
  static func killPlan(
    localSessionIDs: [String],
    remoteSessions: [(host: RemoteHost, sessionID: String)]
  ) -> [SurfaceSessionKill] {
    let localSet = Set(localSessionIDs)
    let remoteByID = Dictionary(remoteSessions.map { ($0.sessionID, $0.host) }) { first, second in
      // One host per session ID by construction; a collision leaks the dropped
      // host's session, so make it visible.
      terminalLogger.warning(
        "killPlan: one session on two hosts; keeping \(first.alias), dropping \(second.alias)")
      return first
    }
    let orderedIDs = localSessionIDs + remoteSessions.map(\.sessionID).filter { !localSet.contains($0) }
    var seen: Set<String> = []
    return orderedIDs.compactMap { id in
      guard seen.insert(id).inserted else { return nil }
      return SurfaceSessionKill(sessionID: id, host: remoteByID[id], killLocal: localSet.contains(id))
    }
  }

  func tabExists(worktreeID: LayoutID, tabID: TabID) -> Bool {
    layoutState(for: worktreeID)?.layout.pane(containingTab: tabID) != nil
  }

  func tabCanRename(worktreeID: LayoutID, tabID: TabID) -> Bool {
    layoutState(for: worktreeID)?.layout.pane(containingTab: tabID)?.tabs[id: tabID]?.isLocked == false
  }

  func surfaceExists(worktreeID: LayoutID, tabID: TabID, surfaceID: UUID) -> Bool {
    // Tab-hint tolerant: the surface's actual owner wins, matching the
    // surface-first resolution contract.
    layoutState(for: worktreeID)?.layout.tab(containingContent: ContentID(rawValue: surfaceID)) != nil
  }

  /// Checks whether a surface UUID exists anywhere in the worktree (across all tabs).
  func surfaceExistsInWorktree(worktreeID: LayoutID, surfaceID: UUID) -> Bool {
    layoutState(for: worktreeID)?.layout.tab(containingContent: ContentID(rawValue: surfaceID)) != nil
  }

  /// Whether a UUID is already used as a tab or content id in any loaded
  /// worktree. The runtime keys content globally and hibernation keys tabs
  /// globally, so an explicit id must be unique across worktrees in both id
  /// spaces; the creation gate rejects a collision in either.
  func idExistsAnywhere(_ id: UUID) -> Bool {
    guard let store = appStore else { return false }
    let contentID = ContentID(rawValue: id)
    let tabID = TabID(rawValue: id)
    return store.withState { state in
      for layout in state.terminals.layouts {
        if layout.layout.tab(containingContent: contentID) != nil { return true }
        if layout.layout.pane(containingTab: tabID) != nil { return true }
      }
      return false
    }
  }

  /// Surface IDs that live in this tab.
  func surfaceIDs(forTabID tabID: TabID) -> [UUID] {
    guard let store = appStore else { return [] }
    return store.withState { state in
      for layout in state.terminals.layouts {
        if let tab = layout.layout.pane(containingTab: tabID)?.tabs[id: tabID] {
          return [tab.content.id.rawValue]
        }
      }
      return []
    }
  }

  /// Surface IDs across every tab in this worktree.
  func surfaceIDs(forWorktreeID worktreeID: LayoutID) -> [UUID] {
    layoutState(for: worktreeID)?.layout.allContentIDs.map(\.rawValue) ?? []
  }

  /// Every surface currently known to the hydrated layout store. A missing
  /// host means the worktree has not been opened this launch, so its persisted
  /// content is represented as a snapshot rather than dormant live state.
  func terminalSessions() -> [TerminalSession] {
    guard let appStore else { return [] }
    return appStore.withState { state in
      state.terminals.layouts.flatMap { layoutState in
        let layoutID = layoutState.id
        let worktree = state.worktree(forLayout: layoutID)
        let host = hosts[layoutID]
        let worktreeName =
          worktree?.name ?? host?.context.name ?? URL(fileURLWithPath: layoutID.persistenceKey).lastPathComponent
        let directoryName = worktree?.workingDirectory.lastPathComponent ?? worktreeName
        return layoutState.layout.panes.flatMap { pane in
          pane.tabs.map { tab in
            let surfaceID = tab.content.id.rawValue
            let availability: TerminalSession.Availability =
              if host == nil {
                .snapshot
              } else if host?.liveSurface(surfaceID) != nil {
                .live
              } else {
                .dormant
              }
            return TerminalSession(
              layoutID: layoutID,
              worktreeID: worktree?.id ?? host?.worktreeID,
              worktreeName: worktreeName,
              directoryName: directoryName,
              tabID: tab.id,
              tabTitle: TabTitle.resolved(for: tab, runtime: ContentRuntime.liveValue),
              surfaceID: surfaceID,
              availability: availability,
              isFocused: selectedLayoutID == layoutID
                && layoutState.layout.focusedPaneID == pane.id
                && pane.selectedTabID == tab.id
            )
          }
        }
      }
      .sorted {
        ($0.worktreeName, $0.layoutID.persistenceKey, $0.tabTitle, $0.surfaceID.uuidString)
          < ($1.worktreeName, $1.layoutID.persistenceKey, $1.tabTitle, $1.surfaceID.uuidString)
      }
    }
  }

  /// Current screen for live content, else the last persisted scrollback tail.
  func sessionPreview(worktreeID: LayoutID, surfaceID: UUID) -> String? {
    screenPreview(worktreeID: worktreeID, surfaceID: surfaceID)
      ?? ScrollbackPreview.tail(surfaceID: surfaceID, maxLines: 40)
  }

  /// Writes raw bytes to one surface's PTY without focusing it, so CLI-driven
  /// prompts and key sequences reach a background agent. `false` when the
  /// surface is gone or dormant.
  func sendText(_ text: String, worktreeID: LayoutID, surfaceID: UUID) -> Bool {
    guard let surface = hosts[worktreeID]?.liveSurface(surfaceID) else { return false }
    surface.sendText(text)
    return true
  }

  /// The focused pane's selected content in a worktree, when its host exists.
  func focusedSurfaceID(worktreeID: LayoutID) -> UUID? {
    hosts[worktreeID]?.focusedTab?.content.id.rawValue
  }

  /// Current screen text of one live surface (the same cached read the
  /// accessibility tree uses). `nil` when the surface is gone or dormant.
  func screenPreview(worktreeID: LayoutID, surfaceID: UUID) -> String? {
    hosts[worktreeID]?.liveSurface(surfaceID)?.screenPreviewContents()
  }

  func isBlockingScriptRunning(kind: BlockingScriptKind, for worktreeID: LayoutID) -> Bool {
    hosts[worktreeID]?.isBlockingScriptRunning(kind: kind) == true
  }

  var hasInflightBlockingScripts: Bool {
    hosts.values.contains(where: \.hasInflightBlockingScripts)
  }

  /// Tear down every tracked surface AND reap any orphans the daemon still
  /// hosts. zmx is a long-lived per-user daemon that outlives our app quit,
  /// so "Quit and Terminate" must explicitly sweep orphan sessions or they
  /// would survive forever.
  func terminateAllSessions(killBudget: Duration = WorktreeTerminalManager.quitKillBudget) async {
    // Captured before `tearDown`, which clears the hosts' surface tracking.
    let trackedByWorktree = hosts.flatMap { worktreeID, host in
      host.allSurfaceIDs.map { (worktreeID: worktreeID, surfaceID: $0) }
    }
    let trackedSessionIDs = Set(trackedByWorktree.map { ZmxSessionID.make(surfaceID: $0.surfaceID) })
    // "Quit and Terminate" promises nothing keeps running, so the host-side
    // sessions of remote worktrees are swept too (best-effort over SSH).
    let trackedRemoteSessions = Self.remoteSessions(in: Array(hosts.values))
    // Commit reported titles before teardown: the content is still live, so
    // this reaches the layout before the snapshot save empties the runtime. A
    // commit after `tearDown` would re-run layout lifecycle reconciliation,
    // which sees the removed renderers as dormant and restarts the very session
    // watchers this teardown just stopped (the process survives a Terminate All).
    for entry in trackedByWorktree {
      commitReportedTitle(of: ContentID(rawValue: entry.surfaceID), worktreeID: entry.worktreeID)
    }
    isEndingAllSessions = true
    suppressHarnessEnd(for: trackedByWorktree.map(\.surfaceID))
    defer { isEndingAllSessions = false }
    for host in hosts.values {
      host.tearDown()
    }
    for entry in trackedByWorktree {
      let contentID = ContentID(rawValue: entry.surfaceID)
      guard let content = ContentRuntime.liveValue.content(for: contentID) else { continue }
      content.hibernate()
      ContentRuntime.liveValue.remove(contentID, tombstone: false)
    }
    emitHasAnyTerminalSurfaceIfNeeded()
    // This instance's tracked local sessions are killed. A remote surface's
    // local kill is gated behind its budgeted remote kill (see
    // `ZmxClient.killSurfaceSessions`); when the budget expires first, the
    // post-budget fallback retries it uncancelled. A kill that fails without
    // cancellation (stuck daemon) is not retried; either way what remains
    // locally is left to the next-launch orphan reap. The orphan subset (live and
    // untracked) is attach-aware: spared when a client is attached or the count
    // is unknown, so a concurrently-running instance keeps its sessions. Orphan
    // reaping is therefore eventually consistent: the last instance to quit
    // with no live clients sweeps what remains.
    let liveSessions = await zmxClient.listSessionsWithClients()
    let orphanSessions: [String]
    if let liveSessions {
      orphanSessions = liveSessions.filter { entry in
        !trackedSessionIDs.contains(entry.name) && entry.clients == 0
      }
      .map(\.name)
    } else {
      // nil = UNKNOWN probe; still force-kill tracked, but skip the orphan sweep.
      terminalLogger.info("Skipping quit-time orphan sweep: zmx session probe unavailable")
      orphanSessions = []
    }
    let allSessions = Array(trackedSessionIDs.union(orphanSessions))
    guard !allSessions.isEmpty || !trackedRemoteSessions.isEmpty else { return }
    analyticsClient.capture(
      "terminal_persistence_session_killed",
      [
        "reason": "user_quit",
        "count": allSessions.count,
        "orphan_count": orphanSessions.count,
        "remote_count": trackedRemoteSessions.count,
      ]
    )
    let client = zmxClient
    if !trackedRemoteSessions.isEmpty {
      terminalLogger.info(
        "Quit: tearing down \(trackedRemoteSessions.count) host-side zmx session(s), bounded by \(killBudget)"
      )
    }
    // Raced against a budget so an unreachable host cannot hold the quit path
    // for the full remote ssh timeout; stragglers are cancelled (best-effort).
    let plan = Self.killPlan(localSessionIDs: allSessions, remoteSessions: trackedRemoteSessions)
    let attemptedLocalKills = LockIsolated<Set<String>>([])
    await raceKillBudget(killBudget) {
      await withTaskGroup(of: Void.self) { kills in
        for entry in plan {
          kills.addTask {
            let issued = await client.killSurfaceSessions(
              sessionID: entry.sessionID, remoteHost: entry.host, killLocal: entry.killLocal)
            guard issued else { return }
            attemptedLocalKills.withValue { _ = $0.insert(entry.sessionID) }
          }
        }
      }
    }
    await killSurvivingLocalSessions(plan: plan, attempted: attemptedLocalKills.value)
  }

  /// Post-budget fallback: a local session whose gated kill lost the quit
  /// budget would otherwise keep its ssh reconnect loop hammering the host
  /// until the next-launch orphan reap. Ordering is moot by now (the paired
  /// remote kill already ran or was cancelled), so kill the survivors directly,
  /// bounded so a stuck daemon cannot re-hang quit.
  private func killSurvivingLocalSessions(
    plan: [SurfaceSessionKill],
    attempted: Set<String>
  ) async {
    let survivors = plan.filter { $0.killLocal && !attempted.contains($0.sessionID) }.map(\.sessionID)
    guard !survivors.isEmpty else { return }
    terminalLogger.warning(
      "Quit kill budget expired; retrying local kill for: \(survivors.joined(separator: ", "))")
    let client = zmxClient
    await raceKillBudget(Self.quitLocalFallbackBudget) {
      await withTaskGroup(of: Void.self) { kills in
        for id in survivors {
          kills.addTask { await client.killSession(id) }
        }
      }
    }
  }

  /// Runs `work` racing a `budget` timeout on the injected clock; whichever
  /// finishes first cancels the other, so a stuck kill cannot outlast the
  /// budget.
  private func raceKillBudget(_ budget: Duration, _ work: @escaping @Sendable () async -> Void) async {
    let clock = clock
    await withTaskGroup(of: Void.self) { group in
      group.addTask { await work() }
      group.addTask { try? await clock.sleep(for: budget) }
      defer { group.cancelAll() }
      await group.next()
    }
  }

  /// Cap on the quit-time kill sweep: comfortably above the local zmx cap (5s)
  /// so a local-only teardown is never truncated, well under the remote ssh cap
  /// (15s) so an unreachable host cannot make quit feel hung. A remote surface's
  /// local kill is gated behind its remote kill; when the budget cuts it off,
  /// `killSurvivingLocalSessions` retries it on its own short budget.
  static let quitKillBudget: Duration = .seconds(6)

  /// Bound on the post-budget local retry: local kills land in well under the
  /// local zmx cap (5s); 2s keeps worst-case quit around 8s, still under the
  /// remote ssh cap (15s).
  static let quitLocalFallbackBudget: Duration = .seconds(2)

  /// Reaps `supa-*` sessions zmx hosts that no persisted layout claims;
  /// catches orphans from crashes / force-quits. Attach-aware: a session with
  /// a live client (another Supacode instance or a manual `zmx attach`) is
  /// spared, and a failed probe reaps nothing.
  func reapOrphanSessions(knownSurfaceIDs: Set<UUID>) async {
    guard let liveSessions = await zmxClient.listSessionsWithClients() else {
      // nil = UNKNOWN (probe failed / timed out); never reap on no signal.
      terminalLogger.info("Skipping orphan reap: zmx session probe unavailable")
      return
    }
    let knownSessionIDs = Set(knownSurfaceIDs.map(ZmxSessionID.make(surfaceID:)))
    // Only reap orphans we positively know have zero attached clients; spare
    // clients>0 (in use) and clients==nil (unknown count).
    let orphans = liveSessions.filter { entry in
      !knownSessionIDs.contains(entry.name) && entry.clients == 0
    }
    .map(\.name)
    guard !orphans.isEmpty else { return }
    terminalLogger.info("Reaping \(orphans.count) orphan zmx session(s)")
    analyticsClient.capture(
      "terminal_persistence_session_killed",
      ["reason": "orphan_reaped", "count": orphans.count]
    )
    let client = zmxClient
    await withTaskGroup(of: Void.self) { group in
      for id in orphans {
        group.addTask { await client.killSession(id) }
      }
    }
  }

  func setNotificationsEnabled(_ enabled: Bool) {
    notificationsEnabled = enabled
    for host in hosts.values {
      host.setNotificationsEnabled(enabled)
    }
    emitNotificationIndicatorCountIfNeeded()
  }

  /// Re-applies the retention limit to every worktree, e.g. after the user lowers
  /// it in settings so an existing backlog is trimmed without waiting for the next
  /// notification.
  func enforceNotificationRetentionLimit() {
    for host in hosts.values {
      host.enforceNotificationRetentionLimit()
    }
    emitNotificationIndicatorCountIfNeeded()
  }

  func hasUnseenNotifications(for worktreeID: LayoutID) -> Bool {
    hosts[worktreeID]?.hasUnseenNotification == true
  }

  /// Locates the most recent unread notification across all managed
  /// worktrees whose surface still exists. Notifications whose surface has
  /// been closed are skipped in favour of the next-newest focusable unread.
  func latestUnreadNotificationLocation() -> NotificationLocation? {
    var best: NotificationLocation?
    var bestCreatedAt: Date?
    var skippedClosedSurface = false
    for (layoutID, host) in hosts {
      for notification in host.unreadNotifications() {
        if let bestCreatedAt, bestCreatedAt >= notification.createdAt { break }
        guard let tabID = host.tabID(containing: notification.surfaceID) else {
          skippedClosedSurface = true
          terminalLogger.debug(
            "latestUnreadNotificationLocation: skipping closed surface \(notification.surfaceID) "
              + "in \(layoutID); trying older unread."
          )
          continue
        }
        best = NotificationLocation(
          worktreeID: host.worktreeID,
          tabID: tabID,
          surfaceID: notification.surfaceID,
          notificationID: notification.id,
        )
        bestCreatedAt = notification.createdAt
        break
      }
    }
    if best == nil, skippedClosedSurface {
      terminalLogger.debug("latestUnreadNotificationLocation: all unread notifications point at closed surfaces.")
    }
    return best
  }

  /// Resolves the tab containing the given surface, if any.
  func tabID(forWorktreeID worktreeID: LayoutID, surfaceID: UUID) -> TabID? {
    hosts[worktreeID]?.tabID(containing: surfaceID)
  }

  func markNotificationRead(worktreeID: Worktree.ID, notificationID: UUID) {
    for layoutID in layoutIDs(hostedOn: worktreeID) {
      hosts[layoutID]?.markNotificationRead(id: notificationID)
      emitProjection(for: layoutID)
    }
  }

  func dismissNotification(worktreeID: Worktree.ID, notificationID: UUID) {
    for layoutID in layoutIDs(hostedOn: worktreeID) {
      hosts[layoutID]?.dismissNotification(notificationID)
      emitProjection(for: layoutID)
    }
  }

  /// Indicator and projection updates propagate via each state's notification
  /// callbacks. Every state is swept, not just the unread ones, so a surface
  /// whose unseen mirror drifted out of sync with its notifications is repaired.
  func markAllNotificationsRead() {
    let unread = hosts.values.count(where: \.hasUnseenNotification)
    terminalLogger.info("markAllNotificationsRead: clearing unread in \(unread) worktree(s).")
    for host in hosts.values {
      host.markAllNotificationsRead()
    }
  }

  private func handleSurfacesClosed(layoutID: LayoutID, surfaceIDs: Set<UUID>) {
    for surfaceID in surfaceIDs { pendingSurfaceInput.removeValue(forKey: surfaceID) }
    ScrollbackPersistence.removeFiles(surfaceIDs: surfaceIDs)
    emit(.surfacesClosed(layoutID: layoutID, surfaceIDs))
  }

  private func pruneBareSurfacesOnRestore(for layoutID: LayoutID, context: DirectoryContext) {
    guard let layout = layoutState(for: layoutID)?.layout else { return }
    guard
      TerminalRestorePruner.shouldPrune(
        isRemote: context.host != nil,
        settingEnabled: settingsFile.global.pruneBareSurfacesOnRestore,
        scrollbackEnabled: settingsFile.global.persistScrollbackEnabled,
        zmxBundled: zmxClient.isBundled(),
        liveSessionNames: liveZmxSessionNames
      )
    else { return }

    let pruned = TerminalRestorePruner.prunedLayout(layout) { content in
      let path = SupacodePaths.scrollbackFileURL(surfaceID: content.id.rawValue)
      guard let data = FileManager.default.contents(atPath: path.path(percentEncoded: false)) else {
        return false
      }
      return TerminalRestorePruner.isScrollbackMeaningful(data)
    }
    let keptIDs = Set(pruned?.allContentIDs.map(\.rawValue) ?? [])
    let prunedIDs = layout.allContentIDs.map(\.rawValue).filter { !keptIDs.contains($0) }
    guard !prunedIDs.isEmpty else { return }

    terminalLogger.info(
      "Pruning \(prunedIDs.count) bare surface(s) from restore for worktree \(layoutID)")
    ScrollbackPersistence.removeFiles(surfaceIDs: prunedIDs)
    let liveSessionNames = liveZmxSessionNames ?? []
    let livePrunedSessionNames = prunedIDs.map(ZmxSessionID.make(surfaceID:)).filter {
      liveSessionNames.contains($0)
    }
    self.liveZmxSessionNames?.subtract(livePrunedSessionNames)
    killZmxSessions(livePrunedSessionNames)

    let replacement = pruned ?? PaneLayout()
    if pruned == nil {
      fullyPrunedRestoreIDs.insert(layoutID)
    }
    sendTerminals(.replaceRestoredLayout(worktreeID: layoutID, layout: replacement))
    markLayoutDirty(worktreeID: layoutID)
  }

  func initialScrollbackPath(for surfaceID: UUID) -> String? {
    ScrollbackPersistence.replayFile(
      surfaceID: surfaceID,
      persistenceEnabled: settingsFile.global.persistScrollbackEnabled,
      zmxBundled: zmxClient.isBundled(),
      liveSessionNames: liveZmxSessionNames
    )
  }

  func resolveLiveZmxSessions() async {
    defer { hasResolvedLiveZmxSessions = true }
    guard zmxClient.isBundled() else {
      liveZmxSessionNames = []
      return
    }
    liveZmxSessionNames = await zmxClient.listSessionsWithClients().map { Set($0.map(\.name)) }
  }

  func saveScrollbackFiles() {
    guard settingsFile.global.persistScrollbackEnabled else { return }
    guard prepareScrollbackDirectory() else { return }
    for surface in liveSurfaces {
      writeScrollback(for: surface)
    }
  }

  private func saveScrollbackFilesCooperatively() async {
    guard settingsFile.global.persistScrollbackEnabled else { return }
    guard prepareScrollbackDirectory() else { return }
    let surfaces = liveSurfaces
    for surface in surfaces {
      writeScrollback(for: surface)
      await Task.yield()
    }
  }

  private var liveSurfaces: [GhosttySurfaceView] {
    ContentRuntime.liveValue.contents.values.compactMap { $0.renderer as? GhosttySurfaceView }
  }

  private func prepareScrollbackDirectory() -> Bool {
    do {
      try SupacodePaths.prepareScrollbackDirectory()
      return true
    } catch {
      terminalLogger.warning("Failed to prepare scrollback directory: \(error.localizedDescription)")
      return false
    }
  }

  private func writeScrollback(for surface: GhosttySurfaceView) {
    let path = SupacodePaths.scrollbackFileURL(surfaceID: surface.id).path(percentEncoded: false)
    if !surface.writeScrollback(to: path) {
      terminalLogger.debug("No scrollback to save for surface \(surface.id)")
    }
  }

  /// Embed `agentsBySurface` in each record so badges survive relaunch.
  func saveAllLayoutSnapshots(
    agentsBySurface: [UUID: [TerminalLayoutSnapshot.SurfaceAgentRecord]]? = nil
  ) {
    guard let terminals = appStore?.withState(\.terminals), !terminals.layoutsAreReadOnly else { return }
    // This write stands in for every debounced save still waiting. All
    // earlier writes, removals and transfers included, are ahead of it on
    // the writer's queue, so only what is here now is left to store.
    cancelPendingLayoutSaves()
    var changes: [LayoutID: LayoutsIncrementalWriter.RecordChange] = [:]
    for id in Set(hosts.keys).union(cancelledSaves) {
      guard let layoutState = layoutState(for: id) else { continue }
      let record = LayoutPersistence.record(
        for: layoutState.layout,
        runtime: ContentRuntime.liveValue,
        agentsBySurface: agentsBySurface ?? [:]
      )
      changes[id] = recordChange(for: id, layout: record.layout)
    }
    cancelledSaves.removeAll()
    // Also stands in for an active-task hint whose effect has not run yet.
    var activeTasks: [Worktree.ID: LayoutID?] = [:]
    for directoryID in Set(terminals.directories.values.map(\.worktreeID)) {
      activeTasks[directoryID] = .some(terminals.activeTasks[directoryID])
    }
    layoutsWriter.flushSync(records: changes, activeTasks: activeTasks)
  }

  func saveLayoutsAndScrollback(
    agentsBySurface: [UUID: [TerminalLayoutSnapshot.SurfaceAgentRecord]]? = nil
  ) {
    saveScrollbackFiles()
    saveAllLayoutSnapshots(agentsBySurface: agentsBySurface)
  }

  func persistAndTerminateAllSessions(
    agentsBySurface: [UUID: [TerminalLayoutSnapshot.SurfaceAgentRecord]]
  ) async {
    saveLayoutsAndScrollback(agentsBySurface: agentsBySurface)
    rememberSelectedWorktreeZoomOnQuit()
    await terminateAllSessions()
  }

  /// Capture the selected worktree's zoom at quit (no switch fires then).
  func rememberSelectedWorktreeZoomOnQuit() {
    guard let selectedLayoutID, let host = hosts[selectedLayoutID] else { return }
    rememberFocusedZoom(of: host)
  }

  /// Sample and persist the focused surface's zoomed font (worktree switch,
  /// quit); 0 clears a prior zoom, matching Ghostty dropping the override.
  private func rememberFocusedZoom(of host: WorktreeContentHost) {
    guard runtime.windowInheritsFontSize() else { return }
    guard let contentID = host.focusedContentID,
      let surface = host.liveSurface(contentID)?.surface
    else { return }
    @Shared(.appStorage(TerminalSurfaceRecipe.rememberedZoomFontSizeKey)) var stored: Double = 0
    $stored.withLock { $0 = Double(max(ghostty_surface_font_size(surface), 0)) }
  }

  private func resolveFocusedSurfaceBackground() -> NSColor {
    guard let selectedLayoutID,
      let host = hosts[selectedLayoutID],
      let surfaceState = host.focusedSurfaceState()
    else { return runtime.backgroundColor() }
    return Self.osc11BackgroundColor(
      kind: surfaceState.colorChangeKind,
      red: surfaceState.colorChangeR,
      green: surfaceState.colorChangeG,
      blue: surfaceState.colorChangeB
    ) ?? runtime.backgroundColor()
  }

  // OSC 11 sets the background; OSC 10/12 (foreground/cursor) and palette kinds
  // do not affect the window tint, so only the background kind resolves a color.
  static func osc11BackgroundColor(
    kind: ghostty_action_color_kind_e?,
    red: UInt8?,
    green: UInt8?,
    blue: UInt8?
  ) -> NSColor? {
    guard kind == GHOSTTY_ACTION_COLOR_KIND_BACKGROUND,
      let red, let green, let blue
    else { return nil }
    return NSColor(
      srgbRed: CGFloat(red) / 255,
      green: CGFloat(green) / 255,
      blue: CGFloat(blue) / 255,
      alpha: 1
    )
  }

  // The single funnel for focused-background changes: dedupes on the resolved
  // color so identical focus moves post nothing, then updates the stored source
  // and notifies the AppKit consumers (window background, pane appearance, tint).
  func refreshFocusedSurfaceBackground() {
    updateFocusedSurfaceBackground(resolveFocusedSurfaceBackground())
  }

  // Internal for tests; production goes through `refreshFocusedSurfaceBackground()`.
  func updateFocusedSurfaceBackground(_ color: NSColor) {
    guard !color.matchesTint(focusedSurfaceBackground) else { return }
    focusedSurfaceBackground = color
    NotificationCenter.default.post(name: .ghosttyFocusedSurfaceBackgroundDidChange, object: self)
  }

  // Chrome tint derived off the terminal background instead of the system accent:
  // whiteish on a dark terminal, blackish on light.
  func chromeOverlayTint() -> Color {
    focusedSurfaceColorScheme == .light ? .black : .white
  }

  // The focused terminal background's luminance as a scheme (dark terminal → .dark).
  func surfaceBackgroundColorScheme() -> ColorScheme {
    focusedSurfaceColorScheme
  }

  static func colorScheme(for background: NSColor) -> ColorScheme {
    background.isLightColor ? .light : .dark
  }

  var ghosttyRuntime: GhosttyRuntime { runtime }

  func unfocusedSplitOverlay() -> (fill: Color?, opacity: Double) {
    (runtime.unfocusedSplitFill(), runtime.unfocusedSplitOverlayOpacity())
  }

  // The user's `split-divider-color`, or the opaque asset fallback when unset.
  // Opaque, not a system separator: the terminal body is cut out of the window
  // tint, so a translucent divider would let the window blur show through the gap.
  func splitDividerColor() -> Color {
    runtime.splitDividerColor() ?? Color(.splitDivider)
  }

  private func emit(_ event: TerminalClient.Event) {
    guard let eventContinuation else {
      bufferPendingEvent(event)
      return
    }
    if let key = Self.coalesceKey(for: event) {
      guard lastEmittedCoalescable[key] != event else { return }
      lastEmittedCoalescable[key] = event
    }
    // During prune this fires first and clears the coalesce keys; invalidateCaches
    // then runs second only to clear the worktree-keyed lastEmittedProjections.
    for key in Self.invalidatedCoalesceKeys(by: event) {
      lastEmittedCoalescable.removeValue(forKey: key)
    }
    let result = eventContinuation.yield(event)
    if case .dropped(let shed) = result {
      terminalLogger.error(
        "Terminal event buffer full (cap \(eventBufferCap)); shed oldest buffered event: \(Self.label(for: shed))."
      )
      invalidateDedupe(for: shed)
      scheduleShedProjectionReplay(for: shed)
    }
  }

  /// Redeliver a shed projection next tick; shedding cleared its dedupe entry
  /// without reaching TCA, so the row would otherwise stay stale (#573).
  private func scheduleShedProjectionReplay(for shed: TerminalClient.Event) {
    guard case .worktreeProjectionChanged(let worktreeID, _) = shed else { return }
    // A replay that itself sheds must not chain another, or a persistently full
    // buffer would loop and evict live events every tick (#573).
    guard !isDrainingShedProjectionReplays else { return }
    let wasIdle = pendingShedProjectionReplays.isEmpty
    pendingShedProjectionReplays.insert(worktreeID)
    guard wasIdle else { return }
    Task { @MainActor [weak self] in self?.drainShedProjectionReplays() }
  }

  private func drainShedProjectionReplays() {
    let ids = pendingShedProjectionReplays
    pendingShedProjectionReplays.removeAll()
    isDrainingShedProjectionReplays = true
    defer { isDrainingShedProjectionReplays = false }
    for id in ids {
      emitProjection(forDirectory: id)
    }
  }

  /// A shed event never reached the consumer, so its dedupe entries must not
  /// suppress the next identical emit (#573).
  private func invalidateDedupe(for shed: TerminalClient.Event) {
    guard let key = Self.coalesceKey(for: shed) else { return }
    lastEmittedCoalescable.removeValue(forKey: key)
    switch shed {
    case .worktreeProjectionChanged(let worktreeID, _):
      lastEmittedProjections.removeValue(forKey: worktreeID)
    case .notificationIndicatorChanged:
      lastNotificationIndicatorCount = nil
    case .terminalHasAnySurfaceChanged(let hasAny):
      // Invert instead of nil: the gate defaults nil to false, which would
      // mask a shed `false` and strand a consumer at `true`.
      lastEmittedHasAnyTerminalSurface = !hasAny
    default:
      break
    }
  }

  /// Buffers an event emitted before a subscriber attaches. Coalescable state
  /// keeps only its latest value per key; lifecycle events accumulate up to a
  /// cap, dropping the oldest so the pre-subscription buffer stays bounded.
  private func bufferPendingEvent(_ event: TerminalClient.Event) {
    if let key = Self.coalesceKey(for: event) {
      pendingEvents.removeAll { Self.coalesceKey(for: $0) == key }
      pendingEvents.append(event)
      return
    }
    // Mirror the live-path teardown purge so a buffered projection for a
    // torn-down id can't replay ahead of its teardown on resubscribe.
    let invalidated = Set(Self.invalidatedCoalesceKeys(by: event))
    if !invalidated.isEmpty {
      pendingEvents.removeAll { Self.coalesceKey(for: $0).map(invalidated.contains) ?? false }
    }
    if pendingEvents.count >= Self.pendingEventCap {
      let dropped = pendingEvents.removeFirst()
      terminalLogger.error(
        "Pending terminal event buffer full (cap \(Self.pendingEventCap)); dropped oldest: \(Self.label(for: dropped))."
      )
    }
    pendingEvents.append(event)
  }

  /// Coalesce keys a teardown event invalidates. A coalesced value for a removed
  /// tab / worktree must not linger: a same-id reuse (snapshot restore reuses
  /// persisted tab UUIDs) would otherwise be wrongly deduped and dropped.
  private static func invalidatedCoalesceKeys(by event: TerminalClient.Event) -> [CoalesceKey] {
    switch event {
    case .worktreeStateTornDown(let worktreeID, let layoutID):
      [.worktreeProjection(worktreeID), .runStatus(worktreeID), .focus(layoutID)]
    default: []
    }
  }

  /// Clears the worktree-keyed lastEmittedProjections during prune; emit's purge has
  /// already cleared the coalesce keys, which this re-clears as a guard against drift.
  private func invalidateCaches(forPrunedLayout id: LayoutID, directoryID: Worktree.ID) {
    lastEmittedProjections.removeValue(forKey: directoryID)
    pendingShedProjectionReplays.remove(directoryID)
    for key in Self.invalidatedCoalesceKeys(by: .worktreeStateTornDown(worktreeID: directoryID, layoutID: id)) {
      lastEmittedCoalescable.removeValue(forKey: key)
    }
  }

  /// A directory is running while any of its tasks is.
  private func emitRunStatus(forDirectory directoryID: Worktree.ID) {
    let isRunning = hosts.values.contains { $0.worktreeID == directoryID && $0.runStatus == .running }
    emit(.runStatusChanged(worktreeID: directoryID, status: isRunning ? .running : .idle))
  }

  private func emitNotificationIndicatorCountIfNeeded() {
    let count = hosts.values.reduce(0) { $0 + $1.totalUnseenNotificationCount }
    if count != lastNotificationIndicatorCount {
      lastNotificationIndicatorCount = count
      emit(.notificationIndicatorChanged(count: count))
    }
  }

  /// Emits only on flip; nil previous treated as false to match the reducer's
  /// default and avoid a stream-start `hasAny: false` echo. Uses
  /// `hasAnySurface` (O(1) on `surfaces.isEmpty`) so the per-projection check
  /// doesn't walk every split tree.
  private func emitHasAnyTerminalSurfaceIfNeeded() {
    let hasAny = hosts.values.contains(where: \.hasAnySurface)
    let previous = lastEmittedHasAnyTerminalSurface ?? false
    guard hasAny != previous else { return }
    lastEmittedHasAnyTerminalSurface = hasAny
    emit(.terminalHasAnySurfaceChanged(hasAny: hasAny))
  }

  /// Runs `stop` on the worktree's existing terminal state, never minting one.
  /// A miss with a live state means the caller acted on a stale mirror, so force
  /// a fresh projection emit past the dedupe cache to reconcile it (#573).
  private func stopBlockingScripts(
    in layoutID: LayoutID, context: DirectoryContext, using stop: (WorktreeContentHost) -> Bool
  ) {
    guard let host = hostIfExists(for: layoutID) else {
      terminalLogger.warning("Stop requested for \(layoutID) with no terminal host")
      return
    }
    guard !stop(host) else { return }
    terminalLogger.warning("Stop requested for \(layoutID) with no matching script; re-emitting projection")
    forceEmitProjection(for: layoutID)
  }

  /// Re-delivers a worktree's projection past both dedupe layers, so a row that
  /// diverged from the cache (a reducer-side archived-strip) is reconciled even
  /// when the projection value is unchanged (#573).
  private func forceEmitProjection(for id: LayoutID) {
    guard let host = hosts[id] else { return }
    lastEmittedProjections.removeValue(forKey: host.worktreeID)
    lastEmittedCoalescable.removeValue(forKey: .worktreeProjection(host.worktreeID))
    emitProjection(for: id)
  }

  /// Builds the row projection and emits only when it diverges from the last
  /// emitted snapshot. Suppresses the no-op storms that PreToolUse / PostToolUse
  /// hook bursts produce after the per-row equality short-circuit lands.
  /// Skipped while no subscriber is attached so projections never accumulate in
  /// `pendingEvents` (the row reads its initial snapshot from the next live emit).
  private func emitProjection(for layoutID: LayoutID) {
    guard let host = hosts[layoutID] else { return }
    emitProjection(forDirectory: host.worktreeID)
  }

  /// The worktree row shows its directory, so its projection covers every
  /// task there: one task changing must not blank what another contributes.
  private func emitProjection(forDirectory directoryID: Worktree.ID) {
    guard eventContinuation != nil else { return }
    let projections = layoutIDs(hostedOn: directoryID).compactMap { hosts[$0]?.currentProjection() }
    guard let projection = WorktreeRowProjection.merged(projections) else { return }
    guard lastEmittedProjections[directoryID] != projection else { return }
    lastEmittedProjections[directoryID] = projection
    emit(.worktreeProjectionChanged(directoryID, projection))
    // hasAny can only flip when this worktree's surface set actually changed,
    // which `projectionChanged` already implies.
    emitHasAnyTerminalSurfaceIfNeeded()
  }
}

extension LayoutChangeObserver {
  /// The app's wiring: every layout, active-task and membership change ends
  /// up in the manager, which owns persistence.
  @MainActor
  static func persisting(through manager: WorktreeTerminalManager) -> LayoutChangeObserver {
    LayoutChangeObserver(
      layoutChanged: { layoutID in
        manager.handleLayoutChanged(for: layoutID)
      },
      activeTaskChanged: { directoryID in
        manager.handleActiveTaskChanged(directoryID: directoryID)
      },
      sessionsChanged: { layoutID in
        manager.markLayoutDirty(worktreeID: layoutID)
      }
    )
  }
}
