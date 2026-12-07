import ComposableArchitecture
import Foundation
import SupacodeSettingsShared

private nonisolated enum SettleGraceCancelID: Hashable, Sendable {
  case task(LayoutID)
}

struct PendingSessionLaunch: Equatable {
  let key: SessionKey
  let cwd: URL
  let command: String
  let requestID: UUID
  var launched: Bool = false
  var probing: Bool = false
  /// A brand-new agent rather than the resume of a known session.
  var isNewSession: Bool = false
  /// What a new task's first tab runs. A shell launch has no command; its key
  /// only names the launch. Resume never sets it.
  var kind: NewTaskKind = .agent
  /// The task whose row asked for the resume, whatever directory the
  /// session ran in. Checked again at launch: it may be gone, or no longer
  /// list the session, by then.
  var task: LayoutID?
}

/// A task a launch targeted whose first tab has not appeared yet. A launch
/// is free to start as soon as the previous one's command is sent, so several
/// can be waiting at once.
struct PendingTaskLaunch: Equatable {
  let layoutID: LayoutID
  let directoryID: Worktree.ID
  /// The session a resume minted the task for: its primary, listed once the
  /// task exists. A launch whose tab never appears lists nothing.
  var primary: SessionKey?
  /// Only the latest launch is shown when its tab appears. Selecting it
  /// earlier would bootstrap a plain shell tab into it.
  var isShown = true
  /// A task minted for a first tab on a directory that had none: when its
  /// tab appears it is shown only if that directory is still what the user
  /// looks at, and it is never selected as a task pick.
  var followsDirectory = false
}

struct PendingBranchMismatchResume: Equatable {
  let key: SessionKey
  let cwd: URL
  let command: String
  let recordedBranch: String
  let currentBranch: String
  var isProvisionalConflict: Bool = false
}

struct PreparedSessionResume: Equatable {
  let key: SessionKey
  let cwd: URL
  let command: String
}

struct BranchCaptureRequest: Equatable {
  let key: SessionKey
  let cwd: URL
}

extension AppFeature {
  static func focusedSurfaceID(state: State) -> UUID? {
    guard let selectedLayoutID = state.terminals.selectedLayoutID,
      let layout = state.terminals.layouts[id: selectedLayoutID]?.layout,
      let focusedPane = layout.panes.first(where: { $0.id == layout.focusedPaneID }),
      let selectedTab = focusedPane.tabs.first(where: { $0.id == focusedPane.selectedTabID })
    else { return nil }
    return selectedTab.content.id.rawValue
  }

  static func focusedSessionRowID(state: State) -> SessionRowID? {
    guard let surfaceID = focusedSurfaceID(state: state) else { return nil }
    // The row is the task's own; an agent no task row covers yet has its own.
    if let layoutID = state.terminals.selectedLayoutID,
      let taskRow = state.repositories.sessionItems[id: .task(layoutID)]?.id
    {
      return taskRow
    }
    return state.repositories.sessionSnapshots.first { $0.location.surfaceID == surfaceID }?.id
  }

  /// Where the task chord steps from: the task last asked for, since the
  /// terminal echoes a selection after the press that made it; else the
  /// focused row.
  static func sessionCycleOrigin(state: State) -> SessionRowID? {
    if let asked = state.repositories.selectedTaskID,
      let row = state.repositories.sessionItems[id: .task(asked)]?.id
    {
      return row
    }
    return focusedSessionRowID(state: state)
  }

  /// The directory facts for a task: the roster worktree's, else what the task
  /// itself recorded, so a task on a directory the roster no longer lists is
  /// still shown.
  static func directoryContext(forTask layoutID: LayoutID, directoryID: Worktree.ID, state: State) -> DirectoryContext {
    if let worktree = state.repositories.worktree(for: directoryID) { return DirectoryContext(worktree: worktree) }
    let recorded = state.terminals.directories[layoutID] ?? storedTask(layoutID, state: state)?.directory
    return DirectoryContext(orphan: recorded ?? TaskRecord.Directory(worktreeID: directoryID))
  }

  /// Shows the task that owns the session and focuses its surface. The layout
  /// is the location's own, never the directory's active task.
  static func focusSession(_ location: SessionLocation, state: State) -> Effect<Action> {
    @Dependency(TerminalClient.self) var terminalClient
    let context = directoryContext(forTask: location.layoutID, directoryID: location.directoryID, state: state)
    return .merge(
      .send(.repositories(.selectTask(location.layoutID, directory: location.directoryID))),
      .run { @MainActor _ in
        terminalClient.focusSurface(location.layoutID, context, location.tabID, location.surfaceID)
      }
    )
  }

  /// Shows a task with whatever it had focused. Only for a task that holds
  /// tabs; the command carries the task's identity and the manager checks
  /// again at delivery, so a task removed in between is never bootstrapped.
  static func focusTask(_ layoutID: LayoutID, directoryID: Worktree.ID, state: State) -> Effect<Action> {
    @Dependency(TerminalClient.self) var terminalClient
    // The row may outlive the task's last tab by one snapshot; showing an
    // emptied task would be showing nothing.
    guard taskHoldsTabs(layoutID, state: state) else { return .none }
    let context = directoryContext(forTask: layoutID, directoryID: directoryID, state: state)
    return .concatenate(
      .send(.repositories(.selectTask(layoutID, directory: directoryID))),
      .run { _ in
        await terminalClient.send(.showTask(layoutID, context, focusing: true))
      }
    )
  }

  /// Rows are rebuilt from tasks, so a selected task that no longer exists is dropped here.
  static func hasTask(_ layoutID: LayoutID, state: State) -> Bool {
    state.terminals.layouts[id: layoutID] != nil || storedTask(layoutID, state: state) != nil
  }

  /// Whether the task holds a tab on any pane: by its layout once it has one
  /// this run, else by its stored record.
  static func taskHoldsTabs(_ layoutID: LayoutID, state: State) -> Bool {
    if let live = state.terminals.layouts[id: layoutID] {
      return live.layout.panes.contains { !$0.tabs.isEmpty }
    }
    return storedTask(layoutID, state: state)?.layout.panes.contains { !$0.tabs.isEmpty } == true
  }

  /// Whether a task holds a tab on this directory: by its layout once it
  /// has one this run, else by its stored record.
  static func taskHoldsTabs(_ layoutID: LayoutID, onDirectory directoryID: Worktree.ID, state: State) -> Bool {
    guard state.terminals.layouts[id: layoutID] == nil else {
      return state.terminals.isTask(layoutID, onDirectory: directoryID)
    }
    guard let stored = storedTask(layoutID, state: state) else { return false }
    return stored.directory.worktreeID == directoryID && stored.layout.panes.contains { !$0.tabs.isEmpty }
  }

  /// The stored tasks as read at launch, less the ones removed since: the
  /// file is never re-read, so it still lists a task this run deleted.
  static func storedTasks(state: State) -> [TaskRecord] {
    let removed = state.terminals.removedLayoutIDs
    return state.repositories.persistedLayouts.tasks.values.filter { !removed.contains($0.id) }
  }

  static func storedTask(_ layoutID: LayoutID, state: State) -> TaskRecord? {
    guard !state.terminals.removedLayoutIDs.contains(layoutID) else { return nil }
    return state.repositories.persistedLayouts.tasks[layoutID.persistenceKey]
  }

  /// The sidebar highlight follows the focused tab. It only moves when the
  /// focused session does, so arrowing through dormant rows is not yanked back.
  static func syncSessionSelectionToFocus(state: inout State) {
    let rowID = focusedSessionRowID(state: state)
    // Until the row exists nothing is recorded, so the next pass retries.
    if let rowID, state.repositories.sessionItems[id: rowID] == nil { return }
    // A task was asked for and the terminal has not shown it yet: the focus
    // seen now is the one being left. Nothing is recorded, so the echo for
    // the asked task still lands. Only a task that can be shown is waited
    // for: one whose last tab closed is never echoed.
    if let asked = state.repositories.selectedTaskID,
      asked != state.terminals.selectedLayoutID,
      state.repositories.sessionItems[id: .task(asked)] != nil,
      taskHoldsTabs(asked, state: state)
    {
      return
    }
    guard rowID != state.lastFocusedSessionRowID else { return }
    state.lastFocusedSessionRowID = rowID
    state.repositories.selectSessionRow(rowID)
  }

  var sessionsLinkReducer: some Reducer<State, Action> {
    @Dependency(TerminalClient.self) var terminalClient
    return Reduce { state, action in
      switch action {
      case .agentPresence(.restoreFromSnapshotChecked):
        let tasks = Self.taskEntries(state: state)
        let index = Self.surfaceIndex(tasks: tasks)
        let snapshots = Self.sessionSnapshots(state: state, index: index)
        return .concatenate(
          Self.membershipEffect(state: state, index: index) ?? .none,
          .send(.repositories(.sessionSnapshotsChanged(snapshots))),
          .send(.repositories(.taskSnapshotsChanged(Self.taskSnapshots(tasks: tasks)))),
          // Ahead of the auto-settle pass below, which judges tasks as a whole.
          .send(
            .repositories(
              .taskSessionsChanged(
                Self.taskSessions(
                  TaskMembership.reconciled(
                    state.terminals.members, agents: Self.taskAgents(state: state, index: index)))))),
          .send(
            .repositories(
              .sessionsRestorationCompleted(
                Self.liveSessionKeys(state: state),
                hasUnresolvedLivePresence: Self.hasUnresolvedLivePresence(state: state, index: index)))))

      case .repositories(.sessionSnapshotsChanged):
        Self.syncSessionSelectionToFocus(state: &state)
        return .none

      case .agentPresence(.delegate(.surfacesChanged)), .terminals,
        .repositories(.delegate(.repositoriesChanged)):
        Self.syncSessionSelectionToFocus(state: &state)
        var effects: [Effect<Action>] = []
        let settled = Self.taskClosedForSettle(action, state: state)
        if let settled, let primary = Self.primarySession(of: settled, state: state) {
          effects.append(.send(.repositories(.settleSession(primary))))
        }
        let cancelled: LayoutID? =
          if case .terminals(.layouts(.element(let layoutID, .alert(.dismiss)))) = action { layoutID } else { nil }
        effects.append(Self.settleAdvanceEffect(closed: settled, cancelled: cancelled, state: &state))
        let keys = Self.liveSessionKeys(state: state)
        let tasks = Self.taskEntries(state: state)
        let index = Self.surfaceIndex(tasks: tasks)
        let unresolved = Self.hasUnresolvedLivePresence(state: state, index: index)
        if keys != state.repositories.sessionsLiveKeys
          || unresolved != state.repositories.sessionsHasUnresolvedLivePresence
        {
          effects.append(.send(.repositories(.sessionsLiveKeysChanged(keys, hasUnresolvedLivePresence: unresolved))))
        }
        let shownTasks = Self.sidebarTasks(tasks, state: state)
        let snapshots = Self.sessionSnapshots(state: state, index: Self.surfaceIndex(tasks: shownTasks))
        if snapshots != state.repositories.sessionSnapshots {
          effects.append(.send(.repositories(.sessionSnapshotsChanged(snapshots))))
        }
        let taskRows = Self.taskSnapshots(tasks: shownTasks)
        if taskRows != state.repositories.taskSnapshots {
          effects.append(.send(.repositories(.taskSnapshotsChanged(taskRows))))
        }
        let taskSessions = Self.taskSessions(state.terminals.members)
        if taskSessions != state.repositories.taskSessions {
          effects.append(.send(.repositories(.taskSessionsChanged(taskSessions))))
        }
        if let selected = state.repositories.selectedTask, !Self.hasTask(selected.id, state: state) {
          effects.append(.send(.repositories(.selectedTaskRemoved)))
        }
        var members = state.terminals.members
        let selection = Self.showLaunchedTaskIfReady(state: &state, members: &members)
        if let membership = Self.membershipEffect(state: state, index: index, members: members) {
          effects.append(membership)
        }
        if let selection { effects.append(selection) }
        if let pending = state.pendingSessionLaunch,
          !pending.launched, !pending.probing, state.pendingBranchMismatchResume == nil,
          case .repositories(.delegate(.repositoriesChanged)) = action,
          let effect = Self.launchPendingSessionIfReady(pending: pending, state: &state)
        {
          effects.append(effect)
        }
        guard !effects.isEmpty else { return .none }
        return .merge(effects)

      case .repositories(.delegate(.settleAndCloseSession(let key))):
        return Self.settleAndCloseSession(key, state: &state)

      case .repositories(.delegate(.settleTask(let layoutID))):
        return Self.settleTask(layoutID, state: &state)

      case .repositories(.delegate(.markRowUnread(let id, let unread))):
        let surfaces = Self.liveSurfaces(of: id, state: state)
        guard !surfaces.isEmpty else { return .none }
        return .send(.agentPresence(.markDoneUnseen(surfaces: surfaces, unseen: unread)))

      case .repositories(.delegate(.mergeTask(let source, let target))):
        return .send(.mergeTask(source, into: target))

      case .repositories(.delegate(.detachTab(let source, let tabID))):
        return .send(.detachTab(source, tabID: tabID))

      case .repositories(.activateSession(let id)),
        .repositories(.sessionItems(.element(id: let id, action: .activate))):
        return Self.resumeDeadPrimary(of: id, state: state)

      case .repositories(.delegate(.resumeSession(let key, let task))):
        if let pending = task ?? Self.taskLed(by: key, state: state), state.pendingSettleCloses.contains(pending) {
          return Self.undoSettle(pending, state: &state)
        }
        return Self.handleResumeSession(key, task: task, state: &state)

      case .resumeBranchProbeCompleted(let requestID, let currentBranch):
        return Self.finishResumeBranchProbe(
          requestID: requestID, currentBranch: currentBranch, state: &state)

      case .launchSessionCompleted(let requestID):
        @Dependency(\.date) var date
        guard let pending = state.pendingSessionLaunch, pending.requestID == requestID
        else { return .none }
        let key = pending.key
        state.recentSessionLaunchDate[key] = date.now
        state.pendingSessionLaunch = nil
        guard state.repositories.sessions[key]?.settledAt != nil else { return .none }
        return .send(.repositories(.unsettleSession(key)))

      case .terminalEvent(.agentHookEventReceived(let event)):
        // An agent running inside the surface's own is not its session:
        // nothing here follows it, and presence ignores it too.
        if AgentPresenceFeature.isFromNestedAgent(event, in: state.agentPresence) {
          return .send(.agentPresence(.hookEventReceived(event)))
        }
        let suppressEnd =
          event.eventName == .sessionEnd
          && (state.isQuitting || terminalClient.isHarnessEndSuppressed(event.surfaceID))
        let refresh: Effect<Action> =
          !suppressEnd
            && (event.eventName == .idle || event.eventName == .sessionStart || event.eventName == .sessionEnd)
          ? .send(.repositories(.sessionsRefreshRequested)) : .none
        let branchEffect = Self.enqueueBranchCapture(for: event, state: &state)
        let settlement: Effect<Action> =
          !state.isQuitting && !terminalClient.isHarnessEndSuppressed(event.surfaceID)
          ? Self.settleReplacedOrEndedSession(event: event, state: &state) : .none
        var activity: Effect<Action> = .none
        if event.eventName == .busy || event.eventName == .idle,
          let agent = SkillAgent(rawValue: event.agent), let ref = event.sessionRef,
          let timestamp = event.timestamp
        {
          activity = .send(
            .repositories(
              .sessionActivityObserved(
                SessionKey(harness: agent, sessionID: ref), timestamp)))
        }
        return .merge(.send(.agentPresence(.hookEventReceived(event))), refresh, branchEffect, settlement, activity)

      case .branchCaptureProbeCompleted(let key, let branch):
        state.branchCaptureInFlight = false
        var effects: [Effect<Action>] = []
        if let branch, !branch.isEmpty {
          effects.append(.send(.repositories(.sessionBranchCaptured(key: key, branch: branch))))
        }
        if let next = state.branchCaptureQueue.first {
          state.branchCaptureQueue.removeFirst()
          state.branchCaptureInFlight = true
          effects.append(Self.runBranchProbe(key: next.key, cwd: next.cwd))
        }
        return effects.isEmpty ? .none : .merge(effects)

      default:
        return .none
      }
    }
  }

  /// A changed session on a surface is a replacement, not a quit: the task
  /// stays open and only the replaced session is marked. A quit settles the
  /// task when it was the primary's and no other agent of the task is running.
  static func settleReplacedOrEndedSession(event: AgentHookEvent, state: inout State) -> Effect<Action> {
    guard let agent = SkillAgent(rawValue: event.agent) else { return .none }
    let presenceKey = AgentPresenceFeature.PresenceKey(agent: agent, surfaceID: event.surfaceID)
    let record = state.agentPresence.records[presenceKey]
    // Every event that puts its ref on the record, not only a start or a
    // busy: once presence holds the new ref, no later event differs from it.
    if AgentPresenceFeature.recordsSessionRef(of: event, in: state.agentPresence) {
      guard let newRef = event.sessionRef else { return .none }
      let new = SessionKey(harness: agent, sessionID: newRef)
      guard new.isValid else { return .none }
      if let oldRef = record?.sessionRef {
        guard newRef != oldRef else { return .none }
        state.endedSessions[presenceKey] = nil
        return replaceSession(
          SessionKey(harness: agent, sessionID: oldRef), with: new, onSurface: event.surfaceID, state: state)
      }
      // Pi ends the old session before it starts the next, so by now the
      // record is gone and the ended session is all that names the old one.
      guard let old = state.endedSessions.removeValue(forKey: presenceKey), old != new else { return .none }
      return replaceSession(old, with: new, onSurface: event.surfaceID, state: state)
    }
    guard event.eventName == .sessionEnd, let record, let oldRef = record.sessionRef,
      record.matchesSessionEnd(event)
    else { return .none }
    let key = SessionKey(harness: agent, sessionID: oldRef)
    // Only Pi says why it ended. A bare end may be a quit or the first half
    // of a replacement (Claude ends the session on `/clear` too).
    var reason: String?
    if agent == .pi {
      guard event.sessionRef == oldRef, let named = event.shutdownReason, named != "reload" else { return .none }
      reason = named
    }
    let isQuit = reason == "quit"
    state.endedSessions[presenceKey] = isQuit ? nil : key
    if reason != nil, !isQuit {
      // `new`, `resume`, `fork`: the replaced session is marked, nothing closes.
      return .send(.repositories(.settleSession(key)))
    }
    let index = surfaceIndex(state: state)
    guard let layoutID = index[event.surfaceID]?.layoutID,
      let members = state.terminals.members[layoutID], members.contains(.session(key))
    else {
      // No task lists it: there is only the session to mark.
      return .send(.repositories(.settleSession(key)))
    }
    let othersAreRunning = state.agentPresence.records.keys.contains {
      $0 != presenceKey && index[$0.surfaceID]?.layoutID == layoutID
    }
    // A tangent quitting settles nothing, and the primary quitting beside a
    // running tangent leaves the task open: settling would close its tabs.
    guard members.first == .session(key), !othersAreRunning else { return .none }
    // Tabs close only for a quit the harness named, from a local process. A
    // bare or remote end cannot be told from an agent that is still there.
    // Nor may they close while the record tracks another process: the ending
    // one leaves it, and any other may be an agent still running on this tab.
    // Nor before the stored sessions load: until then the first to report
    // leads the list, and it may be a tangent of a stored primary.
    let hasSiblingProcess = record.pids.contains { $0 != event.pid }
    guard isQuit, event.pid != nil, !hasSiblingProcess, state.terminals.storedSessions != .pending else {
      return .send(.repositories(.settleSession(key)))
    }
    // The session is over whatever the close confirmation says.
    // An agent quitting must not raise a dialog on its own; the layout's
    // alert waits until its task is on screen.
    return .merge(
      .send(.repositories(.settleSession(key))),
      .send(.terminals(.layouts(.element(id: layoutID, action: .closeAllTabsRequested)))))
  }

  /// `new` takes `old`'s slot in the task that owns the surface. `old` is
  /// only marked settled; `new` is running, so a mark on it is lifted.
  private static func replaceSession(
    _ old: SessionKey, with new: SessionKey, onSurface surfaceID: UUID, state: State
  ) -> Effect<Action> {
    var effects: [Effect<Action>] = []
    if let layoutID = surfaceIndex(state: state)[surfaceID]?.layoutID {
      effects.append(.send(.terminals(.sessionReplaced(layoutID, old: old, new: new))))
    }
    if state.repositories.sessions[old]?.settledAt == nil {
      effects.append(.send(.repositories(.settleSession(old))))
    }
    if state.repositories.sessions[new]?.settledAt != nil {
      effects.append(.send(.repositories(.unsettleSession(new))))
    }
    return .concatenate(effects)
  }

  // MARK: - Task settle

  /// The task's primary session: the first member, once its agent has reported.
  static func primarySession(of layoutID: LayoutID, state: State) -> SessionKey? {
    if let members = state.terminals.members[layoutID] { return members.first?.sessionKey }
    return storedTask(layoutID, state: state)?.sessions.first
  }

  /// A task is settled exactly when its current primary's entry is.
  static func isTaskSettled(_ layoutID: LayoutID, state: State) -> Bool {
    guard let primary = primarySession(of: layoutID, state: state) else { return false }
    return state.repositories.sessions[primary]?.settledAt != nil
  }

  /// Settles the task: closes every tab behind one confirmation (the
  /// close-confirmation setting still guards a busy one) and marks its
  /// current primary once they are closing, so a cancelled confirmation
  /// settles nothing. A task with no tabs open is only marked. A shell-only
  /// task has no session to mark; its last tab closing removes it. A task
  /// not on screen asks in the main window: its layout's own alert is only
  /// presented for the shown layout.
  static func settleTask(_ layoutID: LayoutID, state: inout State) -> Effect<Action> {
    guard let layout = state.terminals.layouts[id: layoutID], !layout.layout.allContentIDs.isEmpty else {
      guard let primary = primarySession(of: layoutID, state: state) else { return .none }
      return .send(.repositories(.settleSession(primary)))
    }
    let grace = settleGraceSeconds
    if grace > 0, let primary = primarySession(of: layoutID, state: state) {
      return settleWithGrace(layoutID, primary: primary, seconds: grace, state: &state)
    }
    guard layoutID != state.shownTerminal?.layoutID, offScreenSettleNeedsConfirmation else {
      return .send(.terminals(.layouts(.element(id: layoutID, action: .closeAllTabsRequested))))
    }
    guard state.alert == nil else { return .none }
    state.alert = settleConfirmationAlert(layoutID, tabCount: layout.layout.allContentIDs.count)
    return .none
  }

  private static var settleGraceSeconds: Int {
    @Shared(.settingsFile) var settingsFile: SettingsFile
    return settingsFile.global.settleGraceSeconds
  }

  /// The undo window is the confirmation: the primary is marked and the row
  /// hidden now, the tabs close only once the window passes without an undo.
  private static func settleWithGrace(
    _ layoutID: LayoutID, primary: SessionKey, seconds: Int, state: inout State
  ) -> Effect<Action> {
    @Dependency(\.continuousClock) var clock
    state.pendingSettleCloses.removeAll { $0 == layoutID }
    state.pendingSettleCloses.append(layoutID)
    return .merge(
      .send(.repositories(.settleSession(primary))),
      sidebarSnapshotsEffect(state: state),
      leaveShownTask(layoutID, state: state),
      .run { send in
        try await clock.sleep(for: .seconds(seconds))
        await send(.settleGraceExpired(layoutID))
      }
      .cancellable(id: SettleGraceCancelID.task(layoutID), cancelInFlight: true)
    )
  }

  /// The settled task leaves the screen at once, its tabs kept for an undo:
  /// on to the next live task, or to no selection when there is none.
  private static func leaveShownTask(_ layoutID: LayoutID, state: State) -> Effect<Action> {
    guard state.shownTerminal?.layoutID == layoutID else { return .none }
    guard nextLiveRow(after: .task(layoutID), outside: layoutID, state: state) != nil else {
      return .send(.repositories(.selectWorktree(nil)))
    }
    return advanceEffect(after: .task(layoutID), outside: layoutID, state: state)
  }

  /// Re-derived at delivery: an undone, unsettled or removed task closes nothing.
  static func settleGraceExpired(_ layoutID: LayoutID, state: inout State) -> Effect<Action> {
    guard state.pendingSettleCloses.contains(layoutID) else { return .none }
    state.pendingSettleCloses.removeAll { $0 == layoutID }
    guard state.terminals.layouts[id: layoutID] != nil, isTaskSettled(layoutID, state: state) else { return .none }
    return .send(.terminals(.layouts(.element(id: layoutID, action: .closeAllTabsConfirmed))))
  }

  static func cancelSettleGrace(_ layoutID: LayoutID, state: inout State) -> Effect<Action> {
    state.pendingSettleCloses.removeAll { $0 == layoutID }
    return .cancel(id: SettleGraceCancelID.task(layoutID))
  }

  /// Unsettling a session also ends the undo window of the task it leads, so
  /// its tabs stay open.
  static func unsettleSession(_ key: SessionKey, state: inout State) -> Effect<Action> {
    guard let layoutID = taskLed(by: key, state: state), state.pendingSettleCloses.contains(layoutID) else {
      return .send(.repositories(.unsettleSession(key)))
    }
    return .concatenate(
      cancelSettleGrace(layoutID, state: &state),
      .send(.repositories(.unsettleSession(key))),
      sidebarSnapshotsEffect(state: state)
    )
  }

  static func undoSettle(_ layoutID: LayoutID, state: inout State) -> Effect<Action> {
    var effects: [Effect<Action>] = [cancelSettleGrace(layoutID, state: &state)]
    if let primary = primarySession(of: layoutID, state: state) {
      effects.append(.send(.repositories(.unsettleSession(primary))))
    }
    effects.append(sidebarSnapshotsEffect(state: state))
    if let directoryID = state.terminals.directories[layoutID]?.worktreeID ?? state.worktree(forLayout: layoutID)?.id {
      effects.append(focusTask(layoutID, directoryID: directoryID, state: state))
    }
    return .concatenate(effects)
  }

  /// A task inside its undo window is hidden from the sidebar's live rows so
  /// it reads as settled while its tabs are still open.
  static func sidebarTasks(_ tasks: [TaskEntry], state: State) -> [TaskEntry] {
    guard !state.pendingSettleCloses.isEmpty else { return tasks }
    return tasks.filter { !state.pendingSettleCloses.contains($0.layoutID) }
  }

  private static func sidebarSnapshotsEffect(state: State) -> Effect<Action> {
    let tasks = sidebarTasks(taskEntries(state: state), state: state)
    let snapshots = sessionSnapshots(state: state, index: surfaceIndex(tasks: tasks))
    let taskRows = taskSnapshots(tasks: tasks)
    var effects: [Effect<Action>] = []
    if snapshots != state.repositories.sessionSnapshots {
      effects.append(.send(.repositories(.sessionSnapshotsChanged(snapshots))))
    }
    if taskRows != state.repositories.taskSnapshots {
      effects.append(.send(.repositories(.taskSnapshotsChanged(taskRows))))
    }
    return .concatenate(effects)
  }

  /// Busyness lives on the content runtime, out of the app's reach, so
  /// `.busy` asks as `.always` does.
  private static var offScreenSettleNeedsConfirmation: Bool {
    @Shared(.settingsFile) var settingsFile: SettingsFile
    return settingsFile.global.confirmCloseTab != .never
  }

  private static func settleConfirmationAlert(_ layoutID: LayoutID, tabCount: Int) -> AlertState<Alert> {
    AlertState {
      TextState(tabCount == 1 ? "Close Tab?" : "Close \(tabCount) Tabs?")
    } actions: {
      ButtonState(role: .destructive, action: .confirmSettleTask(layoutID, tabCount: tabCount)) { TextState("Close") }
      ButtonState(role: .cancel, action: .cancelSettleTask(layoutID)) { TextState("Cancel") }
    } message: {
      TextState(tabCount == 1 ? "Closing will end this tab's session." : "Closing will end these tabs' sessions.")
    }
  }

  /// A tab opened while the confirmation waited was not asked about, so
  /// the user is asked again with the new count instead of losing it.
  static func confirmSettleTask(_ layoutID: LayoutID, shownTabCount: Int, state: inout State) -> Effect<Action> {
    let tabCount = state.terminals.layouts[id: layoutID]?.layout.allContentIDs.count ?? 0
    guard tabCount <= shownTabCount else {
      state.alert = settleConfirmationAlert(layoutID, tabCount: tabCount)
      return .none
    }
    return .send(.terminals(.layouts(.element(id: layoutID, action: .closeAllTabsConfirmed))))
  }

  /// The task an app-level settle confirmation is asking about.
  static func settleConfirmationTask(_ alert: AlertState<Alert>?) -> LayoutID? {
    for button in alert?.buttons ?? [] {
      if case .confirmSettleTask(let layoutID, _) = button.action.action { return layoutID }
    }
    return nil
  }

  /// A settle confirmation that leaves by any way but its Close button
  /// (dismissed, or replaced by another alert) settles nothing, so the
  /// settle-and-advance waiting on it is dropped.
  static func settleConfirmationDisplaced(
    _ asking: LayoutID, by action: Action, state: inout State
  ) -> Effect<Action> {
    if case .alert(.presented(.confirmSettleTask)) = action { return .none }
    let dismissed: Bool = if case .alert(.dismiss) = action { true } else { false }
    if dismissed { state.alert = nil }
    guard dismissed || settleConfirmationTask(state.alert) != asking else { return .none }
    return settleAdvanceEffect(closed: nil, cancelled: asking, state: &state)
  }

  /// The task whose tabs this action just closed for a settle: a close-all
  /// that needed no confirmation, or its confirmation. Read after the
  /// layout reducer ran: a task still asking, or with a tab left open (one
  /// opened while the confirmation waited is asked about again), is not settled.
  static func taskClosedForSettle(_ action: Action, state: State) -> LayoutID? {
    switch action {
    case .terminals(.layouts(.element(let layoutID, .closeAllTabsRequested))),
      .terminals(.layouts(.element(let layoutID, .closeAllTabsConfirmed))),
      .terminals(.layouts(.element(let layoutID, .alert(.presented(.confirmCloseAll))))):
      guard let layout = state.terminals.layouts[id: layoutID] else { return layoutID }
      return layout.alert == nil && layout.layout.allContentIDs.isEmpty ? layoutID : nil
    default:
      return nil
    }
  }

  /// The surfaces a row's unread mark covers: the session's own, or every
  /// agent surface of a task.
  static func liveSurfaces(of id: SessionRowID, state: State) -> Set<UUID> {
    let snapshots = state.repositories.sessionSnapshots
    switch id {
    case .implicit(let key):
      return Set(snapshots.filter { $0.sessionKey == key }.map(\.location.surfaceID))
    case .provisional(_, let surfaceID):
      return [surfaceID]
    case .task(let layoutID):
      return Set(snapshots.filter { $0.location.layoutID == layoutID }.map(\.location.surfaceID))
    }
  }

  /// The task a session leads. A session two tasks lead resolves to the one
  /// it runs in, else the lowest key.
  static func taskLed(by key: SessionKey, state: State) -> LayoutID? {
    let led = state.terminals.members.filter { $0.value.first == .session(key) }.map(\.key)
    if let shown = state.repositories.sessionLocation(for: key)?.layoutID, led.contains(shown) {
      return shown
    }
    return led.min { $0.persistenceKey < $1.persistenceKey }
  }

  /// Every task's sessions, primary first, for the task-level auto-settle.
  static func taskSessions(_ members: [LayoutID: [TaskMember]]) -> [LayoutID: [SessionKey]] {
    members.compactMapValues {
      let sessions = $0.compactMap(\.sessionKey)
      return sessions.isEmpty ? nil : sessions
    }
  }

  // MARK: - Launch orchestration

  /// The directory of the task on screen, remote host included. A tab of
  /// that task may run elsewhere (a tangent); the task's directory is still
  /// where its next sibling starts.
  static func currentTaskContext(state: State) -> DirectoryContext? {
    guard let layoutID = currentTaskID(state: state) else { return nil }
    return taskContext(layoutID, state: state)
  }

  /// The task on screen, while it exists.
  static func currentTaskID(state: State) -> LayoutID? {
    guard let layoutID = state.repositories.selectedTaskID ?? state.terminals.selectedLayoutID,
      hasTask(layoutID, state: state)
    else { return nil }
    return layoutID
  }

  /// A task's directory as it is now, remote host included; nil once the task
  /// is gone.
  static func taskContext(_ layoutID: LayoutID, state: State) -> DirectoryContext? {
    guard hasTask(layoutID, state: state),
      let directoryID = state.terminals.directories[layoutID]?.worktreeID
        ?? storedTask(layoutID, state: state)?.directory.worktreeID
        ?? state.worktree(forLayout: layoutID)?.id
    else { return nil }
    return directoryContext(forTask: layoutID, directoryID: directoryID, state: state)
  }

  /// The local path of the task on screen. A remote task has none: its path
  /// names nothing on this machine.
  static func currentTaskDirectory(state: State) -> URL? {
    guard let context = currentTaskContext(state: state), context.host == nil else { return nil }
    return context.workingDirectory.standardizedFileURL
  }

  static func newSessionCwdFallback(state: State) -> URL {
    if let taskDirectory = currentTaskDirectory(state: state) { return taskDirectory }
    if let focused = focusedSessionRowID(state: state),
      let cwd = cwd(for: focused, state: state)
    {
      return cwd
    }
    if let selected = state.repositories.sessionSelection,
      let cwd = cwd(for: selected, state: state)
    {
      return cwd
    }
    if let worktree = state.repositories.worktree(for: state.repositories.selectedWorktreeID) {
      return worktree.workingDirectory.standardizedFileURL
    }
    return FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
  }

  private static func cwd(for rowID: SessionRowID, state: State) -> URL? {
    guard let item = state.repositories.sessionItems[id: rowID] else { return nil }
    return URL(fileURLWithPath: item.cwd).standardizedFileURL
  }

  /// A manual settle of a session by its key means "done with this". On a
  /// task's primary it settles the task. On any other session it marks that
  /// session and closes its own tab the way Cmd-W would: a tangent must not
  /// take the rest of its task down with it.
  static func settleAndCloseSession(_ key: SessionKey, state: inout State) -> Effect<Action> {
    if let layoutID = taskLed(by: key, state: state) { return settleTask(layoutID, state: &state) }
    let closes = state.repositories.sessionSnapshots.filter { $0.sessionKey == key }.map {
      Effect<Action>.send(
        .terminals(
          .layouts(
            .element(
              id: $0.location.layoutID,
              action: .contentRequestedClose(
                content: ContentID(rawValue: $0.location.surfaceID), scope: .tab)))))
    }
    return .merge([.send(.repositories(.settleSession(key)))] + closes)
  }

  static func handleSettleSessionAndAdvance(state: inout State) -> Effect<Action> {
    // Behind another dialog a settle could neither ask nor be answered.
    guard state.alert == nil else { return .none }
    let currentID = focusedSessionRowID(state: state) ?? state.repositories.sessionSelection
    let shownBefore = state.shownTerminal?.layoutID
    let settledTask: LayoutID?
    let settleEffect: Effect<Action>
    switch currentID {
    case .implicit(let key):
      settledTask = taskLed(by: key, state: state)
      settleEffect = settleAndCloseSession(key, state: &state)
    case .task(let layoutID):
      settledTask = layoutID
      settleEffect = settleTask(layoutID, state: &state)
    case .provisional, nil:
      return .none
    }
    guard let currentID else { return .none }
    // A shown task settled under a grace window has already left the screen.
    if let settledTask, state.pendingSettleCloses.contains(settledTask), settledTask == shownBefore {
      return settleEffect
    }
    // A task with tabs open may ask before closing; the advance follows the answer.
    if let settledTask, !state.pendingSettleCloses.contains(settledTask),
      state.terminals.layouts[id: settledTask]?.layout.allContentIDs.isEmpty == false
    {
      state.pendingSettleAdvance = currentID
      return settleEffect
    }
    return .merge(settleEffect, advanceEffect(after: currentID, outside: settledTask, state: state))
  }

  /// The deferred half of a settle-and-advance, once `settled`'s tabs are
  /// closed (or the confirmation was cancelled: then there is nowhere to go).
  static func settleAdvanceEffect(
    closed settled: LayoutID?, cancelled: LayoutID?, state: inout State
  ) -> Effect<Action> {
    guard let pending = state.pendingSettleAdvance else { return .none }
    let pendingTask: LayoutID? =
      switch pending {
      case .task(let layoutID): layoutID
      case .implicit(let key): taskLed(by: key, state: state)
      case .provisional: nil
      }
    if let cancelled, cancelled == pendingTask {
      state.pendingSettleAdvance = nil
      return .none
    }
    guard let settled, settled == pendingTask else { return .none }
    state.pendingSettleAdvance = nil
    return advanceEffect(after: pending, outside: settled, state: state)
  }

  private static func advanceEffect(
    after currentID: SessionRowID, outside settledTask: LayoutID?, state: State
  ) -> Effect<Action> {
    guard let target = nextLiveRow(after: currentID, outside: settledTask, state: state),
      let targetItem = state.repositories.sessionItems[id: target],
      let location = targetItem.location
    else { return .none }
    var effects: [Effect<Action>] = [
      RepositoriesFeature.focusEffect(id: target, location: location).map(Action.repositories)
    ]
    if case .implicit(let targetKey) = target, targetItem.lifecycle == .settled {
      effects.append(.send(.repositories(.unsettleSession(targetKey))))
    }
    return .merge(effects)
  }

  /// The next live row after `current`, skipping rows of the task being
  /// settled: its tabs are closing, so advancing must land on another task.
  private static func nextLiveRow(
    after current: SessionRowID, outside settledTask: LayoutID?, state: State
  ) -> SessionRowID? {
    let live = state.repositories.sessionsSidebarStructure.liveIDs
    let start = live.firstIndex(of: current).map { $0 + 1 } ?? 0
    for offset in live.indices {
      let id = live[(start + offset) % live.count]
      guard id != current else { continue }
      if let settledTask, state.repositories.sessionItems[id: id]?.location?.layoutID == settledTask { continue }
      return id
    }
    return nil
  }

  static func handleSessionDeeplink(
    key: SessionKey, action: Deeplink.SessionAction, state: inout State
  ) -> Effect<Action> {
    guard key.isValid else {
      state.alert = AlertState { TextState("Invalid session id. Expected harness:id.") }
      return .none
    }
    let indexed = state.repositories.sessionSummaries.contains { $0.id == key }
    let live = state.repositories.sessionLocation(for: key) != nil
    let inGrace = taskLed(by: key, state: state).map(state.pendingSettleCloses.contains) ?? false
    guard indexed || live || inGrace else {
      state.alert = AlertState {
        TextState("Session not found. Run `supacode session list` to choose one.")
      }
      return .none
    }
    switch action {
    case .settle(close: true): return settleAndCloseSession(key, state: &state)
    case .settle(close: false): return .send(.repositories(.settleSession(key)))
    case .unsettle: return unsettleSession(key, state: &state)
    }
  }

  /// A task asked for by row id, from the palette or the menu. The row is
  /// read again now: one removed since the list was built, or a task whose
  /// record went, gets nothing. A task whose primary is running lands on
  /// the primary's surface, not on whatever tab the task last had focused;
  /// otherwise the row's own activation does the rest, so a task that is
  /// running by now is focused, not started twice.
  static func handleActivateTask(_ rowID: SessionRowID, state: inout State) -> Effect<Action> {
    if case .task(let layoutID) = rowID, state.pendingSettleCloses.contains(layoutID) {
      return undoSettle(layoutID, state: &state)
    }
    guard state.repositories.sessionItems[id: rowID] != nil else {
      repositoriesLogger.warning("Activate task: \(rowID.sortKey) has no row")
      return .none
    }
    guard case .task(let layoutID) = rowID else { return .send(.repositories(.activateSession(rowID))) }
    guard hasTask(layoutID, state: state) else {
      repositoriesLogger.warning("Activate task: \(layoutID.persistenceKey) is gone")
      return .none
    }
    guard let primary = primarySurfaceLocation(of: layoutID, state: state) else {
      return .send(.repositories(.activateSession(rowID)))
    }
    state.repositories.selectSessionRow(rowID)
    return focusSession(primary, state: state)
  }

  /// A task row opened while its primary lies dead in one of the task's tabs:
  /// the process went with the last run (a reboot, a crash) and the tab came
  /// back as a bare shell. The row's own activation shows the task; this
  /// picks that tab and types the session's native resume command into it.
  /// Only the primary, and only from the offer made at restore, so a shell
  /// the user left after quitting the agent is never typed into, and the
  /// spent offer makes a second click a plain show.
  static func resumeDeadPrimary(of rowID: SessionRowID, state: State) -> Effect<Action> {
    guard case .task(let layoutID) = rowID, !state.pendingSettleCloses.contains(layoutID),
      let primary = primarySession(of: layoutID, state: state),
      !liveSessionKeys(state: state).contains(primary)
    else { return .none }
    let index = surfaceIndex(state: state)
    let offers = state.agentPresence.resumeCandidates
      .filter { key, candidate in
        index[key.surfaceID]?.layoutID == layoutID
          && SessionKey(harness: key.agent, sessionID: candidate.sessionRef) == primary
      }
      .keys.sorted { $0.surfaceID.uuidString < $1.surfaceID.uuidString }
    // A tab another agent has since started in is no shell to type a
    // command into. Every offer for the primary is spent with the one used,
    // so it is started once however many tabs it died in.
    let target = offers.first { state.agentPresence.bySurface[$0.surfaceID] == nil }
    let spent = Effect<Action>.merge(offers.map { .send(.agentPresence(.resumeCandidateConsumed(key: $0))) })
    guard let target, let entry = index[target.surfaceID],
      let sessionRef = state.agentPresence.resumeCandidates[target]?.sessionRef,
      let command = AgentResumeCommand.command(agent: target.agent, sessionRef: sessionRef)
    else { return .none }
    @Dependency(TerminalClient.self) var terminalClient
    let context = directoryContext(forTask: layoutID, directoryID: entry.directoryID, state: state)
    let surfaceID = target.surfaceID
    return .merge(
      spent,
      .run { _ in
        await terminalClient.send(
          .focusSurface(layoutID, context, tabID: entry.tabID, surfaceID: surfaceID, input: command))
      }
    )
  }

  /// Where the task's primary session runs right now, within the task. Nil
  /// for a dormant primary, a shell-only task, or one whose primary ran off
  /// into another task.
  static func primarySurfaceLocation(of layoutID: LayoutID, state: State) -> SessionLocation? {
    guard let primary = primarySession(of: layoutID, state: state) else { return nil }
    return state.repositories.sessionSnapshots.first {
      $0.sessionKey == primary && $0.location.layoutID == layoutID
    }?.location
  }

  static func handleUnsettleCurrentSession(state: inout State) -> Effect<Action> {
    let currentID = focusedSessionRowID(state: state) ?? state.repositories.sessionSelection
    if case .task(let layoutID) = currentID, state.pendingSettleCloses.contains(layoutID) {
      return undoSettle(layoutID, state: &state)
    }
    guard let currentID, let key = state.repositories.sessionItems[id: currentID]?.sessionKey else { return .none }
    return unsettleSession(key, state: &state)
  }

  static func handleNextSessionNeedsMe(state: inout State) -> Effect<Action> {
    let focusedRow = focusedSessionRowID(state: state)
    // The task last asked for, as the task chord: the terminal echoes a
    // jump after the press that made it.
    let origin = sessionCycleOrigin(state: state)
    let target = state.repositories.nextAttentionTarget(
      after: origin ?? state.repositories.sessionSelection,
      // A surface only means something against the row it was read with.
      focusedSurfaceID: origin == focusedRow ? focusedSurfaceID(state: state) : nil)
    // A task removed since the last snapshot: focusing it would host it again.
    guard let target, hasTask(target.location.layoutID, state: state) else { return .none }
    state.repositories.selectSessionRow(target.rowID)
    return .send(.repositories(.delegate(.focusSession(target.location))))
  }

  static func handleNewSession(directory: URL?, kind: NewTaskKind = .agent, state: inout State) -> Effect<Action> {
    guard state.pendingSessionLaunch == nil else { return .none }
    @Dependency(\.uuid) var uuid
    // Cmd-N names the task on screen, local or remote: its directory is
    // re-read when the launch lands, so a task closed or merged away by
    // then gets no sibling, and an orphan keeps its recorded directory
    // without being registered again. Nothing is checked on disk: a remote
    // directory cannot be, and a local one is the task's own already.
    if directory == nil, let task = currentTaskID(state: state) {
      guard let live = launchDirectory(for: .task(task), state: state) else {
        repositoriesLogger.warning("New session: task \(task.persistenceKey) has no live directory")
        return .none
      }
      return launchNewSession(in: live, source: .task(task), kind: kind, state: &state)
    }
    let cwd = (directory ?? newSessionCwdFallback(state: state)).standardizedFileURL
    let cwdPath = cwd.path(percentEncoded: false)
    var isDir: ObjCBool = false
    guard
      FileManager.default.fileExists(atPath: cwdPath, isDirectory: &isDir),
      isDir.boolValue,
      FileManager.default.isReadableFile(atPath: cwdPath)
    else {
      repositoriesLogger.warning("New session: cwd not found or not readable: \(cwdPath)")
      return .none
    }
    let requestID = uuid()
    var pending = PendingSessionLaunch(
      key: SessionKey(harness: .pi, sessionID: "new:\(requestID.uuidString)"),
      cwd: cwd,
      command: Self.newTaskCommand(kind),
      requestID: requestID,
      isNewSession: true,
      kind: kind
    )
    // A path that names a roster directory takes the row's own rule: one
    // archived, missing or winding down is refused here as it is from the
    // picker's known rows.
    if let worktree = worktreeForCwd(cwd, state: state) {
      guard let directory = rosterDirectory(worktree.id, state: state) else {
        repositoriesLogger.warning("New session: directory \(worktree.id.rawValue) is not a live roster entry")
        return .none
      }
      pending.launched = true
      state.pendingSessionLaunch = pending
      return launchSessionTab(pending, directory: directory, source: .roster(worktree.id), state: &state)
    }
    state.pendingSessionLaunch = pending
    return .send(.repositories(.registerSessionFolder(cwd)))
  }

  /// The directory a new task may start on now, by its source's rule, or nil.
  /// A roster row must still be a live roster entry: a directory the roster no
  /// longer lists is refused even while a task is still open or stored on it.
  /// Cmd-N on a task re-reads that task's own directory while the task
  /// exists (an orphan task keeps its recorded one; a roster directory must be
  /// live). A resume into a task needs the task to still list the session.
  /// The manager asks the same question at delivery, so what is decided here
  /// is only what is sent, never what gets created.
  static func launchDirectory(for source: NewTaskSource, state: State) -> DirectoryContext? {
    switch source {
    case .roster(let directoryID):
      return rosterDirectory(directoryID, state: state)
    case .task(let layoutID):
      return liveTaskDirectory(layoutID, state: state)
    case .resume(let layoutID, let key):
      guard taskDirectory(layoutID, listing: key, state: state) != nil else { return nil }
      return liveTaskDirectory(layoutID, state: state)
    }
  }

  /// A task's directory as it is now, live: a roster row must not be
  /// archived, missing or terminating; an orphan keeps its recorded one.
  static func liveTaskDirectory(_ layoutID: LayoutID, state: State) -> DirectoryContext? {
    guard let context = taskContext(layoutID, state: state) else { return nil }
    guard state.repositories.worktree(for: context.worktreeID) != nil else { return context }
    return rosterDirectory(context.worktreeID, state: state)
  }

  /// A task's directory while a blocking script of `kind` may launch on it. A
  /// user script follows `liveTaskDirectory`. A wind-down script (delete,
  /// archive) runs inside its own row phase, which `liveTaskDirectory` would
  /// refuse as terminating: its roster row must be in exactly that phase; an
  /// orphan has no row and so no phase.
  static func scriptTaskDirectory(_ layoutID: LayoutID, kind: BlockingScriptKind, state: State) -> DirectoryContext? {
    guard let phase = kind.windDownPhase else { return liveTaskDirectory(layoutID, state: state) }
    guard let context = taskContext(layoutID, state: state) else { return nil }
    return scriptDirectory(context.worktreeID, phase: phase, state: state)
  }

  /// A roster directory while a blocking script of `kind` may launch on it;
  /// the first-tab counterpart of `scriptTaskDirectory`.
  static func scriptDirectory(_ directoryID: Worktree.ID, kind: BlockingScriptKind, state: State) -> DirectoryContext? {
    guard let phase = kind.windDownPhase else { return rosterDirectory(directoryID, state: state) }
    return scriptDirectory(directoryID, phase: phase, state: state)
  }

  /// The roster row in exactly `phase`, decided on current state: a row that
  /// left the phase since the launch was queued (torn down, cancelled or
  /// finished another way) gets no script tab. An archived row may still be
  /// deleted, so only the roster listing and the phase are checked.
  private static func scriptDirectory(
    _ directoryID: Worktree.ID, phase: SidebarItemFeature.State.Lifecycle, state: State
  ) -> DirectoryContext? {
    guard let worktree = state.repositories.worktree(for: directoryID), !worktree.isMissing,
      state.repositories.sidebarItems[id: directoryID]?.lifecycle == phase
    else { return nil }
    return DirectoryContext(worktree: worktree)
  }

  /// A live roster entry and nothing else: no orphan fallback. A row the
  /// picker or a sidebar button offered came from the roster, so once the
  /// roster no longer lists it the offer is void even while a task is still
  /// open or stored on that directory.
  static func rosterDirectory(_ directoryID: Worktree.ID, state: State) -> DirectoryContext? {
    guard let worktree = state.repositories.worktree(for: directoryID),
      !worktree.isMissing, !state.repositories.isWorktreeArchived(directoryID),
      state.repositories.sidebarItems[id: directoryID]?.lifecycle.isTerminating != true
    else { return nil }
    return DirectoryContext(worktree: worktree)
  }

  /// Mints a task on a directory the roster lists, local or remote. Nothing
  /// is asked and no path is checked here: the directory is the row's own,
  /// looked up on current state so a row gone, archived or winding down
  /// since it was offered mints nothing, even while an orphan task is still
  /// open or stored on it: that fallback is Cmd-N's, not an offered row's.
  static func handleNewTask(
    inDirectory directoryID: Worktree.ID, kind: NewTaskKind = .agent, state: inout State
  ) -> Effect<Action> {
    guard state.pendingSessionLaunch == nil else { return .none }
    guard let directory = rosterDirectory(directoryID, state: state) else {
      repositoriesLogger.warning("New task: directory \(directoryID.rawValue) is not a live roster entry")
      return .none
    }
    return launchNewSession(in: directory, source: .roster(directoryID), kind: kind, state: &state)
  }

  private static func newTaskCommand(_ kind: NewTaskKind) -> String {
    switch kind {
    case .agent:
      @Shared(.settingsFile) var settingsFile: SettingsFile
      return settingsFile.global.effectiveNewTaskCommand
    case .shell: return ""
    }
  }

  private static func launchNewSession(
    in directory: DirectoryContext, source: NewTaskSource, kind: NewTaskKind, state: inout State
  ) -> Effect<Action> {
    @Dependency(\.uuid) var uuid
    let requestID = uuid()
    let pending = PendingSessionLaunch(
      key: SessionKey(harness: .pi, sessionID: "new:\(requestID.uuidString)"),
      cwd: directory.workingDirectory,
      command: Self.newTaskCommand(kind),
      requestID: requestID,
      launched: true,
      isNewSession: true,
      kind: kind
    )
    state.pendingSessionLaunch = pending
    return launchSessionTab(pending, directory: directory, source: source, state: &state)
  }

  private static func handleResumeSession(
    _ key: SessionKey, task: LayoutID?, state: inout State
  ) -> Effect<Action> {
    @Dependency(\.date) var date
    if let last = state.recentSessionLaunchDate[key],
      date.now.timeIntervalSince(last) < 10
    {
      return .none
    }
    guard let prepared = prepareResumeSession(key, state: &state) else { return .none }
    @Dependency(\.uuid) var uuid
    let pending = PendingSessionLaunch(
      key: key, cwd: prepared.cwd, command: prepared.command, requestID: uuid(), probing: true, task: task)
    state.pendingSessionLaunch = pending
    return runResumeBranchProbe(pending)
  }

  static func confirmBranchMismatchResume(state: inout State) -> Effect<Action> {
    guard let pending = state.pendingBranchMismatchResume else { return .none }
    state.pendingBranchMismatchResume = nil
    return startPreparedResume(
      PreparedSessionResume(key: pending.key, cwd: pending.cwd, command: pending.command),
      requestID: state.pendingSessionLaunch?.requestID, state: &state)
  }

  static func cancelBranchMismatchResume(state: inout State) -> Effect<Action> {
    state.pendingBranchMismatchResume = nil
    state.pendingSessionLaunch = nil
    return .none
  }

  private static func prepareResumeSession(
    _ key: SessionKey,
    state: inout State
  ) -> PreparedSessionResume? {
    guard state.pendingSessionLaunch == nil, state.pendingBranchMismatchResume == nil else { return nil }
    guard let cwd = state.repositories.sessionCwd(for: key) else { return nil }
    let rawParts = key.rawValue.split(separator: ":", maxSplits: 1).map(String.init)
    guard rawParts.count == 2, let harness = SkillAgent(rawValue: rawParts[0]) else { return nil }
    guard let command = AgentResumeCommand.command(agent: harness, sessionRef: rawParts[1]) else { return nil }
    let standardCwd = URL(fileURLWithPath: cwd).standardizedFileURL
    let cwdPath = standardCwd.path(percentEncoded: false)
    var isDir: ObjCBool = false
    guard
      FileManager.default.fileExists(atPath: cwdPath, isDirectory: &isDir),
      isDir.boolValue,
      FileManager.default.isReadableFile(atPath: cwdPath)
    else {
      repositoriesLogger.warning("Session resume: cwd not found or not readable: \(cwd)")
      let name = standardCwd.lastPathComponent.isEmpty ? cwdPath : standardCwd.lastPathComponent
      state.alert = AlertState { TextState("Cannot resume: \"\(name)\" is not accessible.") }
      return nil
    }
    return PreparedSessionResume(key: key, cwd: standardCwd, command: command)
  }

  private static func runResumeBranchProbe(_ pending: PendingSessionLaunch) -> Effect<Action> {
    @Dependency(GitClientDependency.self) var gitClient
    return .run { send in
      let currentBranch = await gitClient.branchName(pending.cwd)
      await send(.resumeBranchProbeCompleted(requestID: pending.requestID, currentBranch: currentBranch))
    }
  }

  private static func finishResumeBranchProbe(
    requestID: UUID,
    currentBranch: String?,
    state: inout State
  ) -> Effect<Action> {
    guard let pending = state.pendingSessionLaunch,
      pending.requestID == requestID, pending.probing
    else { return .none }
    state.pendingSessionLaunch?.probing = false
    let key = pending.key
    let cwd = pending.cwd
    let command = pending.command
    if let location = runningLocation(of: key, preferring: pending.task, state: state) {
      state.pendingSessionLaunch = nil
      state.pendingBranchMismatchResume = nil
      state.alert = nil
      return focusSession(location, state: state)
    }
    let branches = state.repositories.sessions[key]?.branches ?? []
    let hasBranchHistory = !branches.isEmpty
    let resolvedBranch: String?
    if let branch = currentBranch, !branch.isEmpty {
      resolvedBranch = branch
    } else if hasBranchHistory {
      state.pendingSessionLaunch = nil
      state.alert = AlertState {
        TextState("Cannot resume: branch probe failed at \"\(cwd.path(percentEncoded: false))\".")
      }
      return .none
    } else {
      resolvedBranch = nil
    }
    let recordedBranch =
      hasBranchHistory && resolvedBranch.map({ !branches.contains($0) }) == true
      ? branches.last : nil
    let isProvisional = hasProvisionalSameHarnessCwd(key: key, cwd: cwd, state: state)
    let isMismatch = recordedBranch != nil
    guard isProvisional || isMismatch else {
      return startPreparedResume(
        PreparedSessionResume(key: key, cwd: cwd, command: command),
        requestID: requestID, state: &state)
    }
    state.pendingBranchMismatchResume = PendingBranchMismatchResume(
      key: key, cwd: cwd, command: command,
      recordedBranch: recordedBranch ?? "",
      currentBranch: resolvedBranch ?? "",
      isProvisionalConflict: isProvisional)
    let title: String
    let message: String
    if isProvisional && isMismatch {
      title = "Session conflict"
      message =
        "An agent already running in \(cwd.path(percentEncoded: false)) has not reported its "
        + "session yet and may be this session. This folder is on \(resolvedBranch ?? "") but "
        + "the session last worked on \(recordedBranch ?? ""). "
        + "Supacode will not checkout branches for you."

    } else if isProvisional {
      title = "Session already starting"
      message =
        "An agent already running in \(cwd.path(percentEncoded: false)) has not reported its "
        + "session yet and may be this session. Resume Anyway to start a second session."
    } else {
      title = "Resume on different branch?"
      message =
        "This session last worked on \(recordedBranch ?? ""), but this folder is "
        + "on \(resolvedBranch ?? ""). Supacode will not checkout branches for you."
    }
    state.alert = AlertState {
      TextState(title)
    } actions: {
      ButtonState(role: .cancel, action: .cancelBranchMismatchResume) { TextState("Cancel") }
      ButtonState(action: .confirmBranchMismatchResume) { TextState("Resume Anyway") }
    } message: {
      TextState(message)
    }
    return .none
  }

  private static func hasProvisionalSameHarnessCwd(
    key: SessionKey, cwd: URL, state: State
  ) -> Bool {
    let rawParts = key.rawValue.split(separator: ":", maxSplits: 1).map(String.init)
    guard let harness = SkillAgent(rawValue: rawParts.first ?? "") else { return false }
    return state.repositories.sessionSnapshots.contains { snap in
      snap.harness == harness && snap.sessionRef == nil
        && URL(fileURLWithPath: snap.cwd).standardizedFileURL == cwd
    }
  }

  private static func startPreparedResume(
    _ prepared: PreparedSessionResume,
    requestID reservedID: UUID? = nil,
    state: inout State
  ) -> Effect<Action> {
    guard state.pendingSessionLaunch == nil || state.pendingSessionLaunch?.requestID == reservedID
    else { return .none }
    // The reserved launch is the one that was probed and confirmed: its task
    // goes with it.
    let target = state.pendingSessionLaunch?.task
    if let location = runningLocation(of: prepared.key, preferring: target, state: state) {
      state.pendingSessionLaunch = nil
      state.pendingBranchMismatchResume = nil
      state.alert = nil
      return focusSession(location, state: state)
    }
    @Dependency(\.uuid) var uuid
    let requestID = reservedID ?? uuid()
    var pending = PendingSessionLaunch(
      key: prepared.key, cwd: prepared.cwd, command: prepared.command, requestID: requestID, task: target)
    if let target {
      // A resume named a task; a task gone since the probe began is not
      // replaced by a fresh one on its directory.
      guard let directory = taskDirectory(target, listing: prepared.key, state: state) else {
        state.pendingSessionLaunch = nil
        return .none
      }
      pending.launched = true
      state.pendingSessionLaunch = pending
      return launchSessionTab(pending, directory: directory, into: target, state: &state)
    }
    if let worktree = worktreeForCwd(prepared.cwd, state: state) {
      pending.launched = true
      state.pendingSessionLaunch = pending
      return launchSessionTab(pending, directory: DirectoryContext(worktree: worktree), state: &state)
    }
    state.pendingSessionLaunch = pending
    return .send(.repositories(.registerSessionFolder(prepared.cwd)))
  }

  /// Where a session runs, on the asked-for task's own surface when it runs
  /// in several.
  private static func runningLocation(
    of key: SessionKey, preferring task: LayoutID?, state: State
  ) -> SessionLocation? {
    if let task,
      let inTask = state.repositories.sessionSnapshots.first(where: {
        $0.sessionKey == key && $0.location.layoutID == task
      })
    {
      return inTask.location
    }
    return state.repositories.sessionLocation(for: key)
  }

  /// The directory of a task a resume named, while the task still exists and
  /// still lists the session. A removed task is never launched into: a tab
  /// on its id would bring it back.
  static func taskDirectory(_ layoutID: LayoutID, listing key: SessionKey, state: State) -> DirectoryContext? {
    guard hasTask(layoutID, state: state),
      let recorded = state.terminals.directories[layoutID] ?? storedTask(layoutID, state: state)?.directory
    else { return nil }
    let listed =
      state.terminals.members[layoutID]?.contains(.session(key))
      ?? storedTask(layoutID, state: state)?.sessions.contains(key) ?? false
    guard listed else { return nil }
    return directoryContext(forTask: layoutID, directoryID: recorded.worktreeID, state: state)
  }

  /// A session resumes where it ran. The `cd` is always sent, even for the
  /// task's own directory: a new tab inherits the focused tab's pwd, and that
  /// tab may have `cd`ed away.
  static func resumeInput(_ pending: PendingSessionLaunch) -> String {
    "cd \(ZmxAttach.shellQuote(pending.cwd.standardizedFileURL.path)) && \(pending.command)"
  }

  private static func launchPendingSessionIfReady(
    pending: PendingSessionLaunch,
    state: inout State
  ) -> Effect<Action>? {
    guard let worktree = worktreeForCwd(pending.cwd, state: state) else { return nil }
    // Registered since the request, but the roster's rule still applies: a
    // folder that arrived archived or winding down launches nothing, and
    // the request is dropped rather than left waiting for a roster change.
    guard let directory = rosterDirectory(worktree.id, state: state) else {
      repositoriesLogger.warning("New session: registered directory \(worktree.id.rawValue) is not live")
      state.pendingSessionLaunch = nil
      return .none
    }
    state.pendingSessionLaunch?.launched = true
    return launchSessionTab(pending, directory: directory, source: .roster(worktree.id), state: &state)
  }

  private static func worktreeForCwd(_ cwd: URL, state: State) -> Worktree? {
    let folderID = Repository.folderWorktreeID(for: cwd)
    if let found = state.repositories.worktree(for: folderID) { return found }
    return state.repositories.repositories.flatMap(\.worktrees).first {
      $0.workingDirectory.standardizedFileURL == cwd
    }
  }

  /// Launches into a task, never into "the directory": a new agent always
  /// gets a task of its own, and so does a session no task lists. The task
  /// is created by its first tab, so no launch leaves an empty one behind.
  /// `target` is a task the caller already checked (`taskDirectory`): the
  /// tab goes there and nowhere else, starting in the session's own directory.
  /// `source` is what a new task's launch carries across the boundary; a
  /// resume carries the target task's identity, or the roster directory's
  /// when it mints, and the manager re-derives the directory at delivery.
  private static func launchSessionTab(
    _ pending: PendingSessionLaunch, directory: DirectoryContext, source: NewTaskSource? = nil,
    into target: LayoutID? = nil, state: inout State
  ) -> Effect<Action> {
    @Dependency(TerminalClient.self) var terminalClient
    @Dependency(\.uuid) var uuid
    let listed =
      pending.isNewSession
      ? nil : task(listing: pending.key, onDirectory: directory.worktreeID, preferring: pending.task, state: state)
    let owner = target ?? listed
    let layoutID = owner ?? LayoutID(task: uuid())
    // The resumed session is the minted task's primary before its agent
    // reports. It is listed when the task's first tab exists, not here, so a
    // launch that never gets a tab leaves no member for a task that is not there.
    let primary = owner == nil && !pending.isNewSession ? pending.key : nil
    // Earlier launches still waiting for their tab keep their primary; only
    // this one, the latest, is shown.
    state.pendingTaskLaunches.removeAll { $0.layoutID == layoutID }
    for index in state.pendingTaskLaunches.indices { state.pendingTaskLaunches[index].isShown = false }
    state.pendingTaskLaunches.append(
      PendingTaskLaunch(layoutID: layoutID, directoryID: directory.worktreeID, primary: primary))
    let command = owner == nil ? pending.command : resumeInput(pending)
    let requestID = pending.requestID
    // Identity only crosses the boundary: the manager resolves the directory
    // again when the command lands, by the source's rule, and refuses what
    // is not live then. A resume into a task names that task, whether the
    // caller named it or the task was found listing the session, so one
    // merged, removed, archived or no longer listing the session by delivery
    // gets no tab; a resume that mints names the roster directory it resumes in.
    let launchSource =
      owner.map { NewTaskSource.resume(into: $0, pending.key) } ?? source ?? .roster(directory.worktreeID)
    let create: TerminalClient.Command = .createTaskTab(
      layoutID, source: launchSource, input: pending.kind == .agent ? command : nil, focusing: true)
    return .run { send in
      await terminalClient.send(create)
      await send(.launchSessionCompleted(requestID: requestID))
    }
  }

  /// The directories the new-task picker offers: live roster rows, the
  /// directory of the task on screen first (so ↵ equals Cmd-N, remote
  /// included), then by MRU, then sidebar order.
  static func newTaskDirectories(state: State) -> [NewTaskDirectory] {
    let repositories = state.repositories
    let currentID = currentTaskContext(state: state)?.worktreeID
    let mruRank: [Worktree.ID: Int] = Dictionary(
      repositories.worktreeMRU.enumerated().map { ($1, $0 + 1) },
      uniquingKeysWith: { first, _ in first }
    )
    let live = repositories.orderedSidebarItems()
      .filter { $0.lifecycle == .idle && !repositories.isWorktreeArchived($0.id) }
      .compactMap { repositories.worktree(for: $0.id) }
      .filter { !$0.isMissing }
    let ranked = live.enumerated().sorted { lhs, rhs in
      let lhsRank = lhs.element.id == currentID ? 0 : mruRank[lhs.element.id] ?? Int.max
      let rhsRank = rhs.element.id == currentID ? 0 : mruRank[rhs.element.id] ?? Int.max
      guard lhsRank == rhsRank else { return lhsRank < rhsRank }
      return lhs.offset < rhs.offset
    }
    return ranked.map { newTaskDirectory($0.element, repositories: repositories) }
  }

  private static func newTaskDirectory(
    _ worktree: Worktree, repositories: RepositoriesFeature.State
  ) -> NewTaskDirectory {
    let localPath = worktree.localWorkingDirectory?.standardizedFileURL.path(percentEncoded: false)
    let repositoryName =
      worktree.isFolder
      ? nil : repositories.repositoryID(containing: worktree.id).flatMap { repositories.repositoryName(for: $0) }
    return NewTaskDirectory(
      id: worktree.id,
      name: worktree.name,
      repositoryName: repositoryName,
      path: localPath.map(BrowsePath.abbreviate) ?? worktree.workingDirectory.path(percentEncoded: false),
      localPath: localPath,
      hostLabel: worktree.host?.displayAuthority
    )
  }

  /// The task that lists a session, when it sits on the directory the session
  /// resumes in. A task elsewhere is not reused: its tabs start in its own
  /// directory, and the session has to resume in the one it ran in. Several
  /// tasks can list it: the one asked for wins while it still qualifies,
  /// else the lowest key.
  static func task(
    listing key: SessionKey, onDirectory directoryID: Worktree.ID, preferring preferred: LayoutID? = nil,
    state: State
  ) -> LayoutID? {
    var owners = state.terminals.members.filter { $0.value.contains(.session(key)) }.map(\.key)
    owners += storedTasks(state: state)
      .filter { $0.sessions.contains(key) && state.terminals.members[$0.id] == nil }.map(\.id)
    owners = owners.filter {
      (state.terminals.directories[$0] ?? storedTask($0, state: state)?.directory)?.worktreeID == directoryID
    }
    if let preferred, owners.contains(preferred) { return preferred }
    return owners.min { $0.persistenceKey < $1.persistenceKey }
  }

  /// Every reporting agent with the task that owns its surface.
  static func taskAgents(state: State, index: [UUID: SurfaceEntry]) -> [TaskAgent] {
    state.agentPresence.records.compactMap { key, record in
      guard let entry = index[key.surfaceID] else { return nil }
      return TaskAgent(
        layoutID: entry.layoutID, harness: key.agent, surfaceID: key.surfaceID, sessionRef: record.sessionRef)
    }
  }

  static func membershipEffect(
    state: State, index: [UUID: SurfaceEntry], members: [LayoutID: [TaskMember]]? = nil
  ) -> Effect<Action>? {
    let agents = taskAgents(state: state, index: index)
    let members = TaskMembership.reconciled(members ?? state.terminals.members, agents: agents)
    guard members != state.terminals.members else { return nil }
    return .send(.terminals(.membersChanged(members, agents: agents)))
  }

  /// The layout a tab-creating command on a directory goes to: its task, else
  /// one minted for it. The mint is remembered until its first tab exists, so
  /// a second command in that window joins it instead of minting again. The
  /// pending entry lists no member: nothing is stored until the tab exists.
  static func firstTabLayoutID(forDirectory directoryID: Worktree.ID, state: inout State) -> LayoutID {
    if let existing = state.firstTabLayoutIDIfAny(forDirectory: directoryID) { return existing }
    @Dependency(\.uuid) var uuid
    let layoutID = LayoutID(task: uuid())
    state.pendingTaskLaunches.append(
      PendingTaskLaunch(layoutID: layoutID, directoryID: directoryID, primary: nil, followsDirectory: true))
    return layoutID
  }

  /// Lists the session each launched task was minted for, ahead of whatever
  /// its agent reports, as soon as the task holds a tab, and shows the task
  /// when it is the latest launch. A first tab minted for a directory never
  /// selects: it only tells the terminal which layout the still-selected
  /// directory now shows, and nothing if the user has moved on or picked a
  /// task since.
  static func showLaunchedTaskIfReady(state: inout State, members: inout [LayoutID: [TaskMember]]) -> Effect<Action>? {
    let ready = state.pendingTaskLaunches.filter { pending in
      state.terminals.layouts[id: pending.layoutID]?.layout.panes.contains { !$0.tabs.isEmpty } == true
    }
    guard !ready.isEmpty else { return nil }
    state.pendingTaskLaunches.removeAll { ready.contains($0) }
    for pending in ready {
      guard let primary = pending.primary.map(TaskMember.session) else { continue }
      members[pending.layoutID] = [primary] + (members[pending.layoutID] ?? []).filter { $0 != primary }
    }
    if let shown = ready.last(where: { !$0.followsDirectory && $0.isShown }) {
      return .send(.repositories(.selectTask(shown.layoutID, directory: shown.directoryID)))
    }
    guard let first = ready.last(where: \.followsDirectory),
      state.repositories.selectedWorktreeID == first.directoryID, state.repositories.selectedTaskID == nil
    else { return nil }
    // Identity only: the manager asks again at delivery whether the directory
    // is still the bare selection.
    @Dependency(TerminalClient.self) var terminalClient
    return .run { _ in await terminalClient.send(.followFirstTab(first.layoutID, forDirectory: first.directoryID)) }
  }

  // MARK: - Branch capture (FIFO queue, one in-flight at a time)

  private static func enqueueBranchCapture(
    for event: AgentHookEvent, state: inout State
  ) -> Effect<Action> {
    guard event.eventName == .busy || event.eventName == .idle else { return .none }
    guard let agent = SkillAgent(rawValue: event.agent) else { return .none }
    let presenceKey = AgentPresenceFeature.PresenceKey(agent: agent, surfaceID: event.surfaceID)
    let ref: String? = event.sessionRef ?? state.agentPresence.records[presenceKey]?.sessionRef
    guard let ref, !ref.isEmpty else { return .none }
    let sessionKey = SessionKey(harness: agent, sessionID: ref)
    guard let entry = surfaceIndex(state: state)[event.surfaceID] else { return .none }
    // The branch is the one the surface runs on. The directory's cached branch
    // only speaks for a surface sitting in that directory; a tab elsewhere is probed.
    // The layout records a tab's cwd only at launch or restore (a new tab records
    // none and may inherit another's), so the running surface is asked first.
    @Dependency(TerminalClient.self) var terminalClient
    let liveCwd = terminalClient.surfaceWorkingDirectory(entry.layoutID, event.surfaceID)
      .flatMap { $0.isEmpty ? nil : $0 }
    let cwd = URL(fileURLWithPath: liveCwd ?? entry.cwd).standardizedFileURL
    // Paths, not URLs: a reported directory may carry a trailing slash.
    let runsInTaskDirectory = cwd.path == URL(fileURLWithPath: entry.directoryPath).standardizedFileURL.path
    if runsInTaskDirectory,
      let branch = state.repositories.sidebarItems[id: entry.directoryID]?.branchName, !branch.isEmpty
    {
      return .send(.repositories(.sessionBranchCaptured(key: sessionKey, branch: branch)))
    }
    // A remote task's paths name nothing on this machine: never probe them here.
    let context = directoryContext(forTask: entry.layoutID, directoryID: entry.directoryID, state: state)
    guard context.host == nil else { return .none }
    let request = BranchCaptureRequest(key: sessionKey, cwd: cwd)
    if state.branchCaptureInFlight {
      state.branchCaptureQueue.append(request)
      return .none
    }
    state.branchCaptureInFlight = true
    return runBranchProbe(key: request.key, cwd: request.cwd)
  }

  static func runBranchProbe(key: SessionKey, cwd: URL) -> Effect<Action> {
    @Dependency(GitClientDependency.self) var gitClient
    return .run { send in
      let branch = await gitClient.branchName(cwd)
      await send(.branchCaptureProbeCompleted(key: key, branch: branch))
    }
  }

  // MARK: - Surface index

  /// Where a surface lives: the task that owns it and the directory it runs in.
  struct SurfaceEntry: Equatable {
    var layoutID: LayoutID
    var tabID: TabID
    /// The owning task's directory, in the roster or not.
    var directoryID: Worktree.ID
    var directoryPath: String
    /// The tab's own working directory, or the task's when the tab recorded none.
    var cwd: String
  }

  /// Every surface of every task, live layout first, else the persisted record.
  /// Walks tasks, not the roster, so several tasks on one directory and tasks
  /// whose directory is no known worktree are all found.
  static func surfaceIndex(state: State) -> [UUID: SurfaceEntry] {
    surfaceIndex(tasks: taskEntries(state: state))
  }

  static func surfaceIndex(tasks: [TaskEntry]) -> [UUID: SurfaceEntry] {
    var index: [UUID: SurfaceEntry] = [:]
    for task in tasks {
      for pane in task.layout.panes {
        for tab in pane.tabs {
          let surfaceID = tab.content.id.rawValue
          guard index[surfaceID] == nil else { continue }
          var cwd = task.directoryPath
          if case .terminal(let terminal) = tab.content.state,
            let recorded = terminal.workingDirectory, !recorded.isEmpty
          {
            cwd = recorded
          }
          index[surfaceID] = SurfaceEntry(
            layoutID: task.layoutID, tabID: tab.id, directoryID: task.directoryID,
            directoryPath: task.directoryPath, cwd: cwd)
        }
      }
    }
    return index
  }

  struct TaskEntry {
    var layoutID: LayoutID
    var layout: PaneLayout
    var directoryID: Worktree.ID
    var directoryPath: String
    var createdAt: Date?
  }

  /// Every task: live layouts first, then persisted records with no live layout, in key order.
  static func taskEntries(state: State) -> [TaskEntry] {
    func path(_ directoryID: Worktree.ID) -> String {
      state.repositories.worktree(for: directoryID)?.workingDirectory.path(percentEncoded: false)
        ?? RepositoryLocation.parse(persistedID: directoryID.rawValue)?.path
        ?? directoryID.rawValue
    }
    let persisted = state.repositories.persistedLayouts.tasks
    var entries: [TaskEntry] = []
    for live in state.terminals.layouts {
      // A layout attached without a directory (none yet names one) is found through the seam.
      guard
        let directoryID = state.terminals.directories[live.id]?.worktreeID
          ?? state.worktree(forLayout: live.id)?.id
      else { continue }
      entries.append(
        TaskEntry(
          layoutID: live.id, layout: live.layout, directoryID: directoryID, directoryPath: path(directoryID),
          createdAt: persisted[live.id.persistenceKey]?.createdAt))
    }
    let dormant = storedTasks(state: state)
      .filter { state.terminals.layouts[id: $0.id] == nil }
      .sorted { $0.id.persistenceKey < $1.id.persistenceKey }
    for record in dormant {
      let directoryID = record.directory.worktreeID
      entries.append(
        TaskEntry(
          layoutID: record.id, layout: record.layout, directoryID: directoryID, directoryPath: path(directoryID),
          createdAt: record.createdAt))
    }
    return entries
  }

  /// Every task that holds tabs: the reconcile pass gives each a row, and
  /// groups the agents on its surfaces under it.
  static func taskSnapshots(tasks: [TaskEntry]) -> [TaskLiveSnapshot] {
    return tasks.compactMap { task in
      guard let tab = task.layout.panes.lazy.compactMap(\.tabs.first).first else { return nil }
      let name = URL(fileURLWithPath: task.directoryPath).lastPathComponent
      return TaskLiveSnapshot(
        title: name.isEmpty ? task.directoryPath : name, cwd: task.directoryPath, createdAt: task.createdAt,
        location: SessionLocation(
          layoutID: task.layoutID, directoryID: task.directoryID, tabID: tab.id,
          surfaceID: tab.content.id.rawValue))
    }
  }

  // MARK: - Snapshot helper

  static func hasUnresolvedLivePresence(state: State, index: [UUID: SurfaceEntry]) -> Bool {
    state.agentPresence.records.contains { key, record in
      record.sessionRef == nil && index[key.surfaceID] == nil
    }
  }

  static func liveSessionKeys(state: State) -> Set<SessionKey> {
    Set(
      state.agentPresence.records.compactMap { key, record in
        record.sessionRef.map { SessionKey(harness: key.agent, sessionID: $0) }
      })
  }

  static func sessionSnapshots(state: State) -> [SessionLiveSnapshot] {
    sessionSnapshots(state: state, index: surfaceIndex(state: state))
  }

  static func sessionSnapshots(state: State, index: [UUID: SurfaceEntry]) -> [SessionLiveSnapshot] {
    return state.agentPresence.records.compactMap { key, record in
      guard let entry = index[key.surfaceID] else { return nil }
      return SessionLiveSnapshot(
        harness: key.agent, sessionRef: record.sessionRef, cwd: entry.directoryPath,
        surfaceCwd: entry.cwd == entry.directoryPath ? nil : entry.cwd,
        location: SessionLocation(
          layoutID: entry.layoutID, directoryID: entry.directoryID, tabID: entry.tabID, surfaceID: key.surfaceID),
        status: sessionStatus(for: record), childCount: record.childCount,
        allowsAttentionNavigation: record.activity == .awaitingInput || record.isDoneUnseen)
    }.sorted {
      if $0.location.surfaceID != $1.location.surfaceID {
        return $0.location.surfaceID.uuidString < $1.location.surfaceID.uuidString
      }
      return $0.harness.rawValue < $1.harness.rawValue
    }
  }

  private static func sessionStatus(
    for record: AgentPresenceFeature.PresenceRecord
  ) -> SessionClassification.Status {
    switch record.activity {
    case .awaitingInput:
      return record.isQuestion ? .question : .needsYou
    case .error:
      return .needsYou
    case .busy, .compacting:
      return .working
    case .idle:
      return record.isDoneUnseen ? .doneUnseen : .idle
    }
  }
}
