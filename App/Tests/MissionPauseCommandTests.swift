import Clocks
import ComposableArchitecture
import DependenciesTestSupport
import Foundation
import Testing

@testable import Prowl

@MainActor
struct MissionPauseCommandTests {
  @Test(.dependencies, arguments: [false, true])
  func bothSurfacesSendOnlyCurrentCommandsAndWaitForConfirmation(fromPalette: Bool) async {
    let pause = MissionPauseCommand(missionID: nil, paused: true, title: "Pause", detail: "")
    let resume = MissionPauseCommand(missionID: nil, paused: false, title: "Resume", detail: "")
    let sent = LockIsolated<[MissionPauseCommand]>([])
    let clock = TestClock()
    let store = TestStore(initialState: AppFeature.State()) {
      AppFeature()
    } withDependencies: {
      $0.continuousClock = clock
      $0.terminalClient.setMissionPause = { command in
        sent.withValue { $0.append(command) }
        return command.paused
      }
    }
    store.exhaustivity = .off
    func select(_ command: MissionPauseCommand) async {
      if fromPalette {
        await store.send(.commandPalette(.delegate(.missionPause(command))))
        await store.receive(\.repositories.activeAgents.missionPauseTapped)
      } else {
        await store.send(.repositories(.activeAgents(.missionPauseTapped(command))))
      }
    }
    await store.send(.terminalEvent(.missionPauseCommandsChanged([pause])))
    await store.receive(\.repositories.activeAgents.missionPauseCommandsChanged)
    await select(pause)
    await store.finish()
    #expect(sent.value == [pause])
    #expect(store.state.repositories.activeAgents.missionPauseCommands == [pause])
    await store.send(.terminalEvent(.missionPauseCommandsChanged([resume])))
    await store.receive(\.repositories.activeAgents.missionPauseCommandsChanged)
    await select(pause)
    await store.finish()
    #expect(sent.value == [pause])
    await select(resume)
    await store.receive(\.repositories.showToast)
    #expect(sent.value == [pause, resume])
    #expect(store.state.repositories.activeAgents.missionPauseCommands == [resume])
    await clock.advance(by: .seconds(3))
    await store.receive(\.repositories.dismissToast)
    await store.finish()
  }
}
