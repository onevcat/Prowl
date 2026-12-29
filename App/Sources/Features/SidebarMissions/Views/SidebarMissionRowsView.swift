import ComposableArchitecture
import ProwlCLIShared
import SwiftUI

/// The Missions of a worktree and its agents outside of Missions, below the row of the worktree (docs-ai 103.036).
/// It reads the agents itself, so their changes do not draw the row of the worktree again.
struct SidebarMissionRowsView: View {
  let worktreeID: Worktree.ID
  let store: StoreOf<RepositoriesFeature>

  var body: some View {
    if store.missions.isVisible {
      let agents = SidebarAgentRow.rows(
        in: worktreeID, entries: store.activeAgents.entries.elements, missionPanes: store.missions.missionPanes,
        waits: store.activeAgents.waits)
      ForEach(store.missions.rows(in: worktreeID)) { row in
        SidebarMissionRowView(
          row: row,
          isExpanded: store.missions.expandedIDs.contains(row.id),
          isRecovering: store.missions.recovering.contains(row.id),
          failure: store.missions.failures[row.id],
          onToggle: { store.send(.missions(.rowTapped(row.id)), animation: .easeOut(duration: 0.2)) },
          onOpenPane: { store.send(.missions(.agentTapped($0))) },
          onRecover: { store.send(.missions(.recoveryTapped(row.id, $0))) },
          onChooseParent: { store.send(.missions(.newParentTapped(row.id))) }
        )
      }
      ForEach(agents) { agent in
        SidebarAgentRowView(name: agent.name, state: agent.state, help: agent.help) {
          store.send(.activeAgents(.entryTapped(agent.id)))
        } icon: {
          SidebarAgentIcon(profile: nil, storageString: agent.icon)
        }
        .padding(.leading, SidebarMissionLayout.leading)
        .padding(.trailing, SidebarMissionLayout.trailing)
      }
    }
  }
}

/// An agent that is in no Mission.
struct SidebarAgentRow: Equatable, Identifiable {
  let id: ActiveAgentEntry.ID
  let name: String
  let icon: String?
  let state: MissionRowAgent.State
  let help: String

  static func rows(
    in worktreeID: Worktree.ID, entries: [ActiveAgentEntry], missionPanes: Set<UUID>, waits: [UUID: String] = [:]
  ) -> [SidebarAgentRow] {
    entries.filter { $0.worktreeID == worktreeID && !missionPanes.contains($0.surfaceID) }.map { entry in
      let wait = AgentWaitStatus(entry.displayState, wait: waits[entry.surfaceID])
      return .init(
        id: entry.id, name: entry.displayName, icon: entry.iconSource?.storageString,
        state: wait == nil ? entry.displayState.missionState : .waiting,
        help: wait?.reason ?? ActiveAgentRowPresentation.paneTitle(for: entry))
    }
  }
}

extension AgentDisplayState {
  fileprivate var missionState: MissionRowAgent.State {
    switch self {
    case .working: .working
    case .blocked: .blocked
    case .idle, .done: .idle
    }
  }
}

private enum SidebarMissionLayout {
  /// The names of the worktrees start here.
  static let leading: CGFloat = 36
  /// An agent outside of the Mission can be the next row, so a member starts further in.
  static let memberLeading: CGFloat = 52
  static let trailing: CGFloat = 14
  static let iconLimit = 3
}

private struct SidebarMissionRowView: View {
  let row: MissionRow
  let isExpanded: Bool
  let isRecovering: Bool
  let failure: String?
  let onToggle: () -> Void
  let onOpenPane: (AgentPane) -> Void
  let onRecover: (MissionRecovery) -> Void
  let onChooseParent: () -> Void

  var body: some View {
    let attention = row.summary.attention
    VStack(alignment: .leading, spacing: 0) {
      Button(action: onToggle) {
        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 6) {
            Image(systemName: "chevron.right")
              .font(.caption2.weight(.semibold))
              .foregroundStyle(.secondary)
              .rotationEffect(.degrees(isExpanded ? 90 : 0))
              .frame(width: 10)
              .accessibilityHidden(true)
            Text(verbatim: row.name)
              .font(.callout)
              .foregroundStyle(isDone ? .secondary : .primary)
              .lineLimit(1)
              .truncationMode(.tail)
            Spacer(minLength: 4)
            if let attention {
              MissionAttentionMark(attention: attention)
                .font(.caption)
              Text(verbatim: attention.label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
            }
            icons
          }
          if attention != nil || isExpanded {
            Text(verbatim: row.summary.text)
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(isExpanded ? nil : 1)
              .truncationMode(.tail)
              .fixedSize(horizontal: false, vertical: true)
              .padding(.leading, 16)
          }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(Text(verbatim: accessibilityLabel))
      .accessibilityValue(isExpanded ? Text("Expanded") : Text("Collapsed"))
      .accessibilityAddTraits(.isButton)
      .accessibilityAction(.default, onToggle)
      .help(Text(verbatim: row.help))
      .padding(.leading, SidebarMissionLayout.leading - 16)
      if isExpanded {
        SidebarMissionActions(
          row: row, isRecovering: isRecovering, failure: failure, onRecover: onRecover, onChooseParent: onChooseParent
        )
        .padding(.leading, SidebarMissionLayout.leading)
        ForEach(row.agents) { agent in
          SidebarAgentRowView(
            name: agent.name, state: agent.state,
            help: agent.wait
              ?? (agent.pane == nil ? String(localized: "The pane is closed") : String(localized: "Show the pane")),
            action: agent.pane.map { pane in { onOpenPane(pane) } }
          ) {
            SidebarMemberIcon(agent: agent)
          }
          .padding(.leading, SidebarMissionLayout.memberLeading)
        }
      }
    }
    .padding(.trailing, SidebarMissionLayout.trailing)
  }

  private var isDone: Bool { row.summary.state == .completed && row.summary.isSeen == true }

  /// The icons say who is in the team. The open row has the agents themselves.
  @ViewBuilder
  private var icons: some View {
    if !isExpanded {
      HStack(spacing: 2) {
        ForEach(row.agents.prefix(SidebarMissionLayout.iconLimit)) { SidebarMemberIcon(agent: $0) }
      }
      if row.agents.count > SidebarMissionLayout.iconLimit {
        Text(verbatim: "+\(row.agents.count - SidebarMissionLayout.iconLimit)")
          .font(.caption2)
          .foregroundStyle(.secondary)
      }
    }
  }

  private var accessibilityLabel: String {
    [String(localized: "Mission \(row.name)"), row.summary.attention?.label, row.summary.text]
      .compactMap(\.self).joined(separator: ", ")
  }
}

/// What the person can do for a Mission that has no lead or no parent.
private struct SidebarMissionActions: View {
  let row: MissionRow
  let isRecovering: Bool
  let failure: String?
  let onRecover: (MissionRecovery) -> Void
  let onChooseParent: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      if let failure {
        Text(verbatim: failure)
          .font(.caption)
          .foregroundStyle(.red)
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("mission-recovery-failure")
      }
      if !row.recoveries.isEmpty {
        // The sidebar can be narrow, and a label must not be cut.
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 6) { recoveries }
          VStack(alignment: .leading, spacing: 4) { recoveries }
        }
        .disabled(isRecovering)
      }
      if row.isParentGone {
        Button("Choose a New Parent…", action: onChooseParent)
          .help("Give this Mission to a different agent, because the agent that started it is gone")
          .accessibilityIdentifier("mission-new-parent")
      }
    }
    .controlSize(.small)
    .padding(.vertical, row.recoveries.isEmpty && !row.isParentGone && failure == nil ? 0 : 3)
  }

  private var recoveries: some View {
    ForEach(row.recoveries.reversed(), id: \.self) { recovery in
      Button(recovery.label) { onRecover(recovery) }
        .fixedSize()
        .help(Text(verbatim: recovery.help))
        .accessibilityIdentifier("mission-\(recovery)")
    }
  }
}

/// An agent of an open Mission, or one that is in no Mission.
private struct SidebarAgentRowView<Icon: View>: View {
  let name: String
  let state: MissionRowAgent.State
  let help: String
  /// Nil when there is no pane to show.
  let action: (() -> Void)?
  @ViewBuilder let icon: Icon

  var body: some View {
    Button {
      action?()
    } label: {
      HStack(spacing: 6) {
        icon
        Text(verbatim: name)
          .font(.callout)
          .foregroundStyle(state == .gone ? .secondary : .primary)
          .lineLimit(1)
          .truncationMode(.tail)
        Spacer(minLength: 4)
        Text(verbatim: state.label)
          .font(.caption)
          .foregroundStyle(state == .blocked ? .red : .secondary)
          .lineLimit(1)
      }
      .padding(.vertical, 3)
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .disabled(action == nil)
    .help(Text(verbatim: help))
  }
}

private struct SidebarMemberIcon: View {
  @Shared(.userGlobalSettings) private var globalSettings
  let agent: MissionRowAgent

  var body: some View {
    SidebarAgentIcon(
      profile: globalSettings.agentProfiles.first { $0.id.uuidString == agent.profileID },
      storageString: agent.runtime.flatMap(CommandIconMap.iconForFirstToken)?.storageString)
  }
}

private struct SidebarAgentIcon: View {
  let profile: AgentProfile?
  let storageString: String?

  var body: some View {
    Group {
      if let profile {
        AgentProfileIconImage(source: profile.iconSource, pointSize: 13)
      } else if let storageString {
        TabIconImage(rawName: storageString, pointSize: 13)
      } else {
        Image(systemName: "sparkle")
          .font(.caption)
      }
    }
    .frame(width: 16, height: 16)
    .accessibilityHidden(true)
  }
}

/// The shape of what a Mission needs, so its color is not the only sign.
struct MissionAttentionMark: View {
  let attention: MissionSummary.Attention

  var body: some View {
    Image(systemName: symbol)
      .foregroundStyle(style)
      .accessibilityLabel(Text(verbatim: attention.label))
  }

  private var symbol: String {
    switch attention {
    case .needsYou: "exclamationmark.bubble.fill"
    case .problem: "exclamationmark.triangle.fill"
    case .completed: "checkmark.circle.fill"
    }
  }

  private var style: Color {
    switch attention {
    case .needsYou: .red
    case .problem: .orange
    case .completed: .blue
    }
  }
}

extension MissionRowAgent.State {
  var label: String {
    switch self {
    case .starting: String(localized: "Starting")
    case .working: AgentDisplayState.working.label
    case .blocked: AgentDisplayState.blocked.label
    case .waiting: String(localized: "agentState.waiting", defaultValue: "Waiting")
    case .idle: AgentDisplayState.idle.label
    case .gone: String(localized: "Gone")
    }
  }
}
