import ComposableArchitecture
import Foundation
import ProwlCLIShared

/// Process-scoped switches.
nonisolated struct FeatureFlags: Equatable, Sendable {
  let workflowUI: Bool
  /// Off by default. A Release build ignores the variable until Missions protect their worktrees (docs-ai 103 B13a).
  let missions: Bool

  init(environment: [String: String]) {
    workflowUI = environment["PROWL_WORKFLOW_UI"].map { $0 == "1" } ?? true
    #if DEBUG
      missions = environment[MissionSwitch.name] == "1"
    #else
      missions = false
    #endif
  }

  func showsSkill(_ id: String) -> Bool {
    workflowUI || id != "prowl-workflow"
  }
}

extension FeatureFlags: DependencyKey {
  nonisolated static let liveValue = FeatureFlags(environment: ProcessInfo.processInfo.environment)
  // Workflow feature tests exercise the default UI; switch tests inject off.
  static let testValue = FeatureFlags(environment: ["PROWL_WORKFLOW_UI": "1"])
}

extension DependencyValues {
  var featureFlags: FeatureFlags {
    get { self[FeatureFlags.self] }
    set { self[FeatureFlags.self] = newValue }
  }
}
