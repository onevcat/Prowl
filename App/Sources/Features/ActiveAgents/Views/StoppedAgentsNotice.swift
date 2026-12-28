import Sharing
import SwiftUI

/// Tells that agents stopped when Prowl last quit, and resumes the ones that the person picks (docs-ai 103.028).
/// Prowl does not resume an agent by itself.
struct StoppedAgentsNotice: View {
  let agents: [StoppedAgent]
  let resumes: [StoppedAgent.ID: ActiveAgentsFeature.AgentResumeStatus]
  let onResume: ([StoppedAgent.ID]) -> Void
  let onDismiss: () -> Void
  @State private var isListPresented = false

  var body: some View {
    HStack(spacing: 0) {
      Button {
        isListPresented.toggle()
      } label: {
        HStack(spacing: 7) {
          Image(systemName: "clock.arrow.circlepath")
            .foregroundStyle(.orange)
            .accessibilityHidden(true)
          VStack(alignment: .leading, spacing: 1) {
            Text("^[\(agents.count) agent](inflect: true) stopped at quit")
              .font(.callout)
            Text("Resume…")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          .lineLimit(1)
          Spacer(minLength: 0)
        }
        .contentShape(.rect)
      }
      .help("Show these agents and resume them")
      .accessibilityIdentifier("active-agents-stopped-notice")
      .popover(isPresented: $isListPresented, arrowEdge: .trailing) {
        StoppedAgentsList(agents: agents, resumes: resumes, onResume: onResume)
      }

      Button(action: onDismiss) {
        Image(systemName: "xmark")
          .font(.caption2)
          .foregroundStyle(.secondary)
          .frame(width: 20, height: 20)
          .contentShape(.rect)
      }
      .help("Hide until the next launch")
      .accessibilityLabel("Dismiss")
      .accessibilityIdentifier("active-agents-stopped-notice-dismiss")
    }
    .buttonStyle(.plain)
    .padding(.leading, 8)
    .padding(.trailing, 4)
    .padding(.vertical, 6)
    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
  }
}

private struct StoppedAgentsList: View {
  let agents: [StoppedAgent]
  let resumes: [StoppedAgent.ID: ActiveAgentsFeature.AgentResumeStatus]
  let onResume: ([StoppedAgent.ID]) -> Void
  @Shared(.userGlobalSettings) private var globalSettings
  @State private var showsAll = false

  private static let shortCount = 3
  private static let unscrolledCount = 6

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("^[\(agents.count) agent](inflect: true) stopped when Prowl quit")
        .font(.headline)
      Text("Resume an agent to continue its conversation in a new tab.")
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)

      if showsAll, agents.count > Self.unscrolledCount {
        ScrollView {
          rows(agents)
        }
        .frame(height: 280)
      } else {
        rows(showsAll ? agents : Array(agents.prefix(Self.shortCount)))
      }

      if agents.count > 1 {
        HStack {
          if agents.count > Self.shortCount {
            Button(showsAll ? "Show Fewer" : "Show All") {
              showsAll.toggle()
            }
            .buttonStyle(.link)
            .help(showsAll ? "Show only the last started agents" : "Show each agent that stopped when Prowl quit")
            .accessibilityIdentifier("stopped-agents-show-all")
          }
          Spacer(minLength: 0)
          Button("Resume All") {
            onResume(agents.map(\.id))
          }
          .buttonStyle(.borderedProminent)
          .disabled(agents.allSatisfy { resumes[$0.id] == .running })
          .help("Resume each of these agents in a new background tab")
          .accessibilityIdentifier("stopped-agents-resume-all")
        }
      }
    }
    .padding(16)
    .frame(width: 360)
  }

  private func rows(_ agents: [StoppedAgent]) -> some View {
    VStack(spacing: 8) {
      ForEach(agents) { agent in
        StoppedAgentRow(
          agent: agent,
          profile: globalSettings.agentProfiles.first { $0.id.uuidString == agent.profileID },
          status: resumes[agent.id],
          onResume: { onResume([agent.id]) }
        )
      }
    }
  }
}

private struct StoppedAgentRow: View {
  let agent: StoppedAgent
  /// Nil when the person deleted it.
  let profile: AgentProfile?
  let status: ActiveAgentsFeature.AgentResumeStatus?
  let onResume: () -> Void

  var body: some View {
    HStack(spacing: 8) {
      icon
        .frame(width: 20, height: 20)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 1) {
        Text(verbatim: name)
          .font(.callout.weight(.medium))
          .lineLimit(1)
        Text(verbatim: "\(folder) · \(agent.branch) · \(startTime)")
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.middle)
          .help("Started \(startTime) in \(agent.worktreePath)")
        if case .failed(let failure) = status {
          Text(verbatim: failure.message)
            .font(.caption)
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
        }
      }
      Spacer(minLength: 8)
      if status == .running {
        ProgressView()
          .controlSize(.small)
          .accessibilityLabel("Resuming \(name)")
      } else {
        Button("Resume", action: onResume)
          .help("Continue this conversation in a new background tab")
          .accessibilityLabel("Resume \(name)")
      }
    }
  }

  @ViewBuilder
  private var icon: some View {
    if let profile {
      AgentProfileIconImage(source: profile.iconSource, pointSize: 16)
    } else if let source = CommandIconMap.iconForFirstToken(agent.runtime) {
      TabIconImage(rawName: source.storageString, pointSize: 16)
    } else {
      Image(systemName: "sparkle")
        .accessibilityHidden(true)
    }
  }

  private var name: String { profile?.name ?? agent.runtime }

  private var folder: String {
    URL(filePath: agent.worktreePath).lastPathComponent
  }

  private var startTime: String {
    Calendar.current.isDateInToday(agent.started)
      ? agent.started.formatted(date: .omitted, time: .shortened)
      : agent.started.formatted(.dateTime.month().day().hour().minute())
  }
}
