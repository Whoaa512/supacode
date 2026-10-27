import ComposableArchitecture
import Sharing
import SupacodeSettingsShared
import SwiftUI

struct TerminalCommands: Commands {
  @Shared(.settingsFile) private var settingsFile
  @FocusedValue(\.toggleTerminalGridAction) private var toggleTerminalGridAction
  @FocusedValue(\.newTerminalAction) private var newTerminalAction
  @FocusedValue(\.newSessionAction) private var newSessionAction
  @FocusedValue(\.newSessionInDirectoryAction) private var newSessionInDirectoryAction
  @FocusedValue(\.settleSessionAndAdvanceAction) private var settleSessionAndAdvanceAction
  @FocusedValue(\.unsettleSessionAction) private var unsettleSessionAction
  @FocusedValue(\.nextSessionNeedsMeAction) private var nextSessionNeedsMeAction
  @FocusedValue(\.resumeMostRecentlySettledTaskAction) private var resumeMostRecentlySettledTaskAction
  @FocusedValue(\.undoSettleAction) private var undoSettleAction
  @FocusedValue(\.hideInactiveSessionsAction) private var hideInactiveSessionsAction
  @FocusedValue(\.renameTabAction) private var renameTabAction
  @FocusedValue(\.splitTerminalAction) private var splitTerminalAction
  @FocusedValue(\.toggleWindowModeAction) private var toggleWindowModeAction
  @FocusedValue(\.toggleSplitZoomAction) private var toggleSplitZoomAction
  @FocusedValue(\.equalizeSplitsAction) private var equalizeSplitsAction
  @FocusedValue(\.focusSplitAction) private var focusSplitAction
  @FocusedValue(\.focusRelativePaneAction) private var focusRelativePaneAction
  @FocusedValue(\.startSearchAction) private var startSearchAction
  @FocusedValue(\.searchSelectionAction) private var searchSelectionAction
  @FocusedValue(\.navigateSearchNextAction) private var navigateSearchNextAction
  @FocusedValue(\.navigateSearchPreviousAction) private var navigateSearchPreviousAction

  var body: some Commands {
    let overrides = settingsFile.global.shortcutOverrides
    let renameTab = AppShortcuts.renameTab.effective(from: overrides)
    let toggleWindowMode = AppShortcuts.toggleWindowMode.effective(from: overrides)
    CommandGroup(after: .newItem) {
      Divider()
      Button("New Terminal Tab", systemImage: "macwindow") {
        newTerminalAction?()
      }
      .appKeyboardShortcut(AppShortcuts.newTerminalTab.effective(from: overrides))
      .disabled(newTerminalAction?.isEnabled != true)

      Button("New Session", systemImage: "sparkles.terminal") {
        newSessionAction?()
      }
      .appKeyboardShortcut(AppShortcuts.newSession.effective(from: overrides))
      .disabled(newSessionAction?.isEnabled != true)
      .help("New Session (\(AppShortcuts.newSession.effective(from: overrides)?.display ?? "none"))")

      Button("New Task in Directory…", systemImage: "folder.badge.plus") {
        newSessionInDirectoryAction?()
      }
      .appKeyboardShortcut(AppShortcuts.newSessionInDirectory.effective(from: overrides))
      .disabled(newSessionInDirectoryAction?.isEnabled != true)
      .help(
        "New Task in Directory (\(AppShortcuts.newSessionInDirectory.effective(from: overrides)?.display ?? "none"))"
      )

      Divider()

      Button("Settle Session and Advance") {
        settleSessionAndAdvanceAction?()
      }
      .appKeyboardShortcut(AppShortcuts.settleSessionAndAdvance.effective(from: overrides))
      .disabled(settleSessionAndAdvanceAction?.isEnabled != true)
      .help(
        "Settle and advance (\(AppShortcuts.settleSessionAndAdvance.effective(from: overrides)?.display ?? "none"))"
      )

      Button("Unsettle Session") {
        unsettleSessionAction?()
      }
      .appKeyboardShortcut(AppShortcuts.unsettleSession.effective(from: overrides))
      .disabled(unsettleSessionAction?.isEnabled != true)
      .help("Unsettle current session (\(AppShortcuts.unsettleSession.effective(from: overrides)?.display ?? "none"))")

      Button("Next Session That Needs Me") {
        nextSessionNeedsMeAction?()
      }
      .appKeyboardShortcut(AppShortcuts.nextSessionNeedsMe.effective(from: overrides))
      .disabled(nextSessionNeedsMeAction?.isEnabled != true)
      .help(
        "Next session that needs me (\(AppShortcuts.nextSessionNeedsMe.effective(from: overrides)?.display ?? "none"))"
      )

      Button("Resume Most Recently Settled Task") {
        resumeMostRecentlySettledTaskAction?()
      }
      .appKeyboardShortcut(AppShortcuts.resumeMostRecentlySettledTask.effective(from: overrides))
      .disabled(resumeMostRecentlySettledTaskAction?.isEnabled != true)
      .help(
        "Reopen the task settled last on its primary session "
          + "(\(AppShortcuts.resumeMostRecentlySettledTask.effective(from: overrides)?.display ?? "none"))"
      )

      Button("Undo Settle") {
        undoSettleAction?()
      }
      .appKeyboardShortcut(AppShortcuts.undoSettle.effective(from: overrides))
      .disabled(undoSettleAction?.isEnabled != true)
      .help(
        "Bring back the task settled inside its undo window, tabs intact "
          + "(\(AppShortcuts.undoSettle.effective(from: overrides)?.display ?? "none"))"
      )

      Button("Hide Ended Sessions in Task") {
        hideInactiveSessionsAction?()
      }
      .appKeyboardShortcut(AppShortcuts.hideInactiveSessions.effective(from: overrides))
      .disabled(hideInactiveSessionsAction?.isEnabled != true)
      .help(
        "Hide every ended tangent of the selected task from its sub-rows "
          + "(\(AppShortcuts.hideInactiveSessions.effective(from: overrides)?.display ?? "none"))"
      )

      Button("Rename Tab", systemImage: "pencil") {
        renameTabAction?()
      }
      .appKeyboardShortcut(renameTab)
      .disabled(renameTabAction?.isEnabled != true)
      .help("Rename Tab (\(renameTab?.display ?? "none"))")

      Divider()

      ForEach(TerminalSplitMenuDirection.allCases, id: \.self) { direction in
        Button(direction.menuBarTitle, systemImage: direction.systemImage) {
          splitTerminalAction?(direction)
        }
        .appKeyboardShortcut(direction.appShortcut.effective(from: overrides))
        .disabled(splitTerminalAction?.isEnabled != true)
      }

      Divider()

      ForEach(TerminalSplitMenuDirection.allCases, id: \.self) { direction in
        Button(direction.focusMenuBarTitle, systemImage: direction.systemImage) {
          focusSplitAction?(direction)
        }
        .appKeyboardShortcut(direction.focusAppShortcut.effective(from: overrides))
        .disabled(focusSplitAction?.isEnabled != true)
      }

      RelativePaneFocusButton(
        title: "Focus Next Pane", systemImage: "arrow.right.square",
        shortcut: AppShortcuts.focusNextPane, overrides: overrides,
        isEnabled: focusRelativePaneAction?.isEnabled == true
      ) {
        focusRelativePaneAction?(true)
      }
      RelativePaneFocusButton(
        title: "Focus Previous Pane", systemImage: "arrow.left.square",
        shortcut: AppShortcuts.focusPreviousPane, overrides: overrides,
        isEnabled: focusRelativePaneAction?.isEnabled == true
      ) {
        focusRelativePaneAction?(false)
      }

      Button("Toggle Split Zoom", systemImage: "arrow.up.left.and.arrow.down.right") {
        toggleSplitZoomAction?()
      }
      .appKeyboardShortcut(AppShortcuts.toggleSplitZoom.effective(from: overrides))
      .disabled(toggleSplitZoomAction?.isEnabled != true)

      Button("Equalize Splits", systemImage: "rectangle.split.2x1") {
        equalizeSplitsAction?()
      }
      .appKeyboardShortcut(AppShortcuts.equalizeSplits.effective(from: overrides))
      .disabled(equalizeSplitsAction?.isEnabled != true)

      Divider()

      Button("Toggle Window Mode", systemImage: "macwindow.on.rectangle") {
        toggleWindowModeAction?()
      }
      .appKeyboardShortcut(toggleWindowMode)
      .disabled(toggleWindowModeAction?.isEnabled != true)
      .help("Toggle Window Mode (\(toggleWindowMode?.display ?? "none"))")

      Divider()

      let gridShortcut = AppShortcuts.terminalGridOverview.effective(from: overrides)
      Button("Terminal Grid Overview", systemImage: "square.grid.2x2") {
        toggleTerminalGridAction?()
      }
      .appKeyboardShortcut(gridShortcut)
      .disabled(toggleTerminalGridAction?.isEnabled != true)
      .help("Toggle terminal grid overview (\(gridShortcut?.display ?? "no shortcut"))")
    }
    CommandGroup(after: .textEditing) {
      Menu {
        Button("Find...") {
          startSearchAction?()
        }
        .appKeyboardShortcut(AppShortcuts.startSearch.effective(from: overrides))
        .disabled(startSearchAction?.isEnabled != true)

        Button("Find Next") {
          navigateSearchNextAction?()
        }
        .appKeyboardShortcut(AppShortcuts.findNext.effective(from: overrides))
        .disabled(navigateSearchNextAction?.isEnabled != true)

        Button("Find Previous") {
          navigateSearchPreviousAction?()
        }
        .appKeyboardShortcut(AppShortcuts.findPrevious.effective(from: overrides))
        .disabled(navigateSearchPreviousAction?.isEnabled != true)

        Divider()

        Button("Use Selection for Find") {
          searchSelectionAction?()
        }
        .appKeyboardShortcut(AppShortcuts.useSelectionForFind.effective(from: overrides))
        .disabled(searchSelectionAction?.isEnabled != true)
      } label: {
        Label("Find", systemImage: "text.page.badge.magnifyingglass")
      }
    }
  }
}

/// Static ⌘1..⌘9 submenu switching the selected worktree's terminal tab. Uses
/// the store (not a `FocusedAction`) so the menu key-equivalent fires regardless
/// of which pane holds first responder; out-of-range tabs clamp in the reducer.
struct TerminalTabSelectionCommands: Commands {
  @Bindable var store: StoreOf<AppFeature>
  @Shared(.settingsFile) private var settingsFile

  var body: some Commands {
    CommandGroup(after: .newItem) {
      Menu("Select Tab") {
        TerminalTabSelectionItems(store: store, overrides: settingsFile.global.shortcutOverrides)
      }
    }
  }
}

private struct TerminalTabSelectionItems: View {
  let store: StoreOf<AppFeature>
  let overrides: [AppShortcutID: AppShortcutOverride]

  var body: some View {
    ForEach(0..<AppShortcuts.tabSelection.count, id: \.self) { index in
      let shortcut = AppShortcuts.tabSelection[index].effective(from: overrides)
      Button("Select Tab \(index + 1)") {
        store.send(.selectTerminalTabAtIndex(index + 1))
      }
      .appKeyboardShortcut(shortcut)
      .help("Select Tab \(index + 1) (\(shortcut?.display ?? "no shortcut"))")
    }
    Divider()
    RelativeTabSelectionButton(
      title: "Select Previous Tab", shortcut: AppShortcuts.selectPreviousTab, overrides: overrides
    ) {
      store.send(.selectPreviousTerminalTab)
    }
    RelativeTabSelectionButton(
      title: "Select Next Tab", shortcut: AppShortcuts.selectNextTab, overrides: overrides
    ) {
      store.send(.selectNextTerminalTab)
    }
  }
}

private struct RelativeTabSelectionButton: View {
  let title: String
  let shortcut: AppShortcut
  let overrides: [AppShortcutID: AppShortcutOverride]
  let action: () -> Void

  var body: some View {
    let effective = shortcut.effective(from: overrides)
    Button(title) {
      // Holding the chord would otherwise cycle past the intended tab.
      guard NSApp.currentEvent?.isAutoRepeatKeyDown != true else { return }
      action()
    }
    .appKeyboardShortcut(effective)
    .help("\(title) (\(effective?.display ?? "no shortcut"))")
  }
}

private struct RelativePaneFocusButton: View {
  let title: String
  let systemImage: String
  let shortcut: AppShortcut
  let overrides: [AppShortcutID: AppShortcutOverride]
  let isEnabled: Bool
  let action: () -> Void

  var body: some View {
    let effective = shortcut.effective(from: overrides)
    Button(title, systemImage: systemImage) {
      // Holding the chord would otherwise cycle past the intended pane.
      guard NSApp.currentEvent?.isAutoRepeatKeyDown != true else { return }
      action()
    }
    .appKeyboardShortcut(effective)
    .help("\(title) (\(effective?.display ?? "no shortcut"))")
    .disabled(!isEnabled)
  }
}

private struct NewTerminalActionKey: FocusedValueKey {
  typealias Value = FocusedAction<Void>
}

private struct NewSessionActionKey: FocusedValueKey {
  typealias Value = FocusedAction<Void>
}

private struct NewSessionInDirectoryActionKey: FocusedValueKey {
  typealias Value = FocusedAction<Void>
}

private struct SettleSessionAndAdvanceActionKey: FocusedValueKey {
  typealias Value = FocusedAction<Void>
}

private struct UnsettleSessionActionKey: FocusedValueKey {
  typealias Value = FocusedAction<Void>
}

private struct NextSessionNeedsMeActionKey: FocusedValueKey {
  typealias Value = FocusedAction<Void>
}

private struct ResumeMostRecentlySettledTaskActionKey: FocusedValueKey {
  typealias Value = FocusedAction<Void>
}

private struct UndoSettleActionKey: FocusedValueKey {
  typealias Value = FocusedAction<Void>
}

private struct HideInactiveSessionsActionKey: FocusedValueKey {
  typealias Value = FocusedAction<Void>
}

private struct ToggleTerminalGridActionKey: FocusedValueKey {
  typealias Value = FocusedAction<Void>
}

extension FocusedValues {
  var toggleTerminalGridAction: FocusedAction<Void>? {
    get { self[ToggleTerminalGridActionKey.self] }
    set { self[ToggleTerminalGridActionKey.self] = newValue }
  }

  var newTerminalAction: FocusedAction<Void>? {
    get { self[NewTerminalActionKey.self] }
    set { self[NewTerminalActionKey.self] = newValue }
  }

  var newSessionAction: FocusedAction<Void>? {
    get { self[NewSessionActionKey.self] }
    set { self[NewSessionActionKey.self] = newValue }
  }

  var newSessionInDirectoryAction: FocusedAction<Void>? {
    get { self[NewSessionInDirectoryActionKey.self] }
    set { self[NewSessionInDirectoryActionKey.self] = newValue }
  }

  var settleSessionAndAdvanceAction: FocusedAction<Void>? {
    get { self[SettleSessionAndAdvanceActionKey.self] }
    set { self[SettleSessionAndAdvanceActionKey.self] = newValue }
  }

  var unsettleSessionAction: FocusedAction<Void>? {
    get { self[UnsettleSessionActionKey.self] }
    set { self[UnsettleSessionActionKey.self] = newValue }
  }

  var nextSessionNeedsMeAction: FocusedAction<Void>? {
    get { self[NextSessionNeedsMeActionKey.self] }
    set { self[NextSessionNeedsMeActionKey.self] = newValue }
  }

  var resumeMostRecentlySettledTaskAction: FocusedAction<Void>? {
    get { self[ResumeMostRecentlySettledTaskActionKey.self] }
    set { self[ResumeMostRecentlySettledTaskActionKey.self] = newValue }
  }

  var undoSettleAction: FocusedAction<Void>? {
    get { self[UndoSettleActionKey.self] }
    set { self[UndoSettleActionKey.self] = newValue }
  }

  var hideInactiveSessionsAction: FocusedAction<Void>? {
    get { self[HideInactiveSessionsActionKey.self] }
    set { self[HideInactiveSessionsActionKey.self] = newValue }
  }
}

private struct ToggleWindowModeActionKey: FocusedValueKey {
  typealias Value = FocusedAction<Void>
}

private struct ToggleSplitZoomActionKey: FocusedValueKey {
  typealias Value = FocusedAction<Void>
}

private struct EqualizeSplitsActionKey: FocusedValueKey {
  typealias Value = FocusedAction<Void>
}

private struct FocusSplitActionKey: FocusedValueKey {
  typealias Value = FocusedAction<TerminalSplitMenuDirection>
}

/// Payload is `forward`: true cycles to the next pane, false to the previous.
private struct FocusRelativePaneActionKey: FocusedValueKey {
  typealias Value = FocusedAction<Bool>
}

private struct RenameTabActionKey: FocusedValueKey {
  typealias Value = FocusedAction<Void>
}

extension FocusedValues {
  var toggleWindowModeAction: FocusedAction<Void>? {
    get { self[ToggleWindowModeActionKey.self] }
    set { self[ToggleWindowModeActionKey.self] = newValue }
  }

  var toggleSplitZoomAction: FocusedAction<Void>? {
    get { self[ToggleSplitZoomActionKey.self] }
    set { self[ToggleSplitZoomActionKey.self] = newValue }
  }

  var equalizeSplitsAction: FocusedAction<Void>? {
    get { self[EqualizeSplitsActionKey.self] }
    set { self[EqualizeSplitsActionKey.self] = newValue }
  }

  var focusSplitAction: FocusedAction<TerminalSplitMenuDirection>? {
    get { self[FocusSplitActionKey.self] }
    set { self[FocusSplitActionKey.self] = newValue }
  }

  var focusRelativePaneAction: FocusedAction<Bool>? {
    get { self[FocusRelativePaneActionKey.self] }
    set { self[FocusRelativePaneActionKey.self] = newValue }
  }

  var renameTabAction: FocusedAction<Void>? {
    get { self[RenameTabActionKey.self] }
    set { self[RenameTabActionKey.self] = newValue }
  }
}

private struct SplitTerminalActionKey: FocusedValueKey {
  typealias Value = FocusedAction<TerminalSplitMenuDirection>
}

extension FocusedValues {
  var splitTerminalAction: FocusedAction<TerminalSplitMenuDirection>? {
    get { self[SplitTerminalActionKey.self] }
    set { self[SplitTerminalActionKey.self] = newValue }
  }
}

private struct CloseSurfaceActionKey: FocusedValueKey {
  typealias Value = FocusedAction<Void>
}

extension FocusedValues {
  var closeSurfaceAction: FocusedAction<Void>? {
    get { self[CloseSurfaceActionKey.self] }
    set { self[CloseSurfaceActionKey.self] = newValue }
  }
}

private struct CloseTabActionKey: FocusedValueKey {
  typealias Value = FocusedAction<Void>
}

extension FocusedValues {
  var closeTabAction: FocusedAction<Void>? {
    get { self[CloseTabActionKey.self] }
    set { self[CloseTabActionKey.self] = newValue }
  }
}

private struct StartSearchActionKey: FocusedValueKey {
  typealias Value = FocusedAction<Void>
}

extension FocusedValues {
  var startSearchAction: FocusedAction<Void>? {
    get { self[StartSearchActionKey.self] }
    set { self[StartSearchActionKey.self] = newValue }
  }
}

private struct SearchSelectionActionKey: FocusedValueKey {
  typealias Value = FocusedAction<Void>
}

extension FocusedValues {
  var searchSelectionAction: FocusedAction<Void>? {
    get { self[SearchSelectionActionKey.self] }
    set { self[SearchSelectionActionKey.self] = newValue }
  }
}

private struct NavigateSearchNextActionKey: FocusedValueKey {
  typealias Value = FocusedAction<Void>
}

extension FocusedValues {
  var navigateSearchNextAction: FocusedAction<Void>? {
    get { self[NavigateSearchNextActionKey.self] }
    set { self[NavigateSearchNextActionKey.self] = newValue }
  }
}

private struct NavigateSearchPreviousActionKey: FocusedValueKey {
  typealias Value = FocusedAction<Void>
}

extension FocusedValues {
  var navigateSearchPreviousAction: FocusedAction<Void>? {
    get { self[NavigateSearchPreviousActionKey.self] }
    set { self[NavigateSearchPreviousActionKey.self] = newValue }
  }
}
