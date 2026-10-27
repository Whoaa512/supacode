import ComposableArchitecture
import DependenciesTestSupport
import Foundation
import SupacodeSettingsShared
import Testing

@testable import supacode

@MainActor
struct LayoutsSessionReplacedTests {
  /// The live list may already name the replacement (an agent reported it
  /// first) without ever having named the replaced session: the replaced
  /// one must still join the task, or it surfaces as a duplicate row.
  @Test(.dependencies) func aReplacedSessionTheTaskNeverListedIsKeptAsAMember() async {
    let layoutID = LayoutID(task: UUID())
    let old = SessionKey(harness: .pi, sessionID: "one")
    let new = SessionKey(harness: .pi, sessionID: "two")
    let reported = LockIsolated<[LayoutID]>([])
    let store = TestStore(initialState: TerminalsFeature.State()) {
      TerminalsFeature()
    } withDependencies: {
      $0[LayoutChangeObserver.self].sessionsChanged = { id in reported.withValue { $0.append(id) } }
    }
    store.exhaustivity = .off
    await store.send(.membersChanged([layoutID: [.session(new)]]))
    await store.finish()
    reported.setValue([])

    await store.send(.sessionReplaced(layoutID, old: old, new: new))
    await store.finish()

    #expect(store.state.members[layoutID] == [.session(new), .session(old)])
    #expect(reported.value == [layoutID])
  }
}
