import ProwlCLIShared
import Testing

@testable import Prowl

struct MissionMachineTests {
  private enum Outcome: Equatable {
    case state(MissionState)
    case replay
    case refused
  }

  @Test func eachEventHasOneOutcomeInEachState() throws {
    // starting, running, interrupted, completed, closed
    let table: [(MissionMachine.Event, [Outcome])] = [
      (.leadStarted, [.state(.running), .replay, .state(.running), .replay, .refused]),
      (.restart, [.refused, .state(.interrupted), .replay, .replay, .replay]),
      (.accepted, [.refused, .state(.completed), .state(.completed), .replay, .replay]),
      (.newTask, [.replay, .replay, .replay, .state(.running), .refused]),
      (.close(openChildren: []), [.state(.closed), .state(.closed), .state(.closed), .state(.closed), .replay]),
      (.close(openChildren: ["c"]), [.refused, .refused, .refused, .refused, .replay]),
      (.reopen, [.refused, .refused, .refused, .refused, .state(.interrupted)]),
    ]
    for (event, outcomes) in table {
      for (state, expected) in zip(MissionState.allCases, outcomes) {
        let outcome: Outcome
        do {
          outcome = try MissionMachine(state: state).apply(event).map { .state($0) } ?? .replay
        } catch is MissionRefusal {
          outcome = .refused
        }
        #expect(outcome == expected, "\(event) in \(state)")
      }
    }
  }

  @Test func onlyAStartedOpenMissionAdmitsALaunch() {
    for state in MissionState.allCases {
      let admits = (try? MissionMachine(state: state).admitLaunch()) != nil
      #expect(admits == [.running, .interrupted, .completed].contains(state), "\(state)")
    }
  }
}
