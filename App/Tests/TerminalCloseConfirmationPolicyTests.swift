import AppKit
import Foundation
import Testing

@testable import Prowl

struct TerminalCloseConfirmationPolicyTests {
  @Test func multipleReasonsCountEachPaneOnce() {
    var candidate = TerminalCloseProtectionCandidate(
      hasAgent: true, agentDisplayState: .working, commandRunningDuration: nil
    )
    candidate.editingAge = 1
    let decision = TerminalCloseConfirmationPolicy.decision(for: [candidate])
    #expect(decision.protectedPaneCount == 1)
    #expect(decision.reasons == [.recentInput, .agentActive])
  }

  @Test func recentEditingProtectsIdlePanesUntilThreshold() {
    for hasAgent in [true, false] {
      for age in [0.0, 9.9, 10.0, 10.1] {
        var candidate = TerminalCloseProtectionCandidate(
          hasAgent: hasAgent, agentDisplayState: .idle, commandRunningDuration: nil
        )
        candidate.editingAge = age
        let decision = TerminalCloseConfirmationPolicy.decision(for: [candidate])
        #expect(decision.requiresConfirmation == (age <= 10))
      }
    }
  }

  @Test func compositionProtectsEvenAfterEditingTimeout() {
    var candidate = TerminalCloseProtectionCandidate(
      hasAgent: true, agentDisplayState: .idle, commandRunningDuration: nil
    )
    candidate.editingAge = 60
    candidate.hasMarkedText = true
    let decision = TerminalCloseConfirmationPolicy.decision(for: [candidate])
    #expect(decision.reasons == [.recentInput])
    let message = TerminalCloseConfirmationPolicy.informativeMessage(
      for: decision,
      worktreeName: "wt"
    )
    #expect(message == "This will close 1 pane in “wt” with recent input. Closing may lose unsubmitted input.")
  }

  @Test func editingKeyClassificationExcludesNavigationAndShortcuts() {
    #expect(TerminalEditingActivity.isEditingKey(keyCode: 0, modifiers: [], text: "a"))
    #expect(TerminalEditingActivity.isEditingKey(keyCode: 51, modifiers: [], text: nil))
    #expect(TerminalEditingActivity.isEditingKey(keyCode: 117, modifiers: [.option], text: nil))
    for code: UInt16 in [36, 48, 53, 123, 124, 125, 126] {
      #expect(!TerminalEditingActivity.isEditingKey(keyCode: code, modifiers: [], text: nil))
    }
    #expect(!TerminalEditingActivity.isEditingKey(keyCode: 13, modifiers: [.command], text: "w"))
    #expect(!TerminalEditingActivity.isEditingKey(keyCode: 8, modifiers: [.control], text: "c"))
    #expect(!TerminalEditingActivity.isEditingKey(keyCode: 0, modifiers: [], text: "\u{F700}"))
  }

  @Test func agentWorkingBlockedAndDoneRequireConfirmation() {
    let protectedStates: [AgentDisplayState] = [.working, .blocked, .done]

    for state in protectedStates {
      let decision = TerminalCloseConfirmationPolicy.decision(
        for: [
          TerminalCloseProtectionCandidate(
            hasAgent: true,
            agentDisplayState: state,
            commandRunningDuration: nil
          )
        ]
      )

      #expect(decision.requiresConfirmation)
      #expect(decision.protectedPaneCount == 1)
    }
  }

  /// The archive from the CLI: nobody views panes there, so a result that nobody saw does
  /// not protect. Work that runs or waits still does, and so does recent input.
  @Test func anUnseenResultDoesNotProtectWhenItIsNotAsked() {
    func decision(_ state: AgentDisplayState, editingAge: TimeInterval? = nil) -> TerminalCloseConfirmationDecision {
      TerminalCloseConfirmationPolicy.decision(
        for: [
          TerminalCloseProtectionCandidate(
            hasAgent: true, agentDisplayState: state, commandRunningDuration: nil, editingAge: editingAge)
        ],
        protectsUnseenResult: false
      )
    }

    #expect(decision(.done).requiresConfirmation == false)
    #expect(decision(.working).reasons == [.agentActive])
    #expect(decision(.blocked).reasons == [.agentActive])
    #expect(decision(.done, editingAge: 1).reasons == [.recentInput])
  }

  @Test func agentIdleDoesNotRequireConfirmation() {
    let decision = TerminalCloseConfirmationPolicy.decision(
      for: [
        TerminalCloseProtectionCandidate(
          hasAgent: true,
          agentDisplayState: .idle,
          commandRunningDuration: 30
        )
      ]
    )

    #expect(decision.requiresConfirmation == false)
  }

  @Test func nonAgentCommandRequiresConfirmationOnlyAfterThreshold() {
    let shortCommand = TerminalCloseConfirmationPolicy.decision(
      for: [
        TerminalCloseProtectionCandidate(
          hasAgent: false,
          agentDisplayState: nil,
          commandRunningDuration: 9.9
        )
      ]
    )
    let longCommand = TerminalCloseConfirmationPolicy.decision(
      for: [
        TerminalCloseProtectionCandidate(
          hasAgent: false,
          agentDisplayState: nil,
          commandRunningDuration: 10
        )
      ]
    )
    let finishedCommand = TerminalCloseConfirmationPolicy.decision(
      for: [
        TerminalCloseProtectionCandidate(
          hasAgent: false,
          agentDisplayState: nil,
          commandRunningDuration: nil
        )
      ]
    )

    #expect(shortCommand.requiresConfirmation == false)
    #expect(longCommand.requiresConfirmation)
    #expect(finishedCommand.requiresConfirmation == false)
  }

  @Test func countsProtectedPanesAcrossTab() {
    let decision = TerminalCloseConfirmationPolicy.decision(
      for: [
        TerminalCloseProtectionCandidate(
          hasAgent: true,
          agentDisplayState: .working,
          commandRunningDuration: nil
        ),
        TerminalCloseProtectionCandidate(
          hasAgent: false,
          agentDisplayState: nil,
          commandRunningDuration: 14
        ),
        TerminalCloseProtectionCandidate(
          hasAgent: true,
          agentDisplayState: .idle,
          commandRunningDuration: 20
        ),
      ]
    )

    #expect(decision.requiresConfirmation)
    #expect(decision.protectedPaneCount == 2)
    #expect(decision.reasons.contains(.agentActive))
    #expect(decision.reasons.contains(.longRunningCommand))
  }

  @Test func informativeMessageNamesWorktree() {
    let decision = TerminalCloseConfirmationPolicy.decision(
      for: [
        TerminalCloseProtectionCandidate(
          hasAgent: true,
          agentDisplayState: .working,
          commandRunningDuration: nil
        )
      ]
    )

    let message = TerminalCloseConfirmationPolicy.informativeMessage(
      for: decision,
      worktreeName: "feature/foo"
    )

    #expect(
      message
        == "This will close 1 pane in “feature/foo” with active agent work or an unseen agent result."
    )
  }

  @Test func informativeMessageAggregatesMixedReasons() {
    let decision = TerminalCloseConfirmationPolicy.decision(
      for: [
        TerminalCloseProtectionCandidate(
          hasAgent: true,
          agentDisplayState: .working,
          commandRunningDuration: nil
        ),
        TerminalCloseProtectionCandidate(
          hasAgent: false,
          agentDisplayState: nil,
          commandRunningDuration: 30
        ),
      ]
    )

    let message = TerminalCloseConfirmationPolicy.informativeMessage(
      for: decision,
      worktreeName: "wt"
    )

    #expect(
      message
        == "This will close 2 panes in “wt” with active agent work, unseen agent results, or long-running commands."
    )
  }
  /// A coordinator that asked and ended its turn is idle, and its question goes away with the pane.
  @Test(arguments: [
    (
      [CoordinatorQuestions(count: 1, row: .goesAway)],
      "The coordinator has 1 question without an answer. Its row goes away too."
    ),
    (
      [.init(count: 2, row: .stays)],
      "The coordinator has 2 questions without an answer. "
        + "Its row stays. You can still answer. The coordinator gets your answer when you resume it."
    ),
    (
      [.init(count: 1, row: .stays), .init(count: 2, row: .goesAway)],
      "2 coordinators have 3 questions without an answer. A row with no open Mission goes away too."
    ),
    (
      [.init(count: 1, row: .stays), .init(count: 1, row: .stays)],
      "2 coordinators have 2 questions without an answer. "
        + "Their rows stay. You can still answer. The coordinators get your answers when you resume them."
    ),
    // A coordinator with no row in the sidebar: the text names no row.
    ([.init(count: 1, row: .notListed)], "The coordinator has 1 question without an answer."),
    (
      [.init(count: 1, row: .stays), .init(count: 1, row: .notListed)],
      "2 coordinators have 2 questions without an answer."
    ),
    (
      [.init(count: 1, row: .goesAway), .init(count: 1, row: .notListed)],
      "2 coordinators have 2 questions without an answer. A row with no open Mission goes away too."
    ),
  ]) func unansweredQuestionsNeedAConfirmation(questions: [CoordinatorQuestions], text: String) {
    let candidates = questions.map { questions in
      TerminalCloseProtectionCandidate(
        hasAgent: true, agentDisplayState: .idle, commandRunningDuration: nil, questions: questions)
    }
    let decision = TerminalCloseConfirmationPolicy.decision(for: candidates)
    #expect(decision.requiresConfirmation && decision.protectedPaneCount == questions.count)
    let message = TerminalCloseConfirmationPolicy.informativeMessage(for: decision, worktreeName: "wt")
    #expect(message == "This will close \(questions.count) \(questions.count == 1 ? "pane" : "panes") in “wt”. " + text)
  }

  @Test func questionsComeAfterTheOtherReasons() {
    let decision = TerminalCloseConfirmationPolicy.decision(for: [
      .init(
        hasAgent: true, agentDisplayState: .working, commandRunningDuration: nil,
        questions: .init(count: 1, row: .goesAway))
    ])
    #expect(decision.protectedPaneCount == 1)
    #expect(
      TerminalCloseConfirmationPolicy.informativeMessage(for: decision, worktreeName: "wt")
        == "This will close 1 pane in “wt” with active agent work or an unseen agent result. "
        + "The coordinator has 1 question without an answer. Its row goes away too.")
  }
}
