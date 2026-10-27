import SupacodeSettingsShared
import Testing

@testable import supacode

struct TaskMembershipReplacingTests {
  private let one = SessionKey(harness: .pi, sessionID: "one")
  private let two = SessionKey(harness: .pi, sessionID: "two")
  private let three = SessionKey(harness: .pi, sessionID: "three")

  @Test func aListedSessionIsReplacedInItsSlotAndKeptBehind() {
    let result = TaskMembership.replacing(one, with: two, in: [.session(one), .session(three)])
    #expect(result == [.session(two), .session(one), .session(three)])
  }

  /// The replaced session must stay a member, or the sidebar shows it as
  /// a second, implicit row beside the task.
  @Test func anUnlistedSessionIsKeptDirectlyAfterItsReplacement() {
    let result = TaskMembership.replacing(one, with: two, in: [.session(two)])
    #expect(result == [.session(two), .session(one)])
  }

  @Test func anUnlistedPairIsAppended() {
    let result = TaskMembership.replacing(one, with: two, in: [.session(three)])
    #expect(result == [.session(three), .session(two), .session(one)])
  }

  @Test func noKnownMembersStillKeepsTheReplacedSession() {
    #expect(TaskMembership.replacing(one, with: two, in: []) == [.session(two), .session(one)])
  }

  @Test func replacingASessionWithItselfMovesNothing() {
    #expect(TaskMembership.replacing(one, with: one, in: [.session(one)]) == nil)
  }

  @Test func aReplacementAlreadyAheadStaysThePrimary() {
    #expect(TaskMembership.replacing(two, with: one, in: [.session(one), .session(two)]) == nil)
  }
}
