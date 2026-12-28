import ComposableArchitecture
import Foundation
import ProwlCLIShared

/// Process-scoped switches.
nonisolated struct FeatureFlags: Equatable, Sendable {
  let workflowUI: Bool
  /// A process keeps its choice until the next launch, like the workflow switch.
  static let missionsKey = "missionsEnabled"
  let missions: Bool

  init(environment: [String: String], missionsEnabled: Bool = false) {
    workflowUI = environment["PROWL_WORKFLOW_UI"].map { $0 == "1" } ?? true
    #if DEBUG
      missions = environment[MissionSwitch.name].map { $0 == "1" } ?? missionsEnabled
    #else
      missions = missionsEnabled
    #endif
  }

  func showsSkill(_ id: String) -> Bool {
    workflowUI || id != "prowl-workflow"
  }
}

extension FeatureFlags: DependencyKey {
  static let liveValue = FeatureFlags(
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
