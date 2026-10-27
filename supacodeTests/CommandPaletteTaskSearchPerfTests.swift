import Foundation
import SupacodeSettingsShared
import Testing

@testable import supacode

/// Logs how long ⌘P ranking takes over a machine-sized settled list. Asserts
/// only correctness; the timing is for eyeballing before/after changes.
@MainActor
struct CommandPaletteTaskSearchPerfTests {
  @Test func taskSearchRanking_3500Settled_logsTiming() {
    let words = ["fix", "login", "parser", "refactor", "docs", "tests", "build", "cache", "sidebar", "palette"]
    let items = (0..<3500).map { index in
      CommandPaletteItem(
        id: "task:s\(index).resume",
        title: "\(words[index % 10]) \(words[(index / 10) % 10]) session \(index)",
        subtitle: "repo\(index % 7) · worktree-\(index % 13) · dir · Pi · Settled \(index) days ago",
        kind: .resumeTask(.implicit(SessionKey(harness: .pi, sessionID: "s\(index)"))),
        priorityTier: index
      )
    }
    let clock = ContinuousClock()
    var rows: [CommandPaletteItem] = []
    let elapsed = clock.measure {
      for query in ["p", "pa", "pal", "pale"] {
        rows = CommandPaletteFeature.filterItems(items: items, query: query, mode: .taskSearch)
      }
    }
    SupaLogger("Perf").debug(" taskSearch 4 keystrokes over \(items.count) items: \(elapsed), last rows \(rows.count)")
    #expect(rows.count == CommandPaletteFeature.taskSearchResultLimit, "only the best matches reach the list")
  }
}
