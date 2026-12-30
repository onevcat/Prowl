import ComposableArchitecture
import Foundation
import ProwlCLIShared

/// Process-scoped switches.
nonisolated struct FeatureFlags: Equatable, Sendable {
  let workflowUI: Bool
  /// A process keeps its choice until the next launch, like the workflow switch.
  static let missionsKey = "missionsEnabled"
  let missions: Bool
  let missionsDisabledByEnvironment: Bool

  init(environment: [String: String], missionsEnabled: Bool = false) {
    workflowUI = environment["PROWL_WORKFLOW_UI"].map { $0 == "1" } ?? true
    #if DEBUG
      let override = environment[MissionSwitch.name].map { $0 == "1" }
      missions = override ?? missionsEnabled
      missionsDisabledByEnvironment = override == false
    #else
      missions = missionsEnabled
      missionsDisabledByEnvironment = false
    #endif
  }

  func showsSkill(_ id: String) -> Bool {
    switch id {
    case "prowl-workflow": workflowUI
    case "prowl-coordinator": missions
    default: true
    }
  }
}

extension FeatureFlags: DependencyKey {
  nonisolated static let liveValue = FeatureFlags(
    environment: ProcessInfo.processInfo.environment, missionsEnabled: UserDefaults.standard.bool(forKey: missionsKey))
  // Workflow feature tests exercise the default UI; switch tests inject off.
  static let testValue = FeatureFlags(environment: ["PROWL_WORKFLOW_UI": "1"])
}

extension DependencyValues {
  var featureFlags: FeatureFlags {
    get { self[FeatureFlags.self] }
    set { self[FeatureFlags.self] = newValue }
  }
}
