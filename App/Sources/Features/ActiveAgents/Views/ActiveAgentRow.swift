import ComposableArchitecture
import SwiftUI

struct ActiveAgentRow: View {
  let entry: ActiveAgentEntry
  let repositoryName: String
  let subtitle: String
  let repositoryColor: RepositoryColorChoice?
  let isDimmed: Bool
  /// What the agent waits for, when its turn ended and its Mission goes on.
  var wait: String?
  /// The Island roster also fills the selected row, so its dim can stay light. The sidebar
  /// panel has only the dim to mark the selection, so it passes a stronger value.
  var dimmedOpacity = 0.7
  /// The Island roster has room for the name, so only the sidebar panel passes the setting.
  var showsAgentName = true
  /// A project section of the panel names the project once, so its rows leave it out.
  var showsRepositoryName = true
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    HStack(spacing: 8) {
      agentIcon
      VStack(alignment: .leading, spacing: 2) {
        title
        if !showsSubtitleAsTitle {
          subtitleLine
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
        }
      }
      Spacer(minLength: 8)
      statusPill
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 7)
    .contentShape(.rect)
    .opacity(isDimmed ? dimmedOpacity : 1)
  }

  /// With neither the agent name nor the project name, the subtitle moves up so that the
  /// title line is never empty.
  private var showsSubtitleAsTitle: Bool {
    !showsAgentName && !showsRepositoryName
  }

  @ViewBuilder
  private var title: some View {
    if showsSubtitleAsTitle {
      subtitleLine
        .font(.callout.weight(.medium))
        .foregroundStyle(.primary)
        .lineLimit(1)
        .truncationMode(.tail)
        // The agent name is hidden on screen; VoiceOver still names the agent.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
          Text(verbatim: ActiveAgentRowPresentation.promotedTitleAccessibilityLabel(for: entry, subtitle: subtitle))
        )
    } else {
      HStack(alignment: .firstTextBaseline, spacing: 3) {
        if showsAgentName {
          Text(entry.displayName)
            .font(.body.weight(.medium))
            .foregroundStyle(.primary)
        }
        if showsRepositoryName {
          if showsAgentName {
            Text("·")
              .font(.caption.weight(.semibold))
              .foregroundStyle(.tertiary)
          }
          Text(repositoryName)
            .font(.callout.weight(.medium))
            .foregroundStyle(repositoryColor?.color ?? .secondary)
            .accessibilityLabel(
              Text(
                verbatim: ActiveAgentRowPresentation.repositoryAccessibilityLabel(
                  for: entry,
                  repositoryName: repositoryName,
                  showAgentName: showsAgentName
                )
              )
            )
        }
      }
      .lineLimit(1)
    }
  }

  /// A remote agent shows its host before the usual subtitle (docs-ai 082, L0 item 10). One
  /// text truncates as a unit, so the subtitle goes first.
  @ViewBuilder
  private var subtitleLine: some View {
    if let remote = entry.remote {
      HStack(spacing: 3) {
        Image(systemName: "network")
          .imageScale(.small)
          .accessibilityHidden(true)
        Text(verbatim: "\(RemoteAgentPresentation.hostLabel(for: remote)) \u{00B7} \(subtitle)")
      }
    } else {
      Text(subtitle)
    }
  }

  /// The connection health of a remote agent the host does not confirm, under its state.
  @ViewBuilder
  private var healthText: some View {
    if let remote = entry.remote {
      switch RemoteAgentHealth(remote) {
      case .live, .unknownState:
        // An unknown state is the pill's "Unknown": the connection itself is healthy.
        EmptyView()
      case .lastSeen(let date):
        Text("Last seen \(date, style: .relative) ago")
      case .unavailable:
        Text("Status unavailable")
      }
    }
  }

  private var status: AgentWaitStatus? { .init(entry.displayState, wait: wait) }

  private var isStateEmphasized: Bool {
    guard let remote = entry.remote else { return true }
    return RemoteAgentPresentation.emphasizesState(entry.displayState, remote: remote)
  }

  private var agentIcon: some View {
    Group {
      if let icon = entry.iconSource {
        TabIconImage(rawName: icon.storageString, pointSize: 16)
      } else {
        Image(systemName: "sparkle")
      }
    }
    .frame(width: 20, height: 20)
    .accessibilityHidden(true)
  }

  private var statusPill: some View {
    VStack(alignment: .trailing, spacing: 1) {
      HStack(spacing: 4) {
        if entry.displayState == .working, !reduceMotion, isStateEmphasized {
          BaguaWorkingIndicator()
        } else {
          if let status, status.isUnread {
            Image(systemName: "circle.fill")
              .font(.system(size: 6))
              .accessibilityLabel(Text("Unread"))
          }
          statusText
        }
      }
      .foregroundStyle(isStateEmphasized ? entry.displayState.foregroundStyle : Color.secondary)
      healthText
        .font(.caption2)
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
    .fixedSize()
  }

  private var statusText: some View {
    Text(
      entry.remote?.isStateKnown == false
        ? String(localized: "Unknown") : status?.label ?? entry.displayState.label
    )
    .font(.caption2.weight(.semibold))
    .lineLimit(1)
  }
}

/// Bagua trigram spinner: ping-pongs through the eight trigram glyphs as a
/// single `Text`. Deliberately driven by a coarse `.periodic` timeline
/// (~8 fps) that swaps one glyph per tick — far cheaper than redrawing a
/// per-dot grid on the display-linked `.animation` schedule, which rebuilt
/// nine shapes every refresh (60/120 fps) and ran continuously per working
/// agent. With several agents working at once the periodic glyph swap keeps
/// the panel idle between ticks.
struct BaguaWorkingIndicator: View {
  static let frames = ["☰", "☱", "☲", "☳", "☴", "☵", "☶", "☷"]
  static let frameDuration = 0.12

  var font: Font = .system(size: 17, weight: .bold, design: .monospaced)
  var frameSize = CGSize(width: 20, height: 18)

  var body: some View {
    TimelineView(.periodic(from: .now, by: Self.frameDuration)) { context in
      frameText(Self.frame(at: context.date))
    }
  }

  static func frame(at date: Date) -> String {
    frames[frameIndex(at: date)]
  }

  static func frameIndex(at date: Date) -> Int {
    let tick = Int(date.timeIntervalSinceReferenceDate / frameDuration)
    let cycleLength = (frames.count * 2) - 2
    let cycleIndex = ((tick % cycleLength) + cycleLength) % cycleLength
    return cycleIndex < frames.count ? cycleIndex : cycleLength - cycleIndex
  }

  private func frameText(_ frame: String) -> some View {
    Text(frame)
      .font(font)
      .lineLimit(1)
      .frame(width: frameSize.width, height: frameSize.height)
      .accessibilityHidden(true)
  }
}

/// The state of an agent that ended its turn and waits for a Mission. "Done" is not true for it, but when the turn was
/// the one of the person, its end stays unread.
struct AgentWaitStatus: Equatable {
  let isUnread: Bool
  let reason: String

  init?(_ state: AgentDisplayState, wait: String?) {
    guard let wait, state == .idle || state == .done else { return nil }
    isUnread = state == .done
    reason = wait
  }

  var label: String { String(localized: "agentState.waiting", defaultValue: "Waiting") }
}

extension AgentDisplayState {
  // "Done" and "Blocked" have other meanings elsewhere in the app, so the states use their own keys.
  var label: String {
    switch self {
    case .working:
      return String(localized: "agentState.working", defaultValue: "Working")
    case .blocked:
      return String(localized: "agentState.blocked", defaultValue: "Blocked")
    case .done:
      return String(localized: "agentState.done", defaultValue: "Done")
    case .idle:
      return String(localized: "agentState.idle", defaultValue: "Idle")
    }
  }

  var foregroundStyle: Color {
    switch self {
    case .working:
      return .orange
    case .blocked:
      return .red
    case .done:
      return .blue
    case .idle:
      return .secondary
    }
  }
}

#Preview {
  BaguaWorkingIndicator()
    .foregroundStyle(.orange)
    .frame(width: 100, height: 100)
}
