import ComposableArchitecture
import SwiftUI

/// The end of the Missions page (docs-ai 103.045). Its title has no number, because it reads nothing while closed.
struct ClosedMissionsView: View {
  let store: StoreOf<RepositoriesFeature>
  let names: ActiveAgentWorktreeMetadata
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let closed = store.missions.closed
    VStack(alignment: .leading, spacing: 1) {
      Button {
        store.send(.missions(.closed(.headerTapped)), animation: reduceMotion ? nil : .easeOut(duration: 0.2))
      } label: {
        HStack(spacing: 0) {
          Image(systemName: "chevron.right")
            .font(.caption2.weight(.semibold))
            .rotationEffect(.degrees(closed.isOpen ? 90 : 0))
            .frame(width: MissionRowLayout.chevronWidth)
            .accessibilityHidden(true)
          Text("Recently Closed")
            .font(.caption.weight(.semibold))
          Spacer(minLength: 0)
        }
        .foregroundStyle(.secondary)
        .padding(.vertical, 6)
        .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .help(closed.isOpen ? "Hide the closed Missions" : "Show the closed Missions, and reopen one")
      .accessibilityValue(closed.isOpen ? Text("Expanded") : Text("Collapsed"))
      .accessibilityIdentifier("missions-recently-closed")
      if closed.isOpen { content(closed) }
    }
    .padding(.horizontal, 6)
    .padding(.top, 8)
  }

  @ViewBuilder
  private func content(_ closed: ClosedMissionList) -> some View {
    if let page = closed.page {
      ForEach(page.rows) { row in
        ClosedMissionRowView(
          row: row, place: .init(row.mission.worktree, names: names), isReopening: closed.reopening.contains(row.id),
          failure: closed.failures[row.mission.sequence],
          onReopen: { store.send(.missions(.closed(.reopenTapped(row.id)))) },
          onShowLog: { store.send(.missions(.closed(.logTapped(row.id)))) })
      }
      if page.rows.isEmpty { note("No closed Missions") }
      if page.hasMore {
        Button("Show More") { store.send(.missions(.closed(.showMoreTapped))) }
          .controlSize(.small)
          .help("Show older closed Missions")
          .padding(.leading, MissionRowLayout.textLeading)
          .padding(.vertical, 4)
          .accessibilityIdentifier("missions-closed-more")
      }
    } else if closed.didFail {
      note("Prowl could not read the closed Missions. Close and open this section to try again.")
    }
  }

  private func note(_ text: LocalizedStringKey) -> some View {
    Text(text)
      .font(.caption)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
      .padding(.leading, MissionRowLayout.textLeading)
      .padding(.trailing, MissionRowLayout.trailing)
      .padding(.bottom, 6)
  }
}

private struct ClosedMissionRowView: View {
  let row: ClosedMissionRow
  let place: MissionRowPlace
  let isReopening: Bool
  let failure: String?
  let onReopen: () -> Void
  let onShowLog: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 5) {
          Text(verbatim: row.mission.name)
            .font(.callout)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
          Spacer(minLength: 4)
          MissionEventTime(time: row.mission.time)
        }
        Text(verbatim: row.mission.reasonText)
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
        Text(verbatim: place.text)
          .font(.caption)
          .foregroundStyle(.tertiary)
          .lineLimit(1)
          .truncationMode(.middle)
      }
      .accessibilityElement(children: .combine)
      // The check of the worktree is newer than the failure, and says the same when that was the cause.
      if let blocker = row.blocker {
        Text(verbatim: blocker)
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      } else if let failure {
        Text(verbatim: failure)
          .font(.caption)
          .foregroundStyle(.red)
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("mission-reopen-failure")
      }
      HStack(spacing: 6) {
        Button(isReopening ? "Reopening…" : "Reopen", action: onReopen)
          .disabled(isReopening || row.blocker != nil)
          .help(
            row.blocker.map { Text(verbatim: $0) }
              ?? Text(
                "Open this Mission in the same worktree. Its agents continue their sessions, without the old tasks.")
          )
          .accessibilityIdentifier("mission-reopen")
        Menu {
          menu
        } label: {
          // An icon alone makes a lower button than the text next to it.
          Text(Image(systemName: "ellipsis"))
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More for this Mission")
        .accessibilityLabel("More for \(row.mission.name)")
      }
      .controlSize(.small)
      .padding(.top, 3)
    }
    .padding(.leading, MissionRowLayout.textLeading)
    .padding(.trailing, MissionRowLayout.trailing)
    .padding(.vertical, 6)
    .frame(maxWidth: .infinity, alignment: .leading)
    .contentShape(.rect)
    .contextMenu { menu }
  }

  @ViewBuilder
  private var menu: some View {
    Button("Show Log", action: onShowLog)
      .help("Show the events of this Mission up to its close")
    Button("Copy ID") {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(row.id, forType: .string)
    }
    .help("Copy the ID of this Mission for the command line")
  }
}

extension MissionRowPlace {
  /// The app can have forgotten the worktree of a closed Mission.
  init(_ worktree: MissionWorktree, names: ActiveAgentWorktreeMetadata) {
    self.init(worktreeID: worktree.id, names: names)
    guard repository == nil else { return }
    repository = URL(filePath: worktree.root).lastPathComponent
    self.worktree = worktree.branch
  }
}
