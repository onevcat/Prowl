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
      guard request.intent == .interactive else {
        throw AgentRuntimeError.unsupportedStartIntent(runtime, request.intent)
      }
      return AgentInvocation(executable: runtime.rawValue, arguments: request.configuration.extraArguments)
    }
  }
#endif
