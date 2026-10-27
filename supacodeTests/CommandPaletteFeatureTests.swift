import ComposableArchitecture
import CustomDump
import DependenciesTestSupport
import Foundation
import IdentifiedCollections
import OrderedCollections
import Sharing
import SupacodeSettingsShared
import Testing

@testable import supacode

@MainActor
struct CommandPaletteFeatureTests {
  @Test func commandPaletteItems_onlyGlobalWhenEmpty() {
    let items = CommandPaletteFeature.commandPaletteItems(from: RepositoriesFeature.State())
    var expectedIDs = [
      "global.check-for-updates",
      "global.open-settings",
      "global.open-repository",
      "global.add-remote-repository",
      "global.new-worktree",
      "global.refresh-worktrees",
      "global.view-archived-worktrees",
    ]
    #if DEBUG
      expectedIDs.append(contentsOf: [
        "debug.toast.inProgress",
        "debug.toast.success",
      ])
    #endif
    expectNoDifference(items.map(\.id), expectedIDs)
  }

  @Test func worktreeSwitcherItems_skipsPendingAndDeletingWorktrees() {
    let rootPath = "/tmp/repo"
    let keep = makeWorktree(id: "\(rootPath)/wt-keep", name: "keep", repoRoot: rootPath)
    let deleting = makeWorktree(
      id: "\(rootPath)/wt-delete",
      name: "delete",
      repoRoot: rootPath
    )
    let repository = makeRepository(rootPath: rootPath, name: "Repo", worktrees: [keep, deleting])
    var state = RepositoriesFeature.State(reconciledRepositories: [repository])
    state.sidebarItems[id: deleting.id]?.lifecycle = .deleting
    state.pendingWorktrees = [
      PendingWorktree(
        id: WorktreeID("\(rootPath)/wt-pending"),
        repositoryID: repository.id,
        progress: WorktreeCreationProgress(
          stage: .creatingWorktree,
          worktreeName: "pending",
          baseRef: "origin/main",
          copyIgnored: false,
          copyUntracked: false
        )
      )
    ]
    state.reconcileSidebarForTesting()

    let items = CommandPaletteFeature.worktreeSwitcherItems(from: state)
    let ids = items.map(\.id)
    #expect(ids.contains("worktree.\(keep.id).select"))
    #expect(ids.contains { $0.contains(deleting.id.rawValue) } == false)
    #expect(ids.contains { $0.contains("wt-pending") } == false)
  }

  @Test func commandPaletteItems_includeGhosttyCommandsWhenWorktreeSelected() {
    let rootPath = "/tmp/repo"
    let worktree = makeWorktree(id: rootPath, name: "repo", repoRoot: rootPath)
    let repository = makeRepository(rootPath: rootPath, name: "Repo", worktrees: [worktree])
    var state = RepositoriesFeature.State(reconciledRepositories: [repository])
    state.selection = .worktree(worktree.id)

    let items = CommandPaletteFeature.commandPaletteItems(
      from: state,
      ghosttyCommands: [
        GhosttyCommand(
          title: "Reload Configuration",
          description: "Reload the configuration file.",
          action: "reload_config",
          actionKey: "reload_config"
        ),
        // Topology entries are replaced by the app's own layout commands.
        GhosttyCommand(
          title: "Focus Split Right",
          description: "Focus the split to the right.",
          action: "goto_split:right",
          actionKey: "goto_split"
        ),
      ]
    )

    let ghosttyItem = items.first {
      if case .ghosttyCommand(let action) = $0.kind {
        return action == "reload_config"
      }
      return false
    }
    #expect(ghosttyItem?.title == "Reload Configuration")
    #expect(ghosttyItem?.subtitle == "Reload the configuration file.")

    let topologyItem = items.first {
      if case .ghosttyCommand(let action) = $0.kind {
        return action == "goto_split:right"
      }
      return false
    }
    #expect(topologyItem == nil)

    let splitItem = items.first { $0.kind == .layoutCommand(.splitRight) }
    #expect(splitItem?.title == "Split Right")
  }

  /// The selected task merges into any other task that holds a tab; "Detach
  /// Tab" is offered only while the selected task itself holds a tab.
  @Test func commandPaletteItems_mergeAndDetachFollowTheSelectedTask() {
    let worktree = makeWorktree(id: "/tmp/repo", name: "repo", repoRoot: "/tmp/repo")
    let repository = makeRepository(rootPath: "/tmp/repo", name: "Repo", worktrees: [worktree])
    let (first, second, dormant) = (
      LayoutID(task: UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!),
      LayoutID(task: UUID(uuidString: "00000000-0000-0000-0000-0000000000A2")!),
      LayoutID(task: UUID(uuidString: "00000000-0000-0000-0000-0000000000A3")!)
    )
    func key(_ id: String) -> SessionKey { SessionKey(harness: .pi, sessionID: id) }
    func surface(_ number: Int) -> UUID {
      UUID(uuidString: String(format: "00000000-0000-0000-0000-0000000000%02d", number))!
    }
    func tabs(_ task: LayoutID, on number: Int) -> TaskLiveSnapshot {
      TaskLiveSnapshot(
        title: "repo", cwd: "/tmp/repo", createdAt: nil,
        location: SessionLocation(
          layoutID: task, directoryID: worktree.id, tabID: TabID(rawValue: surface(number)),
          surfaceID: surface(number)))
    }
    var state = RepositoriesFeature.State(reconciledRepositories: [repository])
    state.$sessions = Shared(value: [:])
    state.$persistedLayouts = SharedReader(value: TaskLayoutsFile())
    state.sessionsStarted = true
    state.selection = .worktree(worktree.id)
    state.sessionSummaries = ["a", "b", "c"].map {
      SessionSummary(
        harness: .pi, sessionID: $0, createdAt: Date(timeIntervalSince1970: 10), cwd: "/tmp/repo",
        title: "Title \($0)", messageCount: 1, lastActivity: Date(timeIntervalSince1970: 10))
    }
    state.taskSessions = [first: [key("a")], second: [key("b")], dormant: [key("c")]]
    state.taskSnapshots = [tabs(first, on: 1), tabs(second, on: 2)]
    state.reconcileSessionItems(now: Date(timeIntervalSince1970: 20))
    state.recomputeSessionsSidebarStructureIfChanged()

    #expect(CommandPaletteFeature.taskTransferItems(from: state).isEmpty, "no task selected")

    state.selectedTask = SelectedTask(id: first, directoryID: worktree.id)
    let items = CommandPaletteFeature.taskTransferItems(from: state)
    #expect(items.map(\.kind) == [.mergeTask(first, into: second), .detachFocusedTab])
    #expect(items.map(\.title) == ["Merge Task into: Title b", "Detach Tab into New Task"])
    #expect(items.map(\.id) == ["task.\(second.persistenceKey).merge-into", "task.detach-focused-tab"])
    #expect(items.allSatisfy { !$0.isGlobal && !$0.isRootAction })
    #expect(
      CommandPaletteFeature.commandPaletteItems(from: state).map(\.id).filter { $0.hasPrefix("task.") }
        == items.map(\.id))

    // A dormant task merges its sessions somewhere, but has no tab to detach.
    state.selectedTask = SelectedTask(id: dormant, directoryID: worktree.id)
    #expect(
      CommandPaletteFeature.taskTransferItems(from: state).map(\.kind)
        == [.mergeTask(dormant, into: first), .mergeTask(dormant, into: second)])
  }

  /// The selected session row settles while active and unsettles once
  /// settled, mirroring the sidebar context menu; a shell-only task has no
  /// session to settle and offers neither. The rows carry no id.
  @Test func commandPaletteItems_settleFollowsTheSelectedRow() {
    let worktree = makeWorktree(id: "/tmp/repo", name: "repo", repoRoot: "/tmp/repo")
    let repository = makeRepository(rootPath: "/tmp/repo", name: "Repo", worktrees: [worktree])
    let (active, settled, shell) = (
      LayoutID(task: UUID(uuidString: "00000000-0000-0000-0000-0000000000B1")!),
      LayoutID(task: UUID(uuidString: "00000000-0000-0000-0000-0000000000B2")!),
      LayoutID(task: UUID(uuidString: "00000000-0000-0000-0000-0000000000B3")!)
    )
    func key(_ id: String) -> SessionKey { SessionKey(harness: .pi, sessionID: id) }
    func surface(_ number: Int) -> UUID {
      UUID(uuidString: String(format: "00000000-0000-0000-0000-0000000000%02d", number))!
    }
    func tabs(_ task: LayoutID, on number: Int) -> TaskLiveSnapshot {
      TaskLiveSnapshot(
        title: "repo", cwd: "/tmp/repo", createdAt: nil,
        location: SessionLocation(
          layoutID: task, directoryID: worktree.id, tabID: TabID(rawValue: surface(number)),
          surfaceID: surface(number)))
    }
    var state = RepositoriesFeature.State(reconciledRepositories: [repository])
    state.$sessions = Shared(value: [:])
    state.$persistedLayouts = SharedReader(value: TaskLayoutsFile())
    state.sessionsStarted = true
    state.selection = .worktree(worktree.id)
    state.sessionSummaries = ["a", "b"].map {
      SessionSummary(
        harness: .pi, sessionID: $0, createdAt: Date(timeIntervalSince1970: 10), cwd: "/tmp/repo",
        title: "Title \($0)", messageCount: 1, lastActivity: Date(timeIntervalSince1970: 10))
    }
    state.taskSessions = [active: [key("a")], settled: [key("b")], shell: []]
    state.taskSnapshots = [tabs(active, on: 1), tabs(shell, on: 3)]
    state.$sessions.withLock { sidecar in
      sidecar[key("b")] = SessionSidecarEntry(settledAt: Date(timeIntervalSince1970: 15))
    }
    state.reconcileSessionItems(now: Date(timeIntervalSince1970: 20))
    state.recomputeSessionsSidebarStructureIfChanged()

    #expect(CommandPaletteFeature.settleItems(from: state).isEmpty, "no row selected")

    state.sessionSelection = .task(active)
    let settleItems = CommandPaletteFeature.settleItems(from: state)
    #expect(settleItems.map(\.kind) == [.settleSelectedTask])
    #expect(settleItems.first?.title == "Settle Task: Title a")
    #expect(settleItems.first?.id == "task.settle-selected")
    #expect(settleItems.first?.appShortcut?.id == AppShortcuts.settleSessionAndAdvance.id)
    #expect(settleItems.allSatisfy { $0.isGlobal && !$0.isRootAction })
    #expect(CommandPaletteFeature.commandPaletteItems(from: state).contains { $0.kind == .settleSelectedTask })

    state.sessionSelection = .task(settled)
    let unsettleItems = CommandPaletteFeature.settleItems(from: state)
    #expect(unsettleItems.map(\.kind) == [.unsettleSelectedTask])
    #expect(unsettleItems.first?.title == "Unsettle Task: Title b")
    #expect(unsettleItems.first?.appShortcut?.id == AppShortcuts.unsettleSession.id)

    state.sessionSelection = .task(shell)
    #expect(CommandPaletteFeature.settleItems(from: state).isEmpty, "shell-only task has no session")
  }

  /// Settled tasks are offered newest-settled first, cut to ten; a task with
  /// a tab open is active and never offered.
  @Test func commandPaletteItems_resumeTaskListsRecentlySettledTasksNewestFirst() {
    let worktree = makeWorktree(id: "/tmp/repo", name: "repo", repoRoot: "/tmp/repo")
    let repository = makeRepository(rootPath: "/tmp/repo", name: "Repo", worktrees: [worktree])
    func task(_ number: Int) -> LayoutID {
      LayoutID(task: UUID(uuidString: String(format: "00000000-0000-0000-0000-0000000000%02X", number))!)
    }
    func key(_ number: Int) -> SessionKey { SessionKey(harness: .pi, sessionID: "s\(number)") }
    var state = RepositoriesFeature.State(reconciledRepositories: [repository])
    state.$sessions = Shared(value: [:])
    state.$persistedLayouts = SharedReader(value: TaskLayoutsFile())
    state.sessionsStarted = true
    state.selection = .worktree(worktree.id)
    let numbers = Array(1...12)
    state.sessionSummaries = numbers.map {
      SessionSummary(
        harness: .pi, sessionID: "s\($0)", createdAt: Date(timeIntervalSince1970: 10), cwd: "/tmp/repo",
        title: "Title \($0)", messageCount: 1, lastActivity: Date(timeIntervalSince1970: 10))
    }
    state.taskSessions = Dictionary(uniqueKeysWithValues: numbers.map { (task($0), [key($0)]) })
    // Task n settled at n seconds; task 12 is still open and not settled.
    state.$sessions.withLock { sidecar in
      for number in numbers where number != 12 {
        sidecar[key(number)] = SessionSidecarEntry(settledAt: Date(timeIntervalSince1970: TimeInterval(number)))
      }
    }
    state.reconcileSessionItems(now: Date(timeIntervalSince1970: 20))

    let now = Date(timeIntervalSince1970: 11 + 3600)
    let all = CommandPaletteFeature.resumeTaskItems(from: state, now: now)
    let items = Array(all.dropFirst())
    #expect(items.map(\.kind) == (2...11).reversed().map { .resumeTask(.task(task($0))) }, "newest first, ten at most")
    #expect(items.first?.title == "Resume Task: Title 11")
    #expect(items.first?.subtitle == "Settled 1 hr. ago")
    #expect(items.first?.id == "task:\(task(11).persistenceKey).resume")
    #expect(items.allSatisfy { !$0.isGlobal && !$0.isRootAction })
    #expect(
      CommandPaletteFeature.commandPaletteItems(from: state, now: now).map(\.id).filter { $0.hasSuffix(".resume") }
        == items.map(\.id))

    // The root row names the task that settled last and is offered before
    // any typing; it carries no id, the app re-reads the latest when it lands.
    let root = all.first
    #expect(root?.kind == .resumeMostRecentlySettledTask)
    #expect(root?.title == "Resume Recent Task: Title 11")
    #expect(root?.isGlobal == true && root?.isRootAction == false)
    let untyped = CommandPaletteFeature.filterItems(
      items: CommandPaletteFeature.commandPaletteItems(from: state, now: now), query: "", now: now)
    #expect(untyped.contains { $0.kind == .resumeMostRecentlySettledTask })
    #expect(!untyped.contains { $0.kind == .undoSettle }, "settled with no undo window open")
    #expect(
      CommandPaletteFeature.commandPaletteItems(from: state, hasPendingSettleClose: true, now: now)
        .contains { $0.kind == .undoSettle })
    #expect(!untyped.contains { $0.kind.isResumeTask })
  }

  @Test func commandPaletteItems_noRootResumeRowWithoutSettledTasks() {
    let worktree = makeWorktree(id: "/tmp/repo", name: "repo", repoRoot: "/tmp/repo")
    let repository = makeRepository(rootPath: "/tmp/repo", name: "Repo", worktrees: [worktree])
    var state = RepositoriesFeature.State(reconciledRepositories: [repository])
    state.$sessions = Shared(value: [:])
    state.$persistedLayouts = SharedReader(value: TaskLayoutsFile())
    state.sessionsStarted = true
    state.selection = .worktree(worktree.id)
    #expect(CommandPaletteFeature.resumeTaskItems(from: state, now: .now).isEmpty)
  }

  /// ⌘P lists running tasks in sidebar order, then settled ones by when
  /// they settled, newest first, however old the session is. A session no
  /// task lists counts; the selected row is flagged so Enter moves off it.
  @Test func taskSearchItems_activeInSidebarOrderThenSettledBySettledAt() {
    let worktree = makeWorktree(id: "/tmp/repo", name: "repo", repoRoot: "/tmp/repo")
    let repository = makeRepository(rootPath: "/tmp/repo", name: "Repo", worktrees: [worktree])
    let (running, old, fresh) = (
      LayoutID(task: UUID(uuidString: "00000000-0000-0000-0000-0000000000B1")!),
      LayoutID(task: UUID(uuidString: "00000000-0000-0000-0000-0000000000B2")!),
      LayoutID(task: UUID(uuidString: "00000000-0000-0000-0000-0000000000B3")!)
    )
    func key(_ id: String) -> SessionKey { SessionKey(harness: .pi, sessionID: id) }
    let surface = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    var state = RepositoriesFeature.State(reconciledRepositories: [repository])
    state.$sessions = Shared(value: [:])
    state.$persistedLayouts = SharedReader(value: TaskLayoutsFile())
    state.sessionsStarted = true
    state.selection = .worktree(worktree.id)
    // "old" was created last but settled first; "fresh" the other way round;
    // "loose" belongs to no task and settled in between.
    let created: [(String, TimeInterval)] = [("run", 10), ("old", 300), ("fresh", 100), ("loose", 200)]
    state.sessionSummaries = created.map {
      SessionSummary(
        harness: .pi, sessionID: $0.0, createdAt: Date(timeIntervalSince1970: $0.1), cwd: "/tmp/repo/sub",
        title: "Title \($0.0)", messageCount: 1, lastActivity: Date(timeIntervalSince1970: $0.1))
    }
    state.taskSessions = [running: [key("run")], old: [key("old")], fresh: [key("fresh")]]
    state.taskSnapshots = [
      TaskLiveSnapshot(
        title: "repo", cwd: "/tmp/repo/sub", createdAt: nil,
        location: SessionLocation(
          layoutID: running, directoryID: worktree.id, tabID: TabID(rawValue: surface), surfaceID: surface))
    ]
    state.$sessions.withLock { sidecar in
      sidecar[key("old")] = SessionSidecarEntry(settledAt: Date(timeIntervalSince1970: 1000))
      sidecar[key("loose")] = SessionSidecarEntry(settledAt: Date(timeIntervalSince1970: 2000))
      sidecar[key("fresh")] = SessionSidecarEntry(settledAt: Date(timeIntervalSince1970: 3000))
    }
    state.reconcileSessionItems(now: Date(timeIntervalSince1970: 4000))
    state.recomputeSessionsSidebarStructureIfChanged()
    state.sessionSelection = .task(running)

    let now = Date(timeIntervalSince1970: 3000 + 3600)
    let items = CommandPaletteFeature.taskSearchItems(from: state, now: now)
    #expect(
      items.map(\.kind) == [
        .selectTask(.task(running)), .resumeTask(.task(fresh)), .resumeTask(.implicit(key("loose"))),
        .resumeTask(.task(old)),
      ])
    #expect(items.map(\.priorityTier) == [0, 1, 2, 3], "sidebar order, then settle order, kept with no query")
    #expect(items.map(\.isCurrentWorktree) == [true, false, false, false])
    #expect(items[0].title == "Title run")
    #expect(items[0].subtitle == "Repo · sub · Pi", "a task in a subdirectory still names its repository")
    #expect(items[1].subtitle == "Repo · sub · Pi · Settled 1 hr. ago")
    let byRepo = CommandPaletteFeature.taskSearchRows(items: items, query: "Repo", recencyByID: [:], now: now)
    #expect(byRepo.map(\.kind).contains(.selectTask(.task(running))))
    #expect(byRepo.map(\.kind).contains(.resumeTask(.task(fresh))))
    #expect(items[1].id == "task:\(fresh.persistenceKey).resume")
    #expect(
      CommandPaletteFeature.items(in: .taskSearch, from: state, now: now).map(\.kind)
        == items.map(\.kind) + [.worktreeSelect(worktree.id)])
  }

  /// A worktree named after its branch, in a directory named otherwise: the
  /// task's subtitle names the repository, the worktree and the directory,
  /// each once, so any of them finds it. A cwd outside the roster names
  /// only its directory.
  @Test func taskSearchItems_nameTheOwningRepositoryAndWorktree() {
    let main = makeWorktree(id: "/tmp/acme", name: "acme", repoRoot: "/tmp/acme")
    let branch = makeWorktree(
      id: "/tmp/acme-wt/fix-1", name: "feat/login", repoRoot: "/tmp/acme", workingDirectory: "/tmp/acme-wt/fix-1")
    let repository = makeRepository(rootPath: "/tmp/acme", name: "Acme", worktrees: [main, branch])
    func key(_ id: String) -> SessionKey { SessionKey(harness: .pi, sessionID: id) }
    var state = RepositoriesFeature.State(reconciledRepositories: [repository])
    state.$sessions = Shared(value: [:])
    state.$persistedLayouts = SharedReader(value: TaskLayoutsFile())
    state.sessionsStarted = true
    state.selection = .worktree(main.id)
    let summaries: [(String, String)] = [
      ("on-branch", "/tmp/acme-wt/fix-1/Sources"), ("on-main", "/tmp/acme"), ("elsewhere", "/tmp/other/thing"),
    ]
    state.sessionSummaries = summaries.map {
      SessionSummary(
        harness: .pi, sessionID: $0.0, createdAt: .distantPast, cwd: $0.1, title: "Fix \($0.0)", messageCount: 1,
        lastActivity: .distantPast)
    }
    state.$sessions.withLock { sidecar in
      sidecar[key("on-branch")] = SessionSidecarEntry(settledAt: Date(timeIntervalSince1970: 3000))
      sidecar[key("on-main")] = SessionSidecarEntry(settledAt: Date(timeIntervalSince1970: 2000))
      sidecar[key("elsewhere")] = SessionSidecarEntry(settledAt: Date(timeIntervalSince1970: -4000))
    }
    state.reconcileSessionItems(now: Date(timeIntervalSince1970: 4000))
    state.recomputeSessionsSidebarStructureIfChanged()

    let now = Date(timeIntervalSince1970: 3000 + 3600)
    let items = CommandPaletteFeature.taskSearchItems(from: state, now: now)
    #expect(
      items.map(\.subtitle) == [
        "Acme · feat/login · Sources · Pi · Settled 1 hr. ago",
        "Acme · acme · Pi · Settled 1 hr. ago",
        "thing · Pi · Settled 2 hr. ago",
      ])
    let found = CommandPaletteFeature.taskSearchRows(items: items, query: "login", recencyByID: [:], now: now)
    #expect(found.map(\.kind) == [.resumeTask(.implicit(key("on-branch")))])
  }

  /// With a query, active matches stay above settled ones whatever the match
  /// quality; worktrees follow when their name matches; `w:` lists worktrees
  /// alone. With no query, worktrees are not shown.
  @Test func taskSearchRows_groupsActiveThenSettledThenWorktrees() {
    func key(_ id: String) -> SessionKey { SessionKey(harness: .pi, sessionID: id) }
    func active(_ id: String, _ title: String, tier: Int) -> CommandPaletteItem {
      CommandPaletteItem(
        id: "task:\(id).select", title: title, subtitle: "repo · Pi", kind: .selectTask(.implicit(key(id))),
        priorityTier: tier)
    }
    func settled(_ id: String, _ title: String, tier: Int) -> CommandPaletteItem {
      CommandPaletteItem(
        id: "task:\(id).resume", title: title, subtitle: "repo · Pi · Settled 1 hr. ago",
        kind: .resumeTask(.implicit(key(id))), priorityTier: tier)
    }
    let worktree = CommandPaletteItem(
      id: "worktree.fix", title: "fix-login", subtitle: "Repo", kind: .worktreeSelect(Worktree.ID("/tmp/fix")),
      priorityTier: 0)
    let other = CommandPaletteItem(
      id: "worktree.other", title: "docs", subtitle: "Repo", kind: .worktreeSelect(Worktree.ID("/tmp/docs")),
      priorityTier: 1)
    let items = [
      active("a1", "Refactor parser", tier: 0), active("a2", "Fix tests", tier: 1),
      settled("s1", "Fix login bug", tier: 2), settled("s2", "Write docs", tier: 3),
      worktree, other,
    ]
    func rows(_ query: String) -> [String] {
      CommandPaletteFeature.filterItems(items: items, query: query, mode: .taskSearch).map(\.id)
    }

    #expect(rows("") == ["task:a1.select", "task:a2.select", "task:s1.resume", "task:s2.resume"])
    // The settled "Fix login bug" is the better hit for "fix", still below the active "Fix tests".
    #expect(rows("fix") == ["task:a2.select", "task:s1.resume", "worktree.fix"])
    #expect(rows("fix login") == ["task:s1.resume", "worktree.fix"])
    #expect(rows("w:") == ["worktree.fix", "worktree.other"])
    #expect(rows("W: doc") == ["worktree.other"])
    #expect(rows("zzz").isEmpty)
  }

  /// ⌘P lists the 30 newest settled tasks untyped, but a query reaches
  /// every settled task, however old.
  @Test func taskSearch_queryReachesSettledBeyondUntypedLimit() {
    let worktree = makeWorktree(id: "/tmp/repo", name: "repo", repoRoot: "/tmp/repo")
    let repository = makeRepository(rootPath: "/tmp/repo", name: "Repo", worktrees: [worktree])
    func task(_ number: Int) -> LayoutID {
      LayoutID(task: UUID(uuidString: String(format: "00000000-0000-0000-0000-0000000000%02X", number))!)
    }
    func key(_ number: Int) -> SessionKey { SessionKey(harness: .pi, sessionID: "s\(number)") }
    var state = RepositoriesFeature.State(reconciledRepositories: [repository])
    state.$sessions = Shared(value: [:])
    state.$persistedLayouts = SharedReader(value: TaskLayoutsFile())
    state.sessionsStarted = true
    let numbers = Array(1...35)
    state.sessionSummaries = numbers.map {
      SessionSummary(
        harness: .pi, sessionID: "s\($0)", createdAt: Date(timeIntervalSince1970: 10), cwd: "/tmp/repo",
        title: $0 == 1 ? "Ancient zebra migration" : "Title \($0)", messageCount: 1,
        lastActivity: Date(timeIntervalSince1970: 10))
    }
    state.taskSessions = Dictionary(uniqueKeysWithValues: numbers.map { (task($0), [key($0)]) })
    state.$sessions.withLock { sidecar in
      for number in numbers {
        sidecar[key(number)] = SessionSidecarEntry(settledAt: Date(timeIntervalSince1970: TimeInterval(number)))
      }
    }
    state.reconcileSessionItems(now: Date(timeIntervalSince1970: 100))

    let now = Date(timeIntervalSince1970: 3600)
    let items = CommandPaletteFeature.items(in: .taskSearch, from: state, now: now)
    let untyped = CommandPaletteFeature.filterItems(items: items, query: "", mode: .taskSearch, now: now)
    #expect(untyped.filter(\.kind.isResumeTask).count == CommandPaletteFeature.taskSearchSettledLimit)
    #expect(!untyped.contains { $0.kind == .resumeTask(.task(task(1))) }, "oldest is past the untyped cut")

    let hit = CommandPaletteFeature.filterItems(items: items, query: "zebra", mode: .taskSearch, now: now)
    #expect(hit.first?.kind == .resumeTask(.task(task(1))))
  }

  @Test func commandPaletteItems_includesRenameBranchOnlyForSelectedWorktree() {
    let rootPath = "/tmp/repo-rename"
    let main = makeWorktree(id: "\(rootPath)/main", name: "main", repoRoot: rootPath)
    let feature = makeWorktree(
      id: "\(rootPath)/feature",
      name: "feature/old",
      repoRoot: rootPath
    )
    let other = makeWorktree(
      id: "\(rootPath)/other",
      name: "other",
      repoRoot: rootPath
    )
    let repository = makeRepository(
      rootPath: rootPath,
      name: "Repo",
      worktrees: [main, feature, other]
    )
    var state = RepositoriesFeature.State(reconciledRepositories: [repository])
    state.selection = .worktree(feature.id)

    let items = CommandPaletteFeature.commandPaletteItems(from: state)
    let renameItems = items.filter {
      if case .renameBranch = $0.kind { return true }
      return false
    }
    #expect(renameItems.count == 1)
    #expect(renameItems.first?.id == "worktree.\(feature.id).rename-branch")
    #expect(renameItems.first?.title == "Rename Branch")
    #expect(renameItems.first?.subtitle == "Repo · feature/old")
  }

  @Test func commandPaletteItems_omitsRenameBranchForDetachedHeadSelection() {
    let rootPath = "/tmp/repo-rename-detached"
    let main = makeWorktree(id: rootPath, name: "main", repoRoot: rootPath)
    let detached = Worktree(
      id: WorktreeID("\(rootPath)/dt"),
      name: "dt",
      detail: "dt",
      workingDirectory: URL(fileURLWithPath: "\(rootPath)/dt"),
      repositoryRootURL: URL(fileURLWithPath: rootPath),
      isAttached: false
    )
    let repository = makeRepository(rootPath: rootPath, name: "Repo", worktrees: [main, detached])
    var state = RepositoriesFeature.State(reconciledRepositories: [repository])
    state.selection = .worktree(detached.id)

    let items = CommandPaletteFeature.commandPaletteItems(from: state)
    #expect(
      items.contains {
        if case .renameBranch = $0.kind { return true }
        return false
      } == false
    )
  }

  @Test func commandPaletteItems_includesRenameBranchForMainWorktreeSelection() {
    let rootPath = "/tmp/repo-rename-main"
    // The main worktree is identified by `workingDirectory == repositoryRootURL`,
    // so the row must live at the repo root for `isMainWorktree` to be true.
    let main = makeWorktree(id: rootPath, name: "main", repoRoot: rootPath)
    let repository = makeRepository(rootPath: rootPath, name: "Repo", worktrees: [main])
    var state = RepositoriesFeature.State(reconciledRepositories: [repository])
    state.selection = .worktree(main.id)

    let items = CommandPaletteFeature.commandPaletteItems(from: state)
    #expect(
      items.contains {
        if case .renameBranch = $0.kind { return true }
        return false
      }
    )
  }

  @Test func commandPaletteItems_customizeAppearanceForNonMainWorktreeOffersRowAndRepository() {
    let rootPath = "/tmp/repo-customize"
    let main = makeWorktree(id: rootPath, name: "main", repoRoot: rootPath)
    let feature = makeWorktree(
      id: "\(rootPath)/feature",
      name: "feature/new",
      repoRoot: rootPath
    )
    let repository = makeRepository(rootPath: rootPath, name: "Repo", worktrees: [main, feature])
    var state = RepositoriesFeature.State(reconciledRepositories: [repository])
    // The row and section carry custom titles / tints; the palette subtitles
    // must echo what the sidebar shows.
    state.sidebarItems[id: feature.id]?.customTitle = "Cool Branch"
    state.sidebarItems[id: feature.id]?.customTint = .purple
    state.$sidebar.withLock { sidebar in
      var section = sidebar.sections[repository.id] ?? .init()
      section.title = "Pretty Repo"
      section.color = .teal
      sidebar.sections[repository.id] = section
    }
    state.selection = .worktree(feature.id)

    let items = CommandPaletteFeature.commandPaletteItems(from: state)
    let worktreeCustomize = items.first {
      if case .customizeWorktreeAppearance = $0.kind { return true }
      return false
    }
    #expect(worktreeCustomize?.id == "worktree.\(feature.id).customize-appearance")
    #expect(worktreeCustomize?.title == "Customize Appearance")
    #expect(worktreeCustomize?.subtitle == "Cool Branch")
    #expect(worktreeCustomize?.subtitleTint == .purple)
    // A worktree selection also offers repository-level customization.
    let repositoryCustomize = items.first {
      if case .customizeRepositoryAppearance = $0.kind { return true }
      return false
    }
    #expect(repositoryCustomize?.id == "repository.\(repository.id).customize-appearance")
    #expect(repositoryCustomize?.title == "Customize Repository Appearance")
    #expect(repositoryCustomize?.subtitle == "Pretty Repo")
    #expect(repositoryCustomize?.subtitleTint == .teal)
  }

  @Test func commandPaletteItems_customizeAppearanceForMainWorktreeTargetsRepositoryOnly() {
    let rootPath = "/tmp/repo-customize-main"
    // Main worktree lives at the repo root (`workingDirectory == repositoryRootURL`).
    let main = makeWorktree(id: rootPath, name: "main", repoRoot: rootPath)
    let repository = makeRepository(rootPath: rootPath, name: "Repo", worktrees: [main])
    var state = RepositoriesFeature.State(reconciledRepositories: [repository])
    state.selection = .worktree(main.id)

    let items = CommandPaletteFeature.commandPaletteItems(from: state)
    let repositoryCustomize = items.first {
      if case .customizeRepositoryAppearance = $0.kind { return true }
      return false
    }
    #expect(repositoryCustomize?.id == "repository.\(repository.id).customize-appearance")
    #expect(repositoryCustomize?.title == "Customize Repository Appearance")
    #expect(repositoryCustomize?.subtitle == "Repo")
    // A main-worktree selection never offers per-row customization.
    #expect(
      items.contains {
        if case .customizeWorktreeAppearance = $0.kind { return true }
        return false
      } == false
    )
  }

  @Test func commandPaletteItems_customizeAppearanceForFolderRowTargetsRowOnly() {
    let folderURL = URL(fileURLWithPath: "/tmp/my-folder")
    let folderID = Repository.folderWorktreeID(for: folderURL)
    let folderRepo = Repository(
      id: RepositoryID(folderURL.path(percentEncoded: false)),
      rootURL: folderURL,
      name: "my-folder",
      worktrees: IdentifiedArray(uniqueElements: [
        Worktree(
          id: folderID,
          name: "my-folder",
          detail: "",
          workingDirectory: folderURL,
          repositoryRootURL: folderURL
        )
      ]),
      isGitRepository: false
    )
    var state = RepositoriesFeature.State(reconciledRepositories: [folderRepo])
    // A folder's custom name / color live on the sidebar section.
    state.$sidebar.withLock { sidebar in
      var section = sidebar.sections[folderRepo.id] ?? .init()
      section.title = "Design Docs"
      section.color = .orange
      sidebar.sections[folderRepo.id] = section
    }
    state.selection = .worktree(folderID)

    let items = CommandPaletteFeature.commandPaletteItems(from: state)
    let customize = items.first {
      if case .customizeWorktreeAppearance = $0.kind { return true }
      return false
    }
    #expect(customize?.id == "worktree.\(folderID).customize-appearance")
    #expect(customize?.title == "Customize Appearance")
    #expect(customize?.subtitle == "Design Docs")
    #expect(customize?.subtitleTint == .orange)
    // Folder repos have no section header, so never a repository-level entry.
    #expect(
      items.contains {
        if case .customizeRepositoryAppearance = $0.kind { return true }
        return false
      } == false
    )
  }

  @Test func commandPaletteItems_customizeAppearanceFolderPrefersRowOverStaleSection() {
    let folderURL = URL(fileURLWithPath: "/tmp/row-folder")
    let folderID = Repository.folderWorktreeID(for: folderURL)
    let folderRepo = Repository(
      id: RepositoryID(folderURL.path(percentEncoded: false)),
      rootURL: folderURL,
      name: "row-folder",
      worktrees: IdentifiedArray(uniqueElements: [
        Worktree(
          id: folderID,
          name: "row-folder",
          detail: "",
          workingDirectory: folderURL,
          repositoryRootURL: folderURL
        )
      ]),
      isGitRepository: false
    )
    var state = RepositoriesFeature.State(reconciledRepositories: [folderRepo])
    // The loaded folder row (and the customization sheet) read the per-row
    // bucket, so it wins over a stale legacy section value.
    state.$sidebar.withLock { sidebar in
      var section = sidebar.sections[folderRepo.id] ?? .init()
      section.title = "Stale"
      section.color = .red
      sidebar.sections[folderRepo.id] = section
    }
    state.sidebarItems[id: folderID]?.customTitle = "Notes"
    state.sidebarItems[id: folderID]?.customTint = .green
    state.selection = .worktree(folderID)

    let items = CommandPaletteFeature.commandPaletteItems(from: state)
    let customize = items.first {
      if case .customizeWorktreeAppearance = $0.kind { return true }
      return false
    }
    #expect(customize?.subtitle == "Notes")
    #expect(customize?.subtitleTint == .green)
  }

  @Test func commandPaletteItems_omitsCustomizeAppearanceWithoutSelection() {
    let rootPath = "/tmp/repo-customize-none"
    let main = makeWorktree(id: rootPath, name: "main", repoRoot: rootPath)
    let repository = makeRepository(rootPath: rootPath, name: "Repo", worktrees: [main])
    let items = CommandPaletteFeature.commandPaletteItems(
      from: RepositoriesFeature.State(reconciledRepositories: [repository])
    )
    #expect(
      items.contains {
        switch $0.kind {
        case .customizeRepositoryAppearance, .customizeWorktreeAppearance: true
        default: false
        }
      } == false
    )
  }

  @Test func commandPaletteItems_omitGhosttyCommandsWithoutSelectedWorktree() {
    let items = CommandPaletteFeature.commandPaletteItems(
      from: RepositoriesFeature.State(),
      ghosttyCommands: [
        GhosttyCommand(
          title: "Focus Split Right",
          description: "",
          action: "goto_split:right",
          actionKey: "goto_split"
        )
      ]
    )

    #expect(
      items.contains {
        if case .ghosttyCommand = $0.kind {
          return true
        }
        return false
      } == false
    )
  }

  @Test func emptyQueryHidesGhosttyCommands() {
    let ghosttyItem = CommandPaletteItem(
      id: "ghostty.goto_split:right|Focus Split Right",
      title: "Focus Split Right",
      subtitle: nil,
      kind: .ghosttyCommand("goto_split:right")
    )
    let prAction = CommandPaletteItem(
      id: "pr.open",
      title: "Open PR on GitHub",
      subtitle: "PR title",
      kind: .openPullRequest("wt-1"),
      priorityTier: 2
    )

    let result = CommandPaletteFeature.filterItems(
      items: [ghosttyItem, prAction],
      query: ""
    )

    #expect(!result.contains { $0.id == ghosttyItem.id })
    #expect(result.contains { $0.id == prAction.id })
  }

  @Test func commandPaletteItems_omitsSubActionsForMainWorktree() {
    let rootPath = "/tmp/repo"
    let main = makeWorktree(
      id: rootPath,
      name: "repo",
      detail: "main",
      repoRoot: rootPath,
      workingDirectory: rootPath
    )
    let repository = makeRepository(rootPath: rootPath, name: "Repo", worktrees: [main])
    let items = CommandPaletteFeature.commandPaletteItems(
      from: RepositoriesFeature.State(reconciledRepositories: [repository])
    )

    #expect(
      items.contains {
        if case .removeWorktree = $0.kind {
          return true
        }
        return false
      } == false
    )
    #expect(
      items.contains {
        if case .archiveWorktree = $0.kind {
          return true
        }
        return false
      } == false
    )
    // The commands palette lists no worktree-navigation rows (that is the ⌘P
    // switcher's job now), only actions.
    #expect(
      items.filter {
        if case .worktreeSelect = $0.kind {
          return true
        }
        return false
      }.count == 0
    )
  }

  @Test func commandPaletteItems_omitsSubActionsForNonMainWorktree() {
    let rootPath = "/tmp/repo"
    let main = makeWorktree(
      id: rootPath,
      name: "repo",
      detail: "main",
      repoRoot: rootPath,
      workingDirectory: rootPath
    )
    let feature = makeWorktree(
      id: "\(rootPath)/wt-feature",
      name: "feature",
      detail: "feature",
      repoRoot: rootPath
    )
    let repository = makeRepository(rootPath: rootPath, name: "Repo", worktrees: [main, feature])
    let items = CommandPaletteFeature.commandPaletteItems(
      from: RepositoriesFeature.State(reconciledRepositories: [repository])
    )

    #expect(
      items.contains {
        if case .removeWorktree = $0.kind {
          return true
        }
        return false
      } == false
    )
    #expect(
      items.contains {
        if case .archiveWorktree = $0.kind {
          return true
        }
        return false
      } == false
    )
  }

  @Test func worktreeSwitcherItems_keepsFullWorktreeName() {
    let rootPath = "/tmp/repo"
    let worktree = makeWorktree(
      id: "\(rootPath)/wt-path",
      name: "khoi/cache",
      detail: "main",
      repoRoot: rootPath
    )
    let repository = makeRepository(rootPath: rootPath, name: "Repo", worktrees: [worktree])
    let items = CommandPaletteFeature.worktreeSwitcherItems(
      from: RepositoriesFeature.State(reconciledRepositories: [repository])
    )
    let selectItem = items.first {
      if case .worktreeSelect(let id) = $0.kind {
        return id == worktree.id
      }
      return false
    }
    // The worktree name is the title verbatim (a `/` in the branch is not truncated).
    #expect(selectItem?.title == "khoi/cache")
    #expect(selectItem?.subtitle == "Repo")
  }

  @Test func worktreeSwitcherItems_respectsRowOrderWithinRepository() {
    let rootPath = "/tmp/repo"
    let main = makeWorktree(
      id: rootPath,
      name: "repo",
      detail: "main",
      repoRoot: rootPath,
      workingDirectory: rootPath
    )
    let pinned = makeWorktree(
      id: "\(rootPath)/wt-pinned",
      name: "pinned",
      detail: "pinned",
      repoRoot: rootPath
    )
    let unpinned = makeWorktree(
      id: "\(rootPath)/wt-unpinned",
      name: "unpinned",
      detail: "unpinned",
      repoRoot: rootPath
    )
    let repository = makeRepository(
      rootPath: rootPath, name: "Repo",
      worktrees: [
        main,
        pinned,
        unpinned,
      ])
    var state = RepositoriesFeature.State(reconciledRepositories: [repository])
    state.$sidebar.withLock { sidebar in
      sidebar.sections[repository.id] = .init(
        buckets: [
          .pinned: .init(items: [pinned.id: .init()]),
          .unpinned: .init(items: [unpinned.id: .init()]),
        ]
      )
    }

    let items = CommandPaletteFeature.worktreeSwitcherItems(from: state)
    let selectIDs = items.compactMap { item in
      if case .worktreeSelect(let id) = item.kind {
        return id
      }
      return nil
    }
    expectNoDifference(selectIDs, [main.id, pinned.id, unpinned.id])
  }

  @Test func worktreeSwitcherItems_respectsRepositoryOrder() {
    let repoAPath = "/tmp/repo-a"
    let repoBPath = "/tmp/repo-b"
    let mainA = makeWorktree(
      id: repoAPath,
      name: "repo-a",
      detail: "main",
      repoRoot: repoAPath,
      workingDirectory: repoAPath
    )
    let mainB = makeWorktree(
      id: repoBPath,
      name: "repo-b",
      detail: "main",
      repoRoot: repoBPath,
      workingDirectory: repoBPath
    )
    let repoA = makeRepository(rootPath: repoAPath, name: "Repo A", worktrees: [mainA])
    let repoB = makeRepository(rootPath: repoBPath, name: "Repo B", worktrees: [mainB])
    var state = RepositoriesFeature.State(reconciledRepositories: [repoA, repoB])
    state.repositoryRoots = [repoB.rootURL, repoA.rootURL]

    let items = CommandPaletteFeature.worktreeSwitcherItems(from: state)
    let selectIDs = items.compactMap { item in
      if case .worktreeSelect(let id) = item.kind {
        return id
      }
      return nil
    }
    expectNoDifference(selectIDs, [mainB.id, mainA.id])
  }

  @Test func showsGlobalItemsWhenQueryEmpty() {
    let openSettings = CommandPaletteItem(
      id: "global.open-settings",
      title: "Open Settings",
      subtitle: nil,
      kind: .openSettings
    )
    let newWorktree = CommandPaletteItem(
      id: "global.new-worktree",
      title: "New Worktree",
      subtitle: nil,
      kind: .newWorktree
    )
    let selectFox = CommandPaletteItem(
      id: "worktree.fox.select",
      title: "Repo / fox",
      subtitle: "main",
      kind: .worktreeSelect("wt-fox")
    )
    let archiveFox = CommandPaletteItem(
      id: "worktree.fox.archive",
      title: "Repo / fox",
      subtitle: "Archive Worktree - main",
      kind: .archiveWorktree("wt-fox", "repo-fox")
    )
    let removeFox = CommandPaletteItem(
      id: "worktree.fox.remove",
      title: "Repo / fox",
      subtitle: "Remove Worktree - main",
      kind: .removeWorktree("wt-fox", "repo-fox")
    )

    expectNoDifference(
      CommandPaletteFeature.filterItems(
        items: [openSettings, newWorktree, selectFox, archiveFox, removeFox],
        query: ""
      ),
      []
    )
  }

  @Test func queryKeepsSelectionWhenEmpty() async {
    var state = CommandPaletteFeature.State()
    state.query = "fox"
    state.selectedIndex = 1
    let store = TestStore(initialState: state) {
      CommandPaletteFeature()
    }

    await store.send(.binding(.set(\.query, ""))) {
      $0.query = ""
      $0.selectedIndex = 1
    }
  }

  @Test func queryRanksByFuzzyScoreAcrossAllItems() {
    let openSettings = CommandPaletteItem(
      id: "global.open-settings",
      title: "Open Settings",
      subtitle: nil,
      kind: .openSettings
    )
    let selectSettings = CommandPaletteItem(
      id: "worktree.settings.select",
      title: "Repo / settings",
      subtitle: "main",
      kind: .worktreeSelect("wt-settings")
    )

    expectNoDifference(
      CommandPaletteFeature.filterItems(items: [selectSettings, openSettings], query: "set"),
      [selectSettings, openSettings]
    )
  }

  @Test func fuzzyRanksPrefixAndShorterLabelFirst() {
    let short = CommandPaletteItem(
      id: "worktree.set.select",
      title: "Set",
      subtitle: nil,
      kind: .worktreeSelect("wt-set")
    )
    let long = CommandPaletteItem(
      id: "worktree.settings.select",
      title: "Settings",
      subtitle: nil,
      kind: .worktreeSelect("wt-settings")
    )

    expectNoDifference(
      CommandPaletteFeature.filterItems(items: [long, short], query: "set"),
      [short, long]
    )
  }

  @Test func fuzzyMatchesSubtitleWhenLabelDoesNot() {
    let item = CommandPaletteItem(
      id: "worktree.fox.select",
      title: "Repo / fox",
      subtitle: "main",
      kind: .worktreeSelect("wt-fox")
    )

    expectNoDifference(
      CommandPaletteFeature.filterItems(items: [item], query: "main"),
      [item]
    )
  }

  @Test func fuzzyMatchesMultiplePieces() {
    let item = CommandPaletteItem(
      id: "worktree.fox.select",
      title: "Repo / fox",
      subtitle: "main",
      kind: .worktreeSelect("wt-fox")
    )

    expectNoDifference(
      CommandPaletteFeature.filterItems(items: [item], query: "repo main"),
      [item]
    )
  }

  @Test func directSubtitleMatchOutranksScatteredTitleMatch() {
    // The worktree-title + repo-subtitle split must not let a scattered fuzzy hit
    // on the worktree name bury a clean direct hit on the repo name. Query "main"
    // scatter-matches the title "mountain-trail" but exactly matches the repo
    // subtitle "main" of the other row — the direct repo hit must win.
    let scatteredTitle = CommandPaletteItem(
      id: "worktree.mountain",
      title: "mountain-trail",
      subtitle: "zzz",
      kind: .worktreeSelect("wt-mountain")
    )
    let directSubtitle = CommandPaletteItem(
      id: "worktree.feature",
      title: "feature-x",
      subtitle: "main",
      kind: .worktreeSelect("wt-feature")
    )

    expectNoDifference(
      CommandPaletteFeature.filterItems(items: [scatteredTitle, directSubtitle], query: "main"),
      [directSubtitle, scatteredTitle]
    )
  }

  @Test func contiguousSubstringOutranksScatteredSubsequence() {
    // A contiguous substring hit is a "direct" match and must beat a scattered
    // subsequence hit, even when the scattered one lands on separators/word
    // starts whose per-character bonuses would otherwise push it ahead.
    let scattered = CommandPaletteItem(
      id: "worktree.scattered",
      title: "a-zzz-b",
      subtitle: nil,
      kind: .worktreeSelect("wt-scattered")
    )
    let substring = CommandPaletteItem(
      id: "worktree.substring",
      title: "xab",
      subtitle: nil,
      kind: .worktreeSelect("wt-substring")
    )

    expectNoDifference(
      CommandPaletteFeature.filterItems(items: [scattered, substring], query: "ab"),
      [substring, scattered]
    )
  }

  @Test func commandPaletteDraftActionRanksFirst() {
    let rootPath = "/tmp/repo"
    let worktree = makeWorktree(id: "\(rootPath)/wt-draft", name: "draft", repoRoot: rootPath)
    let repository = makeRepository(rootPath: rootPath, name: "Repo", worktrees: [worktree])
    var state = RepositoriesFeature.State(reconciledRepositories: [repository])
    state.selection = .worktree(worktree.id)
    state.setWorktreeInfoForTesting(id: worktree.id, pullRequest: makePullRequest(isDraft: true))

    let items = CommandPaletteFeature.commandPaletteItems(from: state)
    let ordered = CommandPaletteFeature.filterItems(items: items, query: "")
    #expect(ordered.first?.title == "Mark PR Ready for Review")
  }

  @Test func commandPaletteFailingActionRanksFirst() {
    let rootPath = "/tmp/repo"
    let worktree = makeWorktree(id: "\(rootPath)/wt-failing", name: "failing", repoRoot: rootPath)
    let repository = makeRepository(rootPath: rootPath, name: "Repo", worktrees: [worktree])
    var state = RepositoriesFeature.State(reconciledRepositories: [repository])
    state.selection = .worktree(worktree.id)
    let failingCheck = ForgePullRequestStatusCheck(
      detailsUrl: "https://example.com/check/1",
      status: "COMPLETED",
      conclusion: "FAILURE",
      state: nil
    )
    state.setWorktreeInfoForTesting(
      id: worktree.id, pullRequest: makePullRequest(checks: [failingCheck])
    )

    let items = CommandPaletteFeature.commandPaletteItems(from: state)
    let ordered = CommandPaletteFeature.filterItems(items: items, query: "")
    #expect(ordered.first?.title == "Copy failing job URL")
  }

  @Test func commandPaletteFailingActionFallsBackToLogsWhenCheckURLMissing() {
    let rootPath = "/tmp/repo"
    let worktree = makeWorktree(id: "\(rootPath)/wt-failing", name: "failing", repoRoot: rootPath)
    let repository = makeRepository(rootPath: rootPath, name: "Repo", worktrees: [worktree])
    var state = RepositoriesFeature.State(reconciledRepositories: [repository])
    state.selection = .worktree(worktree.id)
    let failingCheck = ForgePullRequestStatusCheck(
      status: "COMPLETED",
      conclusion: "FAILURE",
      state: nil
    )
    state.setWorktreeInfoForTesting(
      id: worktree.id, pullRequest: makePullRequest(checks: [failingCheck])
    )

    let items = CommandPaletteFeature.commandPaletteItems(from: state)
    let ordered = CommandPaletteFeature.filterItems(items: items, query: "")
    #expect(ordered.first?.title == "Copy CI Failure Logs")
  }

  @Test func commandPaletteMergeActionRanksFirstWhenMergeable() {
    let rootPath = "/tmp/repo"
    let worktree = makeWorktree(id: "\(rootPath)/wt-merge", name: "merge", repoRoot: rootPath)
    let repository = makeRepository(rootPath: rootPath, name: "Repo", worktrees: [worktree])
    var state = RepositoriesFeature.State(reconciledRepositories: [repository])
    state.selection = .worktree(worktree.id)
    state.setWorktreeInfoForTesting(
      id: worktree.id,
      pullRequest: makePullRequest(mergeable: "MERGEABLE", mergeStateStatus: "CLEAN")
    )

    let items = CommandPaletteFeature.commandPaletteItems(from: state)
    let ordered = CommandPaletteFeature.filterItems(items: items, query: "")
    #expect(ordered.first?.title == "Merge PR")
  }

  @Test func commandPaletteShowsCloseActionForOpenPullRequest() {
    let rootPath = "/tmp/repo"
    let worktree = makeWorktree(id: "\(rootPath)/wt-close", name: "close", repoRoot: rootPath)
    let repository = makeRepository(rootPath: rootPath, name: "Repo", worktrees: [worktree])
    var state = RepositoriesFeature.State(reconciledRepositories: [repository])
    state.selection = .worktree(worktree.id)
    state.setWorktreeInfoForTesting(id: worktree.id, pullRequest: makePullRequest(state: .open))

    let items = CommandPaletteFeature.commandPaletteItems(from: state)
    let closeItem = items.first(where: { $0.title == "Close PR" })
    #expect(closeItem != nil)
    #expect(closeItem?.subtitle == "PR")
    if case .some(.closePullRequest(let closeWorktreeID)) = closeItem?.kind {
      #expect(closeWorktreeID == worktree.id)
    } else {
      Issue.record("Expected close pull request command palette action")
    }
  }

  @Test func commandPaletteDoesNotShowCloseActionForMergedPullRequest() {
    let rootPath = "/tmp/repo"
    let worktree = makeWorktree(id: "\(rootPath)/wt-merged", name: "merged", repoRoot: rootPath)
    let repository = makeRepository(rootPath: rootPath, name: "Repo", worktrees: [worktree])
    var state = RepositoriesFeature.State(reconciledRepositories: [repository])
    state.selection = .worktree(worktree.id)
    state.setWorktreeInfoForTesting(id: worktree.id, pullRequest: makePullRequest(state: .merged))

    let items = CommandPaletteFeature.commandPaletteItems(from: state)
    #expect(!items.contains(where: { $0.title == "Close PR" }))
  }

  @Test func commandPaletteDoesNotShowMergeActionWhenBlocked() {
    let rootPath = "/tmp/repo"
    let worktree = makeWorktree(id: "\(rootPath)/wt-blocked", name: "blocked", repoRoot: rootPath)
    let repository = makeRepository(rootPath: rootPath, name: "Repo", worktrees: [worktree])
    var state = RepositoriesFeature.State(reconciledRepositories: [repository])
    state.selection = .worktree(worktree.id)
    let failingCheck = ForgePullRequestStatusCheck(status: "COMPLETED", conclusion: "FAILURE", state: nil)
    state.setWorktreeInfoForTesting(
      id: worktree.id,
      pullRequest: makePullRequest(mergeable: "MERGEABLE", checks: [failingCheck])
    )

    let items = CommandPaletteFeature.commandPaletteItems(from: state)
    #expect(!items.contains(where: { $0.title == "Merge PR" }))
  }

  @Test func commandPaletteShowsMergeActionWhileMergeabilityIsChecking() {
    let rootPath = "/tmp/repo"
    let worktree = makeWorktree(id: "\(rootPath)/wt-checking", name: "checking", repoRoot: rootPath)
    let repository = makeRepository(rootPath: rootPath, name: "Repo", worktrees: [worktree])
    var state = RepositoriesFeature.State(reconciledRepositories: [repository])
    state.selection = .worktree(worktree.id)
    state.setWorktreeInfoForTesting(
      id: worktree.id,
      pullRequest: makePullRequest(mergeable: "UNKNOWN", mergeStateStatus: "BLOCKED")
    )

    let items = CommandPaletteFeature.commandPaletteItems(from: state)
    #expect(items.contains(where: { $0.title == "Merge PR" }))
  }

  @Test func recencyBreaksFuzzyTiesWithinGroup() {
    let now = Date(timeIntervalSince1970: 1_000_000)
    let recent = CommandPaletteItem(
      id: "global.recent",
      title: "Open",
      subtitle: nil,
      kind: .openRepository
    )
    let older = CommandPaletteItem(
      id: "global.older",
      title: "Open",
      subtitle: nil,
      kind: .openSettings
    )
    let recency: [CommandPaletteItem.ID: TimeInterval] = [
      recent.id: now.timeIntervalSince1970 - 1 * 86_400,
      older.id: now.timeIntervalSince1970 - 10 * 86_400,
    ]

    expectNoDifference(
      CommandPaletteFeature.filterItems(
        items: [older, recent],
        query: "open",
        recencyByID: recency,
        now: now
      ),
      [recent, older]
    )
  }

  @Test func supacodeItemsBeatGhosttyItemsWhenScoresTie() {
    let supacodeItem = CommandPaletteItem(
      id: "global.open-settings",
      title: "Open Settings",
      subtitle: nil,
      kind: .openSettings
    )
    let ghosttyItem = CommandPaletteItem(
      id: "ghostty.open-settings|Open Settings",
      title: "Open Settings",
      subtitle: nil,
      kind: .ghosttyCommand("open_settings"),
      priorityTier: CommandPaletteItem.defaultPriorityTier + 100
    )

    expectNoDifference(
      CommandPaletteFeature.filterItems(
        items: [ghosttyItem, supacodeItem],
        query: "open settings"
      ),
      [supacodeItem, ghosttyItem]
    )
  }

  // MARK: - Unified Ranking Tests

  @Test func worktreeOutranksGlobalWhenBetterMatch() {
    let checkForUpdates = CommandPaletteItem(
      id: "global.check-for-updates",
      title: "Check for Updates",
      subtitle: nil,
      kind: .checkForUpdates
    )
    let worktreeFox = CommandPaletteItem(
      id: "worktree.fox.select",
      title: "Repo / fox",
      subtitle: nil,
      kind: .worktreeSelect("wt-fox")
    )

    expectNoDifference(
      CommandPaletteFeature.filterItems(items: [checkForUpdates, worktreeFox], query: "fox"),
      [worktreeFox]
    )
  }

  @Test func worktreeExactPrefixOutranksGlobalSubstringMatch() {
    let openSettings = CommandPaletteItem(
      id: "global.open-settings",
      title: "Open Settings",
      subtitle: nil,
      kind: .openSettings
    )
    let worktreeOpen = CommandPaletteItem(
      id: "worktree.open.select",
      title: "open",
      subtitle: nil,
      kind: .worktreeSelect("wt-open")
    )

    let result = CommandPaletteFeature.filterItems(
      items: [openSettings, worktreeOpen],
      query: "open"
    )
    #expect(result.first?.id == worktreeOpen.id)
  }

  @Test func globalAndWorktreeItemsInterleavedByScore() {
    let openRepo = CommandPaletteItem(
      id: "global.open-repository",
      title: "Open Repository",
      subtitle: nil,
      kind: .openRepository
    )
    let worktreeRepo = CommandPaletteItem(
      id: "worktree.repo.select",
      title: "repo",
      subtitle: nil,
      kind: .worktreeSelect("wt-repo")
    )
    let refreshWorktrees = CommandPaletteItem(
      id: "global.refresh-worktrees",
      title: "Refresh Worktrees",
      subtitle: nil,
      kind: .refreshWorktrees
    )

    let result = CommandPaletteFeature.filterItems(
      items: [openRepo, worktreeRepo, refreshWorktrees],
      query: "repo"
    )

    #expect(result.contains { $0.id == worktreeRepo.id })
    #expect(result.contains { $0.id == openRepo.id })
    #expect(!result.contains { $0.id == refreshWorktrees.id })
  }

  @Test func nonMatchingItemsExcludedRegardlessOfType() {
    let checkForUpdates = CommandPaletteItem(
      id: "global.check-for-updates",
      title: "Check for Updates",
      subtitle: nil,
      kind: .checkForUpdates
    )
    let worktreeFox = CommandPaletteItem(
      id: "worktree.fox.select",
      title: "Repo / fox",
      subtitle: nil,
      kind: .worktreeSelect("wt-fox")
    )

    expectNoDifference(
      CommandPaletteFeature.filterItems(items: [checkForUpdates, worktreeFox], query: "zzz"),
      []
    )
  }

  @Test func multipleWorktreesCanAppearBeforeGlobalItems() {
    let openSettings = CommandPaletteItem(
      id: "global.open-settings",
      title: "Open Settings",
      subtitle: nil,
      kind: .openSettings
    )
    let worktreeAlpha = CommandPaletteItem(
      id: "worktree.alpha.select",
      title: "set",
      subtitle: nil,
      kind: .worktreeSelect("wt-alpha")
    )
    let worktreeBeta = CommandPaletteItem(
      id: "worktree.beta.select",
      title: "sett",
      subtitle: nil,
      kind: .worktreeSelect("wt-beta")
    )

    let result = CommandPaletteFeature.filterItems(
      items: [openSettings, worktreeAlpha, worktreeBeta],
      query: "set"
    )

    #expect(result.count == 3)
    #expect(result[0].id == worktreeAlpha.id)
    #expect(result[1].id == worktreeBeta.id)
  }

  @Test func priorityTierBreaksTiesAcrossItemTypes() {
    let prAction = CommandPaletteItem(
      id: "pr.merge",
      title: "Merge PR",
      subtitle: "Ready",
      kind: .mergePullRequest("wt-1"),
      priorityTier: 0
    )
    let worktreeMerge = CommandPaletteItem(
      id: "worktree.merge.select",
      title: "Merge",
      subtitle: nil,
      kind: .worktreeSelect("wt-merge")
    )

    let result = CommandPaletteFeature.filterItems(
      items: [worktreeMerge, prAction],
      query: "merge"
    )

    #expect(result.count == 2)
    let prIndex = result.firstIndex { $0.id == prAction.id }!
    let wtIndex = result.firstIndex { $0.id == worktreeMerge.id }!
    #expect(wtIndex < prIndex)
  }

  @Test func recencyBreaksTiesAcrossItemTypes() {
    let now = Date(timeIntervalSince1970: 1_000_000)
    let globalItem = CommandPaletteItem(
      id: "global.open-settings",
      title: "Open Settings",
      subtitle: nil,
      kind: .openSettings
    )
    let worktreeItem = CommandPaletteItem(
      id: "worktree.settings.select",
      title: "Repo / settings",
      subtitle: nil,
      kind: .worktreeSelect("wt-settings")
    )
    let recency: [CommandPaletteItem.ID: TimeInterval] = [
      worktreeItem.id: now.timeIntervalSince1970 - 1 * 86_400,
      globalItem.id: now.timeIntervalSince1970 - 20 * 86_400,
    ]

    let result = CommandPaletteFeature.filterItems(
      items: [globalItem, worktreeItem],
      query: "settings",
      recencyByID: recency,
      now: now
    )

    #expect(result.first?.id == worktreeItem.id)
  }

  @Test func worktreeWithLabelMatchOutranksGlobalWithDescriptionMatch() {
    let globalItem = CommandPaletteItem(
      id: "global.pr.open",
      title: "Open PR on GitHub",
      subtitle: "deploy-fixes",
      kind: .openPullRequest("wt-1")
    )
    let worktreeItem = CommandPaletteItem(
      id: "worktree.deploy.select",
      title: "Repo / deploy-fixes",
      subtitle: nil,
      kind: .worktreeSelect("wt-deploy")
    )

    let result = CommandPaletteFeature.filterItems(
      items: [globalItem, worktreeItem],
      query: "deploy"
    )

    #expect(result.first?.id == worktreeItem.id)
  }

  @Test func shorterWorktreeLabelWinsOverLongerGlobalLabel() {
    let globalItem = CommandPaletteItem(
      id: "global.new-worktree",
      title: "New Worktree",
      subtitle: nil,
      kind: .newWorktree
    )
    let worktreeItem = CommandPaletteItem(
      id: "worktree.new.select",
      title: "new",
      subtitle: nil,
      kind: .worktreeSelect("wt-new")
    )

    let result = CommandPaletteFeature.filterItems(
      items: [globalItem, worktreeItem],
      query: "new"
    )

    #expect(result.first?.id == worktreeItem.id)
  }

  @Test func emptyQueryStillHidesRootActionsAndWorktrees() {
    let checkForUpdates = CommandPaletteItem(
      id: "global.check-for-updates",
      title: "Check for Updates",
      subtitle: nil,
      kind: .checkForUpdates
    )
    let worktreeFox = CommandPaletteItem(
      id: "worktree.fox.select",
      title: "Repo / fox",
      subtitle: nil,
      kind: .worktreeSelect("wt-fox")
    )
    let prAction = CommandPaletteItem(
      id: "pr.open",
      title: "Open PR on GitHub",
      subtitle: "PR title",
      kind: .openPullRequest("wt-1"),
      priorityTier: 2
    )

    let result = CommandPaletteFeature.filterItems(
      items: [checkForUpdates, worktreeFox, prAction],
      query: ""
    )

    #expect(!result.contains { $0.id == checkForUpdates.id })
    #expect(!result.contains { $0.id == worktreeFox.id })
    #expect(result.contains { $0.id == prAction.id })
  }

  @Test func whitespaceOnlyQueryTreatedAsEmpty() {
    let checkForUpdates = CommandPaletteItem(
      id: "global.check-for-updates",
      title: "Check for Updates",
      subtitle: nil,
      kind: .checkForUpdates
    )
    let worktreeFox = CommandPaletteItem(
      id: "worktree.fox.select",
      title: "Repo / fox",
      subtitle: nil,
      kind: .worktreeSelect("wt-fox")
    )

    let emptyResult = CommandPaletteFeature.filterItems(
      items: [checkForUpdates, worktreeFox],
      query: ""
    )
    let whitespaceResult = CommandPaletteFeature.filterItems(
      items: [checkForUpdates, worktreeFox],
      query: "   "
    )

    expectNoDifference(emptyResult, whitespaceResult)
  }

  @Test func inputOrderDoesNotAffectScoreBasedRanking() {
    let globalItem = CommandPaletteItem(
      id: "global.open-settings",
      title: "Open Settings",
      subtitle: nil,
      kind: .openSettings
    )
    let worktreeItem = CommandPaletteItem(
      id: "worktree.open.select",
      title: "open",
      subtitle: nil,
      kind: .worktreeSelect("wt-open")
    )

    let resultAB = CommandPaletteFeature.filterItems(
      items: [globalItem, worktreeItem],
      query: "open"
    )
    let resultBA = CommandPaletteFeature.filterItems(
      items: [worktreeItem, globalItem],
      query: "open"
    )

    #expect(resultAB.first?.id == resultBA.first?.id)
  }

  @Test func activateDispatchesDelegateAndUpdatesRecency() async {
    var state = CommandPaletteFeature.State()
    state.isPresented = true
    state.query = "bear"
    state.selectedIndex = 1
    let item = CommandPaletteItem(
      id: "global.open-repository",
      title: "Open Repository",
      subtitle: nil,
      kind: .openRepository
    )
    let homePath = BrowsePath.directoryURL(of: "~/")
    let store = TestStore(initialState: state) {
      CommandPaletteFeature()
    } withDependencies: {
      $0.fileSystemBrowseClient.listDirectory = { _ in [] }
    }
    let now = Date(timeIntervalSince1970: 1_234_567)
    store.dependencies.date = .constant(now)

    await store.send(.activateItem(item)) {
      $0.recencyByItemID[item.id] = now.timeIntervalSince1970
    }
    await store.receive(.enterBrowseMode(basePath: nil)) {
      $0.mode = .browse
      $0.query = ""
      $0.selectedIndex = nil
    }
    await store.receive(.browsePathQueryChanged("~/")) {
      $0.browse.setPathQuery("~/")
      $0.browse.isLoading = true
    }
    await store.receive(.browseDirectoryLoaded(directory: homePath, entries: [])) {
      $0.browse.isLoading = false
      $0.browse.loadedDirectory = homePath
    }
  }

  @Test func activateGhosttyCommandDispatchesDelegate() async {
    let now = Date(timeIntervalSince1970: 7_654_321)
    let item = CommandPaletteItem(
      id: "ghostty.goto_split:right|Focus Split Right",
      title: "Focus Split Right",
      subtitle: nil,
      kind: .ghosttyCommand("goto_split:right")
    )
    var state = CommandPaletteFeature.State()
    state.isPresented = true
    let store = TestStore(initialState: state) {
      CommandPaletteFeature()
    }
    store.dependencies.date = .constant(now)

    await store.send(.activateItem(item)) {
      $0.isPresented = false
      $0.query = ""
      $0.selectedIndex = nil
      $0.recencyByItemID[item.id] = now.timeIntervalSince1970
    }
    await store.receive(.delegate(.ghosttyCommand("goto_split:right")))
  }

  @Test func activateMergeTaskDispatchesDelegate() async {
    let now = Date(timeIntervalSince1970: 7_654_322)
    let source = LayoutID(task: UUID(uuidString: "00000000-0000-0000-0000-0000000000B1")!)
    let target = LayoutID(task: UUID(uuidString: "00000000-0000-0000-0000-0000000000B2")!)
    let item = CommandPaletteItem(
      id: "task.\(target.persistenceKey).merge-into",
      title: "Merge Task into: Other",
      subtitle: nil,
      kind: .mergeTask(source, into: target)
    )
    var state = CommandPaletteFeature.State()
    state.isPresented = true
    state.query = "merge"
    state.selectedIndex = 0
    let store = TestStore(initialState: state) {
      CommandPaletteFeature()
    }
    store.dependencies.date = .constant(now)

    await store.send(.activateItem(item)) {
      $0.isPresented = false
      $0.query = ""
      $0.selectedIndex = nil
      $0.recencyByItemID[item.id] = now.timeIntervalSince1970
    }
    await store.receive(.delegate(.mergeTask(source, into: target)))
  }

  @Test func activateDetachFocusedTabDispatchesDelegate() async {
    let now = Date(timeIntervalSince1970: 7_654_323)
    let item = CommandPaletteItem(
      id: "task.detach-focused-tab",
      title: "Detach Tab into New Task",
      subtitle: nil,
      kind: .detachFocusedTab
    )
    var state = CommandPaletteFeature.State()
    state.isPresented = true
    state.query = "detach"
    state.selectedIndex = 0
    let store = TestStore(initialState: state) {
      CommandPaletteFeature()
    }
    store.dependencies.date = .constant(now)

    await store.send(.activateItem(item)) {
      $0.isPresented = false
      $0.query = ""
      $0.selectedIndex = nil
      $0.recencyByItemID[item.id] = now.timeIntervalSince1970
    }
    await store.receive(.delegate(.detachFocusedTab))
  }

  @Test func updateSelection_usesDefaultIndexWhenNoSelection() async {
    let store = TestStore(initialState: CommandPaletteFeature.State()) {
      CommandPaletteFeature()
    }

    // The project switcher hands a defaultIndex of 1 to skip its own
    // current-project row; with no prior selection the cursor lands there.
    await store.send(.updateSelection(itemsCount: 3, defaultIndex: 1)) {
      $0.selectedIndex = 1
    }
  }

  @Test func updateSelection_clampsDefaultIndexToLastRow() async {
    let store = TestStore(initialState: CommandPaletteFeature.State()) {
      CommandPaletteFeature()
    }

    // A defaultIndex past the end (e.g. a stale switcher list shrank to one
    // row) clamps to the last valid index rather than overrunning.
    await store.send(.updateSelection(itemsCount: 1, defaultIndex: 1)) {
      $0.selectedIndex = 0
    }
  }

  @Test func updateSelection_keepsExistingSelectionOverDefault() async {
    var state = CommandPaletteFeature.State()
    state.selectedIndex = 0
    let store = TestStore(initialState: state) {
      CommandPaletteFeature()
    }

    // An in-bounds existing selection wins; defaultIndex only seeds a nil
    // selection so arrow-key navigation isn't yanked back on every refresh.
    await store.send(.updateSelection(itemsCount: 3, defaultIndex: 1))
  }

  @Test func resetSelection_usesDefaultIndex() async {
    var state = CommandPaletteFeature.State()
    state.selectedIndex = 2
    let store = TestStore(initialState: state) {
      CommandPaletteFeature()
    }

    // resetSelection (fired on query change) snaps straight to defaultIndex.
    await store.send(.resetSelection(itemsCount: 3, defaultIndex: 1)) {
      $0.selectedIndex = 1
    }
  }

  // MARK: - Script items.

  @Test func commandPaletteItems_includesRunItemsForConfiguredScripts() {
    let rootPath = "/tmp/repo"
    let worktree = makeWorktree(id: rootPath, name: "repo", repoRoot: rootPath)
    let repository = makeRepository(rootPath: rootPath, name: "Repo", worktrees: [worktree])
    var state = RepositoriesFeature.State(reconciledRepositories: [repository])
    state.selection = .worktree(worktree.id)

    let runDef = ScriptDefinition(kind: .run, command: "npm run dev")
    let testDef = ScriptDefinition(kind: .test, command: "npm test")

    let items = CommandPaletteFeature.commandPaletteItems(
      from: state,
      scripts: [runDef, testDef]
    )

    let runItem = items.first { $0.id == "script.\(runDef.id).run" }
    let testItem = items.first { $0.id == "script.\(testDef.id).run" }
    #expect(runItem?.title == "Run: Run")
    #expect(testItem?.title == "Run: Test")
  }

  @Test func commandPaletteItems_showsStopForRunningScripts() {
    let rootPath = "/tmp/repo"
    let worktree = makeWorktree(id: rootPath, name: "repo", repoRoot: rootPath)
    let repository = makeRepository(rootPath: rootPath, name: "Repo", worktrees: [worktree])
    var state = RepositoriesFeature.State(reconciledRepositories: [repository])
    state.selection = .worktree(worktree.id)

    let definition = ScriptDefinition(kind: .run, command: "npm run dev")

    let items = CommandPaletteFeature.commandPaletteItems(
      from: state,
      scripts: [definition],
      runningScriptIDs: [definition.id]
    )

    let stopItem = items.first { $0.id == "script.\(definition.id).stop" }
    #expect(stopItem?.title == "Stop: Run")
    #expect(stopItem?.priorityTier == 0)
    // No run item should exist for a running script.
    let runItem = items.first { $0.id == "script.\(definition.id).run" }
    #expect(runItem == nil)
  }

  @Test func commandPaletteItems_surfacesEmptyCommandScriptsAsConfigure() {
    let rootPath = "/tmp/repo"
    let worktree = makeWorktree(id: rootPath, name: "repo", repoRoot: rootPath)
    let repository = makeRepository(rootPath: rootPath, name: "Repo", worktrees: [worktree])
    var state = RepositoriesFeature.State(reconciledRepositories: [repository])
    state.selection = .worktree(worktree.id)

    let emptyDef = ScriptDefinition(kind: .run, command: "  ")
    let validDef = ScriptDefinition(kind: .test, command: "npm test")

    let items = CommandPaletteFeature.commandPaletteItems(
      from: state,
      scripts: [emptyDef, validDef]
    )

    let emptyItem = items.first { $0.id == "script.\(emptyDef.id).run" }
    #expect(emptyItem != nil)
    #expect(emptyItem?.title.hasPrefix("Configure:") == true)
    #expect(items.contains { $0.id == "script.\(validDef.id).run" })
  }

  @Test func commandPaletteItems_excludesScriptsWithoutSelectedWorktree() {
    let definition = ScriptDefinition(kind: .run, command: "npm run dev")
    let items = CommandPaletteFeature.commandPaletteItems(
      from: RepositoriesFeature.State(),
      scripts: [definition]
    )

    #expect(items.contains { $0.id == "script.\(definition.id).run" } == false)
  }

  @Test func recencyRetentionIDs_includesScriptIDs() {
    let definition = ScriptDefinition(kind: .run, command: "npm run dev")
    let ids = CommandPaletteFeature.recencyRetentionIDs(
      from: [],
      scripts: [definition]
    )

    #expect(ids.contains("script.\(definition.id).run"))
    #expect(ids.contains("script.\(definition.id).stop"))
  }

  @Test func worktreeSwitcherItems_emptyWhenNoWorktrees() {
    let items = CommandPaletteFeature.worktreeSwitcherItems(from: RepositoriesFeature.State())
    #expect(items.isEmpty)
  }

  @Test func worktreeSwitcherItems_sortsByMRUThenSidebarOrderAndMarksCurrent() {
    let wtA = makeWorktree(id: "/tmp/repo-a/wt", name: "wt", repoRoot: "/tmp/repo-a")
    let wtB = makeWorktree(id: "/tmp/repo-b/wt", name: "wt", repoRoot: "/tmp/repo-b")
    let wtC = makeWorktree(id: "/tmp/repo-c/wt", name: "wt", repoRoot: "/tmp/repo-c")
    let repoA = makeRepository(rootPath: "/tmp/repo-a", name: "Alpha", worktrees: [wtA])
    let repoB = makeRepository(rootPath: "/tmp/repo-b", name: "Bravo", worktrees: [wtB])
    let repoC = makeRepository(rootPath: "/tmp/repo-c", name: "Charlie", worktrees: [wtC])
    var state = RepositoriesFeature.State(reconciledRepositories: [repoA, repoB, repoC])

    // MRU = [wtA, wtC] after select C then select A. The current worktree
    // (wtA, the MRU head) is rendered first but flagged isCurrentWorktree so
    // the overlay skips it for the default selection.
    state.setSingleWorktreeSelection(wtC.id)
    state.setSingleWorktreeSelection(wtA.id)

    let items = CommandPaletteFeature.worktreeSwitcherItems(from: state)

    // MRU head (A), then prior MRU (C), then the worktree never visited (B),
    // which trails in sidebar order.
    #expect(
      items.map(\.id) == [
        "worktree.\(wtA.id).select",
        "worktree.\(wtC.id).select",
        "worktree.\(wtB.id).select",
      ])
    // priorityTier mirrors visible order so an empty-query prioritizeItems()
    // pass preserves the MRU ranking even though item-level recency is empty.
    #expect(items.map(\.priorityTier) == [0, 1, 2])
    // Only the current worktree (A) carries the skip-for-default flag.
    #expect(items.map(\.isCurrentWorktree) == [true, false, false])
  }

  @Test func worktreeSwitcherItems_listsEveryWorktreeAcrossRepos() {
    // The whole point of the rework: multi-worktree repos surface every
    // worktree, not a single per-repo entry. wt1/wt2 share repoA.
    let wt1 = makeWorktree(id: "/tmp/repo-a/wt-1", name: "feature/one", repoRoot: "/tmp/repo-a")
    let wt2 = makeWorktree(id: "/tmp/repo-a/wt-2", name: "feature/two", repoRoot: "/tmp/repo-a")
    let wt3 = makeWorktree(id: "/tmp/repo-b/wt", name: "main", repoRoot: "/tmp/repo-b")
    let repoA = makeRepository(rootPath: "/tmp/repo-a", name: "Alpha", worktrees: [wt1, wt2])
    let repoB = makeRepository(rootPath: "/tmp/repo-b", name: "Bravo", worktrees: [wt3])
    let state = RepositoriesFeature.State(reconciledRepositories: [repoA, repoB])

    let items = CommandPaletteFeature.worktreeSwitcherItems(from: state)

    #expect(
      Set(items.map(\.id)) == [
        "worktree.\(wt1.id).select",
        "worktree.\(wt2.id).select",
        "worktree.\(wt3.id).select",
      ])
  }

  @Test func worktreeSwitcherItems_titleIsWorktreeWithRepoSubtitle() {
    let wtFeat = makeWorktree(id: "/tmp/repo/feat", name: "feature/x", repoRoot: "/tmp/repo")
    let repo = makeRepository(rootPath: "/tmp/repo", name: "Repo", worktrees: [wtFeat])
    let state = RepositoriesFeature.State(reconciledRepositories: [repo])

    let items = CommandPaletteFeature.worktreeSwitcherItems(from: state)
    // Worktree name is the prominent title; repo is the secondary subtitle so
    // the two read as a hierarchy. The fuzzy scorer matches both, so a query
    // still hits either the worktree name or the project name.
    #expect(items.first?.title == "feature/x")
    #expect(items.first?.subtitle == "Repo")
  }

  @Test func items_dispatchByMode() {
    let wtMain = makeWorktree(id: "/tmp/repo/main", name: "main", repoRoot: "/tmp/repo")
    let wtOther = makeWorktree(id: "/tmp/other/wt", name: "wt", repoRoot: "/tmp/other")
    let repo = makeRepository(rootPath: "/tmp/repo", name: "Repo", worktrees: [wtMain])
    let other = makeRepository(rootPath: "/tmp/other", name: "Other", worktrees: [wtOther])
    var state = RepositoriesFeature.State(reconciledRepositories: [repo, other])
    // wtOther is current; wtMain is the previous worktree the switcher surfaces.
    state.setSingleWorktreeSelection(wtMain.id)
    state.setSingleWorktreeSelection(wtOther.id)

    let commands = CommandPaletteFeature.items(in: .commands, from: state)
    let switcher = CommandPaletteFeature.items(in: .worktreeSwitcher, from: state)

    // .commands surfaces actions only; worktree navigation moved to the switcher.
    #expect(commands.contains { $0.id.hasPrefix("global.") })
    #expect(commands.contains { $0.id == "worktree.\(wtMain.id).select" } == false)

    // .worktreeSwitcher is worktree-only, MRU-ordered. The current worktree
    // (wtOther) leads, flagged so the overlay skips it for the default
    // selection; the prior worktree (wtMain) follows.
    #expect(switcher.allSatisfy { $0.id.hasPrefix("worktree.") && $0.id.hasSuffix(".select") })
    #expect(
      switcher == [
        CommandPaletteItem(
          id: "worktree.\(wtOther.id).select",
          title: "wt",
          subtitle: "Other",
          kind: .worktreeSelect(wtOther.id),
          priorityTier: 0,
          isCurrentWorktree: true,
          worktreeStyle: .init(icon: .pullRequest(.branch, checkBadge: nil))
        ),
        CommandPaletteItem(
          id: "worktree.\(wtMain.id).select",
          title: "main",
          subtitle: "Repo",
          kind: .worktreeSelect(wtMain.id),
          priorityTier: 1,
          worktreeStyle: .init(icon: .pullRequest(.branch, checkBadge: nil))
        ),
      ])
  }

  @Test func commandPaletteItems_omitsWorktreeSelectRows() {
    let worktree = makeWorktree(id: "/tmp/repo/wt", name: "feature", repoRoot: "/tmp/repo")
    let repo = makeRepository(rootPath: "/tmp/repo", name: "Repo", worktrees: [worktree])
    let items = CommandPaletteFeature.commandPaletteItems(
      from: RepositoriesFeature.State(reconciledRepositories: [repo])
    )
    // The ⌘⇧P command palette lists actions only; worktree navigation is the switcher's job.
    #expect(
      items.contains {
        if case .worktreeSelect = $0.kind { return true }
        return false
      } == false
    )
  }

  @Test func directSubtitleMatchBeatsScatteredTitleWhenTitleAlsoMatches() {
    // "main" scatter-matches "mountain-*" (m-a-i-n as a subsequence). The row whose
    // repo subtitle is exactly "main" must outrank the row that only scatter-matches
    // its title: a clean repo hit beats a fuzzy worktree hit even when both titles match.
    let subtitleHit = CommandPaletteItem(
      id: "worktree.x.select", title: "mountain-xyz", subtitle: "main", kind: .worktreeSelect("x")
    )
    let titleScatterOnly = CommandPaletteItem(
      id: "worktree.y.select", title: "mountain-abc", subtitle: "other", kind: .worktreeSelect("y")
    )
    let result = CommandPaletteFeature.filterItems(items: [titleScatterOnly, subtitleHit], query: "main")
    #expect(result.map(\.id) == ["worktree.x.select", "worktree.y.select"])
  }

  @Test func directSubstringBeatsScatteredMatchOnLongTarget() {
    // A direct substring hit outranks a scattered subsequence hit even when the
    // scattered hit is on a very long title, whose in-tier score is clamped so it
    // cannot bleed past the higher direct tier.
    let longScatter = CommandPaletteItem(
      id: "worktree.long.select",
      title: "abazzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzc",
      subtitle: nil,
      kind: .worktreeSelect("long")
    )
    let directShort = CommandPaletteItem(
      id: "worktree.short.select", title: "xabc", subtitle: nil, kind: .worktreeSelect("short")
    )
    let result = CommandPaletteFeature.filterItems(items: [longScatter, directShort], query: "abc")
    #expect(result.first?.id == "worktree.short.select")
  }

  @Test func filterItems_worktreeSwitcherEmptyQueryListsAllWorktrees() {
    let current = CommandPaletteItem(
      id: "worktree.a.select", title: "a", subtitle: "R", kind: .worktreeSelect("a"),
      priorityTier: 0, isCurrentWorktree: true
    )
    let prev = CommandPaletteItem(
      id: "worktree.b.select", title: "b", subtitle: "R", kind: .worktreeSelect("b"), priorityTier: 1
    )
    // The switcher lists every worktree (including the current one) with an empty
    // query, in priorityTier (MRU) order, unlike the commands palette which hides them.
    let result = CommandPaletteFeature.filterItems(items: [current, prev], query: "", mode: .worktreeSwitcher)
    #expect(result.map(\.id) == ["worktree.a.select", "worktree.b.select"])
  }

  @Test func defaultSelectionIndex_skipsCurrentWorktreeOnEmptyQuery() {
    let current = CommandPaletteItem(
      id: "worktree.a.select", title: "a", subtitle: "R", kind: .worktreeSelect("a"),
      priorityTier: 0, isCurrentWorktree: true
    )
    let prev = CommandPaletteItem(
      id: "worktree.b.select", title: "b", subtitle: "R", kind: .worktreeSelect("b"), priorityTier: 1
    )
    // Empty query + current worktree at index 0 lands on the previous worktree (1).
    #expect(CommandPaletteFeature.defaultSelectionIndex(rows: [current, prev], query: "") == 1)
  }

  @Test func defaultSelectionIndex_topRowWhenQueryNonEmptyOrHeadNotCurrent() {
    let current = CommandPaletteItem(
      id: "worktree.a.select", title: "a", subtitle: "R", kind: .worktreeSelect("a"),
      priorityTier: 0, isCurrentWorktree: true
    )
    let prev = CommandPaletteItem(
      id: "worktree.b.select", title: "b", subtitle: "R", kind: .worktreeSelect("b"), priorityTier: 1
    )
    // Once the user types, the top fuzzy match wins even if it is the current worktree.
    #expect(CommandPaletteFeature.defaultSelectionIndex(rows: [current, prev], query: "a") == 0)
    // A lone current row still selects index 0 (nothing else to jump to).
    #expect(CommandPaletteFeature.defaultSelectionIndex(rows: [current], query: "") == 0)
    // When the head isn't the current worktree, don't skip it.
    #expect(CommandPaletteFeature.defaultSelectionIndex(rows: [prev, current], query: "") == 0)
  }

  @Test func togglePresentInMode_sameModeWhilePresentedDismisses() async {
    let store = TestStore(
      initialState: CommandPaletteFeature.State(
        isPresented: true, mode: .worktreeSwitcher, query: "feat", selectedIndex: 2
      )
    ) {
      CommandPaletteFeature()
    }
    // Re-pressing the shortcut that opened the palette closes it, and the dismiss
    // delegate hands focus back to the terminal.
    await store.send(.togglePresentInMode(.worktreeSwitcher))
    await store.receive(\.setPresented) {
      $0.isPresented = false
      $0.mode = .commands
      $0.query = ""
      $0.selectedIndex = nil
    }
    await store.receive(\.delegate.dismissedWithoutSelection)
  }

  @Test func togglePresentInMode_switchingModeWhilePresentedResets() async {
    let store = TestStore(
      initialState: CommandPaletteFeature.State(
        isPresented: true, mode: .commands, query: "x", selectedIndex: 3
      )
    ) {
      CommandPaletteFeature()
    }
    // Switching mode while open clears the query and selection and swaps the surface.
    // No dismiss delegate: the panel stays key, so the terminal must not steal focus.
    await store.send(.togglePresentInMode(.worktreeSwitcher)) {
      $0.mode = .worktreeSwitcher
      $0.query = ""
      $0.selectedIndex = nil
    }
  }

  @Test func togglePresentInMode_userKeystrokeSequence() async {
    let store = TestStore(initialState: CommandPaletteFeature.State()) {
      CommandPaletteFeature()
    }
    // ⌘P opens the worktree switcher.
    await store.send(.togglePresentInMode(.worktreeSwitcher)) {
      $0.isPresented = true
      $0.mode = .worktreeSwitcher
    }
    // ⌘⇧P switches to the command palette without closing.
    await store.send(.togglePresentInMode(.commands)) {
      $0.mode = .commands
    }
    // ⌘⇧P again closes it.
    await store.send(.togglePresentInMode(.commands))
    await store.receive(\.setPresented) {
      $0.isPresented = false
    }
    await store.receive(\.delegate.dismissedWithoutSelection)
    // ⌘P reopens the worktree switcher.
    await store.send(.togglePresentInMode(.worktreeSwitcher)) {
      $0.isPresented = true
      $0.mode = .worktreeSwitcher
    }
    // ⌘P again closes it.
    await store.send(.togglePresentInMode(.worktreeSwitcher))
    await store.receive(\.setPresented) {
      $0.isPresented = false
      $0.mode = .commands
    }
    await store.receive(\.delegate.dismissedWithoutSelection)
  }

  @Test func worktreeSwitcherItems_appliesRepoColorWorktreeTintAndHost() {
    let worktree = makeWorktree(id: "/tmp/repo/wt", name: "feature", repoRoot: "/tmp/repo")
    let repo = makeRepository(rootPath: "/tmp/repo", name: "Repo", worktrees: [worktree])
    var state = RepositoriesFeature.State(reconciledRepositories: [repo])
    // Repo color lives on the sidebar section; the per-worktree tint and host on the row.
    state.$sidebar.withLock { sidebar in
      var section = sidebar.sections[repo.id] ?? .init()
      section.color = .blue
      sidebar.sections[repo.id] = section
    }
    state.sidebarItems[id: worktree.id]?.customTint = .red
    let host = RemoteHost(alias: "beacon")
    state.sidebarItems[id: worktree.id]?.host = host

    let item = CommandPaletteFeature.worktreeSwitcherItems(from: state).first
    #expect(item?.title == "feature")
    #expect(item?.subtitle == "Repo")
    // Worktree name takes its own tint; the repo subtitle takes the repo color.
    #expect(item?.worktreeStyle?.titleTint == .red)
    #expect(item?.worktreeStyle?.repoTint == .blue)
    #expect(item?.worktreeStyle?.hostInfo == host.displayAuthority)
    // A git worktree with no linked pull request shows the branch glyph, no badge.
    #expect(item?.worktreeStyle?.icon == .pullRequest(.branch, checkBadge: nil))
  }

  @Test func worktreeSwitcherItems_folderUsesCustomNameAndColorNoSubtitle() {
    let folderURL = URL(fileURLWithPath: "/tmp/my-folder")
    let folderID = Repository.folderWorktreeID(for: folderURL)
    let folderRepo = Repository(
      id: RepositoryID(folderURL.path(percentEncoded: false)),
      rootURL: folderURL,
      name: "my-folder",
      worktrees: IdentifiedArray(uniqueElements: [
        Worktree(id: folderID, name: "my-folder", detail: "", workingDirectory: folderURL, repositoryRootURL: folderURL)
      ]),
      isGitRepository: false
    )
    var state = RepositoriesFeature.State(reconciledRepositories: [folderRepo])
    // Only a legacy section value is set here; with no per-row title it still
    // surfaces as the folder's name and tint.
    state.$sidebar.withLock { sidebar in
      var section = sidebar.sections[folderRepo.id] ?? .init()
      section.title = "Design Docs"
      section.color = .teal
      sidebar.sections[folderRepo.id] = section
    }

    let item = CommandPaletteFeature.worktreeSwitcherItems(from: state).first
    // A folder shows its custom name as the title (tinted with the folder color) and
    // carries no repo subtitle, so the name never doubles up.
    #expect(item?.title == "Design Docs")
    #expect(item?.subtitle == nil)
    #expect(item?.worktreeStyle?.titleTint == .teal)
    #expect(item?.worktreeStyle?.repoTint == nil)
    #expect(item?.worktreeStyle?.icon == .folder)
  }

  @Test func worktreeSwitcherItems_folderRowTitleWinsOverStaleSection() {
    let folderURL = URL(fileURLWithPath: "/tmp/flip-folder")
    let folderID = Repository.folderWorktreeID(for: folderURL)
    let folderRepo = Repository(
      id: RepositoryID(folderURL.path(percentEncoded: false)),
      rootURL: folderURL,
      name: "flip-folder",
      worktrees: IdentifiedArray(uniqueElements: [
        Worktree(
          id: folderID, name: "flip-folder", detail: "", workingDirectory: folderURL, repositoryRootURL: folderURL)
      ]),
      isGitRepository: false
    )
    var state = RepositoriesFeature.State(reconciledRepositories: [folderRepo])
    // The loaded folder row reads the per-row title, so it must win over a
    // stale section value left behind by a git-to-folder kind flip.
    state.$sidebar.withLock { sidebar in
      var section = sidebar.sections[folderRepo.id] ?? .init()
      section.title = "Stale Section"
      sidebar.sections[folderRepo.id] = section
    }
    state.sidebarItems[id: folderID]?.customTitle = "Live Row"

    let item = CommandPaletteFeature.worktreeSwitcherItems(from: state).first
    // Guard that this stays on the folder branch, where the precedence lives.
    #expect(item?.worktreeStyle?.icon == .folder)
    #expect(item?.title == "Live Row")
  }

  @Test func worktreeSwitcherItems_iconMissingWinsOverPullRequest() {
    let worktree = makeWorktree(id: "/tmp/repo/wt", name: "feature", repoRoot: "/tmp/repo")
    let repo = makeRepository(rootPath: "/tmp/repo", name: "Repo", worktrees: [worktree])
    var state = RepositoriesFeature.State(reconciledRepositories: [repo])
    state.sidebarItems[id: worktree.id]?.isMissing = true
    state.sidebarItems[id: worktree.id]?.pullRequest = makePullRequest(state: .open)

    let item = CommandPaletteFeature.worktreeSwitcherItems(from: state).first
    // A missing working directory wins over the pull-request glyph.
    #expect(item?.worktreeStyle?.icon == .missing)
  }

  @Test func worktreeSwitcherItems_iconIgnoresStalePullRequestOffBranch() {
    let worktree = makeWorktree(id: "/tmp/repo/wt", name: "feature", repoRoot: "/tmp/repo")
    let repo = makeRepository(rootPath: "/tmp/repo", name: "Repo", worktrees: [worktree])
    var state = RepositoriesFeature.State(reconciledRepositories: [repo])
    // The row moved to a branch that no longer matches the PR head ("feature").
    state.sidebarItems[id: worktree.id]?.branchName = "moved-off"
    let failingCheck = ForgePullRequestStatusCheck(
      detailsUrl: "https://example.com/check/1",
      status: "COMPLETED",
      conclusion: "FAILURE",
      state: nil
    )
    state.sidebarItems[id: worktree.id]?.pullRequest = makePullRequest(state: .open, checks: [failingCheck])

    let item = CommandPaletteFeature.worktreeSwitcherItems(from: state).first
    // A stale PR (head branch != row branch) collapses to the branch glyph and drops the badge.
    #expect(item?.worktreeStyle?.icon == .pullRequest(.branch, checkBadge: nil))
  }

  @Test func worktreeSwitcherItems_iconBadgesPassingAndInProgressChecks() {
    let worktree = makeWorktree(id: "/tmp/repo/wt", name: "feature", repoRoot: "/tmp/repo")
    let repo = makeRepository(rootPath: "/tmp/repo", name: "Repo", worktrees: [worktree])

    var passingState = RepositoriesFeature.State(reconciledRepositories: [repo])
    passingState.sidebarItems[id: worktree.id]?.pullRequest = makePullRequest(
      state: .open,
      checks: [ForgePullRequestStatusCheck(status: "COMPLETED", conclusion: "SUCCESS", state: nil)]
    )
    #expect(
      CommandPaletteFeature.worktreeSwitcherItems(from: passingState).first?.worktreeStyle?.icon
        == .pullRequest(.open, checkBadge: .passing))

    var inProgressState = RepositoriesFeature.State(reconciledRepositories: [repo])
    inProgressState.sidebarItems[id: worktree.id]?.pullRequest = makePullRequest(
      state: .open,
      checks: [ForgePullRequestStatusCheck(status: "IN_PROGRESS", conclusion: nil, state: nil)]
    )
    #expect(
      CommandPaletteFeature.worktreeSwitcherItems(from: inProgressState).first?.worktreeStyle?.icon
        == .pullRequest(.open, checkBadge: .inProgress))
  }

  @Test func worktreeSwitcherItems_iconReflectsPullRequestState() {
    let worktree = makeWorktree(id: "/tmp/repo/wt", name: "feature", repoRoot: "/tmp/repo")
    let repo = makeRepository(rootPath: "/tmp/repo", name: "Repo", worktrees: [worktree])
    var state = RepositoriesFeature.State(reconciledRepositories: [repo])
    state.sidebarItems[id: worktree.id]?.pullRequest = makePullRequest(state: .open)

    let item = CommandPaletteFeature.worktreeSwitcherItems(from: state).first
    // An open pull request with no checks lifts the branch glyph to the open-PR
    // variant and carries no check badge.
    #expect(item?.worktreeStyle?.icon == .pullRequest(.open, checkBadge: nil))
  }

  @Test func worktreeSwitcherItems_iconBadgesFailingChecks() {
    let worktree = makeWorktree(id: "/tmp/repo/wt", name: "feature", repoRoot: "/tmp/repo")
    let repo = makeRepository(rootPath: "/tmp/repo", name: "Repo", worktrees: [worktree])
    var state = RepositoriesFeature.State(reconciledRepositories: [repo])
    let failingCheck = ForgePullRequestStatusCheck(
      detailsUrl: "https://example.com/check/1",
      status: "COMPLETED",
      conclusion: "FAILURE",
      state: nil
    )
    state.sidebarItems[id: worktree.id]?.pullRequest = makePullRequest(
      state: .open,
      checks: [failingCheck]
    )

    let item = CommandPaletteFeature.worktreeSwitcherItems(from: state).first
    // A failing check surfaces the red check badge over the open-PR glyph.
    #expect(item?.worktreeStyle?.icon == .pullRequest(.open, checkBadge: .failing))
  }

  @Test func togglePresentInMode_whenClosedOpensInThatMode() async {
    let store = TestStore(initialState: CommandPaletteFeature.State()) {
      CommandPaletteFeature()
    }

    await store.send(.togglePresentInMode(.worktreeSwitcher)) {
      $0.isPresented = true
      $0.mode = .worktreeSwitcher
    }
  }

  @Test func togglePresentInMode_whenClosedInTheSameModeStillOpens() async {
    // Every dismiss resets the mode to `.commands`, so a closed palette usually already
    // sits in the mode being asked for. Closed must always open, never toggle off.
    let store = TestStore(initialState: CommandPaletteFeature.State(mode: .commands)) {
      CommandPaletteFeature()
    }

    await store.send(.togglePresentInMode(.commands)) {
      $0.isPresented = true
    }
  }

  @Test func setPresented_falseFromPresentedEmitsDismissedDelegate() async {
    let store = TestStore(
      initialState: CommandPaletteFeature.State(isPresented: true, mode: .worktreeSwitcher)
    ) {
      CommandPaletteFeature()
    }

    await store.send(.setPresented(false)) {
      $0.isPresented = false
      $0.mode = .commands
    }
    await store.receive(\.delegate.dismissedWithoutSelection)
  }

  @Test func setPresented_falseFromNotPresentedDoesNotEmitDelegate() async {
    let store = TestStore(initialState: CommandPaletteFeature.State()) {
      CommandPaletteFeature()
    }
    await store.send(.setPresented(false))
  }

  @Test func activateItem_doesNotEmitDismissedDelegate() async {
    let store = TestStore(initialState: CommandPaletteFeature.State(isPresented: true)) {
      CommandPaletteFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
    }

    let item = CommandPaletteItem(
      id: "global.open-settings",
      title: "Open Settings",
      subtitle: nil,
      kind: .openSettings
    )
    await store.send(.activateItem(item)) {
      $0.isPresented = false
      $0.recencyByItemID[item.id] = 0
    }
    // The activation delegate carries the focus — no dismissal echo.
    await store.receive(\.delegate.openSettings)
  }

  // MARK: - Browse path helpers

  @Test func browsePathSplitsDirectoryAndLeaf() {
    #expect(BrowsePath.directoryText(of: "/tmp/code/sup") == "/tmp/code/")
    #expect(BrowsePath.leaf(of: "/tmp/code/sup") == "sup")
    #expect(BrowsePath.directoryText(of: "/tmp/code/") == "/tmp/code/")
    #expect(BrowsePath.leaf(of: "/tmp/code/") == "")
    // No separator at all: treat the text as a leaf typed against the home directory.
    #expect(BrowsePath.directoryText(of: "code") == "~/")
    #expect(BrowsePath.leaf(of: "code") == "code")
  }

  @Test func browsePathDescendingKeepsPathStyle() {
    #expect(BrowsePath.descending(into: "/tmp/code/app", from: "/tmp/code/ap") == "/tmp/code/app/")
    let home = FileManager.default.homeDirectoryForCurrentUser.path(percentEncoded: false)
    let nested = home.hasSuffix("/") ? home + "code" : home + "/code"
    #expect(BrowsePath.descending(into: nested, from: "~/co") == "~/code/")
  }

  @Test func browsePathParentClearsLeafBeforeChangingDirectory() {
    #expect(BrowsePath.parent(of: "/tmp/code/sup") == "/tmp/code/")
    #expect(BrowsePath.parent(of: "/tmp/code/") == "/tmp/")
    #expect(BrowsePath.parent(of: "/") == nil)
  }

  // MARK: - Browse mode

  @Test func enterBrowseModeSetsPathQueryAndLoadsDirectory() async {
    let testPath = URL(fileURLWithPath: "/tmp/test")
    let entries = [
      DirectoryEntry(name: "project-a", fullPath: "/tmp/test/project-a", isGitRepo: true),
      DirectoryEntry(name: "docs", fullPath: "/tmp/test/docs", isGitRepo: false),
      DirectoryEntry(name: ".hidden", fullPath: "/tmp/test/.hidden", isGitRepo: false),
    ]
    let store = TestStore(initialState: CommandPaletteFeature.State()) {
      CommandPaletteFeature()
    } withDependencies: {
      $0.fileSystemBrowseClient.listDirectory = { _ in entries }
    }

    await store.send(.enterBrowseMode(basePath: testPath)) {
      $0.isPresented = true
      $0.mode = .browse
    }
    await store.receive(.browsePathQueryChanged("/tmp/test/")) {
      $0.browse.setPathQuery("/tmp/test/")
      $0.browse.isLoading = true
    }
    await store.receive(.browseDirectoryLoaded(directory: testPath, entries: entries)) {
      $0.browse.isLoading = false
      $0.browse.loadedDirectory = testPath
      $0.browse.entries = entries
      // Hidden directories stay out of the listing until the typed leaf starts with ".".
      $0.browse.filteredEntries = [entries[0], entries[1]]
      $0.browse.selectedIndex = 0
    }
  }

  @Test func browsePathQueryFiltersLoadedEntriesByLeafPrefix() async {
    let entries = [
      DirectoryEntry(name: "alpha", fullPath: "/tmp/alpha", isGitRepo: false),
      DirectoryEntry(name: "beta", fullPath: "/tmp/beta", isGitRepo: false),
      DirectoryEntry(name: "album", fullPath: "/tmp/album", isGitRepo: false),
    ]
    let clock = TestClock()
    let store = TestStore(initialState: Self.browseState(pathQuery: "/tmp/", entries: entries)) {
      CommandPaletteFeature()
    } withDependencies: {
      $0.continuousClock = clock
      $0.fileSystemBrowseClient.searchDirectories = { _, _, _ in [] }
    }

    // The directory is unchanged, so no reload — only the leaf filter narrows the rows.
    await store.send(.browsePathQueryChanged("/tmp/al")) {
      $0.browse.setPathQuery("/tmp/al")
      $0.browse.filteredEntries = [entries[0], entries[2]]
      $0.browse.selectedIndex = 0
    }
    await clock.advance(by: CommandPaletteFeature.browseSearchDebounce)
    await store.receive(.browseSearchResultsLoaded(directory: URL(fileURLWithPath: "/tmp"), query: "al", results: []))
  }

  // MARK: - Panel focus

  @Test func panelRebuildsItsHostingViewWhenTheSurfaceChanges() {
    typealias Host = CommandPalettePanelHostView

    // Entering browse mode from any query surface swaps in a different text field, so the
    // tree has to be rebuilt for its focus task to run. This is the ⌘⇧P → "Open Repository"
    // path, which used to leave the path field unfocused while ⌘⇧O worked.
    #expect(Host.requiresFreshHostingView(hosted: .query, mode: .browse))
    #expect(Host.requiresFreshHostingView(hosted: .browse, mode: .commands))
    // A fresh present has nothing hosted yet.
    #expect(Host.requiresFreshHostingView(hosted: nil, mode: .browse))
    #expect(Host.requiresFreshHostingView(hosted: nil, mode: .commands))
    // Same surface: keep the tree so an items refresh can't steal focus or the query.
    #expect(!Host.requiresFreshHostingView(hosted: .browse, mode: .browse))
    #expect(!Host.requiresFreshHostingView(hosted: .query, mode: .commands))
    #expect(!Host.requiresFreshHostingView(hosted: .query, mode: .worktreeSwitcher))
    #expect(!Host.requiresFreshHostingView(hosted: .query, mode: .branchSearch))
  }

  @Test func browseRowsFuzzyMatchTheRelativePathAndRankBoundariesFirst() {
    let entries = [
      DirectoryEntry(name: "unsupported", fullPath: "/tmp/unsupported", isGitRepo: false),
      DirectoryEntry(name: "supacode", fullPath: "/tmp/supacode", isGitRepo: true),
    ]
    let nested = DirectoryEntry(
      name: "supacode",
      fullPath: "/tmp/code/supacode",
      isGitRepo: true,
      relativePath: "code/supacode"
    )

    let rows = CommandPaletteFeature.browseRows(
      entries: entries,
      searchResults: [nested],
      leaf: "sup"
    )

    // Direct child on a path boundary, then the nested boundary hit (deeper), then the
    // mid-word match. All three matched: `sup` is a subsequence of every relative path.
    #expect(rows.map(\.fullPath) == ["/tmp/supacode", "/tmp/code/supacode", "/tmp/unsupported"])
  }

  @Test func browseRowsMatchGappedQueriesAcrossPathSegments() {
    let nested = DirectoryEntry(
      name: "supacode",
      fullPath: "/Users/me/code/supacode",
      isGitRepo: true,
      relativePath: "code/supacode"
    )

    #expect(
      CommandPaletteFeature.browseRows(entries: [], searchResults: [nested], leaf: "co/sup")
        .map(\.fullPath) == ["/Users/me/code/supacode"]
    )
    #expect(
      CommandPaletteFeature.browseRows(entries: [], searchResults: [nested], leaf: "code supa")
        .map(\.fullPath) == ["/Users/me/code/supacode"]
    )
    #expect(
      CommandPaletteFeature.browseRows(entries: [], searchResults: [nested], leaf: "zsup").isEmpty
    )
  }

  @Test func browseNestedSearchAppendsMatchesAfterDebounce() async {
    let clock = TestClock()
    let nested = DirectoryEntry(name: "supacode", fullPath: "/tmp/code/supacode", isGitRepo: true)
    let entries = [DirectoryEntry(name: "code", fullPath: "/tmp/code", isGitRepo: false)]
    let store = TestStore(initialState: Self.browseState(pathQuery: "/tmp/", entries: entries)) {
      CommandPaletteFeature()
    } withDependencies: {
      $0.continuousClock = clock
      $0.fileSystemBrowseClient.searchDirectories = { _, _, _ in [nested] }
    }

    await store.send(.browsePathQueryChanged("/tmp/supac")) {
      $0.browse.setPathQuery("/tmp/supac")
      $0.browse.filteredEntries = []
      $0.browse.selectedIndex = nil
    }
    await clock.advance(by: CommandPaletteFeature.browseSearchDebounce)
    await store.receive(
      .browseSearchResultsLoaded(directory: URL(fileURLWithPath: "/tmp"), query: "supac", results: [nested])
    ) {
      $0.browse.searchResults = [nested]
      $0.browse.filteredEntries = [nested]
      $0.browse.selectedIndex = 0
    }
  }

  @Test(.dependencies) func browseSearchUsesTheDepthFromGlobalSettings() async {
    let clock = TestClock()
    @Shared(.settingsFile) var settingsFile
    $settingsFile.withLock { $0.global.browseSearchDepth = 7 }
    let depths = LockIsolated<[Int]>([])
    let store = TestStore(initialState: Self.browseState(pathQuery: "/tmp/", entries: [])) {
      CommandPaletteFeature()
    } withDependencies: {
      $0.continuousClock = clock
      $0.fileSystemBrowseClient.searchDirectories = { _, _, maxDepth in
        depths.withValue { $0.append(maxDepth) }
        return []
      }
    }

    await store.send(.browsePathQueryChanged("/tmp/su")) {
      $0.browse.setPathQuery("/tmp/su")
    }
    await clock.advance(by: CommandPaletteFeature.browseSearchDebounce)
    await store.receive(.browseSearchResultsLoaded(directory: URL(fileURLWithPath: "/tmp"), query: "su", results: []))

    #expect(depths.value == [7])
  }

  @Test func browseSearchResultsForStalePathQueryAreIgnored() async {
    let nested = DirectoryEntry(name: "supacode", fullPath: "/tmp/code/supacode", isGitRepo: true)
    let store = TestStore(initialState: Self.browseState(pathQuery: "/tmp/other", entries: [])) {
      CommandPaletteFeature()
    }

    await store.send(
      .browseSearchResultsLoaded(directory: URL(fileURLWithPath: "/tmp"), query: "supac", results: [nested])
    )
  }

  @Test func browseAutocompleteCompletesPathWithoutOpening() async {
    let repo = DirectoryEntry(name: "my-repo", fullPath: "/tmp/my-repo", isGitRepo: true)
    var state = Self.browseState(pathQuery: "/tmp/my", entries: [repo])
    state.browse.filteredEntries = [repo]
    state.browse.selectedIndex = 0
    let store = TestStore(initialState: state) {
      CommandPaletteFeature()
    } withDependencies: {
      $0.continuousClock = TestClock()
      $0.fileSystemBrowseClient.listDirectory = { _ in [] }
    }

    await store.send(.browseAutocomplete)
    // Tab only rewrites the path: the repository is browsed into, never opened.
    await store.receive(.browsePathQueryChanged("/tmp/my-repo/")) {
      $0.browse.setPathQuery("/tmp/my-repo/")
      $0.browse.isLoading = true
      $0.browse.entries = []
      $0.browse.filteredEntries = []
      $0.browse.selectedIndex = nil
      $0.browse.loadedDirectory = nil
    }
    await store.receive(
      .browseDirectoryLoaded(directory: URL(fileURLWithPath: "/tmp/my-repo"), entries: [])
    ) {
      $0.browse.isLoading = false
      $0.browse.loadedDirectory = URL(fileURLWithPath: "/tmp/my-repo")
    }
  }

  @Test func browseSubmitOpensHighlightedGitRepository() async {
    let repo = DirectoryEntry(name: "my-repo", fullPath: "/tmp/my-repo", isGitRepo: true)
    var state = Self.browseState(pathQuery: "/tmp/", entries: [repo])
    state.browse.filteredEntries = [repo]
    state.browse.selectedIndex = 0
    let store = TestStore(initialState: state) {
      CommandPaletteFeature()
    }

    await store.send(.browseSubmit)
    await store.receive(.browseNavigate(repo))
    await store.receive(.browseOpenEntry(repo))
    await store.receive(.browseSelectRepository(URL(fileURLWithPath: "/tmp/my-repo"))) {
      $0.isPresented = false
      $0.mode = .commands
      $0.browse = CommandPaletteFeature.BrowseState()
    }
    await store.receive(.delegate(.browseSelectRepository(URL(fileURLWithPath: "/tmp/my-repo"))))
  }

  @Test func browseSubmitDescendsIntoPlainFolder() async {
    let folder = DirectoryEntry(name: "subdir", fullPath: "/tmp/subdir", isGitRepo: false)
    var state = Self.browseState(pathQuery: "/tmp/", entries: [folder])
    state.browse.filteredEntries = [folder]
    state.browse.selectedIndex = 0
    let store = TestStore(initialState: state) {
      CommandPaletteFeature()
    } withDependencies: {
      $0.fileSystemBrowseClient.listDirectory = { _ in [] }
    }

    await store.send(.browseSubmit)
    await store.receive(.browseNavigate(folder))
    await store.receive(.browsePathQueryChanged("/tmp/subdir/")) {
      $0.browse.setPathQuery("/tmp/subdir/")
      $0.browse.isLoading = true
      $0.browse.entries = []
      $0.browse.filteredEntries = []
      $0.browse.selectedIndex = nil
      $0.browse.loadedDirectory = nil
    }
    await store.receive(
      .browseDirectoryLoaded(directory: URL(fileURLWithPath: "/tmp/subdir"), entries: [])
    ) {
      $0.browse.isLoading = false
      $0.browse.loadedDirectory = URL(fileURLWithPath: "/tmp/subdir")
    }
  }

  @Test func browseForceOpenOpensHighlightedPlainFolder() async {
    let folder = DirectoryEntry(name: "subdir", fullPath: "/tmp/subdir", isGitRepo: false)
    var state = Self.browseState(pathQuery: "/tmp/", entries: [folder])
    state.browse.filteredEntries = [folder]
    state.browse.selectedIndex = 0
    let store = TestStore(initialState: state) {
      CommandPaletteFeature()
    }

    await store.send(.browseForceOpen)
    await store.receive(.browseOpenEntry(folder))
    await store.receive(.browseSelectRepository(URL(fileURLWithPath: "/tmp/subdir"))) {
      $0.isPresented = false
      $0.mode = .commands
      $0.browse = CommandPaletteFeature.BrowseState()
    }
    await store.receive(.delegate(.browseSelectRepository(URL(fileURLWithPath: "/tmp/subdir"))))
  }

  @Test func browseForceOpenWithoutSelectionOpensBrowsedDirectory() async {
    let store = TestStore(initialState: Self.browseState(pathQuery: "/tmp/subdir/", entries: [])) {
      CommandPaletteFeature()
    }

    await store.send(.browseForceOpen)
    await store.receive(.browseSelectRepository(URL(fileURLWithPath: "/tmp/subdir"))) {
      $0.isPresented = false
      $0.mode = .commands
      $0.browse = CommandPaletteFeature.BrowseState()
    }
    await store.receive(.delegate(.browseSelectRepository(URL(fileURLWithPath: "/tmp/subdir"))))
  }

  @Test func browseNavigateUpClearsTypedLeafThenGoesToParent() async {
    let entries = [DirectoryEntry(name: "child", fullPath: "/tmp/child", isGitRepo: false)]
    let store = TestStore(initialState: Self.browseState(pathQuery: "/tmp/ch", entries: entries)) {
      CommandPaletteFeature()
    } withDependencies: {
      $0.continuousClock = TestClock()
      $0.fileSystemBrowseClient.listDirectory = { _ in [] }
      $0.fileSystemBrowseClient.searchDirectories = { _, _, _ in [] }
    }

    await store.send(.browseNavigateUp)
    await store.receive(.browsePathQueryChanged("/tmp/")) {
      $0.browse.setPathQuery("/tmp/")
      $0.browse.filteredEntries = entries
      $0.browse.selectedIndex = 0
    }

    await store.send(.browseNavigateUp)
    await store.receive(.browsePathQueryChanged("/")) {
      $0.browse.setPathQuery("/")
      $0.browse.isLoading = true
      $0.browse.entries = []
      $0.browse.filteredEntries = []
      $0.browse.selectedIndex = nil
      $0.browse.loadedDirectory = nil
    }
    await store.receive(.browseDirectoryLoaded(directory: URL(fileURLWithPath: "/"), entries: [])) {
      $0.browse.isLoading = false
      $0.browse.loadedDirectory = URL(fileURLWithPath: "/")
    }
  }

  @Test func browseReturningToADirectoryMidLoadStartsAFreshLoad() async {
    // Repro for the stuck-spinner bug: "~/co" → "~/code/" → backspace to "~/co" while the
    // "~/code" load is still in flight. The stale `loadedDirectory` made the reducer think
    // home was already listed, so no reload started and the spinner never cleared.
    let home = BrowsePath.directoryURL(of: "~/")
    let code = BrowsePath.directoryURL(of: "~/code/")
    let codeEntry = DirectoryEntry(
      name: "code",
      fullPath: home.appending(path: "code").path(percentEncoded: false),
      isGitRepo: false
    )
    let clock = TestClock()
    let store = TestStore(initialState: CommandPaletteFeature.State()) {
      CommandPaletteFeature()
    } withDependencies: {
      $0.continuousClock = clock
      $0.fileSystemBrowseClient.listDirectory = { url in url == home ? [codeEntry] : [] }
      $0.fileSystemBrowseClient.searchDirectories = { _, _, _ in [] }
    }

    await store.send(.browsePathQueryChanged("~/co")) {
      $0.browse.setPathQuery("~/co")
      $0.browse.isLoading = true
    }
    await store.receive(.browseDirectoryLoaded(directory: home, entries: [codeEntry])) {
      $0.browse.isLoading = false
      $0.browse.loadedDirectory = home
      $0.browse.entries = [codeEntry]
      $0.browse.filteredEntries = [codeEntry]
      $0.browse.selectedIndex = 0
    }
    await clock.advance(by: CommandPaletteFeature.browseSearchDebounce)
    await store.receive(.browseSearchResultsLoaded(directory: home, query: "co", results: []))

    // Descend: the home listing is dropped along with its identity.
    await store.send(.browsePathQueryChanged("~/code/")) {
      $0.browse.setPathQuery("~/code/")
      $0.browse.isLoading = true
      $0.browse.entries = []
      $0.browse.filteredEntries = []
      $0.browse.selectedIndex = nil
      $0.browse.loadedDirectory = nil
    }
    await store.receive(.browseDirectoryLoaded(directory: code, entries: [])) {
      $0.browse.isLoading = false
      $0.browse.loadedDirectory = code
    }

    // Backspace back to home: a reload must start, and it must finish.
    await store.send(.browsePathQueryChanged("~/co")) {
      $0.browse.setPathQuery("~/co")
      $0.browse.isLoading = true
      $0.browse.loadedDirectory = nil
    }
    await store.receive(.browseDirectoryLoaded(directory: home, entries: [codeEntry])) {
      $0.browse.isLoading = false
      $0.browse.loadedDirectory = home
      $0.browse.entries = [codeEntry]
      $0.browse.filteredEntries = [codeEntry]
      $0.browse.selectedIndex = 0
    }
    await clock.advance(by: CommandPaletteFeature.browseSearchDebounce)
    await store.receive(.browseSearchResultsLoaded(directory: home, query: "co", results: []))
    #expect(store.state.browse.isLoading == false)
    #expect(store.state.browse.filteredEntries == [codeEntry])
  }

  @Test func browseLateSearchResultsKeepTheArrowKeySelection() async {
    let alpha = DirectoryEntry(name: "target-alpha", fullPath: "/tmp/target-alpha", isGitRepo: false)
    let beta = DirectoryEntry(name: "target-beta", fullPath: "/tmp/target-beta", isGitRepo: true)
    let nested = DirectoryEntry(name: "target-deep", fullPath: "/tmp/nest/target-deep", isGitRepo: true)
    var state = Self.browseState(pathQuery: "/tmp/target", entries: [alpha, beta])
    state.browse.selectedIndex = 1
    let store = TestStore(initialState: state) {
      CommandPaletteFeature()
    }

    // Nested results arrive after the user has already arrowed onto `target-beta`.
    await store.send(
      .browseSearchResultsLoaded(
        directory: URL(fileURLWithPath: "/tmp"),
        query: "target",
        results: [nested]
      )
    ) {
      $0.browse.searchResults = [nested]
      $0.browse.filteredEntries = [alpha, beta, nested]
      $0.browse.selectedIndex = 1
    }
    #expect(store.state.browse.selectedEntry == beta)
  }

  @Test func browseSelectionFallsBackToTheTopRowWhenItsEntryDisappears() async {
    let alpha = DirectoryEntry(name: "alpha", fullPath: "/tmp/alpha", isGitRepo: false)
    let beta = DirectoryEntry(name: "beta", fullPath: "/tmp/beta", isGitRepo: false)
    var state = Self.browseState(pathQuery: "/tmp/", entries: [alpha, beta])
    state.browse.selectedIndex = 1
    let clock = TestClock()
    let store = TestStore(initialState: state) {
      CommandPaletteFeature()
    } withDependencies: {
      $0.continuousClock = clock
      $0.fileSystemBrowseClient.searchDirectories = { _, _, _ in [] }
    }

    await store.send(.browsePathQueryChanged("/tmp/al")) {
      $0.browse.setPathQuery("/tmp/al")
      $0.browse.filteredEntries = [alpha]
      $0.browse.selectedIndex = 0
    }
    await clock.advance(by: CommandPaletteFeature.browseSearchDebounce)
    await store.receive(
      .browseSearchResultsLoaded(directory: URL(fileURLWithPath: "/tmp"), query: "al", results: [])
    )
  }

  @Test func browseSubmitWithATypedLeafAndNoMatchDoesNothing() async {
    // Enter must not open the directory the user was only filtering inside of.
    let store = TestStore(initialState: Self.browseState(pathQuery: "/tmp/nomatch", entries: [])) {
      CommandPaletteFeature()
    }

    await store.send(.browseSubmit)
    #expect(store.state.isPresented)
  }

  @Test func browseSubmitWithNoLeafAndNoSelectionOpensTheBrowsedDirectory() async {
    let store = TestStore(initialState: Self.browseState(pathQuery: "/tmp/subdir/", entries: [])) {
      CommandPaletteFeature()
    }

    await store.send(.browseSubmit)
    await store.receive(.browseForceOpen)
    await store.receive(.browseSelectRepository(URL(fileURLWithPath: "/tmp/subdir"))) {
      $0.isPresented = false
      $0.mode = .commands
      $0.browse = CommandPaletteFeature.BrowseState()
    }
    await store.receive(.delegate(.browseSelectRepository(URL(fileURLWithPath: "/tmp/subdir"))))
  }

  @Test func browseRowsRankPrefixMatchesBeforeSubstringMatchesAcrossDirectAndNested() {
    let directPrefix = DirectoryEntry(name: "supacode", fullPath: "/tmp/supacode", isGitRepo: true)
    let directSubstring = DirectoryEntry(name: "my-supacode", fullPath: "/tmp/my-supacode", isGitRepo: false)
    let nestedPrefix = DirectoryEntry(name: "supacode-cli", fullPath: "/tmp/n/supacode-cli", isGitRepo: true)
    let nestedSubstring = DirectoryEntry(name: "old-supacode", fullPath: "/tmp/n/old-supacode", isGitRepo: false)

    let rows = CommandPaletteFeature.browseRows(
      entries: [directSubstring, directPrefix],
      searchResults: [nestedSubstring, nestedPrefix],
      leaf: "supa"
    )

    // One rule for both sources: every prefix match, then every substring match.
    #expect(rows == [directPrefix, nestedPrefix, directSubstring, nestedSubstring])
  }

  @Test func browseRowsIncludeDirectSubstringMatches() {
    let entry = DirectoryEntry(name: "my-supacode", fullPath: "/tmp/my-supacode", isGitRepo: false)

    #expect(
      CommandPaletteFeature.browseRows(entries: [entry], searchResults: [], leaf: "supa") == [entry]
    )
  }

  @Test func browseRowsRevealHiddenDirectoriesOnlyWhenTheLeafStartsWithADot() {
    let hidden = DirectoryEntry(name: ".config", fullPath: "/tmp/.config", isGitRepo: false)
    let visible = DirectoryEntry(name: "config", fullPath: "/tmp/config", isGitRepo: false)
    let entries = [hidden, visible]

    #expect(
      CommandPaletteFeature.browseRows(entries: entries, searchResults: [], leaf: "") == [visible]
    )
    #expect(
      CommandPaletteFeature.browseRows(entries: entries, searchResults: [], leaf: "con") == [visible]
    )
    // The dot is part of the needle, so it also narrows to names containing it.
    #expect(
      CommandPaletteFeature.browseRows(entries: entries, searchResults: [], leaf: ".") == [hidden]
    )
    #expect(
      CommandPaletteFeature.browseRows(entries: entries, searchResults: [], leaf: ".con") == [hidden]
    )
  }

  @Test func browseRowsAreCappedAtTheRowLimit() {
    let limit = CommandPaletteFeature.browseRowLimit
    let entries = (0..<(limit + 25)).map {
      DirectoryEntry(name: "repo-\($0)", fullPath: "/tmp/repo-\($0)", isGitRepo: false)
    }

    #expect(CommandPaletteFeature.browseRows(entries: entries, searchResults: [], leaf: "").count == limit)
    #expect(CommandPaletteFeature.browseRows(entries: entries, searchResults: [], leaf: "repo").count == limit)
  }

  @Test func browseLeafOfOneCharacterSkipsTheNestedSearch() async {
    // `browseSearchMinimumLeafLength` is 2: a single character matches nearly everything
    // and the direct listing already covers it, so no debounced search may be scheduled.
    let entry = DirectoryEntry(name: "alpha", fullPath: "/tmp/alpha", isGitRepo: false)
    var state = Self.browseState(pathQuery: "/tmp/al", entries: [entry])
    state.browse.searchResults = [
      DirectoryEntry(name: "nested-al", fullPath: "/tmp/n/nested-al", isGitRepo: false)
    ]
    let clock = TestClock()
    let store = TestStore(initialState: state) {
      CommandPaletteFeature()
    } withDependencies: {
      $0.continuousClock = clock
      $0.fileSystemBrowseClient.searchDirectories = { _, _, _ in
        Issue.record("A one-character leaf must not trigger a nested search.")
        return []
      }
    }

    await store.send(.browsePathQueryChanged("/tmp/a")) {
      $0.browse.setPathQuery("/tmp/a")
      $0.browse.searchResults = []
    }
    await clock.advance(by: CommandPaletteFeature.browseSearchDebounce)
  }

  /// Browse state as it looks mid-session: presented, in browse mode, with `pathQuery`'s
  /// directory already listed so a query change exercises filtering instead of a reload.
  private static func browseState(
    pathQuery: String,
    entries: [DirectoryEntry]
  ) -> CommandPaletteFeature.State {
    var state = CommandPaletteFeature.State()
    state.isPresented = true
    state.mode = .browse
    state.browse.setPathQuery(pathQuery)
    state.browse.loadedDirectory = BrowsePath.directoryURL(of: pathQuery)
    state.browse.entries = entries
    state.browse.filteredEntries = CommandPaletteFeature.browseRows(
      entries: entries,
      searchResults: [],
      leaf: BrowsePath.leaf(of: pathQuery)
    )
    state.browse.selectedIndex = state.browse.filteredEntries.isEmpty ? nil : 0
    return state
  }

  @Test func browseOpenNativePanelClosesAndDelegates() async {
    var state = CommandPaletteFeature.State()
    state.isPresented = true
    state.mode = .browse

    let store = TestStore(initialState: state) {
      CommandPaletteFeature()
    }

    await store.send(.browseOpenNativePanel) {
      $0.isPresented = false
      $0.mode = .commands
      $0.browse = CommandPaletteFeature.BrowseState()
    }
    await store.receive(.delegate(.browseOpenNativePanel(.openRepository)))
  }

  @Test func branchSearchItems_listsLoadedBranchesPerRepository() {
    let rootPath = "/tmp/repo-branches"
    let main = makeWorktree(id: rootPath, name: "repo", repoRoot: rootPath)
    let repository = makeRepository(rootPath: rootPath, name: "Repo", worktrees: [main])
    let unloadedPath = "/tmp/repo-unloaded"
    let unloaded = makeRepository(
      rootPath: unloadedPath,
      name: "Unloaded",
      worktrees: [makeWorktree(id: unloadedPath, name: "unloaded", repoRoot: unloadedPath)]
    )
    let state = RepositoriesFeature.State(reconciledRepositories: [repository, unloaded])

    let items = CommandPaletteFeature.branchSearchItems(
      from: state,
      branchesByRepository: [repository.id: ["cjw-feature", "main"]]
    )

    expectNoDifference(
      items.map(\.id),
      ["branch.\(repository.id).cjw-feature", "branch.\(repository.id).main"]
    )
    #expect(items.map(\.title) == ["cjw-feature", "main"])
    #expect(items.allSatisfy { $0.subtitle == "Repo" })
    #expect(items.first?.kind == .branchSelect(repository.id, branch: "cjw-feature"))
  }

  @Test func branchSearchItems_subtitleNamesWorktreeAndTaskOnBranch() {
    let rootPath = "/tmp/repo-branches"
    let main = makeWorktree(id: rootPath, name: "Repo", repoRoot: rootPath)
    let feature = makeWorktree(id: "\(rootPath)-wt/feature", name: "feature", repoRoot: rootPath)
    let repository = makeRepository(rootPath: rootPath, name: "Repo", worktrees: [main, feature])
    var state = RepositoriesFeature.State(reconciledRepositories: [repository])
    state.sidebarItems[id: main.id]?.branchName = "main"
    state.sidebarItems[id: feature.id]?.branchName = "cjw-feature"
    state.selection = .worktree(feature.id)
    let layoutID = LayoutID(task: UUID())
    state.sessionItems = [
      SessionSidebarItemFeature.State(
        id: .task(layoutID), title: "Fix palette", cwd: feature.workingDirectory.path(percentEncoded: false),
        createdAt: .distantPast,
        location: SessionLocation(
          layoutID: layoutID, directoryID: feature.id, tabID: TabID(), surfaceID: UUID()))
    ]

    let items = CommandPaletteFeature.branchSearchItems(
      from: state,
      branchesByRepository: [repository.id: ["cjw-feature", "main", "unchecked"]]
    )

    #expect(items.map(\.subtitle) == ["Repo \u{B7} feature \u{B7} Fix palette", "Repo", "Repo"])
    #expect(items.map(\.isCurrentWorktree) == [true, false, false])
  }

  @Test func branchesLoadedStoresBranches() async {
    let store = TestStore(initialState: CommandPaletteFeature.State()) {
      CommandPaletteFeature()
    }
    let repositoryID = RepositoryID("/tmp/repo")

    await store.send(.branchesLoaded([repositoryID: ["main", "dev"]])) {
      $0.branchesByRepository = [repositoryID: ["main", "dev"]]
    }
  }

  @Test func togglePresentInModeBranchSearchOpensAndCloses() async {
    let store = TestStore(initialState: CommandPaletteFeature.State()) {
      CommandPaletteFeature()
    }

    await store.send(.togglePresentInMode(.branchSearch)) {
      $0.isPresented = true
      $0.mode = .branchSearch
    }
    await store.send(.togglePresentInMode(.branchSearch))
    await store.receive(.setPresented(false)) {
      $0.isPresented = false
      $0.mode = .commands
    }
    await store.receive(.delegate(.dismissedWithoutSelection))
  }

  @Test func activateBranchSelectItemDelegatesSelectBranch() async {
    let repositoryID = RepositoryID("/tmp/repo")
    var state = CommandPaletteFeature.State()
    state.isPresented = true
    state.mode = .branchSearch
    let store = TestStore(initialState: state) {
      CommandPaletteFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
    }
    let item = CommandPaletteItem(
      id: "branch.\(repositoryID).feature",
      title: "feature",
      subtitle: "Repo",
      kind: .branchSelect(repositoryID, branch: "feature")
    )

    await store.send(.activateItem(item)) {
      $0.recencyByItemID[item.id] = 100
      $0.isPresented = false
      $0.mode = .commands
    }
    await store.receive(.delegate(.selectBranch(repositoryID, branch: "feature")))
  }
}

private func makeWorktree(
  id: String,
  name: String,
  detail: String = "detail",
  repoRoot: String,
  workingDirectory: String? = nil
) -> Worktree {
  Worktree(
    id: WorktreeID(id),
    name: name,
    detail: detail,
    workingDirectory: URL(fileURLWithPath: workingDirectory ?? id),
    repositoryRootURL: URL(fileURLWithPath: repoRoot)
  )
}

private func makeRepository(
  rootPath: String,
  name: String,
  worktrees: [Worktree]
) -> Repository {
  let rootURL = URL(fileURLWithPath: rootPath)
  return Repository(
    id: RepositoryID(rootURL.path(percentEncoded: false)),
    rootURL: rootURL,
    name: name,
    worktrees: IdentifiedArray(uniqueElements: worktrees)
  )
}

private func makePullRequest(
  state: PullRequestState = .open,
  isDraft: Bool = false,
  reviewDecision: String? = nil,
  mergeable: String? = nil,
  mergeStateStatus: String? = nil,
  checks: [ForgePullRequestStatusCheck] = []
) -> ForgePullRequest {
  ForgePullRequest(
    number: 1,
    title: "PR",
    state: state,
    additions: 0,
    deletions: 0,
    isDraft: isDraft,
    reviewDecision: reviewDecision,
    mergeable: mergeable,
    mergeStateStatus: mergeStateStatus,
    updatedAt: nil,
    mergedAt: nil,
    url: "https://example.com/pull/1",
    headRefName: "feature",
    baseRefName: "main",
    commitsCount: 1,
    authorLogin: "khoi",
    statusCheckRollup: checks.isEmpty ? nil : ForgePullRequestStatusCheckRollup(checks: checks),
    mergeQueueEntry: nil
  )
}
