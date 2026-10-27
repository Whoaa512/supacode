import AppKit
import Testing

@testable import supacode

@MainActor
struct CommandPalettePanelBrowseKeysTests {
  private func key(
    _ keyCode: UInt16,
    _ characters: String,
    _ modifiers: NSEvent.ModifierFlags = [],
  ) -> NSEvent {
    NSEvent.keyEvent(
      with: .keyDown,
      location: .zero,
      modifierFlags: modifiers,
      timestamp: 0,
      windowNumber: 0,
      context: nil,
      characters: characters,
      charactersIgnoringModifiers: characters,
      isARepeat: false,
      keyCode: keyCode,
    )!
  }

  private func action(_ event: NSEvent) -> CommandPaletteFeature.Action? {
    CommandPalettePanelHostView.browseKeyAction(for: event)
  }

  private let upArrow = String(UnicodeScalar(NSUpArrowFunctionKey)!)
  private let downArrow = String(UnicodeScalar(NSDownArrowFunctionKey)!)

  @Test func arrowsMoveBrowseSelection() {
    #expect(action(key(126, upArrow, [.function, .numericPad])) == .browseMoveSelection(.upSelection))
    #expect(action(key(125, downArrow, [.function, .numericPad])) == .browseMoveSelection(.downSelection))
  }

  @Test func controlPNMoveBrowseSelection() {
    #expect(action(key(35, "p", .control)) == .browseMoveSelection(.upSelection))
    #expect(action(key(45, "n", .control)) == .browseMoveSelection(.downSelection))
  }

  @Test func commandUpStillNavigatesUp() {
    #expect(action(key(126, upArrow, [.command, .function, .numericPad])) == .browseNavigateUp)
  }

  @Test func tabStillAutocompletes() {
    #expect(action(key(48, "\t")) == .browseAutocomplete)
  }
}
