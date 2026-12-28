#if DEBUG
  import ProwlCLIShared

  nonisolated struct StubRuntimeAdapter: AgentRuntimeAdapter {
    let runtime = AgentProfileRuntime.stub
    let displayName = "Prowl Stub"

    let signalHooks: AgentSignalHookCapability? = .init(
      runtime: .stub, nativeEvents: AgentNativeHookDecoder.nativeEvents(for: .stub)
    )

    func observe(arguments: [String]) -> AgentLaunchObservation { .init() }

    func makeStartInvocation(_ request: AgentStartRequest) throws -> AgentInvocation {
      let arguments = request.configuration.extraArguments
      switch request.intent {
      case .interactive:
        return AgentInvocation(executable: runtime.rawValue, arguments: arguments)
      case .resume(let sessionID):
        return AgentInvocation(executable: runtime.rawValue, arguments: arguments + ["--resume", sessionID])
      case .prompt(let prompt):
        return AgentInvocation(executable: runtime.rawValue, arguments: arguments + [prompt])
      case .headless:
        throw AgentRuntimeError.unsupportedStartIntent(runtime, request.intent)
      }
    }
  }
#endif
