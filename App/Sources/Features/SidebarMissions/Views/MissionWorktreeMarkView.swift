import ComposableArchitecture
import SwiftUI

/// The mark of the most urgent Mission in the row of a worktree, a folder or a workspace (docs-ai 103.045). A click
/// goes to the row of this Mission. It reads the store itself, so a change does not draw the row again.
struct MissionWorktreeMarkView: View {
  let worktreeID: Worktree.ID
  let store: StoreOf<RepositoriesFeature>
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    if let mark = store.missions.mark(in: worktreeID) {
      Button {
        store.send(.missions(.markTapped(worktreeID)), animation: reduceMotion ? nil : .easeOut(duration: 0.25))
      } label: {
        Image(systemName: mark.rank == .inProgress || mark.rank == .newStart ? "person.2.fill" : mark.rank.symbol)
          .font(.caption)
          .foregroundStyle(mark.rank.style)
          .frame(width: 20, height: 20)
          .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .help(Text(verbatim: "\(mark.missionName): \(mark.reason)"))
      .accessibilityLabel("Mission \(mark.missionName), \(mark.rank.label)")
      .accessibilityHint("Shows it on the Missions page")
      .accessibilityIdentifier("worktree-mission-mark")
    }
  }
}

/// Each state has its own shape, so its color is not the only sign.
extension MissionRank {
  var symbol: String {
    switch self {
    case .needsYou: "exclamationmark.bubble.fill"
    case .problem: "exclamationmark.triangle.fill"
    case .new: "checkmark.circle.fill"
    case .newStart, .inProgress: "play.circle"
    case .paused: "pause.circle.fill"
    case .oldResult: "ellipsis.bubble"
    case .done: "checkmark"
    }
  }

  var style: Color {
    switch self {
    case .needsYou: .red
    case .problem: .orange
    case .new: .blue
    case .newStart, .inProgress, .paused, .oldResult, .done: .secondary
    }
  }

  var label: String {
    switch self {
    case .needsYou, .oldResult: String(localized: "Needs you")
    case .problem: String(localized: "Problem")
    case .new, .done: String(localized: "Completed")
    case .newStart: String(localized: "Starting")
    case .inProgress: String(localized: "In progress")
    case .paused: String(localized: "Paused")
    }
  }
}
