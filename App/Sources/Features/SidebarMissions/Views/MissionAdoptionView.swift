import ComposableArchitecture
import SwiftUI

/// The sheet that says what moves to a new parent, before it moves (docs-ai 103.037).
struct MissionAdoptionView: View {
  @Bindable var store: StoreOf<MissionAdoptionFeature>
  /// They have the names that the person knows from the sidebar.
  let entries: [ActiveAgentEntry]

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      VStack(alignment: .leading, spacing: 4) {
        Text("Choose a New Parent")
          .font(.title3)
        if store.offer.isParentGone {
          Text("The parent of “\(store.offer.missionName)” is gone. The agent that you choose gets its place.")
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      if store.offer.isParentGone {
        moves
        candidates
      }
      if let failure = store.failure {
        Text(verbatim: failure)
          .font(.footnote)
          .foregroundStyle(.red)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("mission-adoption-failure")
      }
      HStack {
        Spacer()
        Button("Cancel") { store.send(.cancelTapped) }
          .keyboardShortcut(.cancelAction)
          .help("Close and move nothing (Esc)")
        Button("Make Parent") { store.send(.confirmTapped) }
          .keyboardShortcut(.defaultAction)
          .disabled(!store.canConfirm)
          .help("Move the Mission to the selected agent (Return)")
          .accessibilityIdentifier("mission-adoption-confirm")
      }
    }
    .padding(20)
    .frame(width: 460)
  }

  private var moves: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text("What moves")
        .foregroundStyle(.secondary)
      ForEach(store.offer.moves, id: \.self) { line in
        Label {
          Text(verbatim: line)
            .fixedSize(horizontal: false, vertical: true)
        } icon: {
          Image(systemName: "arrow.right")
            .accessibilityHidden(true)
        }
      }
    }
    .accessibilityElement(children: .combine)
  }

  @ViewBuilder
  private var candidates: some View {
    if store.offer.candidates.isEmpty {
      Text("No open agent can be the parent now. Start an agent in Prowl, then try again.")
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    } else {
      List(store.offer.candidates, selection: $store.selection) { candidate in
        let entry = entries.first { $0.surfaceID == candidate.surfaceID }
        VStack(alignment: .leading, spacing: 1) {
          Text(verbatim: entry?.displayName ?? candidate.runtime)
            .lineLimit(1)
          Text(verbatim: candidate.detail(paneTitle: entry.map(ActiveAgentRowPresentation.paneTitle)))
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        }
      }
      .frame(height: 180)
      .accessibilityLabel("Agents")
      .accessibilityIdentifier("mission-adoption-agents")
    }
  }
}

extension MissionAdoptionOffer {
  /// One line for each thing that moves.
  var moves: [String] {
    var lines = [String(localized: "The Mission “\(missionName)”, with its team and its worktree")]
    if !handover.childMissions.isEmpty {
      let names = handover.childMissions.map { "“\($0.name)”" }.formatted(.list(type: .and))
      lines.append(
        handover.childMissions.count == 1
          ? String(localized: "Its child Mission \(names)")
          : String(localized: "\(handover.childMissions.count) child Missions: \(names)"))
    }
    if handover.brief == nil {
      lines.append(String(localized: "No brief: it has no open work"))
    } else if let brief {
      lines.append(String(localized: "Its brief: \(brief)"))
    } else {
      lines.append(String(localized: "Its brief"))
    }
    lines.append(
      handover.result == nil
        ? String(localized: "No result waits for a decision") : String(localized: "1 result that waits for a decision"))
    let questions =
      switch handover.questions.count {
      case 0: String(localized: "No question waits for an answer")
      case 1: String(localized: "1 question that waits for an answer")
      default: String(localized: "\(handover.questions.count) questions that wait for an answer")
      }
    lines.append(questions)
    return lines
  }
}

extension MissionAdoptionOffer.Candidate {
  func detail(paneTitle: String?) -> String {
    [seat, paneTitle, branch.isEmpty ? nil : branch].compactMap(\.self).joined(separator: " · ")
  }
}
