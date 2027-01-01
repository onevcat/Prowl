import ComposableArchitecture
import ProwlCLIShared
import SwiftUI

/// A Mission of the Missions page (docs-ai 103.045). A click shows a pane, in most cases the one of its lead, and the
/// chevron opens the row.
struct MissionPageRowView: View {
  let row: MissionRow
  let place: MissionRowPlace
  let isExpanded: Bool
  let isSelected: Bool
  let isHighlighted: Bool
  let isRecovering: Bool
  let failure: String?
  /// Nil in the previews.
  let needsYou: StoreOf<NeedsYouFeature>?
  /// Changes the pause of only this Mission. Nil while the Mission starts.
  let pause: MissionPauseCommand?
  /// Nil while a question about a close is open.
  let onClose: (() -> Void)?
  let onTap: () -> Void
  let onToggle: () -> Void
  let onOpenPane: (AgentPane) -> Void
  let onRecover: (MissionRecovery) -> Void
  let onChooseParent: () -> Void
  let onPause: (MissionPauseCommand) -> Void
  let onKeepOpen: (MissionCloseNotice) -> Void
  let onWriting: (Bool) -> Void

  private static let iconLimit = 3

  /// The item of such a pause has the button, because it knows which pause it ends.
  private var isPausedByProwl: Bool {
    needsYou?.items.contains { $0.missionID == row.id && $0.kind == .paused } == true
  }

  var body: some View {
    let rank = row.rank
    MissionRowFrame(isSelected: isSelected, isHighlighted: isHighlighted) {
      MissionRowHeader(
        name: row.name, rank: rank, reason: row.pageReason, showsAllOfReason: isExpanded, time: row.lastEvent?.time,
        isOpen: isExpanded, label: String(localized: "Mission \(row.name)"),
        help: [row.closeNotice?.help, row.reason, row.question].compactMap(\.self).joined(separator: "\n"),
        onTap: onTap, onToggle: onToggle
      ) {
        EmptyView()
      } place: {
        Text(verbatim: place.text)
          .lineLimit(1)
          .truncationMode(.middle)
        Spacer(minLength: 4)
        if !isExpanded { icons }
      }
      if isExpanded {
        VStack(alignment: .leading, spacing: 0) {
          if let needsYou { MissionRowItems(row: row, store: needsYou, onWriting: onWriting) }
          MissionRowActions(
            row: row, isRecovering: isRecovering, failure: failure,
            pause: pause.flatMap { isPausedByProwl && !$0.paused ? nil : $0 }, onRecover: onRecover,
            onChooseParent: onChooseParent, onPause: onPause, onKeepOpen: onKeepOpen, onClose: onClose)
          ForEach(row.agents) { MissionAgentRowView(agent: $0, onOpenPane: onOpenPane) }
        }
        .padding(.leading, MissionRowLayout.textLeading)
        .padding(.trailing, MissionRowLayout.trailing)
        .padding(.bottom, 6)
      }
    }
    .contextMenu {
      Button("Close Mission…") { onClose?() }
        .help(Self.closeHelp)
        .disabled(onClose == nil)
    }
  }

  fileprivate static let closeHelp: LocalizedStringKey =
    "Close this Mission with its panes; the worktree itself stays"

  /// The icons say who is in the team. The open row has the agents themselves.
  private var icons: some View {
    HStack(spacing: 2) {
      ForEach(row.agents.prefix(Self.iconLimit)) { MissionAgentIcon($0) }
      if row.agents.count > Self.iconLimit {
        Text(verbatim: "+\(row.agents.count - Self.iconLimit)")
      }
    }
    .fixedSize()
  }
}

/// The root of the Missions that an agent outside of Missions started.
struct MissionCoordinatorRowView: View {
  @Shared(.userGlobalSettings) private var globalSettings
  let row: MissionCoordinator
  let missionCount: Int
  let isOpen: Bool
  let isSelected: Bool
  let isActing: Bool
  let failure: String?
  /// Nil in the previews.
  let needsYou: StoreOf<NeedsYouFeature>?
  let onTap: () -> Void
  let onToggle: () -> Void
  let onAct: (MissionCoordinatorAction) -> Void

  var body: some View {
    MissionRowFrame(isSelected: isSelected, isHighlighted: false) {
      MissionRowHeader(
        name: name, rank: row.rank, reason: row.reason, showsAllOfReason: isOpen && row.showsQuestion,
        time: row.lastEvent?.time, isOpen: isOpen, label: String(localized: "Coordinator \(name)"), help: row.reason,
        onTap: onTap, onToggle: onToggle
      ) {
        MissionAgentIcon(profileID: row.profileID, runtime: row.runtime)
      } place: {
        Text(verbatim: place)
          .lineLimit(1)
          .truncationMode(.middle)
        Spacer(minLength: 0)
      }
      if isOpen, let needsYou {
        MissionCoordinatorItems(row: row, store: needsYou)
          .padding(.leading, MissionRowLayout.textLeading)
          .padding(.trailing, MissionRowLayout.trailing)
      }
      if isOpen || failure != nil || row.rank == .problem {
        MissionCoordinatorActions(row: row, isActing: isActing, failure: failure, onAct: onAct)
          .padding(.leading, MissionRowLayout.textLeading)
          .padding(.trailing, MissionRowLayout.trailing)
      }
    }
    .contextMenu {
      ForEach(row.actions, id: \.self) { action in
        Button(action.label) { onAct(action) }
          .disabled(isActing)
      }
    }
  }

  /// Two coordinators can have the same Profile, so the request is the better name.
  private var name: String { row.title ?? agent }

  private var place: String {
    let count =
      switch missionCount {
      case 0: String?.none
      case 1: String(localized: "1 Mission")
      default: String(localized: "\(missionCount) Missions")
      }
    return [String(localized: "Coordinator"), row.title == nil ? nil : agent, count]
      .compactMap(\.self).joined(separator: " · ")
  }

  private var agent: String {
    globalSettings.agentProfiles.first { $0.id.uuidString == row.profileID }?.name
      ?? row.runtime.map { AgentProfileRuntime(rawValue: $0).map(AgentRuntimeAdapterRegistry.displayName(for:)) ?? $0 }
      ?? String(localized: "Coordinator")
  }
}

enum MissionRowLayout {
  static let chevronWidth: CGFloat = 20
  /// All lines of a row start here.
  static let textLeading: CGFloat = chevronWidth
  static let trailing: CGFloat = 8
}

private struct MissionRowFrame<Content: View>: View {
  let isSelected: Bool
  let isHighlighted: Bool
  @ViewBuilder let content: Content
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    VStack(alignment: .leading, spacing: 0) { content }
      .frame(maxWidth: .infinity, alignment: .leading)
      .background {
        RoundedRectangle(cornerRadius: 8)
          .fill(isSelected ? Color.accentColor.opacity(0.18) : .clear)
          .strokeBorder(isHighlighted ? Color.accentColor : .clear, lineWidth: 2)
      }
      .padding(.horizontal, 6)
      .animation(reduceMotion ? nil : .easeOut(duration: 0.3), value: isHighlighted)
  }
}

/// The three lines that a Mission and a coordinator have, and the chevron before them.
private struct MissionRowHeader<Icon: View, Place: View>: View {
  let name: String
  let rank: MissionRank
  let reason: String
  let showsAllOfReason: Bool
  let time: Date?
  let isOpen: Bool
  let label: String
  let help: String
  let onTap: () -> Void
  let onToggle: () -> Void
  @ViewBuilder let icon: Icon
  @ViewBuilder let place: Place

  var body: some View {
    HStack(alignment: .top, spacing: 0) {
      Button(action: onToggle) {
        Image(systemName: "chevron.right")
          .font(.caption2.weight(.semibold))
          .foregroundStyle(.secondary)
          .rotationEffect(.degrees(isOpen ? 90 : 0))
          .frame(width: MissionRowLayout.chevronWidth, height: 28)
          .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .help(isOpen ? "Collapse" : "Expand")
      // The row has this as its second action.
      .accessibilityHidden(true)
      Button(action: onTap) {
        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 5) {
            icon
            Text(verbatim: name)
              .font(.callout.weight(rank == .done ? .regular : .semibold))
              .foregroundStyle(rank == .done ? .secondary : .primary)
              .lineLimit(1)
              .truncationMode(.tail)
            Spacer(minLength: 4)
            if rank == .new {
              Circle()
                .fill(.blue)
                .frame(width: 7, height: 7)
            }
            if let time { MissionEventTime(time: time) }
          }
          HStack(alignment: .firstTextBaseline, spacing: 4) {
            Image(systemName: rank.symbol)
              .foregroundStyle(rank.style)
            reasonText
              .lineLimit(showsAllOfReason ? nil : rank.needsPerson ? 2 : 1)
              .truncationMode(.tail)
              .fixedSize(horizontal: false, vertical: true)
          }
          .font(.caption)
          .foregroundStyle(.secondary)
          HStack(spacing: 4) { place }
            .font(.caption)
            .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 6)
        .padding(.trailing, MissionRowLayout.trailing)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .help(Text(verbatim: help))
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(Text(verbatim: "\(label), \(rank.label), \(reason)"))
      .accessibilityValue(isOpen ? Text("Expanded") : Text("Collapsed"))
      .accessibilityAddTraits(.isButton)
      .accessibilityAction(.default, onTap)
      .accessibilityAction(named: isOpen ? Text("Collapse") : Text("Expand"), onToggle)
    }
  }

  /// The words are there only when the person must act. The shape of the mark says the same.
  private var reasonText: Text {
    guard rank.needsPerson || rank == .oldResult else { return Text(verbatim: reason) }
    let state = Text(verbatim: rank.label).fontWeight(.semibold).foregroundStyle(rank.style)
    return Text("\(state) · \(Text(verbatim: reason))")
  }
}

struct MissionEventTime: View {
  let time: Date

  var body: some View {
    TimelineView(.everyMinute) { context in
      Text(verbatim: Self.text(from: time, to: max(context.date, .now)))
        .font(.caption)
        .monospacedDigit()
        .foregroundStyle(.tertiary)
        .fixedSize()
        .help(Text(time, format: .dateTime))
    }
  }

  static func text(from time: Date, to now: Date) -> String {
    let seconds = now.timeIntervalSince(time)
    guard seconds >= 60 else { return String(localized: "now") }
    return Duration.seconds(seconds).formatted(
      .units(
        allowed: [.days, .hours, .minutes], width: .narrow, maximumUnitCount: 1,
        fractionalPart: .hide(rounded: .down)))
  }
}

/// What the person can do for a Mission that has no lead or no parent.
private struct MissionRowActions: View {
  let row: MissionRow
  let isRecovering: Bool
  let failure: String?
  let pause: MissionPauseCommand?
  let onRecover: (MissionRecovery) -> Void
  let onChooseParent: () -> Void
  let onPause: (MissionPauseCommand) -> Void
  let onKeepOpen: (MissionCloseNotice) -> Void
  let onClose: (() -> Void)?

  private var isCompleted: Bool { row.summary.state == .completed }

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
        MissionRowButtons { recoveries }
          .disabled(isRecovering)
      }
      if row.isParentGone {
        Button("Choose a New Parent…", action: onChooseParent)
          .help("Give this Mission to a different agent, because its parent is gone")
          .accessibilityIdentifier("mission-new-parent")
      }
      MissionRowButtons {
        // Nothing of a completed Mission runs, but a pause that it has still holds its next task.
        if let pause, !pause.paused || !isCompleted {
          Button(pause.paused ? "Pause" : "End Pause") { onPause(pause) }
            .help(
              pause.paused
                ? "Stop new starts and automatic delivery. Current turns can finish." : "End the pause of this Mission"
            )
            .accessibilityIdentifier(pause.paused ? "mission-pause" : "mission-end-pause")
        }
        if isCompleted {
          Button("Close Mission…") { onClose?() }
            .help(MissionPageRowView.closeHelp)
            .disabled(onClose == nil)
            .accessibilityIdentifier("mission-close")
          if let notice = row.closeNotice {
            Button("Keep Open 3 Days") { onKeepOpen(notice) }
              .help("Prowl closes a completed Mission after three days without work. Start the three days again.")
              .accessibilityIdentifier("mission-keep-open")
          }
        }
      }
    }
    .controlSize(.small)
    .padding(.bottom, 3)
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

/// A member or a workflow role in the open row.
private struct MissionAgentRowView: View {
  let agent: MissionRowAgent
  let onOpenPane: (AgentPane) -> Void

  var body: some View {
    Button {
      if let pane = agent.pane { onOpenPane(pane) }
    } label: {
      HStack(spacing: 6) {
        MissionAgentIcon(agent)
        Text(verbatim: agent.name)
          .font(.callout)
          .foregroundStyle(agent.state == .gone ? .secondary : .primary)
          .lineLimit(1)
          .truncationMode(.tail)
        Spacer(minLength: 4)
        Text(verbatim: agent.state.label)
          .font(.caption)
          .foregroundStyle(agent.state == .blocked ? .red : .secondary)
          .lineLimit(1)
      }
      .padding(.vertical, 3)
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .disabled(agent.pane == nil)
    .help(Text(verbatim: help))
  }

  private var help: String {
    agent.wait ?? (agent.pane == nil ? String(localized: "The pane is closed") : String(localized: "Show the pane"))
  }
}

private struct MissionAgentIcon: View {
  @Shared(.userGlobalSettings) private var globalSettings
  let profileID: String?
  let runtime: String?
  var isGone = false

  init(profileID: String?, runtime: String?) { (self.profileID, self.runtime) = (profileID, runtime) }

  init(_ agent: MissionRowAgent) {
    self.init(profileID: agent.profileID, runtime: agent.runtime)
    isGone = agent.state == .gone
  }

  var body: some View {
    Group {
      if let profile = globalSettings.agentProfiles.first(where: { $0.id.uuidString == profileID }) {
        AgentProfileIconImage(source: profile.iconSource, pointSize: 13)
      } else if let icon = runtime.flatMap(CommandIconMap.iconForFirstToken)?.storageString {
        TabIconImage(rawName: icon, pointSize: 13)
      } else {
        Image(systemName: "sparkle")
          .font(.caption)
      }
    }
    .frame(width: 16, height: 16)
    .opacity(isGone ? 0.35 : 1)
    .accessibilityHidden(true)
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
