#if DEBUG
  import Foundation
  import ProwlCLIShared
  import Testing

  @testable import Prowl

  struct StubAgentTests {
    @MainActor
    @Test("delivery-states") func deliveryStates() async throws {
      let adapter = try #require(AgentComposerAdapters.adapter(for: .stub))
      var screen = "Stub> keep this"
      var inputs: [String] = []
      var submissions = 0
      let delivery = AgentPromptDelivery(
        observe: {
          let reading = adapter.read(AgentScreenSnapshot(text: screen), styledSnapshot: { nil })
          let text: String? =
            switch reading {
            case .draft(let draft): draft.text
            case .empty: ""
            case .unrecognized: nil
            }
          return .init(composer: text, editingRevision: nil, hasMarkedText: false)
        },
        insert: {
          inputs.append($0)
          screen += $0
          return true
        },
        submit: {
          submissions += 1
          return true
        },
        clock: YieldingClock(), adapter: adapter
      )
      let text = AgentDispatchPrompt.pointer(id: "j123")
      #expect(await delivery.deliver(text) == .notInserted)
      #expect(inputs.isEmpty && submissions == 0)
      #expect(screen == "Stub> keep this")
      screen = "Stub> "
      #expect(await delivery.deliver(text) == .submitted)
      #expect(inputs == [text])
      #expect(submissions == 1)
    }

    @Test func stubReportsDriveTheMachine() throws {
      let agent = try #require(identifyAgent(processName: "prowl-stub"))
      #expect(agent == .stub)
      #expect(agent.programStatusApp == "prowl-stub")
      #expect(ProgramStatusSupport.level(for: agent) == .verified)
      let adapter = try #require(AgentComposerAdapters.adapter(for: agent))
      func read(_ text: String) -> AgentComposerReading {
        adapter.read(AgentScreenSnapshot(text: text), styledSnapshot: { nil })
      }
      #expect(read("Stub> ") == .empty)
      #expect(read("other text") == .unrecognized)
      #expect(read("Stub> keep this") == .draft(.init(text: "keep this", isComplete: true)))
      #expect(adapter.pasteConfirmation(for: .dispatch) == .required)
      #expect(adapter.clearPlan == .unsupported)

      var machine = AgentStateMachine()
      var revision: UInt64 = 0
      func step(_ report: ProgramStatusEvidence, _ state: AgentRawState, _ reason: String) {
        revision += 1
        let now = Double(revision)
        let decision = machine.receive(.programStatus(report, revision: revision), now: now)
        #expect(decision.state == state)
        #expect(decision.reason.identifier == reason)
        #expect(machine.receive(.programStatus(nil, revision: revision), now: now) == decision)
      }
      step(.init(root: .idle), .idle, "osc.idle")
      step(.init(root: .working), .working, "osc.working")
      step(.init(root: .blocked, rootKind: .permission), .blocked, "osc.blocked.permission")
      step(.init(root: .error), .idle, "osc.error")
      step(.init(root: .working), .working, "osc.working")
      step(.init(root: .done), .idle, "osc.done")
    }

    @Test func settingsDoNotOfferTheStub() throws {
      let others = AgentProfileRuntime.allCases.filter { $0 != .stub }
      #expect(AgentProfileRuntime.selectableCases() == others)
      #expect(AgentProfileRuntime.selectableCases(including: .claude) == others)
      // The editor of a stub profile that the runner added must still show its runtime.
      #expect(AgentProfileRuntime.selectableCases(including: .stub) == AgentProfileRuntime.allCases)
      #expect(AgentProfileRuntime(rawValue: "prowl-stub") == .stub)
    }

    @Test func profileRegistersTurnSignals() throws {
      let runtime = try #require(AgentRuntimeAdapterRegistry.adapter(for: .stub))
      let hooks = try #require(runtime.signalHooks)
      let payload = Data(#"{"hook_event_name":"end","cwd":"/tmp","session_id":"worker"}"#.utf8)
      let signal = try AgentNativeHookDecoder.decode(runtime: hooks.runtime, nativeEvent: "end", payload: payload)
      #expect(signal.event == .turnEnded)
      #expect(throws: AgentNativeHookDecodeError.eventMismatch) {
        try AgentNativeHookDecoder.decode(runtime: hooks.runtime, nativeEvent: "permission", payload: payload)
      }
      #expect(hooks.runtime.rawValue == "prowl-stub")
      #expect(
        hooks.nativeEvents == [
          "start": .sessionStart, "permission": .needsInput, "end": .turnEnded, "StopFailure": .turnEnded,
        ])
    }
  }
#endif
