import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// A close from an agent never waits for the dialog of Prowl. A close from the person does, as before.
@MainActor
struct CLICloseRulesTests {
  @Test(arguments: [LifecycleResource.pane, .tab])
  func anAgentGetsARefusalWithTheReasons(_ resource: LifecycleResource) async throws {
    let terminal = Terminal(resource)
    terminal.work.protectedPanes = [
      .init(id: "P1", tabID: "T1", reasons: [.recentInput, .agentActive]),
      .init(id: "P2", tabID: "T1", reasons: [.longRunningCommand]),
    ]

    let response = await terminal.close()

    #expect(terminal.closes.isEmpty)
    let error = try #require(response.error)
    #expect(error.code == CLIErrorCode.closeProtected)
    #expect(try error.details?.decode(as: WorktreeProtectedDetails.self).panes == terminal.work.protectedPanes)
    for text in [
      "did not close the \(resource.rawValue)", "an agent works", "a command there has reported", "it got input",
    ] {
      #expect(error.message.contains(text))
    }
    // The first advice is to wait.
    let wait = try #require(error.message.range(of: "Wait until that ends"))
    let force = try #require(error.message.range(of: "--force"))
    #expect(wait.lowerBound < force.lowerBound)
  }

  @Test func aResultThatNobodySawIsOnlyAWarning() async throws {
    let terminal = Terminal(.pane)
    terminal.work.unseenResultPaneIDs = ["P1"]

    let response = await terminal.close()

    // The app does not ask again.
    #expect(terminal.closes == [true])
    let warnings = try #require(try response.data?.decode(as: LifecycleCommandPayload.self).warnings)
    #expect(warnings.map(\.code) == [.unseenResult])
    #expect(warnings[0].message.contains("P1") && warnings[0].runtime == nil)
  }

  @Test func aCloseWithNoWorkHasNoWarning() async throws {
    let terminal = Terminal(.pane)
    let response = await terminal.close()
    #expect(try response.data?.decode(as: LifecycleCommandPayload.self).warnings == nil)
    #expect(terminal.closes == [true])
  }

  @Test func forceClosesProtectedWork() async {
    let terminal = Terminal(.pane)
    terminal.work.protectedPanes = [.init(id: "P1", tabID: "T1", reasons: [.agentActive])]
    #expect(await terminal.close(force: true).ok)
    #expect(terminal.closes == [true])
  }

  @Test func theAppAsksThePerson() async throws {
    let terminal = Terminal(.pane)
    terminal.isAgent = false
    terminal.work = .init(
      protectedPanes: [.init(id: "P1", tabID: "T1", reasons: [.agentActive])], unseenResultPaneIDs: ["P1"])

    let response = await terminal.close()

    #expect(terminal.closes == [false])
    #expect(try response.data?.decode(as: LifecycleCommandPayload.self).warnings == nil)
  }

  @Test(arguments: [(false, "cancelled"), (true, "already shows a close prompt")])
  func aCloseThatFailsSaysWhy(isPromptOpen: Bool, text: String) async {
    let terminal = Terminal(.pane)
    (terminal.isAgent, terminal.isPromptOpen, terminal.canClose) = (false, isPromptOpen, false)
    let error = await terminal.close().error
    #expect(error?.code == CLIErrorCode.closeFailed)
    #expect(error?.message.contains(text) == true)
  }

  /// `pane close` and `tab close` are the old names of the command.
  @Test(arguments: [true, false])
  func theOldNamesHaveTheSameRules(_ isAgent: Bool) async {
    for resource in [LifecycleResource.pane, .tab] {
      let terminal = Terminal(resource)
      terminal.isAgent = isAgent
      terminal.work.protectedPanes = [.init(id: "P1", tabID: "T1", reasons: [.agentActive])]
      let response = await terminal.closeWithTheOldName()
      #expect(response.ok != isAgent)
      #expect(response.error?.code == (isAgent ? CLIErrorCode.closeProtected : nil))
      #expect(terminal.closes == (isAgent ? [] : [false]))
    }
  }

  @MainActor
  private final class Terminal {
    let resource: LifecycleResource
    var isAgent = true
    var isPromptOpen = false
    var canClose = true
    var work = CLICloseRules.Work()
    /// The `force` of each close.
    var closes: [Bool] = []

    init(_ resource: LifecycleResource) {
      self.resource = resource
    }

    private var target: TabResolvedTarget {
      TabResolvedTarget(
        worktreeID: "wt", worktreeName: "main", worktreePath: "/tmp/wt", worktreeRootPath: "/tmp/wt",
        worktreeKind: "git", tabID: "T1", tabTitle: "Tab", tabSelected: true, paneID: "P1", paneTitle: "Pane",
        paneCWD: nil, paneFocused: true)
    }

    private var rules: CLICloseRules {
      CLICloseRules(isAgent: { _ in self.isAgent }, work: { _ in self.work }, isPromptOpen: { self.isPromptOpen })
    }

    private func end(_ force: Bool) -> Bool {
      closes.append(force)
      return canClose
    }

    func close(force: Bool = false) async -> CommandResponse {
      let target = target
      let handler = LifecycleCommandHandler(
        resolveCreateTarget: { _ in .success(target) },
        resolveCloseTarget: { _ in .success(.init(resource: self.resource, target: target)) },
        createTab: { _, _ in nil }, createPane: { _, _ in nil },
        closeTab: { _, force in self.end(force) }, closePane: { _, force in self.end(force) }, closeRules: rules)
      return await handler.handle(
        envelope: CommandEnvelope(output: .json, command: .close(CloseInput(selector: .auto("p1"), force: force))),
        context: CLICommandContext())
    }

    func closeWithTheOldName() async -> CommandResponse {
      let target = target
      if resource == .pane {
        let handler = PaneCommandHandler(
          resolveProvider: { _ in .success(target) }, closePane: { _, force in self.end(force) }, closeRules: rules)
        return await handler.handle(
          envelope: CommandEnvelope(output: .json, command: .pane(PaneInput(action: .close, selector: .pane("p1")))),
          context: CLICommandContext())
      }
      let handler = TabCommandHandler(
        resolveProvider: { _ in .success(target) }, createTab: { _, _ in nil },
        closeTab: { _, force in self.end(force) }, closeRules: rules)
      return await handler.handle(
        envelope: CommandEnvelope(output: .json, command: .tab(TabInput(action: .close, selector: .tab("t1")))),
        context: CLICommandContext())
    }
  }
}
