import ComposableArchitecture
import Foundation
import ProwlCLIShared

/// The events of a Mission up to one close, in the words of `prowl mission log` (docs-ai 103.045).
@Reducer
struct ClosedMissionLogFeature {
  static let pageSize = 50

  @ObservableState
  struct State: Equatable, Identifiable {
    let mission: ClosedMission
    var events: [MissionLogEvent] = []
    var hasMore = false
    var didFail = false
    var isReading = false

    var id: Int { mission.sequence }
  }

  enum Action: Equatable {
    case task
    case showMoreTapped
    /// Nil when Prowl cannot read the log.
    case eventsRead([MissionLogEvent]?)
    case doneTapped
  }

  @Dependency(TerminalClient.self) var terminalClient
  @Dependency(\.dismiss) var dismiss

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case .task, .showMoreTapped:
        guard !state.isReading else { return .none }
        state.isReading = true
        return .run { [mission = state.mission, last = state.events.last?.sequence ?? 0] send in
          // One more than a page says if there are more.
          await send(.eventsRead(await terminalClient.closedMissionEvents(mission, last, Self.pageSize + 1)))
        }

      case .eventsRead(let events):
        state.isReading = false
        state.didFail = events == nil
        guard let events else { return .none }
        state.events += events.prefix(Self.pageSize)
        state.hasMore = events.count > Self.pageSize
        return .none

      case .doneTapped:
        return .run { _ in await dismiss() }
      }
    }
  }
}
