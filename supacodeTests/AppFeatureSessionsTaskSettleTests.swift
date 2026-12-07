import ComposableArchitecture
import DependenciesTestSupport
import Foundation
import Sharing
import Testing

@testable import SupacodeSettingsFeature
@testable import SupacodeSettingsShared
@testable import supacode

/// Replacement, quit and settle at the level of a task.
@Suite(.serialized)
@MainActor
struct AppFeatureSessionsTaskSettleTests {
  private let task = LayoutID(task: UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!)
  private let otherTask = LayoutID(task: UUID(uuidString: "00000000-0000-0000-0000-0000000000A2")!)
  private let primarySurface = UUID(uuidString: "00000000-0000-0000-0000-0000000000B1")!
  private let secondSurface = UUID(uuidString: "00000000-0000-0000-0000-0000000000B2")!
  private let otherSurface = UUID(uuidString: "00000000-0000-0000-0000-0000000000B3")!
  private let now = Date(timeIntervalSince1970: 100)

  private var worktree: Worktree {
    Worktree(
      id: "/workspace", name: "workspace", detail: "",
      workingDirectory: URL(fileURLWithPath: "/workspace"),
      repositoryRootURL: URL(fileURLWithPath: "/workspace"))
  }

  private func key(_ ref: String, _ harness: SkillAgent = .pi) -> SessionKey {
    SessionKey(harness: harness, sessionID: ref)
  }

  private func layout(_ id: LayoutID, surfaces: [UUID]) -> LayoutFeature.State {
    let paneID = PaneID()
    let tabs = surfaces.map {
      TabItem(
        id: TabID(rawValue: $0), title: "Tab",
        content: ContentSnapshot(
          id: ContentID(rawValue: $0), state: .terminal(TerminalContentState(workingDirectory: nil))))
    }
    return LayoutFeature.State(
      id: id,
      layout: PaneLayout(
        tree: SplitTree(view: paneID),
        panes: [Pane(id: paneID, tabs: IdentifiedArray(uniqueElements: tabs), selectedTabID: tabs[0].id)]))
  }

  /// The task's two tabs, one per pane.
  private func splitIntoTwoPanes(_ state: AppFeature.State) throws -> AppFeature.State {
    var state = state
    let first = try #require(state.terminals.layouts[id: task]?.layout.panes.first)
    let moved = try #require(first.tabs[id: TabID(rawValue: secondSurface)])
    let paneID = PaneID()
    var kept = first
    kept.tabs.remove(id: moved.id)
    state.terminals.layouts[id: task]?.layout = PaneLayout(
      tree: try SplitTree(view: first.id).inserting(view: paneID, at: first.id, direction: .right),
      panes: [kept, Pane(id: paneID, tabs: [moved], selectedTabID: moved.id)],
      focusedPaneID: first.id)
    return state
  }

  private func confirmClose(_ mode: ConfirmCloseTabMode) {
    @Shared(.settingsFile) var settingsFile
    $settingsFile.withLock { $0.global.confirmCloseTab = mode }
  }

  private func live(_ ref: String?, pid: pid_t? = 11) -> AgentPresenceFeature.PresenceRecord {
    var record = AgentPresenceFeature.PresenceRecord(pids: pid.map { [$0] } ?? [], sessionRef: ref)
    record.currentSessionPID = pid
    return record
  }

  /// A task with two tabs beside another task with one, all on the fixture
  /// directory. The primary runs on the first tab; `second` is the agent on
  /// the second tab, if any; the other task always runs "other".
  private func state(
    primary: SkillAgent = .pi, primaryPID: pid_t? = 11, second: AgentPresenceFeature.PresenceRecord? = nil
  ) -> AppFeature.State {
    var repositories = RepositoriesFeature.State()
    repositories.$sessions = Shared(value: [:])
    repositories.$sidebar = Shared(value: SidebarState())
    repositories.repositories = [
      Repository(id: "/workspace", rootURL: worktree.workingDirectory, name: "workspace", worktrees: [worktree])
    ]
    repositories.selection = .worktree(worktree.id)
    repositories.isInitialLoadComplete = true
    repositories.sessionsStarted = true
    var state = AppFeature.State(repositories: repositories, settings: SettingsFeature.State())
    state.terminals.layouts = [
      layout(task, surfaces: [primarySurface, secondSurface]), layout(otherTask, surfaces: [otherSurface]),
    ]
    let directory = TaskRecord.Directory(worktreeID: worktree.id)
    state.terminals.directories = [task: directory, otherTask: directory]
    state.agentPresence.records[.init(agent: primary, surfaceID: primarySurface)] = live("a", pid: primaryPID)
    state.agentPresence.records[.init(agent: .pi, surfaceID: otherSurface)] = live("other", pid: 31)
    var members: [TaskMember] = [.session(key("a", primary))]
    if let second {
      state.agentPresence.records[.init(agent: .pi, surfaceID: secondSurface)] = second
      members.append(
        second.sessionRef.map { .session(key($0)) } ?? .provisional(harness: .pi, surfaceID: secondSurface))
    }
    state.terminals.members = [task: members, otherTask: [.session(key("other"))]]
    state.terminals.storedSessions = .loaded
    return withRows(state)
  }

  private func withRows(_ state: AppFeature.State) -> AppFeature.State {
    var state = state
    state.repositories.sessionSnapshots = AppFeature.sessionSnapshots(state: state)
    state.repositories.taskSnapshots = AppFeature.taskSnapshots(tasks: AppFeature.taskEntries(state: state))
    state.repositories.reconcileSessionItems(now: .distantPast)
    state.repositories.recomputeSessionsSidebarStructureIfChanged()
    return state
  }

  private struct Recorded {
    /// Every surface a close was requested for, the way Cmd-W would.
    let closed = LockIsolated<Set<UUID>>([])
    let written = LockIsolated<[LayoutID]>([])
    let focused = LockIsolated<[LayoutID]>([])
    let focusedSurfaces = LockIsolated<[UUID]>([])
    let commands = LockIsolated<[TerminalClient.Command]>([])

    /// Every task shown through its row, with whatever it had focused.
    var shown: [LayoutID] {
      commands.value.compactMap {
        guard case .showTask(let layoutID, _, _) = $0 else { return nil }
        return layoutID
      }
    }
  }

  private func store(
    _ initial: AppFeature.State, recorded: Recorded,
    isDescendant: @escaping @Sendable (pid_t, pid_t) -> Bool = { _, _ in false },
    isRunning: @escaping @Sendable (pid_t) -> Bool = { _ in true },
    clock: any Clock<Duration> = ImmediateClock(),
    settleGrace: Int = 0
  ) -> TestStoreOf<AppFeature> {
    @Shared(.settingsFile) var settingsFile
    $settingsFile.withLock { $0.global.settleGraceSeconds = settleGrace }
    let store = TestStore(initialState: initial) {
      AppFeature()
    } withDependencies: {
      $0.date.now = now
      $0.uuid = .incrementing
      $0.continuousClock = clock
      $0.terminalClient.send = { command in recorded.commands.withValue { $0.append(command) } }
      $0.terminalClient.focusSurface = { layoutID, _, _, surfaceID in
        recorded.focused.withValue { $0.append(layoutID) }
        recorded.focusedSurfaces.withValue { $0.append(surfaceID) }
      }
      $0.terminalClient.markUserCloseIntent = { _, ids in recorded.closed.withValue { $0.formUnion(ids) } }
      $0.terminalClient.saveLayoutsWithAgents = { _ in }
      $0.worktreeInfoWatcher.send = { _ in }
      $0[LayoutChangeObserver.self].sessionsChanged = { id in recorded.written.withValue { $0.append(id) } }
      $0.processAncestry.isDescendant = isDescendant
      $0.processAncestry.isRunning = isRunning
      $0[ContentSessionKiller.self] = ContentSessionKiller(kill: { _, _ in })
      $0[LayoutContentFactory.self] = LayoutContentFactory { request in
        InertTabContent(id: request.contentID, state: request.content)
      }
    }
    store.exhaustivity = .off
    return store
  }

  private func send(
    _ event: String, on surface: UUID, ref: String?, pid: pid_t? = 11, reason: String? = nil, agent: String = "pi",
    to store: TestStoreOf<AppFeature>
  ) async {
    await store.send(
      .terminalEvent(
        .agentHookEventReceived(
          AgentHookEvent(
            agent: agent, event: event, surfaceID: surface, pid: pid, sessionRef: ref, shutdownReason: reason))))
    await store.finish()
    await store.skipReceivedActions(strict: false)
  }

  private func settledAt(_ ref: String, _ harness: SkillAgent = .pi, in store: TestStoreOf<AppFeature>) -> Date? {
    store.state.repositories.sessions[key(ref, harness)]?.settledAt
  }

  private func surfaces(of layoutID: LayoutID, in store: TestStoreOf<AppFeature>) -> [UUID] {
    store.state.terminals.layouts[id: layoutID]?.layout.allContentIDs.map(\.rawValue) ?? []
  }

  // MARK: - Replacement is not quit (A37)

  @Test(.dependencies, arguments: ["new", "fork", "resume", "swap"])
  func replacingThePrimaryKeepsTheTaskOpenAndPromotesTheNewSession(how: String) async {
    let recorded = Recorded()
    // Pi ends a session before it starts the next; a harness that reports
    // the next session without ending the last (swap) is another one.
    let harness: SkillAgent = how == "swap" ? .claude : .pi
    let store = store(state(primary: harness, second: live("b", pid: 12)), recorded: recorded)

    if how == "swap" {
      await send("busy", on: primarySurface, ref: "n", agent: harness.rawValue, to: store)
    } else {
      await send("session_end", on: primarySurface, ref: "a", reason: how, to: store)
      #expect(store.state.terminals.members[task] == [.session(key("a")), .session(key("b"))])
      await send("session_start", on: primarySurface, ref: "n", to: store)
    }

    let replaced = key("a", harness)
    let next = key("n", harness)
    #expect(store.state.terminals.members[task] == [.session(next), .session(replaced), .session(key("b"))])
    #expect(AppFeature.primarySession(of: task, state: store.state) == next)
    #expect(settledAt("a", harness, in: store) == now, "the replaced session is marked")
    #expect(settledAt("n", harness, in: store) == nil)
    #expect(settledAt("b", in: store) == nil)
    #expect(!AppFeature.isTaskSettled(task, state: store.state), "the task follows its current primary")
    #expect(recorded.closed.value.isEmpty, "no surface closes")
    #expect(surfaces(of: task, in: store) == [primarySurface, secondSurface])
    #expect(recorded.written.value.contains(task), "the new order is stored")
    #expect(store.state.terminals.members[otherTask] == [.session(key("other"))], "no other task changes")
    #expect(store.state.terminals.layouts.count == 2, "and none is minted")
    let row = store.state.repositories.sessionItems[id: .task(task)]
    #expect(row?.primary == next, "the task's row follows its new primary")
    #expect(row?.lifecycle == .active)
    #expect(store.state.repositories.sessionItems[id: .implicit(replaced)] == nil, "the replaced one has no row")
  }

  /// Presence takes a changed ref from any event, so the first event of the
  /// new session need not be a start or a busy. Not for Pi, whose process
  /// only changes session through a start (see the nested-session tests).
  @Test(.dependencies, arguments: ["idle", "awaiting_input", "error", "notification"])
  func aReplacementFirstSeenOnAnotherEventStillTakesTheSlot(first: String) async {
    let recorded = Recorded()
    let store = store(state(primary: .claude, second: live("b", pid: 12)), recorded: recorded)

    await send(first, on: primarySurface, ref: "n", agent: "claude", to: store)
    await send("busy", on: primarySurface, ref: "n", agent: "claude", to: store)

    let members = store.state.terminals.members[task]
    #expect(members == [.session(key("n", .claude)), .session(key("a", .claude)), .session(key("b"))])
    #expect(settledAt("a", .claude, in: store) == now, "the replaced session is marked")
    #expect(settledAt("n", .claude, in: store) == nil)
    #expect(!AppFeature.isTaskSettled(task, state: store.state))
    #expect(recorded.closed.value.isEmpty, "no surface closes")
    #expect(surfaces(of: task, in: store) == [primarySurface, secondSurface])
  }

  /// A remote agent's record can be seeded by an activity event alone.
  @Test(.dependencies) func aRemoteReplacementSeededByAnActivityEventTakesTheSlot() async {
    let recorded = Recorded()
    let store = store(state(primaryPID: nil, second: live("b", pid: 12)), recorded: recorded)

    await send("session_end", on: primarySurface, ref: "a", pid: nil, reason: "new", to: store)
    await send("awaiting_input", on: primarySurface, ref: "n", pid: nil, to: store)
    await send("busy", on: primarySurface, ref: "n", pid: nil, to: store)

    #expect(store.state.terminals.members[task] == [.session(key("n")), .session(key("a")), .session(key("b"))])
    #expect(settledAt("a", in: store) == now)
    #expect(recorded.closed.value.isEmpty)
    #expect(store.state.endedSessions.isEmpty)
  }

  @Test(.dependencies) func resumingThePreviousPrimaryAfterANewMakesItThePrimaryAgain() async {
    let recorded = Recorded()
    let store = store(state(second: live("b", pid: 12)), recorded: recorded)
    await send("session_end", on: primarySurface, ref: "a", reason: "new", to: store)
    await send("session_start", on: primarySurface, ref: "n", to: store)
    #expect(store.state.terminals.members[task] == [.session(key("n")), .session(key("a")), .session(key("b"))])

    await send("session_end", on: primarySurface, ref: "n", reason: "resume", to: store)
    await send("session_start", on: primarySurface, ref: "a", to: store)

    #expect(store.state.terminals.members[task] == [.session(key("a")), .session(key("n")), .session(key("b"))])
    #expect(AppFeature.primarySession(of: task, state: store.state) == key("a"))
    #expect(settledAt("a", in: store) == nil, "it is running again")
    #expect(settledAt("n", in: store) == now)
    #expect(!AppFeature.isTaskSettled(task, state: store.state), "the task follows the running primary")
    #expect(recorded.closed.value.isEmpty)
    #expect(surfaces(of: task, in: store) == [primarySurface, secondSurface])
  }

  @Test(.dependencies) func resumingADormantTangentOverThePrimaryPromotesIt() async {
    let recorded = Recorded()
    // "b" is a member with no agent running: the second tab is a shell.
    var initial = state()
    initial.terminals.members[task] = [.session(key("a")), .session(key("b")), .session(key("c"))]
    let store = store(withRows(initial), recorded: recorded)

    await send("session_end", on: primarySurface, ref: "a", reason: "resume", to: store)
    await send("session_start", on: primarySurface, ref: "c", to: store)

    #expect(store.state.terminals.members[task] == [.session(key("c")), .session(key("a")), .session(key("b"))])
    #expect(settledAt("a", in: store) == now)
    #expect(!AppFeature.isTaskSettled(task, state: store.state))
    #expect(recorded.closed.value.isEmpty)
  }

  @Test(.dependencies) func replacingATangentTakesItsSlotAndLeavesThePrimary() async {
    let recorded = Recorded()
    let store = store(state(second: live("b", pid: 12)), recorded: recorded)

    await send("session_end", on: secondSurface, ref: "b", pid: 12, reason: "new", to: store)
    await send("session_start", on: secondSurface, ref: "n", pid: 12, to: store)

    #expect(store.state.terminals.members[task] == [.session(key("a")), .session(key("n")), .session(key("b"))])
    #expect(AppFeature.primarySession(of: task, state: store.state) == key("a"))
    #expect(settledAt("b", in: store) == now)
    #expect(settledAt("a", in: store) == nil)
    #expect(settledAt("n", in: store) == nil)
    #expect(!AppFeature.isTaskSettled(task, state: store.state))
    #expect(recorded.closed.value.isEmpty)
  }

  @Test(.dependencies) func aSessionResumedInPlaceOfAnotherIsNoLongerMarkedSettled() async {
    let recorded = Recorded()
    var initial = state()
    initial.repositories.$sessions.withLock { $0[key("old")] = SessionSidecarEntry(settledAt: .distantPast) }
    let store = store(initial, recorded: recorded)

    await send("session_end", on: primarySurface, ref: "a", reason: "resume", to: store)
    await send("session_start", on: primarySurface, ref: "old", to: store)

    #expect(store.state.terminals.members[task] == [.session(key("old")), .session(key("a"))])
    #expect(settledAt("old", in: store) == nil, "it is the running primary now")
    #expect(!AppFeature.isTaskSettled(task, state: store.state))
  }

  // MARK: - Quit (A37)

  @Test(.dependencies) func thePrimaryQuittingAloneSettlesTheTask() async {
    confirmClose(.never)
    let recorded = Recorded()
    // The second tab is a plain shell.
    let store = store(state(), recorded: recorded)

    await send("session_end", on: primarySurface, ref: "a", reason: "quit", to: store)

    #expect(settledAt("a", in: store) == now)
    #expect(AppFeature.isTaskSettled(task, state: store.state))
    #expect(recorded.closed.value == [primarySurface, secondSurface], "every tab of the task, and no other")
    #expect(surfaces(of: task, in: store).isEmpty, "the tabs are gone, not only marked for closing")
    #expect(store.state.terminals.members[task] == [.session(key("a"))], "still there to reopen")
  }

  /// Until the stored sessions load, whichever agent reported first leads
  /// the run's list, and it may be a tangent of a stored primary.
  @Test(.dependencies) func aQuitBeforeTheStoredSessionsLoadClosesNothing() async {
    confirmClose(.never)
    let recorded = Recorded()
    var initial = state()
    initial.terminals.storedSessions = .pending
    let store = store(initial, recorded: recorded)

    await send("session_end", on: primarySurface, ref: "a", reason: "quit", to: store)

    #expect(settledAt("a", in: store) == now, "the ended session is still marked")
    #expect(recorded.closed.value.isEmpty)
    #expect(surfaces(of: task, in: store) == [primarySurface, secondSurface])
  }

  @Test(.dependencies, arguments: [true, false])
  func thePrimaryQuittingBesideARunningTangentSettlesNothing(tangentHasReported: Bool) async {
    let recorded = Recorded()
    let store = store(state(second: live(tangentHasReported ? "b" : nil, pid: 12)), recorded: recorded)

    await send("session_end", on: primarySurface, ref: "a", reason: "quit", to: store)

    #expect(store.state.repositories.sessions.isEmpty, "nothing settles")
    #expect(!AppFeature.isTaskSettled(task, state: store.state))
    #expect(recorded.closed.value.isEmpty)
    #expect(AppFeature.primarySession(of: task, state: store.state) == key("a"), "a dormant primary stays primary")
    #expect(store.state.agentPresence.records[.init(agent: .pi, surfaceID: primarySurface)] == nil)
  }

  /// A surface's record can track several processes of one harness. The one
  /// that quits must not take the others' tab with it.
  @Test(.dependencies) func thePrimaryQuittingBesideAnotherProcessOnItsOwnSurfaceClosesNothing() async {
    confirmClose(.never)
    let recorded = Recorded()
    var initial = state()
    let presenceKey = AgentPresenceFeature.PresenceKey(agent: .pi, surfaceID: primarySurface)
    initial.agentPresence.records[presenceKey]?.pids = [11, 12]
    initial.agentPresence.records[presenceKey]?.currentSessionPID = 12
    let store = store(initial, recorded: recorded)

    await send("session_end", on: primarySurface, ref: "a", pid: 12, reason: "quit", to: store)

    #expect(recorded.closed.value.isEmpty, "pid 11 still runs on the tab")
    #expect(surfaces(of: task, in: store) == [primarySurface, secondSurface])
    #expect(store.state.agentPresence.records[presenceKey]?.pids == [11])
    #expect(settledAt("a", in: store) == now, "the session that quit is over; only the mark says so")
    #expect(store.state.repositories.sessions.count == 1)
  }

  @Test(.dependencies) func aTangentQuittingSettlesNothing() async {
    let recorded = Recorded()
    let store = store(state(second: live("b", pid: 12)), recorded: recorded)

    await send("session_end", on: secondSurface, ref: "b", pid: 12, reason: "quit", to: store)

    #expect(store.state.repositories.sessions.isEmpty)
    #expect(recorded.closed.value.isEmpty)
    #expect(store.state.terminals.members[task] == [.session(key("a")), .session(key("b"))])
    #expect(AppFeature.primarySession(of: task, state: store.state) == key("a"))
  }

  /// Only a quit the harness names, from a process on this machine, closes
  /// tabs: Claude ends its session on `/clear` as well, and a remote end
  /// carries no process to tell a sub-agent from the surface's own agent.
  @Test(.dependencies, arguments: ["bare", "remote"])
  func anEndThatIsNotAPositivelyIdentifiedQuitClosesNothing(how: String) async {
    let recorded = Recorded()
    let harness: SkillAgent = how == "bare" ? .claude : .pi
    let pid: pid_t? = how == "bare" ? 11 : nil
    let store = store(state(primary: harness, primaryPID: pid), recorded: recorded)

    await send(
      "session_end", on: primarySurface, ref: "a", pid: pid, reason: how == "bare" ? nil : "quit",
      agent: harness.rawValue, to: store)

    #expect(settledAt("a", harness, in: store) == now, "the primary is marked, as before")
    #expect(recorded.closed.value.isEmpty)
    #expect(surfaces(of: task, in: store) == [primarySurface, secondSurface])
  }

  @Test(.dependencies) func aBareEndFollowedByANewSessionIsAReplacement() async {
    let recorded = Recorded()
    let store = store(state(primary: .claude), recorded: recorded)

    await send("session_end", on: primarySurface, ref: "a", agent: "claude", to: store)
    await send("session_start", on: primarySurface, ref: "n", agent: "claude", to: store)

    #expect(
      store.state.terminals.members[task] == [.session(key("n", .claude)), .session(key("a", .claude))])
    #expect(settledAt("a", .claude, in: store) == now)
    #expect(!AppFeature.isTaskSettled(task, state: store.state))
    #expect(recorded.closed.value.isEmpty)
  }

  @Test(.dependencies) func aNewAgentAfterANamedQuitIsNotAReplacement() async {
    let recorded = Recorded()
    let store = store(state(second: live("b", pid: 12)), recorded: recorded)

    await send("session_end", on: primarySurface, ref: "a", reason: "quit", to: store)
    await send("session_start", on: primarySurface, ref: "n", pid: 13, to: store)

    #expect(
      store.state.terminals.members[task] == [.session(key("a")), .session(key("b")), .session(key("n"))],
      "it joins as a tangent")
    #expect(store.state.repositories.sessions.isEmpty)
  }

  // MARK: - Quit in a task that began as shells (A27)

  /// The task's two tabs are plain shells: no agent, no session listed.
  private func shellBornState(primary: SkillAgent = .pi) -> AppFeature.State {
    var initial = state(primary: primary)
    initial.agentPresence.records[.init(agent: primary, surfaceID: primarySurface)] = nil
    initial.terminals.members[task] = nil
    return withRows(initial)
  }

  @Test(.dependencies) func theFirstAgentOfAShellBornTaskQuittingClosesItsTabsLikeAnyPrimary() async {
    confirmClose(.never)
    let recorded = Recorded()
    let store = store(shellBornState(), recorded: recorded)
    #expect(AppFeature.primarySession(of: task, state: store.state) == nil)

    await send("session_start", on: primarySurface, ref: "a", to: store)
    #expect(store.state.terminals.members[task] == [.session(key("a"))])
    #expect(recorded.closed.value.isEmpty)
    #expect(store.state.repositories.sessions.isEmpty)

    await send("session_end", on: primarySurface, ref: "a", reason: "quit", to: store)

    #expect(settledAt("a", in: store) == now)
    #expect(recorded.closed.value == [primarySurface, secondSurface], "the shell beside it closes with the task")
    #expect(surfaces(of: task, in: store).isEmpty, "the tabs are gone, not only marked for closing")
    #expect(store.state.terminals.members[task] == [.session(key("a"))], "still there to reopen")
    #expect(surfaces(of: otherTask, in: store) == [otherSurface])
    #expect(settledAt("other", in: store) == nil)
  }

  @Test(.dependencies) func aShellBornTasksCloseOnQuitStillAsksWhenConfirmationIsOn() async {
    confirmClose(.always)
    let recorded = Recorded()
    let store = store(shellBornState(), recorded: recorded)

    await send("session_start", on: primarySurface, ref: "a", to: store)
    await send("session_end", on: primarySurface, ref: "a", reason: "quit", to: store)

    #expect(store.state.terminals.layouts[id: task]?.alert != nil)
    #expect(surfaces(of: task, in: store) == [primarySurface, secondSurface], "nothing closes until the user answers")
    #expect(settledAt("a", in: store) == now, "the session is over whatever the answer")
  }

  @Test(.dependencies) func anUnreportedAgentEndingInAShellOnlyTaskClosesAndMarksNothing() async {
    confirmClose(.never)
    let recorded = Recorded()
    var initial = shellBornState()
    initial.agentPresence.records[.init(agent: .pi, surfaceID: primarySurface)] = live(nil)
    initial.terminals.members[task] = [.provisional(harness: .pi, surfaceID: primarySurface)]
    let store = store(withRows(initial), recorded: recorded)

    await send("session_end", on: primarySurface, ref: nil, reason: "quit", to: store)

    #expect(recorded.closed.value.isEmpty)
    #expect(store.state.repositories.sessions.isEmpty)
    #expect(surfaces(of: task, in: store) == [primarySurface, secondSurface])
    #expect(AppFeature.primarySession(of: task, state: store.state) == nil, "the task is shell-only again")
  }

  @Test(.dependencies) func aBareEndOfAShellBornTasksFirstAgentClosesNothing() async {
    confirmClose(.never)
    let recorded = Recorded()
    let store = store(shellBornState(primary: .claude), recorded: recorded)

    await send("session_start", on: primarySurface, ref: "a", agent: "claude", to: store)
    #expect(store.state.terminals.members[task] == [.session(key("a", .claude))])
    await send("session_end", on: primarySurface, ref: "a", agent: "claude", to: store)

    #expect(settledAt("a", .claude, in: store) == now, "the session is marked")
    #expect(recorded.closed.value.isEmpty, "a bare end may be a `/clear`")
    #expect(surfaces(of: task, in: store) == [primarySurface, secondSurface])
  }

  // MARK: - An agent inside the agent (workflow sub-agents)

  @Test(.dependencies) func aSubAgentStartingAndEndingLeavesTheSurfacesSessionAlone() async {
    let recorded = Recorded()
    var initial = state()
    initial.repositories.sessionSummaries = [
      SessionSummary(
        harness: .pi, sessionID: "a", createdAt: .distantPast, cwd: "/workspace", title: "Parent",
        messageCount: 9, lastActivity: now)
    ]
    initial = withRows(initial)
    // The child was started by the parent's process and inherits its surface.
    let store = store(initial, recorded: recorded) { pid, ancestor in pid == 22 && ancestor == 11 }
    let presenceKey = AgentPresenceFeature.PresenceKey(agent: .pi, surfaceID: primarySurface)
    let before = store.state.agentPresence.records[presenceKey]

    await send("session_start", on: primarySurface, ref: "child", pid: 22, to: store)
    await send("busy", on: primarySurface, ref: "child", pid: 22, to: store)
    await send("idle", on: primarySurface, ref: "child", pid: 22, to: store)
    await send("session_end", on: primarySurface, ref: "child", pid: 22, reason: "quit", to: store)

    #expect(store.state.agentPresence.records[presenceKey] == before, "the parent is still what runs there")
    #expect(store.state.terminals.members[task] == [.session(key("a"))], "still the primary, and the only member")
    #expect(store.state.repositories.sessions.isEmpty, "nothing settles")
    #expect(recorded.closed.value.isEmpty)
    let row = store.state.repositories.sessionItems[id: .task(task)]
    #expect(row?.title == "Parent")
    #expect(row?.primary == key("a"))
    #expect(row?.lifecycle == .active)
    #expect(row?.location?.surfaceID == primarySurface)
    #expect(store.state.repositories.sessionItems[id: .implicit(key("child"))] == nil)
    #expect(store.state.endedSessions.isEmpty)
  }

  /// The `workflow` tool runs its sub-agents inside the Pi process, so they
  /// report with the parent's pid and no session_start: only their turns,
  /// under their own session ids. Those must not replace or join anything.
  @Test(.dependencies) func aSessionNestedInTheParentsProcessLeavesTheSurfacesSessionAlone() async {
    let recorded = Recorded()
    var initial = state()
    initial.repositories.sessionSummaries = [
      SessionSummary(
        harness: .pi, sessionID: "a", createdAt: .distantPast, cwd: "/workspace", title: "Parent",
        messageCount: 9, lastActivity: now)
    ]
    initial = withRows(initial)
    let store = store(initial, recorded: recorded)
    let presenceKey = AgentPresenceFeature.PresenceKey(agent: .pi, surfaceID: primarySurface)
    let before = store.state.agentPresence.records[presenceKey]

    await send("busy", on: primarySurface, ref: "a", to: store)
    await send("busy", on: primarySurface, ref: "child-1", to: store)
    await send("busy", on: primarySurface, ref: "child-2", to: store)
    await send("idle", on: primarySurface, ref: "child-1", to: store)
    await send("session_end", on: primarySurface, ref: "child-1", reason: "quit", to: store)
    await send("idle", on: primarySurface, ref: "child-2", to: store)

    #expect(store.state.agentPresence.records[presenceKey]?.sessionRef == before?.sessionRef)
    #expect(store.state.agentPresence.records[presenceKey]?.pids == before?.pids)
    #expect(store.state.terminals.members[task] == [.session(key("a"))], "still the primary, and the only member")
    #expect(store.state.repositories.sessions.isEmpty, "nothing settles")
    #expect(recorded.closed.value.isEmpty)
    let row = store.state.repositories.sessionItems[id: .task(task)]
    #expect(row?.title == "Parent")
    #expect(row?.primary == key("a"))
    #expect(row?.lifecycle == .active)
    #expect(store.state.repositories.sessionItems[id: .implicit(key("child-1"))] == nil)
    #expect(store.state.repositories.sessionItems[id: .implicit(key("child-2"))] == nil)
    #expect(store.state.endedSessions.isEmpty)
  }

  /// A start from the same process under a new ref is still Pi moving on.
  @Test(.dependencies) func aStartFromTheSameProcessUnderANewRefIsAReplacement() async {
    let recorded = Recorded()
    let store = store(state(), recorded: recorded)

    await send("session_start", on: primarySurface, ref: "n", to: store)

    #expect(store.state.terminals.members[task] == [.session(key("n")), .session(key("a"))])
    #expect(settledAt("a", in: store) == now)
  }

  /// The child need not be the parent's harness: Pi can start Claude.
  @Test(.dependencies) func aSubAgentOfAnotherHarnessLeavesTheSurfacesSessionAlone() async {
    let recorded = Recorded()
    let store = store(state(), recorded: recorded) { pid, ancestor in pid == 22 && ancestor == 11 }
    let presence = store.state.agentPresence

    await send("session_start", on: primarySurface, ref: "child", pid: 22, agent: "claude", to: store)
    await send("busy", on: primarySurface, ref: "child", pid: 22, agent: "claude", to: store)
    await send("idle", on: primarySurface, ref: "child", pid: 22, agent: "claude", to: store)
    await send("session_end", on: primarySurface, ref: "child", pid: 22, agent: "claude", to: store)

    #expect(store.state.agentPresence.records == presence.records, "no record for the child, the parent's untouched")
    #expect(store.state.terminals.members[task] == [.session(key("a"))], "the child is no member")
    #expect(store.state.repositories.sessions.isEmpty, "nothing settles")
    #expect(recorded.closed.value.isEmpty)
    #expect(store.state.branchCaptureQueue.isEmpty)
    #expect(!store.state.branchCaptureInFlight, "no branch is captured for it")
    #expect(store.state.repositories.sessionItems[id: .implicit(key("child", .claude))] == nil)
    #expect(store.state.endedSessions.isEmpty)
  }

  /// A sub-agent that failed fast is gone by the time its last reports are
  /// read, so nothing can say whose child it was. A process that no longer
  /// runs is not the session on a surface whose own agent still does.
  @Test(.dependencies) func aReportFromAProcessThatAlreadyExitedLeavesTheSurfacesSessionAlone() async {
    let recorded = Recorded()
    let store = store(state(), recorded: recorded, isRunning: { $0 != 22 })
    let presence = store.state.agentPresence

    await send("session_start", on: primarySurface, ref: "child", pid: 22, to: store)
    await send("busy", on: primarySurface, ref: "child", pid: 22, to: store)
    await send("idle", on: primarySurface, ref: "child", pid: 22, to: store)
    await send("session_end", on: primarySurface, ref: "child", pid: 22, reason: "quit", to: store)

    #expect(store.state.agentPresence.records == presence.records, "the parent's record keeps its ref and pids")
    #expect(store.state.terminals.members[task] == [.session(key("a"))], "the child is no member")
    #expect(store.state.repositories.sessions.isEmpty, "nothing settles")
    #expect(store.state.repositories.sessionItems[id: .implicit(key("child"))] == nil)
    #expect(store.state.endedSessions.isEmpty)
  }

  @Test(.dependencies) func aSiblingAgentOfAnotherHarnessIsStillItsOwnSession() async {
    let recorded = Recorded()
    let store = store(state(), recorded: recorded) { pid, ancestor in pid == 22 && ancestor == 11 }

    await send("session_start", on: primarySurface, ref: "sibling", pid: 23, agent: "claude", to: store)

    #expect(store.state.agentPresence.records[.init(agent: .claude, surfaceID: primarySurface)]?.pids == [23])
  }

  @Test func onlyAProcessStartedByTheRecordsOwnCountsAsNested() {
    let record = live("a", pid: 11)
    let event = { (pid: pid_t?) in
      AgentHookEvent(agent: "pi", event: "session_start", surfaceID: UUID(), pid: pid, sessionRef: "child")
    }
    let child: (pid_t, pid_t) -> Bool = { pid, ancestor in pid == 22 && ancestor == 11 }

    #expect(record.isFromNestedAgent(event(22), isDescendant: child))
    #expect(!record.isFromNestedAgent(event(23), isDescendant: child), "a sibling started from the shell")
    #expect(!record.isFromNestedAgent(event(11), isDescendant: { _, _ in true }), "the owner itself")
    #expect(!record.isFromNestedAgent(event(nil), isDescendant: { _, _ in true }), "no pid to check")
  }

  // MARK: - Manual settle (A19)

  @Test(.dependencies) func settlingATasksPrimaryClosesEveryTabAndMarksOnlyThePrimary() async {
    confirmClose(.never)
    let recorded = Recorded()
    let store = store(state(second: live("b", pid: 12)), recorded: recorded)

    await store.send(.repositories(.settleSessionRequested(key("a"))))
    await store.finish()

    #expect(recorded.closed.value == [primarySurface, secondSurface])
    #expect(settledAt("a", in: store) == now)
    #expect(settledAt("b", in: store) == nil)
    #expect(settledAt("other", in: store) == nil)
    #expect(AppFeature.isTaskSettled(task, state: store.state))
    #expect(!AppFeature.isTaskSettled(otherTask, state: store.state))
  }

  @Test(.dependencies) func settlingATangentsRowMarksAndClosesOnlyThatSession() async {
    let recorded = Recorded()
    let store = store(state(second: live("b", pid: 12)), recorded: recorded)

    await store.send(.repositories(.settleSessionRequested(key("b"))))
    await store.finish()

    #expect(recorded.closed.value == [secondSurface])
    #expect(settledAt("b", in: store) == now)
    #expect(settledAt("a", in: store) == nil)
    #expect(!AppFeature.isTaskSettled(task, state: store.state))
  }

  @Test(.dependencies) func settleDeeplinkClosesTabsOnlyWhenAskedTo() async {
    confirmClose(.never)
    let recorded = Recorded()
    let store = store(state(second: live("b", pid: 12)), recorded: recorded)

    await store.send(.deeplink(.session(key: key("b"), action: .settle(close: false))))
    await store.finish()
    #expect(recorded.closed.value.isEmpty)
    #expect(settledAt("b", in: store) == now)

    await store.send(.deeplink(.session(key: key("b"), action: .settle(close: true))))
    await store.finish()
    #expect(recorded.closed.value == [secondSurface])
    #expect(!AppFeature.isTaskSettled(task, state: store.state))

    await store.send(.deeplink(.session(key: key("a"), action: .settle(close: true))))
    await store.finish()
    #expect(Set(recorded.closed.value) == [primarySurface, secondSurface])
    #expect(AppFeature.isTaskSettled(task, state: store.state))
  }

  @Test(.dependencies) func aTaskIsSettledExactlyWhenItsCurrentPrimaryIs() {
    var state = state(second: live("b", pid: 12))
    #expect(!AppFeature.isTaskSettled(task, state: state))

    state.repositories.$sessions.withLock { $0[key("b")] = SessionSidecarEntry(settledAt: now) }
    #expect(!AppFeature.isTaskSettled(task, state: state), "a tangent's mark is its own")

    state.repositories.$sessions.withLock { $0[key("a")] = SessionSidecarEntry(settledAt: now) }
    #expect(AppFeature.isTaskSettled(task, state: state))

    state.terminals.members[task] = [.provisional(harness: .pi, surfaceID: primarySurface), .session(key("a"))]
    #expect(!AppFeature.isTaskSettled(task, state: state), "a primary that has not reported is not settled")
  }

  // MARK: - Close confirmation across panes (A19)

  @Test(.dependencies, arguments: [ConfirmCloseTabMode.always, .busy])
  func settlingATaskWithTwoPanesAsksOnceAndConfirmingClosesBoth(mode: ConfirmCloseTabMode) async throws {
    confirmClose(mode)
    let recorded = Recorded()
    let store = store(try splitIntoTwoPanes(state(second: live("b", pid: 12))), recorded: recorded)

    await store.send(.repositories(.settleSessionRequested(key("a"))))
    await store.finish()
    await store.skipReceivedActions(strict: false)

    let alert = try #require(store.state.terminals.layouts[id: task]?.alert)
    let confirm = try #require(alert.buttons.compactMap(\.action.action).first)
    #expect(
      confirm
        == .confirmCloseAll(tabs: [TabID(rawValue: primarySurface), TabID(rawValue: secondSurface)]),
      "one confirmation names both panes' tabs")
    #expect(settledAt("a", in: store) == nil, "nothing is settled until the answer")
    #expect(Set(surfaces(of: task, in: store)) == [primarySurface, secondSurface])

    await store.send(.terminals(.layouts(.element(id: task, action: .alert(.presented(confirm))))))
    await store.finish()
    await store.skipReceivedActions(strict: false)

    #expect(surfaces(of: task, in: store).isEmpty, "both panes closed, not only the last asked")
    #expect(settledAt("a", in: store) == now)
    #expect(AppFeature.isTaskSettled(task, state: store.state))
    #expect(surfaces(of: otherTask, in: store) == [otherSurface])
  }

  @Test(.dependencies) func confirmingAfterATabWasAddedAsksAgainAndSettlesOnlyOnceEveryTabCloses() async throws {
    confirmClose(.always)
    let recorded = Recorded()
    let store = store(try splitIntoTwoPanes(state(second: live("b", pid: 12))), recorded: recorded)
    let late = UUID(uuidString: "00000000-0000-0000-0000-0000000000B9")!

    await store.send(.repositories(.settleSessionRequested(key("a"))))
    await store.finish()
    await store.skipReceivedActions(strict: false)
    let alert = try #require(store.state.terminals.layouts[id: task]?.alert)
    let stale = try #require(alert.buttons.compactMap(\.action.action).first)
    let paneID = try #require(store.state.terminals.layouts[id: task]?.layout.panes.first?.id)
    await store.send(
      .terminals(
        .layouts(
          .element(
            id: task,
            action: .newTab(
              inPane: paneID,
              spec: NewTabSpec(
                tabID: TabID(rawValue: late), contentID: ContentID(rawValue: late), title: "Late",
                content: .terminal(TerminalContentState(workingDirectory: nil)), geometry: .fallback))))))
    await store.finish()
    await store.skipReceivedActions(strict: false)
    #expect(Set(surfaces(of: task, in: store)) == [primarySurface, secondSurface, late])
    recorded.closed.setValue([])

    await store.send(.terminals(.layouts(.element(id: task, action: .alert(.presented(stale))))))
    await store.finish()
    await store.skipReceivedActions(strict: false)

    #expect(Set(surfaces(of: task, in: store)) == [primarySurface, secondSurface, late], "the answer named two tabs")
    #expect(settledAt("a", in: store) == nil, "a task with a tab still open is not settled")
    #expect(!AppFeature.isTaskSettled(task, state: store.state))
    let again = try #require(store.state.terminals.layouts[id: task]?.alert)
    let fresh = try #require(again.buttons.compactMap(\.action.action).first)
    guard case .confirmCloseAll(let named) = fresh else {
      Issue.record("expected a close-all confirmation")
      return
    }
    #expect(Set(named.map(\.rawValue)) == [primarySurface, secondSurface, late], "asked again, for every tab")

    await store.send(.terminals(.layouts(.element(id: task, action: .alert(.presented(fresh))))))
    await store.finish()
    await store.skipReceivedActions(strict: false)

    #expect(surfaces(of: task, in: store).isEmpty)
    #expect(settledAt("a", in: store) == now)
    #expect(recorded.closed.value.contains(late), "the late tab closes as a user close too")
  }

  @Test(.dependencies) func cancellingTheTaskCloseConfirmationSettlesAndClosesNothing() async throws {
    confirmClose(.always)
    let recorded = Recorded()
    let store = store(try splitIntoTwoPanes(state(second: live("b", pid: 12))), recorded: recorded)

    await store.send(.repositories(.settleSessionRequested(key("a"))))
    await store.finish()
    await store.skipReceivedActions(strict: false)
    #expect(store.state.terminals.layouts[id: task]?.alert != nil)
    await store.send(.terminals(.layouts(.element(id: task, action: .alert(.dismiss)))))
    await store.finish()
    await store.skipReceivedActions(strict: false)

    #expect(store.state.terminals.layouts[id: task]?.alert == nil)
    #expect(Set(surfaces(of: task, in: store)) == [primarySurface, secondSurface])
    #expect(settledAt("a", in: store) == nil)
    #expect(!AppFeature.isTaskSettled(task, state: store.state))
  }

  @Test(.dependencies) func settlingATaskWithTwoPanesWithoutConfirmationClosesBoth() async throws {
    confirmClose(.never)
    let recorded = Recorded()
    let store = store(try splitIntoTwoPanes(state(second: live("b", pid: 12))), recorded: recorded)

    await store.send(.repositories(.settleSessionRequested(key("a"))))
    await store.finish()
    await store.skipReceivedActions(strict: false)

    #expect(surfaces(of: task, in: store).isEmpty)
    #expect(settledAt("a", in: store) == now)
    #expect(settledAt("b", in: store) == nil)
  }

  @Test(.dependencies) func aQuitMarksThePrimaryEvenWhileTheCloseConfirmationWaits() async throws {
    confirmClose(.always)
    let recorded = Recorded()
    let store = store(try splitIntoTwoPanes(state()), recorded: recorded)

    await send("session_end", on: primarySurface, ref: "a", reason: "quit", to: store)

    #expect(settledAt("a", in: store) == now, "the session is over whatever the answer")
    #expect(store.state.terminals.layouts[id: task]?.alert != nil)
    #expect(Set(surfaces(of: task, in: store)) == [primarySurface, secondSurface])
  }

  @Test(.dependencies) func settlingATaskWithNoTabsOpenOnlyMarksItsPrimary() async {
    let recorded = Recorded()
    var initial = state()
    initial.terminals.layouts.remove(id: task)
    let store = store(initial, recorded: recorded)

    await store.send(.repositories(.settleSessionRequested(key("a"))))
    await store.finish()
    await store.skipReceivedActions(strict: false)

    #expect(settledAt("a", in: store) == now)
    #expect(recorded.closed.value.isEmpty)
  }

  @Test(.dependencies) func settlingATaskRowClosesTheTaskItNamesWhenItsPrimaryLeadsAnother() async {
    confirmClose(.never)
    let recorded = Recorded()
    // Both tasks are led by "a"; by its key alone the settle would pick the first.
    var initial = state(second: live("b", pid: 12))
    initial.agentPresence.records[.init(agent: .pi, surfaceID: otherSurface)] = live("a", pid: 31)
    initial.terminals.members[otherTask] = [.session(key("a"))]
    initial = withRows(initial)
    #expect(AppFeature.taskLed(by: key("a"), state: initial) == task)
    let store = store(initial, recorded: recorded)

    await store.send(.repositories(.settleTaskRequested(otherTask)))
    await store.finish()
    await store.skipReceivedActions(strict: false)

    #expect(recorded.closed.value == [otherSurface])
    #expect(surfaces(of: otherTask, in: store).isEmpty)
    #expect(Set(surfaces(of: task, in: store)) == [primarySurface, secondSurface], "the other task is untouched")
    #expect(settledAt("a", in: store) == now)
    #expect(
      store.state.repositories.sessionItems[id: .task(task)]?.lifecycle == .active,
      "a task with tabs open is never shown settled")
  }

  // MARK: - Settling a task that is not on screen

  /// `task` is on screen; `otherTask`'s layout alert would have no host.
  private func offScreenStore(
    _ recorded: Recorded, pending: SessionRowID? = nil
  ) throws -> TestStoreOf<AppFeature> {
    var initial = state(second: live("b", pid: 12))
    initial.pendingSettleAdvance = pending
    try #require(initial.shownTerminal?.layoutID == task)
    return store(initial, recorded: recorded)
  }

  @Test(.dependencies, arguments: [ConfirmCloseTabMode.always, .busy])
  func settlingATaskOffScreenAsksInTheMainWindow(mode: ConfirmCloseTabMode) async throws {
    confirmClose(mode)
    let recorded = Recorded()
    let store = try offScreenStore(recorded)

    await store.send(.repositories(.settleTaskRequested(otherTask)))
    await store.finish()
    await store.skipReceivedActions(strict: false)

    let alert = try #require(store.state.alert)
    #expect(alert.buttons.compactMap(\.action.action).contains(.confirmSettleTask(otherTask, tabCount: 1)))
    #expect(store.state.terminals.layouts[id: otherTask]?.alert == nil, "no layout alert nobody presents")
    #expect(surfaces(of: otherTask, in: store) == [otherSurface])
    #expect(settledAt("other", in: store) == nil)
  }

  @Test(.dependencies) func confirmingAnOffScreenSettleClosesItsTabsAndSettlesItsPrimary() async throws {
    confirmClose(.always)
    let recorded = Recorded()
    let store = try offScreenStore(recorded)

    await store.send(.repositories(.settleTaskRequested(otherTask)))
    await store.finish()
    await store.skipReceivedActions(strict: false)
    await store.send(.alert(.presented(.confirmSettleTask(otherTask, tabCount: 1))))
    await store.finish()
    await store.skipReceivedActions(strict: false)

    #expect(store.state.alert == nil)
    #expect(surfaces(of: otherTask, in: store).isEmpty)
    #expect(recorded.closed.value == [otherSurface])
    #expect(settledAt("other", in: store) == now)
    #expect(Set(surfaces(of: task, in: store)) == [primarySurface, secondSurface], "the shown task is untouched")
  }

  @Test(.dependencies) func cancellingAnOffScreenSettleSettlesNothingAndDropsThePendingAdvance() async throws {
    confirmClose(.always)
    let recorded = Recorded()
    let store = try offScreenStore(recorded, pending: .task(otherTask))

    await store.send(.repositories(.settleTaskRequested(otherTask)))
    await store.finish()
    await store.skipReceivedActions(strict: false)
    await store.send(.alert(.presented(.cancelSettleTask(otherTask))))
    await store.finish()
    await store.skipReceivedActions(strict: false)

    #expect(store.state.alert == nil)
    #expect(store.state.pendingSettleAdvance == nil)
    #expect(surfaces(of: otherTask, in: store) == [otherSurface])
    #expect(settledAt("other", in: store) == nil)
  }

  @Test(.dependencies) func confirmingAnOffScreenSettleAfterATabWasAddedAsksAgain() async throws {
    confirmClose(.always)
    let recorded = Recorded()
    let store = try offScreenStore(recorded)
    let late = UUID(uuidString: "00000000-0000-0000-0000-0000000000B9")!

    await store.send(.repositories(.settleTaskRequested(otherTask)))
    await store.finish()
    await store.skipReceivedActions(strict: false)
    let paneID = try #require(store.state.terminals.layouts[id: otherTask]?.layout.panes.first?.id)
    await store.send(
      .terminals(
        .layouts(
          .element(
            id: otherTask,
            action: .newTab(
              inPane: paneID,
              spec: NewTabSpec(
                tabID: TabID(rawValue: late), contentID: ContentID(rawValue: late), title: "Late",
                content: .terminal(TerminalContentState(workingDirectory: nil)), geometry: .fallback))))))
    await store.finish()
    await store.skipReceivedActions(strict: false)
    await store.send(.alert(.presented(.confirmSettleTask(otherTask, tabCount: 1))))
    await store.finish()
    await store.skipReceivedActions(strict: false)

    #expect(Set(surfaces(of: otherTask, in: store)) == [otherSurface, late], "the answer named one tab")
    #expect(settledAt("other", in: store) == nil)
    let again = try #require(store.state.alert)
    #expect(again.buttons.compactMap(\.action.action).contains(.confirmSettleTask(otherTask, tabCount: 2)))
  }

  @Test(.dependencies) func confirmingAnOffScreenSettleRunsThePendingAdvance() async throws {
    confirmClose(.always)
    let recorded = Recorded()
    let store = try offScreenStore(recorded, pending: .task(otherTask))

    await store.send(.repositories(.settleTaskRequested(otherTask)))
    await store.finish()
    await store.skipReceivedActions(strict: false)
    await store.send(.alert(.presented(.confirmSettleTask(otherTask, tabCount: 1))))
    await store.finish()
    await store.skipReceivedActions(strict: false)

    #expect(store.state.pendingSettleAdvance == nil)
    #expect(Set(recorded.shown) == [task], "the advance moves on to the next live task")
  }

  @Test(.dependencies, arguments: ["dismissed", "replaced"])
  func anOffScreenSettleConfirmationLeavingWithoutCloseSettlesNothing(how: String) async throws {
    confirmClose(.always)
    let recorded = Recorded()
    let store = try offScreenStore(recorded, pending: .task(otherTask))

    await store.send(.repositories(.settleTaskRequested(otherTask)))
    await store.finish()
    await store.skipReceivedActions(strict: false)
    try #require(AppFeature.settleConfirmationTask(store.state.alert) == otherTask)
    if how == "dismissed" {
      await store.send(.alert(.dismiss))
    } else {
      await store.send(.openWorktreeFailed(OpenActionError(title: "Failed", message: "App not found.")))
    }
    await store.finish()
    await store.skipReceivedActions(strict: false)

    #expect(AppFeature.settleConfirmationTask(store.state.alert) == nil)
    #expect(store.state.pendingSettleAdvance == nil)
    #expect(surfaces(of: otherTask, in: store) == [otherSurface])
    #expect(settledAt("other", in: store) == nil)
    #expect(recorded.shown.isEmpty)
  }

  @Test(.dependencies) func aSettleBehindAnotherAlertLeavesThatAlertAndArmsNoAdvance() async throws {
    confirmClose(.always)
    let recorded = Recorded()
    var initial = state(second: live("b", pid: 12))
    initial.repositories.sessionSelection = .task(otherTask)
    initial.alert = AlertState { TextState("Other") }
    let store = store(initial, recorded: recorded)

    await store.send(.repositories(.settleTaskRequested(otherTask)))
    await store.send(.settleSessionAndAdvance)
    await store.finish()
    await store.skipReceivedActions(strict: false)

    #expect(store.state.alert == AlertState { TextState("Other") })
    #expect(store.state.pendingSettleAdvance == nil)
    #expect(surfaces(of: otherTask, in: store) == [otherSurface])
  }

  @Test(.dependencies) func settlingATaskOffScreenWithoutConfirmationClosesStraightAway() async throws {
    confirmClose(.never)
    let recorded = Recorded()
    let store = try offScreenStore(recorded)

    await store.send(.repositories(.settleTaskRequested(otherTask)))
    await store.finish()
    await store.skipReceivedActions(strict: false)

    #expect(store.state.alert == nil)
    #expect(surfaces(of: otherTask, in: store).isEmpty)
    #expect(settledAt("other", in: store) == now)
  }

  @Test(.dependencies) func settlingTheShownTaskAsksOnItsLayoutNotTheMainWindow() async throws {
    confirmClose(.always)
    let recorded = Recorded()
    let store = try offScreenStore(recorded)

    await store.send(.repositories(.settleTaskRequested(task)))
    await store.finish()
    await store.skipReceivedActions(strict: false)

    #expect(store.state.alert == nil, "no second dialog")
    #expect(store.state.terminals.layouts[id: task]?.alert != nil)
  }

  // MARK: - Mark unread

  @Test(.dependencies) func markingATaskRowUnreadBadgesEveryAgentOfTheTask() async {
    let recorded = Recorded()
    let store = store(state(second: live("b", pid: 12)), recorded: recorded)
    #expect(store.state.repositories.sessionItems[id: .task(task)]?.status == .idle)

    await store.send(.repositories(.markRowUnreadRequested(.task(task), unread: true)))
    await store.finish()
    await store.skipReceivedActions(strict: false)

    let records = store.state.agentPresence.records
    #expect(records[.init(agent: .pi, surfaceID: primarySurface)]?.isDoneUnseen == true)
    #expect(records[.init(agent: .pi, surfaceID: secondSurface)]?.isDoneUnseen == true)
    #expect(records[.init(agent: .pi, surfaceID: otherSurface)]?.isDoneUnseen == false, "the other task is untouched")
    #expect(store.state.repositories.sessionItems[id: .task(task)]?.status == .doneUnseen)

    await store.send(.repositories(.markRowUnreadRequested(.task(task), unread: false)))
    await store.finish()
    await store.skipReceivedActions(strict: false)
    #expect(store.state.repositories.sessionItems[id: .task(task)]?.status == .idle)
  }

  // MARK: - Settle undo window

  private func graceStore(_ recorded: Recorded, clock: TestClock<Duration>, selecting: Bool = false)
    -> TestStoreOf<AppFeature>
  {
    confirmClose(.always)
    var initial = state(second: live("b", pid: 12))
    if selecting { initial.repositories.sessionSelection = .task(task) }
    return store(initial, recorded: recorded, clock: clock, settleGrace: 5)
  }

  @Test(.dependencies) func settlingWithAGraceWindowMarksAtOnceAndClosesWhenItPasses() async {
    let clock = TestClock()
    let recorded = Recorded()
    let store = graceStore(recorded, clock: clock)

    await store.send(.repositories(.settleTaskRequested(task)))
    await store.skipReceivedActions(strict: false)

    #expect(settledAt("a", in: store) == now)
    #expect(store.state.pendingSettleCloses == [task])
    #expect(store.state.alert == nil, "undo is the confirmation")
    #expect(store.state.terminals.layouts[id: task]?.alert == nil)
    #expect(Set(surfaces(of: task, in: store)) == [primarySurface, secondSurface])
    #expect(!store.state.repositories.sessionsSidebarStructure.liveIDs.contains(.task(task)), "reads as settled")

    await clock.advance(by: .seconds(5))
    await store.finish()
    await store.skipReceivedActions(strict: false)

    #expect(store.state.pendingSettleCloses.isEmpty)
    #expect(surfaces(of: task, in: store).isEmpty)
    #expect(recorded.closed.value == [primarySurface, secondSurface])
    #expect(surfaces(of: otherTask, in: store) == [otherSurface])
  }

  @Test(.dependencies) func undoingInsideTheGraceWindowRevivesTheTaskAndClosesNothing() async {
    let clock = TestClock()
    let recorded = Recorded()
    let store = graceStore(recorded, clock: clock)

    await store.send(.repositories(.settleTaskRequested(task)))
    await store.skipReceivedActions(strict: false)
    await clock.advance(by: .seconds(3))
    await store.send(.undoSettle)
    await clock.advance(by: .seconds(10))
    await store.finish()
    await store.skipReceivedActions(strict: false)

    #expect(store.state.pendingSettleCloses.isEmpty)
    #expect(settledAt("a", in: store) == nil)
    #expect(Set(surfaces(of: task, in: store)) == [primarySurface, secondSurface])
    #expect(recorded.closed.value.isEmpty)
    #expect(recorded.shown.last == task, "left for the next task, then brought back")
    #expect(store.state.repositories.sessionItems[id: .task(task)]?.lifecycle == .active)
  }

  @Test(.dependencies) func activatingAPendingRowIsAnUndo() async {
    let clock = TestClock()
    let recorded = Recorded()
    let store = graceStore(recorded, clock: clock)

    await store.send(.repositories(.settleTaskRequested(task)))
    await store.skipReceivedActions(strict: false)
    await store.send(.activateTask(.task(task)))
    await clock.advance(by: .seconds(10))
    await store.finish()
    await store.skipReceivedActions(strict: false)

    #expect(store.state.pendingSettleCloses.isEmpty)
    #expect(settledAt("a", in: store) == nil)
    #expect(Set(surfaces(of: task, in: store)) == [primarySurface, secondSurface])
  }

  @Test(.dependencies) func thePalettesUndoSettleBringsTheTaskBack() async {
    let clock = TestClock()
    let recorded = Recorded()
    let store = graceStore(recorded, clock: clock)

    await store.send(.repositories(.settleTaskRequested(task)))
    await store.skipReceivedActions(strict: false)
    await store.send(.commandPalette(.delegate(.undoSettle)))
    await clock.advance(by: .seconds(10))
    await store.finish()
    await store.skipReceivedActions(strict: false)

    #expect(store.state.pendingSettleCloses.isEmpty)
    #expect(Set(surfaces(of: task, in: store)) == [primarySurface, secondSurface])
  }

  @Test(.dependencies, arguments: ["deeplink", "sidebar"])
  func unsettlingThePrimaryInsideTheGraceWindowClosesNothing(path: String) async {
    let clock = TestClock()
    let recorded = Recorded()
    let store = graceStore(recorded, clock: clock)

    await store.send(.repositories(.settleTaskRequested(task)))
    await store.skipReceivedActions(strict: false)
    await clock.advance(by: .seconds(2))
    if path == "deeplink" {
      await store.send(.deeplink(.session(key: key("a"), action: .unsettle)))
    } else {
      await store.send(.repositories(.unsettleSession(key("a"))))
    }
    await store.skipReceivedActions(strict: false)
    #expect(settledAt("a", in: store) == nil)
    await clock.advance(by: .seconds(10))
    await store.finish()
    await store.skipReceivedActions(strict: false)

    #expect(store.state.pendingSettleCloses.isEmpty)
    #expect(Set(surfaces(of: task, in: store)) == [primarySurface, secondSurface])
    #expect(recorded.closed.value.isEmpty)
  }

  @Test(.dependencies) func theGraceWindowPassingAfterTheLayoutWentClosesNothing() async {
    let clock = TestClock()
    let recorded = Recorded()
    let store = graceStore(recorded, clock: clock)

    await store.send(.repositories(.settleTaskRequested(task)))
    await store.skipReceivedActions(strict: false)
    await store.send(.terminals(.detachLayout(worktreeID: task)))
    await store.skipReceivedActions(strict: false)
    await clock.advance(by: .seconds(10))
    await store.finish()
    await store.skipReceivedActions(strict: false)

    #expect(store.state.pendingSettleCloses.isEmpty)
    #expect(store.state.terminals.layouts[id: task] == nil, "nothing hosts it again")
    #expect(recorded.closed.value.isEmpty)
  }

  @Test(.dependencies) func settleAndAdvanceMovesOnAtOnceUnderAGraceWindow() async {
    let clock = TestClock()
    let recorded = Recorded()
    let store = graceStore(recorded, clock: clock, selecting: true)

    await store.send(.settleSessionAndAdvance)
    await store.skipReceivedActions(strict: false)

    #expect(store.state.pendingSettleAdvance == nil)
    #expect(Set(recorded.shown) == [otherTask])
    #expect(Set(surfaces(of: task, in: store)) == [primarySurface, secondSurface])

    await clock.advance(by: .seconds(5))
    await store.finish()
  }

  @Test(.dependencies) func settlingTheShownTaskUnderAGraceWindowLeavesTheScreenAtOnce() async throws {
    let clock = TestClock()
    let recorded = Recorded()
    let store = graceStore(recorded, clock: clock)
    try #require(store.state.shownTerminal?.layoutID == task)

    await store.send(.repositories(.settleTaskRequested(task)))
    await store.skipReceivedActions(strict: false)

    #expect(store.state.shownTerminal?.layoutID == otherTask)
    #expect(Set(surfaces(of: task, in: store)) == [primarySurface, secondSurface], "tabs kept for an undo")

    await clock.advance(by: .seconds(2))
    await store.send(.undoSettle)
    await store.skipReceivedActions(strict: false)

    #expect(store.state.shownTerminal?.layoutID == task)
    #expect(Set(surfaces(of: task, in: store)) == [primarySurface, secondSurface])

    await clock.advance(by: .seconds(10))
    await store.finish()
    await store.skipReceivedActions(strict: false)
    #expect(recorded.closed.value.isEmpty)
    #expect(Set(surfaces(of: task, in: store)) == [primarySurface, secondSurface])
  }

  @Test(.dependencies) func settlingTheOnlyShownTaskUnderAGraceWindowShowsNothing() async throws {
    confirmClose(.always)
    let clock = TestClock()
    let recorded = Recorded()
    var initial = state(second: live("b", pid: 12))
    initial.terminals.layouts.remove(id: otherTask)
    initial.terminals.directories[otherTask] = nil
    initial.terminals.members[otherTask] = nil
    initial.agentPresence.records[.init(agent: .pi, surfaceID: otherSurface)] = nil
    let store = store(withRows(initial), recorded: recorded, clock: clock, settleGrace: 5)
    try #require(store.state.shownTerminal?.layoutID == task)

    await store.send(.repositories(.settleTaskRequested(task)))
    await store.skipReceivedActions(strict: false)

    #expect(store.state.shownTerminal == nil)
    #expect(Set(surfaces(of: task, in: store)) == [primarySurface, secondSurface])

    await clock.advance(by: .seconds(2))
    await store.send(.undoSettle)
    await store.skipReceivedActions(strict: false)

    #expect(store.state.shownTerminal?.layoutID == task)
    await clock.advance(by: .seconds(10))
    await store.finish()
    #expect(recorded.closed.value.isEmpty)
  }

  @Test(.dependencies) func settlingAnOffScreenTaskUnderAGraceWindowLeavesTheScreenAlone() async throws {
    let clock = TestClock()
    let recorded = Recorded()
    let store = graceStore(recorded, clock: clock)
    try #require(store.state.shownTerminal?.layoutID == task)

    await store.send(.repositories(.settleTaskRequested(otherTask)))
    await store.skipReceivedActions(strict: false)

    #expect(store.state.shownTerminal?.layoutID == task)
    #expect(recorded.shown.isEmpty)
    await clock.advance(by: .seconds(5))
    await store.finish()
  }

  // MARK: - Settle and advance

  @Test(.dependencies) func settleAndAdvanceLeavesTheSettledTaskForTheNextLiveOne() async {
    confirmClose(.never)
    let recorded = Recorded()
    // The task's row is current; its tangent has no row to advance onto.
    var initial = state(second: live("b", pid: 12))
    initial.repositories.sessionSelection = .task(task)
    let store = store(initial, recorded: recorded)
    let live = store.state.repositories.sessionsSidebarStructure.liveIDs
    #expect(Set(live) == [.task(task), .task(otherTask)])

    await store.send(.settleSessionAndAdvance)
    await store.finish()

    #expect(recorded.closed.value == [primarySurface, secondSurface])
    #expect(settledAt("a", in: store) == now)
    #expect(Set(recorded.shown) == [otherTask], "not the tangent whose tab is closing")
  }

  @Test(.dependencies) func settleAndAdvanceWaitsForTheCloseConfirmationBeforeMovingOn() async throws {
    confirmClose(.always)
    let recorded = Recorded()
    var initial = try splitIntoTwoPanes(state(second: live("b", pid: 12)))
    initial.repositories.sessionSelection = .task(task)
    let store = store(initial, recorded: recorded)

    await store.send(.settleSessionAndAdvance)
    await store.finish()
    await store.skipReceivedActions(strict: false)

    let alert = try #require(store.state.terminals.layouts[id: task]?.alert)
    #expect(recorded.shown.isEmpty, "the confirmation is asked on the task still on screen")
    #expect(store.state.pendingSettleAdvance == .task(task))

    let confirm = try #require(alert.buttons.compactMap(\.action.action).first)
    await store.send(.terminals(.layouts(.element(id: task, action: .alert(.presented(confirm))))))
    await store.finish()
    await store.skipReceivedActions(strict: false)

    #expect(surfaces(of: task, in: store).isEmpty)
    #expect(settledAt("a", in: store) == now)
    #expect(Set(recorded.shown) == [otherTask])
    #expect(store.state.pendingSettleAdvance == nil)
  }

  @Test(.dependencies) func cancellingTheSettleAndAdvanceConfirmationStaysPut() async throws {
    confirmClose(.always)
    let recorded = Recorded()
    var initial = try splitIntoTwoPanes(state(second: live("b", pid: 12)))
    initial.repositories.sessionSelection = .task(task)
    let store = store(initial, recorded: recorded)

    await store.send(.settleSessionAndAdvance)
    await store.finish()
    await store.skipReceivedActions(strict: false)
    await store.send(.terminals(.layouts(.element(id: task, action: .alert(.dismiss)))))
    await store.finish()
    await store.skipReceivedActions(strict: false)

    #expect(recorded.shown.isEmpty)
    #expect(Set(surfaces(of: task, in: store)) == [primarySurface, secondSurface])
    #expect(settledAt("a", in: store) == nil)
    #expect(store.state.pendingSettleAdvance == nil)
  }

  @Test(.dependencies) func settleAndAdvanceOnAShellOnlyTaskClosesItAndMovesOn() async {
    confirmClose(.never)
    let recorded = Recorded()
    var initial = state()
    initial.agentPresence.records[.init(agent: .pi, surfaceID: primarySurface)] = nil
    initial.terminals.members[task] = nil
    initial = withRows(initial)
    #expect(initial.repositories.sessionItems[id: .task(task)] != nil)
    initial.repositories.sessionSelection = .task(task)
    let store = store(initial, recorded: recorded)

    await store.send(.settleSessionAndAdvance)
    await store.finish()
    await store.skipReceivedActions(strict: false)

    #expect(recorded.closed.value == [primarySurface, secondSurface])
    #expect(store.state.repositories.sessions.isEmpty, "a shell-only task has nothing to mark")
    #expect(surfaces(of: task, in: store).isEmpty, "the tabs are gone, not only marked for closing")
    #expect(Set(recorded.shown) == [otherTask])
  }

  // MARK: - Reopen (A19)

  /// The fixture task settled on `directory`: every tab closed, the record
  /// and its members ("a" primary, "b" tangent) kept, "a" marked at `settledAt`.
  private func settledTask(on directory: URL, settledAt: Date = .distantPast) -> AppFeature.State {
    let path = directory.path(percentEncoded: false)
    let onDisk = Worktree(
      id: Worktree.ID(path), name: "disk", detail: "", workingDirectory: directory, repositoryRootURL: directory)
    var initial = state()
    initial.repositories.repositories = [
      Repository(id: RepositoryID(path), rootURL: directory, name: "disk", worktrees: [onDisk])
    ]
    initial.repositories.selection = .worktree(onDisk.id)
    // Settled: every tab closed, the record and its members kept.
    initial.terminals.layouts = [LayoutFeature.State(id: task, layout: PaneLayout())]
    initial.terminals.directories = [task: TaskRecord.Directory(worktreeID: onDisk.id)]
    initial.terminals.members = [task: [.session(key("a")), .session(key("b"))]]
    initial.agentPresence.records = [:]
    initial.repositories.sessionSnapshots = []
    initial.repositories.taskSnapshots = []
    initial.repositories.$sessions.withLock { $0[key("a")] = SessionSidecarEntry(settledAt: settledAt) }
    initial.repositories.taskSessions = [task: [key("a"), key("b")]]
    initial.repositories.sessionSummaries = [("a", "Primary"), ("b", "Tangent")].map {
      SessionSummary(
        harness: .pi, sessionID: $0.0, createdAt: .distantPast, cwd: path, title: $0.1, messageCount: 4,
        lastActivity: .distantPast)
    }
    initial.repositories.reconcileSessionItems(now: .distantPast)
    return initial
  }

  private func temporaryDirectory(named name: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("supacode-tests-\(UUID().uuidString)-\(name)", isDirectory: true).standardizedFileURL
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  @Test(.dependencies) func reopeningASettledTaskResumesOnlyItsPrimary() async throws {
    let directory = try temporaryDirectory(named: "reopen")
    defer { try? FileManager.default.removeItem(at: directory) }
    let initial = settledTask(on: directory)
    // One row, the task's, in Settled: neither session has a row of its own.
    #expect(initial.repositories.sessionItems.map(\.id) == [.task(task)])
    #expect(initial.repositories.sessionItems.first?.lifecycle == .settled)
    #expect(initial.repositories.sessionItems.first?.title == "Primary")
    let recorded = Recorded()
    let store = store(initial, recorded: recorded)

    await store.send(.repositories(.activateSession(.task(task))))
    await store.receive(\.launchSessionCompleted)
    await store.finish()

    let launches = recorded.commands.value.compactMap { command -> (LayoutID, String)? in
      // A resume names the task it goes into and the session; the manager
      // re-derives the directory and rechecks the listing at delivery.
      guard case .createTaskTab(let layoutID, let source, let input?, _, _) = command,
        case .resume(let into, _) = source, into == layoutID
      else { return nil }
      return (layoutID, input)
    }
    #expect(launches.map(\.0) == [task], "one tab, in the task that lists it")
    #expect(
      launches.map(\.1) == ["cd \(ZmxAttach.shellQuote(directory.path)) && pi --session a"],
      "the primary, started in the task's directory whatever the focused tab's pwd; the tangent waits for its own click"
    )
    #expect(settledAt("a", in: store) == nil)
    #expect(!AppFeature.isTaskSettled(task, state: store.state))
  }

  // MARK: - Resume by task id (palette, menu)

  @Test(.dependencies) func resumingATaskByIdActivatesItsRow() async throws {
    let directory = try temporaryDirectory(named: "resume-by-id")
    defer { try? FileManager.default.removeItem(at: directory) }
    let recorded = Recorded()
    let store = store(settledTask(on: directory), recorded: recorded)

    await store.send(.activateTask(.task(task)))
    await store.receive(\.repositories.activateSession)
    await store.receive(\.launchSessionCompleted)
    await store.finish()

    let launched = recorded.commands.value.compactMap { command -> LayoutID? in
      guard case .createTaskTab(let layoutID, .resume(let into, let key), _, _, _) = command, into == layoutID,
        key == self.key("a")
      else { return nil }
      return layoutID
    }
    #expect(launched == [task])
    #expect(settledAt("a", in: store) == nil)
  }

  @Test(.dependencies) func resumingTheMostRecentlySettledTaskPicksTheNewestMark() async throws {
    let directory = try temporaryDirectory(named: "resume-newest")
    defer { try? FileManager.default.removeItem(at: directory) }
    var initial = settledTask(on: directory, settledAt: Date(timeIntervalSince1970: 10))
    // A second settled task on the same directory, settled later.
    initial.terminals.layouts.append(LayoutFeature.State(id: otherTask, layout: PaneLayout()))
    initial.terminals.directories[otherTask] = initial.terminals.directories[task]
    initial.terminals.members[otherTask] = [.session(key("c"))]
    initial.repositories.taskSessions[otherTask] = [key("c")]
    initial.repositories.$sessions.withLock {
      $0[key("c")] = SessionSidecarEntry(settledAt: Date(timeIntervalSince1970: 20))
    }
    initial.repositories.sessionSummaries.append(
      SessionSummary(
        harness: .pi, sessionID: "c", createdAt: .distantPast, cwd: directory.path(percentEncoded: false),
        title: "Later", messageCount: 4, lastActivity: .distantPast))
    initial.repositories.reconcileSessionItems(now: .distantPast)
    #expect(initial.repositories.recentlySettledTasks().map(\.id) == [.task(otherTask), .task(task)])
    #expect(initial.repositories.recentlySettledTasks(limit: 1).map(\.title) == ["Later"])
    let recorded = Recorded()
    let store = store(initial, recorded: recorded)

    await store.send(.resumeMostRecentlySettledTask)
    await store.receive(\.repositories.activateSession)
    await store.receive(\.launchSessionCompleted)
    await store.finish()

    #expect(settledAt("c", in: store) == nil, "the later task is the one brought back")
    #expect(settledAt("a", in: store) != nil)
  }

  /// An indexed session no task lists is a task too: it is offered with the
  /// recorded ones, ordered by its settle mark, and resumes by its row id.
  @Test(.dependencies) func anImplicitSettledSessionIsListedAndResumesByRowID() async throws {
    let directory = try temporaryDirectory(named: "resume-implicit")
    defer { try? FileManager.default.removeItem(at: directory) }
    var initial = settledTask(on: directory, settledAt: Date(timeIntervalSince1970: 10))
    initial.repositories.$sessions.withLock {
      $0[key("c")] = SessionSidecarEntry(settledAt: Date(timeIntervalSince1970: 20))
    }
    initial.repositories.sessionSummaries.append(
      SessionSummary(
        harness: .pi, sessionID: "c", createdAt: .distantPast, cwd: directory.path(percentEncoded: false),
        title: "Loose", messageCount: 4, lastActivity: .distantPast))
    initial.repositories.reconcileSessionItems(now: .distantPast)
    #expect(initial.repositories.recentlySettledTasks().map(\.id) == [.implicit(key("c")), .task(task)])
    let recorded = Recorded()
    let store = store(initial, recorded: recorded)

    await store.send(.activateTask(.implicit(key("c"))))
    await store.receive(\.repositories.activateSession)
    await store.receive(\.launchSessionCompleted)
    await store.finish()

    #expect(settledAt("c", in: store) == nil)
    #expect(settledAt("a", in: store) != nil)
  }

  /// The palette listed a loose session, then its row went (index pruned,
  /// or a task claimed it) before the pick landed: nothing is started.
  @Test(.dependencies) func activatingAnImplicitRowThatVanishedDoesNothing() async throws {
    let directory = try temporaryDirectory(named: "resume-implicit-vanished")
    defer { try? FileManager.default.removeItem(at: directory) }
    let initial = settledTask(on: directory)
    #expect(initial.repositories.sessionItems[id: .implicit(key("c"))] == nil)
    let recorded = Recorded()
    let store = store(initial, recorded: recorded)

    await store.send(.activateTask(.implicit(key("c"))))
    await store.finish()

    #expect(recorded.commands.value.isEmpty)
    #expect(store.state.pendingSessionLaunch == nil)
  }

  /// The palette picked a running task whose tangent was the last tab
  /// focused: it lands on the primary's surface, not back on the tangent.
  @Test(.dependencies) func activatingARunningTaskFocusesItsPrimaryNotTheTangent() async throws {
    var initial = state(second: live("b", pid: 12))
    initial.terminals.layouts[id: task]?.layout.panes[0].selectedTabID = TabID(rawValue: secondSurface)
    initial.repositories.selectSessionRow(.task(otherTask))
    let recorded = Recorded()
    let store = store(initial, recorded: recorded)

    await store.send(.activateTask(.task(task)))
    await store.finish()

    #expect(recorded.focusedSurfaces.value == [primarySurface])
    #expect(store.state.repositories.sessionSelection == .task(task))
  }

  /// The task's primary left its surface before the pick landed: the task is
  /// shown as it is, and nothing is started for the primary.
  @Test(.dependencies) func activatingATaskWhosePrimaryStoppedShowsTheTaskAsIs() async throws {
    var initial = state(second: live("b", pid: 12))
    initial.agentPresence.records[.init(agent: .pi, surfaceID: primarySurface)] = nil
    initial = withRows(initial)
    let recorded = Recorded()
    let store = store(initial, recorded: recorded)

    await store.send(.activateTask(.task(task)))
    await store.receive(\.repositories.activateSession)
    await store.finish()

    #expect(recorded.focusedSurfaces.value.isEmpty)
    #expect(recorded.shown.contains(task))
    let created = recorded.commands.value.filter {
      if case .createTaskTab = $0 { return true }
      return false
    }
    #expect(created.isEmpty)
  }

  /// The palette listed the task, then the task went before the pick landed.
  @Test(.dependencies) func resumingATaskWhoseRecordVanishedDoesNothing() async throws {
    let directory = try temporaryDirectory(named: "resume-vanished")
    defer { try? FileManager.default.removeItem(at: directory) }
    var initial = settledTask(on: directory)
    #expect(initial.repositories.recentlySettledTasks().map(\.id) == [.task(task)])
    // The row still stands for one snapshot; the record and layout are gone.
    initial.terminals.layouts = []
    initial.terminals.removedLayoutIDs.insert(task)
    let recorded = Recorded()
    let store = store(initial, recorded: recorded)

    await store.send(.activateTask(.task(task)))
    await store.send(.resumeMostRecentlySettledTask)
    await store.finish()

    #expect(recorded.commands.value.isEmpty, "nothing is created for a task that is not there")
    #expect(settledAt("a", in: store) != nil)
    #expect(store.state.pendingSessionLaunch == nil)
  }

  /// The task went while its branch probe was still out: the resume that
  /// named it lands on nothing, and no task is minted on the directory.
  @Test(.dependencies) func aTaskRemovedDuringTheBranchProbeIsNotResumedIntoANewTask() async throws {
    let directory = try temporaryDirectory(named: "resume-vanished-mid-probe")
    defer { try? FileManager.default.removeItem(at: directory) }
    let branches = AsyncStream<String>.makeStream()
    let recorded = Recorded()
    let store = store(settledTask(on: directory), recorded: recorded)
    store.dependencies[GitClientDependency.self].branchName = { _ in
      for await branch in branches.stream { return branch }
      return nil
    }

    await store.send(.activateTask(.task(task)))
    await store.receive(\.repositories.activateSession)
    await store.receive(\.repositories.delegate.resumeSession)
    #expect(store.state.pendingSessionLaunch?.probing == true)
    await store.send(.terminals(.detachLayout(worktreeID: task)))
    branches.continuation.yield("main")
    await store.receive(\.resumeBranchProbeCompleted)
    await store.finish()

    let created = recorded.commands.value.filter {
      if case .createTaskTab = $0 { return true }
      return false
    }
    #expect(created.isEmpty, "a task gone since the probe started is not replaced by a new one")
    #expect(store.state.pendingSessionLaunch == nil)
  }

  /// Both fixture tasks closed on a directory that exists, each listing "a"
  /// as its primary: the state a session resumed by hand in a second task
  /// leaves once both are settled.
  private func twoClosedTasksSharingAPrimary(at directory: URL) -> AppFeature.State {
    let path = directory.path(percentEncoded: false)
    let onDisk = Worktree(
      id: Worktree.ID(path), name: "disk", detail: "", workingDirectory: directory, repositoryRootURL: directory)
    var initial = state()
    initial.repositories.repositories = [
      Repository(id: RepositoryID(path), rootURL: directory, name: "disk", worktrees: [onDisk])
    ]
    initial.repositories.selection = .worktree(onDisk.id)
    initial.terminals.layouts = [
      LayoutFeature.State(id: task, layout: PaneLayout()), LayoutFeature.State(id: otherTask, layout: PaneLayout()),
    ]
    let taskDirectory = TaskRecord.Directory(worktreeID: onDisk.id)
    initial.terminals.directories = [task: taskDirectory, otherTask: taskDirectory]
    initial.terminals.members = [task: [.session(key("a"))], otherTask: [.session(key("a"))]]
    initial.agentPresence.records = [:]
    initial.repositories.taskSessions = [task: [key("a")], otherTask: [key("a")]]
    initial.repositories.sessionSummaries = [
      SessionSummary(
        harness: .pi, sessionID: "a", createdAt: .distantPast, cwd: path, title: "Primary", messageCount: 4,
        lastActivity: .distantPast)
    ]
    return withRows(initial)
  }

  private func temporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("supacode-tests-\(UUID().uuidString)-reopen", isDirectory: true).standardizedFileURL
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
  }

  private func launchedTasks(_ recorded: Recorded) -> [LayoutID] {
    recorded.commands.value.compactMap {
      guard case .createTaskTab(let layoutID, let source, _, _, _) = $0, case .resume(let into, _) = source,
        into == layoutID
      else { return nil }
      return layoutID
    }
  }

  @Test(.dependencies) func reopeningATaskThatSharesItsPrimaryReopensTheTaskThatWasClicked() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let initial = twoClosedTasksSharingAPrimary(at: directory)
    #expect(Set(initial.repositories.sessionItems.map(\.id)) == [.task(task), .task(otherTask)])
    #expect(task.persistenceKey < otherTask.persistenceKey, "by the key alone the resume picks the first")
    let recorded = Recorded()
    let store = store(initial, recorded: recorded)

    await store.send(.repositories(.activateSession(.task(otherTask))))
    await store.receive(\.launchSessionCompleted)
    await store.finish()

    #expect(launchedTasks(recorded) == [otherTask])
  }

  @Test(.dependencies) func reopeningATaskWhosePrimaryRunsInAnotherShowsWhereItRuns() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    var initial = twoClosedTasksSharingAPrimary(at: directory)
    initial.terminals.layouts[id: task] = layout(task, surfaces: [primarySurface])
    initial.agentPresence.records[.init(agent: .pi, surfaceID: primarySurface)] = live("a")
    initial = withRows(initial)
    let row = try #require(initial.repositories.sessionItems[id: .task(otherTask)])
    #expect(row.location == nil, "nothing of the clicked task is open")
    let recorded = Recorded()
    let store = store(initial, recorded: recorded)

    await store.send(.repositories(.activateSession(.task(otherTask))))
    await store.finish()
    await store.skipReceivedActions(strict: false)

    #expect(launchedTasks(recorded).isEmpty, "one session never gets a second agent")
    #expect(recorded.focused.value == [task])
    #expect(store.state.pendingSessionLaunch == nil)
  }

  @Test(.dependencies) func aResumeFallsBackToTheKeyWhenTheTaskAskedForNoLongerListsTheSession() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    var state = twoClosedTasksSharingAPrimary(at: directory)
    let directoryID = Worktree.ID(directory.path(percentEncoded: false))
    #expect(
      AppFeature.task(listing: key("a"), onDirectory: directoryID, preferring: otherTask, state: state) == otherTask)
    #expect(AppFeature.task(listing: key("a"), onDirectory: directoryID, state: state) == task)

    state.terminals.members[otherTask] = [.session(key("b"))]
    #expect(AppFeature.task(listing: key("a"), onDirectory: directoryID, preferring: otherTask, state: state) == task)
    state.terminals.members[task] = []
    #expect(AppFeature.task(listing: key("a"), onDirectory: directoryID, preferring: otherTask, state: state) == nil)
  }
}
