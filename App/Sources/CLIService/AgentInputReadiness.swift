import Foundation
import ProwlCLIShared

/// Whether text from someone other than the agent may go into its pane now. `agents.input` and
/// `prowl message` (docs-ai 089 S6, 103 A2) share this rule: an idle or working agent takes the
/// text, by its own rules for a running turn. A question or a permission on screen would take
/// it as the answer, and a draft, an input method, a recent local edit or an unreadable box
/// means someone is typing there.
enum AgentInputReadiness: Equatable {
  case ready
  case gone
  case noAgent
  /// The detector reports a question or a permission on screen; `state` is its normalized state.
  case blocked(state: String)
  case inputRefused(AgentInputRefusal)

  /// A `needs-input` level alone does not block: it stays until the turn ends, also after the
  /// question was answered, and like any level that predates the call it counts only where the
  /// detector agrees. The input protection still requires an empty composer, which a question
  /// or a permission on screen does not leave.
  @MainActor
  static func evaluate(_ snapshot: AgentConditionSnapshot, protection: () -> AgentInputRefusal?) -> Self {
    guard snapshot.isLive else { return .gone }
    guard snapshot.agent != nil else { return .noAgent }
    let state = AgentConditionEvidence.normalizedState(snapshot)
    if AgentConditionEvidence.detectorReports(.blocked, normalizedState: state) { return .blocked(state: state) }
    return protection().map { .inputRefused($0) } ?? .ready
  }
}
