import ProwlCLIShared
import SwiftUI

/// What the person can do in the row of a coordinator (docs-ai 103.045).
struct MissionCoordinatorActions: View {
  let row: MissionCoordinator
  let isActing: Bool
  let failure: String?
  let onAct: (MissionCoordinatorAction) -> Void

  /// A coordinator that works or waits needs nothing. Its context menu has the rest.
  private var actions: [MissionCoordinatorAction] {
    switch row.state {
    case .problem, .completed: row.actions
    // An agent that ended with an open question must come back to get the answer.
    case .needsYou: row.actions.filter { if case .resume = $0 { true } else { false } }
    case .running, .waiting: []
    }
  }

  var body: some View {
    if !actions.isEmpty || failure != nil {
      VStack(alignment: .leading, spacing: 4) {
        if let failure {
          Text(verbatim: failure)
            .font(.caption)
            .foregroundStyle(.red)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("coordinator-failure")
        }
        // The sidebar can be narrow, and a label must not be cut.
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 6) { buttons }
          VStack(alignment: .leading, spacing: 4) { buttons }
        }
        .disabled(isActing)
      }
      .controlSize(.small)
      .padding(.top, 1)
      .padding(.bottom, 8)
    }
  }

  private var buttons: some View {
    ForEach(actions, id: \.self) { action in
      Button(action.label) { onAct(action) }
        .fixedSize()
        .help(Text(verbatim: action.help))
        .accessibilityIdentifier("coordinator-\(action.name)")
    }
  }
}

extension MissionCoordinatorAction {
  fileprivate var name: String {
    switch self {
    case .retry: "retry"
    case .resume: "resume"
    case .remove: "remove"
    }
  }

  var label: String {
    switch self {
    case .retry: String(localized: "Edit and Retry…")
    case .resume: String(localized: "Resume")
    case .remove: String(localized: "Remove…")
    }
  }

  var help: String {
    switch self {
    case .retry: String(localized: "Open the form with the same text and start a new agent")
    case .resume: String(localized: "Continue the last session of this coordinator")
    case .remove: String(localized: "Close its pane and remove this row")
    }
  }
}
