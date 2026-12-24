import Foundation
import Testing

@testable import Prowl

struct AgentRuntimeAdapterTests {
  /// docs-ai 103 A6a: Claude Code takes `--resume <id>` after its options; Codex takes the
  /// `resume` subcommand first, then the options, then the ID; the stub takes `--resume <id>`.
  @Test func resumeFormsPlaceTheProfileOptionsPerRuntime() throws {
    let configuration = AgentLaunchConfiguration(
      model: "m1", executionMode: .unrestricted, reasoningEffort: "high", extraArguments: ["--extra"])
    func resume(_ runtime: AgentProfileRuntime) throws -> AgentInvocation {
      try AgentRuntimeAdapterRegistry.makeStartInvocation(
        AgentStartRequest(
          runtime: runtime, intent: .resume(sessionID: "S1"), configuration: configuration,
          dedicatedHome: URL(fileURLWithPath: "/tmp/homes/P1", isDirectory: true)))
    }
    #expect(
      try resume(.claude)
        == AgentInvocation(
          executable: "claude",
          arguments: [
            "--model", "m1", "--effort", "high", "--dangerously-skip-permissions", "--extra", "--resume", "S1",
          ]))
    #expect(
      try resume(.codex)
        == AgentInvocation(
          executable: "codex",
          arguments: [
            "resume", "--model", "m1", "-c", "model_reasoning_effort=high",
            "--dangerously-bypass-approvals-and-sandbox", "-c", "check_for_update_on_startup=false",
            "--extra", "S1",
          ]))
    var resumable: Set<AgentProfileRuntime> = [.claude, .codex]
    #if DEBUG
      resumable.insert(.stub)
      #expect(try resume(.stub) == AgentInvocation(executable: "prowl-stub", arguments: ["--extra", "--resume", "S1"]))
    #endif
    for runtime in AgentProfileRuntime.allCases {
      #expect(AgentRuntimeAdapterRegistry.canResume(runtime) == resumable.contains(runtime))
      guard !resumable.contains(runtime) else { continue }
      #expect(throws: AgentRuntimeError.unsupportedStartIntent(runtime, .resume(sessionID: "S1"))) {
        try resume(runtime)
      }
    }
  }

  /// Nobody may look at the pane of a resume, so the update prompt of Codex must not stop it. Codex
  /// uses the last value of a key, so a value in the Profile comes after the generated one and wins.
  @Test func onlyACodexResumeTurnsTheUpdatePromptOffAndTheProfileCanTurnItOn() throws {
    let userValue = ["-c", "check_for_update_on_startup=true"]
    func arguments(_ intent: AgentStartIntent, _ extraArguments: [String]) throws -> [String] {
      try AgentRuntimeAdapterRegistry.makeStartInvocation(
        AgentStartRequest(
          runtime: .codex, intent: intent,
          configuration: AgentLaunchConfiguration(extraArguments: extraArguments))
      ).arguments
    }
    #expect(
      try arguments(.resume(sessionID: "S1"), userValue)
        == ["resume", "-c", "check_for_update_on_startup=false"] + userValue + ["S1"])
    #expect(try arguments(.interactive, []) == [])
    #expect(try arguments(.prompt("Go"), userValue) == userValue + ["Go"])
  }

  @Test func aResumePlanHasNoPromptAndRefusesAnIDThatReadsAsAnOption() throws {
    let profile = AgentProfile(name: "Coder", runtime: .codex, model: "m2")
    let base = URL(fileURLWithPath: "/base", isDirectory: true)
    let plan = try AgentProfileLaunchPlanner.plan(
      for: profile, intent: .resume(sessionID: "019f4e9e"), homeBaseDirectory: base)
    #expect(
      plan.invocation.arguments == ["resume", "--model", "m2", "-c", "check_for_update_on_startup=false", "019f4e9e"])
    #expect(plan.surfaceEnvironment[AgentProfileLaunchPlanner.promptCarrierName] == nil)
    #expect(plan.terminalInput == "'codex' 'resume' '--model' 'm2' '-c' 'check_for_update_on_startup=false' '019f4e9e'")
    for invalid in ["", "--yolo", "a\0b"] {
      #expect(throws: AgentProfileLaunchPlanError.resumeSessionInvalid) {
        try AgentProfileLaunchPlanner.plan(for: profile, intent: .resume(sessionID: invalid), homeBaseDirectory: base)
      }
    }
  }

  private struct CatalogExpectation {
    let runtime: AgentProfileRuntime
    let agent: DetectedAgent
    let executable: String
    let arguments: [String]
  }

  private struct IntentExpectation {
    let runtime: AgentProfileRuntime
    let promptedArguments: [String]
    let headlessArguments: [String]
  }

  /// traecli's TUI notification defaults to off, so the adapter always injects
  /// the OSC 9 config that lets a finished turn reach Prowl's inbox.
  private static let traeNotificationArguments = [
    "-c", "tui.notifications=true",
    "-c", "tui.notification_method=osc9",
    "-c", "tui.notification_condition=always",
  ]

  @Test func profileRuntimeCatalogCoversEveryLaunchableCLI() throws {
    var expected = [
      CatalogExpectation(runtime: .claude, agent: .claude, executable: "claude", arguments: []),
      CatalogExpectation(runtime: .codex, agent: .codex, executable: "codex", arguments: []),
      CatalogExpectation(runtime: .gemini, agent: .gemini, executable: "gemini", arguments: []),
      CatalogExpectation(runtime: .cursor, agent: .cursor, executable: "cursor-agent", arguments: []),
      CatalogExpectation(
        runtime: .cline, agent: .cline, executable: "cline",
        arguments: ["--auto-approve", "false", "--tui"]),
      CatalogExpectation(runtime: .opencode, agent: .opencode, executable: "opencode", arguments: []),
      CatalogExpectation(runtime: .copilot, agent: .copilot, executable: "copilot", arguments: []),
      CatalogExpectation(runtime: .kimi, agent: .kimi, executable: "kimi", arguments: []),
      CatalogExpectation(
        runtime: .devin, agent: .devin, executable: "devin", arguments: ["--permission-mode", "auto"]),
      CatalogExpectation(runtime: .droid, agent: .droid, executable: "droid", arguments: []),
      CatalogExpectation(runtime: .amp, agent: .amp, executable: "amp", arguments: []),
      CatalogExpectation(runtime: .qoder, agent: .qoder, executable: "qodercli", arguments: []),
      CatalogExpectation(runtime: .qwen, agent: .qwen, executable: "qwen", arguments: []),
      CatalogExpectation(
        runtime: .grok, agent: .grok, executable: "grok",
        arguments: ["--permission-mode", "default"]),
      CatalogExpectation(runtime: .pi, agent: .pi, executable: "pi", arguments: []),
      CatalogExpectation(
        runtime: .omp, agent: .omp, executable: "omp",
        arguments: ["--approval-mode", "always-ask"]),
      CatalogExpectation(runtime: .antigravity, agent: .antigravity, executable: "agy", arguments: []),
      CatalogExpectation(
        runtime: .trae, agent: .trae, executable: "traecli",
        arguments: Self.traeNotificationArguments),
    ]

    #if DEBUG
      expected.append(.init(runtime: .stub, agent: .stub, executable: "prowl-stub", arguments: []))
    #endif
    #expect(AgentProfileRuntime.allCases.count == expected.count)
    for expectation in expected {
      let invocation = try AgentRuntimeAdapterRegistry.makeStartInvocation(
        AgentStartRequest(runtime: expectation.runtime, intent: .interactive)
      )
      #expect(expectation.runtime.agent == expectation.agent)
      #expect(invocation.executable == expectation.executable)
      #expect(invocation.arguments == expectation.arguments)
    }
    #expect(AgentRuntimeAdapterRegistry.launchableAgents == DetectedAgent.allCases)
  }

  @Test func promptedAndHeadlessStartsUseRuntimeSpecificCLISemantics() throws {
    let expected = [
      IntentExpectation(
        runtime: .claude, promptedArguments: ["Review this."], headlessArguments: ["-p", "Review this."]),
      IntentExpectation(
        runtime: .codex, promptedArguments: ["Review this."], headlessArguments: ["exec", "Review this."]),
      IntentExpectation(
        runtime: .gemini, promptedArguments: ["--prompt-interactive", "Review this."],
        headlessArguments: ["--prompt", "Review this."]),
      IntentExpectation(
        runtime: .cursor, promptedArguments: ["Review this."], headlessArguments: ["--print", "Review this."]),
      IntentExpectation(
        runtime: .cline,
        promptedArguments: ["--auto-approve", "false", "--tui", "Review this."],
        headlessArguments: ["--auto-approve", "false", "Review this."]),
      IntentExpectation(
        runtime: .opencode, promptedArguments: ["--prompt", "Review this."],
        headlessArguments: ["run", "Review this."]),
      IntentExpectation(
        runtime: .copilot, promptedArguments: ["--interactive", "Review this."],
        headlessArguments: ["--prompt", "Review this."]),
      IntentExpectation(
        runtime: .kimi, promptedArguments: ["--prompt", "Review this."],
        headlessArguments: ["--print", "--prompt", "Review this."]),
      IntentExpectation(
        runtime: .devin,
        promptedArguments: ["--permission-mode", "auto", "--", "Review this."],
        headlessArguments: ["--permission-mode", "auto", "--print", "--", "Review this."]),
      IntentExpectation(
        runtime: .droid, promptedArguments: ["Review this."], headlessArguments: ["exec", "Review this."]),
      IntentExpectation(
        runtime: .qoder, promptedArguments: ["--prompt-interactive", "Review this."],
        headlessArguments: ["--print", "Review this."]),
      IntentExpectation(
        runtime: .qwen, promptedArguments: ["--prompt-interactive", "Review this."],
        headlessArguments: ["--prompt", "Review this."]),
      IntentExpectation(
        runtime: .grok,
        promptedArguments: ["--permission-mode", "default", "Review this."],
        headlessArguments: ["--permission-mode", "default", "--single", "Review this."]),
      IntentExpectation(
        runtime: .pi, promptedArguments: ["Review this."], headlessArguments: ["--print", "Review this."]),
      IntentExpectation(
        runtime: .omp,
        promptedArguments: ["--approval-mode", "always-ask", "Review this."],
        headlessArguments: ["--approval-mode", "always-ask", "--print", "Review this."]),
      IntentExpectation(
        runtime: .antigravity,
        promptedArguments: ["--prompt-interactive", "Review this."],
        headlessArguments: ["--print", "Review this."]),
      IntentExpectation(
        runtime: .trae,
        promptedArguments: Self.traeNotificationArguments + ["Review this."],
        headlessArguments: ["exec"] + Self.traeNotificationArguments + ["Review this."]),
    ]

    for expectation in expected {
      let prompted = try AgentRuntimeAdapterRegistry.makeStartInvocation(
        AgentStartRequest(runtime: expectation.runtime, intent: .prompt("Review this."))
      )
      let headless = try AgentRuntimeAdapterRegistry.makeStartInvocation(
        AgentStartRequest(runtime: expectation.runtime, intent: .headless("Review this."))
      )
      #expect(prompted.arguments == expectation.promptedArguments)
      #expect(headless.arguments == expectation.headlessArguments)
    }

    #expect(
      throws: AgentRuntimeError.unsupportedStartIntent(.amp, .prompt("Review this."))
    ) {
      try AgentRuntimeAdapterRegistry.makeStartInvocation(
        AgentStartRequest(runtime: .amp, intent: .prompt("Review this."))
      )
    }
    let ampHeadless = try AgentRuntimeAdapterRegistry.makeStartInvocation(
      AgentStartRequest(runtime: .amp, intent: .headless("Review this."))
    )
    #expect(ampHeadless.arguments == ["--execute", "Review this."])
  }

  @Test func profileOptionsAreCapabilityGated() throws {
    var noModel: Set<AgentProfileRuntime> = [.droid, .amp]
    var noReasoning: Set<AgentProfileRuntime> = [.gemini, .cursor, .kimi, .droid, .devin]
    #if DEBUG
      noModel.insert(.stub)
      noReasoning.insert(.stub)
    #endif
    let executionModeSelection: Set<AgentProfileRuntime> = [
      .claude, .codex, .gemini, .cursor, .cline, .opencode, .copilot, .kimi, .qoder, .qwen, .grok,
      .omp, .devin, .antigravity, .trae,
    ]
    let isolated: Set<AgentProfileRuntime> = [
      .claude, .codex, .gemini, .cline, .copilot, .qoder, .qwen, .pi, .omp, .trae,
    ]

    for runtime in AgentProfileRuntime.allCases {
      let adapter = try #require(AgentRuntimeAdapterRegistry.profileAdapter(for: runtime))
      #expect(adapter.supportsModelSelection == !noModel.contains(runtime))
      #expect(adapter.supportsReasoningEffort == !noReasoning.contains(runtime))
      #expect(
        adapter.executionModeOptions
          == (executionModeSelection.contains(runtime) ? [.standard, .unrestricted] : [])
      )
      #expect(adapter.supportsAccountIsolation == isolated.contains(runtime))
    }
  }

  @Test func expandedRuntimeOptionsRenderOnlyVerifiedFields() throws {
    let configuration = AgentLaunchConfiguration(
      model: "model-x",
      executionMode: .unrestricted,
      reasoningEffort: "high"
    )
    let expected: [(AgentProfileRuntime, [String])] = [
      (.gemini, ["--model", "model-x", "--approval-mode", "yolo", "--sandbox=false"]),
      (.cursor, ["--model", "model-x", "--yolo", "--sandbox", "disabled"]),
      (.cline, ["--model", "model-x", "--thinking", "high", "--auto-approve", "true", "--tui"]),
      (.opencode, ["--model", "model-x", "--variant", "high", "--auto"]),
      (.copilot, ["--model", "model-x", "--reasoning-effort", "high", "--allow-all"]),
      (.kimi, ["--model", "model-x", "--yolo"]),
      (.droid, []),
      (.amp, ["--effort", "high"]),
      (.qoder, ["--model", "model-x", "--reasoning-effort", "high", "--dangerously-skip-permissions"]),
      (.qwen, ["--model", "model-x", "--reasoning-effort", "high", "--approval-mode", "yolo", "--sandbox=false"]),
      (
        .grok,
        [
          "--model", "model-x", "--reasoning-effort", "high", "--permission-mode", "bypassPermissions",
          "--sandbox", "off",
        ]
      ),
      (.pi, ["--model", "model-x", "--thinking", "high"]),
      (.omp, ["--model", "model-x", "--thinking", "high", "--approval-mode", "yolo"]),
      (.antigravity, ["--model", "model-x", "--effort", "high", "--dangerously-skip-permissions"]),
      (
        .trae,
        ["--model", "model-x", "-c", "model_reasoning_effort=high", "--dangerously-bypass-approvals-and-sandbox"]
          + Self.traeNotificationArguments
      ),
    ]

    for (runtime, arguments) in expected {
      let invocation = try AgentRuntimeAdapterRegistry.makeStartInvocation(
        AgentStartRequest(runtime: runtime, intent: .interactive, configuration: configuration)
      )
      #expect(invocation.arguments == arguments)
    }
  }

  @Test func guardedModesOverrideUnsafeRuntimeDefaults() throws {
    let expected: [(AgentProfileRuntime, [String])] = [
      (.cline, ["--auto-approve", "false", "--tui"]),
      (.grok, ["--permission-mode", "default"]),
      (.omp, ["--approval-mode", "always-ask"]),
    ]

    for (runtime, arguments) in expected {
      let invocation = try AgentRuntimeAdapterRegistry.makeStartInvocation(
        AgentStartRequest(runtime: runtime, intent: .interactive)
      )
      #expect(invocation.arguments == arguments)
    }
  }

  @Test func launchObservationUsesTheLastOccurrenceOfAnOption() {
    let cline = AgentRuntimeAdapterRegistry.observe(
      runtime: .cline,
      arguments: ["cline", "--auto-approve", "false", "--auto-approve", "true"]
    )
    #expect(cline.executionMode == .unrestricted)

    let omp = AgentRuntimeAdapterRegistry.observe(
      runtime: .omp,
      arguments: ["omp", "--approval-mode", "always-ask", "--approval-mode=yolo"]
    )
    #expect(omp.executionMode == .unrestricted)
  }

  @Test func codexStartBuildsUnrestrictedInvocation() throws {
    let invocation = try AgentRuntimeAdapterRegistry.makeStartInvocation(
      AgentStartRequest(
        agent: .codex,
        intent: .prompt("Continue the handoff."),
        configuration: AgentLaunchConfiguration(model: "gpt-5.4", executionMode: .unrestricted)
      )
    )

    #expect(invocation.executable == "codex")
    #expect(
      invocation.arguments
        == ["--model", "gpt-5.4", "--dangerously-bypass-approvals-and-sandbox", "Continue the handoff."]
    )
  }

  @Test func interactiveStartRendersNoPromptArgument() throws {
    let codex = try AgentRuntimeAdapterRegistry.makeStartInvocation(
      AgentStartRequest(agent: .codex, intent: .interactive)
    )
    #expect(codex.executable == "codex")
    #expect(codex.arguments.isEmpty)

    let claude = try AgentRuntimeAdapterRegistry.makeStartInvocation(
      AgentStartRequest(
        agent: .claude,
        intent: .interactive,
        configuration: AgentLaunchConfiguration(model: "claude-opus-5")
      )
    )
    #expect(claude.executable == "claude")
    #expect(claude.arguments == ["--model", "claude-opus-5"])
  }

  @Test func headlessStartRendersOneShotExecutionMode() throws {
    let codex = try AgentRuntimeAdapterRegistry.makeStartInvocation(
      AgentStartRequest(agent: .codex, intent: .headless("Summarize the repo."))
    )
    #expect(codex.arguments == ["exec", "Summarize the repo."])

    let claude = try AgentRuntimeAdapterRegistry.makeStartInvocation(
      AgentStartRequest(agent: .claude, intent: .headless("Summarize the repo."))
    )
    #expect(claude.arguments == ["-p", "Summarize the repo."])
  }

  @Test func reasoningEffortMapsToRuntimeSpecificOptions() throws {
    let claude = try AgentRuntimeAdapterRegistry.makeStartInvocation(
      AgentStartRequest(
        agent: .claude,
        intent: .interactive,
        configuration: AgentLaunchConfiguration(reasoningEffort: "high")
      )
    )
    #expect(claude.arguments == ["--effort", "high"])

    let codex = try AgentRuntimeAdapterRegistry.makeStartInvocation(
      AgentStartRequest(
        agent: .codex,
        intent: .interactive,
        configuration: AgentLaunchConfiguration(reasoningEffort: "xhigh")
      )
    )
    #expect(codex.arguments == ["-c", "model_reasoning_effort=xhigh"])
  }

  @Test func extraArgumentsAppendAfterAdapterOptionsBeforePrompt() throws {
    let invocation = try AgentRuntimeAdapterRegistry.makeStartInvocation(
      AgentStartRequest(
        agent: .codex,
        intent: .prompt("Go."),
        configuration: AgentLaunchConfiguration(
          model: "gpt-5.4",
          extraArguments: ["--search", "--cd", "/tmp/with space"]
        )
      )
    )
    #expect(
      invocation.arguments == ["--model", "gpt-5.4", "--search", "--cd", "/tmp/with space", "Go."]
    )
  }

  @Test func accountIsolationCapabilityIsDeclaredPerAdapter() {
    let codex = AgentRuntimeAdapterRegistry.adapter(for: .codex)
    #expect(codex?.supportsAccountIsolation == true)
    #expect(codex?.accountHomeEnvironmentVariable == "CODEX_HOME")

    let claude = AgentRuntimeAdapterRegistry.adapter(for: .claude)
    #expect(claude?.supportsAccountIsolation == true)
    #expect(claude?.accountHomeEnvironmentVariable == "CLAUDE_CONFIG_DIR")
    #expect(claude?.reasoningEffortSuggestions.contains("high") == true)
  }

  @Test func runtimeSuggestionsMatchCurrentCapabilities() {
    let codex = AgentRuntimeAdapterRegistry.adapter(for: .codex)
    #expect(
      codex?.modelSuggestions
        == [
          "gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.1-terra", "gpt-6.1-sol", "gpt-6-astra", "gpt-6-sol", "gpt-6-luna",
          "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna",
        ]
    )
    #expect(codex?.reasoningEffortSuggestions == ["low", "medium", "high", "xhigh", "max", "ultra"])

    let claude = AgentRuntimeAdapterRegistry.adapter(for: .claude)
    #expect(
      claude?.modelSuggestions == [
        "claude-fable-5-2", "claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5",
        "claude-fable-5-1", "claude-opus-5", "claude-sonnet-5",
      ]
    )
    #expect(claude?.reasoningEffortSuggestions == ["low", "medium", "high", "xhigh", "max"])
  }

  @Test func launchConfigurationDecodesLegacyPayloadWithoutNewFields() throws {
    let legacy = Data(#"{"model":"gpt-5.4","executionMode":"standard"}"#.utf8)
    let configuration = try JSONDecoder().decode(AgentLaunchConfiguration.self, from: legacy)
    #expect(configuration.model == "gpt-5.4")
    #expect(configuration.reasoningEffort == nil)
    #expect(configuration.extraArguments.isEmpty)
  }

  @Test func observedLaunchOnlyClaimsExplicitUnrestrictedMode() {
    let codex = AgentRuntimeAdapterRegistry.observe(
      agent: .codex,
      arguments: ["codex", "--model", "gpt-5.4", "--dangerously-bypass-approvals-and-sandbox"]
    )
    #expect(codex.model == "gpt-5.4")
    #expect(codex.executionMode == .unrestricted)

    let yolo = AgentRuntimeAdapterRegistry.observe(agent: .codex, arguments: ["codex", "--yolo"])
    #expect(yolo.executionMode == .unrestricted)

    let claude = AgentRuntimeAdapterRegistry.observe(
      agent: .claude,
      arguments: ["claude", "--allow-dangerously-skip-permissions"]
    )
    #expect(claude.executionMode == nil)
  }

  @Test func inheritedConfigurationCarriesOnlyPortableSourceIntent() {
    let observation = AgentLaunchObservation(model: "gpt-5.4", executionMode: .unrestricted)

    let claude = AgentRuntimeAdapterRegistry.inheritedConfiguration(
      from: .codex,
      observation: observation,
      to: .claude
    )
    #expect(claude.model == nil)
    #expect(claude.executionMode == .unrestricted)

    let codex = AgentRuntimeAdapterRegistry.inheritedConfiguration(
      from: .codex,
      observation: observation,
      to: .codex
    )
    #expect(codex.model == "gpt-5.4")
    #expect(codex.executionMode == .unrestricted)
  }

  @Test func terminalInputQuotesEveryArgument() {
    let invocation = AgentInvocation(
      executable: "codex",
      arguments: ["exec", "resume", "session id", "Write 'current.md'\nwithout shell injection."]
    )

    #expect(
      invocation.terminalInput
        == "'codex' 'exec' 'resume' 'session id' 'Write '\"'\"'current.md'\"'\"'\nwithout shell injection.'"
    )
  }

}
