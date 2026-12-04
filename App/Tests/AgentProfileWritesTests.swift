import Foundation
import Testing

@testable import Prowl

struct AgentProfileWritesTests {
  @Test func addAppendsAndRefusesABlankNameOrAKnownID() {
    let first = AgentProfile(name: "Codex", runtime: .codex)
    var settings = UserGlobalSettings(customCommands: [], agentProfiles: [first])

    let second = AgentProfile(name: " Claude ", runtime: .claude)
    settings.addAgentProfile(second)
    #expect(settings.agentProfiles.map(\.name) == ["Codex", "Claude"])

    settings.addAgentProfile(AgentProfile(name: "  ", runtime: .claude))
    settings.addAgentProfile(AgentProfile(id: first.id, name: "Again", runtime: .codex))
    #expect(settings.agentProfiles.map(\.name) == ["Codex", "Claude"])
  }

  @Test func updateChangesOnlyTheNamedProfileAndReturnsIt() {
    let first = AgentProfile(name: "Codex", runtime: .codex)
    let second = AgentProfile(name: "Claude", runtime: .claude)
    var settings = UserGlobalSettings(customCommands: [], agentProfiles: [first, second])

    let stored = settings.updateAgentProfile(second.id) {
      $0.model = "opus"
      $0.name = " Claude · Deep "
    }

    var expected = second
    expected.model = "opus"
    expected.name = "Claude · Deep"
    #expect(stored == expected)
    #expect(settings.agentProfiles == [first, expected])
    #expect(settings.updateAgentProfile(UUID()) { $0.model = "x" } == nil)
  }

  @Test func updateKeepsTheStoredNameWhenTheNewNameIsBlank() {
    let profile = AgentProfile(name: "Codex", runtime: .codex)
    var settings = UserGlobalSettings(customCommands: [], agentProfiles: [profile])

    settings.updateAgentProfile(profile.id) {
      $0.name = "   "
      $0.model = "gpt-5.6-sol"
    }

    #expect(settings.agentProfiles.first?.name == "Codex")
    #expect(settings.agentProfiles.first?.model == "gpt-5.6-sol")
  }

  @Test func updateCannotChangeTheID() {
    let profile = AgentProfile(name: "Codex", runtime: .codex)
    var settings = UserGlobalSettings(customCommands: [], agentProfiles: [profile])

    settings.updateAgentProfile(profile.id) { $0.id = UUID() }

    #expect(settings.agentProfiles.first?.id == profile.id)
  }

  @Test func removeDropsOnlyTheNamedProfile() {
    let first = AgentProfile(name: "Codex", runtime: .codex)
    let second = AgentProfile(name: "Claude", runtime: .claude)
    var settings = UserGlobalSettings(customCommands: [], agentProfiles: [first, second])

    settings.removeAgentProfile(first.id)

    #expect(settings.agentProfiles == [second])
  }
}
