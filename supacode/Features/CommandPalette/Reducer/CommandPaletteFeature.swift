import ComposableArchitecture
import Foundation
import OrderedCollections
import Sharing
import SupacodeSettingsShared

private nonisolated let commandPaletteLogger = SupaLogger("CommandPalette")

@Reducer
struct CommandPaletteFeature {
  /// Narrow surfaces sharing one palette UI. `.commands` is the full
  /// command palette (scripts, ghostty actions, PR actions, settings);
  /// `.taskSearch` (⌘P) lists active tasks, then recently settled ones,
  /// with worktrees behind a `w:` prefix; `.worktreeSwitcher` shows only
  /// worktrees, sorted by `RepositoriesFeature.State.worktreeMRU`.
  /// `.browse` is the in-app project browser. Mode lives in State so the
  /// items builder, the view, and the dismiss handler all read the same
  /// source of truth.
  enum PaletteMode: Equatable, Sendable {
    case commands
    case taskSearch
    case worktreeSwitcher
    case branchSearch
    case browse
  }

  /// Browse mode is driven entirely by `pathQuery`: it is a live, freely editable path.
  /// `entries` is the listing of the directory that query points at, `searchResults` are
  /// depth-limited nested matches for the typed leaf, and `filteredEntries` is what the
  /// list renders (recomputed by the reducer so the view and the key monitor agree).
  enum BrowsePurpose: Equatable, Sendable {
    case openRepository
    case newSession
  }

  @ObservableState
  struct BrowseState: Equatable {
    var purpose: BrowsePurpose = .openRepository
    var pathQuery = ""
    var entries: [DirectoryEntry] = []
    var searchResults: [DirectoryEntry] = []
    var filteredEntries: [DirectoryEntry] = []
    var selectedIndex: Int?
    var isLoading = false
    /// Directory whose listing `entries` holds; guards stale loads from clobbering state.
    var loadedDirectory: URL?
    /// Derived from `pathQuery` and cached: resolving it touches the filesystem, and the
    /// view reads it on every body pass. Always mutate the pair through `setPathQuery`.
    var directoryURL = BrowsePath.directoryURL(of: "")
    /// Roster directories the `.newSession` picker offers, set once on entry.
    var known: [NewTaskDirectory] = []
    /// What the list renders in known mode; empty in path mode.
    var knownMatches: [NewTaskDirectory] = []
    var kind: NewTaskKind = .agent

    mutating func setPathQuery(_ query: String) {
      pathQuery = query
      directoryURL = BrowsePath.directoryURL(of: query)
    }

    /// Known mode lists the roster, not the filesystem: slash-less text is a
    /// fuzzy query over `known`; a `/` anywhere, or bare `~`, is a path and uses
    /// the browser untouched. The reducer keeps `filteredEntries` empty in known
    /// mode and `knownMatches` empty in path mode; `selectedIndex` indexes the
    /// active list.
    var listsKnown: Bool {
      guard purpose == .newSession, !known.isEmpty else { return false }
      let text = pathQuery.trimmingCharacters(in: .whitespaces)
      return !text.contains("/") && text != "~"
    }

    var rowCount: Int { listsKnown ? knownMatches.count : filteredEntries.count }

    var selectedEntry: DirectoryEntry? {
      guard let selectedIndex, filteredEntries.indices.contains(selectedIndex) else { return nil }
      return filteredEntries[selectedIndex]
    }

    var selectedKnown: NewTaskDirectory? {
      guard listsKnown, let selectedIndex, knownMatches.indices.contains(selectedIndex) else { return nil }
      return knownMatches[selectedIndex]
    }
  }

  @ObservableState
  struct State: Equatable {
    var isPresented = false
    var mode: PaletteMode = .commands
    var query = ""
    var selectedIndex: Int?
    var recencyByItemID: [CommandPaletteItem.ID: TimeInterval] = [:]
    /// Local branches per repository for `.branchSearch`, loaded by `AppFeature`
    /// on presentation (it owns the repositories and the per-host git clients).
    var branchesByRepository: [Repository.ID: [String]] = [:]
    var browse = BrowseState()
  }

  enum SelectionMove: Equatable {
    case upSelection
    case downSelection
  }

  enum Action: BindableAction, Equatable {
    case binding(BindingAction<State>)
    case setPresented(Bool)
    /// The one transition behind every palette shortcut: opens in `mode` when
    /// closed, switches surface when open in another mode, and closes when open
    /// in the same mode. Wired to the Cmd+P / Cmd+Shift+P menu items in
    /// `supacodeApp.swift` and to the palette panel's key monitor.
    case togglePresentInMode(PaletteMode)
    case activateItem(CommandPaletteItem)
    case updateSelection(itemsCount: Int, defaultIndex: Int)
    case resetSelection(itemsCount: Int, defaultIndex: Int)
    case moveSelection(SelectionMove, itemsCount: Int)
    case branchesLoaded([Repository.ID: [String]])
    case pruneRecency([CommandPaletteItem.ID])
    case enterBrowseMode(basePath: URL?, purpose: BrowsePurpose = .openRepository, known: [NewTaskDirectory] = [])
    case browsePathQueryChanged(String)
    case browseDirectoryLoaded(directory: URL, entries: [DirectoryEntry])
    case browseSearchResultsLoaded(directory: URL, query: String, results: [DirectoryEntry])
    case browseNavigate(DirectoryEntry)
    case browseOpenEntry(DirectoryEntry)
    case browseNavigateUp
    case browseAutocomplete
    case browseSubmit
    case browseForceOpen
    case browseMoveSelection(SelectionMove)
    case browseSelectRepository(URL)
    case browseOpenNativePanel
    case browseSelectKnown(Worktree.ID)
    case browseToggleKind
    case browseKindChanged(NewTaskKind)
    case delegate(Delegate)
  }

  @CasePathable
  enum Delegate: Equatable {
    case selectWorktree(Worktree.ID)
    case selectBranch(Repository.ID, branch: String)
    case checkForUpdates
    case openSettings
    case newWorktree
    case forkWorktree(Worktree.ID, Repository.ID)
    case addRemoteRepository
    case removeWorktree(Worktree.ID, Repository.ID)
    case archiveWorktree(Worktree.ID, Repository.ID)
    case renameBranch(Worktree.ID, Repository.ID)
    case customizeRepositoryAppearance(Repository.ID)
    case customizeWorktreeAppearance(Worktree.ID, Repository.ID)
    case viewArchivedWorktrees
    case refreshWorktrees
    case ghosttyCommand(String)
    case toggleWindowMode
    case layoutCommand(LayoutPaletteCommand)
    case toggleCollapseRepository(Repository.ID)
    case openPullRequest(Worktree.ID)
    case markPullRequestReady(Worktree.ID)
    case mergePullRequest(Worktree.ID)
    case closePullRequest(Worktree.ID)
    case copyFailingJobURL(Worktree.ID)
    case copyCiFailureLogs(Worktree.ID)
    case rerunFailedJobs(Worktree.ID)
    case openFailingCheckDetails(Worktree.ID)
    case runScript(ScriptDefinition)
    case mergeTask(LayoutID, into: LayoutID)
    case detachFocusedTab
    case activateTask(SessionRowID)
    case resumeMostRecentlySettledTask
    case undoSettle
    case settleSelectedTask
    case unsettleSelectedTask
    case stopScript(UUID, name: String)
    /// Palette closed without the user activating an item (Esc, outside
    /// tap, programmatic dismiss). AppFeature uses this to refocus the
    /// current worktree's terminal, the "terminal is the default
    /// focus" invariant.
    case dismissedWithoutSelection
    case browseSelectRepository(URL)
    case newSessionDirectorySelected(URL, kind: NewTaskKind = .agent)
    case browseOpenNativePanel(BrowsePurpose, kind: NewTaskKind = .agent)
    case newTaskDirectoryPicked(Worktree.ID, kind: NewTaskKind)
    #if DEBUG
      case debugTestToast(RepositoriesFeature.StatusToast)
    #endif
  }

  @Dependency(\.date.now) private var now
  @Dependency(\.continuousClock) private var clock
  @Dependency(\.fileSystemBrowseClient) private var fileSystemBrowseClient

  static let browseSearchDebounce = Duration.milliseconds(150)
  static let browseSearchMinimumLeafLength = 2
  /// Ceiling on rendered rows so a broad match can't turn the list into a scroll marathon.
  static let browseRowLimit = 100

  var body: some Reducer<State, Action> {
    BindingReducer()
    Reduce { state, action in
      switch action {
      case .binding:
        return .none

      case .setPresented(let isPresented):
        let wasPresented = state.isPresented
        state.isPresented = isPresented
        if isPresented {
          loadRecency(into: &state)
          state.selectedIndex = nil
        } else {
          state.resetForDismiss()
        }
        if wasPresented, !isPresented {
          return .send(.delegate(.dismissedWithoutSelection))
        }
        return .none

      case .togglePresentInMode(let mode):
        // Re-pressing the shortcut that opened the palette closes it. Route through
        // `setPresented(false)` so the dismiss delegate refocuses the terminal.
        guard !state.isPresented || state.mode != mode else {
          return .send(.setPresented(false))
        }
        // Switching surfaces keeps the panel key, so no dismiss delegate here. The
        // query is dropped because the two modes filter disjoint item sets.
        state.isPresented = true
        state.mode = mode
        loadRecency(into: &state)
        state.query = ""
        state.selectedIndex = nil
        return .none

      case .activateItem(let item):
        state.recencyByItemID[item.id] = now.timeIntervalSince1970
        saveRecency(state.recencyByItemID)
        // Browse mode stays inside the palette, so it owns the whole state transition.
        if item.kind == .openRepository {
          return .send(.enterBrowseMode(basePath: nil))
        }
        state.isPresented = false
        state.resetForDismiss()
        guard let delegate = Delegate.resolve(for: item.kind) else {
          commandPaletteLogger.warning("No delegate for activated palette item \(item.id).")
          return .none
        }
        // No `.dismissedWithoutSelection` here: every activation delegate
        // resolves to a destination that owns its own focus transition.
        return .send(.delegate(delegate))

      case .updateSelection(let itemsCount, let defaultIndex):
        if itemsCount == 0 {
          state.selectedIndex = nil
          return .none
        }
        if let selectedIndex = state.selectedIndex, selectedIndex >= itemsCount {
          state.selectedIndex = itemsCount - 1
        } else if state.selectedIndex == nil {
          state.selectedIndex = min(max(defaultIndex, 0), itemsCount - 1)
        }
        return .none

      case .resetSelection(let itemsCount, let defaultIndex):
        state.selectedIndex = itemsCount == 0 ? nil : min(max(defaultIndex, 0), itemsCount - 1)
        return .none

      case .moveSelection(let direction, let itemsCount):
        guard itemsCount > 0 else {
          state.selectedIndex = nil
          return .none
        }
        let maxIndex = itemsCount - 1
        switch direction {
        case .upSelection:
          if let selectedIndex = state.selectedIndex {
            state.selectedIndex = selectedIndex == 0 ? maxIndex : selectedIndex - 1
          } else {
            state.selectedIndex = maxIndex
          }
        case .downSelection:
          if let selectedIndex = state.selectedIndex {
            state.selectedIndex = selectedIndex == maxIndex ? 0 : selectedIndex + 1
          } else {
            state.selectedIndex = 0
          }
        }
        return .none

      case .branchesLoaded(let branches):
        state.branchesByRepository = branches
        return .none

      case .pruneRecency(let ids):
        let idSet = Set(ids)
        let pruned = state.recencyByItemID.filter { idSet.contains($0.key) }
        guard pruned != state.recencyByItemID else { return .none }
        state.recencyByItemID = pruned
        saveRecency(pruned)
        return .none

      // MARK: - Browse mode

      case .enterBrowseMode(let basePath, let purpose, let known):
        state.isPresented = true
        state.mode = .browse
        state.query = ""
        state.selectedIndex = nil
        state.browse = BrowseState()
        state.browse.purpose = purpose
        if purpose == .newSession {
          state.browse.known = known
        }
        // The picker opens on the roster when it has one; with an empty roster
        // it browses from the base path as before.
        if state.browse.listsKnown {
          return .send(.browsePathQueryChanged(""))
        }
        // No base path means the home directory, which `~/` already denotes.
        let query = basePath.map {
          BrowsePath.descending(into: $0.path(percentEncoded: false), from: "~/")
        }
        return .send(.browsePathQueryChanged(query ?? "~/"))

      case .browsePathQueryChanged(let query):
        state.browse.setPathQuery(query)
        if state.browse.listsKnown {
          state.browse.isLoading = false
          state.browse.entries = []
          state.browse.searchResults = []
          state.browse.loadedDirectory = nil
          Self.refreshBrowseRows(&state.browse)
          return .merge(.cancel(id: CancelID.browseLoad), .cancel(id: CancelID.browseSearch))
        }
        let directory = state.browse.directoryURL
        let leaf = BrowsePath.leaf(of: query)

        var effects: [Effect<Action>] = []
        if state.browse.loadedDirectory != directory {
          state.browse.isLoading = true
          state.browse.entries = []
          state.browse.searchResults = []
          // Drop the stale listing's identity too: without this, editing back to a
          // directory whose load is still in flight looks already-loaded and no new
          // load starts, leaving a spinner over an empty list forever.
          state.browse.loadedDirectory = nil
          effects.append(
            .run { send in
              let entries = try await fileSystemBrowseClient.listDirectory(directory)
              await send(.browseDirectoryLoaded(directory: directory, entries: entries))
            } catch: { error, send in
              commandPaletteLogger.error(
                "Browse listing failed for \(directory.path(percentEncoded: false)): \(error)"
              )
              await send(.browseDirectoryLoaded(directory: directory, entries: []))
            }
            .cancellable(id: CancelID.browseLoad, cancelInFlight: true)
          )
        }
        // Nested search is debounced and only worth running for a couple of characters;
        // shorter leaves match nearly everything and the direct listing already covers them.
        if leaf.count >= Self.browseSearchMinimumLeafLength {
          @Shared(.settingsFile) var settingsFile
          let maximumDepth = settingsFile.global.browseSearchDepth
          effects.append(
            .run { send in
              try await clock.sleep(for: Self.browseSearchDebounce)
              let results = try await fileSystemBrowseClient.searchDirectories(
                directory,
                leaf,
                maximumDepth
              )
              await send(
                .browseSearchResultsLoaded(directory: directory, query: leaf, results: results)
              )
            } catch: { error, _ in
              guard !(error is CancellationError) else { return }
              commandPaletteLogger.error(
                "Browse search for \(leaf) under \(directory.path(percentEncoded: false)) failed: \(error)"
              )
            }
            .cancellable(id: CancelID.browseSearch, cancelInFlight: true)
          )
        } else {
          state.browse.searchResults = []
          effects.append(.cancel(id: CancelID.browseSearch))
        }
        Self.refreshBrowseRows(&state.browse)
        return .merge(effects)

      case .browseDirectoryLoaded(let directory, let entries):
        // A slower earlier load can still land after the user moved on; ignore it.
        guard !state.browse.listsKnown, directory == state.browse.directoryURL else { return .none }
        state.browse.isLoading = false
        state.browse.loadedDirectory = directory
        state.browse.entries = entries
        Self.refreshBrowseRows(&state.browse)
        return .none

      case .browseSearchResultsLoaded(let directory, let query, let results):
        guard !state.browse.listsKnown,
          directory == state.browse.directoryURL,
          query == BrowsePath.leaf(of: state.browse.pathQuery)
        else { return .none }
        state.browse.searchResults = results
        Self.refreshBrowseRows(&state.browse)
        return .none

      // Enter: open git repositories, descend into everything else. A plain folder is
      // still a valid selection, reachable with ⌘↩ (`.browseForceOpen`).
      case .browseNavigate(let entry):
        guard !entry.isGitRepo else { return .send(.browseOpenEntry(entry)) }
        return .send(
          .browsePathQueryChanged(
            BrowsePath.descending(into: entry.fullPath, from: state.browse.pathQuery)
          )
        )

      case .browseOpenEntry(let entry):
        return .send(.browseSelectRepository(URL(fileURLWithPath: entry.fullPath)))

      case .browseNavigateUp:
        guard !state.browse.listsKnown,
          let parent = BrowsePath.parent(of: state.browse.pathQuery)
        else { return .none }
        return .send(.browsePathQueryChanged(parent))

      // Tab completes the highlighted entry into the path without opening it, even when
      // that entry is a git repository. On a known row it browses from that directory;
      // a remote row has no local path to browse.
      case .browseAutocomplete:
        if state.browse.listsKnown {
          guard let localPath = state.browse.selectedKnown?.localPath else { return .none }
          return .send(.browsePathQueryChanged(BrowsePath.descending(into: localPath, from: "~/")))
        }
        guard let entry = state.browse.selectedEntry else { return .none }
        return .send(
          .browsePathQueryChanged(
            BrowsePath.descending(into: entry.fullPath, from: state.browse.pathQuery)
          )
        )

      case .browseSubmit:
        if state.browse.listsKnown {
          guard let known = state.browse.selectedKnown else { return .none }
          return .send(.browseSelectKnown(known.id))
        }
        guard let entry = state.browse.selectedEntry else {
          // A typed leaf with no match has no target, so Enter does nothing rather than
          // silently opening the directory the user was only filtering. ⌘↩ still does.
          guard BrowsePath.leaf(of: state.browse.pathQuery).isEmpty else { return .none }
          return .send(.browseForceOpen)
        }
        return .send(.browseNavigate(entry))

      // ⌘↩ opens what's highlighted (or the directory the path points at) regardless of
      // whether it is a git repository.
      case .browseForceOpen:
        if state.browse.listsKnown {
          guard let known = state.browse.selectedKnown else { return .none }
          return .send(.browseSelectKnown(known.id))
        }
        guard let entry = state.browse.selectedEntry else {
          return .send(.browseSelectRepository(state.browse.directoryURL))
        }
        return .send(.browseOpenEntry(entry))

      case .browseMoveSelection(let direction):
        let count = state.browse.rowCount
        guard count > 0 else {
          state.browse.selectedIndex = nil
          return .none
        }
        let maxIndex = count - 1
        switch direction {
        case .upSelection:
          if let idx = state.browse.selectedIndex {
            state.browse.selectedIndex = idx == 0 ? maxIndex : idx - 1
          } else {
            state.browse.selectedIndex = maxIndex
          }
        case .downSelection:
          if let idx = state.browse.selectedIndex {
            state.browse.selectedIndex = idx == maxIndex ? 0 : idx + 1
          } else {
            state.browse.selectedIndex = 0
          }
        }
        return .none

      case .browseSelectRepository(let url):
        let purpose = state.browse.purpose
        let kind = state.browse.kind
        state.isPresented = false
        state.resetForDismiss()
        switch purpose {
        case .openRepository:
          return .send(.delegate(.browseSelectRepository(url)))
        case .newSession:
          return .send(.delegate(.newSessionDirectorySelected(url, kind: kind)))
        }

      case .browseOpenNativePanel:
        let purpose = state.browse.purpose
        let kind = state.browse.kind
        state.isPresented = false
        state.resetForDismiss()
        return .send(.delegate(.browseOpenNativePanel(purpose, kind: kind)))

      // The row's id is all that leaves the picker: the app looks the directory
      // up in the roster at confirm time.
      case .browseSelectKnown(let id):
        guard state.browse.purpose == .newSession else { return .none }
        let kind = state.browse.kind
        state.isPresented = false
        state.resetForDismiss()
        return .send(.delegate(.newTaskDirectoryPicked(id, kind: kind)))

      case .browseToggleKind:
        guard state.browse.purpose == .newSession else { return .none }
        state.browse.kind = state.browse.kind == .agent ? .shell : .agent
        return .none

      case .browseKindChanged(let kind):
        guard state.browse.purpose == .newSession else { return .none }
        state.browse.kind = kind
        return .none

      case .delegate:
        return .none
      }
    }
  }

  /// Where the cursor lands when there's no prior selection. Normally the top
  /// row (0). In the worktree switcher with an empty query, the current-worktree
  /// row sits at index 0, so skip to 1 (⌘P then Enter switches to the previous
  /// worktree instead of being a no-op). Once the user types, the top match wins.
  static func defaultSelectionIndex(rows: [CommandPaletteItem], query: String) -> Int {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.isEmpty, rows.count > 1, rows.first?.isCurrentWorktree == true else {
      return 0
    }
    return 1
  }

  private nonisolated enum CancelID: Hashable, Sendable {
    case browseLoad
    case browseSearch
  }

  /// Rows are the directory's own matches first (what the user is typing into), then nested
  /// matches from the depth-limited search, all ranked by the same fzf-style score over each
  /// entry's root-relative path. Hidden directories stay out of the way until the typed leaf
  /// starts with ".", matching the reference picker.
  static func browseRows(
    entries: [DirectoryEntry],
    searchResults: [DirectoryEntry],
    leaf: String
  ) -> [DirectoryEntry] {
    let showsHidden = leaf.hasPrefix(".")
    let visible = entries.filter { showsHidden || !$0.name.hasPrefix(".") }
    guard !BrowseFuzzyMatch.normalizedQuery(leaf).isEmpty else {
      return Array(visible.prefix(browseRowLimit))
    }

    let directPaths = Set(visible.map(\.fullPath))
    let candidates = visible + searchResults.filter { !directPaths.contains($0.fullPath) }
    // One matching rule for direct children and nested hits alike, so a late search
    // result slots into the existing order instead of reshuffling the whole list.
    let ranked = BrowseFuzzyMatch.ranked(candidates, query: leaf, path: \.relativePath)
    return Array(ranked.prefix(browseRowLimit))
  }

  /// Recomputes the rendered rows, keeping the cursor on whatever the user had
  /// highlighted when that entry survives. Late search results must never move the
  /// selection out from under an in-flight arrow-key-then-Enter.
  private static func refreshBrowseRows(_ browse: inout BrowseState) {
    if browse.listsKnown {
      refreshKnownRows(&browse)
      return
    }
    browse.knownMatches = []
    let previouslySelectedID = browse.selectedEntry?.id
    browse.filteredEntries = browseRows(
      entries: browse.entries,
      searchResults: browse.searchResults,
      leaf: BrowsePath.leaf(of: browse.pathQuery)
    )
    guard !browse.filteredEntries.isEmpty else {
      browse.selectedIndex = nil
      return
    }
    let survivingIndex = previouslySelectedID.flatMap { id in
      browse.filteredEntries.firstIndex { $0.id == id }
    }
    browse.selectedIndex = survivingIndex ?? 0
  }

  /// Known mode: an empty query lists the roster in the order it was given
  /// (the current task's directory first), typed text ranks it.
  private static func refreshKnownRows(_ browse: inout BrowseState) {
    let previouslySelectedID = browse.selectedKnown?.id
    browse.filteredEntries = []
    let query = browse.pathQuery.trimmingCharacters(in: .whitespaces)
    let matches =
      query.isEmpty
      ? browse.known
      : BrowseFuzzyMatch.ranked(browse.known, query: query, path: \.searchText)
    browse.knownMatches = Array(matches.prefix(browseRowLimit))
    guard !browse.knownMatches.isEmpty else {
      browse.selectedIndex = nil
      return
    }
    let survivingIndex = previouslySelectedID.flatMap { id in
      browse.knownMatches.firstIndex { $0.id == id }
    }
    browse.selectedIndex = survivingIndex ?? 0
  }

  static func filterItems(
    items: [CommandPaletteItem],
    query: String,
    mode: PaletteMode = .commands,
    recencyByID: [CommandPaletteItem.ID: TimeInterval] = [:],
    now: Date = .now
  ) -> [CommandPaletteItem] {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    if mode == .taskSearch {
      return taskSearchRows(items: items, query: trimmed, recencyByID: recencyByID, now: now)
    }
    guard !trimmed.isEmpty else {
      switch mode {
      case .commands, .browse:
        // The empty-query commands palette shows only the non-root global
        // actions; scripts and PR actions surface once you type.
        let visibleItems = items.filter { $0.isGlobal && !$0.isRootAction }
        return prioritizeItems(items: visibleItems, recencyByID: recencyByID, now: now)
      case .taskSearch, .worktreeSwitcher, .branchSearch:
        // The switcher is a navigation surface: every worktree row is visible
        // with no query, already ordered MRU-first via `priorityTier`.
        return prioritizeItems(items: items, recencyByID: recencyByID, now: now)
      }
    }
    let scorer = CommandPaletteFuzzyScorer(query: trimmed, recencyByID: recencyByID, now: now)
    return scorer.rankedItems(from: items)
  }

  /// The always-present global actions, shown regardless of selection.
  static func globalActionItems() -> [CommandPaletteItem] {
    [
      {
        #if DEBUG
          let updateTitle = "Check Upstream Updates"
          let updateSubtitle: String? = "Fetch and show new commits from upstream"
        #else
          let updateTitle = "Check for Updates"
          let updateSubtitle: String? = nil
        #endif
        return CommandPaletteItem(
          id: CommandPaletteItemID.globalCheckForUpdates,
          title: updateTitle,
          subtitle: updateSubtitle,
          kind: .checkForUpdates
        )
      }(),
      CommandPaletteItem(
        id: CommandPaletteItemID.globalOpenSettings,
        title: "Open Settings",
        subtitle: nil,
        kind: .openSettings
      ),
      CommandPaletteItem(
        id: CommandPaletteItemID.globalOpenRepository,
        title: "Open Repository or Folder",
        subtitle: nil,
        kind: .openRepository
      ),
      CommandPaletteItem(
        id: CommandPaletteItemID.globalAddRemoteRepository,
        title: "Add Remote Repository",
        subtitle: nil,
        kind: .addRemoteRepository
      ),
      CommandPaletteItem(
        id: CommandPaletteItemID.globalNewWorktree,
        title: "New Worktree",
        subtitle: nil,
        kind: .newWorktree
      ),
      CommandPaletteItem(
        id: CommandPaletteItemID.globalRefreshWorktrees,
        title: "Refresh Worktrees",
        subtitle: nil,
        kind: .refreshWorktrees
      ),
      CommandPaletteItem(
        id: CommandPaletteItemID.globalViewArchivedWorktrees,
        title: "View Archived Worktrees",
        subtitle: nil,
        kind: .viewArchivedWorktrees
      ),
    ]
  }

  static func commandPaletteItems(
    from repositories: RepositoriesFeature.State,
    ghosttyCommands: [GhosttyCommand] = [],
    scripts: [ScriptDefinition] = [],
    runningScriptIDs: Set<UUID> = [],
    hasPendingSettleClose: Bool = false,
    now: Date = .now
  ) -> [CommandPaletteItem] {
    var items = globalActionItems()
    if repositories.selectedWorktreeID != nil {
      items.append(contentsOf: ghosttyCommandItems(ghosttyCommands))
      items.append(contentsOf: scriptItems(scripts: scripts, runningScriptIDs: runningScriptIDs))
      items.append(
        CommandPaletteItem(
          id: CommandPaletteItemID.toggleWindowMode,
          title: "Toggle Window Mode",
          subtitle: "Move the focused pane to its own window, or back",
          kind: .toggleWindowMode
        )
      )
      for command in LayoutPaletteCommand.allCases {
        items.append(
          CommandPaletteItem(
            id: CommandPaletteItemID.layoutCommand(command),
            title: command.title,
            subtitle: nil,
            kind: .layoutCommand(command)
          )
        )
      }
    }
    if let selectedWorktreeID = repositories.selectedWorktreeID,
      let repositoryID = repositories.repositoryID(containing: selectedWorktreeID),
      let pullRequest = repositories.sidebarItems[id: selectedWorktreeID]?.pullRequest,
      pullRequest.number > 0,
      pullRequest.state != .closed
    {
      let capabilities = repositories.forgeCapabilities(for: repositoryID)
      let pullRequestActions = pullRequestItems(
        pullRequest: pullRequest,
        worktreeID: selectedWorktreeID,
        repositoryID: repositoryID,
        capabilities: capabilities
      )
      items.append(contentsOf: pullRequestActions)
    }
    #if DEBUG
      items.append(contentsOf: debugToastItems())
    #endif
    if let renameBranchItem = renameBranchItem(from: repositories) {
      items.append(renameBranchItem)
    }
    items.append(contentsOf: customizeAppearanceItems(from: repositories))
    items.append(contentsOf: toggleCollapseRepositoryItems(from: repositories))
    items.append(contentsOf: settleItems(from: repositories))
    if hasPendingSettleClose { items.append(undoSettleItem) }
    items.append(contentsOf: taskTransferItems(from: repositories))
    items.append(contentsOf: resumeTaskItems(from: repositories, now: now))
    // Worktree navigation is the ⌘P switcher's job (see `worktreeSwitcherItems`);
    // the ⌘⇧P command palette lists actions only, not worktree rows. Fork
    // worktree remains an action, so it stays here.
    for row in repositories.orderedSidebarItems() {
      guard row.lifecycle == .idle, !row.isMainWorktree else { continue }
      let repositoryName = Repository.sidebarDisplayName(
        custom: repositories.sidebar.sections[row.repositoryID]?.title,
        fallback: repositories.repositoryName(for: row.repositoryID) ?? "Repository"
      )
      items.append(
        CommandPaletteItem(
          id: CommandPaletteItemID.forkWorktree(row.id),
          title: "Fork Worktree: \(row.name)",
          subtitle: repositoryName,
          kind: .forkWorktree(row.id, row.repositoryID),
        )
      )
    }
    return items
  }

  /// Settle or unsettle the selected session row, mirroring the sidebar's
  /// context menu: an active row settles (and advances), a settled one comes
  /// back. The row names the task; the pick carries no id and the app re-reads
  /// the selection when it lands. A shell-only task has no session to settle.
  static let undoSettleItem = CommandPaletteItem(
    id: CommandPaletteItemID.undoSettle,
    title: "Undo Settle",
    subtitle: "Bring back the task settled moments ago, tabs intact",
    kind: .undoSettle
  )

  static func settleItems(from repositories: RepositoriesFeature.State) -> [CommandPaletteItem] {
    guard let selection = repositories.sessionSelection,
      let row = repositories.sessionItems[id: selection],
      row.sessionKey != nil
    else {
      return []
    }
    if row.lifecycle == .active {
      return [
        CommandPaletteItem(
          id: CommandPaletteItemID.settleSelectedTask,
          title: "Settle Task: \(row.title)",
          subtitle: row.isTask ? "Close its tabs and advance to the next task" : "Close its tab and advance",
          kind: .settleSelectedTask
        )
      ]
    }
    return [
      CommandPaletteItem(
        id: CommandPaletteItemID.unsettleSelectedTask,
        title: "Unsettle Task: \(row.title)",
        subtitle: "Put it back among the active tasks",
        kind: .unsettleSelectedTask
      )
    ]
  }

  /// Merge the selected task into any other task that holds a tab, and detach
  /// the focused tab when the selected task holds one (the only way to detach
  /// a plain shell tab: sub-rows list agents only).
  static func taskTransferItems(from repositories: RepositoriesFeature.State) -> [CommandPaletteItem] {
    guard let selected = repositories.selectedTaskID, repositories.sessionItems[id: .task(selected)] != nil else {
      return []
    }
    let targets = repositories.sessionsSidebarStructure.mergeTargets
    var items = targets.filter { $0.id != selected }.map { target in
      CommandPaletteItem(
        id: CommandPaletteItemID.mergeTask(into: target.id),
        title: "Merge Task into: \(target.title)",
        subtitle: "Move this task's tabs and sessions there",
        kind: .mergeTask(selected, into: target.id)
      )
    }
    if targets.contains(where: { $0.id == selected }) {
      items.append(
        CommandPaletteItem(
          id: CommandPaletteItemID.detachFocusedTab,
          title: "Detach Tab into New Task",
          subtitle: "Move the focused tab out of this task",
          kind: .detachFocusedTab
        ))
    }
    return items
  }

  /// The most recently settled tasks, newest first, each a resume of that
  /// task on its primary. Typing "resume" lists them. The first is also
  /// offered as a root row before any typing, naming the task it will
  /// bring back; the pick carries no id and the app re-reads which task
  /// settled last when it lands.
  static func resumeTaskItems(from repositories: RepositoriesFeature.State, now: Date) -> [CommandPaletteItem] {
    let formatter = RelativeDateTimeFormatter()
    formatter.unitsStyle = .short
    let settled = repositories.recentlySettledTasks()
    var items = settled.map { task in
      CommandPaletteItem(
        id: CommandPaletteItemID.resumeTask(task.id),
        title: "Resume Task: \(task.title)",
        subtitle: "Settled \(formatter.localizedString(for: task.settledAt, relativeTo: now))",
        kind: .resumeTask(task.id)
      )
    }
    if let latest = settled.first {
      items.insert(
        CommandPaletteItem(
          id: CommandPaletteItemID.resumeMostRecentlySettledTask,
          title: "Resume Recent Task: \(latest.title)",
          subtitle: "Settled \(formatter.localizedString(for: latest.settledAt, relativeTo: now))",
          kind: .resumeMostRecentlySettledTask
        ), at: 0)
    }
    return items
  }

  /// How many settled tasks the ⌘P search lists before any typing; a
  /// query ranks every settled task.
  static let taskSearchSettledLimit = 30

  /// How many ⌘P rows a query shows. Every candidate is still ranked; only
  /// the best this many reach the list, which is all anyone scrolls through.
  static let taskSearchResultLimit = 100

  /// The query prefix that turns the ⌘P search into the worktree switcher.
  static let taskSearchWorktreePrefix = "w:"

  /// ⌘P rows: every active task in sidebar order, then the settled ones
  /// newest-settled first. The subtitle carries the directory name and the
  /// agent so the scorer can hit either; settled rows add how long ago.
  /// The selected row is flagged current so Enter on an empty query moves.
  static func taskSearchItems(from repositories: RepositoriesFeature.State, now: Date) -> [CommandPaletteItem] {
    let formatter = RelativeDateTimeFormatter()
    formatter.unitsStyle = .short
    var ownerNamesByCwd: [String: [String]] = [:]
    func subtitle(cwd: String, harness: SkillAgent?) -> String {
      let owners = ownerNamesByCwd[cwd] ?? repositories.ownerNames(forSessionCwd: cwd)
      ownerNamesByCwd[cwd] = owners
      return taskSubtitle(cwd: cwd, harness: harness, ownerNames: owners)
    }
    let activeIDs = repositories.sessionsSidebarStructure.sections.first { $0.id == .active }?.rowIDs ?? []
    let active = activeIDs.enumerated().compactMap { index, id -> CommandPaletteItem? in
      guard let row = repositories.sessionItems[id: id] else { return nil }
      return CommandPaletteItem(
        id: CommandPaletteItemID.selectTask(id),
        title: row.title,
        subtitle: subtitle(cwd: row.cwd, harness: row.harness),
        kind: .selectTask(id),
        priorityTier: index,
        isCurrentWorktree: id == repositories.sessionSelection
      )
    }
    let settled = repositories.recentlySettledTasks(limit: .max).enumerated().map { index, task in
      let ago = formatter.localizedString(for: task.settledAt, relativeTo: now)
      return CommandPaletteItem(
        id: CommandPaletteItemID.resumeTask(task.id),
        title: task.title,
        subtitle: "\(subtitle(cwd: task.cwd, harness: task.harness)) · Settled \(ago)",
        kind: .resumeTask(task.id),
        priorityTier: active.count + index
      )
    }
    return active + settled
  }

  /// `repo · worktree · dir · Agent`, each part once: a task in a
  /// subdirectory, or on a worktree named after its branch, is found by
  /// the repository and worktree it belongs to, not only by its cwd.
  private static func taskSubtitle(cwd: String, harness: SkillAgent?, ownerNames: [String]) -> String {
    let directory = URL(fileURLWithPath: cwd).lastPathComponent
    var parts = ownerNames.filter { $0 != directory }
    parts.append(directory)
    if let harness { parts.append(harness.displayName) }
    return parts.joined(separator: " · ")
  }

  /// The ⌘P list for a query. `w:` hands the rest of the query to the
  /// worktree rows alone. Otherwise active tasks are ranked among
  /// themselves and settled ones among themselves, so the two groups never
  /// interleave; worktrees whose name matches follow as a third group, and
  /// stay out of the empty-query list.
  static func taskSearchRows(
    items: [CommandPaletteItem],
    query: String,
    recencyByID: [CommandPaletteItem.ID: TimeInterval],
    now: Date
  ) -> [CommandPaletteItem] {
    let worktrees = items.filter { $0.kind.isWorktreeSelect }
    let active = items.filter { $0.kind.isSelectTask }
    let settled = items.filter { $0.kind.isResumeTask }
    func ranked(_ group: [CommandPaletteItem], _ query: String, limit: Int? = nil) -> [CommandPaletteItem] {
      guard !query.isEmpty else { return prioritizeItems(items: group, recencyByID: recencyByID, now: now) }
      return CommandPaletteFuzzyScorer(query: query, recencyByID: recencyByID, now: now)
        .rankedItems(from: group, limit: limit)
    }
    if query.lowercased().hasPrefix(taskSearchWorktreePrefix) {
      let rest = query.dropFirst(taskSearchWorktreePrefix.count).trimmingCharacters(in: .whitespaces)
      return ranked(worktrees, rest)
    }
    guard !query.isEmpty else {
      return ranked(active, "") + ranked(settled, "").prefix(taskSearchSettledLimit)
    }
    let limit = taskSearchResultLimit
    let rows =
      ranked(active, query, limit: limit) + ranked(settled, query, limit: limit)
      + ranked(worktrees, query, limit: limit)
    return Array(rows.prefix(taskSearchResultLimit))
  }

  /// The "Rename Branch" action for the selected git worktree, or `nil` when the
  /// selection isn't an idle, attached, non-folder worktree that can be renamed.
  static func renameBranchItem(from repositories: RepositoriesFeature.State) -> CommandPaletteItem? {
    guard let selectedWorktreeID = repositories.selectedWorktreeID,
      let selectedRow = repositories.sidebarItems[id: selectedWorktreeID],
      let selectedRepositoryID = repositories.repositoryID(containing: selectedWorktreeID),
      let selectedWorktree = repositories.worktree(for: selectedWorktreeID),
      !selectedRow.isFolder,
      !selectedRow.name.isEmpty,
      selectedRow.lifecycle == .idle,
      selectedWorktree.isAttached,
      !selectedWorktree.isMissing
    else {
      return nil
    }
    let repositoryName = repositories.repositoryName(for: selectedRepositoryID) ?? "Repository"
    let worktreeDisplayName =
      SidebarDisplayName.resolved(custom: selectedRow.customTitle, fallback: selectedRow.name)
      ?? selectedRow.name
    return CommandPaletteItem(
      id: CommandPaletteItemID.renameBranch(selectedWorktreeID),
      title: "Rename Branch",
      subtitle: "\(repositoryName) · \(worktreeDisplayName)",
      kind: .renameBranch(selectedWorktreeID, selectedRepositoryID)
    )
  }

  /// The "Customize Appearance" actions for the current selection. A folder or
  /// non-main worktree customizes its own row; a git selection also offers
  /// repository-level appearance (the sidebar exposes it on the section header,
  /// so from any worktree the palette is the way to reach it). Subtitles echo
  /// the sidebar's custom title and tint for each target.
  static func customizeAppearanceItems(from repositories: RepositoriesFeature.State) -> [CommandPaletteItem] {
    guard let selectedWorktreeID = repositories.selectedWorktreeID,
      let selectedRow = repositories.sidebarItems[id: selectedWorktreeID],
      let selectedRepositoryID = repositories.repositoryID(containing: selectedWorktreeID)
    else {
      return []
    }
    let section = repositories.sidebar.sections[selectedRepositoryID]
    let isGitRepository = repositories.repositories[id: selectedRepositoryID]?.isGitRepository == true

    var items: [CommandPaletteItem] = []
    // The selected row itself, unless it's a git main worktree (that maps to the
    // repository entry below). Folders are checked first since a folder row is
    // also its repository's root. Pending rows have no stable target yet,
    // mirroring the sidebar's `!lifecycle.isPending` gate.
    if selectedRow.isFolder {
      // A loaded folder row renders (and the customization sheet edits) its
      // per-row bucket, so prefer that; the section is a fallback for a remote
      // folder whose row hasn't loaded yet.
      let folderName = Repository.sidebarDisplayName(
        custom: selectedRow.customTitle ?? section?.title,
        fallback: selectedRow.name
      )
      items.append(
        CommandPaletteItem(
          id: CommandPaletteItemID.customizeWorktreeAppearance(selectedWorktreeID),
          title: "Customize Appearance",
          subtitle: folderName,
          kind: .customizeWorktreeAppearance(selectedWorktreeID, selectedRepositoryID),
          subtitleTint: selectedRow.customTint ?? section?.color
        )
      )
    } else if !selectedRow.isMainWorktree, !selectedRow.lifecycle.isPending {
      let worktreeDisplayName =
        SidebarDisplayName.resolved(custom: selectedRow.customTitle, fallback: selectedRow.name)
        ?? selectedRow.name
      items.append(
        CommandPaletteItem(
          id: CommandPaletteItemID.customizeWorktreeAppearance(selectedWorktreeID),
          title: "Customize Appearance",
          subtitle: worktreeDisplayName,
          kind: .customizeWorktreeAppearance(selectedWorktreeID, selectedRepositoryID),
          subtitleTint: selectedRow.customTint
        )
      )
    }
    // Repository-level appearance for git repos (folder repos have no section
    // header to tint). Hidden mid-removal, matching the disabled sidebar entry.
    if isGitRepository, repositories.removingRepositoryIDs[selectedRepositoryID] == nil {
      let repositoryName = repositories.repositoryName(for: selectedRepositoryID) ?? "Repository"
      items.append(
        CommandPaletteItem(
          id: CommandPaletteItemID.customizeRepositoryAppearance(selectedRepositoryID),
          title: "Customize Repository Appearance",
          subtitle: repositoryName,
          kind: .customizeRepositoryAppearance(selectedRepositoryID),
          subtitleTint: section?.color
        )
      )
    }
    return items
  }

  static func recencyRetentionIDs(
    from repositories: IdentifiedArrayOf<Repository>,
    scripts: [ScriptDefinition] = []
  ) -> [CommandPaletteItem.ID] {
    var ids = CommandPaletteItemID.globalIDs
    ids.append(CommandPaletteItemID.toggleWindowMode)
    ids.append(CommandPaletteItemID.settleSelectedTask)
    ids.append(CommandPaletteItemID.unsettleSelectedTask)
    ids.append(CommandPaletteItemID.undoSettle)
    ids.append(contentsOf: LayoutPaletteCommand.allCases.map(CommandPaletteItemID.layoutCommand))
    for repository in repositories {
      ids.append(CommandPaletteItemID.toggleCollapseRepository(repository.id))
      ids.append(contentsOf: CommandPaletteItemID.pullRequestIDs(repositoryID: repository.id))
      ids.append(CommandPaletteItemID.customizeRepositoryAppearance(repository.id))
      for worktree in repository.worktrees {
        ids.append(CommandPaletteItemID.worktreeSelect(worktree.id))
        ids.append(CommandPaletteItemID.renameBranch(worktree.id))
        ids.append(CommandPaletteItemID.customizeWorktreeAppearance(worktree.id))
      }
    }
    for script in scripts {
      ids.append(CommandPaletteItemID.runScript(script.id))
      ids.append(CommandPaletteItemID.stopScript(script.id))
    }
    return ids
  }

  /// Mode-aware item dispatch. The palette overlay calls this once per
  /// re-render; the mode comes from `State.mode` and the per-mode
  /// builders own all selection / ranking / subtitle decisions.
  static func items(
    in mode: PaletteMode,
    from repositories: RepositoriesFeature.State,
    ghosttyCommands: [GhosttyCommand] = [],
    scripts: [ScriptDefinition] = [],
    runningScriptIDs: Set<UUID> = [],
    hasPendingSettleClose: Bool = false,
    branchesByRepository: [Repository.ID: [String]] = [:],
    now: Date = .now
  ) -> [CommandPaletteItem] {
    switch mode {
    case .commands, .browse:
      return commandPaletteItems(
        from: repositories,
        ghosttyCommands: ghosttyCommands,
        scripts: scripts,
        runningScriptIDs: runningScriptIDs,
        hasPendingSettleClose: hasPendingSettleClose,
        now: now
      )
    case .taskSearch:
      #if DEBUG
        let start = ContinuousClock.now
        defer { taskSearchLogger.debug("built task search items in \(ContinuousClock.now - start)") }
      #endif
      return taskSearchItems(from: repositories, now: now) + worktreeSwitcherItems(from: repositories)
    case .worktreeSwitcher:
      return worktreeSwitcherItems(from: repositories)
    case .branchSearch:
      return branchSearchItems(from: repositories, branchesByRepository: branchesByRepository)
    }
  }

  /// Branch-search rows: every local branch of every git repository, titled by
  /// branch name with `repo · worktree · task` as subtitle, so the row answers
  /// "where is this branch's session" before Enter and the fuzzy scorer can
  /// hit any part. Current-branch rows are flagged like the switcher's current
  /// worktree so Enter with an empty query never lands on a no-op.
  static func branchSearchItems(
    from repositories: RepositoriesFeature.State,
    branchesByRepository: [Repository.ID: [String]]
  ) -> [CommandPaletteItem] {
    var items: [CommandPaletteItem] = []
    for repository in repositories.repositories where repository.isGitRepository {
      guard let branches = branchesByRepository[repository.id] else { continue }
      let section = repositories.sidebar.sections[repository.id]
      let repositoryName = Repository.sidebarDisplayName(
        custom: section?.title,
        fallback: repository.name
      )
      let currentBranch = repositories.selectedWorktreeID.flatMap { selected in
        repository.worktrees[id: selected].flatMap { repositories.sidebarItems[id: $0.id]?.branchName }
      }
      for branch in branches {
        var subtitle = [repositoryName]
        let checkedOut = repository.worktrees.first { repositories.sidebarItems[id: $0.id]?.branchName == branch }
        if let worktree = checkedOut {
          if worktree.name != repository.name { subtitle.append(worktree.name) }
          if let task = repositories.shownTaskTitle(forWorktree: worktree.id) { subtitle.append(task) }
        }
        items.append(
          CommandPaletteItem(
            id: "branch.\(repository.id).\(branch)",
            title: branch,
            subtitle: subtitle.joined(separator: " · "),
            kind: .branchSelect(repository.id, branch: branch),
            isCurrentWorktree: branch == currentBranch,
            worktreeStyle: .init(
              titleTint: nil,
              repoTint: section?.color,
              hostInfo: repository.host?.displayAuthority,
              icon: .pullRequest(.branch, checkBadge: nil)
            )
          )
        )
      }
    }
    return items
  }

  /// Worktree switcher items. Order: `worktreeMRU` entries first in recency
  /// order (most-recent-first), then any remaining idle worktree in sidebar
  /// order. `priorityTier` carries the ordinal so `prioritizeItems` keeps MRU
  /// order with an empty query; a typed query then hits the worktree-name title
  /// or the repo-name subtitle. The current worktree is rendered but flagged
  /// `isCurrentWorktree` so the overlay skips it for the default selection.
  static func worktreeSwitcherItems(
    from repositories: RepositoriesFeature.State
  ) -> [CommandPaletteItem] {
    let mruRank: [Worktree.ID: Int] = Dictionary(
      repositories.worktreeMRU.enumerated().map { ($1, $0) },
      uniquingKeysWith: { first, _ in first }
    )
    let currentWorktreeID = repositories.selectedWorktreeID
    let idleRows = repositories.orderedSidebarItems().filter { $0.lifecycle == .idle }
    let ordered =
      idleRows.enumerated().sorted { lhs, rhs in
        switch (mruRank[lhs.element.id], mruRank[rhs.element.id]) {
        case (let lhsRank?, let rhsRank?): return lhsRank < rhsRank
        case (_?, nil): return true
        case (nil, _?): return false
        case (nil, nil): return lhs.offset < rhs.offset
        }
      }
      .map(\.element)

    return ordered.enumerated().map { index, row in
      let section = repositories.sidebar.sections[row.repositoryID]
      let resolvedRepositoryName = repositories.repositoryName(for: row.repositoryID)
      if resolvedRepositoryName == nil {
        commandPaletteLogger.warning(
          "Worktree switcher row \(row.id) resolved no repository name for \(row.repositoryID)."
        )
      }
      // Mirror the sidebar: the repo's custom color / title live on the sidebar
      // section (`repositoryAccent` is unused), a per-worktree override on the
      // row. Git rows tint the worktree name over the repo name; folders collapse
      // to their own name with no subtitle; the host stays a distinct badge.
      let repoColor = section?.color
      let repositoryName = resolvedRepositoryName ?? "Repository"
      let hostInfo = row.host?.displayAuthority
      // Mirror the sidebar's leading glyph. Missing wins over folder wins over
      // the pull-request icon, matching `IconContent`; rows are idle-only here.
      // A pull request whose head branch no longer matches the worktree is
      // treated as none, mirroring `WorktreePullRequestDisplay`'s stale guard.
      let matchedPullRequest = row.pullRequest.flatMap { pullRequest in
        pullRequest.headRefName == nil || pullRequest.headRefName == row.branchName ? pullRequest : nil
      }
      let icon: CommandPaletteItem.WorktreeRowIcon =
        row.isMissing
        ? .missing
        : row.isFolder
          ? .folder
          : .pullRequest(
            SidebarPullRequestIcon.resolve(matchedPullRequest),
            checkBadge: SidebarCheckBadgeState.resolve(matchedPullRequest)
          )
      let title: String
      let subtitle: String?
      let style: CommandPaletteItem.WorktreeRowStyle
      if row.isFolder {
        // Fall back to the row's own name (never a generic constant) so a
        // not-yet-loaded remote folder stays identifiable as its whole title.
        title = Repository.sidebarDisplayName(
          custom: row.customTitle ?? section?.title,
          fallback: resolvedRepositoryName ?? row.name
        )
        subtitle = nil
        style = .init(titleTint: repoColor ?? row.customTint, repoTint: nil, hostInfo: hostInfo, icon: icon)
      } else {
        title = SidebarDisplayName.resolved(custom: row.customTitle, fallback: row.name) ?? row.name
        subtitle = repositoryName
        style = .init(titleTint: row.customTint, repoTint: repoColor, hostInfo: hostInfo, icon: icon)
      }
      return CommandPaletteItem(
        id: CommandPaletteItemID.worktreeSelect(row.id),
        title: title,
        subtitle: subtitle,
        kind: .worktreeSelect(row.id),
        priorityTier: index,
        isCurrentWorktree: row.id == currentWorktreeID,
        worktreeStyle: style
      )
    }
  }
}

private func pullRequestItems(
  pullRequest: ForgePullRequest,
  worktreeID: Worktree.ID,
  repositoryID: Repository.ID,
  capabilities: ForgeCapabilities
) -> [CommandPaletteItem] {
  let vocabulary = capabilities.vocabulary
  let isOpen = pullRequest.state == .open
  let isDraft = pullRequest.isDraft
  let mergeReadiness = PullRequestMergeReadiness(pullRequest: pullRequest)
  let checks = pullRequest.statusCheckRollup?.checks ?? []
  let breakdown = PullRequestCheckBreakdown(checks: checks)
  let hasFailingChecks = breakdown.failed > 0
  // Permissive on purpose: merge stays offered while mergeability is still
  // computing; only a confirmed block hides it.
  let canMerge = isOpen && !isDraft && mergeReadiness.blockingReason == nil

  func makeReadyItem() -> CommandPaletteItem? {
    guard isOpen && isDraft && capabilities.canMarkReady else { return nil }
    return CommandPaletteItem(
      id: CommandPaletteItemID.pullRequestReady(repositoryID),
      title: "Mark \(vocabulary.abbreviation) Ready for Review",
      subtitle: pullRequest.title,
      kind: .markPullRequestReady(worktreeID),
      priorityTier: 0
    )
  }

  func makeFailingItems() -> [CommandPaletteItem] {
    guard isOpen && hasFailingChecks else { return [] }
    let hasFailingCheckWithDetails = checks.contains { $0.checkState == .failure && $0.detailsUrl != nil }
    let leadingTier = isDraft ? 1 : 0
    let followupTier = leadingTier + 1
    var failingItems: [CommandPaletteItem] = []
    if hasFailingCheckWithDetails {
      failingItems.append(
        CommandPaletteItem(
          id: CommandPaletteItemID.pullRequestCopyFailingJobURL(repositoryID),
          title: "Copy failing job URL",
          subtitle: pullRequest.title,
          kind: .copyFailingJobURL(worktreeID),
          priorityTier: leadingTier
        )
      )
    }
    if capabilities.canCopyCIFailureLogs {
      failingItems.append(
        CommandPaletteItem(
          id: CommandPaletteItemID.pullRequestCopyCiLogs(repositoryID),
          title: "Copy CI Failure Logs",
          subtitle: pullRequest.title,
          kind: .copyCiFailureLogs(worktreeID),
          priorityTier: hasFailingCheckWithDetails ? followupTier : leadingTier
        )
      )
    }
    if capabilities.canRerunChecks {
      failingItems.append(
        CommandPaletteItem(
          id: CommandPaletteItemID.pullRequestRerunFailedJobs(repositoryID),
          title: "Re-run Failed Jobs",
          subtitle: pullRequest.title,
          kind: .rerunFailedJobs(worktreeID),
          priorityTier: followupTier
        )
      )
    }
    if hasFailingCheckWithDetails {
      failingItems.append(
        CommandPaletteItem(
          id: CommandPaletteItemID.pullRequestOpenFailingCheck(repositoryID),
          title: "Open Failing Check Details",
          subtitle: pullRequest.title,
          kind: .openFailingCheckDetails(worktreeID),
          priorityTier: followupTier
        )
      )
    }
    return failingItems
  }

  var items: [CommandPaletteItem] = [
    makeOpenPullRequestItem(
      pullRequestTitle: pullRequest.title, repositoryID: repositoryID,
      worktreeID: worktreeID, vocabulary: vocabulary)
  ]

  if let readyItem = makeReadyItem() {
    items.append(readyItem)
  }

  items.append(contentsOf: makeFailingItems())

  if let mergeItem = makeMergePullRequestItem(
    canMerge: canMerge,
    breakdown: breakdown,
    repositoryID: repositoryID,
    worktreeID: worktreeID,
    vocabulary: vocabulary
  ) {
    items.append(mergeItem)
  }

  if let closeItem = makeClosePullRequestItem(
    isOpen: isOpen,
    repositoryID: repositoryID,
    worktreeID: worktreeID,
    pullRequestTitle: pullRequest.title,
    vocabulary: vocabulary
  ) {
    items.append(closeItem)
  }

  return items
}

private func makeOpenPullRequestItem(
  pullRequestTitle: String,
  repositoryID: Repository.ID,
  worktreeID: Worktree.ID,
  vocabulary: ForgeVocabulary
) -> CommandPaletteItem {
  CommandPaletteItem(
    id: CommandPaletteItemID.pullRequestOpen(repositoryID),
    title: "Open \(vocabulary.abbreviation) on \(vocabulary.destinationName)",
    subtitle: pullRequestTitle,
    kind: .openPullRequest(worktreeID),
    priorityTier: 2
  )
}

private func makeMergePullRequestItem(
  canMerge: Bool,
  breakdown: PullRequestCheckBreakdown,
  repositoryID: Repository.ID,
  worktreeID: Worktree.ID,
  vocabulary: ForgeVocabulary
) -> CommandPaletteItem? {
  guard canMerge else { return nil }
  let successfulChecks = breakdown.passed
  let successfulChecksLabel =
    successfulChecks == 1
    ? "1 successful check"
    : "\(successfulChecks) successful checks"
  return CommandPaletteItem(
    id: CommandPaletteItemID.pullRequestMerge(repositoryID),
    title: "Merge \(vocabulary.abbreviation)",
    subtitle: "Merge Ready - \(successfulChecksLabel)",
    kind: .mergePullRequest(worktreeID),
    priorityTier: 0
  )
}

private func makeClosePullRequestItem(
  isOpen: Bool,
  repositoryID: Repository.ID,
  worktreeID: Worktree.ID,
  pullRequestTitle: String,
  vocabulary: ForgeVocabulary
) -> CommandPaletteItem? {
  guard isOpen else { return nil }
  return CommandPaletteItem(
    id: CommandPaletteItemID.pullRequestClose(repositoryID),
    title: "Close \(vocabulary.abbreviation)",
    subtitle: pullRequestTitle,
    kind: .closePullRequest(worktreeID),
    priorityTier: 1
  )
}

#if DEBUG
  private func debugToastItems() -> [CommandPaletteItem] {
    [
      CommandPaletteItem(
        id: "debug.toast.inProgress",
        title: "[Debug] Toast: In Progress",
        subtitle: "Simulates an in-progress toast",
        kind: .debugTestToast(.inProgress("Merging pull request…"))
      ),
      CommandPaletteItem(
        id: "debug.toast.success",
        title: "[Debug] Toast: Success",
        subtitle: "Simulates a success toast",
        kind: .debugTestToast(.success("Pull request merged"))
      ),
    ]
  }
#endif

private enum CommandPaletteItemID {
  static let ghosttyPrefix = "ghostty."
  static let globalCheckForUpdates = "global.check-for-updates"
  static let globalOpenSettings = "global.open-settings"
  static let globalOpenRepository = "global.open-repository"
  static let globalAddRemoteRepository = "global.add-remote-repository"
  static let globalNewWorktree = "global.new-worktree"
  static let globalRefreshWorktrees = "global.refresh-worktrees"
  static let globalViewArchivedWorktrees = "global.view-archived-worktrees"
  static let toggleWindowMode = "worktree.toggle-window-mode"

  static func layoutCommand(_ command: LayoutPaletteCommand) -> CommandPaletteItem.ID {
    "worktree.layout.\(command.rawValue)"
  }

  static var globalIDs: [CommandPaletteItem.ID] {
    [
      globalCheckForUpdates,
      globalOpenSettings,
      globalOpenRepository,
      globalAddRemoteRepository,
      globalNewWorktree,
      globalRefreshWorktrees,
      globalViewArchivedWorktrees,
    ]
  }

  static func worktreeSelect(_ worktreeID: Worktree.ID) -> CommandPaletteItem.ID {
    "worktree.\(worktreeID).select"
  }

  static func renameBranch(_ worktreeID: Worktree.ID) -> CommandPaletteItem.ID {
    "worktree.\(worktreeID).rename-branch"
  }

  static func customizeRepositoryAppearance(_ repositoryID: Repository.ID) -> CommandPaletteItem.ID {
    "repository.\(repositoryID).customize-appearance"
  }

  static func customizeWorktreeAppearance(_ worktreeID: Worktree.ID) -> CommandPaletteItem.ID {
    "worktree.\(worktreeID).customize-appearance"
  }

  static func forkWorktree(_ worktreeID: Worktree.ID) -> CommandPaletteItem.ID {
    "worktree.\(worktreeID).fork"
  }

  static func mergeTask(into target: LayoutID) -> CommandPaletteItem.ID {
    "task.\(target.persistenceKey).merge-into"
  }

  static let detachFocusedTab: CommandPaletteItem.ID = "task.detach-focused-tab"

  static let resumeMostRecentlySettledTask: CommandPaletteItem.ID = "task.resume-recent"

  static let settleSelectedTask: CommandPaletteItem.ID = "task.settle-selected"
  static let undoSettle: CommandPaletteItem.ID = "task.undo-settle"

  static let unsettleSelectedTask: CommandPaletteItem.ID = "task.unsettle-selected"

  static func resumeTask(_ rowID: SessionRowID) -> CommandPaletteItem.ID {
    "\(rowID.sortKey).resume"
  }

  static func selectTask(_ rowID: SessionRowID) -> CommandPaletteItem.ID {
    "\(rowID.sortKey).select"
  }

  static func ghosttyCommand(_ command: GhosttyCommand) -> CommandPaletteItem.ID {
    "\(ghosttyPrefix)\(command.action)|\(command.title)"
  }

  static func toggleCollapseRepository(_ repositoryID: Repository.ID) -> CommandPaletteItem.ID {
    "repository.\(repositoryID).toggle-collapse"
  }

  static func pullRequestIDs(repositoryID: Repository.ID) -> [CommandPaletteItem.ID] {
    [
      pullRequestOpen(repositoryID),
      pullRequestReady(repositoryID),
      pullRequestCopyFailingJobURL(repositoryID),
      pullRequestCopyCiLogs(repositoryID),
      pullRequestRerunFailedJobs(repositoryID),
      pullRequestOpenFailingCheck(repositoryID),
      pullRequestMerge(repositoryID),
      pullRequestClose(repositoryID),
    ]
  }

  static func pullRequestOpen(_ repositoryID: Repository.ID) -> CommandPaletteItem.ID {
    "pr.\(repositoryID).open"
  }

  static func pullRequestReady(_ repositoryID: Repository.ID) -> CommandPaletteItem.ID {
    "pr.\(repositoryID).ready"
  }

  static func pullRequestCopyFailingJobURL(_ repositoryID: Repository.ID) -> CommandPaletteItem.ID {
    "pr.\(repositoryID).copy-failing-job-url"
  }

  static func pullRequestCopyCiLogs(_ repositoryID: Repository.ID) -> CommandPaletteItem.ID {
    "pr.\(repositoryID).copy-ci-logs"
  }

  static func pullRequestRerunFailedJobs(_ repositoryID: Repository.ID) -> CommandPaletteItem.ID {
    "pr.\(repositoryID).rerun-failed-jobs"
  }

  static func pullRequestOpenFailingCheck(_ repositoryID: Repository.ID) -> CommandPaletteItem.ID {
    "pr.\(repositoryID).open-failing-check"
  }

  static func pullRequestMerge(_ repositoryID: Repository.ID) -> CommandPaletteItem.ID {
    "pr.\(repositoryID).merge"
  }

  static func pullRequestClose(_ repositoryID: Repository.ID) -> CommandPaletteItem.ID {
    "pr.\(repositoryID).close"
  }

  static func runScript(_ scriptID: UUID) -> CommandPaletteItem.ID {
    "script.\(scriptID).run"
  }

  static func stopScript(_ scriptID: UUID) -> CommandPaletteItem.ID {
    "script.\(scriptID).stop"
  }
}

private func prioritizeItems(
  items: [CommandPaletteItem],
  recencyByID: [CommandPaletteItem.ID: TimeInterval],
  now: Date
) -> [CommandPaletteItem] {
  let scored = items.enumerated().map { index, item in
    (item: item, index: index, recency: commandPaletteRecencyScore(item, recencyByID: recencyByID, now: now))
  }
  let sorted = scored.sorted { left, right in
    if left.item.priorityTier != right.item.priorityTier {
      return left.item.priorityTier < right.item.priorityTier
    }
    if left.item.priorityTier < CommandPaletteItem.defaultPriorityTier, left.recency != right.recency {
      return left.recency > right.recency
    }
    return left.index < right.index
  }
  return sorted.map(\.item)
}

private func commandPaletteRecencyScore(
  _ item: CommandPaletteItem,
  recencyByID: [CommandPaletteItem.ID: TimeInterval],
  now: Date
) -> Double {
  guard let lastActivated = recencyByID[item.id] else { return 0 }
  let ageSeconds = max(0, now.timeIntervalSince1970 - lastActivated)
  let ageDays = ageSeconds / 86_400
  let cappedAgeDays = min(ageDays, 30)
  return pow(0.5, cappedAgeDays / 7)
}

extension CommandPaletteFeature.Delegate {
  /// The delegate an activated item resolves to, or `nil` for a kind the reducer handles
  /// itself: `.openRepository` switches the palette into browse mode and never leaves it.
  static func resolve(for kind: CommandPaletteItem.Kind) -> Self? {
    switch kind {
    case .worktreeSelect, .branchSelect, .newWorktree, .forkWorktree, .removeWorktree, .archiveWorktree,
      .viewArchivedWorktrees, .refreshWorktrees:
      return worktreeAction(for: kind)!
    case .checkForUpdates:
      return .checkForUpdates
    case .openSettings:
      return .openSettings
    case .openRepository:
      return nil
    case .addRemoteRepository:
      return .addRemoteRepository
    case .renameBranch, .customizeRepositoryAppearance, .customizeWorktreeAppearance, .toggleWindowMode,
      .layoutCommand:
      return selectedEntryDelegateAction(for: kind)!
    case .ghosttyCommand(let action):
      return .ghosttyCommand(action)
    case .toggleCollapseRepository(let repositoryID):
      return .toggleCollapseRepository(repositoryID)
    case .openPullRequest,
      .markPullRequestReady,
      .mergePullRequest,
      .closePullRequest,
      .copyFailingJobURL,
      .copyCiFailureLogs,
      .rerunFailedJobs,
      .openFailingCheckDetails:
      return pullRequestDelegateAction(for: kind)!
    case .runScript, .stopScript:
      return scriptDelegateAction(for: kind)!
    case .mergeTask, .detachFocusedTab, .resumeMostRecentlySettledTask, .resumeTask, .selectTask, .settleSelectedTask,
      .unsettleSelectedTask, .undoSettle:
      return taskAction(for: kind)!
    #if DEBUG
      case .debugTestToast(let toast):
        return .debugTestToast(toast)
    #endif
    }
  }

  /// Delegates for the worktree and branch rows: selecting, creating, forking,
  /// removing, archiving and refreshing them.
  private static func worktreeAction(for kind: CommandPaletteItem.Kind) -> Self? {
    switch kind {
    case .worktreeSelect(let id):
      return .selectWorktree(id)
    case .branchSelect(let repositoryID, let branch):
      return .selectBranch(repositoryID, branch: branch)
    case .newWorktree:
      return .newWorktree
    case .forkWorktree(let worktreeID, let repositoryID):
      return .forkWorktree(worktreeID, repositoryID)
    case .removeWorktree(let worktreeID, let repositoryID):
      return .removeWorktree(worktreeID, repositoryID)
    case .archiveWorktree(let worktreeID, let repositoryID):
      return .archiveWorktree(worktreeID, repositoryID)
    case .viewArchivedWorktrees:
      return .viewArchivedWorktrees
    case .refreshWorktrees:
      return .refreshWorktrees
    default:
      return nil
    }
  }

  /// Delegates for the task rows: moving tabs between tasks and bringing a
  /// task to the front or back from settled.
  private static func taskAction(for kind: CommandPaletteItem.Kind) -> Self? {
    switch kind {
    case .mergeTask(let source, let target):
      return .mergeTask(source, into: target)
    case .detachFocusedTab:
      return .detachFocusedTab
    case .resumeMostRecentlySettledTask:
      return .resumeMostRecentlySettledTask
    case .settleSelectedTask:
      return .settleSelectedTask
    case .undoSettle:
      return .undoSettle
    case .unsettleSelectedTask:
      return .unsettleSelectedTask
    case .resumeTask(let rowID), .selectTask(let rowID):
      return .activateTask(rowID)
    default:
      return nil
    }
  }
}

/// Delegates for actions that mutate the selected sidebar entry (rename or
/// customize its appearance), grouped so the main dispatch stays under the
/// cyclomatic-complexity limit.
private func selectedEntryDelegateAction(
  for kind: CommandPaletteItem.Kind
) -> CommandPaletteFeature.Delegate? {
  switch kind {
  case .renameBranch(let worktreeID, let repositoryID):
    return .renameBranch(worktreeID, repositoryID)
  case .customizeRepositoryAppearance(let repositoryID):
    return .customizeRepositoryAppearance(repositoryID)
  case .customizeWorktreeAppearance(let worktreeID, let repositoryID):
    return .customizeWorktreeAppearance(worktreeID, repositoryID)
  case .toggleWindowMode:
    return .toggleWindowMode
  case .layoutCommand(let command):
    return .layoutCommand(command)
  case .checkForUpdates, .openRepository, .addRemoteRepository, .worktreeSelect, .branchSelect,
    .openSettings, .newWorktree, .forkWorktree, .removeWorktree, .archiveWorktree,
    .viewArchivedWorktrees, .refreshWorktrees, .ghosttyCommand, .toggleCollapseRepository,
    .openPullRequest, .markPullRequestReady, .mergePullRequest,
    .closePullRequest, .copyFailingJobURL, .copyCiFailureLogs, .rerunFailedJobs,
    .openFailingCheckDetails, .runScript, .stopScript, .mergeTask, .detachFocusedTab, .resumeMostRecentlySettledTask,
    .resumeTask, .selectTask, .settleSelectedTask, .unsettleSelectedTask, .undoSettle:
    return nil
  #if DEBUG
    case .debugTestToast:
      return nil
  #endif
  }
}

private func scriptDelegateAction(
  for kind: CommandPaletteItem.Kind
) -> CommandPaletteFeature.Delegate? {
  switch kind {
  case .runScript(let definition):
    return .runScript(definition)
  case .stopScript(let scriptID, let name):
    return .stopScript(scriptID, name: name)
  default:
    return nil
  }
}

private func pullRequestDelegateAction(
  for kind: CommandPaletteItem.Kind
) -> CommandPaletteFeature.Delegate? {
  switch kind {
  case .openPullRequest(let worktreeID):
    return .openPullRequest(worktreeID)
  case .markPullRequestReady(let worktreeID):
    return .markPullRequestReady(worktreeID)
  case .mergePullRequest(let worktreeID):
    return .mergePullRequest(worktreeID)
  case .closePullRequest(let worktreeID):
    return .closePullRequest(worktreeID)
  case .copyFailingJobURL(let worktreeID):
    return .copyFailingJobURL(worktreeID)
  case .copyCiFailureLogs(let worktreeID):
    return .copyCiFailureLogs(worktreeID)
  case .rerunFailedJobs(let worktreeID):
    return .rerunFailedJobs(worktreeID)
  case .openFailingCheckDetails(let worktreeID):
    return .openFailingCheckDetails(worktreeID)
  case .layoutCommand,
    .worktreeSelect,
    .branchSelect,
    .checkForUpdates,
    .openSettings,
    .newWorktree,
    .forkWorktree,
    .openRepository,
    .addRemoteRepository,
    .removeWorktree,
    .archiveWorktree,
    .renameBranch,
    .customizeRepositoryAppearance,
    .customizeWorktreeAppearance,
    .viewArchivedWorktrees,
    .refreshWorktrees,
    .ghosttyCommand,
    .toggleWindowMode,
    .toggleCollapseRepository,
    .runScript,
    .stopScript,
    .mergeTask,
    .detachFocusedTab,
    .resumeMostRecentlySettledTask,
    .resumeTask,
    .selectTask,
    .settleSelectedTask,
    .unsettleSelectedTask,
    .undoSettle:
    return nil
  #if DEBUG
    case .debugTestToast:
      return nil
  #endif
  }
}

private func scriptItems(
  scripts: [ScriptDefinition],
  runningScriptIDs: Set<UUID>
) -> [CommandPaletteItem] {
  var items: [CommandPaletteItem] = []
  for script in scripts {
    let trimmed = script.command.trimmingCharacters(in: .whitespacesAndNewlines)
    if runningScriptIDs.contains(script.id) {
      items.append(
        CommandPaletteItem(
          id: CommandPaletteItemID.stopScript(script.id),
          title: "Stop: \(script.displayName)",
          subtitle: nil,
          kind: .stopScript(script.id, name: script.displayName),
          priorityTier: 0
        )
      )
    } else if trimmed.isEmpty {
      // Surface unconfigured scripts as discoverable entries; picking one
      // navigates to the settings pane (handled in `runNamedScript`).
      items.append(
        CommandPaletteItem(
          id: CommandPaletteItemID.runScript(script.id),
          title: "Configure: \(script.displayName)",
          subtitle: "No command, opens Settings.",
          kind: .runScript(script),
          priorityTier: CommandPaletteItem.defaultPriorityTier + 50
        )
      )
    } else {
      items.append(
        CommandPaletteItem(
          id: CommandPaletteItemID.runScript(script.id),
          title: "Run: \(script.displayName)",
          subtitle: nil,
          kind: .runScript(script)
        )
      )
    }
  }
  return items
}

private func toggleCollapseRepositoryItems(
  from repositories: RepositoriesFeature.State
) -> [CommandPaletteItem] {
  repositories.repositories.compactMap { repository in
    guard repository.isGitRepository else { return nil }
    let isCollapsed = repositories.sidebar.sections[repository.id]?.collapsed ?? false
    let actionTitle = isCollapsed ? "Expand" : "Collapse"
    return CommandPaletteItem(
      id: CommandPaletteItemID.toggleCollapseRepository(repository.id),
      title: "\(actionTitle) \(repository.name)",
      subtitle: "Toggle sidebar section",
      kind: .toggleCollapseRepository(repository.id)
    )
  }
}

private func ghosttyCommandItems(_ commands: [GhosttyCommand]) -> [CommandPaletteItem] {
  var items: [CommandPaletteItem] = []
  items.reserveCapacity(commands.count)
  for command in commands {
    // Topology and search entries are owned by the app's own menus and chords;
    // their surface-emitted actions are ignored, so drop the Ghostty entries.
    guard !command.isTopologyCommand, !command.isSearchCommand else { continue }
    let subtitle = command.description.trimmingCharacters(in: .whitespacesAndNewlines)
    items.append(
      CommandPaletteItem(
        id: CommandPaletteItemID.ghosttyCommand(command),
        title: command.title,
        subtitle: subtitle.isEmpty ? nil : subtitle,
        kind: .ghosttyCommand(command.action),
        priorityTier: CommandPaletteItem.defaultPriorityTier + 100
      )
    )
  }
  return items
}

extension CommandPaletteFeature.State {
  /// Resets to the closed-palette invariant: no query, no selection, back to
  /// `.commands`. Callers own the `isPresented` transition.
  mutating func resetForDismiss() {
    query = ""
    selectedIndex = nil
    mode = .commands
    browse = CommandPaletteFeature.BrowseState()
  }
}

private func loadRecency(into state: inout CommandPaletteFeature.State) {
  @Shared(.appStorage("commandPaletteItemRecency")) var recency: [String: Double] = [:]
  state.recencyByItemID = recency
}

private func saveRecency(_ recencyByItemID: [CommandPaletteItem.ID: TimeInterval]) {
  @Shared(.appStorage("commandPaletteItemRecency")) var recency: [String: Double] = [:]
  $recency.withLock {
    $0 = recencyByItemID
  }
}

private nonisolated let taskSearchLogger = SupaLogger("CommandPalette")

private struct CommandPaletteFuzzyScorer {
  private struct PreparedQueryPiece {
    let normalized: String
    let normalizedLowercase: String
    let expectContiguousMatch: Bool
    let chars: [Character]
    let lowerChars: [Character]

    init(normalized: String, normalizedLowercase: String, expectContiguousMatch: Bool) {
      self.normalized = normalized
      self.normalizedLowercase = normalizedLowercase
      self.expectContiguousMatch = expectContiguousMatch
      self.chars = Array(normalized)
      self.lowerChars = Array(normalizedLowercase)
    }
  }

  /// A title or subtitle split into characters once per item, instead of
  /// once per scoring pass over it.
  private struct SearchTarget {
    let text: String
    let lower: String
    let chars: [Character]
    let lowerChars: [Character]

    init(_ text: String) {
      self.text = text
      self.lower = text.lowercased()
      self.chars = Array(text)
      self.lowerChars = Array(lower)
    }
  }

  private struct PreparedQuery {
    let piece: PreparedQueryPiece
    let values: [PreparedQueryPiece]?
  }

  private struct Match {
    var start: Int
    var end: Int
  }

  private struct ItemScore {
    var score: Int
    var labelMatch: [Match]?
    var descriptionMatch: [Match]?
  }

  /// Everything `compare` reads, measured once per match so sorting
  /// compares integers and cached strings instead of re-counting text.
  private struct ScoredItem {
    let item: CommandPaletteItem
    let score: ItemScore
    let recencyScore: Double
    let index: Int
    let titleLength: Int
    let subtitleLength: Int
    let titleLower: String
    let subtitleLower: String?
  }

  // Ranking tiers, highest to lowest. The whole point is that match *quality*
  // dominates: a direct (prefix/substring) hit always outranks a scattered
  // fuzzy hit, and a direct hit on the subtitle (e.g. a repo name) outranks a
  // scattered hit on the title (fuzzy must never beat direct). Adjacent tiers
  // are spaced by at least `maxIntraTierScore + 1`, and every in-tier score is
  // clamped to `maxIntraTierScore`, so a single query piece can never bleed into
  // the tier above. Multi-word queries sum per-piece tiered scores, so this
  // strict ordering is a single-piece guarantee.
  private static let maxIntraTierScore = (1 << 14) - 1
  private static let labelPrefixScoreThreshold = 1 << 17
  private static let labelSubstringScoreThreshold = (1 << 16) + (1 << 15)
  private static let subtitleDirectScoreThreshold = (1 << 16) + (1 << 14)
  private static let labelScoreThreshold = 1 << 16

  private let query: PreparedQuery
  private let allowNonContiguousMatches: Bool
  private let recencyByID: [CommandPaletteItem.ID: TimeInterval]
  private let now: Date

  init(
    query: String,
    recencyByID: [CommandPaletteItem.ID: TimeInterval],
    now: Date,
    allowNonContiguousMatches: Bool = true
  ) {
    self.query = Self.prepareQuery(query)
    self.allowNonContiguousMatches = allowNonContiguousMatches
    self.recencyByID = recencyByID
    self.now = now
  }

  func rankedItems(from items: [CommandPaletteItem]) -> [CommandPaletteItem] {
    rankedItems(from: items, limit: nil)
  }

  /// The best `limit` matches in order, or all of them when `limit` is nil.
  /// A capped list keeps only the current best `limit` while scanning, so a
  /// broad query over thousands of rows never sorts the ones that can't show.
  func rankedItems(from items: [CommandPaletteItem], limit: Int?) -> [CommandPaletteItem] {
    var best: [ScoredItem] = []
    for (index, item) in items.enumerated() {
      guard let scored = scoredItem(item, index: index) else { continue }
      guard let limit else {
        best.append(scored)
        continue
      }
      if best.count == limit, let last = best.last, compare(scored, last) >= 0 { continue }
      best.insert(scored, at: insertionIndex(of: scored, in: best))
      if best.count > limit { best.removeLast() }
    }
    if limit == nil { best.sort { compare($0, $1) < 0 } }
    return best.map(\.item)
  }

  private func insertionIndex(of scored: ScoredItem, in sorted: [ScoredItem]) -> Int {
    var low = 0
    var high = sorted.count
    while low < high {
      let mid = (low + high) / 2
      if compare(sorted[mid], scored) <= 0 { low = mid + 1 } else { high = mid }
    }
    return low
  }

  private func scoredItem(_ item: CommandPaletteItem, index: Int) -> ScoredItem? {
    guard !query.piece.normalized.isEmpty else { return nil }
    let label = SearchTarget(item.title)
    let description = item.subtitle.map(SearchTarget.init)
    let score = scoreItem(label: label, description: description)
    guard score.score > 0 else { return nil }
    return ScoredItem(
      item: item,
      score: score,
      recencyScore: recencyScore(for: item),
      index: index,
      titleLength: label.chars.count,
      subtitleLength: description?.chars.count ?? 0,
      titleLower: label.lower,
      subtitleLower: description?.lower
    )
  }

  private func scoreItem(label: SearchTarget, description: SearchTarget?) -> ItemScore {
    if let values = query.values, !values.isEmpty {
      return scoreItemMultiple(label: label, description: description, query: values)
    }

    return scoreItemSingle(label: label, description: description, query: query.piece)
  }

  private func scoreItemMultiple(
    label: SearchTarget,
    description: SearchTarget?,
    query: [PreparedQueryPiece]
  ) -> ItemScore {
    var totalScore = 0
    var totalLabelMatches: [Match] = []
    var totalDescriptionMatches: [Match] = []

    for piece in query {
      let score = scoreItemSingle(label: label, description: description, query: piece)
      if score.score == 0 {
        return ItemScore(score: 0, labelMatch: nil, descriptionMatch: nil)
      }
      totalScore += score.score
      if let labelMatch = score.labelMatch {
        totalLabelMatches.append(contentsOf: labelMatch)
      }
      if let descriptionMatch = score.descriptionMatch {
        totalDescriptionMatches.append(contentsOf: descriptionMatch)
      }
    }

    return ItemScore(
      score: totalScore,
      labelMatch: normalizeMatches(totalLabelMatches),
      descriptionMatch: normalizeMatches(totalDescriptionMatches)
    )
  }

  private func scoreItemSingle(
    label: SearchTarget,
    description: SearchTarget?,
    query: PreparedQueryPiece
  ) -> ItemScore {
    let allowNonContiguous = allowNonContiguousMatches && !query.expectContiguousMatch

    let (labelScore, labelPositions) = scoreFuzzy(
      target: label,
      query: query,
      allowNonContiguousMatches: allowNonContiguous
    )
    if labelScore > 0 {
      // Title matched. A direct hit (prefix, then contiguous substring) is
      // ranked into a strictly higher tier than a scattered subsequence hit.
      if let labelPrefixMatch = matchesPrefix(query: query.normalizedLowercase, target: label) {
        return tieredScore(
          tier: Self.labelPrefixScoreThreshold,
          intra: lengthBoost(query: query, target: label) + labelScore,
          labelMatch: labelPrefixMatch,
          descriptionMatch: nil
        )
      }
      if let labelSubstringMatch = matchesSubstring(query: query, target: label) {
        // No length boost inside non-prefix tiers: equal-quality matches stay
        // tied on score so recency (MRU) decides them, see `compare`.
        return tieredScore(
          tier: Self.labelSubstringScoreThreshold,
          intra: labelScore,
          labelMatch: labelSubstringMatch,
          descriptionMatch: nil
        )
      }
      // The title matched only as a scattered subsequence. A direct subtitle hit
      // (the repo name) still outranks that, so check it before settling for the
      // scattered-title tier; otherwise a query that both scatter-matches the
      // worktree name and directly matches the repo name is buried in the
      // scattered band instead of ranking as the clean repo match it is.
      if let description, let subtitleDirectMatch = directMatch(target: description, query: query) {
        let (subtitleScore, _) = scoreFuzzy(
          target: description,
          query: query,
          allowNonContiguousMatches: allowNonContiguous
        )
        return tieredScore(
          tier: Self.subtitleDirectScoreThreshold,
          intra: subtitleScore,
          labelMatch: createMatches(labelPositions),
          descriptionMatch: subtitleDirectMatch
        )
      }
      return tieredScore(
        tier: Self.labelScoreThreshold,
        intra: labelScore,
        labelMatch: createMatches(labelPositions),
        descriptionMatch: nil
      )
    }

    if let description {
      let (descriptionScore, descriptionPositions) = scoreFuzzy(
        target: description,
        query: query,
        allowNonContiguousMatches: allowNonContiguous
      )
      if descriptionScore > 0 {
        // A direct hit on the subtitle (the repo name) outranks a scattered hit
        // on the title: a clean repo match must not lose to a fuzzy worktree
        // match. A scattered subtitle hit stays in the lowest band.
        if let subtitleDirectMatch = directMatch(target: description, query: query) {
          return tieredScore(
            tier: Self.subtitleDirectScoreThreshold,
            intra: descriptionScore,
            labelMatch: nil,
            descriptionMatch: subtitleDirectMatch
          )
        }
        return tieredScore(
          tier: 0,
          intra: descriptionScore,
          labelMatch: nil,
          descriptionMatch: createMatches(descriptionPositions)
        )
      }
    }

    return ItemScore(score: 0, labelMatch: nil, descriptionMatch: nil)
  }

  /// Compose a tier threshold with an in-tier refinement score, clamping the
  /// refinement so it can never bleed into the tier above (preserving the
  /// strict direct-beats-fuzzy ordering for pathologically long targets).
  private func tieredScore(
    tier: Int,
    intra: Int,
    labelMatch: [Match]?,
    descriptionMatch: [Match]?
  ) -> ItemScore {
    ItemScore(
      score: tier + min(intra, Self.maxIntraTierScore),
      labelMatch: labelMatch,
      descriptionMatch: descriptionMatch
    )
  }

  /// Favour shorter targets within a tier: the closer the query length is to the
  /// target length, the larger the boost (a 3/3 match beats a 3/8 match).
  private func lengthBoost(query: PreparedQueryPiece, target: SearchTarget) -> Int {
    guard !target.chars.isEmpty else { return 0 }
    return Int((Double(query.chars.count) / Double(target.chars.count) * 100).rounded())
  }

  private func compare(_ itemA: ScoredItem, _ itemB: ScoredItem) -> Int {
    let scoreA = itemA.score.score
    let scoreB = itemB.score.score

    if scoreA > Self.labelScoreThreshold || scoreB > Self.labelScoreThreshold {
      if scoreA != scoreB {
        return scoreA > scoreB ? -1 : 1
      }
      if scoreA < Self.labelPrefixScoreThreshold && scoreB < Self.labelPrefixScoreThreshold {
        let comparedByMatchLength = compareByMatchLength(itemA.score.labelMatch, itemB.score.labelMatch)
        if comparedByMatchLength != 0 {
          return comparedByMatchLength
        }
      }
      if itemA.titleLength != itemB.titleLength {
        return itemA.titleLength - itemB.titleLength
      }
    }

    if scoreA != scoreB {
      return scoreA > scoreB ? -1 : 1
    }

    let itemAHasLabelMatches = !(itemA.score.labelMatch?.isEmpty ?? true)
    let itemBHasLabelMatches = !(itemB.score.labelMatch?.isEmpty ?? true)
    if itemAHasLabelMatches && !itemBHasLabelMatches {
      return -1
    }
    if itemBHasLabelMatches && !itemAHasLabelMatches {
      return 1
    }

    if itemA.item.priorityTier != itemB.item.priorityTier {
      return itemA.item.priorityTier < itemB.item.priorityTier ? -1 : 1
    }

    // Recency (MRU) is a within-tier signal: once match quality (the score tier)
    // is equal, the more-recently-used row wins, and it wins BEFORE match-spread
    // so a navigation surface jumps to what you were just in.
    if itemA.recencyScore != itemB.recencyScore {
      return itemA.recencyScore > itemB.recencyScore ? -1 : 1
    }

    if let itemAMatchDistance = matchDistance(itemA),
      let itemBMatchDistance = matchDistance(itemB),
      itemAMatchDistance != itemBMatchDistance
    {
      return itemBMatchDistance > itemAMatchDistance ? -1 : 1
    }

    let fallback = fallbackCompare(itemA, itemB)
    if fallback != 0 {
      return fallback
    }

    return itemA.index - itemB.index
  }

  private func matchDistance(_ item: ScoredItem) -> Int? {
    var matchStart = -1
    var matchEnd = -1

    if let descriptionMatch = item.score.descriptionMatch, !descriptionMatch.isEmpty {
      matchStart = descriptionMatch[0].start
    } else if let labelMatch = item.score.labelMatch, !labelMatch.isEmpty {
      matchStart = labelMatch[0].start
    }

    if let labelMatch = item.score.labelMatch, !labelMatch.isEmpty {
      matchEnd = labelMatch[labelMatch.count - 1].end
      if let descriptionMatch = item.score.descriptionMatch,
        !descriptionMatch.isEmpty,
        item.item.subtitle != nil
      {
        matchEnd += item.subtitleLength
      }
    } else if let descriptionMatch = item.score.descriptionMatch, !descriptionMatch.isEmpty {
      matchEnd = descriptionMatch[descriptionMatch.count - 1].end
    }

    guard matchStart != -1 else { return nil }
    return matchEnd - matchStart
  }

  private func compareByMatchLength(_ matchesA: [Match]?, _ matchesB: [Match]?) -> Int {
    guard let matchesA, let matchesB else { return 0 }
    if matchesA.isEmpty && matchesB.isEmpty {
      return 0
    }
    if matchesB.isEmpty {
      return -1
    }
    if matchesA.isEmpty {
      return 1
    }

    let matchLengthA = matchesA[matchesA.count - 1].end - matchesA[0].start
    let matchLengthB = matchesB[matchesB.count - 1].end - matchesB[0].start

    if matchLengthA == matchLengthB {
      return 0
    }
    return matchLengthB < matchLengthA ? 1 : -1
  }

  /// Shorter title+subtitle first, then case-insensitive code-point order on
  /// the cached lowercased text; the locale-aware compare only splits rows
  /// whose text differs by case alone.
  private func fallbackCompare(_ itemA: ScoredItem, _ itemB: ScoredItem) -> Int {
    let lengthA = itemA.titleLength + itemA.subtitleLength
    let lengthB = itemB.titleLength + itemB.subtitleLength
    if lengthA != lengthB {
      return lengthA - lengthB
    }
    if itemA.titleLower != itemB.titleLower {
      return itemA.titleLower < itemB.titleLower ? -1 : 1
    }
    if let subtitleA = itemA.subtitleLower, let subtitleB = itemB.subtitleLower, subtitleA != subtitleB {
      return subtitleA < subtitleB ? -1 : 1
    }
    if itemA.item.title != itemB.item.title {
      return compareStrings(itemA.item.title, itemB.item.title)
    }
    if let subtitleA = itemA.item.subtitle, let subtitleB = itemB.item.subtitle, subtitleA != subtitleB {
      return compareStrings(subtitleA, subtitleB)
    }
    return 0
  }

  private func compareStrings(_ stringA: String, _ stringB: String) -> Int {
    switch stringA.localizedStandardCompare(stringB) {
    case .orderedAscending:
      return -1
    case .orderedDescending:
      return 1
    case .orderedSame:
      return 0
    }
  }

  private func recencyScore(for item: CommandPaletteItem) -> Double {
    commandPaletteRecencyScore(item, recencyByID: recencyByID, now: now)
  }

  private func scoreFuzzy(
    target: SearchTarget,
    query: PreparedQueryPiece,
    allowNonContiguousMatches: Bool
  ) -> (Int, [Int]) {
    if target.chars.isEmpty || query.chars.isEmpty {
      return (0, [])
    }

    if target.chars.count < query.chars.count || !isSubsequence(query.lowerChars, of: target.lowerChars) {
      return (0, [])
    }

    return doScoreFuzzy(
      query: query.chars,
      queryLower: query.lowerChars,
      target: target.chars,
      targetLower: target.lowerChars,
      allowNonContiguousMatches: allowNonContiguousMatches
    )
  }

  /// The DP below scores zero unless every query character appears in
  /// order, so skip its matrices for the many targets that don't.
  private func isSubsequence(_ query: [Character], of target: [Character]) -> Bool {
    var queryIndex = 0
    for char in target where queryIndex < query.count && considerAsEqual(query[queryIndex], char) {
      queryIndex += 1
    }
    return queryIndex == query.count
  }

  private func doScoreFuzzy(
    query: [Character],
    queryLower: [Character],
    target: [Character],
    targetLower: [Character],
    allowNonContiguousMatches: Bool
  ) -> (Int, [Int]) {
    let queryLength = query.count
    let targetLength = target.count
    let scores = Array(repeating: 0, count: queryLength * targetLength)
    var mutableScores = scores
    let matches = Array(repeating: 0, count: queryLength * targetLength)
    var mutableMatches = matches

    for queryIndex in 0..<queryLength {
      let queryIndexOffset = queryIndex * targetLength
      let queryIndexPreviousOffset = queryIndexOffset - targetLength
      let queryIndexGtNull = queryIndex > 0

      let queryCharAtIndex = query[queryIndex]
      let queryLowerCharAtIndex = queryLower[queryIndex]

      for targetIndex in 0..<targetLength {
        let targetIndexGtNull = targetIndex > 0

        let currentIndex = queryIndexOffset + targetIndex
        let leftIndex = currentIndex - 1
        let diagIndex = queryIndexPreviousOffset + targetIndex - 1

        let leftScore = targetIndexGtNull ? mutableScores[leftIndex] : 0
        let diagScore = queryIndexGtNull && targetIndexGtNull ? mutableScores[diagIndex] : 0

        let matchesSequenceLength =
          queryIndexGtNull && targetIndexGtNull ? mutableMatches[diagIndex] : 0

        let score: Int
        let scoreContext = CharScoreContext(
          queryChar: queryCharAtIndex,
          queryLowerChar: queryLowerCharAtIndex,
          target: target,
          targetLower: targetLower,
          targetIndex: targetIndex,
          matchesSequenceLength: matchesSequenceLength
        )
        if diagScore != 0 && queryIndexGtNull {
          score = computeCharScore(scoreContext)
        } else if queryIndexGtNull {
          score = 0
        } else {
          score = computeCharScore(scoreContext)
        }

        let isValidScore = score > 0 && diagScore + score >= leftScore

        if isValidScore
          && (allowNonContiguousMatches || queryIndexGtNull
            || startsWith(
              targetLower,
              queryLower,
              at: targetIndex
            ))
        {
          mutableMatches[currentIndex] = matchesSequenceLength + 1
          mutableScores[currentIndex] = diagScore + score
        } else {
          mutableMatches[currentIndex] = 0
          mutableScores[currentIndex] = leftScore
        }
      }
    }

    var positions: [Int] = []
    var queryIndex = queryLength - 1
    var targetIndex = targetLength - 1
    while queryIndex >= 0 && targetIndex >= 0 {
      let currentIndex = queryIndex * targetLength + targetIndex
      let match = mutableMatches[currentIndex]
      if match == 0 {
        targetIndex -= 1
      } else {
        positions.append(targetIndex)
        queryIndex -= 1
        targetIndex -= 1
      }
    }

    positions.reverse()
    let finalScore = mutableScores[queryLength * targetLength - 1]
    return (finalScore, positions)
  }

  private struct CharScoreContext {
    let queryChar: Character
    let queryLowerChar: Character
    let target: [Character]
    let targetLower: [Character]
    let targetIndex: Int
    let matchesSequenceLength: Int
  }

  private func computeCharScore(_ context: CharScoreContext) -> Int {
    if !considerAsEqual(context.queryLowerChar, context.targetLower[context.targetIndex]) {
      return 0
    }

    var score = 1

    if context.matchesSequenceLength > 0 {
      score += (min(context.matchesSequenceLength, 3) * 6)
      score += max(0, context.matchesSequenceLength - 3) * 3
    }

    if context.queryChar == context.target[context.targetIndex] {
      score += 1
    }

    if context.targetIndex == 0 {
      score += 8
    } else {
      let separatorBonus = scoreSeparatorAtPos(context.target[context.targetIndex - 1])
      if separatorBonus > 0 {
        score += separatorBonus
      } else if isUpper(context.target[context.targetIndex]) && context.matchesSequenceLength == 0 {
        score += 2
      }
    }

    return score
  }

  private func considerAsEqual(_ lhs: Character, _ rhs: Character) -> Bool {
    if lhs == rhs {
      return true
    }
    if lhs == "/" || lhs == "\\" {
      return rhs == "/" || rhs == "\\"
    }
    return false
  }

  private func scoreSeparatorAtPos(_ char: Character) -> Int {
    switch char {
    case "/", "\\":
      return 5
    case "_", "-", ".", " ", "'", "\"", ":":
      return 4
    default:
      return 0
    }
  }

  private func isUpper(_ char: Character) -> Bool {
    guard let scalar = String(char).unicodeScalars.first else { return false }
    return scalar.properties.isUppercase
  }

  private func startsWith(
    _ target: [Character],
    _ query: [Character],
    at index: Int
  ) -> Bool {
    guard index + query.count <= target.count else { return false }
    for queryIndex in 0..<query.count where target[index + queryIndex] != query[queryIndex] {
      return false
    }
    return true
  }

  private func createMatches(_ offsets: [Int]) -> [Match] {
    var matches: [Match] = []
    var lastMatch: Match?

    for position in offsets {
      if var lastMatch, lastMatch.end == position {
        lastMatch.end += 1
        matches[matches.count - 1] = lastMatch
      } else {
        let match = Match(start: position, end: position + 1)
        matches.append(match)
        lastMatch = match
      }
    }

    return matches
  }

  private func normalizeMatches(_ matches: [Match]) -> [Match]? {
    guard !matches.isEmpty else { return nil }

    let sortedMatches = matches.sorted { $0.start < $1.start }
    var normalizedMatches: [Match] = []
    var currentMatch: Match?

    for match in sortedMatches {
      if let existing = currentMatch, matchOverlaps(existing, match) {
        let merged = Match(
          start: min(existing.start, match.start),
          end: max(existing.end, match.end)
        )
        currentMatch = merged
        normalizedMatches[normalizedMatches.count - 1] = merged
      } else {
        currentMatch = match
        normalizedMatches.append(match)
      }
    }

    return normalizedMatches
  }

  private func matchOverlaps(_ matchA: Match, _ matchB: Match) -> Bool {
    if matchA.end < matchB.start {
      return false
    }
    if matchB.end < matchA.start {
      return false
    }
    return true
  }

  private func matchesPrefix(query: String, target: SearchTarget) -> [Match]? {
    guard target.lower.hasPrefix(query) else { return nil }
    return [Match(start: 0, end: query.count)]
  }

  /// A "direct" match on the target: a prefix hit, else a contiguous substring
  /// hit, else `nil`. Prefix positions win so highlighting anchors to the front.
  private func directMatch(target: SearchTarget, query: PreparedQueryPiece) -> [Match]? {
    matchesPrefix(query: query.normalizedLowercase, target: target)
      ?? matchesSubstring(query: query, target: target)
  }

  /// Contiguous (substring) match anywhere in the target. `query` is already
  /// normalized lowercase. Returns the first occurrence; treats `/` and `\` as
  /// equivalent, matching `considerAsEqual`. This is what separates a "direct"
  /// hit from a scattered subsequence hit.
  private func matchesSubstring(query: PreparedQueryPiece, target: SearchTarget) -> [Match]? {
    let queryChars = query.lowerChars
    let targetChars = target.lowerChars
    guard !queryChars.isEmpty else { return nil }
    guard queryChars.count <= targetChars.count else { return nil }
    for start in 0...(targetChars.count - queryChars.count) {
      var matched = true
      for offset in 0..<queryChars.count
      where !considerAsEqual(targetChars[start + offset], queryChars[offset]) {
        matched = false
        break
      }
      if matched {
        return [Match(start: start, end: start + queryChars.count)]
      }
    }
    return nil
  }

  private static func prepareQuery(_ original: String) -> PreparedQuery {
    let expectContiguousMatch = queryExpectsExactMatch(original)
    let normalized = normalizeQuery(original)
    let piece = PreparedQueryPiece(
      normalized: normalized.normalized,
      normalizedLowercase: normalized.normalizedLowercase,
      expectContiguousMatch: expectContiguousMatch
    )

    let splitPieces = original.split(separator: " ")
    var values: [PreparedQueryPiece] = []
    if splitPieces.count > 1 {
      for pieceValue in splitPieces {
        let value = String(pieceValue)
        let expectExactMatchPiece = queryExpectsExactMatch(value)
        let normalizedPiece = normalizeQuery(value)
        if normalizedPiece.normalized.isEmpty {
          continue
        }
        values.append(
          PreparedQueryPiece(
            normalized: normalizedPiece.normalized,
            normalizedLowercase: normalizedPiece.normalizedLowercase,
            expectContiguousMatch: expectExactMatchPiece
          )
        )
      }
    }

    return PreparedQuery(
      piece: piece,
      values: values.isEmpty ? nil : values
    )
  }

  private static func normalizeQuery(_ original: String) -> (normalized: String, normalizedLowercase: String) {
    var pathNormalized = String()
    pathNormalized.reserveCapacity(original.count)
    for char in original {
      if char == "\\" {
        pathNormalized.append("/")
      } else {
        pathNormalized.append(char)
      }
    }

    var normalized = String()
    normalized.reserveCapacity(pathNormalized.count)
    for char in pathNormalized {
      if char == "*" || char == "…" || char == "\"" || char.isWhitespace {
        continue
      }
      normalized.append(char)
    }

    if normalized.count > 1, normalized.hasSuffix("#") {
      normalized.removeLast()
    }

    return (normalized, normalized.lowercased())
  }

  private static func queryExpectsExactMatch(_ query: String) -> Bool {
    query.hasPrefix("\"") && query.hasSuffix("\"")
  }
}
